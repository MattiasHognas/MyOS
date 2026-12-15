//! `/test/evdev`: input devices as a program sees them, through
//! `/dev/input/event<n>` as libevdev and libinput use it.
//!
//! Without arguments, on the PS/2 keyboard (events written into it, as
//! Linux's evdev takes them) and the PS/2 mouse: the node (character
//! device 13:64 and on, root's, 0600), the `EVIOC*` requests (version,
//! IDs, names, bit maps, properties, the repeat, key state that flushes
//! the keys waiting, masks, a grab, the clock, a revoke) and their
//! errors, reads (`EINVAL` for less than an event, `EAGAIN` with nothing,
//! `SYN_DROPPED` after an overflow), `poll` and `epoll`, a descriptor
//! open for reading or writing only, `/proc/self/fd`, and the device's
//! directory in `/sys` with the links to it.
//!
//! With `injected`, for the `input` scenario: the PS/2 keyboard and
//! mouse and the virtio keyboard and tablet open, then
//! `MYOS_INPUT_INJECT` printed, and the keys, clicks and moves the host
//! injects then read from all four, each printed as evtest prints it,
//! until all have come (`MYOS_INPUT_SEEN`); then how long the keys the
//! host sends to the two keyboards take to reach it (`latency`).
//!
//! With `usb-latency`, for the `usb` scenario: the same for the USB
//! keyboard alone, once `MYOS_USB_LATENCY` is printed (`usbLatency`).
//!
//! Exits with 0, or with the number of the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;
const O = abi.O;
const S = abi.S;
const POLL = abi.POLL;
const EPOLL = abi.EPOLL;

fn expect(ok: bool, check: u64) void {
    if (!ok) {
        lib.print("evdev: check {d} failed\n", .{check});
        lib.exit(check);
    }
}

const Event = extern struct { sec: i64, usec: i64, type: u16, code: u16, value: i32 };

const EV_SYN = 0;
const EV_KEY = 1;
const EV_REL = 2;
const EV_ABS = 3;
const EV_MSC = 4;
const EV_REP = 0x14;
const SYN_REPORT = 0;
const SYN_DROPPED = 3;
const KEY_A = 30;
const KEY_B = 48;
const BTN_LEFT = 0x110;
const REL_X = 0;
const REL_Y = 1;
const ABS_X = 0;
const ABS_Y = 1;

fn ioc(dir: u32, nr: u8, size: u32) u64 {
    return @as(u64, dir) << 30 | @as(u64, size) << 16 | @as(u64, 'E') << 8 | nr;
}
const R = 2;
const W = 1;
const EVIOCGVERSION = ioc(R, 0x01, 4);
const EVIOCGID = ioc(R, 0x02, 8);
const EVIOCGREP = ioc(R, 0x03, 8);
const EVIOCGRAB = ioc(W, 0x90, 4);
const EVIOCREVOKE = ioc(W, 0x91, 4);
const EVIOCGMASK = ioc(R, 0x92, 16);
const EVIOCSMASK = ioc(W, 0x93, 16);
const EVIOCSCLOCKID = ioc(W, 0xa0, 4);
fn EVIOCGNAME(len: u32) u64 {
    return ioc(R, 0x06, len);
}
fn EVIOCGPHYS(len: u32) u64 {
    return ioc(R, 0x07, len);
}
fn EVIOCGUNIQ(len: u32) u64 {
    return ioc(R, 0x08, len);
}
fn EVIOCGPROP(len: u32) u64 {
    return ioc(R, 0x09, len);
}
fn EVIOCGKEY(len: u32) u64 {
    return ioc(R, 0x18, len);
}
fn EVIOCGBIT(typ: u8, len: u32) u64 {
    return ioc(R, 0x20 + typ, len);
}
fn EVIOCGABS(abs: u8) u64 {
    return ioc(R, 0x40 + abs, 24);
}

const Mask = extern struct { type: u32, codes_size: u32, codes_ptr: u64 };

fn ioctl(fd: u64, request: u64, arg: u64) u64 {
    return lib.syscall(Sys.ioctl, fd, request, arg);
}

fn open(path: [*:0]const u8, flags: u64) u64 {
    return lib.syscall(Sys.open, @intFromPtr(path), flags, 0);
}

fn writeEvents(fd: u64, events: []const Event) u64 {
    return lib.syscall(Sys.write, fd, @intFromPtr(events.ptr), events.len * @sizeOf(Event));
}

