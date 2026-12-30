// SPDX-License-Identifier: GPL-2.0-or-later
// Guest threads on the efficiency cores (see ps4_core_placement.h).
#include "ps4_core_placement.h"

#include <errno.h>
#include <mach/mach.h>
#include <notify.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <time.h>
#include <unistd.h>

#define MAX_PLACED 32
#define PERIOD_NS 50000000ull
#define BUSY_PERCENT 85 // of a period: the thread cannot keep up on an efficiency core
#define CALM_PERCENT 35 // on a performance core, which does the same work in about half the time
#define CALM_PERIODS 20
#define LATE_HOLD_NS 10000000000ull // raised this long after a late frame (PS4_EFFICIENCY_LATE)
#define HOT_LEVEL 2                 // thermal pressure "heavy"
#define OVERDUE_NS 40000000ull      // no flip for this long: the next frame is late (PS4_EFFICIENCY_LATE=1)
#define ALT_NS 5000000000ull        // PS4_EFFICIENCY_LATE=alt: length of a block

typedef struct Placed {
  pthread_t thread; // NULL: free
  pthread_override_t raised;
  uint64_t cpu_ns;
  int calm;
  char name[32];
} Placed;

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static Placed g_placed[MAX_PLACED];
static pthread_key_t g_key; // its destructor frees the slot when the thread exits
static bool g_ready, g_log;
static enum { LATE_OFF, LATE_ON, LATE_ALT } g_late_rule;
static int g_heat_token = -1;
static _Atomic uint64_t g_late_ns; // the last late frame; 0: none
static _Atomic uint64_t g_flip_ns; // the last flip; until the first one: when the placement started

// The kqueue (+ 1) of a thread whose sleeps must be exact although its QoS class lets the system
// delay them (BACKGROUND: 1 ms was measured to take up to 64 ms). A critical kevent timer is not
// delayed in any class.
static __thread int t_exact_timer;
static pthread_key_t g_exact_timer_key;

static void exact_timer_close(void *kq) {
  t_exact_timer = 0;
  close((int)(intptr_t)kq - 1);
}

static bool exact_sleeps(void) {
  const int kq = kqueue();
  if (kq < 0) return false;
  t_exact_timer = kq + 1;
  return pthread_setspecific(g_exact_timer_key, (void *)(intptr_t)t_exact_timer) == 0;
}

int ps4_guest_nanosleep(const struct timespec *request, struct timespec *remain) {
  if (t_exact_timer) {
    struct kevent64_s ev;
    const int64_t ns = (int64_t)request->tv_sec * 1000000000 + request->tv_nsec;
    EV_SET64(&ev, 1, EVFILT_TIMER, EV_ADD | EV_ONESHOT, NOTE_NSECONDS | NOTE_CRITICAL, ns, 0, 0, 0);
    const uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    const int n = kevent64(t_exact_timer - 1, &ev, 1, &ev, 1, 0, NULL);
    if (n > 0 && !(ev.flags & EV_ERROR)) return 0;
    if (n >= 0 || errno != EINTR) return nanosleep(request, remain);
    int64_t left = ns - (int64_t)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start);
    if (left < 0) left = 0;
    if (remain) *remain = (struct timespec){left / 1000000000, left % 1000000000};
    errno = EINTR;
    return -1;
  }
  return nanosleep(request, remain);
}

static uint64_t thread_cpu_ns(pthread_t thread) {
  thread_basic_info_data_t info;
  mach_msg_type_number_t n = THREAD_BASIC_INFO_COUNT;
  if (thread_info(pthread_mach_thread_np(thread), THREAD_BASIC_INFO, (thread_info_t)&info, &n) != KERN_SUCCESS) return 0;
  return ((uint64_t)info.user_time.seconds + (uint64_t)info.system_time.seconds) * 1000000000ull +
         ((uint64_t)info.user_time.microseconds + (uint64_t)info.system_time.microseconds) * 1000ull;
}

