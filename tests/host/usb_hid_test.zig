//! Host tests for the USB keyboard and mouse as the xHCI driver process
//! reports them (`src/drivers/hid.zig`): a boot report's changes as
//! evdev's events, the endpoint's polling interval, what the device is
//! said to be; and the console's characters the kernel makes of a
//! keyboard's keys (`src/kernel/input/console_keys.zig`).

const std = @import("std");
const hid = @import("hid");
const console_keys = @import("console_keys");
const driver = @import("hid").driver; // (the driver files are one module: hid.zig has the interface)

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;

const Ev = [3]i32;

/// What a report gave, in order.
const Sink = struct {
    events: [32]Ev = undefined,
    n: usize = 0,
    pub fn report(s: *Sink, typ: u16, code: u16, value: i32) void {
        s.events[s.n] = .{ typ, code, value };
        s.n += 1;
    }
    fn got(s: *const Sink) []const Ev {
        return s.events[0..s.n];
    }
};

test "a boot keyboard's reports: presses, the modifiers, releases, each key's usage before it" {
    var k: hid.Keyboard = .{};
    var s: Sink = .{};
    // Left Shift and A down.
    k.report(&.{ 0x02, 0, 0x04, 0, 0, 0, 0, 0 }, &s);
    try expectEqualSlices(Ev, &.{
        .{ hid.EV_MSC, hid.MSC_SCAN, 0x700E1 }, .{ hid.EV_KEY, 42, 1 },
        .{ hid.EV_MSC, hid.MSC_SCAN, 0x70004 }, .{ hid.EV_KEY, 30, 1 },
        .{ hid.EV_SYN, hid.SYN_REPORT, 0 },
    }, s.got());
    // B down beside A: only B is new.
    s = .{};
    k.report(&.{ 0x02, 0, 0x04, 0x05, 0, 0, 0, 0 }, &s);
    try expectEqualSlices(Ev, &.{ .{ hid.EV_MSC, hid.MSC_SCAN, 0x70005 }, .{ hid.EV_KEY, 48, 1 }, .{ hid.EV_SYN, hid.SYN_REPORT, 0 } }, s.got());
    // Too many keys at once (usage 1 in every slot): nothing known, nothing told.
    s = .{};
    k.report(&.{ 0x02, 0, 1, 1, 1, 1, 1, 1 }, &s);
    try expectEqual(@as(usize, 0), s.n);
    // Everything let go of: Shift, then A and B.
    s = .{};
    k.report(&.{ 0, 0, 0, 0, 0, 0, 0, 0 }, &s);
    try expectEqualSlices(Ev, &.{
        .{ hid.EV_MSC, hid.MSC_SCAN, 0x700E1 }, .{ hid.EV_KEY, 42, 0 },
        .{ hid.EV_MSC, hid.MSC_SCAN, 0x70004 }, .{ hid.EV_KEY, 30, 0 },
        .{ hid.EV_MSC, hid.MSC_SCAN, 0x70005 }, .{ hid.EV_KEY, 48, 0 },
        .{ hid.EV_SYN, hid.SYN_REPORT, 0 },
    }, s.got());
    // A report too short is no report.
    s = .{};
    k.report(&.{ 0, 0, 4 }, &s);
    try expectEqual(@as(usize, 0), s.n);
}

test "a boot mouse's reports: buttons that changed, the motion, the wheel in 120ths and notches" {
    var m: hid.Mouse = .{};
    var s: Sink = .{};
    m.report(&.{ 0x01, 5, 0xFD, 0xFF }, &s);
    try expectEqualSlices(Ev, &.{
        .{ hid.EV_MSC, hid.MSC_SCAN, 0x90001 },      .{ hid.EV_KEY, hid.BTN_LEFT, 1 },
        .{ hid.EV_REL, hid.REL_X, 5 },               .{ hid.EV_REL, hid.REL_Y, -3 },
        .{ hid.EV_REL, hid.REL_WHEEL_HI_RES, -120 }, .{ hid.EV_REL, hid.REL_WHEEL, -1 },
        .{ hid.EV_SYN, hid.SYN_REPORT, 0 },
    }, s.got());
    // The button still held, no motion: only the end of the packet.
    s = .{};
    m.report(&.{ 0x01, 0, 0 }, &s);
    try expectEqualSlices(Ev, &.{.{ hid.EV_SYN, hid.SYN_REPORT, 0 }}, s.got());
    // Let go of.
    s = .{};
    m.report(&.{ 0, 0, 0 }, &s);
    try expectEqualSlices(Ev, &.{ .{ hid.EV_MSC, hid.MSC_SCAN, 0x90001 }, .{ hid.EV_KEY, hid.BTN_LEFT, 0 }, .{ hid.EV_SYN, hid.SYN_REPORT, 0 } }, s.got());
}