fn ev(typ: u16, code: u16, value: i32) Event {
    return .{ .sec = 0, .usec = 0, .type = typ, .code = code, .value = value };
}

/// A key's packet, as a program injects one.
fn key(fd: u64, code: u16, value: i32) u64 {
    return writeEvents(fd, &.{ ev(EV_KEY, code, value), ev(EV_SYN, SYN_REPORT, 0) });
}

fn readEvents(fd: u64, out: []Event) u64 {
    return lib.syscall(Sys.read, fd, @intFromPtr(out.ptr), out.len * @sizeOf(Event));
}

fn bit(bytes: []const u8, n: usize) bool {
    return bytes[n / 8] & (@as(u8, 1) << @intCast(n % 8)) != 0;
}

fn pollOne(fd: u64, events: i16, timeout_ms: i64) i16 {
    var pfd: abi.PollFd = .{ .fd = @intCast(fd), .events = events, .revents = 0 };
    const n = lib.syscall(Sys.poll, @intFromPtr(&pfd), 1, @bitCast(timeout_ms));
    return if (n == 1) pfd.revents else 0;
}

var path_buf: [96:0]u8 = undefined;

fn pathOf(comptime fmt: []const u8, args: anytype) [*:0]const u8 {
    return (std.fmt.bufPrintSentinel(&path_buf, fmt, args, 0) catch unreachable).ptr;
}

var text_buf: [512]u8 = undefined;

/// The text of the file at `path`, or null.
fn readText(path: [*:0]const u8) ?[]const u8 {
    const fd = open(path, O.RDONLY);
    if (lib.isError(fd)) return null;
    defer _ = lib.close(fd);
    const n = lib.read(fd, &text_buf);
    if (lib.isError(n)) return null;
    return text_buf[0..n];
}

fn readlink(path: [*:0]const u8) ?[]const u8 {
    const n = lib.syscall(Sys.readlink, @intFromPtr(path), @intFromPtr(&text_buf), text_buf.len);
    if (lib.isError(n)) return null;
    return text_buf[0..n];
}

/// The `d_type` the directory `dir` gives `name`, or 255 if not listed.
fn listedType(dir: [*:0]const u8, name: []const u8) u8 {
    const fd = open(dir, O.RDONLY | O.DIRECTORY);
    if (lib.isError(fd)) return 255;
    defer _ = lib.close(fd);
    var dents: [2048]u8 align(8) = undefined;
    while (true) {
        const n = lib.syscall(Sys.getdents64, fd, @intFromPtr(&dents), dents.len);
        if (lib.isError(n) or n == 0) return 255;
        var at: usize = 0;
        while (at < n) {
            const reclen = std.mem.readInt(u16, dents[at + 16 ..][0..2], .little);
            if (std.mem.eql(u8, std.mem.sliceTo(dents[at + 19 .. at + reclen], 0), name)) return dents[at + 18];
            at += reclen;
        }
    }
}

/// The event device whose name is `name`: its number, or null.
fn find(name: []const u8) ?u32 {
    var i: u32 = 0;
    while (i < 32) : (i += 1) {
        const fd = open(pathOf("/dev/input/event{d}", .{i}), O.RDONLY | O.NONBLOCK);
        if (lib.isError(fd)) continue;
        defer _ = lib.close(fd);
        var buf: [128]u8 = undefined;
        const n = ioctl(fd, EVIOCGNAME(buf.len), @intFromPtr(&buf));
        if (lib.isError(n) or n == 0) continue;
        if (std.mem.eql(u8, buf[0 .. n - 1], name)) return i;
    }
    return null;
}

const KEYBOARD = "AT Translated Set 2 keyboard";

