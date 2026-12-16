//! A pair of virtual Wi-Fi radios with a virtual air between them, as
//! Linux's `mac80211_hwsim` makes: what one sends, the other hears if it
//! is on the same channel. Each radio sends and takes 802.11 frames as
//! they are (a "SoftMAC" radio): the station layer (`wlan.zig`) drives
//! one, and a program the other through `hwsim0` (below: CI's access
//! point, `tests/user/wifi_ap.zig`).
//!
//! A frame sent is copied into the air's queue and heard later, on the
//! air's own thread, as a card's interrupt would bring it: never from
//! within the call that sent it, so a radio may send from where it
//! hears. The queue holds a bounded number of frames; more are lost, as
//! on the air. The pair is made by whoever needs it (the test kernel);
//! nothing in the kernel makes it on its own.

const std = @import("std");
const heap = @import("../heap.zig");
const io = @import("../io.zig");
const thread = @import("../thread.zig");
const timer = @import("../timer.zig");
const SpinLock = @import("../sync/spinlock.zig").SpinLock;

pub const Addr = [6]u8;

/// What a radio hears: a frame, the channel it came on, its signal.
pub const Rx = *const fn (ctx: *anyopaque, frame: []const u8, freq: u32, signal_dbm: i8) void;

const Radio = struct {
    freq: u32 = 2412,
    rx: ?Rx = null,
    ctx: *anyopaque = undefined,
};

const Frame = struct {
    next: ?*Frame = null,
    from: u1,
    freq: u32,
    bytes: []u8,
};

/// Frames in the air at once at the most.
const QUEUE_MAX = 256;
/// The signal every frame is heard with.
pub const SIGNAL_DBM: i8 = -30;

var lock: SpinLock = .{};
var radios: [2]Radio = .{ .{}, .{} };
var head: ?*Frame = null;
var tail: ?*Frame = null;
var queued: usize = 0;
var waiting: io.Queue = .{};
/// The radio whose listener is being called, if any (a radio is only
/// taken away once the air is not in it).
var hearing: std.atomic.Value(u8) = .init(0xFF);
var started = false;

/// Frames sent (in all, and by each radio), heard, not heard (the other
/// radio not listening, or on another channel), and lost for want of
/// room or memory.
pub var stats: struct { sent: u64 = 0, heard: u64 = 0, lost: u64 = 0, from: [2]u64 = .{ 0, 0 }, unheard: u64 = 0 } = .{};

/// The last frames the air carried other than beacons, for a failing
/// test to tell: the frame's number on the air, which radio sent it, its
/// frame control, its first address's last octet, its length, the
/// channel, and whether the other radio heard it.
pub const Carried = struct { n: u64 = 0, from: u1 = 0, fc: [2]u8 = .{ 0, 0 }, a1: u8 = 0, len: u16 = 0, freq: u32 = 0, heard: bool = false };
pub const RECENT = 48;
pub var recent: [RECENT]Carried = @splat(.{});
/// Frames put in `recent` so far.
var noted: u64 = 0;

fn noteCarried(f: *const Frame, was_heard: bool) void {
    const n = stats.heard + stats.unheard;
    if (f.bytes.len >= 1 and f.bytes[0] == 0x80) return; // a beacon
    recent[noted % RECENT] = .{
        .n = n,
        .from = f.from,
        .fc = if (f.bytes.len >= 2) f.bytes[0..2].* else .{ 0, 0 },
        .a1 = if (f.bytes.len >= 10) f.bytes[9] else 0,
        .len = @intCast(@min(f.bytes.len, 0xFFFF)),
        .freq = f.freq,
        .heard = was_heard,
    };
    noted += 1;
}

/// The frames of `recent`, oldest first, into `buf` as text.
pub fn recentText(buf: []u8) []const u8 {
    const held = lock.acquire();
    defer lock.release(held);
    var at: usize = 0;
    var n = noted -| RECENT;
    while (n < noted) : (n += 1) {
        const c = recent[n % RECENT];
        const line = std.fmt.bufPrint(buf[at..], "    #{d} from {d} fc {x:0>2}{x:0>2}{s} to ..:{x:0>2} len {d} {d} MHz {s}\n", .{ c.n, c.from, c.fc[0], c.fc[1], if (c.fc[1] & 0x40 != 0) " protected" else "", c.a1, c.len, c.freq, if (c.heard) "heard" else "not heard" }) catch break;
        at += line.len;
    }
    return buf[0..at];
}

/// Radio `idx` (0 or 1) hears through `rx`, with `ctx`. The air's
/// thread is started with the first. False without memory for it.
pub fn attach(idx: u1, rx: Rx, ctx: *anyopaque) bool {
    const start = blk: {
        const held = lock.acquire();
        defer lock.release(held);
        radios[idx].rx = rx;
        radios[idx].ctx = ctx;
        const s = !started;
        started = true;
        break :blk s;
    };
    if (start) {
        _ = thread.spawn(air, null) catch {
            const held = lock.acquire();
            defer lock.release(held);
            started = false;
            radios[idx].rx = null;
            return false;
        };
    }
    return true;
}