test "the interrupt endpoint's interval: an exponent at high speed, frames rounded up below it" {
    // High speed: bInterval 4 is 2^3 microframes.
    try expectEqual(@as(u8, 3), hid.intervalField(4, 3));
    try expectEqual(@as(u8, 15), hid.intervalField(255, 4));
    // Full speed: 10 frames are 80 microframes, rounded up to 128 = 2^7.
    try expectEqual(@as(u8, 7), hid.intervalField(10, 1));
    try expectEqual(@as(u8, 3), hid.intervalField(1, 2));
    try expectEqual(@as(u8, 3), hid.intervalField(0, 1));
    try expectEqual(@as(u8, 10), hid.intervalField(255, 1));
}

test "a keyboard and a mouse described as Linux's usbhid names them" {
    var desc: [18]u8 = @splat(0);
    std.mem.writeInt(u16, desc[8..10], 0x0627, .little);
    std.mem.writeInt(u16, desc[10..12], 0x0001, .little);
    std.mem.writeInt(u16, desc[12..14], 0x0000, .little);
    var d: driver.InputDescription = .{};
    hid.describe(&d, .keyboard, false, &desc, "QEMU", "QEMU USB Keyboard", "68284-0000:00:04.0-1", 0, 0);
    try expectEqualSlices(u8, "QEMU QEMU USB Keyboard", std.mem.sliceTo(&d.name, 0));
    try expectEqualSlices(u8, "usb-xhci-1/input0", std.mem.sliceTo(&d.phys, 0));
    try expectEqualSlices(u8, "68284-0000:00:04.0-1", std.mem.sliceTo(&d.uniq, 0));
    try expectEqual(@as(u16, hid.BUS_USB), d.bustype);
    try expectEqual(@as(u16, 0x0627), d.vendor);
    try expect(driver.InputDescription.has(&d.key, 30) and driver.InputDescription.has(&d.ev, hid.EV_REP));
    try expect(!driver.InputDescription.has(&d.ev, hid.EV_REL));
    d = .{};
    hid.describe(&d, .mouse, true, &desc, "", "", "", 1, 0);
    try expectEqualSlices(u8, "HID 0627:0001", std.mem.sliceTo(&d.name, 0));
    try expect(driver.InputDescription.has(&d.key, hid.BTN_LEFT) and !driver.InputDescription.has(&d.key, 30));
    try expect(driver.InputDescription.has(&d.rel, hid.REL_WHEEL) and driver.InputDescription.has(&d.rel, hid.REL_WHEEL_HI_RES));
}

/// The characters of a run of key events.
fn typed(s: *console_keys.State, keys: []const [2]i32, out: []u8) []const u8 {
    var n: usize = 0;
    for (keys) |k| {
        if (s.key(@intCast(k[0]), k[1])) |c| {
            out[n] = c;
            n += 1;
        }
    }
    return out[0..n];
}

test "the console's characters of a keyboard's keys: Shift, Caps Lock, Ctrl, the keypad, no character on release" {
    var s: console_keys.State = .{};
    var buf: [16]u8 = undefined;
    // a, then Shift+b, then 1 released.
    try expectEqualSlices(u8, "aB", typed(&s, &.{ .{ 30, 1 }, .{ 30, 0 }, .{ 42, 1 }, .{ 48, 1 }, .{ 48, 0 }, .{ 42, 0 }, .{ 2, 0 } }, &buf));
    // Caps Lock on: letters upper-case, digits as they are; its repeat changes nothing.
    try expectEqualSlices(u8, "C1", typed(&s, &.{ .{ 58, 1 }, .{ 58, 2 }, .{ 58, 0 }, .{ 46, 1 }, .{ 2, 1 } }, &buf));
    _ = typed(&s, &.{ .{ 58, 1 }, .{ 58, 0 } }, &buf);
    // Right Ctrl+c is ETX; a key's repeat gives its character again.
    try expectEqualSlices(u8, "\x03dd", typed(&s, &.{ .{ 97, 1 }, .{ 46, 1 }, .{ 97, 0 }, .{ 32, 1 }, .{ 32, 2 } }, &buf));
    // The keypad: 7, Enter, the slash; a key with no character gives none.
    try expectEqualSlices(u8, "7\n/", typed(&s, &.{ .{ 71, 1 }, .{ 96, 1 }, .{ 98, 1 }, .{ 59, 1 }, .{ 103, 1 } }, &buf));
}