pub fn main() noreturn {
    const args = lib.argv();
    if (args.len > 1 and std.mem.eql(u8, std.mem.sliceTo(args[1], 0), "injected")) injected();
    if (args.len > 1 and std.mem.eql(u8, std.mem.sliceTo(args[1], 0), "usb-latency")) usbLatency();

    const k = find(KEYBOARD) orelse lib.exit(1);
    // The node: Linux's numbers, root's alone as its devtmpfs makes it.
    var st: abi.Stat = undefined;
    expect(lib.syscall(Sys.stat, @intFromPtr(pathOf("/dev/input/event{d}", .{k})), @intFromPtr(&st), 0) == 0, 2);
    const minor = 64 + k;
    expect(st.mode == S.IFCHR | 0o600 and st.rdev == (minor & 0xff) | (13 << 8) and st.uid == 0 and st.gid == 0, 3);
    expect(listedType("/dev/input", std.mem.sliceTo(pathOf("event{d}", .{k}), 0)) == abi.DT.CHR, 4);

    const fd = open(pathOf("/dev/input/event{d}", .{k}), O.RDWR | O.NONBLOCK | O.CLOEXEC);
    expect(!lib.isError(fd), 5);

    // Who it is.
    var version: i32 = 0;
    expect(ioctl(fd, EVIOCGVERSION, @intFromPtr(&version)) == 0 and version == 0x010001, 6);
    var id: [4]u16 = undefined;
    expect(ioctl(fd, EVIOCGID, @intFromPtr(&id)) == 0, 7);
    expect(id[0] == 0x11 and id[1] == 1 and id[2] == 1 and id[3] == 0xab41, 8);
    var name: [128]u8 = undefined;
    expect(ioctl(fd, EVIOCGNAME(name.len), @intFromPtr(&name)) == KEYBOARD.len + 1 and name[KEYBOARD.len] == 0, 9);
    // Cut at the buffer, without its NUL.
    @memset(&name, 0xaa);
    expect(ioctl(fd, EVIOCGNAME(5), @intFromPtr(&name)) == 5 and std.mem.eql(u8, name[0..5], "AT Tr") and name[5] == 0xaa, 10);
    const phys = "isa0060/serio0/input0";
    expect(ioctl(fd, EVIOCGPHYS(name.len), @intFromPtr(&name)) == phys.len + 1 and std.mem.eql(u8, name[0..phys.len], phys), 11);
    expect(ioctl(fd, EVIOCGUNIQ(name.len), @intFromPtr(&name)) == lib.err(.NOENT), 12);

    // What it has: SYN, KEY, MSC, LED and REP; keys; no axes.
    var bits: [96]u8 = @splat(0);
    expect(ioctl(fd, EVIOCGBIT(0, 4), @intFromPtr(&bits)) == 4, 13);
    expect(std.mem.readInt(u32, bits[0..4], .little) == 0x120013, 14);
    expect(ioctl(fd, EVIOCGBIT(EV_KEY, 96), @intFromPtr(&bits)) == 96 and bit(&bits, KEY_A) and !bit(&bits, 0), 15);
    @memset(&bits, 0xff);
    expect(ioctl(fd, EVIOCGBIT(EV_ABS, 8), @intFromPtr(&bits)) == 8 and std.mem.allEqual(u8, bits[0..8], 0), 16);
    expect(ioctl(fd, EVIOCGBIT(EV_REP, 8), @intFromPtr(&bits)) == lib.err(.INVAL), 17);
    expect(ioctl(fd, EVIOCGPROP(4), @intFromPtr(&bits)) == 4 and std.mem.allEqual(u8, bits[0..4], 0), 18);
    var absinfo: [6]i32 = undefined;
    expect(ioctl(fd, EVIOCGABS(ABS_X), @intFromPtr(&absinfo)) == lib.err(.INVAL), 19);
    var rep: [2]i32 = undefined;
    expect(ioctl(fd, EVIOCGREP, @intFromPtr(&rep)) == 0 and rep[0] == 250 and rep[1] == 33, 20);
    // A terminal's request is none of its: EINVAL, as evdev answers it.
    var termios: abi.Termios = undefined;
    expect(ioctl(fd, 0x5401, @intFromPtr(&termios)) == lib.err(.INVAL), 21);
    expect(lib.syscall(Sys.fcntl, fd, 3, 0) == O.RDWR | O.NONBLOCK, 22); // F_GETFL

    // Reads: whole events only; nothing yet.
    var out: [256]Event = undefined;
    expect(lib.syscall(Sys.read, fd, @intFromPtr(&out), 10) == lib.err(.INVAL), 23);
    expect(readEvents(fd, out[0..1]) == lib.err(.AGAIN), 24);
    expect(pollOne(fd, POLL.IN | POLL.OUT, 0) == POLL.OUT, 25);

    // A key written in: read back whole, stamped by the real-time clock.
    var now: [2]i64 = undefined;
    _ = lib.syscall(Sys.clock_gettime, abi.CLOCK.REALTIME, @intFromPtr(&now), 0);
    expect(key(fd, KEY_A, 1) == 2 * @sizeOf(Event), 26);
    expect(lib.syscall(Sys.write, fd, @intFromPtr(&out), 10) == lib.err(.INVAL), 27);
    expect(pollOne(fd, POLL.IN | POLL.OUT, 0) == POLL.IN | POLL.OUT, 28);
    expect(readEvents(fd, &out) == 2 * @sizeOf(Event), 29);
    expect(out[0].type == EV_KEY and out[0].code == KEY_A and out[0].value == 1, 30);
    expect(out[1].type == EV_SYN and out[1].code == SYN_REPORT, 31);
    expect(out[0].sec >= now[0] and out[0].sec <= now[0] + 5 and out[0].usec >= 0 and out[0].usec < 1_000_000, 32);
    // Down again is no change: nothing to read.
    expect(key(fd, KEY_A, 1) == 2 * @sizeOf(Event) and readEvents(fd, &out) == lib.err(.AGAIN), 33);

    // The keys down, and what waits of them flushed: what is read after
    // is the change from the state given.
    expect(ioctl(fd, EVIOCGKEY(96), @intFromPtr(&bits)) == 96 and bit(&bits, KEY_A), 34);
    expect(key(fd, KEY_A, 0) == 2 * @sizeOf(Event), 35);
    expect(ioctl(fd, EVIOCGKEY(96), @intFromPtr(&bits)) == 96 and !bit(&bits, KEY_A), 36);
    expect(readEvents(fd, &out) == @sizeOf(Event) and out[0].type == EV_SYN, 37);

    // epoll: ready with a packet.
    const ep = lib.syscall(Sys.epoll_create1, EPOLL.CLOEXEC, 0, 0);
    expect(!lib.isError(ep), 38);
    var eev: abi.EpollEvent = .{ .events = EPOLL.IN, .data = 7 };
    expect(lib.syscall6(Sys.epoll_ctl, ep, EPOLL.CTL_ADD, fd, @intFromPtr(&eev), 0, 0) == 0, 39);
    var got: [2]abi.EpollEvent = undefined;
    expect(lib.syscall6(Sys.epoll_wait, ep, @intFromPtr(&got), 2, 0, 0, 0) == 0, 40);
    expect(key(fd, KEY_B, 1) == 2 * @sizeOf(Event), 41);
    expect(lib.syscall6(Sys.epoll_wait, ep, @intFromPtr(&got), 2, 1000, 0, 0) == 1 and got[0].data == 7 and got[0].events & EPOLL.IN != 0, 42);
    expect(readEvents(fd, &out) == 2 * @sizeOf(Event), 43);
    _ = lib.close(ep);

    // More than its ring holds (64 events for a keyboard): what was not
    // read is dropped, and the reader is told so first.
    var many: [160]Event = undefined;
    for (0..40) |i| {
        many[4 * i] = ev(EV_KEY, KEY_B, 0);
        many[4 * i + 1] = ev(EV_SYN, SYN_REPORT, 0);
        many[4 * i + 2] = ev(EV_KEY, KEY_B, 1);
        many[4 * i + 3] = ev(EV_SYN, SYN_REPORT, 0);
    }
    expect(writeEvents(fd, &many) == many.len * @sizeOf(Event), 44);
    const n = readEvents(fd, &out);
    expect(!lib.isError(n) and n > 0 and n < 64 * @sizeOf(Event), 45);
    expect(out[0].type == EV_SYN and out[0].code == SYN_DROPPED, 46);
    const last = out[n / @sizeOf(Event) - 1];
    expect(last.type == EV_SYN and last.code == SYN_REPORT and out[n / @sizeOf(Event) - 2].value == 1, 47);
    expect(key(fd, KEY_B, 0) == 2 * @sizeOf(Event) and readEvents(fd, &out) == 2 * @sizeOf(Event), 48);

    // Another clock: the monotonic one, IDs Linux has not refused.
    var clock_id: u32 = 4;
    expect(ioctl(fd, EVIOCSCLOCKID, @intFromPtr(&clock_id)) == lib.err(.INVAL), 49);
    clock_id = 1;
    expect(ioctl(fd, EVIOCSCLOCKID, @intFromPtr(&clock_id)) == 0, 50);
    _ = lib.syscall(Sys.clock_gettime, abi.CLOCK.MONOTONIC, @intFromPtr(&now), 0);
    expect(key(fd, KEY_A, 1) == 2 * @sizeOf(Event) and readEvents(fd, &out) == 2 * @sizeOf(Event), 51);
    expect(out[0].sec >= now[0] and out[0].sec <= now[0] + 5, 52);
    clock_id = 0;
    expect(ioctl(fd, EVIOCSCLOCKID, @intFromPtr(&clock_id)) == 0, 53);

    // Masks: none set gives every bit; only EV_SYN kept leaves nothing to
    // read of a key; a type without masks is passed over in setting and
    // refused in asking.
    var mask_bytes: [8]u8 = @splat(0);
    var mask: Mask = .{ .type = EV_KEY, .codes_size = 8, .codes_ptr = @intFromPtr(&mask_bytes) };
    expect(ioctl(fd, EVIOCGMASK, @intFromPtr(&mask)) == 0 and std.mem.allEqual(u8, &mask_bytes, 0xff), 54);
    mask_bytes = .{ 1, 0, 0, 0, 0, 0, 0, 0 };
    mask = .{ .type = 0, .codes_size = 4, .codes_ptr = @intFromPtr(&mask_bytes) };
    expect(ioctl(fd, EVIOCSMASK, @intFromPtr(&mask)) == 0, 55);
    expect(key(fd, KEY_A, 0) == 2 * @sizeOf(Event) and readEvents(fd, &out) == lib.err(.AGAIN), 56);
    mask_bytes = @splat(0xaa);
    expect(ioctl(fd, EVIOCGMASK, @intFromPtr(&mask)) == 0 and mask_bytes[0] == 1 and mask_bytes[1] == 0 and mask_bytes[4] == 0xaa, 57);
    mask.type = EV_REP;
    expect(ioctl(fd, EVIOCSMASK, @intFromPtr(&mask)) == 0 and ioctl(fd, EVIOCGMASK, @intFromPtr(&mask)) == lib.err(.INVAL), 58);
    mask_bytes = @splat(0xff);
    mask = .{ .type = 0, .codes_size = 4, .codes_ptr = @intFromPtr(&mask_bytes) };
    expect(ioctl(fd, EVIOCSMASK, @intFromPtr(&mask)) == 0, 59);

    // A grab: the device's events to the one open file alone.
    const other = open(pathOf("/dev/input/event{d}", .{k}), O.RDWR | O.NONBLOCK);
    expect(!lib.isError(other), 60);
    expect(ioctl(fd, EVIOCGRAB, 1) == 0, 61);
    expect(ioctl(other, EVIOCGRAB, 1) == lib.err(.BUSY) and ioctl(other, EVIOCGRAB, 0) == lib.err(.INVAL), 62);
    expect(key(other, KEY_A, 1) == 2 * @sizeOf(Event), 63);
    expect(readEvents(fd, &out) == 2 * @sizeOf(Event) and readEvents(other, &out) == lib.err(.AGAIN), 64);
    expect(ioctl(fd, EVIOCGRAB, 0) == 0 and ioctl(fd, EVIOCGRAB, 0) == lib.err(.INVAL), 65);
    expect(key(fd, KEY_A, 0) == 2 * @sizeOf(Event), 66);
    expect(readEvents(fd, &out) == 2 * @sizeOf(Event) and readEvents(other, &out) == 2 * @sizeOf(Event), 67);

    // Revoked: nothing more, an error for everything, hung up to poll.
    expect(ioctl(other, EVIOCREVOKE, 1) == lib.err(.INVAL), 68);
    expect(ioctl(other, EVIOCREVOKE, 0) == 0, 69);
    expect(readEvents(other, &out) == lib.err(.NODEV) and key(other, KEY_A, 1) == lib.err(.NODEV), 70);
    expect(ioctl(other, EVIOCGVERSION, @intFromPtr(&version)) == lib.err(.NODEV), 71);
    expect(pollOne(other, POLL.IN | POLL.OUT, 0) == POLL.HUP | POLL.ERR, 72);
    expect(readEvents(fd, &out) == lib.err(.AGAIN), 73); // the other's write never came
    _ = lib.close(other);

    // Open for one direction only.
    const ro = open(pathOf("/dev/input/event{d}", .{k}), O.RDONLY | O.NONBLOCK);
    expect(!lib.isError(ro) and key(ro, KEY_A, 1) == lib.err(.BADF) and lib.syscall(Sys.fcntl, ro, 3, 0) == O.RDONLY | O.NONBLOCK, 74);
    _ = lib.close(ro);
    const wo = open(pathOf("/dev/input/event{d}", .{k}), O.WRONLY | O.NONBLOCK);
    expect(!lib.isError(wo) and readEvents(wo, &out) == lib.err(.BADF), 75);
    _ = lib.close(wo);

    // `/proc/self/fd` names its node.
    const link = readlink(pathOf("/proc/self/fd/{d}", .{fd})) orelse lib.exit(76);
    var want_buf: [32]u8 = undefined;
    expect(std.mem.eql(u8, link, std.fmt.bufPrint(&want_buf, "/dev/input/event{d}", .{k}) catch unreachable), 76);
    _ = lib.close(fd);

    sysDirectory(k);
    mouse();
    lib.exit(0);
}

