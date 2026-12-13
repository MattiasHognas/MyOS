//! Key codes (Linux's `KEY_*`, what evdev reports) of the keyboards'
//! own numbers: a PS/2 keyboard's scancodes (set 1, which the
//! controller translates set 2 into) and a USB keyboard's usages (HID
//! usage page 7). The tables are Linux's (`atkbd.c`'s for a translated
//! keyboard, `hid-input.c`'s `hid_keyboard`), as far as a keyboard of
//! today has the keys. No kernel dependencies: tested on the host.

const std = @import("std");

/// A PS/2 scancode (set 1) without the 0xE0 prefix, `0x01` to `0x58`:
/// Linux's key codes were made from these, and are the same number.
/// What is past them, the codes after 0xE0, and the pause key's own
/// sequence (`PAUSE`) are below.
const set1_plain_last: u8 = 0x58;

/// The key code of an extended (0xE0-prefixed) scancode of set 1, the
/// break bit cleared; 0 for none.
fn extended(code: u8) u16 {
    return switch (code) {
        0x10 => 165, // KEY_PREVIOUSSONG
        0x19 => 163, // KEY_NEXTSONG
        0x1c => 96, // KEY_KPENTER
        0x1d => 97, // KEY_RIGHTCTRL
        0x20 => 113, // KEY_MUTE
        0x22 => 164, // KEY_PLAYPAUSE
        0x24 => 166, // KEY_STOPCD
        0x2e => 114, // KEY_VOLUMEDOWN
        0x30 => 115, // KEY_VOLUMEUP
        0x35 => 98, // KEY_KPSLASH
        0x37 => 99, // KEY_SYSRQ (Print Screen)
        0x38 => 100, // KEY_RIGHTALT
        0x46 => 119, // KEY_PAUSE (Ctrl+Break)
        0x47 => 102, // KEY_HOME
        0x48 => 103, // KEY_UP
        0x49 => 104, // KEY_PAGEUP
        0x4b => 105, // KEY_LEFT
        0x4d => 106, // KEY_RIGHT
        0x4f => 107, // KEY_END
        0x50 => 108, // KEY_DOWN
        0x51 => 109, // KEY_PAGEDOWN
        0x52 => 110, // KEY_INSERT
        0x53 => 111, // KEY_DELETE
        0x5b => 125, // KEY_LEFTMETA
        0x5c => 126, // KEY_RIGHTMETA
        0x5d => 127, // KEY_COMPOSE
        0x5e => 116, // KEY_POWER
        0x5f => 142, // KEY_SLEEP
        0x63 => 143, // KEY_WAKEUP
        else => 0,
    };
}

/// `KEY_PAUSE`: what the pause key's sequence (E1 1D 45 E1 9D C5) is.
pub const PAUSE: u16 = 119;

/// The key code of the scancode `code` (set 1, break bit cleared), after
/// the 0xE0 prefix if `ext`; 0 for a code that is no key (the fake
/// shifts some keyboards send around extended keys among them).
pub fn ofScancode(code: u8, ext: bool) u16 {
    const c = code & 0x7f;
    if (ext) return extended(c);
    if (c == 0 or c > set1_plain_last) return 0;
    if (c == 0x54) return 99; // Alt+SysRq: KEY_SYSRQ
    if (c == 0x55) return 0;
    return c; // KEY_ESC (1) .. KEY_F12 (88), KEY_102ND (86) among them
}

/// Every key code `ofScancode` gives, for a PS/2 keyboard's capabilities.
pub fn eachScancodeKey(set: anytype) void {
    var c: u8 = 1;
    while (c <= set1_plain_last) : (c += 1) {
        const k = ofScancode(c, false);
        if (k != 0) set.set(k);
    }
    c = 0;
    while (c < 0x80) : (c += 1) {
        const k = ofScancode(c, true);
        if (k != 0) set.set(k);
    }
    set.set(PAUSE);
}

/// Linux's `hid_keyboard`: the key code of each usage of the keyboard
/// page, 0x00 to 0x81, then the modifiers at 0xE0 to 0xE7 (`modifier`).
const hid_table = [_]u8{
    0,   0,   0,   0,   30,  48,  46,  32,  18,  33,  34,  35,  23,  36,  37,  38,
    50,  49,  24,  25,  16,  19,  31,  20,  22,  47,  17,  45,  21,  44,  2,   3,
    4,   5,   6,   7,   8,   9,   10,  11,  28,  1,   14,  15,  57,  12,  13,  26,
    27,  43,  43,  39,  40,  41,  51,  52,  53,  58,  59,  60,  61,  62,  63,  64,
    65,  66,  67,  68,  87,  88,  99,  70,  119, 110, 102, 104, 111, 107, 109, 106,
    105, 108, 103, 69,  98,  55,  74,  78,  96,  79,  80,  81,  75,  76,  77,  71,
    72,  73,  82,  83,  86,  127, 116, 117, 183, 184, 185, 186, 187, 188, 189, 190,
    191, 192, 193, 194, 134, 138, 130, 132, 128, 129, 131, 137, 133, 135, 136, 113,
    115, 114,
};

/// The key codes of the modifier usages 0xE0 to 0xE7, which a boot
/// report carries as the bits of its first byte: left Ctrl, Shift, Alt,
/// Meta, then the right ones.
pub const modifier = [8]u16{ 29, 42, 56, 125, 97, 54, 100, 126 };

/// The key code of the usage `usage` of the keyboard page; 0 for none.
pub fn ofUsage(usage: u8) u16 {
    if (usage >= 0xe0 and usage <= 0xe7) return modifier[usage - 0xe0];
    if (usage >= hid_table.len) return 0;
    return hid_table[usage];
}

/// Every key code `ofUsage` gives, for a USB keyboard's capabilities.
pub fn eachUsageKey(set: anytype) void {
    for (hid_table) |k| if (k != 0) set.set(k);
    for (modifier) |k| set.set(k);
}

comptime {
    std.debug.assert(hid_table.len == 0x82);
}
