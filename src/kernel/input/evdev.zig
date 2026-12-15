//! Input devices as Linux's evdev shows them: `/dev/input/event<N>`
//! (character devices 13:64 and on), read as `struct input_event`s,
//! asked with the `EVIOC*` requests, waited on with `poll` and `epoll`,
//! and described in `/sys/class/input` (`evdev_core.zig` has the rules;
//! this file the devices, their locks and the copies to and from
//! programs).
//!
//! A driver registers a device with what it can report (`register`) and
//! reports values as they come (`report`), from its interrupt handler or
//! its thread; the device's lock is a spinlock for that. A device stays
//! for as long as the kernel runs: none goes away yet, and a driver that
//! is a process, started again, finds its device again (`pcinput.zig`;
//! the keys it had down are let go of, `driverGone`). Each open of a
//! node is a `Client` with its own ring of events, readers and source
//! for `poll`; a write puts events in as if the device had reported
//! them (Linux's `input_inject_event`).
//!
//! The kernel's console keeps its keyboards: the PS/2 keyboard's driver
//! gives the terminal its characters and reports keys here besides, and
//! a USB keyboard's keys, which its driver (a process) reports, are made
//! characters for the terminal by `pcinput.zig`.

const std = @import("std");
const abi = @import("abi");

/// The rules and codes (`evdev_core.zig`), for drivers and tests.
pub const core = @import("evdev_core.zig");
const heap = @import("../heap.zig");
const io = @import("../io.zig");
const readiness = @import("../readiness.zig");
const clock = @import("../clock.zig");
const uaccess = @import("../uaccess.zig");
const SpinLock = @import("../sync/spinlock.zig").SpinLock;
const uevent = @import("../uevent.zig");

const log = std.log.scoped(.input);

pub const Caps = core.Caps;
pub const Id = core.Id;
pub const EV = core.EV;
pub const SYN = core.SYN;

/// What a driver tells of a device it registers. The strings are copied.
pub const Description = struct {
    name: []const u8,
    phys: []const u8 = "",
    uniq: []const u8 = "",
    id: Id,
    caps: Caps,
};

const STRING_MAX = 80;

pub const Device = struct {
    /// Interrupt handlers report through it: a spinlock. Covers `dev`
    /// and the rings of the clients.
    lock: SpinLock = .{},
    dev: core.Device = .{},
    index: u8,
    /// The length of each client's ring.
    ring: u32,
    name_buf: [STRING_MAX]u8 = undefined,
    phys_buf: [STRING_MAX]u8 = undefined,
    uniq_buf: [STRING_MAX]u8 = undefined,
    name: []const u8 = "",
    phys: []const u8 = "",
    uniq: []const u8 = "",
    id: Id,

    fn info(d: *const Device) core.Info {
        return .{ .index = d.index, .name = d.name, .phys = d.phys, .uniq = d.uniq, .id = d.id, .caps = &d.dev.caps };
    }
};

/// The devices by index (their event device's number), and how many
/// there are; one added is never taken away, so a reader of the table
/// needs no lock past `count`.
var table: [core.MAX_DEVICES]*Device = undefined;
var count: std.atomic.Value(u32) = .init(0);
var register_lock: SpinLock = .{ .rank = .memory_object };

/// Told of each device added, once it is in the table: `/dev` makes its
/// node (`fs/devtmpfs.zig`). From a thread, with no lock held.
pub var on_added: ?*const fn (index: u32) void = null;

/// How many devices there are.
pub fn deviceCount() u32 {
    return count.load(.acquire);
}

/// The device of `index`, if there is one.
pub fn byIndex(index: u32) ?*Device {
    if (index >= deviceCount()) return null;
    return table[index];
}

/// The device of `name`, the first of that name: for tests and drivers.
pub fn byName(name: []const u8) ?*Device {
    for (0..deviceCount()) |i| {
        if (std.mem.eql(u8, table[i].name, name)) return table[i];
    }
    return null;
}

fn copyString(buf: *[STRING_MAX]u8, s: []const u8) []const u8 {
    const n = @min(s.len, buf.len);
    @memcpy(buf[0..n], s[0..n]);
    return buf[0..n];
}

