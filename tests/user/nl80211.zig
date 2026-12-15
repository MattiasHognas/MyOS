//! `/test/nl80211`: generic netlink and `nl80211` from ring 3, as
//! `wpa_supplicant` and `iw` use them, against the test kernel's radio
//! (one wiphy, 2.4 and 5 GHz, a scan that finds two networks and a
//! crowd). The family found by name through the controller, its groups
//! joined; the protocol's features; the wiphy dump split, with its
//! bands, ciphers and features; the interfaces, one made, changed and
//! taken away, each told on `config`; a scan asked for, told on `scan`
//! as begun and as done, and its results dumped, more than the socket's
//! queue holds, none lost; errors with extended ack; and a sender who
//! may not change anything (`EPERM`).
//!
//! Exits with 0, or the number of the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;

const NLMSG_ERROR = 2;
const NLMSG_DONE = 3;
const F_REQUEST = 1;
const F_MULTI = 2;
const F_ACK = 4;
const F_DUMP = 0x300;
const F_CAPPED = 0x100;
const F_ACK_TLVS = 0x200;
const GENL_ID_CTRL = 0x10;
const CTRL_CMD_GETFAMILY = 3;
const CTRL_ATTR_FAMILY_ID = 1;
const CTRL_ATTR_FAMILY_NAME = 2;
const CTRL_ATTR_MCAST_GROUPS = 7;
const CTRL_ATTR_MCAST_GRP_NAME = 1;
const CTRL_ATTR_MCAST_GRP_ID = 2;
const NLMSGERR_ATTR_MSG = 1;
const NLMSGERR_ATTR_OFFS = 2;

const CMD_GET_WIPHY = 1;
const CMD_NEW_WIPHY = 3;
const CMD_GET_INTERFACE = 5;
const CMD_SET_INTERFACE = 6;
const CMD_NEW_INTERFACE = 7;
const CMD_DEL_INTERFACE = 8;
const CMD_GET_SCAN = 32;
const CMD_TRIGGER_SCAN = 33;
const CMD_NEW_SCAN_RESULTS = 34;
const CMD_GET_PROTOCOL_FEATURES = 95;
const ATTR_WIPHY = 1;
const ATTR_WIPHY_NAME = 2;
const ATTR_IFINDEX = 3;
const ATTR_IFNAME = 4;
const ATTR_IFTYPE = 5;
const ATTR_WIPHY_BANDS = 22;
const ATTR_SCAN_SSIDS = 45;
const ATTR_BSS = 47;
const ATTR_SUPPORTED_COMMANDS = 50;
const ATTR_CIPHER_SUITES = 57;
const ATTR_FEATURE_FLAGS = 143;
const ATTR_PROTOCOL_FEATURES = 173;
const ATTR_SPLIT_WIPHY_DUMP = 174;
const ATTR_EXT_FEATURES = 217;
const BAND_ATTR_FREQS = 1;
const FREQUENCY_ATTR_FREQ = 1;
const BSS_BSSID = 1;
const BSS_FREQUENCY = 2;
const BSS_INFORMATION_ELEMENTS = 6;
const IFTYPE_STATION = 2;
const IFTYPE_MONITOR = 6;
const FEATURE_SAE = 1 << 5;
const CIPHER_CCMP = 0x000FAC04;
const CIPHER_GCMP = 0x000FAC08;
const CIPHER_BIP_CMAC_128 = 0x000FAC06;

/// `setresuid`'s "leave it".
const NONE: u64 = 0xFFFF_FFFF;

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

/// Attributes built for a request.
const Attrs = struct {
    buf: [512]u8 = @splat(0),
    len: usize = 0,

    fn put(a: *Attrs, kind: u16, data: []const u8) void {
        std.mem.writeInt(u16, a.buf[a.len..][0..2], @intCast(4 + data.len), .little);
        std.mem.writeInt(u16, a.buf[a.len..][2..4], kind, .little);
        @memcpy(a.buf[a.len + 4 ..][0..data.len], data);
        a.len += 4 + ((data.len + 3) & ~@as(usize, 3));
    }
    fn u32_(a: *Attrs, kind: u16, v: u32) void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .little);
        a.put(kind, &b);
    }
    fn open(a: *Attrs, kind: u16) usize {
        const at = a.len;
        a.put(kind, &.{});
        return at;
    }
    fn close(a: *Attrs, at: usize) void {
        std.mem.writeInt(u16, a.buf[at..][0..2], @intCast(a.len - at), .little);
    }
    fn bytes(a: *const Attrs) []const u8 {
        return a.buf[0..a.len];
    }
};

