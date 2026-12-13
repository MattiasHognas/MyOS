//! HID devices in the boot protocol: the keyboards, mice and tablets
//! of the xHCI controller (`xhci.zig`).
//!
//! A boot-protocol device is described by its interface descriptor
//! alone: class 3 (HID), subclass 1, protocol 1 for a keyboard (an
//! eight-byte report: a modifier byte, a reserved byte and six key
//! usages) and protocol 2 for a mouse (buttons, x, y, and a wheel byte
//! when the endpoint's maximum packet size is four). Anything else
//! that speaks HID is kept for its reports: the tablet of a test
//! machine, and the devices a future evdev will want.
//!
//! The keyboard's reports are the state of the keyboard, not events: a
//! press is a usage that is in this report and was not in the last one.
//! Presses become characters for the terminal (`kernel/tty.zig`) just
//! as the PS/2 keyboard's do, with the same US layout and the same
//! modifier handling; the caps lock state is tracked from the caps lock
//! usage, which the report's modifier byte does not carry.
//!
//! The keyboard and the mouse are input devices too
//! (`kernel/input/evdev.zig`), as Linux's `usbhid` makes them: named by
//! the device's strings, each change of a key or a button reported with
//! `MSC_SCAN` and its usage before it, the wheel in 120ths of a notch
//! besides whole ones. The terminal keeps the keyboard's characters.

const std = @import("std");

const xhci = @import("xhci.zig");
const tty = @import("../kernel/tty.zig");
const pmm = @import("../kernel/pmm.zig");
const evdev = @import("../kernel/input/evdev.zig");
const core = @import("../kernel/input/evdev_core.zig");
const keymap = @import("../kernel/input/keymap.zig");

const log = std.log.scoped(.hid);

/// The most devices bound: a keyboard, a mouse and a tablet, with room
/// for a hub's worth more.
const MAX_BOUND: usize = 8;

/// What a bound device turned out to be.
const Kind = enum { keyboard, mouse, generic };

const Bound = struct {
    slot: u8,
    epid: u8,
    kind: Kind,
    /// Its input device; null for a generic one.
    input: ?*evdev.Device = null,
    /// Its mouse reports have a wheel.
    wheel: bool = false,
};

var bound: [MAX_BOUND]Bound = undefined;
var n_bound: usize = 0;

/// True when a boot-protocol keyboard is bound and giving characters to
/// the terminal.
pub var keyboard_ready: bool = false;

/// How many reports a mouse and a generic HID device have given.
pub var mouse_reports: u64 = 0;
pub var generic_reports: u64 = 0;

/// A mouse's latest report: buttons held, and motion since the last
/// one. The evdev will want the whole report; checks want these.
pub var mouse_buttons: u8 = 0;
pub var mouse_dx: i8 = 0;
pub var mouse_dy: i8 = 0;
pub var mouse_wheel: i8 = 0;

/// The latest report of a generic device.
pub var last_generic: [8]u8 = @splat(0);

/// US layout, indexed by HID key usage (usage page 0x07): the character
/// a press gives without Shift. 0: no character. The tables stop at
/// 0x67; usages beyond that are not on a US keyboard.
const normal =
    "\x00\x00\x00\x00" ++
    "abcdefghijklmnopqrstuvwxyz" ++
    "1234567890" ++
    "\n\x1b\x08\t -=[]\\\x00;'`,./" ++
    "\x00" ++ // caps lock
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++ // F1-F10, num lock, scroll lock
    "\x00\x00\x00\x00\x00" ++ // keypad / * - + enter
    "1234567890" ++ // keypad 1-0
    "." ++ // keypad .
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00";

/// The same with Shift held: the letters upper-case, the digits the
/// symbols they stand for.
const shifted =
    "\x00\x00\x00\x00" ++
    "ABCDEFGHIJKLMNOPQRSTUVWXYZ" ++
    "!@#$%^&*()" ++
    "\n\x1b\x08\t -_+{|}\x00:\"~<>?" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++ // caps lock, F1-F10, num lock, scroll lock
    "\x00\x00\x00\x00\x00" ++ // keypad / * - + enter
    "1234567890" ++ // keypad 1-0
    "." ++ // keypad .
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00";

/// Bind every device the controller has: enable a slot per port with
/// something connected, walk its descriptors, configure it, and arm its
/// endpoints. Then the controller's interrupts come on, and reports
/// start arriving through `onReport`.
pub fn start() void {
    xhci.report_handler = onReport;
    for (0..xhci.portCount()) |i| {
        const port: u8 = @intCast(i);
        const portsc = xhci.portStatus(port);
        if (portsc & 1 == 0) continue; // nothing connected
        const speed: u8 = @truncate((portsc >> 10) & 0xF);
        bindPort(port, speed) catch |e| log.warn("port {d}: {s}", .{ port, @errorName(e) });
    }
    xhci.enableInterrupts();
    log.info("{d} device(s) bound", .{n_bound});
}

