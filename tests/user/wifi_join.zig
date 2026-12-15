//! `/test/wifi_join <wpa2|wpa3|wrong>`: joining a Wi-Fi network from
//! ring 3 over raw `nl80211`, as `wpa_supplicant` does, on the virtual
//! radio `wlan0` against an access point in a child process
//! (`wifi_ap.zig`, on the pair's other radio through `hwsim0`): `wlan0` brought up; a scan for the
//! network and its results; authentication (open, or SAE's commit and
//! confirm made here, with the Wi-Fi library, and carried by
//! `AUTHENTICATE`); association, the connection owned by this socket,
//! its EAPOL over the control port in `nl80211`; the 4-way handshake;
//! the keys installed (pairwise, group, and the integrity group key with
//! WPA3) and the AP authorized; then an ARP request and an ICMP echo
//! request to the AP over a packet socket on `wlan0`, encrypted, the
//! answers and a broadcast frame under the group key taken; the station
//! as `GET_STATION` tells it; and leaving. With `wrong`, the passphrase
//! is another: the AP turns the handshake down and the station is told
//! it was deauthenticated. Last, what the AP saw is checked.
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
const wifi = @import("wifi");
const ie = wifi.ie;
const sae = wifi.sae;
const kdf = wifi.kdf;
const eapol = wifi.eapol;
const wframe = wifi.frame;
const ap = @import("wifi_ap.zig");

const SSID = "myos-ci";
const PASSPHRASE = "correct horse battery";
const FREQ = 2412;
const AP_IP = [4]u8{ 192, 168, 50, 1 };
const OWN_IP = [4]u8{ 192, 168, 50, 2 };
const ETH_P_LOCAL: u16 = 0x88B5;
/// Scans made at the most before the network is taken as not there.
const SCANS = 20;

const NLMSG_ERROR = 2;
const NLMSG_DONE = 3;
const F_REQUEST = 1;
const F_MULTI = 2;
const F_ACK = 4;
const F_DUMP = 0x300;
const GENL_ID_CTRL = 0x10;
const CTRL_CMD_GETFAMILY = 3;
const CTRL_ATTR_FAMILY_ID = 1;
const CTRL_ATTR_FAMILY_NAME = 2;
const CTRL_ATTR_MCAST_GROUPS = 7;
const CTRL_ATTR_MCAST_GRP_NAME = 1;
const CTRL_ATTR_MCAST_GRP_ID = 2;

const CMD_SET_KEY = 10;
const CMD_NEW_KEY = 11;
const CMD_GET_STATION = 17;
const CMD_SET_STATION = 18;
const CMD_NEW_STATION = 19;
const CMD_GET_SCAN = 32;
const CMD_TRIGGER_SCAN = 33;
const CMD_NEW_SCAN_RESULTS = 34;
const CMD_AUTHENTICATE = 37;
const CMD_ASSOCIATE = 38;
const CMD_DEAUTHENTICATE = 39;
const CMD_CONNECT = 46;
const CMD_DISCONNECT = 48;
const CMD_CONTROL_PORT_FRAME = 129;

const ATTR_IFINDEX = 3;
const ATTR_MAC = 6;
const ATTR_KEY_SEQ = 10;
const ATTR_STA_INFO = 21;
const ATTR_WIPHY_FREQ = 38;
const ATTR_IE = 42;
const ATTR_SCAN_FREQUENCIES = 44;
const ATTR_SCAN_SSIDS = 45;
const ATTR_BSS = 47;
const ATTR_FRAME = 51;
const ATTR_SSID = 52;
const ATTR_AUTH_TYPE = 53;
const ATTR_REASON_CODE = 54;
const ATTR_TIMED_OUT = 65;
const ATTR_USE_MFP = 66;
const ATTR_STA_FLAGS2 = 67;
const ATTR_CONTROL_PORT = 68;
const ATTR_DISCONNECTED_BY_AP = 71;
const ATTR_STATUS_CODE = 72;
const ATTR_CIPHER_SUITES_PAIRWISE = 73;
const ATTR_CIPHER_SUITE_GROUP = 74;
const ATTR_WPA_VERSIONS = 75;
const ATTR_AKM_SUITES = 76;
const ATTR_KEY = 80;
const ATTR_CONTROL_PORT_ETHERTYPE = 102;
const ATTR_CONTROL_PORT_NO_ENCRYPT = 103;
const ATTR_AUTH_DATA = 156;
const ATTR_SOCKET_OWNER = 204;
const ATTR_CONTROL_PORT_OVER_NL80211 = 264;
const KEY_DATA = 1;
const KEY_IDX = 2;
const KEY_CIPHER = 3;
const KEY_SEQ = 4;
const KEY_DEFAULT = 5;
const KEY_TYPE = 7;
const KEYTYPE_GROUP = 0;
const KEYTYPE_PAIRWISE = 1;
const BSS_BSSID = 1;
const BSS_FREQUENCY = 2;
const BSS_INFORMATION_ELEMENTS = 6;
const AUTHTYPE_OPEN = 0;
const AUTHTYPE_SAE = 4;
const MFP_REQUIRED = 1;
const STA_FLAG_AUTHORIZED = 1;
const STA_FLAG_MFP = 4;
const STA_INFO_RX_PACKETS = 9;
const STA_INFO_TX_PACKETS = 10;
const STA_INFO_STA_FLAGS = 17;
const CIPHER_CCMP = 0x000FAC04;
const CIPHER_BIP_CMAC_128 = 0x000FAC06;

