//! Host tests for the input devices' core (`src/kernel/input/evdev_core.zig`)
//! and the keyboards' key tables (`src/drivers/keymap.zig`): what a
//! device passes on to its open files and when, the open files' rings as
//! Linux's evdev keeps them (`SYN_DROPPED` on overflow, a type flushed,
//! another clock, masks, a grab, a revoke), the request numbers, and the
//! texts and paths of the devices' directories in `/sys`.

const std = @import("std");
const core = @import("evdev_core");
const keymap = @import("hid").keymap; // (the driver files are one module: hid.zig has the tables)
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const EV = core.EV;
const SYN = core.SYN;

const KEY_A: u16 = 30;
const KEY_B: u16 = 48;

const t0: core.Time = .{ .real = 1_700_000_000 * std.time.ns_per_s + 250 * std.time.ns_per_us, .mono = 5 * std.time.ns_per_s + 7 * std.time.ns_per_us };

fn keyboard(d: *core.Device) void {
    var caps: core.Caps = .{};
    caps.ev.set(EV.KEY);
    caps.ev.set(EV.MSC);
    caps.ev.set(EV.REP);
    caps.msc.set(core.MSC_SCAN);
    keymap.eachScancodeKey(&caps.key);
    d.init(&caps);
}

fn tablet(d: *core.Device) void {
    var caps: core.Caps = .{};
    caps.ev.set(EV.KEY);
    caps.ev.set(EV.ABS);
    caps.key.set(core.BTN_LEFT);
    caps.abs.set(core.ABS_X);
    caps.abs.set(core.ABS_Y);
    caps.absinfo[core.ABS_X] = .{ .maximum = 32767, .fuzz = 4 };
    caps.absinfo[core.ABS_Y] = .{ .maximum = 32767 };
    caps.prop.set(1); // INPUT_PROP_DIRECT
    d.init(&caps);
}

/// An open file on `d` with a ring of its own size.
const Open = struct {
    ring: [256]core.InputEvent = undefined,
    c: core.Client = undefined,

    fn on(o: *Open, d: *core.Device) void {
        o.c = .{ .buffer = o.ring[0..core.bufferSize(&d.caps)] };
        d.attach(&o.c);
    }
};

fn press(d: *core.Device, code: u16, value: i32) void {
    d.handle(EV.MSC, core.MSC_SCAN, code, t0);
    d.handle(EV.KEY, code, value, t0);
    d.handle(EV.SYN, SYN.REPORT, 0, t0);
}

fn expectEvent(c: *core.Client, typ: u16, code: u16, value: i32) !void {
    const ev = c.fetch() orelse return error.TestExpectedEvent;
    try expectEqual(typ, ev.type);
    try expectEqual(code, ev.code);
    try expectEqual(value, ev.value);
}

test "struct input_event and the other structures are Linux's on x86-64" {
    try expectEqual(@as(usize, 24), @sizeOf(core.InputEvent));
    try expectEqual(@as(usize, 0), @offsetOf(core.InputEvent, "sec"));
    try expectEqual(@as(usize, 8), @offsetOf(core.InputEvent, "usec"));
    try expectEqual(@as(usize, 16), @offsetOf(core.InputEvent, "type"));
    try expectEqual(@as(usize, 18), @offsetOf(core.InputEvent, "code"));
    try expectEqual(@as(usize, 20), @offsetOf(core.InputEvent, "value"));
    try expectEqual(@as(usize, 24), @sizeOf(core.AbsInfo));
    try expectEqual(@as(usize, 8), @sizeOf(core.Id));
    try expectEqual(@as(i32, 0x010001), core.VERSION);
}

