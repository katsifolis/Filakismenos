// SPDX-License-Identifier: GPL-2.0-or-later
//
// "Filakismenos <version>" in the lower right corner of the title screen of The Last Guardian, so that everybody can
// see which version runs. It is a layer over the game's picture, there only while the game's title menu is open: the
// picture itself, and everything after the menu, stays as the game draws it.

#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <stdatomic.h>
#include <string.h>
#include "ps4_sfo.h"
#include "ps4_title_label.h"

static _Atomic(const uint8_t *) g_mem;
static uint64_t g_mem_size;

void ps4_title_label_set_guest(const uint8_t *mem_base, uint64_t mem_size) {
    // The addresses below belong to this one program.
    char id[16] = "", version[16] = "";
    Ps4SfoContext sfo = {0};
    if (!ps4_sfo_find_and_load(&sfo)) return;
    ps4_sfo_get_string(&sfo, "TITLE_ID", id, sizeof(id));
    ps4_sfo_get_string(&sfo, "APP_VER", version, sizeof(version));
    ps4_sfo_free(&sfo);
    if (strcmp(id, "CUSA03627") != 0 || strcmp(version, "01.00") != 0) return;
    g_mem_size = mem_size;
    atomic_store_explicit(&g_mem, mem_base, memory_order_release);
}

// Through the kernel, which refuses an address without memory: the game may still be setting up the objects.
static bool read_guest(const uint8_t *mem, uint64_t address, void *out, size_t size) {
    if (address < 0x4000 || size > g_mem_size || address > g_mem_size - size) return false;
    mach_vm_size_t copied = 0;
    return mach_vm_read_overwrite(mach_task_self(), (mach_vm_address_t)(mem + address), size, (mach_vm_address_t)out,
                                  &copied) == KERN_SUCCESS && copied == size;
}

// The game shows every menu through one manager object. It holds the kind of the open menu: 0 none, 3 the title menu,
// from its fade-in through "Press Any Button" and the list of choices until the game loads.
static bool title_menu_open(void) {
    const uint8_t *mem = atomic_load_explicit(&g_mem, memory_order_acquire);
    uint64_t game = 0, menus = 0;
    uint32_t kind = 0;
    return mem && read_guest(mem, 0x57c9390, &game, sizeof(game)) && read_guest(mem, game + 0xd0, &menus, sizeof(menus)) &&
           read_guest(mem, menus + 0x20c, &kind, sizeof(kind)) && kind == 3;
}

void ps4_title_label_update(CAMetalLayer *screen) {
    static CATextLayer *label;
    static bool shown;
    const bool show = title_menu_open();
    if (!show && !label) return;
    if (!label) {
        label = [CATextLayer layer];
        label.string = @"Filakismenos " FILAKISMENOS_VERSION;
        label.font = (__bridge CFTypeRef)[NSFont fontWithName:@"Helvetica" size:26]; // the lettering of the game's menu
        label.foregroundColor = [NSColor colorWithSRGBRed:0.78 green:0.78 blue:0.78 alpha:1].CGColor;
        label.shadowColor = NSColor.blackColor.CGColor;
        label.shadowOpacity = 0.9f;
        label.shadowOffset = CGSizeZero;
        label.alignmentMode = kCAAlignmentRight;
        label.contentsScale = 2;
        label.opacity = 0;
        [screen addSublayer:label];
    }
    // The picture of the game inside the window, and its size against 1920x1080.
    const CGSize window = screen.bounds.size, picture = screen.drawableSize;
    const CGFloat fit = MIN(window.width / picture.width, window.height / picture.height);
    const CGFloat right = (window.width + picture.width * fit) / 2, bottom = (window.height - picture.height * fit) / 2;
    const CGFloat unit = picture.height * fit / 1080;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    label.fontSize = 26 * unit;
    label.shadowRadius = 2 * unit;
    label.frame = CGRectMake(right - 672 * unit, bottom + 48 * unit, 600 * unit, 34 * unit);
    [CATransaction commit];
    if (show != shown) {
        shown = show;
        [CATransaction begin];
        [CATransaction setAnimationDuration:show ? 1.0 : 0.3];
        label.opacity = show ? 1 : 0;
        [CATransaction commit];
    } else if (!show && label.presentationLayer.opacity == 0) { // faded out: the game's picture is alone again
        [label removeFromSuperlayer];
        label = nil;
    }
}
