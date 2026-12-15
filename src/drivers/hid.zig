//! HID devices in the boot protocol: the keyboards, mice and tablets
//! of the xHCI controller (`xhci.zig`), in the same process.
//!
//! A boot-protocol device is described by its interface descriptor
//! alone: class 3 (HID), subclass 1, protocol 1 for a keyboard (an
//! eight-byte report: a modifier byte, a reserved byte and six key
//! usages) and protocol 2 for a mouse (buttons, x, y, and a wheel byte
//! when the endpoint's maximum packet size is four). Anything else that
//! speaks HID (the tablet of a test machine) is bound and its reports
//! taken, but it is no input device yet: its first report is logged.
//!
//! The keyboard and the mouse are input devices of the kernel's
//! (`/dev/input/event<N>`, through the driver interface's
//! `input_register`), as Linux's `usbhid` makes them: named by the
//! device's strings, each change of a key or a button reported with
//! `MSC_SCAN` and its usage before it, the wheel in 120ths of a notch
//! besides whole ones. The keyboard's reports are the state of the
//! keyboard, not events: a press is a usage that is in this report and
//! was not in the last one. The kernel gives its console the keyboard's
//! characters from the keys reported (`kernel/pcinput.zig`).
//!
//! What turns reports into events (`Keyboard`, `Mouse`) reaches nothing
//! but the sink it is given: tested on the host.

const std = @import("std");
pub const driver = @import("driver.zig");
const xhci = @import("xhci.zig");
pub const keymap = @import("keymap.zig");

/// Event types and codes, as evdev numbers them.
pub const EV_SYN = 0x00;
pub const EV_KEY = 0x01;
pub const EV_REL = 0x02;
pub const EV_MSC = 0x04;
pub const EV_LED = 0x11;
pub const EV_REP = 0x14;
pub const SYN_REPORT = 0;
pub const MSC_SCAN = 4;
pub const REL_X = 0;
pub const REL_Y = 1;
pub const REL_WHEEL = 8;
pub const REL_WHEEL_HI_RES = 11;
pub const BTN_LEFT = 0x110;
pub const BUS_USB = 0x03;
const LEDS = [_]u16{ 0, 1, 2, 3, 4 }; // num, caps and scroll lock, compose, kana
const BUTTONS = [_]u16{ BTN_LEFT, BTN_LEFT + 1, BTN_LEFT + 2, BTN_LEFT + 3, BTN_LEFT + 4 }; // left, right, middle, side, extra

/// The most devices bound: a keyboard, a mouse and a tablet, with room
/// for more.
const MAX_BOUND: usize = 8;

/// What a bound device turned out to be.
pub const Kind = enum { keyboard, mouse, generic };

/// A boot keyboard's reports as events: the keys held at the last
/// report, against which a report's changes are found.
pub const Keyboard = struct {
    prev_keys: [6]u8 = @splat(0),
    prev_modifier: u8 = 0,

    /// A report's changes against the last one: the modifier bits, then
    /// the keys let go, then the keys pressed, then the end. `sink` has
    /// `report(type, code, value)`.
    pub fn report(k: *Keyboard, data: []const u8, sink: anytype) void {
        if (data.len < 8) return;
        const modifier = data[0];
        const keys = data[2..8];
        if (keys[0] == 1) return; // too many keys at once: nothing known
        const changed = modifier ^ k.prev_modifier;
        for (0..8) |i| {
            const bit = @as(u8, 1) << @intCast(i);
            if (changed & bit != 0) key(sink, 0xE0 + @as(u8, @intCast(i)), modifier & bit != 0);
        }
        for (k.prev_keys) |was| {
            if (was > 3 and std.mem.indexOfScalar(u8, keys, was) == null) key(sink, was, false);
        }
        for (keys) |now| {
            if (now > 3 and std.mem.indexOfScalar(u8, &k.prev_keys, now) == null) key(sink, now, true);
        }
        sink.report(EV_SYN, SYN_REPORT, 0);
        k.prev_keys = keys[0..6].*;
        k.prev_modifier = modifier;
    }

    /// One key usage's change, as `hid-input` reports it: its usage on
    /// the keyboard page, then the key.
    fn key(sink: anytype, usage: u8, down: bool) void {
        const code = keymap.ofUsage(usage);
        if (code == 0) return;
        sink.report(EV_MSC, MSC_SCAN, 0x70000 | @as(i32, usage));
        sink.report(EV_KEY, code, @intFromBool(down));
    }
};