test "the request numbers are Linux's" {
    try expectEqual(@as(u32, 0x80044501), core.EVIOCGVERSION);
    try expectEqual(@as(u32, 0x80084502), core.EVIOCGID);
    try expectEqual(@as(u32, 0x80084503), core.EVIOCGREP);
    try expectEqual(@as(u32, 0x40044590), core.EVIOCGRAB);
    try expectEqual(@as(u32, 0x40044591), core.EVIOCREVOKE);
    try expectEqual(@as(u32, 0x80104592), core.EVIOCGMASK);
    try expectEqual(@as(u32, 0x40104593), core.EVIOCSMASK);
    try expectEqual(@as(u32, 0x400445a0), core.EVIOCSCLOCKID);
    try expectEqual(@as(u32, 0x81004506), core.EVIOCGNAME(256));
    try expectEqual(@as(u32, 0x80604521), core.EVIOCGBIT(1, 96));
    try expectEqual(@as(u32, 0x80184540), core.EVIOCGABS(0));
    try expectEqual(@as(u32, 0x401845c1), core.EVIOCSABS(1));
    try expectEqual(@as(u32, 0x80604518), core.EVIOCGKEY(96));
    try expectEqual(@as(u32, 0x40304580), core.EVIOCSFF);
}

test "a request is decoded as evdev_do_ioctl looks at it" {
    try expectEqual(core.Request.version, core.decode(core.EVIOCGVERSION));
    try expectEqual(core.Request.clock_id, core.decode(core.EVIOCSCLOCKID));
    try expectEqual(@as(u32, 80), core.decode(core.EVIOCGNAME(80)).name);
    try expectEqual(@as(u32, 4), core.decode(core.EVIOCGPROP(4)).prop);
    const bits = core.decode(core.EVIOCGBIT(EV.KEY, 96)).bits;
    try expectEqual(@as(u8, EV.KEY), bits.type);
    try expectEqual(@as(u32, 96), bits.size);
    try expectEqual(@as(u8, 0), core.decode(core.EVIOCGBIT(0, 4)).bits.type);
    try expectEqual(@as(u8, 0x35), core.decode(core.EVIOCGABS(0x35)).get_abs.axis);
    try expectEqual(@as(u8, 1), core.decode(core.EVIOCSABS(1)).set_abs.axis);
    // Force feedback of any size is its request; its size is checked by
    // the caller.
    try expectEqual(core.Request.set_ff, core.decode(core.ioc(core.IOC_WRITE, 'E', 0x80, 44)));
    // A terminal's request, and a number of no request.
    try expectEqual(core.Request.invalid, core.decode(0x5401));
    try expectEqual(core.Request.invalid, core.decode(core.ioc(core.IOC_READ, 'E', 0x10, 4)));
}

test "a key's packet reaches the open file whole, with the time by its clock" {
    var d: core.Device = .{};
    keyboard(&d);
    var o: Open = .{};
    o.on(&d);
    // Values without their end are kept back.
    d.handle(EV.MSC, core.MSC_SCAN, 0x1e, t0);
    d.handle(EV.KEY, KEY_A, 1, t0);
    try expect(!o.c.readable());
    d.handle(EV.SYN, SYN.REPORT, 0, t0);
    try expect(o.c.readable());
    try expect(o.c.woken);
    const first = o.c.fetch().?;
    try expectEqual(@as(i64, 1_700_000_000), first.sec);
    try expectEqual(@as(i64, 250), first.usec);
    try expectEqual(EV.MSC, first.type);
    try expectEqual(@as(i32, 0x1e), first.value);
    try expectEvent(&o.c, EV.KEY, KEY_A, 1);
    try expectEvent(&o.c, EV.SYN, SYN.REPORT, 0);
    try expectEqual(@as(?core.InputEvent, null), o.c.fetch());
    try expect(d.key.has(KEY_A));
}

test "values that change nothing are dropped, and an empty packet with them" {
    var d: core.Device = .{};
    keyboard(&d);
    var o: Open = .{};
    o.on(&d);
    press(&d, KEY_A, 1);
    while (o.c.fetch()) |_| {}
    // Down again: only the scancode goes, and the packet is passed.
    press(&d, KEY_A, 1);
    try expectEvent(&o.c, EV.MSC, core.MSC_SCAN, KEY_A);
    try expectEvent(&o.c, EV.SYN, SYN.REPORT, 0);
    // The keyboard's own repeat goes on; a key it has not, a type it
    // has not, and an end alone do not.
    d.handle(EV.KEY, KEY_A, 2, t0);
    d.handle(EV.KEY, core.BTN_LEFT, 1, t0);
    d.handle(EV.REL, core.REL_X, 5, t0);
    d.handle(EV.SYN, SYN.REPORT, 0, t0);
    try expectEvent(&o.c, EV.KEY, KEY_A, 2);
    try expectEvent(&o.c, EV.SYN, SYN.REPORT, 0);
    d.handle(EV.SYN, SYN.REPORT, 0, t0);
    try expect(!o.c.readable());
    // KEY_RESERVED never is a key.
    d.handle(EV.KEY, 0, 1, t0);
    d.handle(EV.SYN, SYN.REPORT, 0, t0);
    try expect(!o.c.readable());
}