fn bindPort(port: u8, speed: u8) !void {
    const slot = try xhci.enableSlot();
    try xhci.addressSlot(slot, port, speed, 8);

    // The device descriptor: endpoint 0's real maximum packet size.
    var dev_desc: [18]u8 = undefined;
    if (try xhci.ctrl(slot, .{ 0x80, 0x06, 0x00, 0x01, 0x00, 0x00, 0x12, 0x00 }, &dev_desc) < 18)
        return error.Failed;
    const mps0 = std.mem.readInt(u16, dev_desc[7..9], .little);
    if (mps0 != 8) try xhci.setEp0Mps(slot, mps0);

    // The configuration descriptor, in full.
    const page = pmm.allocZeroed() orelse return error.OutOfMemory;
    defer pmm.free(page);
    const cfg: []u8 = pmm.physToVirt(page)[0..512];
    var head: [9]u8 = undefined;
    if (try xhci.ctrl(slot, .{ 0x80, 0x06, 0x00, 0x02, 0x00, 0x00, 0x09, 0x00 }, &head) < 9)
        return error.Failed;
    const total: usize = @min(std.mem.readInt(u16, head[2..4], .little), cfg.len);
    const strings: []u8 = pmm.physToVirt(page)[2048..4096];
    if (try xhci.ctrl(slot, .{ 0x80, 0x06, 0x00, 0x02, 0x00, 0x00, @truncate(total), @truncate(total >> 8) }, cfg[0..total]) < total)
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
        if (typ == 4) { // interface
            klass = cfg[p + 5];
            sub = cfg[p + 6];
            proto = cfg[p + 7];
            iface = cfg[p + 2];
            saw_iface = true;
        } else if (typ == 5 and saw_iface and klass == 3) { // endpoint
            const attr = cfg[p + 3];
            const addr = cfg[p + 2];
            if ((attr & 3) == 3 and (addr & 0x80) != 0) { // interrupt, in
                const mps = std.mem.readInt(u16, cfg[p + 4 ..][0..2], .little);
                const binterval: u8 = if (len >= 7) cfg[p + 6] else 0;
                const named: Named = .{ .desc = &dev_desc, .port = port, .iface = iface, .strings = strings };
                return bindHid(slot, sub, proto, addr, mps, binterval, speed, cfg[5], &named);
            }
        }
        p += len;
    }
    return error.Failed;
}

fn bindHid(slot: u8, sub: u8, proto: u8, ep_addr: u8, mps: u16, binterval: u8, speed: u8, cfg_value: u8, named: *const Named) !void {
    if (n_bound >= MAX_BOUND) return error.Failed;
    const kind: Kind = if (sub == 1 and proto == 1) .keyboard else if (sub == 1 and proto == 2) .mouse else .generic;

    // Select the configuration, then give the endpoint its context and
    // its first report request.
    _ = try xhci.ctrl(slot, .{ 0x00, 0x09, cfg_value, 0x00, 0x00, 0x00, 0x00, 0x00 }, null);
    const epid: u8 = 2 * (ep_addr & 0x7F) + ((ep_addr >> 7) & 1);
    try xhci.configEp(slot, epid, mps, intervalField(binterval, speed));
    bound[n_bound] = .{ .slot = slot, .epid = epid, .kind = kind, .wheel = mps >= 4 };
    if (kind != .generic) bound[n_bound].input = registerInput(slot, kind, mps >= 4, named);
    n_bound += 1;
    if (kind == .keyboard) keyboard_ready = true;
    log.info("slot {d}: endpoint {x:0>2} is a {s}, {d}-byte reports", .{ slot, ep_addr, @tagName(kind), mps });
}

/// The endpoint context's interval field: the controller polls every
/// 2^field microframes. A high-speed or SuperSpeed interrupt endpoint's
/// bInterval is an exponent already; a full-speed or low-speed one is
/// in frames of eight microframes, rounded up to a power of two, never
/// below eight microframes and never above the controller's limit.
fn intervalField(binterval: u8, speed: u8) u8 {
    const b: u16 = @max(binterval, 1);
    if (speed == 3 or speed == 4) { // high or SuperSpeed
        return @intCast(@min(b - 1, 18));
    }
    // Full-speed or low-speed: bInterval counts frames of eight
    // microframes. Round up to a power of two, never below eight
    // microframes, never above the controller's limit.
    const pows = [8]u16{ 8, 16, 32, 64, 128, 256, 512, 1024 };
    const usf: u16 = @max(b * 8, 8);
    var field: u8 = 3;
    while (pows[field - 3] < usf and field < 10) : (field += 1) {}
    return field;
}

