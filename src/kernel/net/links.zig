//! Network interfaces beside the stack's card: a Wi-Fi station's
//! (`wlan.zig`), which the IP stack (`stack.zig`, one card) does not
//! carry yet. Each has a number after the stack's own (`lo` 1, `eth0`
//! 2), a name, an Ethernet address, whether it is up (`IFF_UP`, set by
//! a program) and whether its link is there (associated and its port
//! open: `IFF_RUNNING`, `IFF_LOWER_UP`). Route netlink and the interface
//! `ioctl`s show them; packet sockets (`AF_PACKET`) send through them and
//! are given what they receive (`deliver`).
//!
//! One spinlock (rank `condition`) covers the table; a link's `send` and
//! `set_up` are called without it.

const std = @import("std");
const SpinLock = @import("../sync/spinlock.zig").SpinLock;

pub const MAX = 4;

pub const SendError = error{ NotReady, TooLong, NoMemory };

pub const Link = struct {
    index: u32,
    name: [16]u8 = @splat(0),
    name_len: usize = 0,
    mac: [6]u8,
    mtu: u32 = 1500,
    up: bool = false,
    carrier: bool = false,
    ctx: *anyopaque,
    /// Send an Ethernet frame (header and payload) through it.
    send: *const fn (ctx: *anyopaque, frame: []const u8) SendError!void,
    /// Bring it up or down; whether it could be.
    set_up: *const fn (ctx: *anyopaque, up: bool) bool,

    pub fn nameOf(l: *const Link) []const u8 {
        return l.name[0..l.name_len];
    }
};

var lock: SpinLock = .{};
var table: [MAX]?Link = @splat(null);

/// The next interface number not given before, for any interface that
/// comes (a Wi-Fi station's, through `nl80211`, and the test kernel's
/// own): numbers go up and are not used again, as Linux's
/// `dev_new_index` gives them, so an interface that goes and another
/// that comes are never taken for each other.
pub fn newIndex() u32 {
    const held = lock.acquire();
    defer lock.release(held);
    while (true) {
        const n = next_index;
        next_index +%= 1;
        if (next_index < FIRST_INDEX) next_index = FIRST_INDEX;
        const used = for (table) |s| {
            if (s) |x| if (x.index == n) break true;
        } else false;
        if (!used) return n;
    }
}

/// The first number after the stack's own (`lo` 1, `eth0` 2).
const FIRST_INDEX: u32 = 3;
var next_index: u32 = FIRST_INDEX;

/// Add `l`; false without room, or if its number is another's.
pub fn add(l: Link) bool {
    const held = lock.acquire();
    defer lock.release(held);
    // (A number is one interface's: two with one would take each other's
    // frames.)
    for (table) |s| if (s) |x| if (x.index == l.index) return false;
    for (&table) |*s| if (s.* == null) {
        s.* = l;
        return true;
    };
    return false;
}

/// The link numbered `index` is gone.
pub fn remove(index: u32) void {
    const held = lock.acquire();
    defer lock.release(held);
    for (&table) |*s| if (s.*) |x| if (x.index == index) {
        s.* = null;
    };
}

/// A copy of the link numbered `index`, if there is one.
pub fn get(index: u32) ?Link {
    const held = lock.acquire();
    defer lock.release(held);
    for (table) |s| if (s) |x| if (x.index == index) return x;
    return null;
}

/// A copy of the link named `name`, if there is one.
pub fn byName(name: []const u8) ?Link {
    const held = lock.acquire();
    defer lock.release(held);
    for (table) |s| if (s) |x| if (std.mem.eql(u8, x.nameOf(), name)) return x;
    return null;
}

/// Copies of every link, in `out`.
pub fn all(out: *[MAX]Link) []Link {
    const held = lock.acquire();
    defer lock.release(held);
    var n: usize = 0;
    for (table) |s| if (s) |x| {
        out[n] = x;
        n += 1;
    };
    return out[0..n];
}

/// The flags route netlink tells for a link in this state (`IFF_UP`,
/// `IFF_RUNNING`, `IFF_LOWER_UP`, with `IFF_BROADCAST` and
/// `IFF_MULTICAST`).
pub fn flagsOf(up: bool, carrier: bool) u32 {
    var f: u32 = 0x2 | 0x1000;
    if (up) f |= 0x1;
    if (up and carrier) f |= 0x40 | 0x10000;
    return f;
}

/// Who is told that a link's state changed (route netlink's sockets):
/// its number and its flags before (`flagsOf`). With no lock held.
pub var state_listener: ?*const fn (index: u32, was: u32) void = null;

/// The link's state as its driver tells it; route netlink's listeners
/// are told when it changed.
pub fn setState(index: u32, up: bool, carrier: bool) void {
    var was: ?u32 = null;
    {
        const held = lock.acquire();
        defer lock.release(held);
        for (&table) |*s| if (s.*) |*x| if (x.index == index) {
            if (x.up != up or x.carrier != carrier) was = flagsOf(x.up, x.carrier);
            x.up = up;
            x.carrier = carrier;
        };
    }
    if (was) |w| if (state_listener) |f| f(index, w);
}

/// Bring the link numbered `index` up or down (`SIOCSIFFLAGS`, `ip link
/// set`): false if there is none or it could not be.
pub fn setUp(index: u32, up: bool) bool {
    const l = get(index) orelse return false;
    return l.set_up(l.ctx, up);
}

/// Send `frame` through the link numbered `index`.
pub fn send(index: u32, frame: []const u8) SendError!void {
    const l = get(index) orelse return error.NotReady;
    if (!l.up) return error.NotReady;
    return l.send(l.ctx, frame);
}

/// What frames received go to: the packet sockets. Called by the link's
/// driver with no lock of the link's held; `frame` is valid only during
/// the call.
pub var receiver: ?*const fn (index: u32, frame: []const u8, outgoing: bool) void = null;

/// From a link's driver: `frame` (an Ethernet frame) came in on it.
pub fn deliver(index: u32, frame: []const u8) void {
    if (receiver) |r| r(index, frame, false);
}