test "a packet longer than the device's room is ended for it" {
    var d: core.Device = .{};
    keyboard(&d);
    // A keyboard: 8 events a packet (Linux's estimate), room for 10.
    try expectEqual(@as(u32, 8), core.eventsPerPacket(&d.caps));
    try expectEqual(@as(u32, 10), d.max_vals);
    var o: Open = .{};
    o.on(&d);
    const keys = [_]u16{ 16, 17, 18, 19, 20, 21, 22, 23 };
    for (keys) |k| d.handle(EV.KEY, k, 1, t0);
    try expect(o.c.readable());
    for (keys) |k| try expectEvent(&o.c, EV.KEY, k, 1);
    try expectEvent(&o.c, EV.SYN, SYN.REPORT, 0);
}

test "an open file's ring of eight packets, at least 64, a power of two" {
    var d: core.Device = .{};
    keyboard(&d);
    try expectEqual(@as(u32, 64), core.bufferSize(&d.caps));
    var t: core.Device = .{};
    tablet(&t);
    // 1 + 2 axes + 7 = 10 events, 80, so 128.
    try expectEqual(@as(u32, 10), core.eventsPerPacket(&t.caps));
    try expectEqual(@as(u32, 128), core.bufferSize(&t.caps));
}

test "a full ring drops what was unread, and says so with SYN_DROPPED" {
    var d: core.Device = .{};
    keyboard(&d);
    var o: Open = .{};
    o.on(&d);
    // 64 events: 22 packets of three overflow it.
    for (0..22) |i| press(&d, KEY_A, @intCast(1 - i % 2));
    try expect(o.c.readable());
    try expectEvent(&o.c, EV.SYN, SYN.DROPPED, 0);
    // Then what came after: the last packet, the event that overflowed
    // the ring on.
    try expectEvent(&o.c, EV.MSC, core.MSC_SCAN, KEY_A);
    try expectEvent(&o.c, EV.KEY, KEY_A, 0);
    try expectEvent(&o.c, EV.SYN, SYN.REPORT, 0);
    try expectEqual(@as(?core.InputEvent, null), o.c.fetch());
    // And it goes on as before.
    press(&d, KEY_B, 1);
    try expectEvent(&o.c, EV.MSC, core.MSC_SCAN, KEY_B);
    try expectEvent(&o.c, EV.KEY, KEY_B, 1);
    try expectEvent(&o.c, EV.SYN, SYN.REPORT, 0);
}

test "EVIOCGKEY's flush takes the keys out, and the packets left empty" {
    var d: core.Device = .{};
    keyboard(&d);
    var o: Open = .{};
    o.on(&d);
    press(&d, KEY_B, 1);
    d.handle(EV.KEY, KEY_A, 1, t0);
    d.handle(EV.SYN, SYN.REPORT, 0, t0);
    o.c.flushType(EV.KEY);
    // The first packet keeps its scancode; the second had only the key,
    // and goes with its end.
    try expectEvent(&o.c, EV.MSC, core.MSC_SCAN, KEY_B);
    try expectEvent(&o.c, EV.SYN, SYN.REPORT, 0);
    try expectEqual(@as(?core.InputEvent, null), o.c.fetch());
    // A packet of the key alone at the start keeps its end, as Linux's
    // does (its count starts at one).
    d.handle(EV.KEY, KEY_A, 0, t0);
    d.handle(EV.SYN, SYN.REPORT, 0, t0);
    o.c.flushType(EV.KEY);
    try expectEvent(&o.c, EV.SYN, SYN.REPORT, 0);
    try expectEqual(@as(?core.InputEvent, null), o.c.fetch());
}