const SIOCGIFFLAGS = 0x8913;
const SIOCSIFFLAGS = 0x8914;
const SIOCGIFINDEX = 0x8933;
const IFF_UP = 0x1;
const IFF_RUNNING = 0x40;

/// The access point's process (0 in the AP itself, and once it is
/// collected).
var ap_child: u64 = 0;

/// A failing check ends the test, and its AP first: killed and
/// collected, so that nothing of this run is left on the air for the
/// next.
fn expect(ok: bool, check: u64) void {
    if (ok) return;
    if (ap_child != 0) {
        _ = lib.syscall(Sys.kill, ap_child, 9, 0); // SIGKILL
        _ = lib.syscall6(Sys.wait4, ap_child, 0, 0, 0, 0, 0);
    }
    _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

const Mode = enum { wpa2, wpa3, wrong };

// Netlink.

const Attrs = struct {
    buf: [1024]u8 = @splat(0),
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
    fn u16_(a: *Attrs, kind: u16, v: u16) void {
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, v, .little);
        a.put(kind, &b);
    }
    fn u8_(a: *Attrs, kind: u16, v: u8) void {
        a.put(kind, &.{v});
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

var seq_next: u32 = 1;

/// A request to `family` with an acknowledgement asked for: its sequence
/// number.
fn ask(to: u16, flags: u16, cmd: u8, attrs: []const u8) u32 {
    var buf: [1100]u8 = @splat(0);
    const len = 20 + attrs.len;
    const seq = seq_next;
    seq_next += 1;
    std.mem.writeInt(u32, buf[0..4], @intCast(len), .little);
    std.mem.writeInt(u16, buf[4..6], to, .little);
    std.mem.writeInt(u16, buf[6..8], flags | F_REQUEST | F_ACK, .little);
    std.mem.writeInt(u32, buf[8..12], seq, .little);
    buf[16] = cmd;
    buf[17] = 1;
    @memcpy(buf[20..][0..attrs.len], attrs);
    const kernel: abi.SockaddrNl = .{};
    const n = lib.syscall6(Sys.sendto, nl, @intFromPtr(&buf), len, 0, @intFromPtr(&kernel), @sizeOf(abi.SockaddrNl));
    expect(n == len, 2);
    return seq;
}

const Msg = struct { kind: u16, flags: u16, seq: u32, cmd: u8, attrs: []const u8, whole: []const u8 };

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

var nl: u64 = 0;
var family: u16 = 0;
var big: [32768]u8 = undefined;

/// Messages kept while waiting for another (events come between
/// answers): their bytes, in order.
var kept: [16384]u8 = undefined;
var kept_len: usize = 0;

fn recvAll() ?[]const u8 {
    var from: abi.SockaddrNl = .{};
    var len: u32 = @sizeOf(abi.SockaddrNl);
    const n = lib.syscall6(Sys.recvfrom, nl, @intFromPtr(&big), big.len, 0, @intFromPtr(&from), @intFromPtr(&len));
    if (lib.isError(n)) return null;
    return big[0..n];
}

/// The acknowledgement for `seq`: its error (0: none), keeping the
/// messages of `family` that come before it; -1 if none came.
fn ackOf(seq: u32) i32 {
    for (0..64) |_| {
        const b = recvAll() orelse return -1;
        var w: Walk = .{ .b = b };
        while (w.next()) |m| {
            if (m.kind == NLMSG_ERROR and m.seq == seq) return -std.mem.readInt(i32, m.whole[16..20], .little);
            if (m.kind == family) keep(m.whole);
        }
    }
    return -1;
}

fn keep(m: []const u8) void {
    const n = (m.len + 3) & ~@as(usize, 3);
    if (kept_len + n > kept.len) return;
    @memcpy(kept[kept_len..][0..m.len], m);
    kept_len += n;
}

/// The next message of `family` with one of `cmds`, from those kept or
/// those that come: its command and attributes copied to `into`.
const Event = struct { cmd: u8, attrs: []const u8 };

fn event(cmds: []const u8, into: []u8) ?Event {
    {
        var w: Walk = .{ .b = kept[0..kept_len] };
        while (w.next()) |m| {
            if (std.mem.indexOfScalar(u8, cmds, m.cmd) == null) continue;
            @memcpy(into[0..m.attrs.len], m.attrs);
            const cmd = m.cmd;
            // Taken out of those kept.
            const start = w.at - ((m.whole.len + 3) & ~@as(usize, 3));
            std.mem.copyForwards(u8, kept[start..], kept[w.at..kept_len]);
            kept_len -= w.at - start;
            return .{ .cmd = cmd, .attrs = into[0..m.attrs.len] };
        }
    }
    for (0..64) |_| {
        const b = recvAll() orelse return null;
        var w: Walk = .{ .b = b };
        var found: ?Event = null;
        while (w.next()) |m| {
            if (m.kind != family) continue;
            if (found == null and std.mem.indexOfScalar(u8, cmds, m.cmd) != null) {
                @memcpy(into[0..m.attrs.len], m.attrs);
                found = .{ .cmd = m.cmd, .attrs = into[0..m.attrs.len] };
            } else keep(m.whole);
        }
        if (found) |f| return f;
    }
    return null;
}

fn setOpt(opt: u64, value: u32) u64 {
    var v = value;
    return lib.syscall6(Sys.setsockopt, nl, abi.SOL.NETLINK, opt, @intFromPtr(&v), 4, 0);
}

// The interface.

fn named(name: []const u8) [40]u8 {
    var r: [40]u8 = @splat(0);
    @memcpy(r[0..name.len], name);
    return r;
}

fn ifreq(fd: u64, request: u64, r: *[40]u8) u64 {
    return lib.syscall(Sys.ioctl, fd, request, @intFromPtr(r));
}

fn rand(buf: []u8) void {
    expect(lib.syscall(Sys.getrandom, @intFromPtr(buf.ptr), buf.len, 0) == buf.len, 3);
}

pub fn main() noreturn {
    const args = lib.argv();
    expect(args.len == 2, 1);
    const arg = std.mem.span(args[1]);
    const mode: Mode = if (std.mem.eql(u8, arg, "wpa3")) .wpa3 else if (std.mem.eql(u8, arg, "wrong")) .wrong else .wpa2;

    // The access point, in a child of its own (gone with this process).
    var stop: [2]i32 = undefined;
    var result: [2]i32 = undefined;
    var ready: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&stop), abi.O.CLOEXEC, 0) == 0, 140);
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&result), abi.O.CLOEXEC, 0) == 0, 141);
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&ready), abi.O.CLOEXEC, 0) == 0, 138);
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    expect(!lib.isError(child), 142);
    if (child == 0) {
        _ = lib.syscall(Sys.prctl, 1, 9, 0); // PR_SET_PDEATHSIG, SIGKILL
        accessPoint(if (mode == .wpa3) .wpa3 else .wpa2, @intCast(stop[0]), @intCast(ready[1]), @intCast(result[1]));
    }
    ap_child = child;
    // The access point set up before the scan (in a Debug build its key
    // takes a while; a scan before it would find nothing).
    _ = lib.syscall(Sys.close, @intCast(ready[1]), 0, 0);
    var r: [1]u8 = undefined;
    expect(lib.syscall(Sys.read, @intCast(ready[0]), @intFromPtr(&r), 1) == 1, 139);

    run(mode);

    // What the AP saw.
    _ = lib.syscall(Sys.write, @intCast(stop[1]), @intFromPtr("x"), 1);
    var c: ap.Counters = undefined;
    expect(lib.syscall(Sys.read, @intCast(result[0]), @intFromPtr(&c), @sizeOf(ap.Counters)) == @sizeOf(ap.Counters), 143);
    var status: i32 = 0;
    const waited = lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0);
    if (waited == child) ap_child = 0;
    expect(waited == child and status == 0, 144);
    expect(c.auths == 1 and c.assocs == 1, 145);
    switch (mode) {
        .wpa2, .wpa3 => {
            expect(c.handshakes == 1 and c.arps == 1 and c.echoes == 1, 146);
            expect(c.deauths_rx == 1, 147);
            expect(c.rx_dropped == 0, 137);
            // Protected with WPA3, not with WPA2.
            expect(c.protected_deauths_rx == @intFromBool(mode == .wpa3), 148);
        },
        .wrong => expect(c.bad_mic == 1 and c.handshakes == 0 and c.echoes == 0, 149),
    }
    _ = lib.syscall(Sys.exit_group, 0, 0, 0);
    unreachable;
}

