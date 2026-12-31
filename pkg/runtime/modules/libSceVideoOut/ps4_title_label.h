// SPDX-License-Identifier: GPL-2.0-or-later
#ifndef PS4_TITLE_LABEL_H
#define PS4_TITLE_LABEL_H

#include <stdint.h>

// The version on the title screen; scripts/make-dmg.sh checks that it is the version of the app.
#define FILAKISMENOS_VERSION "0.1.4"

#ifdef __cplusplus
extern "C" {
#endif

// The controller as the game is about to read it, under the lock of the pad: the panel "Graphics" takes its presses.
struct OrbisPadData;
void ps4_graphics_panel_pad(struct OrbisPadData *pad);

// The game's memory, once it has opened the screen.
void ps4_title_label_set_guest(const uint8_t *mem_base, uint64_t mem_size);

#ifdef __OBJC__
@class CAMetalLayer;
// Main thread, about once per frame: shows or hides the text on the game's layer.
void ps4_title_label_update(CAMetalLayer *screen);
#endif

#ifdef __cplusplus
}
#endif

#endif
