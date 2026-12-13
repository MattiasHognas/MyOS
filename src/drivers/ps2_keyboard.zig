//! PS/2 keyboard driver.
//!
//! The IRQ 1 handler translates scancode set 1 (US layout) into ASCII,
//! tracking Shift, Ctrl and Caps Lock, and hands each character to the
//! terminal (`kernel/tty.zig`), which edits lines and serves readers.
//! Every key, characters or not, is reported as an input device too
//! (`kernel/input/evdev.zig`, `/dev/input/event<n>`), as Linux's `atkbd`
//! reports a translated keyboard: `MSC_SCAN` with the scancode (0x80 on
//! it for an extended one), then the key's code, 1 down, 0 up, 2 for the
//! keyboard's own repeat of a key held down.
//!
//! A spinlock protects the modifier state; it is released before the
//! character goes on.

const std = @import("std");

const apic = @import("../arch/x86_64/apic.zig");
const cpu = @import("../arch/x86_64/cpu.zig");
const idt = @import("../arch/x86_64/idt.zig");
const SpinLock = @import("../kernel/sync/spinlock.zig").SpinLock;
const tty = @import("../kernel/tty.zig");
const evdev = @import("../kernel/input/evdev.zig");
const keymap = @import("../kernel/input/keymap.zig");
const core = @import("../kernel/input/evdev_core.zig");

// Scancode set 1, US layout, indexed by scancode 0x00-0x39. 0 = no character.
const normal = "\x00\x1b1234567890-=\x08\tqwertyuiop[]\n\x00asdfghjkl;'`\x00\\zxcvbnm,./\x00*\x00 ";
const shifted = "\x00\x1b!@#$%^&*()_+\x08\tQWERTYUIOP{}\n\x00ASDFGHJKL:\"~\x00|ZXCVBNM<>?\x00*\x00 ";

/// Protects the modifier state below.
var lock: SpinLock = .{ .rank = .condition };

var shift = false;
var ctrl = false;
var caps = false;
var extended = false; // previous byte was the 0xE0 prefix
/// Bytes of a half of the pause key's sequence (E1 1D 45, then E1 9D C5,
/// both sent at once when it is pressed) still to come.
var pause_left: u8 = 0;
/// The keys down now, by key code: a make code of one of them is the
/// keyboard's repeat.
var down: core.KeyBits = .{};

/// The description of the device being registered: too big for a
/// kernel stack's frame.
var scratch: evdev.Description = undefined;

/// The input device, once registered.
var device: ?*evdev.Device = null;

/// What one scancode byte gave: a character for the terminal, and a key
/// for the input device (with its scancode for `MSC_SCAN`).
const Result = struct {
    char: ?u8 = null,
    key: u16 = 0,
    value: i32 = 0,
    scan: i32 = 0,
};

/// IRQ 1 handler: read one scancode from the controller, update the modifier
/// state, translate key presses to ASCII and give the character to the
/// terminal, and the key to the input device. Extended (0xE0-prefixed)
/// keys and key releases produce no characters.
fn onIrq(_: *idt.Frame) void {
    // Nothing waiting (another reader took it), or the mouse's byte,
    // which its own interrupt takes.
    const status = cpu.inb(0x64);
    if (status & 1 == 0 or status & 0x20 != 0) return;
    // To the terminal once the modifier state is no longer looked at:
    // the terminal shows the key and may end a program.
    const r = translate();
    if (r.key != 0) if (device) |d| {
        if (r.scan != 0) evdev.report(d, core.EV.MSC, core.MSC_SCAN, r.scan);
        evdev.report(d, core.EV.KEY, r.key, r.value);
        evdev.sync(d);
    };
    if (r.char) |c| tty.input(c);
}

/// Read one scancode, update the modifier state, and return the character
/// the key stands for, if it stands for one, and the key.
fn translate() Result {
    const held = lock.acquire();
    defer lock.release(held);
    const sc = cpu.inb(0x60);
    if (pause_left != 0) {
        pause_left -= 1;
        return .{};
    }
    if (sc == 0xE1) {
        // Pause: its first half is the press, its second the release.
        pause_left = 2;
        const press = !down.has(keymap.PAUSE);
        down.put(keymap.PAUSE, press);
        return .{ .key = keymap.PAUSE, .value = @intFromBool(press) };
    }
    if (sc == 0xE0) {
        extended = true;
        return .{};
    }
    defer extended = false;

    const released = (sc & 0x80) != 0;
    const code = sc & 0x7F;
    var r: Result = .{ .key = keymap.ofScancode(code, extended), .scan = code | if (extended) @as(i32, 0x80) else 0 };
    if (r.key != 0) {
        r.value = if (released) 0 else if (down.has(r.key)) 2 else 1;
        down.put(r.key, !released);
    }

    switch (code) {
        0x2A, 0x36 => {
            if (!extended) shift = !released; // (not the fake shifts around extended keys)
            return r;
        }, // left/right shift
        0x1D => {
            ctrl = !released;
            return r;
        }, // left ctrl (right ctrl = E0 1D)
        0x3A => {
            if (!released) caps = !caps;
            return r;
        },
        else => {},
    }
    if (released or extended or code >= normal.len) return r; // arrows etc. later

    var c = (if (shift) shifted else normal)[code];
    if (c == 0) return r;
    if (caps and std.ascii.isAlphabetic(c)) c ^= 0x20; // flip case
    if (ctrl and std.ascii.isAlphabetic(c)) c &= 0x1F; // Ctrl+C = 3, etc.
    r.char = c;
    return r;
}

/// Discard any stale bytes in the controller's output buffer, install the IRQ
/// handler and route IRQ 1 through the I/O APIC, and register the
/// keyboard as an input device. Requires `apic.init`. Once: a second
/// call does nothing.
pub fn init() void {
    if (device != null) return;
    // No controller answers here: no keyboard either.
    if (cpu.inb(0x64) == 0xFF) return;
    while ((cpu.inb(0x64) & 1) != 0) _ = cpu.inb(0x60); // discard stale bytes
    const desc = &scratch;
    desc.* = .{
        .name = "AT Translated Set 2 keyboard",
        .phys = "isa0060/serio0/input0",
        .id = .{ .bustype = core.BUS.I8042, .vendor = 0x0001, .product = 0x0001, .version = 0xab41 },
        .caps = .{},
    };
    desc.caps.ev.set(core.EV.KEY);
    desc.caps.ev.set(core.EV.MSC);
    desc.caps.ev.set(core.EV.LED);
    desc.caps.ev.set(core.EV.REP);
    desc.caps.msc.set(core.MSC_SCAN);
    desc.caps.led.set(core.LED_NUML);
    desc.caps.led.set(core.LED_CAPSL);
    desc.caps.led.set(core.LED_SCROLLL);
    keymap.eachScancodeKey(&desc.caps.key);
    device = evdev.register(desc);
    idt.register(apic.IRQ_BASE + 1, onIrq);
    apic.route(1, apic.IRQ_BASE + 1);
}
