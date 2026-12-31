#ifndef SETTINGS_UI_H
#define SETTINGS_UI_H

#include <stdint.h>

// Open the settings overlay: reset to the main menu, clear the framebuffer, and draw. Mutually
// exclusive with the virtual keyboard.
void settings_open(void);

// Redraw the settings overlay at its current menu and cursor (no reset), erasing whatever was on
// screen. Used to return from the key picker to the row it was opened from.
void settings_reopen(void);

// Handle one tick of controller edges while the overlay is shown: navigate submenus and cycle
// values. Returns nonzero when the user dismisses the overlay (B at the main menu).
int settings_input(uint16_t pressed);

// Advance the orchestrated guest reset (blank + hold, then unblank once the BIOS repaints) one
// timer tick. Call every tick from vkb_ui_tick -- the sequence spans seconds, so it cannot run
// inside the IRQ-context input handler that starts it.
void settings_reset_tick(void);
int settings_reset_active(void); // the reset walk still needs ticks

// Load the persisted settings from the nonvolatile save (if present) and apply them; call once at
// startup, before the OSD can run. settings_service() writes any later change back into the save
// window; call it from the main loop.
void settings_load(void);

// Every setting and button back to its default, live and saved.
void settings_reset_defaults(int shown);

// Call while the guest is held in reset: the machine settings take effect.
void settings_apply_at_reset(void);
void settings_service(void);

// Flag the save dirty so settings_service() flushes it. For changes made outside this module (a
// rebind from the key picker) that must persist alongside the settings.
void settings_mark_dirty(void);

// Drive-A mount notification, from fdd_service: `hash` is the mounted image's
// content identity on every mount and 0 on unbind. A disk the per-disk table
// knows gets its saved profile applied live; a new disk inherits the global
// blob, and unbinding returns to it. Later edits persist to that disk's entry.
void settings_disk_mounted(uint32_t hash);

#endif