/// A new device, with its node in `/dev/input` and its directory in
/// `/sys`; null when there are as many as there may be (32, as Linux's
/// evdev has minors) or no memory. From a thread.
pub fn register(desc: *const Description) ?*Device {
    const d = heap.allocator.create(Device) catch return null;
    d.* = .{ .index = 0, .ring = 0, .id = desc.id };
    d.dev.init(&desc.caps);
    d.ring = core.bufferSize(&d.dev.caps);
    d.name = copyString(&d.name_buf, desc.name);
    d.phys = copyString(&d.phys_buf, desc.phys);
    d.uniq = copyString(&d.uniq_buf, desc.uniq);
    const index = blk: {
        const held = register_lock.acquire();
        defer register_lock.release(held);
        const n = count.load(.monotonic);
        if (n == core.MAX_DEVICES) break :blk null;
        d.index = @intCast(n);
        table[n] = d;
        count.store(n + 1, .release);
        break :blk n;
    } orelse {
        heap.allocator.destroy(d);
        log.warn("no room for the input device \"{s}\"", .{desc.name});
        return null;
    };
    log.info("event{d}: {s}", .{ index, d.name });
    if (on_added) |f| f(index);
    announce(d.index, .add);
    return d;
}

/// The device events of the device `index` (`uevent.zig`): its own
/// (`inputN`), then its event device's (`eventN`), as Linux's input core
/// and evdev send theirs (for a removal the other way round).
fn announce(index: u8, action: uevent.core.Action) void {
    var top_path: [48]u8 = undefined;
    var event_path: [64]u8 = undefined;
    const top = std.fmt.bufPrint(&top_path, "/devices/virtual/input/input{d}", .{index}) catch return;
    const event = std.fmt.bufPrint(&event_path, "{s}/event{d}", .{ top, index }) catch return;
    const pairs = [2]struct { []const u8, Attr }{ .{ top, .uevent }, .{ event, .event_uevent } };
    for (0..2) |k| {
        const p = if (action == .remove) pairs[1 - k] else pairs[k];
        const text = sysText(p[1], index) catch continue;
        defer heap.allocator.free(text);
        uevent.send(.{ .action = action, .devpath = p[0], .subsystem = "input", .device = text, .seqnum = 0 }) catch |e|
            log.warn("no {s} event for {s}: {s}", .{ action.name(), p[0], @errorName(e) });
    }
}

/// The time now, by the clocks events are stamped with.
fn now() core.Time {
    return .{ .real = clock.wallNanos(), .mono = clock.nanos() };
}

/// A value from the device's driver: an event, or the end of a packet
/// (`EV_SYN`, `SYN_REPORT`). From an interrupt handler or a thread, with
/// no lock held.
pub fn report(d: *Device, typ: u16, code: u16, value: i32) void {
    reportAt(d, typ, code, value, now());
}

/// `report`, stamped with `t`: the time the device's interrupt came, for
/// a driver that is a process (`pcinput.zig`), whose events reach the
/// kernel after it.
pub fn reportAt(d: *Device, typ: u16, code: u16, value: i32, t: core.Time) void {
    const held = d.lock.acquire();
    defer d.lock.release(held);
    d.dev.handle(typ, code, value, t);
    wakeLocked(d);
}

/// The time now, as `reportAt` takes it.
pub fn timeNow() core.Time {
    return now();
}

/// The device's driver has ended (its process, which is started again):
/// the packet it had begun dropped, and every key it had down let go of,
/// as Linux's `input_dev_release_keys` does when a device goes, so no
/// key stays down for the programs while no driver runs.
pub fn driverGone(d: *Device) void {
    const t = now();
    const held = d.lock.acquire();
    defer d.lock.release(held);
    d.dev.num_vals = 0;
    var released = false;
    for (0..core.KEY_CNT) |k| {
        if (!d.dev.key.has(k)) continue;
        d.dev.handle(EV.KEY, @intCast(k), 0, t);
        released = true;
    }
    if (released) d.dev.handle(EV.SYN, SYN.REPORT, 0, t);
    wakeLocked(d);
}