static void set_raised(Placed *p, bool raise) {
  if (raise) {
    p->raised = pthread_override_qos_class_start_np(p->thread, QOS_CLASS_DEFAULT, 0);
  } else if (p->raised) {
    pthread_override_qos_class_end_np(p->raised);
    p->raised = NULL;
  }
  p->calm = 0;
  if (g_log) fprintf(stderr, "[cores] %.3f %s %s\n", (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9, p->name, raise ? "raised" : "lowered");
}

void ps4_core_placement_flip(void) {
  atomic_store_explicit(&g_flip_ns, clock_gettime_nsec_np(CLOCK_UPTIME_RAW), memory_order_relaxed);
}

static bool overdue(uint64_t now) {
  return g_late_rule == LATE_ON && now >= atomic_load_explicit(&g_flip_ns, memory_order_relaxed) + OVERDUE_NS;
}

void ps4_core_placement_late_frame(void) {
  atomic_store_explicit(&g_late_ns, clock_gettime_nsec_np(CLOCK_UPTIME_RAW), memory_order_relaxed);
}

// Whether all selected threads are to be raised now.
static bool late_rule(uint64_t now) {
  if (g_late_rule == LATE_ALT) return now / ALT_NS & 1;
  if (g_late_rule == LATE_OFF) return false;
  if (overdue(now)) return true;
  const uint64_t late_ns = atomic_load_explicit(&g_late_ns, memory_order_relaxed);
  uint64_t heat = 0;
  return late_ns && now < late_ns + LATE_HOLD_NS && notify_get_state(g_heat_token, &heat) == NOTIFY_STATUS_OK && heat >= HOT_LEVEL;
}

static void *placement_main(void *arg) {
  (void)arg;
  pthread_setname_np("Core Placement");
  pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
  uint64_t last = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  bool was_late = false;
  for (;;) {
    // a period, cut short when a frame becomes overdue that was not at its start
    for (uint64_t now = last; now < last + PERIOD_NS;) {
      const uint64_t due = atomic_load_explicit(&g_flip_ns, memory_order_relaxed) + OVERDUE_NS;
      const uint64_t until = g_late_rule == LATE_ON && due > now && due < last + PERIOD_NS ? due : last + PERIOD_NS;
      nanosleep(&(struct timespec){0, (long)(until - now)}, NULL);
      now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
      if (!was_late && overdue(now)) break;
    }
    pthread_mutex_lock(&g_lock);
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), wall = now - last;
    last = now;
    const bool late = late_rule(now), alt_off = was_late && !late && g_late_rule == LATE_ALT;
    was_late = late;
    for (Placed *p = g_placed; p < g_placed + MAX_PLACED; p++) {
      if (!p->thread) continue;
      const uint64_t cpu = thread_cpu_ns(p->thread), busy = cpu > p->cpu_ns ? (cpu - p->cpu_ns) * 100 / wall : 0;
      p->cpu_ns = cpu;
      if (!p->raised) {
        if (late || busy >= BUSY_PERCENT) set_raised(p, true);
      } else if (late || (busy >= CALM_PERCENT && !alt_off)) {
        p->calm = 0;
      } else if (alt_off || ++p->calm >= CALM_PERIODS) {
        set_raised(p, false);
      }
    }
    pthread_mutex_unlock(&g_lock);
  }
  return NULL;
}

static void placement_leave(void *slot) {
  Placed *p = slot;
  pthread_mutex_lock(&g_lock);
  if (p->raised) set_raised(p, false);
  p->thread = NULL;
  pthread_mutex_unlock(&g_lock);
}

static bool selected(const char *name) {
  for (const char *p = getenv("PS4_EFFICIENCY_THREADS"); p && *p;) {
    const size_t n = strcspn(p, ",");
    if (n && strncmp(name, p, n) == 0) return true;
    p += n + (p[n] == ',');
  }
  return false;
}

static void placement_init(void) {
  g_log = getenv("PS4_EFFICIENCY_LOG") != NULL;
  const char *late = getenv("PS4_EFFICIENCY_LATE");
  if (late && !strcmp(late, "alt")) g_late_rule = LATE_ALT;
  else if (late && !strcmp(late, "1") && notify_register_check("com.apple.system.thermalpressurelevel", &g_heat_token) == NOTIFY_STATUS_OK) g_late_rule = LATE_ON;
  ps4_core_placement_flip();
  pthread_t t;
  g_ready = pthread_key_create(&g_key, placement_leave) == 0 && pthread_key_create(&g_exact_timer_key, exact_timer_close) == 0 && pthread_create(&t, NULL, placement_main, NULL) == 0;
  if (g_ready) pthread_detach(t);
}

bool ps4_core_placement_enter(const char *name) {
  if (!selected(name)) return false;
  static pthread_once_t once = PTHREAD_ONCE_INIT;
  pthread_once(&once, placement_init);
  Placed *p = NULL;
  pthread_mutex_lock(&g_lock);
  for (int i = 0; g_ready && !p && i < MAX_PLACED; i++)
    if (!g_placed[i].thread) p = &g_placed[i];
  if (p && exact_sleeps() && pthread_setspecific(g_key, p) == 0 &&
      pthread_set_qos_class_self_np(QOS_CLASS_BACKGROUND, 0) == 0) {
    *p = (Placed){.thread = pthread_self(), .cpu_ns = thread_cpu_ns(pthread_self())};
    strlcpy(p->name, name, sizeof p->name);
  } else {
    if (p) pthread_setspecific(g_key, NULL);
    p = NULL;
  }
  pthread_mutex_unlock(&g_lock);
  fprintf(stderr, "[cores] '%s' %s\n", name, p ? "on the efficiency cores" : "could not be moved to the efficiency cores");
  return p != NULL;
}
