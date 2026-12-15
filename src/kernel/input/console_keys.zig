//! The terminal's characters of a keyboard's key codes (Linux's `KEY_*`,
//! what evdev reports): the US layout with Shift, Ctrl and Caps Lock, as
//! the PS/2 keyboard's driver gives them. For a keyboard whose driver is
//! a process (`kernel/pcinput.zig`), which reports keys and nothing else:
//! the kernel's console takes its characters from what it reports, as
//! Linux's virtual terminal takes them from every keyboard's events.
//! No kernel dependencies: tested on the host.

const std = @import("std");

/// The character of each key code up to `KEY_SPACE` (57) without Shift,
/// and with it. The key codes below 0x59 are the PS/2 keyboard's
/// scancodes of set 1, so these are the PS/2 driver's tables. 0: none.
const normal = "\x00\x1b1234567890-=\x08\tqwertyuiop[]\n\x00asdfghjkl;'`\x00\\zxcvbnm,./\x00*\x00 ";
const shifted = "\x00\x1b!@#$%^&*()_+\x08\tQWERTYUIOP{}\n\x00ASDFGHJKL:\"~\x00|ZXCVBNM<>?\x00*\x00 ";

const KEY_LEFTCTRL = 29;
const KEY_LEFTSHIFT = 42;
const KEY_RIGHTSHIFT = 54;
const KEY_CAPSLOCK = 58;
const KEY_RIGHTCTRL = 97;

/// The keypad's digits and point: `KEY_KP7` (71) to `KEY_KPDOT` (83),
/// as the keypad without Num Lock's other meanings. 0: none.
const keypad = "789-456+1230.";

/// One keyboard's modifiers.
pub const State = struct {
    shift_left: bool = false,
    shift_right: bool = false,
    ctrl_left: bool = false,
    ctrl_right: bool = false,
    caps: bool = false,

    /// The key `code` went down (`value` 1), up (0) or repeated (2): the
    /// character it gives the terminal, if any.
    pub fn key(s: *State, code: u16, value: i32) ?u8 {
        const down = value != 0;
        switch (code) {
            KEY_LEFTSHIFT => s.shift_left = down,
            KEY_RIGHTSHIFT => s.shift_right = down,
            KEY_LEFTCTRL => s.ctrl_left = down,
            KEY_RIGHTCTRL => s.ctrl_right = down,
            KEY_CAPSLOCK => if (value == 1) {
                s.caps = !s.caps;
            },
            else => {
                if (!down) return null;
                return s.char(code);
            },
        }
        return null;
    }

    fn char(s: *const State, code: u16) ?u8 {
        var c: u8 = 0;
        if (code < normal.len) {
            c = if (s.shift_left or s.shift_right) shifted[code] else normal[code];
        } else if (code >= 71 and code < 71 + keypad.len) {
            c = keypad[code - 71];
        } else if (code == 96) {
            c = '\n'; // KEY_KPENTER
        } else if (code == 98) {
            c = '/'; // KEY_KPSLASH
        }
        if (c == 0) return null;
        if (s.caps and std.ascii.isAlphabetic(c)) c ^= 0x20;
        if ((s.ctrl_left or s.ctrl_right) and std.ascii.isAlphabetic(c)) c &= 0x1F;
        return c;
    }
};