/// The keyboard's directory in `/sys`, and the links to it.
fn sysDirectory(k: u32) void {
    var want: [96]u8 = undefined;
    const target = readlink(pathOf("/sys/class/input/event{d}", .{k})) orelse lib.exit(80);
    expect(std.mem.eql(u8, target, std.fmt.bufPrint(&want, "../../devices/virtual/input/input{d}/event{d}", .{ k, k }) catch unreachable), 80);
    expect(listedType("/sys/class/input", std.mem.sliceTo(pathOf("event{d}", .{k}), 0)) == abi.DT.LNK, 81);
    expect(listedType("/sys/class/input", std.mem.sliceTo(pathOf("input{d}", .{k}), 0)) == abi.DT.LNK, 82);
    const name = readText(pathOf("/sys/class/input/event{d}/device/name", .{k})) orelse lib.exit(83);
    expect(std.mem.eql(u8, name, KEYBOARD ++ "\n"), 83);
    const dev = readText(pathOf("/sys/dev/char/13:{d}/dev", .{64 + k})) orelse lib.exit(84);
    expect(std.mem.eql(u8, dev, std.fmt.bufPrint(&want, "13:{d}\n", .{64 + k}) catch unreachable), 84);
    const uevent = readText(pathOf("/sys/class/input/event{d}/uevent", .{k})) orelse lib.exit(85);
    expect(std.mem.indexOf(u8, uevent, std.fmt.bufPrint(&want, "MAJOR=13\nMINOR={d}\nDEVNAME=input/event{d}\n", .{ 64 + k, k }) catch unreachable) != null, 85);
    const caps = readText(pathOf("/sys/class/input/input{d}/capabilities/ev", .{k})) orelse lib.exit(86);
    expect(std.mem.eql(u8, caps, "120013\n"), 86);
    const bus = readText(pathOf("/sys/class/input/input{d}/id/bustype", .{k})) orelse lib.exit(87);
    expect(std.mem.eql(u8, bus, "0011\n"), 87);
    const alias = readText(pathOf("/sys/devices/virtual/input/input{d}/modalias", .{k})) orelse lib.exit(88);
    expect(std.mem.startsWith(u8, alias, "input:b0011v0001p0001eAB41-e0,1,4,11,14,k"), 88);
    const props = readText(pathOf("/sys/class/input/input{d}/uevent", .{k})) orelse lib.exit(89);
    expect(std.mem.startsWith(u8, props, "PRODUCT=11/1/1/ab41\nNAME=\"" ++ KEYBOARD ++ "\"\n") and std.mem.indexOf(u8, props, "\nEV=120013\n") != null, 89);
    const sub = readlink(pathOf("/sys/devices/virtual/input/input{d}/subsystem", .{k})) orelse lib.exit(90);
    expect(std.mem.eql(u8, sub, "../../../../class/input"), 90);
    expect(lib.isError(open(pathOf("/sys/class/input/input{d}/nothing", .{k}), O.RDONLY)), 91);
}

