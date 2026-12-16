//! The machine's Wi-Fi as programs see it through `nl80211`: the one
//! `nl80211.Cfg` (the radios, their interfaces, what scans found), behind
//! a mutex, and the way in for each side of it. Programs come through
//! generic netlink sockets (`netlink.zig` hands their datagrams to
//! `request`); radios through `addRadio` and what they report
//! (`scanResult`, `scanDone`, `rxMgmt`, and the station layer's
//! `mlmeFrame`, `connectResult`, `disconnected`, `controlPortRx`). What either
//! causes to be told (`nl80211`'s events) is sent to the generic
//! netlink sockets that listen once the mutex is let go.
//!
//! A radio is called with the mutex held (`radio.Ops`) and reports later,
//! from a thread of its own, never from within such a call.

const std = @import("std");
const heap = @import("heap.zig");
const Mutex = @import("sync/mutex.zig").Mutex;
const clock = @import("clock.zig");
const netlink = @import("netlink.zig");
pub const nl80211 = @import("net/nl80211.zig");
const links = @import("net/links.zig");
pub const genl = nl80211.genl;
pub const radio = nl80211.radio;

var gate: Mutex = .{};
var cfg: nl80211.Cfg = .{ .allocator = heap.allocator, .new_ifindex = links.newIndex };

/// The events a change made, sent to their sockets (no lock held).
fn tell(ev: *nl80211.Events) void {
    for (ev.list.items) |e| netlink.genericEvent(e.group, e.port, e.bytes);
    ev.deinit();
}

/// A datagram a generic netlink socket of `port` sent, answered into
/// `out` (its parts the heap's).
pub fn request(bytes: []const u8, who: genl.Who, port: u32, opts: genl.AckOptions, out: *genl.Out) void {
    var ev: nl80211.Events = .{ .allocator = heap.allocator };
    {
        gate.lock();
        defer gate.unlock();
        nl80211.batch(&cfg, bytes, who, port, opts, out, &ev, clock.nanos());
    }
    tell(&ev);
}

/// The generic netlink socket of `port` is gone.
pub fn portClosed(port: u32) void {
    var ev: nl80211.Events = .{ .allocator = heap.allocator };
    {
        gate.lock();
        defer gate.unlock();
        cfg.portClosed(port, &ev);
    }
    tell(&ev);
}

/// A radio comes, with its first interface named `name`: its wiphy's
/// number, or null without room.
pub fn addRadio(r: radio.Radio, name: []const u8) ?u32 {
    var ev: nl80211.Events = .{ .allocator = heap.allocator };
    const idx = blk: {
        gate.lock();
        defer gate.unlock();
        break :blk cfg.addRadio(r, name, &ev);
    };
    tell(&ev);
    return idx;
}

pub fn removeRadio(idx: u32) void {
    var ev: nl80211.Events = .{ .allocator = heap.allocator };
    {
        gate.lock();
        defer gate.unlock();
        cfg.removeRadio(idx, &ev);
    }
    tell(&ev);
}

/// The interface numbered `ifindex` is up or down.
pub fn setUp(ifindex: u32, up: bool) bool {
    var ev: nl80211.Events = .{ .allocator = heap.allocator };
    const ok = blk: {
        gate.lock();
        defer gate.unlock();
        break :blk cfg.setUp(ifindex, up, &ev);
    };
    tell(&ev);
    return ok;
}

/// The first interface of wiphy `idx`: its number (0: none).
pub fn firstInterface(idx: u32) u32 {
    gate.lock();
    defer gate.unlock();
    for (cfg.ifaces) |i| if (i) |x| if (x.wiphy == idx) return x.ifindex;
    return 0;
}

/// The channel at `freq` of the radio `idx` as the regulatory domain
/// allows it (passive where it forbids sending first, `NO_IR`).
pub fn channel(idx: u32, freq: u32) ?radio.Channel {
    gate.lock();
    defer gate.unlock();
    return cfg.channelOf(idx, freq);
}

pub fn scanResult(idx: u32, r: radio.BssReport) bool {
    gate.lock();
    defer gate.unlock();
    return cfg.scanResult(idx, r, clock.nanos());
}

pub fn scanDone(idx: u32, aborted: bool) void {
    var ev: nl80211.Events = .{ .allocator = heap.allocator };
    {
        gate.lock();
        defer gate.unlock();
        cfg.scanDone(idx, aborted, &ev);
    }
    tell(&ev);
}

/// A management frame heard on interface `ifindex`, to the program that
/// registered for it; whether one had.
pub fn rxMgmt(ifindex: u32, freq: u32, signal_dbm: i32, frame: []const u8) bool {
    var ev: nl80211.Events = .{ .allocator = heap.allocator };
    const ok = blk: {
        gate.lock();
        defer gate.unlock();
        break :blk cfg.rxMgmt(ifindex, freq, signal_dbm, frame, &ev);
    };
    tell(&ev);
    return ok;
}

// What the station layer tells (`wlan.zig`, from its own thread, with
// none of its locks held).

/// A frame of a join (`AUTHENTICATE`, `ASSOCIATE`, `DEAUTHENTICATE`,
/// `DISASSOCIATE`) on interface `ifindex`.
pub fn mlmeFrame(ifindex: u32, cmd: u8, frame: []const u8, req_ie: []const u8) void {
    var ev: nl80211.Events = .{ .allocator = heap.allocator };
    {
        gate.lock();
        defer gate.unlock();
        cfg.mlmeFrame(ifindex, cmd, frame, req_ie, &ev);
    }
    tell(&ev);
}

pub fn mlmeTimeout(ifindex: u32, cmd: u8, bssid: radio.Addr) void {
    var ev: nl80211.Events = .{ .allocator = heap.allocator };
    {
        gate.lock();
        defer gate.unlock();
        cfg.mlmeTimeout(ifindex, cmd, bssid, &ev);
    }
    tell(&ev);
}

pub fn connectResult(ifindex: u32, bssid: radio.Addr, status: u16, req_ie: []const u8, resp_ie: []const u8) void {
    var ev: nl80211.Events = .{ .allocator = heap.allocator };
    {
        gate.lock();
        defer gate.unlock();
        cfg.connectResult(ifindex, bssid, status, req_ie, resp_ie, &ev);
    }
    tell(&ev);
}

pub fn disconnected(ifindex: u32, reason: u16, by_ap: bool) void {
    var ev: nl80211.Events = .{ .allocator = heap.allocator };
    {
        gate.lock();
        defer gate.unlock();
        cfg.disconnected(ifindex, reason, by_ap, &ev);
    }
    tell(&ev);
}

/// A frame of the control port to the program that owns the connection;
/// whether one does.
pub fn controlPortRx(ifindex: u32, src: radio.Addr, ethertype: u16, unencrypted: bool, payload: []const u8) bool {
    var ev: nl80211.Events = .{ .allocator = heap.allocator };
    const ok = blk: {
        gate.lock();
        defer gate.unlock();
        break :blk cfg.controlPortRx(ifindex, src, ethertype, unencrypted, payload, &ev);
    };
    tell(&ev);
    return ok;
}