/// A boot mouse's reports as events: the buttons of the last report.
pub const Mouse = struct {
    prev_buttons: u8 = 0,

    /// The buttons that changed, each with its usage on the button page,
    /// the motion, the wheel (in 120ths of a notch first, then notches),
    /// the end.
    pub fn report(m: *Mouse, data: []const u8, sink: anytype) void {
        if (data.len < 3) return;
        const buttons = data[0];
        for (BUTTONS, 0..) |code, i| {
            const bit = @as(u8, 1) << @intCast(i);
            if ((buttons ^ m.prev_buttons) & bit == 0) continue;
            sink.report(EV_MSC, MSC_SCAN, 0x90001 + @as(i32, @intCast(i)));
            sink.report(EV_KEY, code, @intFromBool(buttons & bit != 0));
        }
        m.prev_buttons = buttons;
        const dx: i32 = @as(i8, @bitCast(data[1]));
        const dy: i32 = @as(i8, @bitCast(data[2]));
        if (dx != 0) sink.report(EV_REL, REL_X, dx);
        if (dy != 0) sink.report(EV_REL, REL_Y, dy);
        if (data.len >= 4) {
            const w: i32 = @as(i8, @bitCast(data[3]));
            if (w != 0) {
                sink.report(EV_REL, REL_WHEEL_HI_RES, w * 120);
                sink.report(EV_REL, REL_WHEEL, w);
            }
        }
        sink.report(EV_SYN, SYN_REPORT, 0);
    }
};

/// The endpoint context's interval field: the controller polls every
/// 2^field microframes. A high-speed or SuperSpeed interrupt endpoint's
/// bInterval is an exponent already (plus one); a full-speed or
/// low-speed one counts frames of eight microframes, rounded up to a
/// power of two, never below eight microframes and never above the
/// controller's limit.
pub fn intervalField(binterval: u8, speed: u8) u8 {
    const b: u16 = @max(binterval, 1);
    if (speed == 3 or speed == 4) { // high or SuperSpeed
        return @intCast(@min(b - 1, 15));
    }
    const pows = [8]u16{ 8, 16, 32, 64, 128, 256, 512, 1024 };
    const usf: u16 = @max(b * 8, 8);
    var field: u8 = 3;
    while (pows[field - 3] < usf and field < 10) : (field += 1) {}
    return field;
}

/// The bits of an input description's key map, as `keymap` sets them.
const KeyBits = struct {
    words: []u64,
    pub fn set(k: KeyBits, n: usize) void {
        driver.InputDescription.set(k.words, n);
    }
};

/// What a keyboard or a mouse is, as Linux's `usbhid` names it: "Maker
/// Product" (or "HID vvvv:pppp"), the serial number as its unique name,
/// USB's bus number and the device's IDs and release, and what it
/// reports. `desc` is the device descriptor.
pub fn describe(out: *driver.InputDescription, kind: Kind, wheel: bool, desc: *const [18]u8, maker: []const u8, product: []const u8, serial: []const u8, port: u8, iface: u8) void {
    out.* = .{};
    const vendor = std.mem.readInt(u16, desc[8..10], .little);
    const product_id = std.mem.readInt(u16, desc[10..12], .little);
    const name = out.name[0 .. out.name.len - 1];
    _ = if (maker.len == 0 and product.len == 0)
        std.fmt.bufPrint(name, "HID {x:0>4}:{x:0>4}", .{ vendor, product_id }) catch {}
    else
        std.fmt.bufPrint(name, "{s}{s}{s}", .{ maker, if (maker.len != 0 and product.len != 0) " " else "", product }) catch {};
    _ = std.fmt.bufPrint(out.phys[0 .. out.phys.len - 1], "usb-xhci-{d}/input{d}", .{ @as(u16, port) + 1, iface }) catch {};
    const n = @min(serial.len, out.uniq.len - 1);
    @memcpy(out.uniq[0..n], serial[0..n]);
    out.bustype = BUS_USB;
    out.vendor = vendor;
    out.product = product_id;
    out.version = std.mem.readInt(u16, desc[12..14], .little);
    const set = driver.InputDescription.set;
    set(&out.ev, EV_KEY);
    set(&out.ev, EV_MSC);
    set(&out.msc, MSC_SCAN);
    switch (kind) {
        .keyboard => {
            set(&out.ev, EV_LED);
            set(&out.ev, EV_REP);
            for (LEDS) |l| set(&out.led, l);
            keymap.eachUsageKey(KeyBits{ .words = &out.key });
        },
        .mouse => {
            set(&out.ev, EV_REL);
            for (BUTTONS) |b| set(&out.key, b);
            set(&out.rel, REL_X);
            set(&out.rel, REL_Y);
            if (wheel) {
                set(&out.rel, REL_WHEEL);
                set(&out.rel, REL_WHEEL_HI_RES);
            }
        },
        .generic => {},
    }
}