test "another clock drops what waits, with SYN_DROPPED before the next packet" {
    var d: core.Device = .{};
    keyboard(&d);
    var o: Open = .{};
    o.on(&d);
    press(&d, KEY_A, 1);
    // The same clock: nothing happens.
    o.c.setClock(.realtime, t0);
    try expect(o.c.readable());
    o.c.setClock(.monotonic, t0);
    try expect(!o.c.readable());
    press(&d, KEY_A, 0);
    const dropped = o.c.fetch().?;
    try expectEqual(SYN.DROPPED, dropped.code);
    try expectEqual(@as(i64, 5), dropped.sec);
    try expectEqual(@as(i64, 7), dropped.usec);
    try expectEvent(&o.c, EV.MSC, core.MSC_SCAN, KEY_A);
    try expectEvent(&o.c, EV.KEY, KEY_A, 0);
    // The clock IDs EVIOCSCLOCKID takes.
    try expectEqual(core.Clock.realtime, core.clockOf(0).?);
    try expectEqual(core.Clock.monotonic, core.clockOf(1).?);
    try expectEqual(core.Clock.boottime, core.clockOf(7).?);
    try expectEqual(@as(?core.Clock, null), core.clockOf(4));
}

test "a mask keeps events from one open file, never EV_SYN" {
    var d: core.Device = .{};
    keyboard(&d);
    var masked: Open = .{};
    masked.on(&d);
    var other: Open = .{};
    other.on(&d);
    // Types: all but EV_MSC.
    var ev: core.EvBits = .{};
    ev.set(EV.SYN);
    ev.set(EV.KEY);
    masked.c.masks.set(0, ev.bytes());
    try expectEqualStrings(ev.bytes(), masked.c.masks.bytesOf(0).?);
    press(&d, KEY_A, 1);
    try expectEvent(&masked.c, EV.KEY, KEY_A, 1);
    try expectEvent(&masked.c, EV.SYN, SYN.REPORT, 0);
    try expectEvent(&other.c, EV.MSC, core.MSC_SCAN, KEY_A);
    // Keys: only B.
    var keys: core.KeyBits = .{};
    keys.set(KEY_B);
    masked.c.masks.set(EV.KEY, keys.bytes());
    press(&d, KEY_A, 0);
    try expect(!masked.c.readable());
    press(&d, KEY_B, 1);
    try expectEvent(&masked.c, EV.KEY, KEY_B, 1);
    // A type without masks has none to give.
    try expectEqual(@as(u16, 0), core.maskCount(EV.REP));
    try expectEqual(@as(?[]const u8, null), masked.c.masks.bytesOf(EV.REL));
}

test "a grab gives the device's events to one open file, a revoke none" {
    var d: core.Device = .{};
    keyboard(&d);
    var a: Open = .{};
    a.on(&d);
    var b: Open = .{};
    b.on(&d);
    try d.grabFor(&a.c);
    try testing.expectError(error.Busy, d.grabFor(&b.c));
    try testing.expectError(error.Invalid, d.ungrab(&b.c));
    press(&d, KEY_A, 1);
    try expect(a.c.readable());
    try expect(!b.c.readable());
    try d.ungrab(&a.c);
    try testing.expectError(error.Invalid, d.ungrab(&a.c));
    // Revoked: it gets nothing, and its grab goes.
    try d.grabFor(&a.c);
    d.revoke(&a.c);
    try expectEqual(@as(?*core.Client, null), d.grab);
    while (a.c.fetch()) |_| {}
    press(&d, KEY_A, 0);
    try expect(!a.c.readable());
    try expect(b.c.readable());
    // Closed: taken off, a grab with it.
    try d.grabFor(&b.c);
    d.detach(&b.c);
    try expectEqual(@as(?*core.Client, null), d.grab);
    try expectEqual(&a.c, d.clients.?);
    try expectEqual(@as(?*core.Client, null), a.c.next);
}