/// A packet's end (`report` of `EV_SYN`, `SYN_REPORT`).
pub fn sync(d: *Device) void {
    report(d, EV.SYN, SYN.REPORT, 0);
}

/// The clients that were given a whole packet, woken. Under the lock.
fn wakeLocked(d: *Device) void {
    var c = d.dev.clients;
    while (c) |one| : (c = one.next) {
        if (!one.woken) continue;
        one.woken = false;
        clientOf(one).changedLocked();
    }
}

/// An open file of a device.
pub const Client = struct {
    core: core.Client,
    device: *Device,
    /// Readers waiting for a packet.
    readers: io.Queue = .{},
    /// Who waits for it in `poll` and `epoll`.
    source: readiness.Source = .{},
    /// Moves on with every change, for edge-triggered `epoll`; under the
    /// device's lock.
    version: u64 = 0,

    /// Something changed for its readers and pollers. Under the lock.
    fn changedLocked(c: *Client) void {
        c.version +%= 1;
        _ = c.readers.endAll(0);
        c.source.changed();
    }
};

fn clientOf(c: *core.Client) *Client {
    return @fieldParentPtr("core", c);
}

pub const OpenError = error{ NoDevice, OutOfMemory };

/// A new open file of the device `index`.
pub fn open(index: u32) OpenError!*Client {
    const d = byIndex(index) orelse return error.NoDevice;
    const ring = try heap.allocator.alloc(core.InputEvent, d.ring);
    const c = heap.allocator.create(Client) catch {
        heap.allocator.free(ring);
        return error.OutOfMemory;
    };
    c.* = .{ .core = .{ .buffer = ring }, .device = d };
    const held = d.lock.acquire();
    defer d.lock.release(held);
    d.dev.attach(&c.core);
    return c;
}

fn free(s: *readiness.Source) void {
    const c: *Client = @fieldParentPtr("source", s);
    heap.allocator.free(c.core.buffer);
    heap.allocator.destroy(c);
}

/// The open file has gone: its grab let go, its ring freed once nobody
/// waits on it.
pub fn close(c: *Client) void {
    const d = c.device;
    {
        const held = d.lock.acquire();
        defer d.lock.release(held);
        d.dev.detach(&c.core);
    }
    c.source.retire(free);
}

/// Whether `cmd` is `EVIOCREVOKE`, which takes back the open file
/// (`revoke.zig`) rather than ask the device.
pub fn isRevoke(cmd: u64) bool {
    return core.decode(@truncate(cmd)) == .revoke;
}

/// The open file is taken back (`revoke.zig`; `EVIOCREVOKE`, or the
/// giver's `myos_revoke`), as Linux's `evdev_revoke`: it gets no more
/// events, lets go of a grab, and its readers and pollers are woken.
/// Its calls are `ENODEV` from then on; events already in its ring stay
/// (`poll` still says it is readable), unread.
pub fn revoked(c: *Client) void {
    const d = c.device;
    const held = d.lock.acquire();
    defer d.lock.release(held);
    d.dev.revoke(&c.core);
    c.changedLocked();
}

const EVENT_SIZE = @sizeOf(core.InputEvent);

/// `read`: whole events of whole packets, as many as `count` bytes hold.
/// `EINVAL` for a buffer smaller than one event, `EAGAIN` with nothing
/// to read and `nonblock`, `ENODEV` once revoked. Waits otherwise.
pub fn read(c: *Client, ptr: u64, len: u64, nonblock: bool) u64 {
    if (len != 0 and len < EVENT_SIZE) return abi.err(.INVAL);
    const d = c.device;
    var done: u64 = 0;
    while (true) {
        var chunk: [16]core.InputEvent = undefined;
        var n: usize = 0;
        {
            const held = d.lock.acquire();
            defer d.lock.release(held);
            while (done == 0) {
                if (c.core.revoked) return abi.err(.NODEV);
                if (c.core.readable()) break;
                if (nonblock) return abi.err(.AGAIN);
                if (len == 0) return 0;
                if (!io.waitKillable(&c.readers, &d.lock)) return abi.err(.INTR);
            }
            while (n < chunk.len and done + (n + 1) * EVENT_SIZE <= len) : (n += 1) {
                chunk[n] = c.core.fetch() orelse break;
            }
        }
        if (n == 0) return done;
        uaccess.copyToUser(ptr + done, std.mem.sliceAsBytes(chunk[0..n])) catch return abi.err(.FAULT);
        done += n * EVENT_SIZE;
        if (n < chunk.len) return done;
    }
}