/// The PS/2 mouse, if the machine has one: a pointer with buttons and
/// relative axes.
fn mouse() void {
    const m = find("ImPS/2 Generic Wheel Mouse") orelse find("PS/2 Generic Mouse") orelse lib.exit(95);
    const fd = open(pathOf("/dev/input/event{d}", .{m}), O.RDONLY | O.NONBLOCK);
    expect(!lib.isError(fd), 96);
    defer _ = lib.close(fd);
    var id: [4]u16 = undefined;
    expect(ioctl(fd, EVIOCGID, @intFromPtr(&id)) == 0 and id[0] == 0x11 and id[1] == 2, 97);
    var bits: [96]u8 = @splat(0);
    expect(ioctl(fd, EVIOCGBIT(EV_REL, 2), @intFromPtr(&bits)) == 2 and bit(&bits, REL_X) and bit(&bits, REL_Y), 98);
    expect(ioctl(fd, EVIOCGBIT(EV_KEY, 96), @intFromPtr(&bits)) == 96 and bit(&bits, BTN_LEFT) and !bit(&bits, KEY_A), 99);
    expect(ioctl(fd, EVIOCGPROP(4), @intFromPtr(&bits)) == 4 and bits[0] == 1, 100); // INPUT_PROP_POINTER
}

/// What the `input` scenario's host injects, by device.
const Want = struct {
    name: []const u8,
    fd: u64 = 0,
    /// Events to see, each once.
    events: []const [3]i32,
    seen: u32 = 0,
};

