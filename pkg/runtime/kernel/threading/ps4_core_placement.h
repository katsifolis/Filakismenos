// SPDX-License-Identifier: GPL-2.0-or-later
//
// Guest threads on the efficiency cores. An instruction costs about a quarter of the energy there
// (measured on an M4: 55-90 pJ against 250-310 pJ), and on a machine without a fan the energy decides
// how long the remaining threads keep the performance cores.
//
// PS4_EFFICIENCY_THREADS=<name prefix>[,<name prefix>...] selects the threads; unset: none. A selected
// thread runs at QoS class BACKGROUND, the only class the scheduler keeps off free performance cores.
// While it cannot keep up there (loading, a heavy scene) it is raised to the class it would have
// had, and lowered again once it has been calm for a second.
//
// PS4_EFFICIENCY_LATE=1: also raises all of them while the machine is hot and the title's frames are late
// (later than PS4_FPS_CAP allows; without a cap every frame counts as late), until ten seconds without a
// late frame. Work handed from thread to thread can hold the frame up with none of the threads busy: on a hot
// machine BACKGROUND threads share the efficiency cores with every thread above them, wait there for a
// core although performance cores are free, and were measured to wake up to 5 ms late (p90) against 0.05 ms at
// DEFAULT. Only when hot: in the game the performance cores were then held at 1.5 GHz and took about twice the
// energy of the efficiency cores for the same work; at full clock it is about four times.
// At any temperature it raises all of them while a frame is overdue (no flip for 40 ms: loading, an autosave, a new
// area), until they have been calm for a second. The rule above acts only once the late frame is there.
// PS4_EFFICIENCY_LATE=alt, for measurements: raised in every odd block of five seconds of uptime.
//
// BACKGROUND also lets ordinary timers fire late. Guest sleeps stay exact (ps4_guest_nanosleep);
// timeouts of waits can come up to 200 ms late, so a thread that depends on those must not be selected.
// A latency or throughput policy must not be set on a selected thread: it silently ends the QoS class.
#ifndef PS4_CORE_PLACEMENT_H
#define PS4_CORE_PLACEMENT_H

#include <stdbool.h>
#include <time.h>

// Applies the selection to the calling thread, called once at its start. True if it was selected.
bool ps4_core_placement_enter(const char *name);

// The title submitted a frame. Any thread.
void ps4_core_placement_flip(void);

// The title submitted a frame later than its frame rate cap allows. Any thread.
void ps4_core_placement_late_frame(void);

// nanosleep for guest threads: exact on selected threads too.
int ps4_guest_nanosleep(const struct timespec *request, struct timespec *remain);

#endif // PS4_CORE_PLACEMENT_H