/// A request to `family`: command `cmd` with `attrs`.
fn ask(fd: u64, family: u16, flags: u16, seq: u32, cmd: u8, attrs: []const u8) u64 {
    var buf: [600]u8 = @splat(0);
    const len = 20 + attrs.len;
    std.mem.writeInt(u32, buf[0..4], @intCast(len), .little);
    std.mem.writeInt(u16, buf[4..6], family, .little);
    std.mem.writeInt(u16, buf[6..8], flags | F_REQUEST, .little);
    std.mem.writeInt(u32, buf[8..12], seq, .little);
    buf[16] = cmd;
    buf[17] = 1;
    @memcpy(buf[20..][0..attrs.len], attrs);
    const kernel: abi.SockaddrNl = .{};
    return lib.syscall6(Sys.sendto, fd, @intFromPtr(&buf), len, 0, @intFromPtr(&kernel), @sizeOf(abi.SockaddrNl));
}

/// One datagram (waiting for it up to the socket's timeout) and the
/// group it came to (`nl_groups` of its address).
const Got = struct { n: usize, groups: u32 };

fn recv(fd: u64, buf: []u8) ?Got {
    var from: abi.SockaddrNl = .{};
    var len: u32 = @sizeOf(abi.SockaddrNl);
    const n = lib.syscall6(Sys.recvfrom, fd, @intFromPtr(buf.ptr), buf.len, 0, @intFromPtr(&from), @intFromPtr(&len));
    if (lib.isError(n)) return null;
    if (from.pid != 0) return null; // (the kernel's)
    return .{ .n = n, .groups = from.groups };
}

const Msg = struct { kind: u16, flags: u16, seq: u32, cmd: u8, attrs: []const u8, whole: []const u8 };

/// The messages of a datagram in turn.
const Walk = struct {
    b: []const u8,
    at: usize = 0,

    fn next(w: *Walk) ?Msg {
        if (w.b.len - w.at < 16) return null;
        const len = std.mem.readInt(u32, w.b[w.at..][0..4], .little);
        if (len < 16 or len > w.b.len - w.at) return null;
        const m = w.b[w.at..][0..len];
        w.at += (len + 3) & ~@as(usize, 3);
        const kind = std.mem.readInt(u16, m[4..6], .little);
        return .{
            .kind = kind,
            .flags = std.mem.readInt(u16, m[6..8], .little),
            .seq = std.mem.readInt(u32, m[8..12], .little),
            .cmd = if (len >= 20) m[16] else 0,
            .attrs = if (len > 20 and kind >= 0x10) m[20..] else &.{},
            .whole = m,
        };
    }
};

/// The last attribute of `kind` among `attrs`.
fn find(attrs: []const u8, kind: u16) ?[]const u8 {
    var at: usize = 0;
    var found: ?[]const u8 = null;
    while (attrs.len - at >= 4) {
        const len = std.mem.readInt(u16, attrs[at..][0..2], .little);
        if (len < 4 or len > attrs.len - at) break;
        if (std.mem.readInt(u16, attrs[at..][2..4], .little) & 0x3FFF == kind) found = attrs[at + 4 ..][0 .. len - 4];
        at += (len + 3) & ~@as(usize, 3);
    }
    return found;
}

fn u32Of(d: []const u8) u32 {
    return std.mem.readInt(u32, d[0..4], .little);
}

/// The attributes nested in `d`, in turn.
const Nest = struct {
    d: []const u8,
    at: usize = 0,
    fn next(n: *Nest) ?struct { kind: u16, data: []const u8 } {
        if (n.d.len - n.at < 4) return null;
        const len = std.mem.readInt(u16, n.d[n.at..][0..2], .little);
        if (len < 4 or len > n.d.len - n.at) return null;
        const kind = std.mem.readInt(u16, n.d[n.at..][2..4], .little) & 0x3FFF;
        const data = n.d[n.at + 4 ..][0 .. len - 4];
        n.at += (len + 3) & ~@as(usize, 3);
        return .{ .kind = kind, .data = data };
    }
};