fn injected() noreturn {
    var wants = [_]Want{
        .{ .name = KEYBOARD, .events = &.{ .{ EV_MSC, 4, 0x1e }, .{ EV_KEY, KEY_A, 1 }, .{ EV_KEY, KEY_A, 0 } } },
        .{ .name = "ImPS/2 Generic Wheel Mouse", .events = &.{ .{ EV_KEY, BTN_LEFT, 1 }, .{ EV_KEY, BTN_LEFT, 0 }, .{ EV_REL, REL_X, 5 }, .{ EV_REL, REL_Y, 3 } } },
        .{ .name = "QEMU Virtio Keyboard", .events = &.{ .{ EV_KEY, KEY_B, 1 }, .{ EV_KEY, KEY_B, 0 } } },
        .{ .name = "QEMU Virtio Tablet", .events = &.{ .{ EV_ABS, ABS_X, 100 }, .{ EV_ABS, ABS_Y, 50 }, .{ EV_KEY, BTN_LEFT, 1 }, .{ EV_KEY, BTN_LEFT, 0 } } },
    };
    var pfds: [wants.len]abi.PollFd = undefined;
    for (&wants, &pfds, 0..) |*w, *p, i| {
        const index = find(w.name) orelse lib.exit(110 + i);
        w.fd = open(pathOf("/dev/input/event{d}", .{index}), O.RDONLY | O.NONBLOCK);
        expect(!lib.isError(w.fd), 120 + i);
        p.* = .{ .fd = @intCast(w.fd), .events = POLL.IN, .revents = 0 };
        lib.print("evdev: event{d}: {s}\n", .{ index, w.name });
    }
    lib.write("MYOS_INPUT_INJECT\n");
    var rounds: u32 = 0;
    while (rounds < 120) : (rounds += 1) {
        var done = true;
        for (wants) |w| done = done and w.seen == (@as(u32, 1) << @intCast(w.events.len)) - 1;
        if (done) break;
        const n = lib.syscall(Sys.poll, @intFromPtr(&pfds), pfds.len, 1000);
        if (lib.isError(n) or n == 0) continue;
        for (&wants, &pfds) |*w, *p| {
            if (p.revents & POLL.IN == 0) continue;
            var out: [64]Event = undefined;
            const got = readEvents(w.fd, &out);
            if (lib.isError(got)) continue;
            for (out[0 .. got / @sizeOf(Event)]) |e| {
                if (e.type == EV_SYN) continue;
                lib.print("evdev: {s}: type {d} code {d} value {d}\n", .{ w.name, e.type, e.code, e.value });
                for (w.events, 0..) |want, j| {
                    if (want[0] == e.type and want[1] == e.code and want[2] == e.value) w.seen |= @as(u32, 1) << @intCast(j);
                }
            }
        }
    }
    for (wants, 0..) |w, i| {
        if (w.seen != (@as(u32, 1) << @intCast(w.events.len)) - 1) {
            lib.print("evdev: {s}: not all seen ({b})\n", .{ w.name, w.seen });
            lib.exit(130 + i);
        }
    }
    lib.write("MYOS_INPUT_SEEN\n");
    latency(wants[0].fd, wants[2].fd);
    lib.exit(0);
}