/// The child: the AP on `hwsim0` until `stop` is readable, its counters
/// then written to `result`.
fn accessPoint(mode: ap.Mode, stop: u64, ready: u64, result: u64) noreturn {
    const pk = lib.syscall(Sys.socket, abi.AF.PACKET, abi.SOCK.RAW | abi.SOCK.CLOEXEC, htons(abi.ETH_P_ALL));
    if (lib.isError(pk)) lib.exit(150);
    const udp = lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.DGRAM | abi.SOCK.CLOEXEC, 0);
    var r = named("hwsim0");
    if (ifreq(udp, SIOCGIFINDEX, &r) != 0) lib.exit(151);
    const ll: abi.SockaddrLl = .{ .protocol = htons(abi.ETH_P_ALL), .ifindex = std.mem.readInt(i32, r[16..20], .little) };
    if (lib.syscall(Sys.bind, pk, @intFromPtr(&ll), @sizeOf(abi.SockaddrLl)) != 0) lib.exit(152);
    const c = ap.run(pk, stop, ready, mode, SSID, PASSPHRASE, FREQ) orelse lib.exit(153);
    _ = lib.syscall(Sys.write, result, @intFromPtr(&c), @sizeOf(ap.Counters));
    lib.exit(0);
}

fn run(mode: Mode) void {
    nl = lib.syscall(Sys.socket, abi.AF.NETLINK, abi.SOCK.RAW | abi.SOCK.CLOEXEC, abi.NETLINK.GENERIC);
    expect(!lib.isError(nl), 4);
    const tv: abi.TimeVal = .{ .sec = 10, .usec = 0 };
    expect(lib.syscall6(Sys.setsockopt, nl, abi.SOL.SOCKET, abi.SO.RCVTIMEO, @intFromPtr(&tv), @sizeOf(abi.TimeVal), 0) == 0, 5);

    // The family, and its groups "scan" and "mlme".
    var a: Attrs = .{};
    a.put(CTRL_ATTR_FAMILY_NAME, "nl80211\x00");
    family = GENL_ID_CTRL;
    _ = ask(GENL_ID_CTRL, 0, CTRL_CMD_GETFAMILY, a.bytes());
    var group_scan: u32 = 0;
    var group_mlme: u32 = 0;
    {
        var into: [2048]u8 = undefined;
        const m = event(&.{1}, &into) orelse return expect(false, 6);
        family = std.mem.readInt(u16, (find(m.attrs, CTRL_ATTR_FAMILY_ID) orelse return expect(false, 7))[0..2], .little);
        var groups: Nest = .{ .d = find(m.attrs, CTRL_ATTR_MCAST_GROUPS) orelse return expect(false, 8) };
        while (groups.next()) |grp| {
            const name = std.mem.sliceTo(find(grp.data, CTRL_ATTR_MCAST_GRP_NAME) orelse continue, 0);
            const id = u32Of(find(grp.data, CTRL_ATTR_MCAST_GRP_ID) orelse continue);
            if (std.mem.eql(u8, name, "scan")) group_scan = id;
            if (std.mem.eql(u8, name, "mlme")) group_mlme = id;
        }
        expect(group_scan != 0 and group_mlme != 0, 9);
    }
    expect(setOpt(abi.NETLINK.ADD_MEMBERSHIP, group_scan) == 0, 11);
    expect(setOpt(abi.NETLINK.ADD_MEMBERSHIP, group_mlme) == 0, 12);

    // wlan0: its number, brought up (not running: no link yet).
    const udp = lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.DGRAM | abi.SOCK.CLOEXEC, 0);
    expect(!lib.isError(udp), 13);
    var r = named("wlan0");
    expect(ifreq(udp, SIOCGIFINDEX, &r) == 0, 14);
    const ifindex = std.mem.readInt(u32, r[16..20], .little);
    r = named("wlan0");
    std.mem.writeInt(u16, r[16..18], IFF_UP, .little);
    expect(ifreq(udp, SIOCSIFFLAGS, &r) == 0, 15);
    r = named("wlan0");
    expect(ifreq(udp, SIOCGIFFLAGS, &r) == 0 and std.mem.readInt(u16, r[16..18], .little) & (IFF_UP | IFF_RUNNING) == IFF_UP, 16);

    // A scan for the network on its channel, and its results; again
    // while it is not among them, as `wpa_supplicant` scans again: a
    // scan listens a few milliseconds after its probe, and the AP, a
    // process, may not have run in them on a busy machine.
    var ev_buf: [4096]u8 = undefined;
    var bssid: [6]u8 = undefined;
    var bss_ies: [512]u8 = undefined;
    var bss_ies_len: usize = 0;
    var found = false;
    for (0..SCANS) |_| {
        a = .{};
        a.u32_(ATTR_IFINDEX, ifindex);
        const ss = a.open(ATTR_SCAN_SSIDS);
        a.put(1, SSID);
        a.close(ss);
        const sf = a.open(ATTR_SCAN_FREQUENCIES);
        a.u32_(0, FREQ);
        a.close(sf);
        expect(ackOf(ask(family, 0, CMD_TRIGGER_SCAN, a.bytes())) == 0, 20);
        _ = event(&.{CMD_NEW_SCAN_RESULTS}, &ev_buf) orelse return expect(false, 21);
        a = .{};
        a.u32_(ATTR_IFINDEX, ifindex);
        const seq = ask(family, F_DUMP, CMD_GET_SCAN, a.bytes());
        var done = false;
        while (!done) {
            const b = recvAll() orelse return expect(false, 22);
            var w: Walk = .{ .b = b };
            while (w.next()) |m| {
                if (m.seq != seq) {
                    if (m.kind == family) keep(m.whole);
                    continue;
                }
                if (m.kind == NLMSG_DONE) {
                    done = true;
                    break;
                }
                const bss = find(m.attrs, ATTR_BSS) orelse continue;
                const ies = find(bss, BSS_INFORMATION_ELEMENTS) orelse continue;
                const ssid = ie.find(ies, ie.Id.ssid) orelse continue;
                if (!std.mem.eql(u8, ssid.data, SSID)) continue;
                expect(u32Of(find(bss, BSS_FREQUENCY) orelse return expect(false, 23)) == FREQ, 24);
                bssid = (find(bss, BSS_BSSID) orelse return expect(false, 25))[0..6].*;
                @memcpy(bss_ies[0..ies.len], ies);
                bss_ies_len = ies.len;
                found = true;
            }
        }
        if (found) break;
    }
    expect(found, 26);
    const ap_rsn_elem = blk: {
        const e = ie.find(bss_ies[0..bss_ies_len], ie.Id.rsn) orelse return expect(false, 27);
        const at = @intFromPtr(e.data.ptr) - @intFromPtr(&bss_ies) - 2;
        break :blk bss_ies[at..][0 .. e.data.len + 2];
    };
    const ap_rsn = ie.parseRsnElement(ap_rsn_elem) catch return expect(false, 28);
    const wpa3 = mode == .wpa3;
    const akm: ie.Suite = if (wpa3) ie.Akm.sae else ie.Akm.psk;
    expect(ap_rsn.hasAkm(akm), 29);
    expect((ap_rsn.capabilities & ie.RSN_CAP_MFPR != 0) == wpa3, 30);

    // Authentication.
    const passphrase: []const u8 = if (mode == .wrong) "not the passphrase" else PASSPHRASE;
    var pmk: [32]u8 = undefined;
    if (wpa3) {
        pmk = saeJoin(ifindex, bssid, passphrase);
    } else {
        a = .{};
        a.u32_(ATTR_IFINDEX, ifindex);
        a.put(ATTR_MAC, &bssid);
        a.put(ATTR_SSID, SSID);
        a.u32_(ATTR_WIPHY_FREQ, FREQ);
        a.u32_(ATTR_AUTH_TYPE, AUTHTYPE_OPEN);
        expect(ackOf(ask(family, 0, CMD_AUTHENTICATE, a.bytes())) == 0, 40);
        const e = event(&.{CMD_AUTHENTICATE}, &ev_buf) orelse return expect(false, 41);
        const f = find(e.attrs, ATTR_FRAME) orelse return expect(false, 42);
        const au = wframe.parseAuth(f[24..]) catch return expect(false, 43);
        expect(au.transaction == 2 and au.status == 0, 44);
        pmk = kdf.pmkFromPassphrase(passphrase, SSID) catch return expect(false, 45);
    }

    // Association: the RSN element this station sends, the control port
    // over nl80211, owned by this socket.
    var own_rsn_buf: [64]u8 = undefined;
    const own_rsn = blk: {
        var rr: ie.Rsn = .{ .group = ie.Cipher.ccmp128 };
        rr.pairwise[0] = ie.Cipher.ccmp128;
        rr.pairwise_count = 1;
        rr.akm[0] = akm;
        rr.akm_count = 1;
        if (wpa3) {
            rr.capabilities = ie.RSN_CAP_MFPC | ie.RSN_CAP_MFPR;
            rr.group_mgmt = ie.Cipher.bip_cmac128;
        }
        var w: wframe.Writer = .{ .buf = &own_rsn_buf };
        ie.putRsn(&w, &rr) catch return expect(false, 50);
        break :blk w.written();
    };
    a = .{};
    a.u32_(ATTR_IFINDEX, ifindex);
    a.put(ATTR_MAC, &bssid);
    a.put(ATTR_SSID, SSID);
    a.u32_(ATTR_WIPHY_FREQ, FREQ);
    a.put(ATTR_IE, own_rsn);
    a.put(ATTR_CONTROL_PORT, &.{});
    a.u16_(ATTR_CONTROL_PORT_ETHERTYPE, 0x888E);
    a.put(ATTR_CONTROL_PORT_NO_ENCRYPT, &.{});
    a.put(ATTR_CONTROL_PORT_OVER_NL80211, &.{});
    a.put(ATTR_SOCKET_OWNER, &.{});
    a.u32_(ATTR_WPA_VERSIONS, 2);
    a.u32_(ATTR_CIPHER_SUITES_PAIRWISE, CIPHER_CCMP);
    a.u32_(ATTR_CIPHER_SUITE_GROUP, CIPHER_CCMP);
    a.u32_(ATTR_AKM_SUITES, akm);
    if (wpa3) a.u32_(ATTR_USE_MFP, MFP_REQUIRED);
    expect(ackOf(ask(family, 0, CMD_ASSOCIATE, a.bytes())) == 0, 51);
    {
        const e = event(&.{CMD_ASSOCIATE}, &ev_buf) orelse return expect(false, 52);
        const f = find(e.attrs, ATTR_FRAME) orelse return expect(false, 53);
        const ar = wframe.parseAssocResp(f[24..]) catch return expect(false, 54);
        expect(ar.status == 0 and ar.aid == 1, 55);
        const c = event(&.{CMD_CONNECT}, &ev_buf) orelse return expect(false, 56);
        expect(std.mem.readInt(u16, (find(c.attrs, ATTR_STATUS_CODE) orelse return expect(false, 57))[0..2], .little) == 0, 58);
        expect(std.mem.eql(u8, (find(c.attrs, ATTR_MAC) orelse return expect(false, 59))[0..6], &bssid), 60);
    }
    // Associated, not authorized: no carrier yet.
    r = named("wlan0");
    expect(ifreq(udp, SIOCGIFFLAGS, &r) == 0 and std.mem.readInt(u16, r[16..18], .little) & IFF_RUNNING == 0, 61);

    // The 4-way handshake over the control port.
    var own_addr: [6]u8 = undefined;
    {
        r = named("wlan0");
        expect(ifreq(udp, 0x8927, &r) == 0, 62); // SIOCGIFHWADDR
        own_addr = r[18..24].*;
    }
    var snonce: [32]u8 = undefined;
    rand(&snonce);
    var supp: eapol.Supplicant = .{
        .akm = akm,
        .pairwise = ie.Cipher.ccmp128,
        .pmk = pmk,
        .spa = own_addr,
        .aa = bssid,
        .snonce = snonce,
        .own_rsn = own_rsn,
        .ap_rsn = ap_rsn_elem,
    };
    var installed: ?eapol.Install = null;
    while (installed == null) {
        const e = event(&.{ CMD_CONTROL_PORT_FRAME, CMD_DISCONNECT }, &ev_buf) orelse return expect(false, 70);
        if (e.cmd == CMD_DISCONNECT) {
            // Another passphrase: the AP turned the second message down.
            expect(mode == .wrong, 71);
            expect(find(e.attrs, ATTR_DISCONNECTED_BY_AP) != null, 72);
            expect(std.mem.readInt(u16, (find(e.attrs, ATTR_REASON_CODE) orelse return expect(false, 73))[0..2], .little) == 15, 74);
            r = named("wlan0");
            expect(ifreq(udp, SIOCGIFFLAGS, &r) == 0 and std.mem.readInt(u16, r[16..18], .little) & IFF_RUNNING == 0, 75);
            return;
        }
        expect(std.mem.eql(u8, (find(e.attrs, ATTR_MAC) orelse return expect(false, 76))[0..6], &bssid), 77);
        expect(std.mem.readInt(u16, (find(e.attrs, ATTR_CONTROL_PORT_ETHERTYPE) orelse return expect(false, 78))[0..2], .little) == 0x888E, 79);
        const step = supp.receive(find(e.attrs, ATTR_FRAME) orelse return expect(false, 80)) catch return expect(false, 81);
        if (step.reply) |reply| {
            a = .{};
            a.u32_(ATTR_IFINDEX, ifindex);
            a.put(ATTR_MAC, &bssid);
            a.u16_(ATTR_CONTROL_PORT_ETHERTYPE, 0x888E);
            a.put(ATTR_FRAME, reply);
            expect(ackOf(ask(family, 0, CMD_CONTROL_PORT_FRAME, a.bytes())) == 0, 82);
        }
        installed = step.install;
    }
    expect(mode != .wrong, 83);
    const keys = installed.?;
    const ptk = keys.ptk orelse return expect(false, 84);
    const gtk = keys.gtk orelse return expect(false, 85);
    expect((keys.igtk != null) == wpa3, 86);

    // The keys: pairwise, group (from the counter the AP gave), and with
    // WPA3 the integrity group key; then the AP authorized.
    a = .{};
    a.u32_(ATTR_IFINDEX, ifindex);
    a.put(ATTR_MAC, &bssid);
    {
        const k = a.open(ATTR_KEY);
        a.put(KEY_DATA, ptk.temporal());
        a.u32_(KEY_CIPHER, CIPHER_CCMP);
        a.u8_(KEY_IDX, 0);
        a.u32_(KEY_TYPE, KEYTYPE_PAIRWISE);
        a.close(k);
    }
    expect(ackOf(ask(family, 0, CMD_NEW_KEY, a.bytes())) == 0, 90);
    a = .{};
    a.u32_(ATTR_IFINDEX, ifindex);
    {
        const k = a.open(ATTR_KEY);
        a.put(KEY_DATA, gtk.bytes());
        a.u32_(KEY_CIPHER, CIPHER_CCMP);
        a.u8_(KEY_IDX, gtk.id);
        a.put(KEY_SEQ, keys.gtk_rsc[0..6]);
        a.u32_(KEY_TYPE, KEYTYPE_GROUP);
        a.close(k);
    }
    expect(ackOf(ask(family, 0, CMD_NEW_KEY, a.bytes())) == 0, 91);
    if (keys.igtk) |ig| {
        a = .{};
        a.u32_(ATTR_IFINDEX, ifindex);
        const k = a.open(ATTR_KEY);
        a.put(KEY_DATA, ig.bytes());
        a.u32_(KEY_CIPHER, CIPHER_BIP_CMAC_128);
        a.u8_(KEY_IDX, @intCast(ig.id));
        a.put(KEY_SEQ, &ig.ipn);
        a.close(k);
        expect(ackOf(ask(family, 0, CMD_NEW_KEY, a.bytes())) == 0, 92);
    }
    // The group key as the default (wpa_supplicant's SET_KEY).
    a = .{};
    a.u32_(ATTR_IFINDEX, ifindex);
    {
        const k = a.open(ATTR_KEY);
        a.u8_(KEY_IDX, gtk.id);
        a.put(KEY_DEFAULT, &.{});
        a.close(k);
    }
    expect(ackOf(ask(family, 0, CMD_SET_KEY, a.bytes())) == 0, 93);
    // A key of a length its cipher does not have: EINVAL.
    a = .{};
    a.u32_(ATTR_IFINDEX, ifindex);
    a.put(ATTR_MAC, &bssid);
    {
        const k = a.open(ATTR_KEY);
        a.put(KEY_DATA, ptk.temporal()[0..5]);
        a.u32_(KEY_CIPHER, CIPHER_CCMP);
        a.u8_(KEY_IDX, 0);
        a.close(k);
    }
    expect(ackOf(ask(family, 0, CMD_NEW_KEY, a.bytes())) == 22, 94);
    a = .{};
    a.u32_(ATTR_IFINDEX, ifindex);
    a.put(ATTR_MAC, &bssid);
    var flags2: [8]u8 = undefined;
    std.mem.writeInt(u32, flags2[0..4], 1 << STA_FLAG_AUTHORIZED, .little);
    std.mem.writeInt(u32, flags2[4..8], 1 << STA_FLAG_AUTHORIZED, .little);
    a.put(ATTR_STA_FLAGS2, &flags2);
    expect(ackOf(ask(family, 0, CMD_SET_STATION, a.bytes())) == 0, 95);
    // Authorized: the carrier is there.
    r = named("wlan0");
    expect(ifreq(udp, SIOCGIFFLAGS, &r) == 0 and std.mem.readInt(u16, r[16..18], .little) & (IFF_UP | IFF_RUNNING) == IFF_UP | IFF_RUNNING, 96);

    // Data over wlan0: ARP for the AP, then a ping, through a packet
    // socket; the answers, and the AP's broadcast under the group key.
    const pk = lib.syscall(Sys.socket, abi.AF.PACKET, abi.SOCK.RAW | abi.SOCK.CLOEXEC, htons(abi.ETH_P_ALL));
    expect(!lib.isError(pk), 100);
    const ll: abi.SockaddrLl = .{ .protocol = htons(abi.ETH_P_ALL), .ifindex = @intCast(ifindex) };
    expect(lib.syscall(Sys.bind, pk, @intFromPtr(&ll), @sizeOf(abi.SockaddrLl)) == 0, 101);
    const ptv: abi.TimeVal = .{ .sec = 5, .usec = 0 };
    expect(lib.syscall6(Sys.setsockopt, pk, abi.SOL.SOCKET, abi.SO.RCVTIMEO, @intFromPtr(&ptv), @sizeOf(abi.TimeVal), 0) == 0, 102);
    var out: [128]u8 = undefined;
    // ARP request, broadcast.
    @memset(out[0..6], 0xFF);
    @memcpy(out[6..12], &own_addr);
    std.mem.writeInt(u16, out[12..14], 0x0806, .big);
    const arp_req = [_]u8{ 0, 1, 8, 0, 6, 4, 0, 1 } ++ @as([20]u8, @splat(0));
    @memcpy(out[14..42], &arp_req);
    @memcpy(out[22..28], &own_addr);
    @memcpy(out[28..32], &OWN_IP);
    @memcpy(out[38..42], &AP_IP);
    expect(lib.syscall6(Sys.sendto, pk, @intFromPtr(&out), 42, 0, 0, 0) == 42, 103);
    var in: [1600]u8 = undefined;
    {
        const n = recvFrame(pk, &in, 0x0806) orelse return expect(false, 104);
        expect(n >= 42 and std.mem.readInt(u16, in[20..22], .big) == 2 and std.mem.eql(u8, in[22..28], &bssid) and std.mem.eql(u8, in[28..32], &AP_IP), 105);
    }
    // An echo request.
    @memcpy(out[0..6], &bssid);
    std.mem.writeInt(u16, out[12..14], 0x0800, .big);
    const ip = out[14..][0..20];
    ip.* = .{ 0x45, 0, 0, 20 + 16, 0, 1, 0, 0, 64, 1, 0, 0 } ++ OWN_IP ++ AP_IP;
    std.mem.writeInt(u16, ip[10..12], checksum(ip), .big);
    const icmp = out[34..][0..16];
    icmp.* = .{ 8, 0, 0, 0, 0x12, 0x34, 0, 1 } ++ "myos-wifi".*[0..8].*;
    std.mem.writeInt(u16, icmp[2..4], checksum(icmp), .big);
    expect(lib.syscall6(Sys.sendto, pk, @intFromPtr(&out), 50, 0, 0, 0) == 50, 106);
    {
        const n = recvFrame(pk, &in, 0x0800) orelse return expect(false, 107);
        expect(n == 50 and in[14 + 9] == 1 and in[34] == 0 and std.mem.eql(u8, in[34 + 4 .. 34 + 16], icmp[4..16]), 108);
        expect(std.mem.eql(u8, in[26..30], &AP_IP), 109);
    }
    {
        const n = recvFrame(pk, &in, ETH_P_LOCAL) orelse return expect(false, 110);
        expect(std.mem.eql(u8, in[0..6], &@as([6]u8, @splat(0xFF))) and std.mem.eql(u8, in[14..n], "myos-group"), 111);
    }

    // The station as GET_STATION tells it.
    a = .{};
    a.u32_(ATTR_IFINDEX, ifindex);
    a.put(ATTR_MAC, &bssid);
    {
        const seq = ask(family, 0, CMD_GET_STATION, a.bytes());
        const e = event(&.{CMD_NEW_STATION}, &ev_buf) orelse return expect(false, 120);
        const info = find(e.attrs, ATTR_STA_INFO) orelse return expect(false, 121);
        expect(u32Of(find(info, STA_INFO_RX_PACKETS) orelse return expect(false, 122)) >= 3, 123);
        expect(u32Of(find(info, STA_INFO_TX_PACKETS) orelse return expect(false, 124)) >= 2, 125);
        const fl = find(info, STA_INFO_STA_FLAGS) orelse return expect(false, 126);
        const set = std.mem.readInt(u32, fl[4..8], .little);
        expect(set & (1 << STA_FLAG_AUTHORIZED) != 0, 127);
        expect((set & (1 << STA_FLAG_MFP) != 0) == wpa3, 128);
        expect(ackOf(seq) == 0, 129);
    }

    // Leaving: the deauthentication sent (protected with WPA3), told.
    a = .{};
    a.u32_(ATTR_IFINDEX, ifindex);
    a.u16_(ATTR_REASON_CODE, 3);
    expect(ackOf(ask(family, 0, CMD_DISCONNECT, a.bytes())) == 0, 130);
    {
        const e = event(&.{CMD_DISCONNECT}, &ev_buf) orelse return expect(false, 131);
        expect(find(e.attrs, ATTR_DISCONNECTED_BY_AP) == null, 132);
    }
    r = named("wlan0");
    expect(ifreq(udp, SIOCGIFFLAGS, &r) == 0 and std.mem.readInt(u16, r[16..18], .little) & IFF_RUNNING == 0, 133);
    // Not connected now: ENOTCONN.
    expect(ackOf(ask(family, 0, CMD_DISCONNECT, a.bytes())) == 107, 134);
}