/// `write`: events put in as if the device had reported them (only those
/// it can report count, by the same rules); `EINVAL` for less than one
/// event, `ENODEV` once revoked.
pub fn write(c: *Client, ptr: u64, len: u64) u64 {
    if (len != 0 and len < EVENT_SIZE) return abi.err(.INVAL);
    if (wasRevoked(c)) return abi.err(.NODEV);
    var done: u64 = 0;
    while (done + EVENT_SIZE <= len) : (done += EVENT_SIZE) {
        var ev: core.InputEvent = undefined;
        uaccess.copyFromUser(std.mem.asBytes(&ev), ptr + done) catch return abi.err(.FAULT);
        report(c.device, ev.type, ev.code, ev.value);
    }
    return done;
}

fn wasRevoked(c: *Client) bool {
    const held = c.device.lock.acquire();
    defer c.device.lock.release(held);
    return c.core.revoked;
}

/// What `poll` says of it: readable with a whole packet waiting,
/// writable until revoked, then hung up and in error.
pub fn pollState(c: *Client) struct { readable: bool, revoked: bool } {
    const held = c.device.lock.acquire();
    defer c.device.lock.release(held);
    return .{ .readable = c.core.readable(), .revoked = c.core.revoked };
}

/// The changes so far, for edge-triggered `epoll`.
pub fn versionOf(c: *Client) u64 {
    const held = c.device.lock.acquire();
    defer c.device.lock.release(held);
    return c.version;
}

/// `struct input_mask` (`EVIOCGMASK`, `EVIOCSMASK`).
const Mask = extern struct { type: u32, codes_size: u32, codes_ptr: u64 };