// The devices bound, in the driver's process.

const Bound = struct {
    slot: u8,
    epid: u8,
    kind: Kind,
    /// Its input device; null for a generic one.
    input: ?*anyopaque = null,
    keyboard: Keyboard = .{},
    mouse: Mouse = .{},
    /// Reports taken.
    reports: u64 = 0,
};

var bound: [MAX_BOUND]Bound = undefined;
var n_bound: usize = 0;

/// What is told to the kernel: an input device's events, through the
/// interface.
const Sink = struct {
    dev: ?*anyopaque,
    pub fn report(s: Sink, typ: u16, code: u16, value: i32) void {
        xhci.api.input_report(s.dev, typ, code, value);
    }
};

/// Bind every device the controller has: enable a slot per port with
/// something connected, walk its descriptors, configure it, and arm its
/// endpoints. Reports arrive through `onReport` once the controller's
/// thread runs (`xhci.start`).
pub fn bindAll() void {
    xhci.report_handler = onReport;
    for (0..xhci.portCount()) |i| {
        const port: u8 = @intCast(i);
        const portsc = xhci.portStatus(port);
        if (portsc & 1 == 0) continue; // nothing connected
        const speed: u8 = @truncate((portsc >> 10) & 0xF);
        bindPort(port, speed) catch |e| xhci.logf(.warn, "port {d}: {s}", .{ port + 1, @errorName(e) });
    }
    xhci.logf(.info, "{d} device(s) bound", .{n_bound});
}

/// The configuration descriptor, and the strings of the device being
/// bound: too large for the stack, and devices are bound one at a time.
var cfg_buf: [512]u8 = undefined;
var raw: [256]u8 = undefined;
var description: driver.InputDescription = .{};

fn bindPort(port: u8, speed: u8) !void {
    const slot = try xhci.enableSlot();
    // Endpoint 0's packet size as the speed has it until the device says:
    // 8 at low and full speed, 64 at high, 512 at SuperSpeed.
    const first: u16 = switch (speed) {
        3 => 64,
        4 => 512,
        else => 8,
    };
    try xhci.addressSlot(slot, port, speed, first);

    // The device descriptor: endpoint 0's real maximum packet size.
    var dev_desc: [18]u8 = undefined;
    if (try xhci.ctrl(slot, .{ 0x80, 0x06, 0x00, 0x01, 0x00, 0x00, 0x12, 0x00 }, &dev_desc) < 18)
        return error.Failed;
    // (At SuperSpeed the descriptor gives it as a power of two.)
    const mps0: u16 = if (speed == 4) @as(u16, 1) << @intCast(@min(dev_desc[7], 9)) else dev_desc[7];
    if (mps0 != first and mps0 != 0) try xhci.setEp0Mps(slot, mps0);

    // The configuration descriptor, in full.
    var head: [9]u8 = undefined;
    if (try xhci.ctrl(slot, .{ 0x80, 0x06, 0x00, 0x02, 0x00, 0x00, 0x09, 0x00 }, &head) < 9)
        return error.Failed;
    const total: usize = @min(std.mem.readInt(u16, head[2..4], .little), cfg_buf.len);
    const cfg = cfg_buf[0..total];
    if (try xhci.ctrl(slot, .{ 0x80, 0x06, 0x00, 0x02, 0x00, 0x00, @truncate(total), @truncate(total >> 8) }, cfg) < total)
        return error.Failed;

    // Walk the descriptors: the configuration's interfaces, and the
    // interrupt-in endpoint of the first HID interface.
    var p: usize = 9;
    var klass: u8 = 0;
    var sub: u8 = 0;
    var proto: u8 = 0;
    var iface: u8 = 0;
    var saw_iface = false;
    while (p + 2 <= total) {
        const len = cfg[p];
        const typ = cfg[p + 1];
        if (len < 2 or p + len > total) break;
        if (typ == 4 and len >= 9) { // interface
            klass = cfg[p + 5];
            sub = cfg[p + 6];
            proto = cfg[p + 7];
            iface = cfg[p + 2];
            saw_iface = true;
        } else if (typ == 5 and len >= 7 and saw_iface and klass == 3) { // endpoint
            const attr = cfg[p + 3];
            const addr = cfg[p + 2];
            if ((attr & 3) == 3 and (addr & 0x80) != 0) { // interrupt, in
                const mps = std.mem.readInt(u16, cfg[p + 4 ..][0..2], .little) & 0x7FF;
                return bindHid(slot, sub, proto, addr, mps, cfg[p + 6], speed, cfg[5], &dev_desc, port, iface);
            }
        }
        p += len;
    }
    return error.NoHidInterface;
}

