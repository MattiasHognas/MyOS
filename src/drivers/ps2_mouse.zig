//! PS/2 mouse driver: the mouse on the keyboard controller's second
//! port, reported as an input device (`kernel/input/evdev.zig`) as
//! Linux's `psmouse` reports one.
//!
//! The controller (an i8042, or what a machine's firmware or QEMU makes
//! look like one) talks to the mouse through the keyboard's ports: a
//! command for the mouse is written to the data port after 0xD4 on the
//! command port, and what the mouse sends back is a byte with the
//! status register's "auxiliary" bit set. Set up with interrupts off,
//! by polling: the mouse is reset, asked whether it has a wheel (the
//! IntelliMouse knock: sample rates 200, 100 and 80, then its ID is 3),
//! and told to report. Then its bytes come on IRQ 12, three to a packet
//! (four with a wheel): buttons and the signs of the motion, x, y, and
//! the wheel. Each packet is reported as the buttons, the motion (y
//! turned over: a PS/2 mouse counts up as it moves away, evdev down the
//! screen) and the wheel, ended with `SYN_REPORT`.

const std = @import("std");

const apic = @import("../arch/x86_64/apic.zig");
const cpu = @import("../arch/x86_64/cpu.zig");
const idt = @import("../arch/x86_64/idt.zig");
const clock = @import("../kernel/clock.zig");
const evdev = @import("../kernel/input/evdev.zig");
const core = @import("../kernel/input/evdev_core.zig");

const log = std.log.scoped(.ps2_mouse);

const DATA: u16 = 0x60;
const STATUS: u16 = 0x64;
const COMMAND: u16 = 0x64;

const STATUS_OUT_FULL: u8 = 1 << 0;
const STATUS_IN_FULL: u8 = 1 << 1;
const STATUS_AUX: u8 = 1 << 5;

const CONFIG_AUX_IRQ: u8 = 1 << 1;
const CONFIG_AUX_CLOCK_OFF: u8 = 1 << 5;

const ACK: u8 = 0xFA;

/// How long the controller and the mouse get for each byte.
const WAIT_NS: u64 = 100 * std.time.ns_per_ms;
/// And the mouse for its self-test after a reset.
const RESET_NS: u64 = 1000 * std.time.ns_per_ms;

/// The description of the device being registered: too big for a
/// kernel stack's frame.
var scratch: evdev.Description = undefined;

/// The input device, once the mouse is found.
var device: ?*evdev.Device = null;
/// Bytes to a packet: 3, or 4 with a wheel.
var packet_len: u8 = 3;
var packet: [4]u8 = undefined;
var have: u8 = 0;

/// Packets taken, for tests.
pub var packets: u64 = 0;

fn waitWritable() bool {
    const until = clock.nanos() + WAIT_NS;
    while (cpu.inb(STATUS) & STATUS_IN_FULL != 0) {
        if (clock.nanos() > until) return false;
    }
    return true;
}

/// A byte from the controller; `aux`: one the mouse sent. A byte of the
/// other kind on the way is passed over.
fn readByte(aux: bool, wait_ns: u64) ?u8 {
    const until = clock.nanos() + wait_ns;
    while (clock.nanos() <= until) {
        const s = cpu.inb(STATUS);
        if (s & STATUS_OUT_FULL == 0) continue;
        const b = cpu.inb(DATA);
        if ((s & STATUS_AUX != 0) == aux) return b;
    }
    return null;
}

fn controllerCommand(c: u8) bool {
    if (!waitWritable()) return false;
    cpu.outb(COMMAND, c);
    return true;
}

fn writeData(b: u8) bool {
    if (!waitWritable()) return false;
    cpu.outb(DATA, b);
    return true;
}

/// A byte to the mouse, and its acknowledgement.
fn send(b: u8) bool {
    if (!controllerCommand(0xD4) or !writeData(b)) return false;
    return readByte(true, WAIT_NS) == ACK;
}

fn setRate(rate: u8) bool {
    return send(0xF3) and send(rate);
}