/// `ioctl` on an open file of a device: the `EVIOC*` requests, as Linux's
/// `evdev_do_ioctl` answers them. `ENODEV` once revoked; `EINVAL` for a
/// request it has not (a terminal's among them).
pub fn ioctl(c: *Client, cmd: u64, arg: u64) u64 {
    if (wasRevoked(c)) return abi.err(.NODEV);
    const d = c.device;
    const caps = &d.dev.caps;
    switch (core.decode(@truncate(cmd))) {
        .version => return put(arg, core.VERSION),
        .id => return put(arg, d.id),
        .get_rep => {
            if (!caps.ev.has(EV.REP)) return abi.err(.NOSYS);
            const rep = blk: {
                const held = d.lock.acquire();
                defer d.lock.release(held);
                break :blk d.dev.rep;
            };
            return put(arg, rep);
        },
        .set_rep => {
            if (!caps.ev.has(EV.REP)) return abi.err(.NOSYS);
            var rep: [2]i32 = undefined;
            uaccess.copyFromUser(std.mem.asBytes(&rep), arg) catch return abi.err(.FAULT);
            report(d, EV.REP, core.REP_DELAY, rep[0]);
            report(d, EV.REP, core.REP_PERIOD, rep[1]);
            return 0;
        },
        // No device here has a table of scancodes a program may change.
        .get_keycode, .set_keycode => return abi.err(.INVAL),
        // Nor force feedback: an effect of the wrong size first.
        .set_ff => return if (((cmd >> 16) & 0x3fff) != 48) abi.err(.INVAL) else abi.err(.NOSYS),
        .remove_ff => return abi.err(.NOSYS),
        .effects => return put(arg, @as(i32, 0)),
        .grab => {
            const held = d.lock.acquire();
            defer d.lock.release(held);
            if (arg != 0) {
                d.dev.grabFor(&c.core) catch return abi.err(.BUSY);
            } else d.dev.ungrab(&c.core) catch return abi.err(.INVAL);
            return 0;
        },
        // Of the open file, not of this client alone: `syscall.zig` takes
        // it to `revoke.zig`, which tells `revoked`.
        .revoke => return abi.err(.INVAL),
        .get_mask => return getMask(c, arg),
        .set_mask => return setMask(c, arg),
        .clock_id => {
            var id: u32 = undefined;
            uaccess.copyFromUser(std.mem.asBytes(&id), arg) catch return abi.err(.FAULT);
            const which = core.clockOf(id) orelse return abi.err(.INVAL);
            const t = now();
            const held = d.lock.acquire();
            defer d.lock.release(held);
            c.core.setClock(which, t);
            return 0;
        },
        .prop => |size| return putBytes(arg, caps.prop.bytes(), size),
        .mt_slots => return abi.err(.INVAL), // no multi-touch device yet
        .key => |size| return getState(c, EV.KEY, size, arg),
        .led => |size| return getState(c, EV.LED, size, arg),
        .snd => |size| return getState(c, EV.SND, size, arg),
        .sw => |size| return getState(c, EV.SW, size, arg),
        .name => |size| return putString(arg, d.name, size),
        .phys => |size| return putString(arg, d.phys, size),
        .uniq => |size| return putString(arg, d.uniq, size),
        .bits => |b| return putBytes(arg, core.bitsOf(caps, b.type) orelse return abi.err(.INVAL), b.size),
        .get_abs => |a| {
            if (!caps.ev.has(EV.ABS)) return abi.err(.INVAL);
            const info = blk: {
                const held = d.lock.acquire();
                defer d.lock.release(held);
                break :blk caps.absinfo[a.axis];
            };
            const n = @min(a.size, @sizeOf(core.AbsInfo));
            uaccess.copyToUser(arg, std.mem.asBytes(&info)[0..n]) catch return abi.err(.FAULT);
            return 0;
        },
        .set_abs => |a| {
            if (!caps.ev.has(EV.ABS)) return abi.err(.INVAL);
            var info: core.AbsInfo = .{};
            const n = @min(a.size, @sizeOf(core.AbsInfo));
            uaccess.copyFromUser(std.mem.asBytes(&info)[0..n], arg) catch return abi.err(.FAULT);
            if (a.size < @sizeOf(core.AbsInfo)) info.resolution = 0;
            if (a.axis == core.ABS_MT_SLOT) return abi.err(.INVAL);
            const held = d.lock.acquire();
            defer d.lock.release(held);
            d.dev.caps.absinfo[a.axis] = info;
            return 0;
        },
        .invalid => return abi.err(.INVAL),
    }
}

fn put(arg: u64, value: anytype) u64 {
    uaccess.copyToUser(arg, std.mem.asBytes(&value)) catch return abi.err(.FAULT);
    return 0;
}

/// A bit map to a buffer of `size`: as much as fits, and that length.
fn putBytes(arg: u64, bytes: []const u8, size: u32) u64 {
    const n = @min(bytes.len, size);
    uaccess.copyToUser(arg, bytes[0..n]) catch return abi.err(.FAULT);
    return n;
}

/// A string and its NUL to a buffer of `size` (cut without the NUL if it
/// is too small), and that length; `ENOENT` for one the device has not.
fn putString(arg: u64, s: []const u8, size: u32) u64 {
    if (s.len == 0) return abi.err(.NOENT);
    var buf: [STRING_MAX + 1]u8 = undefined;
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return putBytes(arg, buf[0 .. s.len + 1], size);
}

