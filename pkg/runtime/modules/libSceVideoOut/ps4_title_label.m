// SPDX-License-Identifier: GPL-2.0-or-later
//
// "Filakismenos <version>" in the lower right corner of the title screen of The Last Guardian, so that everybody can
// see which version runs. It is a layer over the game's picture, there only while the game's title menu is open: the
// picture itself, and everything after the menu, stays as the game draws it.
//
// And the effects of this game that the player can switch off, all on at first: in the menu "Graphics" of the menu bar,
// and with the controller in a panel over the game's own menus (title and pause), opened with triangle.

#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <stdatomic.h>
#include <string.h>
#include "recomp_runtime.h"
#include "ps4_sfo.h"
#include "ps4_pad.h"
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
static uint32_t open_game_menu(void) {
    const uint8_t *mem = atomic_load_explicit(&g_mem, memory_order_acquire);
    uint64_t game = 0, menus = 0;
    uint32_t kind = 0;
    const bool read = mem && read_guest(mem, 0x57c9390, &game, sizeof(game)) &&
                      read_guest(mem, game + 0xd0, &menus, sizeof(menus)) && read_guest(mem, menus + 0x20c, &kind, sizeof(kind));
    return read ? kind : 0;
}

// The game has its own switch for each of these effects: a flag in the settings of the scene (m_features of
// PostProcessSettings). It copies the settings for the renderer once per frame, and the renderer leaves out the passes of
// a missing flag and takes the shaders without them. The menu takes the flags of the effects that are switched off out of
// the scene's settings and puts them back later. With everything on, nothing is read or written.
static const struct { __unsafe_unretained NSString *name; uint32_t flag; } g_effects[] = {
    {@"Bloom", 0x10},
    {@"Depth of Field", 0x20},
    {@"Ambient Occlusion", 0x1},
    {@"Volumetric Light", 0x40},
};
#define EFFECTS (sizeof(g_effects) / sizeof(*g_effects))
static uint32_t g_off; // the flags of the effects that are switched off; main thread

static void apply_effects(const uint8_t *mem) {
    static uint64_t changed;      // the settings we last looked at,
    static uint32_t left, taken;  // the flags we left in them, and those we took out
    static int logged;
    if (!g_off && !taken) return;
    uint64_t renderer = 0, scene = 0, environment = 0, settings = 0, type = 0;
    uint32_t flags = 0;
    if (!read_guest(mem, 0x5938c40, &renderer, sizeof(renderer)) || !read_guest(mem, renderer + 0x108, &scene, sizeof(scene)) ||
        !read_guest(mem, scene + 0x2e0, &environment, sizeof(environment)) ||
        !read_guest(mem, environment + 0x2b0, &settings, sizeof(settings)) || !read_guest(mem, settings, &type, sizeof(type)) ||
        type != 0x16d20f0 || !read_guest(mem, settings + 0x2e4, &flags, sizeof(flags)) || flags >= 0x400) return;
    if (settings != changed || flags != left) taken = 0; // another scene, or the game set the flags anew
    const uint32_t wanted = (flags | taken) & ~g_off;
    // Only while the word is still the one just read: the game may be replacing the scene.
    uint32_t seen = flags;
    if (wanted != flags &&
        !atomic_compare_exchange_strong((_Atomic(uint32_t) *)(uintptr_t)(mem + settings + 0x2e4), &seen, wanted)) return;
    taken = (flags | taken) & g_off;
    changed = settings;
    left = wanted;
    if (wanted != flags && logged++ < 50)
        fprintf(stderr, "[graphics] settings 0x%llx: flags 0x%x -> 0x%x\n", settings, flags, wanted);
}