fn onReport(slot: u8, epid: u8, data: []const u8) void {
    for (bound[0..n_bound]) |b| {
        if (b.slot != slot or b.epid != epid) continue;
        switch (b.kind) {
            .keyboard => keyboardReport(data, b.input),
            .mouse => mouseReport(data, b.input),
            .generic => genericReport(data),
        }
        return;
    }
}

/// The keys held down at the last report: a press is a usage that is in
/// this report and was not in that one, and a release is the other way
/// round, which gives no character.
var prev_keys: [6]u8 = @splat(0);
var prev_modifier: u8 = 0;
var caps_lock = false;

fn keyboardReport(data: []const u8, input: ?*evdev.Device) void {
    if (data.len < 8) return;
    const modifier = data[0];
    if (input) |d| reportKeys(d, modifier, data[2..8]);
    const shift = (modifier & ((1 << 1) | (1 << 5))) != 0; // either shift
    const ctrl = (modifier & ((1 << 0) | (1 << 4))) != 0; // either ctrl
    for (data[2..8], prev_keys) |key, was| {
        if (key == 0 or key == was) continue;
        press(key, shift, ctrl);
    }
    if (data[2] != 1) { // (not the keyboard's "too many keys at once")
        prev_keys = data[2..8].*;
        prev_modifier = modifier;
    }
}

fn press(usage: u8, shift: bool, ctrl: bool) void {
    if (usage == 0x39) { // caps lock
        caps_lock = !caps_lock;
        return;
    }
    if (usage >= 0xE1) return; // the modifier usages, whose state the first byte carries
    if (usage >= normal.len) return;
    var c: u8 = normal[usage];
    if (shift) c = shifted[usage];
    if (c == 0) return;
    if (caps_lock and std.ascii.isAlphabetic(c)) c ^= 0x20;
    if (ctrl and std.ascii.isAlphabetic(c)) c &= 0x1F;
    tty.input(c);
}

fn mouseReport(data: []const u8, input: ?*evdev.Device) void {
    mouse_reports += 1;
    if (data.len < 3) return;
    if (input) |d| reportPointer(d, data);
    mouse_buttons = data[0];
    mouse_dx = @bitCast(data[1]);
    mouse_dy = @bitCast(data[2]);
    if (data.len >= 4) mouse_wheel = @bitCast(data[3]);
}

fn genericReport(data: []const u8) void {
    generic_reports += 1;
    const n = @min(data.len, last_generic.len);
    @memcpy(last_generic[0..n], data[0..n]);
}

/// What names a device bound: its device descriptor, its port, the
/// interface, and room for its strings.
const Named = struct {
    desc: *const [18]u8,
    port: u8,
    iface: u8,
    strings: []u8,
};

