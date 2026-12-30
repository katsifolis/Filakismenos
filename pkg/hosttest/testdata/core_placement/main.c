// SPDX-License-Identifier: GPL-2.0-or-later
// Threads on the efficiency cores (kernel/threading/ps4_core_placement.c).
#include "ps4_core_placement.h"

#include <errno.h>
#include <mach/mach.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #x); exit(1); } } while (0)

static void run(void *(*fn)(void *), const char *name) {
  pthread_t t;
  CHECK(pthread_create(&t, NULL, fn, (void *)name) == 0);
  CHECK(pthread_join(t, NULL) == 0);
}

static void *selected(void *name) {
  CHECK(ps4_core_placement_enter(name));
  CHECK(qos_class_self() == QOS_CLASS_BACKGROUND);
  return NULL;
}

static void *not_selected(void *name) {
  const qos_class_t before = qos_class_self();
  CHECK(!ps4_core_placement_enter(name));
  CHECK(qos_class_self() == before);
  return NULL;
}

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

// Ordinary timers are up to 60 ms late in this class. The median leaves room for a busy test machine.
static void *exact_sleep(void *name) {
  CHECK(ps4_core_placement_enter(name));
  int late = 0;
  for (int i = 0; i < 101; i++) {
    const uint64_t start = now_ns();
    CHECK(ps4_guest_nanosleep(&(struct timespec){0, 1000000}, NULL) == 0);
    const uint64_t took = now_ns() - start;
    CHECK(took >= 1000000);
    late += took > 3000000;
  }
  CHECK(late <= 50);
  return NULL;
}

static void on_signal(int s) { (void)s; }
static volatile int g_sleeping;

static void *interrupted_sleep(void *name) {
  CHECK(ps4_core_placement_enter(name));
  struct timespec remain = {0, 0};
  g_sleeping = 1;
  CHECK(ps4_guest_nanosleep(&(struct timespec){30, 0}, &remain) == -1 && errno == EINTR);
  CHECK(remain.tv_sec >= 1 && remain.tv_sec < 30 && remain.tv_nsec >= 0 && remain.tv_nsec < 1000000000);
  return NULL;
}

#define WORKERS 7
static pthread_t g_workers[WORKERS];
static _Atomic int g_started;

static void *light_work(void *name) {
  CHECK(ps4_core_placement_enter(name));
  g_started++;
  for (;;) ps4_guest_nanosleep(&(struct timespec){0, 5000000}, NULL);
}

// The workers above the priority of BACKGROUND.
static int raised(void) {
  int count = 0;
  for (int i = 0; i < WORKERS; i++) {
    thread_extended_info_data_t info;
    mach_msg_type_number_t n = THREAD_EXTENDED_INFO_COUNT;
    CHECK(thread_info(pthread_mach_thread_np(g_workers[i]), THREAD_EXTENDED_INFO, (thread_info_t)&info, &n) == KERN_SUCCESS);
    count += info.pth_priority > 20; // 4 in this class, 31 at DEFAULT
  }
  return count;
}

// A flip, then 33 ms. False if the test machine was too busy to be on time.
static bool frame_on_time(void) {
  const uint64_t start = now_ns();
  ps4_core_placement_flip();
  while (now_ns() < start + 33000000) usleep(500);
  return now_ns() < start + 37000000;
}

// PS4_EFFICIENCY_LATE=1: the workers go up when no flip came for 40 ms, stay up for a second and come
// down again; flips on time leave them down.
static void overdue(void) {
  pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
  for (int i = 0; i < WORKERS; i++) CHECK(pthread_create(&g_workers[i], NULL, light_work, "workerThread") == 0);
  while (g_started < WORKERS) usleep(1000);
  for (int round = 0; round < 3; round++) {
    for (int on_time = 0, frames = 0; on_time < 75; frames++) {
      CHECK(frames < 1000);
      on_time = frame_on_time() ? on_time + 1 : 0;
      if (round && frames == 14 && on_time == 15) CHECK(raised() == WORKERS); // half a second after the gap
      if (on_time > 45) CHECK(raised() == 0);                                 // from one and a half seconds on
    }
    const uint64_t last = now_ns();
    ps4_core_placement_flip();
    while (raised() < WORKERS) {
      CHECK(now_ns() < last + 1000000000);
      usleep(500);
    }
    CHECK(now_ns() >= last + 40000000);
  }
}

int main(int argc, char **argv) {
  if (argc != 2) return 2;
  const char *c = argv[1];
  if (!strcmp(c, "select")) {
    unsetenv("PS4_EFFICIENCY_THREADS");
    run(not_selected, "workerThread0");
    setenv("PS4_EFFICIENCY_THREADS", "sndx_out,workerThread", 1);
    run(selected, "workerThread0");
    run(selected, "sndx_out_thread");
    run(not_selected, "worker");
    run(not_selected, "HavokWorkerThread");
  } else if (!strcmp(c, "sleep")) {
    setenv("PS4_EFFICIENCY_THREADS", "workerThread", 1);
    run(exact_sleep, "workerThread0");
  } else if (!strcmp(c, "interrupt")) {
    setenv("PS4_EFFICIENCY_THREADS", "workerThread", 1);
    sigaction(SIGUSR1, &(struct sigaction){.sa_handler = on_signal}, NULL);
    pthread_t t;
    CHECK(pthread_create(&t, NULL, interrupted_sleep, "workerThread0") == 0);
    while (!g_sleeping) usleep(1000);
    usleep(100000);
    CHECK(pthread_kill(t, SIGUSR1) == 0);
    CHECK(pthread_join(t, NULL) == 0);
  } else if (!strcmp(c, "reuse")) { // more threads over time than slots
    setenv("PS4_EFFICIENCY_THREADS", "workerThread", 1);
    for (int i = 0; i < 100; i++) run(selected, "workerThread0");
  } else if (!strcmp(c, "overdue")) {
    setenv("PS4_EFFICIENCY_THREADS", "workerThread", 1);
    setenv("PS4_EFFICIENCY_LATE", "1", 1);
    overdue();
  } else {
    return 2;
  }
  printf("PASS %s\n", c);
  return 0;
}