/// Key events the host sends to each keyboard for the latency: 20
/// presses and their releases.
const LATENCY_EVENTS = 40;

fn monoNanos() u64 {
    var ts: [2]i64 = undefined;
    _ = lib.syscall(Sys.clock_gettime, abi.CLOCK.MONOTONIC, @intFromPtr(&ts), 0);
    return @intCast(ts[0] * std.time.ns_per_s + ts[1]);
}

/// The `usb` scenario's latency: the USB keyboard open, then
/// `MYOS_USB_LATENCY`, then the 20 presses and releases the host sends
/// to it timed as `latency` times the others.
fn usbLatency() noreturn {
    const index = find("QEMU QEMU USB Keyboard") orelse lib.exit(150);
    const fd = open(pathOf("/dev/input/event{d}", .{index}), O.RDONLY | O.NONBLOCK);
    expect(!lib.isError(fd), 151);
    var id: u32 = abi.CLOCK.MONOTONIC;
    expect(ioctl(fd, EVIOCSCLOCKID, @intFromPtr(&id)) == 0, 152);
    var out: [64]Event = undefined;
    while (!lib.isError(readEvents(fd, &out))) {} // what came before
    var times: [LATENCY_EVENTS]u64 = undefined;
    var count: usize = 0;
    var pfd: abi.PollFd = .{ .fd = @intCast(fd), .events = POLL.IN, .revents = 0 };
    lib.write("MYOS_USB_LATENCY\n");
    while (count < LATENCY_EVENTS) {
        const n = lib.syscall(Sys.poll, @intFromPtr(&pfd), 1, 10_000);
        if (lib.isError(n) or n == 0) break;
        const got = readEvents(fd, &out);
        const now = monoNanos();
        if (lib.isError(got)) continue;
        for (out[0 .. got / @sizeOf(Event)]) |e| {
            if (e.type != EV_KEY or count == LATENCY_EVENTS) continue;
            const stamp: u64 = @intCast(e.sec * std.time.ns_per_s + e.usec * std.time.ns_per_us);
            times[count] = (now -| stamp) / std.time.ns_per_us;
            count += 1;
        }
    }
    const t = times[0..count];
    expect(t.len == LATENCY_EVENTS, 153);
    std.mem.sort(u64, t, {}, std.sort.asc(u64));
    lib.print("evdev: latency of the USB keyboard: {d} events, least {d} us, median {d} us, most {d} us\n", .{ t.len, t[0], t[t.len / 2], t[t.len - 1] });
    lib.exit(0);
}