test "an absolute axis: its fuzz pulls a value towards the last" {
    try expectEqual(@as(i32, 100), core.defuzz(101, 100, 4));
    try expectEqual(@as(i32, 100), core.defuzz(103, 100, 4));
    try expectEqual(@as(i32, 103), core.defuzz(106, 100, 4));
    try expectEqual(@as(i32, 120), core.defuzz(120, 100, 4));
    try expectEqual(@as(i32, 99), core.defuzz(99, 100, 0));
    var d: core.Device = .{};
    tablet(&d);
    var o: Open = .{};
    o.on(&d);
    d.handle(EV.ABS, core.ABS_X, 1000, t0);
    d.handle(EV.ABS, core.ABS_Y, 2000, t0);
    d.handle(EV.SYN, SYN.REPORT, 0, t0);
    try expectEvent(&o.c, EV.ABS, core.ABS_X, 1000);
    try expectEvent(&o.c, EV.ABS, core.ABS_Y, 2000);
    try expectEvent(&o.c, EV.SYN, SYN.REPORT, 0);
    // The same place again is nothing; within the fuzz too.
    d.handle(EV.ABS, core.ABS_X, 1001, t0);
    d.handle(EV.ABS, core.ABS_Y, 2000, t0);
    d.handle(EV.SYN, SYN.REPORT, 0, t0);
    try expect(!o.c.readable());
    try expectEqual(@as(i32, 1000), d.caps.absinfo[core.ABS_X].value);
}

test "the repeat a device with EV_REP starts with, and changed" {
    var d: core.Device = .{};
    keyboard(&d);
    try expectEqual([2]i32{ 250, 33 }, d.rep);
    var o: Open = .{};
    o.on(&d);
    d.handle(EV.REP, core.REP_DELAY, 500, t0);
    d.handle(EV.REP, core.REP_PERIOD, 33, t0); // unchanged: dropped
    d.handle(EV.SYN, SYN.REPORT, 0, t0);
    try expectEqual([2]i32{ 500, 33 }, d.rep);
    try expectEvent(&o.c, EV.REP, core.REP_DELAY, 500);
    try expectEvent(&o.c, EV.SYN, SYN.REPORT, 0);
}

fn textOf(buf: []u8, attr: core.Attr, info: core.Info) []const u8 {
    var t: core.Text = .{ .buf = buf };
    core.attrText(&t, attr, info);
    return t.text();
}

test "the directory's texts are Linux's" {
    var d: core.Device = .{};
    var caps: core.Caps = .{};
    caps.ev.set(EV.KEY);
    caps.ev.set(EV.REL);
    caps.key.set(core.BTN_LEFT);
    caps.key.set(core.BTN_RIGHT);
    caps.key.set(core.BTN_MIDDLE);
    caps.rel.set(core.REL_X);
    caps.rel.set(core.REL_Y);
    caps.rel.set(core.REL_WHEEL);
    caps.prop.set(0);
    d.init(&caps);
    const info: core.Info = .{
        .index = 2,
        .name = "ImPS/2 Generic Wheel Mouse",
        .phys = "isa0060/serio1/input0",
        .uniq = "",
        .id = .{ .bustype = core.BUS.I8042, .vendor = 2, .product = 5, .version = 0 },
        .caps = &d.caps,
    };
    var buf: [1024]u8 = undefined;
    try expectEqualStrings("ImPS/2 Generic Wheel Mouse\n", textOf(&buf, .name, info));
    try expectEqualStrings("\n", textOf(&buf, .uniq, info));
    try expectEqualStrings("1\n", textOf(&buf, .properties, info));
    try expectEqualStrings("7\n", textOf(&buf, .cap_ev, info));
    try expectEqualStrings("70000 0 0 0 0\n", textOf(&buf, .cap_key, info));
    try expectEqualStrings("103\n", textOf(&buf, .cap_rel, info));
    try expectEqualStrings("0\n", textOf(&buf, .cap_abs, info));
    try expectEqualStrings("0011\n", textOf(&buf, .id_bustype, info));
    try expectEqualStrings("0005\n", textOf(&buf, .id_product, info));
    try expectEqualStrings("13:66\n", textOf(&buf, .event_dev, info));
    try expectEqualStrings("MAJOR=13\nMINOR=66\nDEVNAME=input/event2\n", textOf(&buf, .event_uevent, info));
    const alias = "input:b0011v0002p0005e0000-e0,1,2,k110,111,112,r0,1,8,amlsfw";
    try expectEqualStrings(alias ++ "\n", textOf(&buf, .modalias, info));
    try expectEqualStrings(
        "PRODUCT=11/2/5/0\n" ++
            "NAME=\"ImPS/2 Generic Wheel Mouse\"\n" ++
            "PHYS=\"isa0060/serio1/input0\"\n" ++
            "PROP=1\nEV=7\nKEY=70000 0 0 0 0\nREL=103\n" ++
            "MODALIAS=" ++ alias ++ "\n",
        textOf(&buf, .uevent, info),
    );
}