/// Find the mouse and report it as an input device. Requires `apic.init`.
/// Once: a second call does nothing.
pub fn init() void {
    if (device != null) return;
    if (cpu.inb(STATUS) == 0xFF) return; // no controller
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const wheel = setUp() orelse return;

    const desc = &scratch;
    desc.* = .{
        .name = if (wheel) "ImPS/2 Generic Wheel Mouse" else "PS/2 Generic Mouse",
        .phys = "isa0060/serio1/input0",
        // Linux's `psmouse`: vendor 2, the protocol as the product
        // (`PSMOUSE_IMPS` 5, `PSMOUSE_PS2` 1).
        .id = .{ .bustype = core.BUS.I8042, .vendor = 0x0002, .product = if (wheel) 5 else 1, .version = 0 },
        .caps = .{},
    };
    desc.caps.ev.set(core.EV.KEY);
    desc.caps.ev.set(core.EV.REL);
    desc.caps.key.set(core.BTN_LEFT);
    desc.caps.key.set(core.BTN_RIGHT);
    desc.caps.key.set(core.BTN_MIDDLE);
    desc.caps.rel.set(core.REL_X);
    desc.caps.rel.set(core.REL_Y);
    if (wheel) desc.caps.rel.set(core.REL_WHEEL);
    desc.caps.prop.set(0); // INPUT_PROP_POINTER
    packet_len = if (wheel) 4 else 3;
    have = 0;
    device = evdev.register(desc);
    if (device == null) return;

    idt.register(apic.IRQ_BASE + 12, onIrq);
    apic.route(12, apic.IRQ_BASE + 12);
    // The mouse's interrupt on last: until now its bytes were polled.
    if (controllerCommand(0x20)) if (readByte(false, WAIT_NS)) |config| {
        if (controllerCommand(0x60)) _ = writeData(config | CONFIG_AUX_IRQ);
    };
}

/// The controller's second port on, the mouse reset and asked whether it
/// has a wheel, and told to report: whether it has a wheel, or null for
/// no mouse.
fn setUp() ?bool {
    // The configuration with the second port's interrupt off while the
    // mouse is talked to by polling, and its clock on.
    if (!controllerCommand(0x20)) return null;
    const config = readByte(false, WAIT_NS) orelse return null;
    if (!controllerCommand(0x60) or !writeData((config & ~CONFIG_AUX_IRQ) & ~CONFIG_AUX_CLOCK_OFF)) return null;
    if (!controllerCommand(0xA8)) return null; // the second port on

    if (!send(0xFF)) {
        log.info("no mouse on the second port", .{});
        return null;
    }
    if (readByte(true, RESET_NS) != 0xAA) return null; // self-test passed
    _ = readByte(true, WAIT_NS); // its ID, 0

    // The IntelliMouse knock: a wheel mouse answers it with ID 3.
    var wheel = false;
    if (setRate(200) and setRate(100) and setRate(80) and send(0xF2)) {
        wheel = readByte(true, WAIT_NS) == 3;
    }
    if (!setRate(100) or !send(0xF4)) return null; // reporting on
    log.info("{s} mouse", .{if (wheel) "wheel" else "plain"});
    return wheel;
}

/// IRQ 12: a byte of a packet; a whole packet is reported.
fn onIrq(_: *idt.Frame) void {
    const s = cpu.inb(STATUS);
    if (s & STATUS_OUT_FULL == 0 or s & STATUS_AUX == 0) return;
    const b = cpu.inb(DATA);
    // The first byte always has bit 3 set: a byte without it is not the
    // start of a packet, and is dropped until one comes.
    if (have == 0 and b & 0x08 == 0) return;
    packet[have] = b;
    have += 1;
    if (have < packet_len) return;
    have = 0;
    packets += 1;
    const d = device orelse return;
    reportPacket(d, packet[0..packet_len]);
}

/// A packet as Linux's `psmouse_process_byte` reports it: the wheel, the
/// buttons, the motion, the end.
fn reportPacket(d: *evdev.Device, p: []const u8) void {
    if (p.len == 4) evdev.report(d, core.EV.REL, core.REL_WHEEL, -@as(i32, @as(i8, @bitCast(p[3]))));
    evdev.report(d, core.EV.KEY, core.BTN_LEFT, p[0] & 1);
    evdev.report(d, core.EV.KEY, core.BTN_MIDDLE, (p[0] >> 2) & 1);
    evdev.report(d, core.EV.KEY, core.BTN_RIGHT, (p[0] >> 1) & 1);
    const dx: i32 = if (p[1] != 0) @as(i32, p[1]) - (@as(i32, p[0]) << 4 & 0x100) else 0;
    const dy: i32 = if (p[2] != 0) (@as(i32, p[0]) << 3 & 0x100) - @as(i32, p[2]) else 0;
    evdev.report(d, core.EV.REL, core.REL_X, dx);
    evdev.report(d, core.EV.REL, core.REL_Y, dy);
    evdev.sync(d);
}