fn bindHid(slot: u8, sub: u8, proto: u8, ep_addr: u8, mps: u16, binterval: u8, speed: u8, cfg_value: u8, dev_desc: *const [18]u8, port: u8, iface: u8) !void {
    if (n_bound >= MAX_BOUND) return error.Failed;
    const kind: Kind = if (sub == 1 and proto == 1) .keyboard else if (sub == 1 and proto == 2) .mouse else .generic;

    // Select the configuration, then give the endpoint its context and
    // its first report request.
    _ = try xhci.ctrl(slot, .{ 0x00, 0x09, cfg_value, 0x00, 0x00, 0x00, 0x00, 0x00 }, null);
    const b = &bound[n_bound];
    b.* = .{ .slot = slot, .epid = 2 * (ep_addr & 0x7F) + ((ep_addr >> 7) & 1), .kind = kind };
    if (kind != .generic) {
        var maker_buf: [64]u8 = undefined;
        var product_buf: [64]u8 = undefined;
        var serial_buf: [64]u8 = undefined;
        const maker = stringOf(slot, dev_desc[14], &maker_buf);
        const product = stringOf(slot, dev_desc[15], &product_buf);
        const serial = stringOf(slot, dev_desc[16], &serial_buf);
        describe(&description, kind, mps >= 4, dev_desc, maker, product, serial, port, iface);
        b.input = xhci.api.input_register(&description) orelse return error.NoInputDevice;
    }
    // The endpoint armed only once its reports have somewhere to go.
    try xhci.configEp(slot, b.epid, mps, intervalField(binterval, speed));
    n_bound += 1;
    xhci.logf(.info, "slot {d}: endpoint {x:0>2} is a {s}, {d}-byte reports", .{ slot, ep_addr, @tagName(kind), mps });
}

/// The string `index` of the device in `slot`, in ASCII (US English; a
/// character beyond ASCII is a '?'), into `out`: empty if it has none.
fn stringOf(slot: u8, index: u8, out: []u8) []const u8 {
    if (index == 0) return "";
    const got = xhci.ctrl(slot, .{ 0x80, 0x06, index, 0x03, 0x09, 0x04, 0xFF, 0x00 }, raw[0..255]) catch return "";
    if (got < 2) return "";
    const len = @min(raw[0], got) & ~@as(usize, 1);
    var n: usize = 0;
    var at: usize = 2;
    while (at + 1 < len and n < out.len) : (at += 2) {
        const c = std.mem.readInt(u16, raw[at..][0..2], .little);
        out[n] = if (c >= 0x20 and c < 0x7F) @intCast(c) else '?';
        n += 1;
    }
    return std.mem.trimEnd(u8, out[0..n], " ");
}

fn onReport(slot: u8, epid: u8, data: []const u8) void {
    for (bound[0..n_bound]) |*b| {
        if (b.slot != slot or b.epid != epid) continue;
        b.reports += 1;
        const sink: Sink = .{ .dev = b.input };
        switch (b.kind) {
            .keyboard => b.keyboard.report(data, sink),
            .mouse => b.mouse.report(data, sink),
            .generic => if (b.reports == 1)
                xhci.logf(.info, "slot {d}: a report of {d} bytes from a HID device that is no keyboard or mouse", .{ slot, data.len }),
        }
        return;
    }
}