test "a key map's words are printed from the highest that has a bit" {
    var keys: core.KeyBits = .{};
    keys.set(KEY_A);
    var buf: [256]u8 = undefined;
    var t: core.Text = .{ .buf = &buf };
    core.printBits(&t, &keys.words);
    try expectEqualStrings("40000000", t.text());
    keys.set(core.BTN_LEFT);
    t = .{ .buf = &buf };
    core.printBits(&t, &keys.words);
    try expectEqualStrings("10000 0 0 0 40000000", t.text());
    // A string's length as a request gives it: with its NUL if there is
    // room, cut without one if not.
    try expectEqual(@as(usize, 4), core.stringLength("abc", 80));
    try expectEqual(@as(usize, 2), core.stringLength("abc", 2));
}

test "the input devices' paths in /sys" {
    var buf: [96]u8 = undefined;
    try expectEqual(@as(?core.SysNode, null), try core.sysFind("/sys/block/nvme0n1", 2, &buf));
    try expectEqual(core.SysNode.directory, (try core.sysFind("/sys/devices/virtual/input/input1", 2, &buf)).?);
    try expectEqual(core.SysNode.directory, (try core.sysFind("/sys/devices/virtual/input/input1/event1", 2, &buf)).?);
    try expectEqual(core.SysNode.directory, (try core.sysFind("/sys/devices/virtual/input/input0/capabilities", 2, &buf)).?);
    const file = (try core.sysFind("/sys/devices/virtual/input/input1/id/vendor", 2, &buf)).?.file;
    try expectEqual(core.Attr.id_vendor, file.attr);
    try expectEqual(@as(u8, 1), file.index);
    try expectEqual(core.Attr.event_dev, (try core.sysFind("/sys/devices/virtual/input/input0/event0/dev", 2, &buf)).?.file.attr);
    try expectEqualStrings("../../devices/virtual/input/input1/event1", (try core.sysFind("/sys/class/input/event1", 2, &buf)).?.link);
    try expectEqualStrings("../../devices/virtual/input/input0", (try core.sysFind("/sys/class/input/input0", 2, &buf)).?.link);
    try expectEqualStrings("../../devices/virtual/input/input1/event1", (try core.sysFind("/sys/dev/char/13:65", 2, &buf)).?.link);
    try expectEqualStrings("../../input0", (try core.sysFind("/sys/devices/virtual/input/input0/event0/device", 2, &buf)).?.link);
    try expectEqualStrings("../../../../../class/input", (try core.sysFind("/sys/devices/virtual/input/input0/event0/subsystem", 2, &buf)).?.link);
    try expectEqualStrings("../../../../class/input", (try core.sysFind("/sys/devices/virtual/input/input0/subsystem", 2, &buf)).?.link);
    // Names of nothing: past the devices there are, another device's
    // event device, numbers with a leading 0, other numbers.
    const missing = [_][]const u8{
        "/sys/devices/virtual/input/input2",
        "/sys/devices/virtual/input/input0/event1",
        "/sys/devices/virtual/input/input01",
        "/sys/devices/virtual/input/input0/id/serial",
        "/sys/devices/virtual/input/input0/name/x",
        "/sys/class/input/mouse0",
        "/sys/dev/char/13:63",
        "/sys/dev/char/13:66",
        "/sys/dev/char/1:3",
    };
    for (missing) |p| try testing.expectError(error.NotFound, core.sysFind(p, 2, &buf));
}

