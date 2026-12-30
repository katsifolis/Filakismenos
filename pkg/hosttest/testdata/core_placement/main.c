// SPDX-License-Identifier: GPL-2.0-or-later
// Threads on the efficiency cores (kernel/threading/ps4_core_placement.c).
#include "ps4_core_placement.h"

#include <errno.h>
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
  } else {
    return 2;
  }
  printf("PASS %s\n", c);
  return 0;
}