/// SAE with the AP over `AUTHENTICATE`: the commit and confirm made here,
/// the AP's checked; the PMK.
fn saeJoin(ifindex: u32, bssid: [6]u8, passphrase: []const u8) [32]u8 {
    var own: [6]u8 = undefined;
    {
        const udp = lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.DGRAM | abi.SOCK.CLOEXEC, 0);
        var r = named("wlan0");
        expect(ifreq(udp, 0x8927, &r) == 0, 31);
        own = r[18..24].*;
        _ = lib.syscall(Sys.close, udp, 0, 0);
    }
    const pwe = sae.pweHuntingPecking(own, bssid, passphrase) catch {
        expect(false, 32);
        unreachable;
    };
    var commit: sae.Commit = undefined;
    while (true) {
        var r1: [32]u8 = undefined;
        var r2: [32]u8 = undefined;
        rand(&r1);
        rand(&r2);
        r1[0] &= 0x7F;
        r2[0] &= 0x7F;
        commit = sae.Commit.init(pwe, r1, r2) catch continue;
        break;
    }
    var data: [4 + sae.COMMIT_LEN]u8 = undefined;
    std.mem.writeInt(u16, data[0..2], 1, .little);
    std.mem.writeInt(u16, data[2..4], 0, .little);
    commit.encode(data[4..][0..sae.COMMIT_LEN]);
    var a: Attrs = .{};
    a.u32_(ATTR_IFINDEX, ifindex);
    a.put(ATTR_MAC, &bssid);
    a.put(ATTR_SSID, SSID);
    a.u32_(ATTR_WIPHY_FREQ, FREQ);
    a.u32_(ATTR_AUTH_TYPE, AUTHTYPE_SAE);
    a.put(ATTR_AUTH_DATA, &data);
    expect(ackOf(ask(family, 0, CMD_AUTHENTICATE, a.bytes())) == 0, 33);
    var ev_buf: [2048]u8 = undefined;
    var peer_bytes: [sae.COMMIT_LEN]u8 = undefined;
    {
        const e = event(&.{CMD_AUTHENTICATE}, &ev_buf) orelse {
            expect(false, 34);
            unreachable;
        };
        const f = find(e.attrs, ATTR_FRAME) orelse {
            expect(false, 49); // timed out
            unreachable;
        };
        const au = wframe.parseAuth(f[24..]) catch {
            expect(false, 63);
            unreachable;
        };
        expect(au.algorithm == wframe.AuthAlg.sae and au.transaction == 1 and au.status == 0 and au.rest.len >= sae.COMMIT_LEN, 35);
        @memcpy(&peer_bytes, au.rest[0..sae.COMMIT_LEN]);
    }
    const peer = sae.parseCommit(&peer_bytes) catch {
        expect(false, 36);
        unreachable;
    };
    const keys = sae.deriveKeys(&commit, &peer) catch {
        expect(false, 37);
        unreachable;
    };
    var cdata: [4 + 34]u8 = undefined;
    std.mem.writeInt(u16, cdata[0..2], 2, .little);
    std.mem.writeInt(u16, cdata[2..4], 0, .little);
    sae.encodeConfirm(&keys, &commit, &peer, 1, cdata[4..][0..34]);
    a = .{};
    a.u32_(ATTR_IFINDEX, ifindex);
    a.put(ATTR_MAC, &bssid);
    a.put(ATTR_SSID, SSID);
    a.u32_(ATTR_WIPHY_FREQ, FREQ);
    a.u32_(ATTR_AUTH_TYPE, AUTHTYPE_SAE);
    a.put(ATTR_AUTH_DATA, &cdata);
    expect(ackOf(ask(family, 0, CMD_AUTHENTICATE, a.bytes())) == 0, 38);
    while (true) {
        const e = event(&.{CMD_AUTHENTICATE}, &ev_buf) orelse {
            expect(false, 39);
            unreachable;
        };
        const f = find(e.attrs, ATTR_FRAME) orelse {
            expect(false, 48); // timed out
            unreachable;
        };
        const au = wframe.parseAuth(f[24..]) catch {
            expect(false, 64);
            unreachable;
        };
        // The AP's commit again (it answered the commit the station
        // layer sent again while the AP was still working out its own),
        // told before the confirm went: the same one, nothing new.
        if (au.transaction == 1 and au.status == 0 and au.rest.len >= sae.COMMIT_LEN and std.mem.eql(u8, au.rest[0..sae.COMMIT_LEN], &peer_bytes)) continue;
        expect(au.transaction == 2 and au.status == 0, 46);
        sae.checkConfirm(&keys, &commit, &peer, au.rest) catch expect(false, 47);
        break;
    }
    return keys.pmk;
}

/// The next frame of `ethertype` the packet socket takes: its length.
fn recvFrame(fd: u64, buf: []u8, ethertype: u16) ?usize {
    for (0..16) |_| {
        const n = lib.syscall6(Sys.recvfrom, fd, @intFromPtr(buf.ptr), buf.len, 0, 0, 0);
        if (lib.isError(n)) return null;
        if (n >= 14 and std.mem.readInt(u16, buf[12..14], .big) == ethertype) return n;
    }
    return null;
}

fn htons(v: u16) u16 {
    return std.mem.nativeToBig(u16, v);
}

fn checksum(b: []const u8) u16 {
    var sum: u32 = 0;
    var i: usize = 0;
    while (i + 1 < b.len) : (i += 2) sum += std.mem.readInt(u16, b[i..][0..2], .big);
    if (i < b.len) sum += @as(u32, b[i]) << 8;
    while (sum >> 16 != 0) sum = (sum & 0xFFFF) + (sum >> 16);
    return ~@as(u16, @truncate(sum));
}