static NSString *effects_file(void) {
    const char *data = getenv("PS4RECOMP_DATA_DIR"); // as ps4_settings.m
    NSString *dir = data && *data ? @(data) : [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/PS4Recomp"];
    return [dir stringByAppendingPathComponent:@"settings/CUSA03627.effects-off"];
}

// The entry the system's Metal HUD (MTL_HUD_ENABLED=1) adds to the menu bar to hide and show itself.
static NSMenuItem *system_hud_item(void) {
    for (NSMenuItem *menu in NSApp.mainMenu.itemArray)
        for (NSMenuItem *item in menu.submenu.itemArray)
            if (item.action == NSSelectorFromString(@"toggleEnabled:")) return item;
    return nil;
}

static void switch_effect(uint32_t flag) {
    g_off ^= flag;
    NSMutableArray *names = [NSMutableArray array];
    for (size_t i = 0; i < EFFECTS; i++)
        if (g_off & g_effects[i].flag) [names addObject:g_effects[i].name];
    NSString *file = effects_file();
    [NSFileManager.defaultManager createDirectoryAtPath:file.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    if (![[names componentsJoinedByString:@"\n"] writeToFile:file atomically:YES encoding:NSUTF8StringEncoding error:nil])
        fprintf(stderr, "[graphics] could not write %s\n", file.UTF8String);
}

static void switch_fps(void) {
    NSMenuItem *hud = system_hud_item();
    if (hud) [NSApp sendAction:hud.action to:hud.target from:hud];
    else ps4_host_set_hud(!ps4_host_setting_hud());
}

static bool fps_shown(void) {
    NSMenu *menu = system_hud_item().menu;
    if (!menu) return ps4_host_setting_hud();
    // Its title says "Hide HUD" while the HUD is there, but only once its menu was asked.
    if ([menu.delegate respondsToSelector:@selector(menuNeedsUpdate:)]) [menu.delegate menuNeedsUpdate:menu];
    return [system_hud_item().title hasPrefix:@"Hide"];
}

@interface PS4GraphicsMenu : NSObject <NSMenuItemValidation>
@end

@implementation PS4GraphicsMenu
- (void)toggleEffect:(NSMenuItem *)item { switch_effect((uint32_t)item.tag); }
- (void)toggleFps:(NSMenuItem *)item { switch_fps(); }
- (BOOL)validateMenuItem:(NSMenuItem *)item { // asked each time the menu opens
    const bool fps = item.action == @selector(toggleFps:);
    item.state = (fps ? fps_shown() : !(g_off & item.tag)) ? NSControlStateValueOn : NSControlStateValueOff;
    return !fps || system_hud_item() || !getenv("MTL_HUD_ENABLED"); // 0: this run has no display of either kind
}
@end

static void add_menu(void) {
    static PS4GraphicsMenu *target;
    target = [[PS4GraphicsMenu alloc] init];
    NSArray *off = [[NSString stringWithContentsOfFile:effects_file() encoding:NSUTF8StringEncoding error:nil] componentsSeparatedByString:@"\n"];
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Graphics"];
    [menu addItemWithTitle:@"Show FPS" action:@selector(toggleFps:) keyEquivalent:@""].target = target;
    [menu addItem:NSMenuItem.separatorItem];
    for (size_t i = 0; i < EFFECTS; i++) {
        NSMenuItem *item = [menu addItemWithTitle:g_effects[i].name action:@selector(toggleEffect:) keyEquivalent:@""];
        item.target = target;
        item.tag = g_effects[i].flag;
        if ([off containsObject:g_effects[i].name]) g_off |= g_effects[i].flag;
    }
    NSMenuItem *entry = [[NSMenuItem alloc] init];
    entry.submenu = menu;
    [NSApp.mainMenu addItem:entry];
}

// The panel. The game reads the controller on its own thread, the panel is drawn on the main thread: these pass between.
#define ROWS (int)(EFFECTS + 1) // "Show FPS" and the effects
static _Atomic(bool) g_game_menu, g_panel;  // one of the game's menus is open; the panel is open
static _Atomic(int) g_row;
static _Atomic(uint32_t) g_change;          // rows to switch, a bit each

void ps4_graphics_panel_pad(OrbisPadData *pad) {
    static uint32_t before, hidden; // under the lock of the pad
    const uint32_t up = ORBIS_PAD_BUTTON_UP, down = ORBIS_PAD_BUTTON_DOWN;
    const uint32_t held = pad->buttons | (pad->leftStick.y < 64 ? up : pad->leftStick.y > 192 ? down : 0);
    const uint32_t pressed = held & ~before;
    const bool was_open = atomic_load(&g_panel);
    bool open = was_open && atomic_load(&g_game_menu);
    before = held;
    if (!was_open) open = (pressed & ORBIS_PAD_BUTTON_TRIANGLE) && atomic_load(&g_game_menu);
    else if (pressed & (ORBIS_PAD_BUTTON_CIRCLE | ORBIS_PAD_BUTTON_TRIANGLE | ORBIS_PAD_BUTTON_OPTIONS)) open = false;
    else if (pressed & (up | down)) atomic_store(&g_row, (atomic_load(&g_row) + (pressed & up ? ROWS - 1 : 1)) % ROWS);
    else if (pressed & ORBIS_PAD_BUTTON_CROSS) atomic_fetch_xor(&g_change, 1u << atomic_load(&g_row));
    atomic_store(&g_panel, open);
    // The game sees nothing while the panel is open, and afterwards no button that is still held from it.
    if (open || was_open) hidden |= held;
    hidden &= held;
    pad->buttons = open ? 0 : pad->buttons & ~hidden;
    if (open || (hidden & (up | down))) pad->leftStick.x = pad->leftStick.y = 128;
    if (open) {
        pad->rightStick.x = pad->rightStick.y = 128;
        pad->analogButtons.l2 = pad->analogButtons.r2 = 0;
    }
}

static CATextLayer *text_layer(CALayer *parent, NSString *alignment) {
    CATextLayer *text = [CATextLayer layer];
    text.font = (__bridge CFTypeRef)[NSFont fontWithName:@"Helvetica" size:26];
    text.alignmentMode = alignment;
    text.contentsScale = 2;
    [parent addSublayer:text];
    return text;
}

static void update_panel(CAMetalLayer *screen, bool game_menu) {
    static CATextLayer *hint, *names[ROWS + 2], *values[ROWS]; // the title, the rows, the line about the buttons
    static CALayer *panel;
    atomic_store(&g_game_menu, game_menu);
    const uint32_t change = atomic_exchange(&g_change, 0);
    if (change & 1) switch_fps();
    for (size_t i = 0; i < EFFECTS; i++)
        if (change & (2u << i)) switch_effect(g_effects[i].flag);
    if (!game_menu) { // the game's picture is alone again
        if (hint) [hint removeFromSuperlayer], [panel removeFromSuperlayer];
        hint = nil, panel = nil;
        return;
    }
    const bool open = atomic_load(&g_panel);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (!hint) {
        hint = text_layer(screen, kCAAlignmentRight);
        hint.string = @"\u25b3 Graphics";
        hint.shadowColor = NSColor.blackColor.CGColor;
        hint.shadowOpacity = 0.9f;
        hint.shadowOffset = CGSizeZero;
        panel = [CALayer layer];
        panel.backgroundColor = [NSColor colorWithSRGBRed:0.03 green:0.03 blue:0.03 alpha:0.85].CGColor;
        [screen addSublayer:panel];
        for (int i = 0; i < ROWS + 2; i++) names[i] = text_layer(panel, kCAAlignmentLeft);
        for (int i = 0; i < ROWS; i++) values[i] = text_layer(panel, kCAAlignmentRight);
        names[0].string = @"Graphics";
        names[1].string = @"Show FPS";
        for (size_t i = 0; i < EFFECTS; i++) names[i + 2].string = g_effects[i].name;
        names[ROWS + 1].string = @"\u2715 Change     \u25cb Back";
    }
    const CGSize window = screen.bounds.size, picture = screen.drawableSize; // as the version below
    const CGFloat fit = MIN(window.width / picture.width, window.height / picture.height), unit = picture.height * fit / 1080;
    const CGFloat right = (window.width + picture.width * fit) / 2, bottom = (window.height - picture.height * fit) / 2;
    const CGFloat width = 760 * unit, height = (ROWS * 56 + 210) * unit;
    hint.hidden = open;
    hint.fontSize = 26 * unit;
    hint.shadowRadius = 2 * unit;
    hint.frame = CGRectMake(right - 672 * unit, bottom + 92 * unit, 600 * unit, 34 * unit);
    panel.hidden = !open;
    panel.cornerRadius = 10 * unit;
    panel.frame = CGRectMake((window.width - width) / 2, (window.height - height) / 2, width, height);
    if (open) {
        for (int i = 0; i < ROWS + 2; i++) {
            const int row = i - 1; // -1 the title, ROWS the line about the buttons
            const bool chosen = row == atomic_load(&g_row);
            const CGFloat y = height - (76 + 56 * i + (row >= 0 ? 24 : 0) + (row == ROWS ? 24 : 0)) * unit;
            const CGColorRef colour = [NSColor colorWithSRGBRed:1 green:1 blue:1 alpha:row < 0 || chosen ? 1 : 0.5].CGColor;
            names[i].fontSize = (row < 0 ? 36 : row == ROWS ? 24 : 30) * unit;
            names[i].foregroundColor = colour;
            names[i].frame = CGRectMake(60 * unit, y, width - 120 * unit, 44 * unit);
            if (row < 0 || row == ROWS) continue;
            values[row].string = (row ? !(g_off & g_effects[row - 1].flag) : fps_shown()) ? @"On" : @"Off";
            values[row].fontSize = 30 * unit;
            values[row].foregroundColor = colour;
            values[row].frame = names[i].frame;
        }
    }
    [CATransaction commit];
}

void ps4_title_label_update(CAMetalLayer *screen) {
    static CATextLayer *label;
    static bool shown, menu;
    const uint8_t *mem = atomic_load_explicit(&g_mem, memory_order_acquire);
    if (!mem) return; // another game
    if (!menu) add_menu();
    menu = true;
    apply_effects(mem);
    const uint32_t kind = open_game_menu();
    update_panel(screen, kind != 0);
    const bool show = kind == 3;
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