/// Radio `idx` hears no more; once this returns its listener is not
/// running and will not be called again. Frames it sent may still be
/// heard by the other.
pub fn detach(idx: u1) void {
    {
        const held = lock.acquire();
        defer lock.release(held);
        radios[idx].rx = null;
    }
    while (hearing.load(.acquire) == idx) timer.sleepMs(1);
}

/// Radio `idx` is on channel `freq` (MHz).
pub fn setChannel(idx: u1, freq: u32) void {
    @atomicStore(u32, &radios[idx].freq, freq, .release);
}

pub fn channel(idx: u1) u32 {
    return @atomicLoad(u32, &radios[idx].freq, .acquire);
}

/// What radio `idx` hears with now (its listener's context), if anything.
pub fn listener(idx: u1) ?*anyopaque {
    const held = lock.acquire();
    defer lock.release(held);
    return if (radios[idx].rx != null) radios[idx].ctx else null;
}

/// Send `frame` from radio `idx` on its channel. False if it was lost
/// (no room, no memory).
pub fn send(idx: u1, frame: []const u8) bool {
    const f = heap.allocator.create(Frame) catch return lost();
    const bytes = heap.allocator.dupe(u8, frame) catch {
        heap.allocator.destroy(f);
        return lost();
    };
    f.* = .{ .from = idx, .freq = channel(idx), .bytes = bytes };
    const held = lock.acquire();
    defer lock.release(held);
    if (queued >= QUEUE_MAX) {
        heap.allocator.free(bytes);
        heap.allocator.destroy(f);
        stats.lost += 1;
        return false;
    }
    if (tail) |t| t.next = f else head = f;
    tail = f;
    queued += 1;
    stats.sent += 1;
    stats.from[idx] += 1;
    _ = waiting.endAll(0);
    return true;
}

fn lost() bool {
    const held = lock.acquire();
    defer lock.release(held);
    stats.lost += 1;
    return false;
}

/// The air: each frame to the other radio, if it listens and is on the
/// frame's channel.
fn air() void {
    while (true) {
        var f: *Frame = undefined;
        var to: Radio = undefined;
        {
            const held = lock.acquire();
            defer lock.release(held);
            while (head == null) _ = io.waitKillable(&waiting, &lock);
            f = head.?;
            head = f.next;
            if (head == null) tail = null;
            queued -= 1;
            to = radios[1 - @as(u2, f.from)];
            if (to.rx != null and to.freq == f.freq) {
                hearing.store(1 - @as(u8, f.from), .release);
                noteCarried(f, true);
                stats.heard += 1;
            } else {
                noteCarried(f, false);
                to.rx = null;
                stats.unheard += 1;
            }
        }
        if (to.rx) |rx| rx(to.ctx, f.bytes, f.freq, SIGNAL_DBM);
        hearing.store(0xFF, .release);
        heap.allocator.free(f.bytes);
        heap.allocator.destroy(f);
    }
}

/// Whether the air is empty (every frame sent has been heard or lost).
pub fn quiet() bool {
    const held = lock.acquire();
    defer lock.release(held);
    return head == null and hearing.load(.acquire) == 0xFF;
}

// `hwsim0`: the second radio as a network device whose frames are the
// radio's own, 802.11 headers and all (as Linux's `mac80211_hwsim` has
// a `hwsim0`, there with radiotap headers before them), so that a
// program can be the second radio's whole station or access point
// through a packet socket. Up from the start; made by the test kernel.

const links = @import("links.zig");

/// `hwsim0`'s interface number while it is there (`links.newIndex`).
var monitor_index: u32 = 0;
var monitor_ctx: u8 = 0;

fn monitorSend(_: *anyopaque, frame: []const u8) links.SendError!void {
    if (!send(1, frame)) return error.NoMemory;
}

fn monitorSetUp(_: *anyopaque, up: bool) bool {
    links.setState(monitor_index, up, up);
    return true;
}

fn monitorHeard(_: *anyopaque, frame: []const u8, freq: u32, signal_dbm: i8) void {
    _ = freq;
    _ = signal_dbm;
    links.deliver(monitor_index, frame);
}

/// `hwsim0` comes, the second radio on `freq`, with address `mac`: false
/// if it could not.
pub fn plugMonitor(mac: Addr, freq: u32) bool {
    setChannel(1, freq);
    var l: links.Link = .{ .index = links.newIndex(), .mac = mac, .mtu = 2304, .ctx = &monitor_ctx, .send = monitorSend, .set_up = monitorSetUp, .name_len = 6 };
    @memcpy(l.name[0..6], "hwsim0");
    monitor_index = l.index;
    if (!links.add(l)) return false;
    if (!attach(1, monitorHeard, &monitor_ctx)) {
        links.remove(monitor_index);
        return false;
    }
    links.setState(monitor_index, true, true);
    return true;
}

/// `hwsim0`'s interface number (while it is there).
pub fn monitorIndex() u32 {
    return monitor_index;
}

/// `hwsim0` goes.
pub fn unplugMonitor() void {
    detach(1);
    links.remove(monitor_index);
}