fn listing(dir: []const u8, count: usize, out: []u8) []const u8 {
    var at: u64 = 0;
    var n: usize = 0;
    var name: [32]u8 = undefined;
    while (core.sysNext(dir, &at, count, &name)) |e| {
        const s = std.fmt.bufPrint(out[n..], "{s}{s} ", .{ e.name, switch (e.kind) {
            .directory => "/",
            .link => "@",
            .file => "",
        } }) catch unreachable;
        n += s.len;
    }
    return out[0..n];
}

test "the input devices' directories in /sys listed" {
    var buf: [256]u8 = undefined;
    try expectEqualStrings("event0@ input0@ event1@ input1@ ", listing("/sys/class/input", 2, &buf));
    try expectEqualStrings("13:64@ 13:65@ ", listing("/sys/dev/char", 2, &buf));
    try expectEqualStrings("input0/ input1/ ", listing("/sys/devices/virtual/input", 2, &buf));
    try expectEqualStrings(
        "modalias name phys properties uevent uniq capabilities/ id/ event1/ subsystem@ ",
        listing("/sys/devices/virtual/input/input1", 2, &buf),
    );
    try expectEqualStrings("bustype product vendor version ", listing("/sys/devices/virtual/input/input1/id", 2, &buf));
    try expectEqualStrings("abs ev ff key led msc rel snd sw ", listing("/sys/devices/virtual/input/input0/capabilities", 2, &buf));
    try expectEqualStrings("dev uevent device@ subsystem@ ", listing("/sys/devices/virtual/input/input0/event0", 2, &buf));
    try expectEqualStrings("", listing("/sys/devices/virtual/input/input0/event1", 2, &buf));
    try expectEqualStrings("", listing("/sys/class/input", 0, &buf));
}

test "a file's argument in /sys gives its attribute and device back" {
    for (std.enums.values(core.Attr)) |attr| {
        for ([_]u8{ 0, 1, 17, 31 }) |index| {
            const a = core.argOf(attr, index);
            const back = core.attrOf(a.group, a.arg).?;
            try expectEqual(attr, back.attr);
            try expectEqual(index, back.index);
        }
    }
}

test "a PS/2 keyboard's scancodes and a USB keyboard's usages are Linux's key codes" {
    try expectEqual(@as(u16, 1), keymap.ofScancode(0x01, false)); // KEY_ESC
    try expectEqual(@as(u16, KEY_A), keymap.ofScancode(0x1e, false));
    try expectEqual(@as(u16, 87), keymap.ofScancode(0x57, false)); // KEY_F11
    try expectEqual(@as(u16, 97), keymap.ofScancode(0x1d, true)); // KEY_RIGHTCTRL
    try expectEqual(@as(u16, 103), keymap.ofScancode(0x48, true)); // KEY_UP
    try expectEqual(@as(u16, 0), keymap.ofScancode(0x2a, true)); // a fake shift
    try expectEqual(@as(u16, KEY_A), keymap.ofUsage(0x04));
    try expectEqual(@as(u16, 28), keymap.ofUsage(0x28)); // KEY_ENTER
    try expectEqual(@as(u16, 106), keymap.ofUsage(0x4f)); // KEY_RIGHT
    try expectEqual(@as(u16, 29), keymap.ofUsage(0xe0)); // KEY_LEFTCTRL
    try expectEqual(@as(u16, 126), keymap.ofUsage(0xe7)); // KEY_RIGHTMETA
    try expectEqual(@as(u16, 0), keymap.ofUsage(0x01));
    // What a keyboard says it has is what it reports.
    var set: core.KeyBits = .{};
    keymap.eachScancodeKey(&set);
    try expect(set.has(KEY_A) and set.has(97) and set.has(keymap.PAUSE));
    try expect(!set.has(0));
    var usb: core.KeyBits = .{};
    keymap.eachUsageKey(&usb);
    try expect(usb.has(KEY_A) and usb.has(126) and usb.has(106));
}