const empty: []const u8 = "";

var big: [16384]u8 = undefined;

/// The acknowledgement for `seq`, past events: its error (0: none); -1
/// if none came.
fn ackOf(fd: u64, seq: u32) i32 {
    for (0..16) |_| {
        const g = recv(fd, &big) orelse return -1;
        var w: Walk = .{ .b = big[0..g.n] };
        while (w.next()) |m| {
            if (m.kind == NLMSG_ERROR and m.seq == seq) return -std.mem.readInt(i32, m.whole[16..20], .little);
        }
    }
    return -1;
}

/// The next message of `family` with command `cmd`, past others (events
/// and answers); its datagram's group in `groups`. Copied to `into`.
fn waitFor(fd: u64, family: u16, cmd: u8, into: []u8, groups: *u32) ?[]const u8 {
    for (0..32) |_| {
        const g = recv(fd, &big) orelse return null;
        var w: Walk = .{ .b = big[0..g.n] };
        while (w.next()) |m| {
            if (m.kind == family and m.cmd == cmd) {
                @memcpy(into[0..m.attrs.len], m.attrs);
                groups.* = g.groups;
                return into[0..m.attrs.len];
            }
        }
    }
    return null;
}

/// A dump's messages for `seq` read to its DONE: the first one's
/// attributes copied to `into`, how many there were in `count`.
fn dumpFirst(fd: u64, seq: u32, into: []u8, count: *usize) ?[]const u8 {
    var first: ?[]const u8 = null;
    for (0..32) |_| {
        const g = recv(fd, &big) orelse return null;
        var w: Walk = .{ .b = big[0..g.n] };
        while (w.next()) |m| {
            if (m.seq != seq) continue;
            if (m.kind == NLMSG_DONE) return first;
            if (m.flags & F_MULTI == 0) return null;
            count.* += 1;
            if (first == null) {
                @memcpy(into[0..m.attrs.len], m.attrs);
                first = into[0..m.attrs.len];
            }
        }
    }
    return null;
}

fn setOpt(fd: u64, opt: u64, value: u32) u64 {
    var v = value;
    return lib.syscall6(Sys.setsockopt, fd, abi.SOL.NETLINK, opt, @intFromPtr(&v), 4, 0);
}

pub fn main() noreturn {
    run();
    _ = lib.syscall(Sys.exit_group, 0, 0, 0);
    unreachable;
}