/// The string `index` of the device in `slot`, in ASCII (US English; a
/// character beyond ASCII is a '?'), into `out`: empty if it has none.
fn stringOf(slot: u8, index: u8, raw: []u8, out: []u8) []const u8 {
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

/// The input device of a keyboard or a mouse just bound, as Linux's
/// `usbhid` names it: "Manufacturer Product" (or "HID vvvv:pppp"), the
/// serial number as its unique name, USB's bus number and the device's
/// IDs and release.
fn registerInput(slot: u8, kind: Kind, wheel: bool, named: *const Named) ?*evdev.Device {
    const d = named.desc;
    var maker_buf: [64]u8 = undefined;
    var product_buf: [64]u8 = undefined;
    var serial_buf: [64]u8 = undefined;
    const maker = stringOf(slot, d[14], named.strings, &maker_buf);
    const product = stringOf(slot, d[15], named.strings, &product_buf);
    const serial = stringOf(slot, d[16], named.strings, &serial_buf);
    const vendor = std.mem.readInt(u16, d[8..10], .little);
    const product_id = std.mem.readInt(u16, d[10..12], .little);
    var name_buf: [130]u8 = undefined;
    const name = if (maker.len == 0 and product.len == 0)
        std.fmt.bufPrint(&name_buf, "HID {x:0>4}:{x:0>4}", .{ vendor, product_id }) catch ""
    else
        std.fmt.bufPrint(&name_buf, "{s}{s}{s}", .{ maker, if (maker.len != 0 and product.len != 0) " " else "", product }) catch "";
    var phys_buf: [32]u8 = undefined;
    const desc = &scratch;
    desc.* = .{
        .name = name,
        .phys = std.fmt.bufPrint(&phys_buf, "usb-xhci-{d}/input{d}", .{ named.port + 1, named.iface }) catch "",
        .uniq = serial,
        .id = .{ .bustype = core.BUS.USB, .vendor = vendor, .product = product_id, .version = std.mem.readInt(u16, d[12..14], .little) },
        .caps = .{},
    };
    const c = &desc.caps;
    c.ev.set(core.EV.KEY);
    c.ev.set(core.EV.MSC);
    c.msc.set(core.MSC_SCAN);
    switch (kind) {
        .keyboard => {
            c.ev.set(core.EV.LED);
            c.ev.set(core.EV.REP);
            for ([_]u16{ core.LED_NUML, core.LED_CAPSL, core.LED_SCROLLL, core.LED_COMPOSE, core.LED_KANA }) |l| c.led.set(l);
            keymap.eachUsageKey(&c.key);
        },
        .mouse => {
            c.ev.set(core.EV.REL);
            for ([_]u16{ core.BTN_LEFT, core.BTN_RIGHT, core.BTN_MIDDLE, core.BTN_SIDE, core.BTN_EXTRA }) |b| c.key.set(b);
            c.rel.set(core.REL_X);
            c.rel.set(core.REL_Y);
            if (wheel) {
                c.rel.set(core.REL_WHEEL);
                c.rel.set(core.REL_WHEEL_HI_RES);
            }
        },
        .generic => return null,
    }
    return evdev.register(desc);
}

/// The description of the device being bound: too big for a kernel
/// stack's frame, and devices are bound one at a time.
var scratch: evdev.Description = undefined;

/// One key usage's change, as `hid-input` reports it: its usage on the
/// keyboard page, then the key.
fn reportKey(d: *evdev.Device, usage: u8, down: bool) void {
    const code = keymap.ofUsage(usage);
    if (code == 0) return;
    evdev.report(d, core.EV.MSC, core.MSC_SCAN, 0x70000 | @as(i32, usage));
    evdev.report(d, core.EV.KEY, code, @intFromBool(down));
}

/// A boot keyboard report's changes against the last one: the modifier
/// bits, then the keys let go, then the keys pressed, then the end.
fn reportKeys(d: *evdev.Device, modifier: u8, keys: *const [6]u8) void {
    if (keys[0] == 1) return; // too many keys at once: nothing known
    const changed = modifier ^ prev_modifier;
    for (0..8) |i| {
        const bit = @as(u8, 1) << @intCast(i);
        if (changed & bit != 0) reportKey(d, 0xE0 + @as(u8, @intCast(i)), modifier & bit != 0);
    }
    for (prev_keys) |was| {
        if (was > 3 and std.mem.indexOfScalar(u8, keys, was) == null) reportKey(d, was, false);
    }
    for (keys) |key| {
        if (key > 3 and std.mem.indexOfScalar(u8, &prev_keys, key) == null) reportKey(d, key, true);
    }
    evdev.sync(d);
}

/// The buttons of the last mouse report.
var prev_buttons: u8 = 0;

/// A boot mouse report: the buttons that changed, each with its usage
/// on the button page, the motion, the wheel (in 120ths of a notch
/// first, then notches), the end.
fn reportPointer(d: *evdev.Device, data: []const u8) void {
    const buttons = data[0];
    const codes = [_]u16{ core.BTN_LEFT, core.BTN_RIGHT, core.BTN_MIDDLE, core.BTN_SIDE, core.BTN_EXTRA };
    for (codes, 0..) |code, i| {
        const bit = @as(u8, 1) << @intCast(i);
        if ((buttons ^ prev_buttons) & bit == 0) continue;
        evdev.report(d, core.EV.MSC, core.MSC_SCAN, 0x90001 + @as(i32, @intCast(i)));
        evdev.report(d, core.EV.KEY, code, @intFromBool(buttons & bit != 0));
    }
    prev_buttons = buttons;
    evdev.report(d, core.EV.REL, core.REL_X, @as(i8, @bitCast(data[1])));
    evdev.report(d, core.EV.REL, core.REL_Y, @as(i8, @bitCast(data[2])));
    if (data.len >= 4) {
        const w: i32 = @as(i8, @bitCast(data[3]));
        evdev.report(d, core.EV.REL, core.REL_WHEEL_HI_RES, w * 120);
        evdev.report(d, core.EV.REL, core.REL_WHEEL, w);
    }
    evdev.sync(d);
}