/// `EVIOCGKEY` and the like (Linux's `evdev_handle_get_val`): the state,
/// and the events of its type taken out of the caller's ring, so that
/// what it reads next is the change from it. A copy that fails puts
/// `SYN_DROPPED` in the ring instead.
fn getState(c: *Client, typ: u16, size: u32, arg: u64) u64 {
    const d = c.device;
    var words: [core.KeyBits.WORDS]u64 = @splat(0);
    var len: usize = 0;
    {
        const held = d.lock.acquire();
        defer d.lock.release(held);
        const bytes = switch (typ) {
            EV.KEY => d.dev.key.bytes(),
            EV.LED => d.dev.led.bytes(),
            EV.SND => d.dev.snd.bytes(),
            else => d.dev.sw.bytes(),
        };
        len = bytes.len;
        @memcpy(std.mem.sliceAsBytes(&words)[0..len], bytes);
        c.core.flushType(typ);
    }
    const n = @min(len, size);
    uaccess.copyToUser(arg, std.mem.sliceAsBytes(&words)[0..n]) catch {
        const t = now();
        const held = d.lock.acquire();
        defer d.lock.release(held);
        c.core.queueDropped(t);
        return abi.err(.FAULT);
    };
    return n;
}

/// `EVIOCGMASK`: the mask of a type, as much as the caller's buffer holds;
/// where none was set, every byte of the buffer set (Linux's "fake mask").
fn getMask(c: *Client, arg: u64) u64 {
    var m: Mask = undefined;
    uaccess.copyFromUser(std.mem.asBytes(&m), arg) catch return abi.err(.FAULT);
    const cnt = core.maskCount(m.type);
    if (cnt == 0) return abi.err(.INVAL);
    var out: [core.KeyBits.WORDS * 8]u8 = @splat(0xff);
    const set = blk: {
        const held = c.device.lock.acquire();
        defer c.device.lock.release(held);
        const b = c.core.masks.bytesOf(m.type) orelse break :blk false;
        @memcpy(out[0..b.len], b);
        break :blk true;
    };
    if (set) {
        const n = @min(m.codes_size, (@as(usize, cnt) + 63) / 64 * 8);
        uaccess.copyToUser(m.codes_ptr, out[0..n]) catch return abi.err(.FAULT);
        return 0;
    }
    var done: u64 = 0;
    while (done < m.codes_size) {
        const n = @min(m.codes_size - done, out.len);
        uaccess.copyToUser(m.codes_ptr + done, out[0..n]) catch return abi.err(.FAULT);
        done += n;
    }
    return 0;
}

/// `EVIOCSMASK`: the codes of a type the open file wants from now on;
/// a type that has no masks is passed over.
fn setMask(c: *Client, arg: u64) u64 {
    var m: Mask = undefined;
    uaccess.copyFromUser(std.mem.asBytes(&m), arg) catch return abi.err(.FAULT);
    const cnt = core.maskCount(m.type);
    if (cnt == 0) return 0; // a type without masks: nothing to keep, as Linux's
    const n = @min(m.codes_size, (@as(usize, cnt) + 63) / 64 * 8);
    var bytes: [core.KeyBits.WORDS * 8]u8 = @splat(0);
    uaccess.copyFromUser(bytes[0..n], m.codes_ptr) catch return abi.err(.FAULT);
    const held = c.device.lock.acquire();
    defer c.device.lock.release(held);
    c.core.masks.set(m.type, bytes[0..n]);
    return 0;
}

// The devices' directories in `/sys` (`fs/sysfs.zig`).

pub const SysNode = core.SysNode;
pub const SysEntry = core.SysEntry;
pub const Attr = core.Attr;
pub const argOf = core.argOf;
pub const attrOf = core.attrOf;

/// What `path` is below `/sys`, if it is of the input devices
/// (`core.sysFind`).
pub fn sysFind(path: []const u8, buf: []u8) error{NotFound}!?SysNode {
    return core.sysFind(path, deviceCount(), buf);
}

/// The next entry of an input directory of `/sys` (`core.sysNext`).
pub fn sysNext(dir: []const u8, at: *u64, name_buf: []u8) ?SysEntry {
    return core.sysNext(dir, at, deviceCount(), name_buf);
}

/// The text of a file of a device's directory, in memory of the heap's.
pub fn sysText(attr: Attr, index: u8) error{OutOfMemory}![]u8 {
    const d = byIndex(index) orelse return heap.allocator.dupe(u8, "");
    const buf = try heap.allocator.alloc(u8, 4096);
    defer heap.allocator.free(buf);
    var t: core.Text = .{ .buf = buf };
    core.attrText(&t, attr, d.info());
    return heap.allocator.dupe(u8, t.text());
}