/// How long a key takes from its interrupt to a program: each event's
/// stamp (the monotonic clock's, taken when the device's interrupt came)
/// against the clock when `poll` and `read` gave it here, as a program
/// waiting in `poll` as libinput does sees it. The host sends a key to
/// the PS/2 keyboard and one to the virtio keyboard in turn after
/// `MYOS_INPUT_LATENCY`; each keyboard's times are printed in
/// microseconds, their least, median and most.
fn latency(ps2_fd: u64, virtio_fd: u64) void {
    const fds = [2]u64{ ps2_fd, virtio_fd };
    const names = [2][]const u8{ "PS/2 keyboard", "virtio keyboard" };
    var times: [2][LATENCY_EVENTS]u64 = undefined;
    var counts = [2]usize{ 0, 0 };
    var pfds: [2]abi.PollFd = undefined;
    for (fds, &pfds) |fd, *p| {
        var id: u32 = abi.CLOCK.MONOTONIC;
        expect(ioctl(fd, EVIOCSCLOCKID, @intFromPtr(&id)) == 0, 140);
        var out: [64]Event = undefined;
        while (!lib.isError(readEvents(fd, &out))) {} // what came before
        p.* = .{ .fd = @intCast(fd), .events = POLL.IN, .revents = 0 };
    }
    lib.write("MYOS_INPUT_LATENCY\n");
    while (counts[0] < LATENCY_EVENTS or counts[1] < LATENCY_EVENTS) {
        const n = lib.syscall(Sys.poll, @intFromPtr(&pfds), pfds.len, 10_000);
        if (lib.isError(n) or n == 0) break;
        for (&pfds, 0..) |*p, k| {
            if (p.revents & POLL.IN == 0) continue;
            var out: [64]Event = undefined;
            const got = readEvents(fds[k], &out);
            const now = monoNanos();
            if (lib.isError(got)) continue;
            for (out[0 .. got / @sizeOf(Event)]) |e| {
                if (e.type != EV_KEY or counts[k] == LATENCY_EVENTS) continue;
                const stamp: u64 = @intCast(e.sec * std.time.ns_per_s + e.usec * std.time.ns_per_us);
                times[k][counts[k]] = (now -| stamp) / std.time.ns_per_us;
                counts[k] += 1;
            }
        }
    }
    // (On a line of its own: the PS/2 keyboard's keys are echoed by the
    // terminal.)
    lib.write("\n");
    for (0..2) |k| {
        const t = times[k][0..counts[k]];
        expect(t.len == LATENCY_EVENTS, 141 + k);
        std.mem.sort(u64, t, {}, std.sort.asc(u64));
        lib.print("evdev: latency of the {s}: {d} events, least {d} us, median {d} us, most {d} us\n", .{ names[k], t.len, t[0], t[t.len / 2], t[t.len - 1] });
    }
}
