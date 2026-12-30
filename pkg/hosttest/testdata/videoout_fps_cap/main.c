// SPDX-License-Identifier: GPL-2.0-or-later
//
// PS4_FPS_CAP through the real flip path of ps4_videoout.c and its vblank thread. Presentation and
// the event queues are stubbed. argv[1] names the case; exits non-zero on failure.
#include "ps4_metal_screen.h"
#include "ps4_vblank_clock.h"
#include "ps4_videoout.h"
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int ps4_equeue_add_event(OrbisKernelEqueue eq, uint64_t ident, int16_t filter, uint16_t flags, uint32_t fflags,
                         int64_t data, uint64_t udata) { return 0; }
bool ps4_equeue_exists(OrbisKernelEqueue eq) { return true; }
bool ps4_equeue_remove_event(OrbisKernelEqueue eq, uint64_t ident, int16_t filter) { return true; }
bool ps4_equeue_trigger_event(OrbisKernelEqueue eq, uint64_t ident, int16_t filter, int64_t data) { return true; }
uint64_t recomp_vm_alloc_named_aligned(GuestContext *ctx, size_t size, size_t alignment, int prot, int flags,
                                       const char *name) { return 0; }
uint64_t sceKernelGetProcessTime(void) { return 0; }
uint64_t sceKernelReadTsc(void) { return 0; }
int ps4_gnm_metal_present(GuestContext *ctx, uint64_t addr, uint32_t width, uint32_t height, uint32_t pitch,
                          uint32_t tiling_mode, uint32_t pixel_format, void (*on_reached)(void *),
                          void (*on_done)(void *), void *arg) { return 0; }
int ps4_gnm_read_display_cpu(GuestContext *ctx, uint64_t addr, uint32_t width, uint32_t height, uint32_t pitch,
                             uint32_t tiling_mode, uint32_t pixel_format, uint8_t *out_bgra) { return 0; }
int ps4_metal_screen_init(int width, int height, const char *title) { return 0; }
int ps4_metal_screen_present_frame(const void *pixels, size_t pitch, int width, int height) { return 0; }
void ps4_gnm_metal_flip_label_released(void) {}
void ps4_title_label_set_guest(const uint8_t *mem_base, uint64_t mem_size) {}
void ps4_metal_screen_set_gamma(float gamma) {}
void ps4_metal_screen_set_guest_flip_mode(int flip_mode) {}
void ps4_metal_screen_set_guest_flip_rate(int flip_rate) {}
void ps4_metal_screen_set_hold_depth(int buffers) {}
void ps4_stall_watchdog_arm(void) {}
void ps4_stall_watchdog_note_present(void) {}

// Seconds spent inside `frames` flips by a guest that works for work_us before each.
static double run(int32_t handle, int frames, useconds_t work_us) {
    uint64_t held = 0;
    for (int i = 0; i < frames; i++) {
        if (work_us) usleep(work_us);
        const uint64_t t0 = ps4_vblank_now_ns();
        if (sceVideoOutSubmitFlip(NULL, handle, -1, 1, i)) exit(3);
        held += ps4_vblank_now_ns() - t0;
    }
    return (double)held / 1e9;
}

static void *close_soon(void *arg) {
    usleep(5000);
    sceVideoOutClose(*(int32_t *)arg);
    return NULL;
}

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    const char *c = argv[1];
    if (!strcmp(c, "uncapped")) unsetenv("PS4_FPS_CAP");
    else setenv("PS4_FPS_CAP", !strcmp(c, "unknown-value") ? "31" : "30", 1);
    int32_t handle = sceVideoOutOpen(0, 0, 0, NULL);
    run(handle, 1, 0); // starts the interval
    bool ok;
    double s = 0;
    if (!strcmp(c, "fast-guest")) { // 60 intervals of two vblanks: never faster than 30 FPS
        s = run(handle, 60, 0);
        ok = s > 1.95 && s < 2.2;
    } else if (!strcmp(c, "slow-guest")) { // a 45 ms frame is past its two vblanks: not held at all
        s = run(handle, 30, 45000);
        ok = s < 0.03;
    } else if (!strcmp(c, "uncapped") || !strcmp(c, "unknown-value")) {
        s = run(handle, 60, 0);
        ok = s < 0.1;
    } else if (!strcmp(c, "close-while-held")) { // must return, not wait for a closed port
        pthread_t t;
        pthread_create(&t, NULL, close_soon, &handle);
        s = run(handle, 1, 0);
        pthread_join(t, NULL);
        ok = s < 0.1;
    } else {
        return 2;
    }
    printf("%s %s (%.3f s)\n", ok ? "PASS" : "FAIL", c, s);
    return !ok;
}