fn run() void {
    const fd = lib.syscall(Sys.socket, abi.AF.NETLINK, abi.SOCK.RAW | abi.SOCK.CLOEXEC, abi.NETLINK.GENERIC);
    expect(!lib.isError(fd), 1);
    expect(setOpt(fd, abi.NETLINK.EXT_ACK, 1) == 0, 2);
    expect(setOpt(fd, abi.NETLINK.CAP_ACK, 1) == 0, 3);
    const tv: abi.TimeVal = .{ .sec = 5, .usec = 0 };
    expect(lib.syscall6(Sys.setsockopt, fd, abi.SOL.SOCKET, abi.SO.RCVTIMEO, @intFromPtr(&tv), @sizeOf(abi.TimeVal), 0) == 0, 4);

    // The family by name, and its groups.
    var a: Attrs = .{};
    a.put(CTRL_ATTR_FAMILY_NAME, "nl80211\x00");
    expect(!lib.isError(ask(fd, GENL_ID_CTRL, F_ACK, 1, CTRL_CMD_GETFAMILY, a.bytes())), 10);
    var family: u16 = 0;
    var group_scan: u32 = 0;
    var group_config: u32 = 0;
    {
        const g = recv(fd, &big) orelse return expect(false, 11);
        var w: Walk = .{ .b = big[0..g.n] };
        const m = w.next() orelse return expect(false, 12);
        expect(m.kind == GENL_ID_CTRL and m.seq == 1 and m.cmd == 1, 13);
        family = std.mem.readInt(u16, (find(m.attrs, CTRL_ATTR_FAMILY_ID) orelse return expect(false, 14))[0..2], .little);
        expect(family >= 19, 15);
        var groups: Nest = .{ .d = find(m.attrs, CTRL_ATTR_MCAST_GROUPS) orelse return expect(false, 16) };
        while (groups.next()) |grp| {
            const name = std.mem.sliceTo(find(grp.data, CTRL_ATTR_MCAST_GRP_NAME) orelse continue, 0);
            const id = u32Of(find(grp.data, CTRL_ATTR_MCAST_GRP_ID) orelse continue);
            if (std.mem.eql(u8, name, "scan")) group_scan = id;
            if (std.mem.eql(u8, name, "config")) group_config = id;
        }
        expect(group_scan != 0 and group_config != 0, 17);
        expect(ackOf(fd, 1) == 0, 18);
    }
    expect(setOpt(fd, abi.NETLINK.ADD_MEMBERSHIP, group_scan) == 0, 19);
    expect(setOpt(fd, abi.NETLINK.ADD_MEMBERSHIP, group_config) == 0, 20);

    // A family that is not there: ENOENT.
    a = .{};
    a.put(CTRL_ATTR_FAMILY_NAME, "nl802154\x00");
    _ = ask(fd, GENL_ID_CTRL, 0, 2, CTRL_CMD_GETFAMILY, a.bytes());
    expect(ackOf(fd, 2) == 2, 21);

    // The protocol's features: the split dump.
    _ = ask(fd, family, 0, 3, CMD_GET_PROTOCOL_FEATURES, &.{});
    {
        var into: [64]u8 = undefined;
        var g: u32 = 0;
        const at = waitFor(fd, family, CMD_GET_PROTOCOL_FEATURES, &into, &g) orelse return expect(false, 30);
        expect(u32Of(find(at, ATTR_PROTOCOL_FEATURES) orelse return expect(false, 31)) == 1, 32);
    }

    // The wiphy, split: many messages, the bands' channels one a message.
    a = .{};
    a.put(ATTR_SPLIT_WIPHY_DUMP, &.{});
    _ = ask(fd, family, F_DUMP, 4, CMD_GET_WIPHY, a.bytes());
    var wiphy: u32 = 0xFFFF_FFFF;
    {
        var parts: usize = 0;
        var channels: usize = 0;
        var ciphers_ok = false;
        var sae = false;
        var ext = false;
        var cmds = false;
        var done = false;
        while (!done) {
            const g = recv(fd, &big) orelse return expect(false, 40);
            var w: Walk = .{ .b = big[0..g.n] };
            while (w.next()) |m| {
                expect(m.seq == 4 and m.flags & F_MULTI != 0, 41);
                if (m.kind == NLMSG_DONE) {
                    expect(std.mem.readInt(i32, m.whole[16..20], .little) == 0, 42);
                    done = true;
                    break;
                }
                expect(m.kind == family and m.cmd == CMD_NEW_WIPHY, 43);
                parts += 1;
                wiphy = u32Of(find(m.attrs, ATTR_WIPHY) orelse return expect(false, 44));
                expect(std.mem.startsWith(u8, find(m.attrs, ATTR_WIPHY_NAME) orelse empty, "phy"), 45);
                if (find(m.attrs, ATTR_CIPHER_SUITES)) |c| {
                    var has: u32 = 0;
                    var i: usize = 0;
                    while (i + 4 <= c.len) : (i += 4) switch (u32Of(c[i..])) {
                        CIPHER_CCMP => has |= 1,
                        CIPHER_GCMP => has |= 2,
                        CIPHER_BIP_CMAC_128 => has |= 4,
                        else => {},
                    };
                    ciphers_ok = has == 7;
                }
                if (find(m.attrs, ATTR_FEATURE_FLAGS)) |f| sae = u32Of(f) & FEATURE_SAE != 0;
                if (find(m.attrs, ATTR_EXT_FEATURES) != null) ext = true;
                if (find(m.attrs, ATTR_SUPPORTED_COMMANDS) != null) cmds = true;
                if (find(m.attrs, ATTR_WIPHY_BANDS)) |bands| {
                    var bi: Nest = .{ .d = bands };
                    if (bi.next()) |band| {
                        expect(bi.next() == null, 46);
                        if (find(band.data, BAND_ATTR_FREQS)) |freqs| {
                            var fi: Nest = .{ .d = freqs };
                            var here: usize = 0;
                            while (fi.next()) |ch| : (here += 1) {
                                const f = u32Of(find(ch.data, FREQUENCY_ATTR_FREQ) orelse return expect(false, 47));
                                expect((f >= 2412 and f <= 2484) or (f >= 5170 and f <= 5900), 48);
                                channels += 1;
                            }
                            expect(here <= 1, 49);
                        }
                    }
                }
            }
        }
        expect(channels == 38, 50);
        expect(parts > 40, 51);
        expect(ciphers_ok, 52);
        expect(sae, 53);
        expect(ext, 54);
        expect(cmds, 55);
    }

    // Its interfaces: one station.
    _ = ask(fd, family, F_DUMP, 5, CMD_GET_INTERFACE, &.{});
    var ifindex: u32 = 0;
    {
        var into: [512]u8 = undefined;
        var count: usize = 0;
        const at = dumpFirst(fd, 5, &into, &count) orelse return expect(false, 60);
        expect(count == 1, 61);
        ifindex = u32Of(find(at, ATTR_IFINDEX) orelse return expect(false, 62));
        expect(u32Of(find(at, ATTR_IFTYPE) orelse return expect(false, 63)) == IFTYPE_STATION, 64);
        expect(u32Of(find(at, ATTR_WIPHY) orelse return expect(false, 65)) == wiphy, 66);
        expect((find(at, ATTR_IFNAME) orelse empty).len > 1, 67);
    }

    // A monitor interface made: the answer, and the word on `config`.
    a = .{};
    a.u32_(ATTR_WIPHY, wiphy);
    a.put(ATTR_IFNAME, "mon7\x00");
    a.u32_(ATTR_IFTYPE, IFTYPE_MONITOR);
    _ = ask(fd, family, F_ACK, 6, CMD_NEW_INTERFACE, a.bytes());
    var mon: u32 = 0;
    {
        var into: [512]u8 = undefined;
        var g: u32 = 0;
        const at = waitFor(fd, family, CMD_NEW_INTERFACE, &into, &g) orelse return expect(false, 70);
        // (The event comes first, to the group; the answer after.)
        expect(g == @as(u32, 1) << @intCast(group_config - 1), 71);
        mon = u32Of(find(at, ATTR_IFINDEX) orelse return expect(false, 72));
        expect(mon != ifindex, 73);
        expect(ackOf(fd, 6) == 0, 74);
    }
    // The station stays one (no change, nothing told); the monitor goes.
    a = .{};
    a.u32_(ATTR_IFINDEX, ifindex);
    a.u32_(ATTR_IFTYPE, IFTYPE_STATION);
    _ = ask(fd, family, F_ACK, 7, CMD_SET_INTERFACE, a.bytes());
    expect(ackOf(fd, 7) == 0, 75);
    a = .{};
    a.u32_(ATTR_IFINDEX, mon);
    _ = ask(fd, family, F_ACK, 8, CMD_DEL_INTERFACE, a.bytes());
    {
        var into: [512]u8 = undefined;
        var g: u32 = 0;
        const at = waitFor(fd, family, CMD_DEL_INTERFACE, &into, &g) orelse return expect(false, 76);
        expect(u32Of(find(at, ATTR_IFINDEX) orelse return expect(false, 77)) == mon, 78);
        expect(ackOf(fd, 8) == 0, 79);
    }

    // An interface type out of range: ERANGE, told where and why.
    a = .{};
    a.u32_(ATTR_IFINDEX, ifindex);
    a.u32_(ATTR_IFTYPE, 99);
    _ = ask(fd, family, 0, 9, CMD_SET_INTERFACE, a.bytes());
    {
        const g = recv(fd, &big) orelse return expect(false, 80);
        var w: Walk = .{ .b = big[0..g.n] };
        const m = w.next() orelse return expect(false, 81);
        expect(m.kind == NLMSG_ERROR and m.seq == 9, 82);
        expect(std.mem.readInt(i32, m.whole[16..20], .little) == -34, 83);
        expect(m.flags == F_CAPPED | F_ACK_TLVS, 84);
        const tlvs = m.whole[36..];
        expect(std.mem.eql(u8, std.mem.sliceTo(find(tlvs, NLMSGERR_ATTR_MSG) orelse empty, 0), "integer out of range"), 85);
        expect(u32Of(find(tlvs, NLMSGERR_ATTR_OFFS) orelse return expect(false, 86)) == 28, 87);
    }

    // A scan for any network: begun, told on `scan`; done, told again.
    a = .{};
    a.u32_(ATTR_IFINDEX, ifindex);
    const ssids = a.open(ATTR_SCAN_SSIDS);
    a.put(1, &.{});
    a.close(ssids);
    _ = ask(fd, family, F_ACK, 10, CMD_TRIGGER_SCAN, a.bytes());
    const scan_mask = @as(u32, 1) << @intCast(group_scan - 1);
    {
        var into: [1024]u8 = undefined;
        var g: u32 = 0;
        const at = waitFor(fd, family, CMD_TRIGGER_SCAN, &into, &g) orelse return expect(false, 90);
        expect(g == scan_mask, 91);
        expect(u32Of(find(at, ATTR_IFINDEX) orelse return expect(false, 92)) == ifindex, 93);
        expect(ackOf(fd, 10) == 0, 94);
        const done = waitFor(fd, family, CMD_NEW_SCAN_RESULTS, &into, &g) orelse return expect(false, 95);
        expect(g == scan_mask, 96);
        expect(u32Of(find(done, ATTR_IFINDEX) orelse return expect(false, 97)) == ifindex, 98);
    }

    // What it found: asked on another socket, closed with most of the
    // dump still waiting (the test kernel checks its memory came back),
    a = .{};
    a.u32_(ATTR_IFINDEX, ifindex);
    {
        const other = lib.syscall(Sys.socket, abi.AF.NETLINK, abi.SOCK.RAW | abi.SOCK.CLOEXEC, abi.NETLINK.GENERIC);
        expect(!lib.isError(other), 114);
        expect(ask(other, family, F_DUMP, 11, CMD_GET_SCAN, a.bytes()) == 20 + a.bytes().len, 115);
        expect(lib.syscall(Sys.close, other, 0, 0) == 0, 116);
    }
    // and on this one, read.
    _ = ask(fd, family, F_DUMP, 11, CMD_GET_SCAN, a.bytes());
    {
        var found: u32 = 0;
        var crowd: u32 = 0;
        var bytes: usize = 0;
        var done = false;
        while (!done) {
            const g = recv(fd, &big) orelse return expect(false, 100);
            bytes += g.n;
            var w: Walk = .{ .b = big[0..g.n] };
            while (w.next()) |m| {
                if (m.seq != 11) continue;
                if (m.kind == NLMSG_DONE) {
                    done = true;
                    break;
                }
                expect(m.kind == family and m.cmd == CMD_NEW_SCAN_RESULTS, 101);
                const bss = find(m.attrs, ATTR_BSS) orelse return expect(false, 102);
                expect((find(bss, BSS_BSSID) orelse empty).len == 6, 103);
                const ies = find(bss, BSS_INFORMATION_ELEMENTS) orelse return expect(false, 104);
                expect(ies.len >= 2 and ies[0] == 0 and ies[1] <= ies.len - 2, 105);
                const ssid = ies[2..][0..ies[1]];
                const freq = u32Of(find(bss, BSS_FREQUENCY) orelse return expect(false, 106));
                if (std.mem.eql(u8, ssid, "myos-home") and freq == 2437) found |= 1;
                if (std.mem.eql(u8, ssid, "myos-office") and freq == 5180) found |= 2;
                if (std.mem.eql(u8, ssid, "myos-crowd") and freq == 2412) crowd += 1;
            }
        }
        expect(found == 3, 107);
        // Every one of the crowd, though the dump was more than the
        // socket's queue (32 KiB) holds: its datagrams waited for room.
        expect(crowd == 60, 108);
        expect(bytes > 32 * 1024, 109);
    }

    // Who may not change anything: another effective user.
    expect(lib.syscall(Sys.setresuid, NONE, 1000, NONE) == 0, 110);
    a = .{};
    a.u32_(ATTR_IFINDEX, ifindex);
    _ = ask(fd, family, 0, 12, CMD_TRIGGER_SCAN, a.bytes());
    expect(ackOf(fd, 12) == 1, 111);
    // Reading still may.
    _ = ask(fd, family, F_ACK, 13, CMD_GET_PROTOCOL_FEATURES, &.{});
    expect(ackOf(fd, 13) == 0, 112);
    expect(lib.syscall(Sys.setresuid, NONE, 0, NONE) == 0, 113);

    expect(lib.syscall(Sys.close, fd, 0, 0) == 0, 120);
}
