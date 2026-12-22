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
//! answers and a broadcast frame under the group key taken; then IP over
//! `wlan0` beside `eth0` (`ipOverWlan`): its address by DHCP from the AP,
//! set through route netlink, a default route with a metric, the lease
//! renewed over a UDP socket and a TCP connection, both through the
//! stack on `wlan0`, while `eth0` keeps an address of its own; the station
//! as `GET_STATION` tells it; and leaving. With `wrong`, the passphrase
//! is another: the AP turns the handshake down and the station is told
//! it was deauthenticated. Last, what the AP saw is checked. With
//! `radio`, `wlan0` is a radio whose driver is a process (`wifi_radio.zig`,
//! which has the AP), the join is WPA2's without IP over `wlan0`, and the
//! AP is not looked at; the station tells how its frames went and the
//! mean signal, as the radio reports them. With `radio3` the same with
//! WPA3 (the radio started with `wpa3`). With `lost <pid>`, joined with
//! WPA2 on such a radio, the radio's driver `pid` is told to take the
//! air away (SIGUSR1): the access point is silent, the station probes it
//! and, unanswered, leaves by itself, told as a disconnection of its own
//! for inactivity; the air is given back at the end. With `failed <pid>`,
//! joined the same way, the driver is told to say its card did not take
//! the network (SIGUSR2): the station leaves, told as a disconnection
//! of its own.
//!
//! WPA3 goes further, against an AP that offers SAE's group 19 alone and
//! asks for an anti-clogging token: a commit in group 20 turned down;
//! then hash-to-element, naming group 20 as rejected, the token asked for
//! and sent back, the keys salted with the rejected groups. Once joined,
//! the frames management frame protection must leave (a broadcast
//! deauthentication under another integrity key, one replayed, and an
//! unprotected one to this station alone, told as `UNPROT_DEAUTHENTICATE`
//! and answered with an SA Query, protected, that the AP answers); the
//! AP's own SA Query request answered by the station layer; and the end
//! a broadcast deauthentication under BIP from the AP.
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
const CMD_REGISTER_FRAME = 58;
const CMD_FRAME = 59;
const CMD_UNPROT_DEAUTHENTICATE = 70;
const ATTR_FRAME_MATCH = 91;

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
const STA_INFO_TX_FAILED = 12;
const STA_INFO_SIGNAL_AVG = 13;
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
/// The pipes to stop the AP (or give it a word, `ap.control`) and take
/// its counters (the parent's ends).
var ap_stop: u64 = 0;
var ap_result: u64 = 0;

/// A failing check ends the test, and its AP first: killed and
/// collected, so that nothing of this run is left on the air for the
/// next.
fn expect(ok: bool, check: u64) void {
    if (ok) return;
    // (The exit status keeps only the low 8 bits of a check past 255.)
    if (check > 255) lib.print("wifi_join: failed check {d}\n", .{check});
    if (ap_child != 0) {
        _ = lib.syscall(Sys.kill, ap_child, 9, 0); // SIGKILL
        _ = lib.syscall6(Sys.wait4, ap_child, 0, 0, 0, 0, 0);
    }
    _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

/// `kernel`: WPA2, with wlan0's address from the kernel's DHCP
/// (`kernelIp`) instead of this program's.
/// `radio`: WPA2 on a radio whose driver is a process (`wifi_radio.zig`,
/// which has the AP): nothing of the AP's is looked at here.
/// `radio3`: WPA3 on such a radio. `lost`: WPA2 on such a radio, then
/// the access point out of reach.
const Mode = enum { wpa2, wpa3, wrong, kernel, radio, radio3, lost, failed };

/// The process that drives the radio (`lost`).
var radio_pid: u64 = 0;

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
    expect(args.len == 2 or args.len == 3, 1);
    const arg = std.mem.span(args[1]);
    const mode: Mode = std.meta.stringToEnum(Mode, arg) orelse .wpa2;
    if (mode == .lost or mode == .failed) {
        expect(args.len == 3, 1);
        radio_pid = std.fmt.parseInt(u64, std.mem.span(args[2]), 10) catch 0;
        expect(radio_pid != 0, 1);
    }
    // The AP is the radio driver's own: this program only joins it.
    if (mode == .radio or mode == .radio3 or mode == .lost or mode == .failed) {
        run(mode);
        _ = lib.syscall(Sys.exit_group, 0, 0, 0);
        unreachable;
    }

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
        accessPoint(if (mode == .wpa3) .wpa3 else .wpa2, .{ .clogging = mode == .wpa3, .lease_s = if (mode == .kernel) KERNEL_LEASE_S else ap.LEASE_S }, @intCast(stop[0]), @intCast(ready[1]), @intCast(result[1]));
    }
    ap_child = child;
    ap_stop = @intCast(stop[1]);
    ap_result = @intCast(result[0]);
    // The access point set up before the scan (in a Debug build its key
    // takes a while; a scan before it would find nothing).
    _ = lib.syscall(Sys.close, @intCast(ready[1]), 0, 0);
    var r: [1]u8 = undefined;
    expect(lib.syscall(Sys.read, @intCast(ready[0]), @intFromPtr(&r), 1) == 1, 139);

    run(mode);

    // What the AP saw.
    // ("d": a deauthentication is to come from the station that left;
    // with WPA3 the AP ended it; brought down, the station sends one.)
    _ = lib.syscall(Sys.write, @intCast(stop[1]), @intFromPtr(if (mode == .wpa2 or mode == .kernel) "d" else "x"), 1);
    var c: ap.Counters = undefined;
    expect(lib.syscall(Sys.read, @intCast(result[0]), @intFromPtr(&c), @sizeOf(ap.Counters)) == @sizeOf(ap.Counters), 143);
    var status: i32 = 0;
    const waited = lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0);
    if (waited == child) ap_child = 0;
    expect(waited == child and status == 0, 144);
    expect(c.auths == 1 and c.assocs == 1, 145);
    switch (mode) {
        .wpa2, .wpa3 => {
            // (The second ARP request: the stack's, for the AP on wlan0.)
            expect(c.handshakes == 1 and c.arps >= 2 and c.echoes == 1, 146);
            expect(c.dhcp_offers == 1 and c.dhcp_acks == 2 and c.dhcp_unicast == 1, 160);
            expect(c.tcp_opened == 1 and c.tcp_echoed == "over wlan0, beside eth0".len and c.tcp_closed == 1, 161);
            expect(c.rx_dropped == 0, 137);
            if (mode == .wpa2) {
                expect(c.deauths_rx == 1 and c.protected_deauths_rx == 0, 147);
            } else {
                // The AP ended it, under BIP.
                expect(c.deauths_rx == 0 and c.bip_sent == 1, 148);
                expect(c.sae_groups_refused == 1 and c.sae_tokens_asked == 1 and c.sae_tokens_back == 1, 162);
                expect(c.sae_h2e == 1 and c.sae_rejected_groups == 1 and c.sae_rejected_offered == 0, 163);
                expect(c.forged_sent == 3 and c.sa_query_requests == 1 and c.sa_query_answers == 1, 164);
            }
        },
        .wrong => expect(c.bad_mic == 1 and c.handshakes == 0 and c.echoes == 0, 149),
        .kernel => {
            // The echo: the ICMP socket's.
            expect(c.handshakes == 1 and c.echoes == 1, 146);
            // Asked for twice from scratch (at the start, and after the
            // address by hand was taken away), renewed in between (a
            // lease of 4 s kept for longer than it lasts, never asked for
            // from scratch meanwhile), given back once as wlan0 went down.
            expect(c.dhcp_offers == 2 and c.dhcp_acks >= 4 and c.dhcp_unicast >= 2 and c.dhcp_releases == 1, 165);
            expect(c.tcp_opened == 1 and c.tcp_echoed == "from the kernel's address".len and c.tcp_closed == 1, 166);
            // (Brought down, the station leaves with a deauthentication.)
            expect(c.deauths_rx == 1 and c.rx_dropped == 0, 167);
        },
        .radio, .radio3, .lost, .failed => unreachable,
    }
    _ = lib.syscall(Sys.exit_group, 0, 0, 0);
    unreachable;
}

/// The child: the AP on `hwsim0` until `stop` is readable, its counters
/// then written to `result`.
fn accessPoint(mode: ap.Mode, opts: ap.Options, stop: u64, ready: u64, result: u64) noreturn {
    const pk = lib.syscall(Sys.socket, abi.AF.PACKET, abi.SOCK.RAW | abi.SOCK.CLOEXEC, htons(abi.ETH_P_ALL));
    if (lib.isError(pk)) lib.exit(150);
    const udp = lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.DGRAM | abi.SOCK.CLOEXEC, 0);
    var r = named("hwsim0");
    if (ifreq(udp, SIOCGIFINDEX, &r) != 0) lib.exit(151);
    const ll: abi.SockaddrLl = .{ .protocol = htons(abi.ETH_P_ALL), .ifindex = std.mem.readInt(i32, r[16..20], .little) };
    if (lib.syscall(Sys.bind, pk, @intFromPtr(&ll), @sizeOf(abi.SockaddrLl)) != 0) lib.exit(152);
    var c = ap.run(pk, stop, ready, mode, SSID, PASSPHRASE, FREQ, opts) orelse lib.exit(153);
    c.ifindex = @intCast(ll.ifindex);
    _ = lib.syscall(Sys.write, result, @intFromPtr(&c), @sizeOf(ap.Counters));
    lib.exit(0);
}

/// One scan for the network on its channel (`FREQ`, a probe for `SSID`),
/// then its results: whether the network was among them, its BSSID and
/// elements then in `bssid` and `bss_ies`; how many BSSs it listed in `listed`.
fn scanFor(ifindex: u32, ev_buf: *[4096]u8, bssid: *[6]u8, bss_ies: *[512]u8, bss_ies_len: *usize, listed: *usize) bool {
    listed.* = 0;
    var a: Attrs = .{};
    a.u32_(ATTR_IFINDEX, ifindex);
    const ss = a.open(ATTR_SCAN_SSIDS);
    a.put(1, SSID);
    a.close(ss);
    const sf = a.open(ATTR_SCAN_FREQUENCIES);
    a.u32_(0, FREQ);
    a.close(sf);
    expect(ackOf(ask(family, 0, CMD_TRIGGER_SCAN, a.bytes())) == 0, 20);
    _ = event(&.{CMD_NEW_SCAN_RESULTS}, ev_buf) orelse {
        expect(false, 21);
        return false;
    };
    a = .{};
    a.u32_(ATTR_IFINDEX, ifindex);
    const seq = ask(family, F_DUMP, CMD_GET_SCAN, a.bytes());
    var found = false;
    while (true) {
        const b = recvAll() orelse {
            expect(false, 22);
            return false;
        };
        var w: Walk = .{ .b = b };
        while (w.next()) |m| {
            if (m.seq != seq) {
                if (m.kind == family) keep(m.whole);
                continue;
            }
            if (m.kind == NLMSG_DONE) return found;
            const bss = find(m.attrs, ATTR_BSS) orelse continue;
            listed.* += 1;
            const ies = find(bss, BSS_INFORMATION_ELEMENTS) orelse continue;
            const ssid = ie.find(ies, ie.Id.ssid) orelse continue;
            if (!std.mem.eql(u8, ssid.data, SSID)) continue;
            const freq = find(bss, BSS_FREQUENCY) orelse {
                expect(false, 23);
                return false;
            };
            expect(u32Of(freq) == FREQ, 24);
            bssid.* = (find(bss, BSS_BSSID) orelse {
                expect(false, 25);
                return false;
            })[0..6].*;
            @memcpy(bss_ies[0..ies.len], ies);
            bss_ies_len.* = ies.len;
            found = true;
        }
    }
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
    var bssid: [6]u8 = undefined;
    var bss_ies: [512]u8 = undefined;
    var bss_ies_len: usize = 0;
    var ev_buf: [4096]u8 = undefined;
    var scans: usize = 0;
    var listed: usize = 0;
    while (true) : (scans += 1) {
        if (scanFor(ifindex, &ev_buf, &bssid, &bss_ies, &bss_ies_len, &listed)) break;
        if (scans == SCANS - 1) {
            // Not found: what the AP and the station saw, then the check fails.
            if (ap_child == 0) expect(false, 26);
            _ = lib.syscall(Sys.write, ap_stop, @intFromPtr("x"), 1);
            var c: ap.Counters = .{};
            _ = lib.syscall(Sys.read, ap_result, @intFromPtr(&c), @sizeOf(ap.Counters));
            lib.print("wifi_join: no network in {d} scans: the AP had {d} probes, {d} answers, {d} beacons, {d} frames turned down (errno {d}) on interface {d}; the last scan listed {d} BSSs\n", .{ SCANS, c.probes, c.probe_responses, c.beacons, c.send_errors, c.send_errno, c.ifindex, listed });
            expect(false, 26);
        }
    }
    const ap_rsn_elem = blk: {
        const e = ie.find(bss_ies[0..bss_ies_len], ie.Id.rsn) orelse return expect(false, 27);
        const at = @intFromPtr(e.data.ptr) - @intFromPtr(&bss_ies) - 2;
        break :blk bss_ies[at..][0 .. e.data.len + 2];
    };
    const ap_rsn = ie.parseRsnElement(ap_rsn_elem) catch return expect(false, 28);
    const wpa3 = mode == .wpa3 or mode == .radio3;
    const over_radio = mode == .radio or mode == .radio3 or mode == .lost or mode == .failed;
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
    if (mode == .kernel) return kernelIp(ifindex, udp, &ev_buf);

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
        const n = recvFrame(pk, &in, 0x0806) orelse {
            noAnswerReport(pk, ifindex, bssid, udp, &ev_buf);
            return expect(false, 104);
        };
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

    // (IP beside eth0 is not what a radio of a process changes.)
    if (!over_radio) ipOverWlan(pk, ifindex, own_addr, udp);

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
        if (over_radio) {
            // How the frames went as the radio told it (none given up),
            // and the mean of the signal it reports (-40 dBm).
            expect(u32Of(find(info, STA_INFO_TX_FAILED) orelse return expect(false, 150)) == 0, 151);
            const avg = find(info, STA_INFO_SIGNAL_AVG) orelse return expect(false, 152);
            expect(@as(i8, @bitCast(avg[0])) == -40, 153);
        }
        expect(ackOf(seq) == 0, 129);
    }

    if (mode == .wpa3) return protectedFrames(ifindex, bssid, own_addr, udp);
    if (mode == .lost) return lostAp(ifindex, bssid, udp, &ev_buf);
    if (mode == .failed) return failedRadio(ifindex, bssid, udp, &ev_buf);

    // Leaving: the deauthentication sent, told.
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

/// `lost`: the access point out of reach. The station hears nothing of
/// it for seven beacon intervals, probes it five times half a second
/// apart, and leaves: a disconnection of its own, for inactivity.
fn lostAp(ifindex: u32, bssid: [6]u8, udp: u64, ev_buf: *[4096]u8) void {
    expect(lib.syscall(Sys.kill, radio_pid, 10, 0) == 0, 154);
    var ts: abi.TimeSpec = undefined;
    _ = lib.syscall(Sys.clock_gettime, 1, @intFromPtr(&ts), 0);
    const from = @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
    {
        const e = event(&.{CMD_DISCONNECT}, ev_buf) orelse return expect(false, 155);
        expect(find(e.attrs, ATTR_DISCONNECTED_BY_AP) == null, 156);
        expect(std.mem.readInt(u16, (find(e.attrs, ATTR_REASON_CODE) orelse return expect(false, 157))[0..2], .little) == 4, 158);
    }
    _ = lib.syscall(Sys.clock_gettime, 1, @intFromPtr(&ts), 0);
    const took = @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000 - from;
    lib.print("wifi_join: the access point silent: left after {d} ms\n", .{took});
    // Not before the probes were given their time (7 beacons of
    // 102.4 ms, then 5 probes of 500 ms), not much after.
    expect(took >= 3000 and took < 9000, 159);
    var r = named("wlan0");
    expect(ifreq(udp, SIOCGIFFLAGS, &r) == 0 and std.mem.readInt(u16, r[16..18], .little) & IFF_RUNNING == 0, 65);
    // No station any more.
    var a: Attrs = .{};
    a.u32_(ATTR_IFINDEX, ifindex);
    a.put(ATTR_MAC, &bssid);
    expect(ackOf(ask(family, 0, CMD_GET_STATION, a.bytes())) != 0, 66);
    // The air back, for whoever joins next.
    expect(lib.syscall(Sys.kill, radio_pid, 10, 0) == 0, 67);
}

/// `failed`: the radio's driver says its card did not take the network
/// (SIGUSR2 makes the fake one say so). The station leaves as if asked
/// to: a disconnection of its own, the reason leaving's, no station
/// any more.
fn failedRadio(ifindex: u32, bssid: [6]u8, udp: u64, ev_buf: *[4096]u8) void {
    expect(lib.syscall(Sys.kill, radio_pid, 12, 0) == 0, 190);
    {
        const e = event(&.{CMD_DISCONNECT}, ev_buf) orelse return expect(false, 191);
        expect(find(e.attrs, ATTR_DISCONNECTED_BY_AP) == null, 192);
        expect(std.mem.readInt(u16, (find(e.attrs, ATTR_REASON_CODE) orelse return expect(false, 193))[0..2], .little) == 3, 194);
    }
    var r = named("wlan0");
    expect(ifreq(udp, SIOCGIFFLAGS, &r) == 0 and std.mem.readInt(u16, r[16..18], .little) & IFF_RUNNING == 0, 195);
    var a: Attrs = .{};
    a.u32_(ATTR_IFINDEX, ifindex);
    a.put(ATTR_MAC, &bssid);
    expect(ackOf(ask(family, 0, CMD_GET_STATION, a.bytes())) != 0, 196);
}

/// One SAE authentication frame (`transaction`, `status`, `fields`)
/// through `AUTHENTICATE`, and the AP's answer: its status, and its
/// fields copied to `into`. `again`: the AP's commit already taken, which
/// may come once more before the answer to a confirm (the AP answered
/// the commit the station layer sent again while it was still working
/// out its own): the same one, nothing new, passed over.
fn saeFrame(ifindex: u32, bssid: [6]u8, transaction: u16, status: u16, fields: []const u8, again: []const u8, into: []u8) struct { status: u16, fields: []const u8 } {
    var data: [512]u8 = undefined;
    std.mem.writeInt(u16, data[0..2], transaction, .little);
    std.mem.writeInt(u16, data[2..4], status, .little);
    @memcpy(data[4..][0..fields.len], fields);
    var a: Attrs = .{};
    a.u32_(ATTR_IFINDEX, ifindex);
    a.put(ATTR_MAC, &bssid);
    a.put(ATTR_SSID, SSID);
    a.u32_(ATTR_WIPHY_FREQ, FREQ);
    a.u32_(ATTR_AUTH_TYPE, AUTHTYPE_SAE);
    a.put(ATTR_AUTH_DATA, data[0 .. 4 + fields.len]);
    expect(ackOf(ask(family, 0, CMD_AUTHENTICATE, a.bytes())) == 0, 33);
    var ev_buf: [2048]u8 = undefined;
    while (true) {
        const e = event(&.{CMD_AUTHENTICATE}, &ev_buf) orelse {
            expect(false, 34);
            unreachable;
        };
        const f = find(e.attrs, ATTR_FRAME) orelse {
            expect(false, 63); // timed out
            unreachable;
        };
        const au = wframe.parseAuth(f[24..]) catch {
            expect(false, 64);
            unreachable;
        };
        if (again.len != 0 and au.transaction == 1 and au.transaction != transaction and au.rest.len >= again.len and std.mem.eql(u8, au.rest[0..again.len], again)) continue;
        expect(au.algorithm == wframe.AuthAlg.sae and au.transaction == transaction, 35);
        @memcpy(into[0..au.rest.len], au.rest);
        return .{ .status = au.status, .fields = into[0..au.rest.len] };
    }
}

/// SAE with the AP over `AUTHENTICATE`, made here: first a commit in
/// group 20, which the AP does not offer (turned down, the group named);
/// then hash-to-element in group 19, with group 20 named as rejected,
/// which the AP answers with an anti-clogging token; the commit again
/// with the token, and the AP's commit; the confirms, the keys salted
/// with the rejected groups. The PMK.
fn saeJoin(ifindex: u32, bssid: [6]u8, passphrase: []const u8) [32]u8 {
    var own: [6]u8 = undefined;
    {
        const udp = lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.DGRAM | abi.SOCK.CLOEXEC, 0);
        var r = named("wlan0");
        expect(ifreq(udp, 0x8927, &r) == 0, 31);
        own = r[18..24].*;
        _ = lib.syscall(Sys.close, udp, 0, 0);
    }
    var answer: [512]u8 = undefined;
    // Group 20: turned down, with the group named back.
    {
        var g20: [2 + 48 + 96]u8 = @splat(0);
        g20[0] = 20;
        const r = saeFrame(ifindex, bssid, 1, 0, &g20, &.{}, &answer);
        expect(r.status == wframe.Status.finite_cyclic_group_not_supported and r.fields.len >= 2 and r.fields[0] == 20, 48);
    }
    const pwe = sae.pweFromToken(sae.passwordToken(SSID, passphrase, null), own, bssid) catch {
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
    const rejected = [_]u8{ 20, 0 };
    var fields: [sae.COMMIT_LEN + 8 + 40]u8 = undefined;
    commit.encode(fields[0..sae.COMMIT_LEN]);
    var n: usize = sae.COMMIT_LEN;
    n += sae.putExtension(fields[n..], sae.EXT_REJECTED_GROUPS, &rejected) catch unreachable;
    // The token asked for, in its container.
    var token: [32]u8 = undefined;
    {
        const r = saeFrame(ifindex, bssid, 1, wframe.Status.sae_hash_to_element, fields[0..n], &.{}, &answer);
        expect(r.status == wframe.Status.anti_clogging_token_required and r.fields.len >= 2 and r.fields[0] == 19, 49);
        const x = sae.parseExtras(r.fields[2..]) catch {
            expect(false, 49);
            unreachable;
        };
        const t = x.token orelse {
            expect(false, 49);
            unreachable;
        };
        expect(t.len == token.len, 49);
        @memcpy(&token, t);
    }
    n += sae.putExtension(fields[n..], sae.EXT_ANTI_CLOGGING_TOKEN, &token) catch unreachable;
    var peer_bytes: [sae.COMMIT_LEN]u8 = undefined;
    {
        const r = saeFrame(ifindex, bssid, 1, wframe.Status.sae_hash_to_element, fields[0..n], &.{}, &answer);
        expect(r.status == wframe.Status.sae_hash_to_element and r.fields.len >= sae.COMMIT_LEN, 36);
        @memcpy(&peer_bytes, r.fields[0..sae.COMMIT_LEN]);
    }
    const peer = sae.parseCommit(&peer_bytes) catch {
        expect(false, 36);
        unreachable;
    };
    const keys = sae.deriveKeysSalted(&commit, &peer, &rejected) catch {
        expect(false, 37);
        unreachable;
    };
    var cdata: [34]u8 = undefined;
    sae.encodeConfirm(&keys, &commit, &peer, 1, &cdata);
    {
        const r = saeFrame(ifindex, bssid, 2, 0, &cdata, &peer_bytes, &answer);
        expect(r.status == 0, 46);
        sae.checkConfirm(&keys, &commit, &peer, r.fields) catch expect(false, 47);
    }
    return keys.pmk;
}

/// Joined with WPA3: the frames management frame protection is for. The
/// AP sends ("f") a broadcast deauthentication under another integrity
/// key, one with an IPN already seen, an unprotected one to this station
/// (told as `UNPROT_DEAUTHENTICATE`: not believed), and an SA Query
/// request, which the station layer answers. This station then asks the
/// AP by SA Query (`FRAME`, protected by the station layer) and takes
/// its answer (`FRAME`, registered for); still connected. Last the AP
/// ends it ("b") with a broadcast deauthentication under BIP, which is
/// taken.
fn protectedFrames(ifindex: u32, bssid: [6]u8, own: [6]u8, udp: u64) void {
    var a: Attrs = .{};
    a.u32_(ATTR_IFINDEX, ifindex);
    a.put(ATTR_FRAME_MATCH, &.{ 8, 1 }); // SA Query's answers
    expect(ackOf(ask(family, 0, CMD_REGISTER_FRAME, a.bytes())) == 0, 170);
    expect(lib.syscall(Sys.write, ap_stop, @intFromPtr("f"), 1) == 1, 171);
    var ev_buf: [4096]u8 = undefined;
    {
        const e = event(&.{ CMD_UNPROT_DEAUTHENTICATE, CMD_DISCONNECT }, &ev_buf) orelse return expect(false, 172);
        expect(e.cmd == CMD_UNPROT_DEAUTHENTICATE, 173);
        const f = find(e.attrs, ATTR_FRAME) orelse return expect(false, 174);
        expect(f.len >= 26 and f[0] == 0xC0 and std.mem.eql(u8, f[4..10], &own), 175);
    }
    // The SA Query, as wpa_supplicant asks it.
    var q: [32]u8 = undefined;
    const req = wframe.buildSaQuery(&q, wframe.SaQuery.request, own, bssid, bssid, 0, .{ 0x4d, 0x59 }) catch unreachable;
    a = .{};
    a.u32_(ATTR_IFINDEX, ifindex);
    a.u32_(ATTR_WIPHY_FREQ, FREQ);
    a.put(ATTR_FRAME, req);
    expect(ackOf(ask(family, 0, CMD_FRAME, a.bytes())) == 0, 176);
    {
        // (The answer to `FRAME` itself, its cookie, passed over.)
        var no_frame: u64 = 0;
        const f = for (0..4) |_| {
            const e = event(&.{ CMD_FRAME, CMD_DISCONNECT }, &ev_buf) orelse return expect(false, 177);
            expect(e.cmd == CMD_FRAME, 178);
            if (find(e.attrs, ATTR_FRAME)) |f| break f;
            no_frame += 1;
            expect(find(e.attrs, 88) != null, 190); // NL80211_ATTR_COOKIE
        } else return expect(false, 191 + no_frame);
        // Decrypted, from the AP, the answer with the same id.
        expect(f.len >= 28 and f[1] & 0x40 == 0 and std.mem.eql(u8, f[10..16], &bssid), 180);
        const ans = wframe.parseSaQuery(f[24..]) orelse return expect(false, 181);
        expect(ans.action == wframe.SaQuery.response and ans.id[0] == 0x4d and ans.id[1] == 0x59, 182);
    }
    // Still connected, the carrier there.
    var r = named("wlan0");
    expect(ifreq(udp, SIOCGIFFLAGS, &r) == 0 and std.mem.readInt(u16, r[16..18], .little) & IFF_RUNNING != 0, 183);
    // The AP's broadcast deauthentication under BIP: the end.
    expect(lib.syscall(Sys.write, ap_stop, @intFromPtr("b"), 1) == 1, 184);
    {
        const e = event(&.{CMD_DISCONNECT}, &ev_buf) orelse return expect(false, 185);
        expect(find(e.attrs, ATTR_DISCONNECTED_BY_AP) != null, 186);
        expect(std.mem.readInt(u16, (find(e.attrs, ATTR_REASON_CODE) orelse return expect(false, 187))[0..2], .little) == 3, 188);
    }
    r = named("wlan0");
    expect(ifreq(udp, SIOCGIFFLAGS, &r) == 0 and std.mem.readInt(u16, r[16..18], .little) & IFF_RUNNING == 0, 189);
}

// IP over wlan0 beside eth0.

const RTM_NEWADDR = 20;
const RTM_DELADDR = 21;
const RTM_NEWROUTE = 24;
const RTM_DELROUTE = 25;
const RTM_GETROUTE = 26;
const F_CREATE = 0x400;
const F_EXCL = 0x200;
const IFA_LOCAL = 2;
const IFA_ADDRESS = 1;
const RTA_DST = 1;
const RTA_OIF = 4;
const RTA_GATEWAY = 5;
const RTA_PRIORITY = 6;
const RTA_PREFSRC = 7;
const SIOCGIFADDR = 0x8915;
const DHCP_XID: u32 = 0x4d794f53;
const ROUTER = AP_IP;
const ANY_IP = [4]u8{ 0, 0, 0, 0 };

/// wlan0 gets its address by DHCP from the AP's side, as `dhclient` does
/// (a packet socket for DISCOVER and REQUEST, the address then set through
/// route netlink, as `ip address add`); a default route through the AP
/// with a metric after eth0's comes and goes; the lease is renewed over a
/// UDP socket, through the stack on wlan0; a TCP connection to the AP's
/// echo port runs over wlan0; all while eth0 has an address of its own,
/// and its routes stay as they were. Last, the address is taken away.
fn ipOverWlan(pk: u64, ifindex: u32, own_addr: [6]u8, udp: u64) void {
    // eth0's address, of its own.
    var r = named("eth0");
    expect(ifreq(udp, SIOCGIFADDR, &r) == 0, 200);
    const eth0_ip = r[20..24].*;
    expect(!std.mem.eql(u8, eth0_ip[0..3], OWN_IP[0..3]), 201);
    // No address on wlan0 yet.
    r = named("wlan0");
    expect(ifreq(udp, SIOCGIFADDR, &r) == @as(u64, @bitCast(@as(i64, -99))), 202);

    // DISCOVER and OFFER, REQUEST and ACK over the packet socket.
    var out: [400]u8 = undefined;
    var in: [1600]u8 = undefined;
    const discover = dhcpFrame(&out, own_addr, 1, ANY_IP, null);
    expect(lib.syscall6(Sys.sendto, pk, @intFromPtr(&out), discover, 0, 0, 0) == discover, 203);
    const offer = dhcpAnswer(pk, &in, 2) orelse return expect(false, 204);
    expect(std.mem.eql(u8, &offer.yiaddr, &OWN_IP) and std.mem.eql(u8, &offer.server, &AP_IP), 205);
    const request = dhcpFrame(&out, own_addr, 3, ANY_IP, offer.yiaddr);
    expect(lib.syscall6(Sys.sendto, pk, @intFromPtr(&out), request, 0, 0, 0) == request, 206);
    const ack = dhcpAnswer(pk, &in, 5) orelse return expect(false, 207);
    expect(std.mem.eql(u8, &ack.yiaddr, &OWN_IP) and ack.prefix == 24 and std.mem.eql(u8, &ack.router, &ROUTER), 208);

    // The address on wlan0, through route netlink; once only.
    const rt = lib.syscall(Sys.socket, abi.AF.NETLINK, abi.SOCK.RAW | abi.SOCK.CLOEXEC, abi.NETLINK.ROUTE);
    expect(!lib.isError(rt), 209);
    const tv: abi.TimeVal = .{ .sec = 5, .usec = 0 };
    expect(lib.syscall6(Sys.setsockopt, rt, abi.SOL.SOCKET, abi.SO.RCVTIMEO, @intFromPtr(&tv), @sizeOf(abi.TimeVal), 0) == 0, 210);
    var ra: Attrs = .{};
    ra.put(IFA_LOCAL, &ack.yiaddr);
    ra.put(IFA_ADDRESS, &ack.yiaddr);
    expect(rtChange(rt, RTM_NEWADDR, F_CREATE | F_EXCL, &addrMsg(ack.prefix, ifindex), ra.bytes()) == 0, 211);
    expect(rtChange(rt, RTM_NEWADDR, F_CREATE | F_EXCL, &addrMsg(ack.prefix, ifindex), ra.bytes()) == 17, 212); // EEXIST
    r = named("wlan0");
    expect(ifreq(udp, SIOCGIFADDR, &r) == 0 and std.mem.eql(u8, r[20..24], &OWN_IP), 213);
    r = named("eth0");
    expect(ifreq(udp, SIOCGIFADDR, &r) == 0 and std.mem.eql(u8, r[20..24], &eth0_ip), 214);

    // A default route through the AP, after eth0's (metric 600, as
    // NetworkManager gives Wi-Fi): the AP's subnet goes over wlan0, the
    // rest as it went.
    ra = .{};
    ra.put(RTA_GATEWAY, &ack.router);
    ra.u32_(RTA_OIF, ifindex);
    ra.u32_(RTA_PRIORITY, 600);
    expect(rtChange(rt, RTM_NEWROUTE, F_CREATE | F_EXCL, &routeMsg(0), ra.bytes()) == 0, 215);
    {
        const got = routeTo(rt, AP_IP) orelse return expect(false, 216);
        expect(got.oif == ifindex and std.mem.eql(u8, &got.prefsrc, &OWN_IP), 217);
        const far = routeTo(rt, .{ 192, 0, 2, 1 }) orelse return expect(false, 218);
        expect(far.oif == 2 and std.mem.eql(u8, &far.prefsrc, &eth0_ip), 219);
    }
    ra = .{};
    ra.put(RTA_GATEWAY, &ack.router);
    ra.u32_(RTA_OIF, ifindex);
    expect(rtChange(rt, RTM_DELROUTE, 0, &routeMsg(0), ra.bytes()) == 0, 220);
    expect(rtChange(rt, RTM_DELROUTE, 0, &routeMsg(0), ra.bytes()) == 3, 221); // ESRCH

    // The lease renewed over a UDP socket: unicast to the server, from
    // the address, through the stack on wlan0.
    const du = lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.DGRAM | abi.SOCK.CLOEXEC, 0);
    expect(!lib.isError(du), 222);
    expect(lib.syscall6(Sys.setsockopt, du, abi.SOL.SOCKET, abi.SO.RCVTIMEO, @intFromPtr(&tv), @sizeOf(abi.TimeVal), 0) == 0, 223);
    var here: abi.SockaddrIn = .{ .port = .{ 0, 68 } };
    expect(lib.syscall(Sys.bind, du, @intFromPtr(&here), @sizeOf(abi.SockaddrIn)) == 0, 224);
    {
        const n = dhcpFrame(&out, own_addr, 3, OWN_IP, null);
        const server: abi.SockaddrIn = .{ .port = .{ 0, 67 }, .addr = AP_IP };
        const m = out[14 + 28 .. n];
        expect(lib.syscall6(Sys.sendto, du, @intFromPtr(m.ptr), m.len, 0, @intFromPtr(&server), @sizeOf(abi.SockaddrIn)) == m.len, 225);
        var from: abi.SockaddrIn = .{};
        var from_len: u32 = @sizeOf(abi.SockaddrIn);
        const got = lib.syscall6(Sys.recvfrom, du, @intFromPtr(&in), in.len, 0, @intFromPtr(&from), @intFromPtr(&from_len));
        expect(!lib.isError(got) and std.mem.eql(u8, &from.addr, &AP_IP), 226);
        const renewed = dhcpParse(in[0..got]) orelse return expect(false, 227);
        expect(renewed.kind == 5 and std.mem.eql(u8, &renewed.yiaddr, &OWN_IP), 228);
    }
    _ = lib.syscall(Sys.close, du, 0, 0);

    // TCP over wlan0: to the AP's echo port, from wlan0's address.
    const ts = lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.STREAM | abi.SOCK.CLOEXEC, 0);
    expect(!lib.isError(ts), 230);
    expect(lib.syscall6(Sys.setsockopt, ts, abi.SOL.SOCKET, abi.SO.RCVTIMEO, @intFromPtr(&tv), @sizeOf(abi.TimeVal), 0) == 0, 231);
    const peer: abi.SockaddrIn = .{ .port = .{ 0, 7 }, .addr = AP_IP };
    expect(lib.syscall(Sys.connect, ts, @intFromPtr(&peer), @sizeOf(abi.SockaddrIn)) == 0, 232);
    {
        var me: abi.SockaddrIn = .{};
        var me_len: u32 = @sizeOf(abi.SockaddrIn);
        expect(lib.syscall(Sys.getsockname, ts, @intFromPtr(&me), @intFromPtr(&me_len)) == 0 and std.mem.eql(u8, &me.addr, &OWN_IP), 233);
    }
    const said = "over wlan0, beside eth0";
    expect(lib.syscall(Sys.write, ts, @intFromPtr(said), said.len) == said.len, 234);
    var heard: [64]u8 = undefined;
    var got: usize = 0;
    while (got < said.len) {
        const n = lib.syscall(Sys.read, ts, @intFromPtr(&heard) + got, heard.len - got);
        if (lib.isError(n) or n == 0) return expect(false, 235);
        got += n;
    }
    expect(std.mem.eql(u8, heard[0..got], said), 236);
    // The AP closes after the one message: the end of the stream; then
    // this end, waiting until its FIN is acknowledged (`SO_LINGER`), so
    // the connection is gone before the address is.
    expect(lib.syscall(Sys.read, ts, @intFromPtr(&heard), heard.len) == 0, 237);
    const linger: abi.Linger = .{ .onoff = 1, .linger = 5 };
    expect(lib.syscall6(Sys.setsockopt, ts, abi.SOL.SOCKET, abi.SO.LINGER, @intFromPtr(&linger), @sizeOf(abi.Linger), 0) == 0, 238);
    expect(lib.syscall(Sys.close, ts, 0, 0) == 0, 229);

    // The address taken away: wlan0 has none, eth0 keeps its own.
    ra = .{};
    ra.put(IFA_LOCAL, &OWN_IP);
    expect(rtChange(rt, RTM_DELADDR, 0, &addrMsg(24, ifindex), ra.bytes()) == 0, 239);
    r = named("wlan0");
    expect(ifreq(udp, SIOCGIFADDR, &r) == @as(u64, @bitCast(@as(i64, -99))), 240);
    // (The AP's subnet is no longer one of ours: eth0's default route.)
    expect((routeTo(rt, AP_IP) orelse return expect(false, 241)).oif == 2, 241);
    r = named("eth0");
    expect(ifreq(udp, SIOCGIFADDR, &r) == 0 and std.mem.eql(u8, r[20..24], &eth0_ip), 242);
    _ = lib.syscall(Sys.close, rt, 0, 0);
}

/// The seconds of the leases the AP gives in `kernel` mode: short, so
/// that the kernel renews within the test.
const KERNEL_LEASE_S: u32 = 4;
const BY_HAND_IP = [4]u8{ 192, 168, 50, 3 };
const F_REPLACE = 0x100;
const RTPROT_DHCP = 16;

/// Sleep `ms` milliseconds.
fn sleepMs(ms: u64) void {
    const ts: abi.TimeSpec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
    _ = lib.syscall(Sys.nanosleep, @intFromPtr(&ts), 0, 0);
}

/// wlan0's IPv4 address as `SIOCGIFADDR` tells it; null: none.
fn wlanAddress(udp: u64) ?[4]u8 {
    var r = named("wlan0");
    if (ifreq(udp, SIOCGIFADDR, &r) != 0) return null;
    return r[20..24].*;
}

/// Wait up to `ms` for wlan0's address to be `want` (null: none).
fn waitAddress(udp: u64, want: ?[4]u8, ms: u64) bool {
    var waited: u64 = 0;
    while (true) : (waited += 50) {
        const now = wlanAddress(udp);
        if (if (want) |w| (if (now) |n| std.mem.eql(u8, &n, &w) else false) else now == null) return true;
        if (waited >= ms) return false;
        sleepMs(50);
    }
}

/// wlan0's address from the kernel (`stack.zig`'s keeper of it, started
/// as its port opened): from the AP's DHCP server, with its default route
/// (protocol DHCP, metric 600: eth0's wins), its subnet's route; a ping
/// to the AP through an ICMP socket and a TCP echo over wlan0; the lease
/// (4 s) renewed for longer than it lasts; an address set by hand left
/// alone, and when it is taken away one asked for again; and as wlan0 is
/// brought down the lease given back before the station leaves (the AP
/// counts the release, then the station's deauthentication). eth0 keeps its address throughout.
fn kernelIp(ifindex: u32, udp: u64, ev_buf: *[4096]u8) void {
    var r = named("eth0");
    expect(ifreq(udp, SIOCGIFADDR, &r) == 0, 250);
    const eth0_ip = r[20..24].*;
    expect(waitAddress(udp, OWN_IP, 15_000), 251);

    const rt = lib.syscall(Sys.socket, abi.AF.NETLINK, abi.SOCK.RAW | abi.SOCK.CLOEXEC, abi.NETLINK.ROUTE);
    expect(!lib.isError(rt), 252);
    const tv: abi.TimeVal = .{ .sec = 5, .usec = 0 };
    expect(lib.syscall6(Sys.setsockopt, rt, abi.SOL.SOCKET, abi.SO.RCVTIMEO, @intFromPtr(&tv), @sizeOf(abi.TimeVal), 0) == 0, 252);
    {
        const got = routeTo(rt, AP_IP) orelse return expect(false, 253);
        expect(got.oif == ifindex and std.mem.eql(u8, &got.prefsrc, &OWN_IP), 254);
        const far = routeTo(rt, .{ 192, 0, 2, 1 }) orelse return expect(false, 255);
        expect(far.oif == 2 and std.mem.eql(u8, &far.prefsrc, &eth0_ip), 256);
        const d = defaultRoute(rt, ifindex) orelse return expect(false, 257);
        expect(d.metric == 600 and d.protocol == RTPROT_DHCP and std.mem.eql(u8, &d.gateway, &AP_IP), 258);
    }

    // A ping to the AP: an echo request through an ICMP socket, the
    // kernel's own over wlan0.
    {
        const icmp = lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.DGRAM | abi.SOCK.CLOEXEC, abi.IPPROTO.ICMP);
        expect(!lib.isError(icmp), 260);
        expect(lib.syscall6(Sys.setsockopt, icmp, abi.SOL.SOCKET, abi.SO.RCVTIMEO, @intFromPtr(&tv), @sizeOf(abi.TimeVal), 0) == 0, 261);
        const req = [_]u8{ 8, 0, 0, 0, 0, 0, 0, 1 } ++ "myos-icmp".*;
        const to: abi.SockaddrIn = .{ .addr = AP_IP };
        expect(lib.syscall6(Sys.sendto, icmp, @intFromPtr(&req), req.len, 0, @intFromPtr(&to), @sizeOf(abi.SockaddrIn)) == req.len, 262);
        var back: [64]u8 = undefined;
        var from: abi.SockaddrIn = .{};
        var from_len: u32 = @sizeOf(abi.SockaddrIn);
        const n = lib.syscall6(Sys.recvfrom, icmp, @intFromPtr(&back), back.len, 0, @intFromPtr(&from), @intFromPtr(&from_len));
        expect(!lib.isError(n) and n == req.len and back[0] == 0 and std.mem.eql(u8, back[8..n], req[8..]) and std.mem.eql(u8, &from.addr, &AP_IP), 263);
        _ = lib.syscall(Sys.close, icmp, 0, 0);
    }

    // TCP to the AP's echo port, from wlan0's address.
    {
        const ts = lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.STREAM | abi.SOCK.CLOEXEC, 0);
        expect(!lib.isError(ts), 264);
        expect(lib.syscall6(Sys.setsockopt, ts, abi.SOL.SOCKET, abi.SO.RCVTIMEO, @intFromPtr(&tv), @sizeOf(abi.TimeVal), 0) == 0, 264);
        const peer: abi.SockaddrIn = .{ .port = .{ 0, 7 }, .addr = AP_IP };
        expect(lib.syscall(Sys.connect, ts, @intFromPtr(&peer), @sizeOf(abi.SockaddrIn)) == 0, 265);
        var me: abi.SockaddrIn = .{};
        var me_len: u32 = @sizeOf(abi.SockaddrIn);
        expect(lib.syscall(Sys.getsockname, ts, @intFromPtr(&me), @intFromPtr(&me_len)) == 0 and std.mem.eql(u8, &me.addr, &OWN_IP), 266);
        const said = "from the kernel's address";
        expect(lib.syscall(Sys.write, ts, @intFromPtr(said), said.len) == said.len, 267);
        var heard: [64]u8 = undefined;
        var got: usize = 0;
        while (got < said.len) {
            const n = lib.syscall(Sys.read, ts, @intFromPtr(&heard) + got, heard.len - got);
            if (lib.isError(n) or n == 0) return expect(false, 268);
            got += n;
        }
        expect(std.mem.eql(u8, heard[0..got], said), 268);
        expect(lib.syscall(Sys.read, ts, @intFromPtr(&heard), heard.len) == 0, 269);
        const linger: abi.Linger = .{ .onoff = 1, .linger = 5 };
        expect(lib.syscall6(Sys.setsockopt, ts, abi.SOL.SOCKET, abi.SO.LINGER, @intFromPtr(&linger), @sizeOf(abi.Linger), 0) == 0, 269);
        expect(lib.syscall(Sys.close, ts, 0, 0) == 0, 269);
    }

    // The lease kept past its 4 s: renewed at its half, the address there
    // all along (the AP's counts say it was never asked for anew).
    {
        var waited: u64 = 0;
        while (waited < 6000) : (waited += 100) {
            const now = wlanAddress(udp) orelse return expect(false, 270);
            expect(std.mem.eql(u8, &now, &OWN_IP), 270);
            sleepMs(100);
        }
    }

    // An address by hand, in place of the lease's (`ip address replace`):
    // left alone past what the lease would have lasted.
    var ra: Attrs = .{};
    ra.put(IFA_LOCAL, &BY_HAND_IP);
    ra.put(IFA_ADDRESS, &BY_HAND_IP);
    expect(rtChange(rt, RTM_NEWADDR, F_CREATE | F_REPLACE, &addrMsg(24, ifindex), ra.bytes()) == 0, 271);
    expect(waitAddress(udp, BY_HAND_IP, 1000), 272);
    sleepMs(5000);
    expect(waitAddress(udp, BY_HAND_IP, 0), 273);
    // (Its default route stays, as `ip address replace` leaves it, but
    // is no longer DHCP's.)
    expect((defaultRoute(rt, ifindex) orelse return expect(false, 274)).protocol != RTPROT_DHCP, 274);
    // Taken away: the kernel asks for one again.
    expect(rtChange(rt, RTM_DELADDR, 0, &addrMsg(24, ifindex), ra.bytes()) == 0, 275);
    expect(waitAddress(udp, OWN_IP, 15_000), 276);

    // wlan0 brought down: the lease given back, then the station leaves.
    r = named("wlan0");
    std.mem.writeInt(u16, r[16..18], 0, .little);
    expect(ifreq(udp, SIOCSIFFLAGS, &r) == 0, 277);
    {
        const e = event(&.{CMD_DISCONNECT}, ev_buf) orelse return expect(false, 278);
        expect(find(e.attrs, ATTR_DISCONNECTED_BY_AP) == null, 278);
    }
    expect(waitAddress(udp, null, 2000), 279);
    expect(defaultRoute(rt, ifindex) == null, 280);
    r = named("eth0");
    expect(ifreq(udp, SIOCGIFADDR, &r) == 0 and std.mem.eql(u8, r[20..24], &eth0_ip), 281);
    _ = lib.syscall(Sys.close, rt, 0, 0);
}

/// The default route through the interface `oif` in the main table, as
/// `ip route` lists it (a dump): its gateway, metric and protocol; null
/// if there is none.
const DefaultRoute = struct { gateway: [4]u8, metric: u32, protocol: u8 };

fn defaultRoute(fd: u64, oif: u32) ?DefaultRoute {
    const seq = rtSend(fd, RTM_GETROUTE, F_DUMP, &routeMsg(0), &.{});
    var found: ?DefaultRoute = null;
    var b: [8192]u8 = undefined;
    while (true) {
        const n = lib.syscall6(Sys.recvfrom, fd, @intFromPtr(&b), b.len, 0, 0, 0);
        if (lib.isError(n)) return null;
        var at: usize = 0;
        while (at + 16 <= n) {
            const len = std.mem.readInt(u32, b[at..][0..4], .little);
            if (len < 16 or at + len > n) break;
            const kind = std.mem.readInt(u16, b[at + 4 ..][0..2], .little);
            if (std.mem.readInt(u32, b[at + 8 ..][0..4], .little) == seq) {
                if (kind == NLMSG_DONE or kind == NLMSG_ERROR) return found;
                if (kind == RTM_NEWROUTE and len >= 28 and b[at + 17] == 0 and b[at + 20] == 254) {
                    const attrs = b[at + 28 .. at + len];
                    const o = find(attrs, RTA_OIF);
                    if (o != null and u32Of(o.?) == oif) {
                        const g = find(attrs, RTA_GATEWAY);
                        const m = find(attrs, RTA_PRIORITY);
                        found = .{ .gateway = if (g) |x| x[0..4].* else @splat(0), .metric = if (m) |x| u32Of(x) else 0, .protocol = b[at + 21] };
                    }
                }
            }
            at += (len + 3) & ~@as(usize, 3);
        }
    }
}

fn addrMsg(prefix: u8, ifindex: u32) [8]u8 {
    var b: [8]u8 = .{ abi.AF.INET, prefix, 0, 0, 0, 0, 0, 0 };
    std.mem.writeInt(u32, b[4..8], ifindex, .little);
    return b;
}

/// An `rtmsg` for a route of `dst_len` in the main table, as `ip route`
/// sends it (boot protocol, universe scope, unicast).
fn routeMsg(dst_len: u8) [12]u8 {
    return .{ abi.AF.INET, dst_len, 0, 0, 254, 3, 0, 1, 0, 0, 0, 0 };
}

var rt_seq: u32 = 1000;

/// Send a route netlink request of `kind` with `body` and `attrs`, with
/// an acknowledgement asked for: its error (0: none; -1: no answer).
fn rtChange(fd: u64, kind: u16, flags: u16, body: []const u8, attrs: []const u8) i32 {
    const seq = rtSend(fd, kind, flags | F_ACK, body, attrs);
    var b: [4096]u8 = undefined;
    for (0..8) |_| {
        const n = lib.syscall6(Sys.recvfrom, fd, @intFromPtr(&b), b.len, 0, 0, 0);
        if (lib.isError(n)) return -1;
        var at: usize = 0;
        while (at + 20 <= n) {
            const len = std.mem.readInt(u32, b[at..][0..4], .little);
            if (len < 16 or at + len > n) break;
            if (std.mem.readInt(u16, b[at + 4 ..][0..2], .little) == NLMSG_ERROR and std.mem.readInt(u32, b[at + 8 ..][0..4], .little) == seq)
                return -std.mem.readInt(i32, b[at + 16 ..][0..4], .little);
            at += (len + 3) & ~@as(usize, 3);
        }
    }
    return -1;
}

fn rtSend(fd: u64, kind: u16, flags: u16, body: []const u8, attrs: []const u8) u32 {
    rt_seq += 1;
    var m: [512]u8 = @splat(0);
    const len = 16 + body.len + attrs.len;
    std.mem.writeInt(u32, m[0..4], @intCast(len), .little);
    std.mem.writeInt(u16, m[4..6], kind, .little);
    std.mem.writeInt(u16, m[6..8], flags | F_REQUEST, .little);
    std.mem.writeInt(u32, m[8..12], rt_seq, .little);
    @memcpy(m[16..][0..body.len], body);
    @memcpy(m[16 + body.len ..][0..attrs.len], attrs);
    _ = lib.syscall6(Sys.sendto, fd, @intFromPtr(&m), len, 0, 0, 0);
    return rt_seq;
}

/// `ip route get`: the interface and source address of the route to
/// `dst`; null when there is none.
fn routeTo(fd: u64, dst: [4]u8) ?struct { oif: u32, prefsrc: [4]u8 } {
    var a: Attrs = .{};
    a.put(RTA_DST, &dst);
    var body = routeMsg(32);
    body[4] = 0;
    body[5] = 0;
    body[7] = 0;
    const seq = rtSend(fd, RTM_GETROUTE, 0, &body, a.bytes());
    var b: [4096]u8 = undefined;
    for (0..8) |_| {
        const n = lib.syscall6(Sys.recvfrom, fd, @intFromPtr(&b), b.len, 0, 0, 0);
        if (lib.isError(n)) return null;
        var at: usize = 0;
        while (at + 16 <= n) {
            const len = std.mem.readInt(u32, b[at..][0..4], .little);
            if (len < 16 or at + len > n) break;
            const kind = std.mem.readInt(u16, b[at + 4 ..][0..2], .little);
            if (std.mem.readInt(u32, b[at + 8 ..][0..4], .little) == seq) {
                if (kind == NLMSG_ERROR) return null;
                if (kind == RTM_NEWROUTE and len >= 28) {
                    const oif = find(b[at + 28 .. at + len], RTA_OIF) orelse return null;
                    const src = find(b[at + 28 .. at + len], RTA_PREFSRC) orelse return null;
                    return .{ .oif = u32Of(oif), .prefsrc = src[0..4].* };
                }
            }
            at += (len + 3) & ~@as(usize, 3);
        }
    }
    return null;
}

/// A DHCP message of `kind` from `chaddr`, as `dhclient` sends it on a
/// packet socket: in an Ethernet frame to everyone, from 0.0.0.0 (or
/// `ciaddr` when renewing), with the address `requested` asked for and
/// the server named (`ROUTER`) when given. Its length.
fn dhcpFrame(out: *[400]u8, chaddr: [6]u8, kind: u8, ciaddr: [4]u8, requested: ?[4]u8) usize {
    @memset(out, 0);
    @memset(out[0..6], 0xFF);
    @memcpy(out[6..12], &chaddr);
    std.mem.writeInt(u16, out[12..14], 0x0800, .big);
    const m = out[14 + 28 ..];
    m[0] = 1;
    m[1] = 1;
    m[2] = 6;
    std.mem.writeInt(u32, m[4..8], DHCP_XID, .big);
    if (std.mem.eql(u8, &ciaddr, &ANY_IP)) std.mem.writeInt(u16, m[10..12], 0x8000, .big); // broadcast
    @memcpy(m[12..16], &ciaddr);
    @memcpy(m[28..34], &chaddr);
    @memcpy(m[236..240], &[_]u8{ 99, 130, 83, 99 });
    var o: usize = 240;
    m[o..][0..3].* = .{ 53, 1, kind };
    o += 3;
    if (requested) |a| {
        m[o..][0..6].* = [_]u8{ 50, 4 } ++ a;
        o += 6;
        m[o..][0..6].* = [_]u8{ 54, 4 } ++ ROUTER;
        o += 6;
    }
    m[o..][0..5].* = .{ 55, 3, 1, 3, 51 };
    o += 5;
    m[o] = 255;
    const dhcp_len = 300;
    const udp_len = 8 + dhcp_len;
    const ip = out[14..][0..20];
    ip.* = .{ 0x45, 0, 0, 0, 0, 0, 0, 0, 64, 17, 0, 0 } ++ ciaddr ++ [_]u8{ 255, 255, 255, 255 };
    std.mem.writeInt(u16, ip[2..4], 20 + udp_len, .big);
    std.mem.writeInt(u16, ip[10..12], checksum(ip), .big);
    const u = out[34..][0..8];
    std.mem.writeInt(u16, u[0..2], 68, .big);
    std.mem.writeInt(u16, u[2..4], 67, .big);
    std.mem.writeInt(u16, u[4..6], udp_len, .big);
    return 14 + 20 + udp_len;
}

const Dhcp = struct { kind: u8 = 0, yiaddr: [4]u8 = ANY_IP, server: [4]u8 = ANY_IP, router: [4]u8 = ANY_IP, prefix: u8 = 0 };

/// A DHCP answer (BOOTREPLY) to this station's exchange.
fn dhcpParse(m: []const u8) ?Dhcp {
    if (m.len < 240 or m[0] != 2 or std.mem.readInt(u32, m[4..8], .big) != DHCP_XID) return null;
    var d: Dhcp = .{ .yiaddr = m[16..20].* };
    var i: usize = 240;
    while (i + 2 <= m.len and m[i] != 255) {
        if (m[i] == 0) {
            i += 1;
            continue;
        }
        const n = m[i + 1];
        if (i + 2 + n > m.len) return null;
        const v = m[i + 2 ..][0..n];
        switch (m[i]) {
            53 => if (n == 1) {
                d.kind = v[0];
            },
            54 => if (n == 4) {
                d.server = v[0..4].*;
            },
            3 => if (n >= 4) {
                d.router = v[0..4].*;
            },
            1 => if (n == 4) {
                d.prefix = @intCast(@popCount(std.mem.readInt(u32, v[0..4], .big)));
            },
            else => {},
        }
        i += 2 + n;
    }
    return d;
}

/// The next DHCP answer of `kind` the packet socket takes.
fn dhcpAnswer(pk: u64, in: *[1600]u8, kind: u8) ?Dhcp {
    for (0..16) |_| {
        const n = recvFrame(pk, in, 0x0800) orelse return null;
        if (n < 14 + 28 + 240 or in[14 + 9] != 17) continue;
        if (std.mem.readInt(u16, in[14 + 22 ..][0..2], .big) != 68) continue;
        const d = dhcpParse(in[14 + 28 .. n]) orelse continue;
        if (d.kind == kind) return d;
    }
    return null;
}

/// The next frame of `ethertype` the packet socket takes: its length.
fn recvFrame(fd: u64, buf: []u8, ethertype: u16) ?usize {
    recv_skipped = 0;
    recv_errno = 0;
    const began = monotonicMs();
    defer recv_ms = monotonicMs() - began;
    for (0..16) |_| {
        const n = lib.syscall6(Sys.recvfrom, fd, @intFromPtr(buf.ptr), buf.len, 0, 0, 0);
        if (lib.isError(n)) {
            recv_errno = 0 -% n;
            return null;
        }
        if (n >= 14 and std.mem.readInt(u16, buf[12..14], .big) == ethertype) return n;
        if (recv_skipped < recv_skipped_types.len) recv_skipped_types[recv_skipped] = if (n >= 14) std.mem.readInt(u16, buf[12..14], .big) else 0;
        recv_skipped += 1;
    }
    return null;
}

/// What the last `recvFrame` did (for `noAnswerReport`): frames of other
/// types passed over and their types, the error it ended with, how long
/// it took.
var recv_skipped: usize = 0;
var recv_skipped_types: [16]u16 = undefined;
var recv_errno: u64 = 0;
var recv_ms: u64 = 0;

fn monotonicMs() u64 {
    var ts: abi.TimeSpec = undefined;
    _ = lib.syscall(Sys.clock_gettime, 1, @intFromPtr(&ts), 0);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

/// No answer to the ARP request over wlan0: what the station layer, the
/// packet socket and the AP say, printed for the log.
fn noAnswerReport(pk: u64, ifindex: u32, bssid: [6]u8, udp: u64, ev_buf: *[4096]u8) void {
    lib.print("wifi_join: no answer: recvfrom ended with errno {d} after {d} ms, {d} other frames passed over", .{ recv_errno, recv_ms, recv_skipped });
    for (recv_skipped_types[0..@min(recv_skipped, recv_skipped_types.len)]) |t| lib.print(" {x:0>4}", .{t});
    lib.print("\n", .{});
    var r = named("wlan0");
    const flags: u16 = if (ifreq(udp, SIOCGIFFLAGS, &r) == 0) std.mem.readInt(u16, r[16..18], .little) else 0xFFFF;
    var pending: i32 = -1;
    _ = lib.syscall(Sys.ioctl, pk, 0x541B, @intFromPtr(&pending)); // FIONREAD
    lib.print("wifi_join: wlan0 flags {x}, the packet socket's next frame {d} bytes\n", .{ flags, pending });
    // The station as GET_STATION tells it.
    var a: Attrs = .{};
    a.u32_(ATTR_IFINDEX, ifindex);
    a.put(ATTR_MAC, &bssid);
    const seq = ask(family, 0, CMD_GET_STATION, a.bytes());
    if (event(&.{CMD_NEW_STATION}, ev_buf)) |e| {
        if (find(e.attrs, ATTR_STA_INFO)) |info| {
            const rx = if (find(info, STA_INFO_RX_PACKETS)) |v| u32Of(v) else 0;
            const tx = if (find(info, STA_INFO_TX_PACKETS)) |v| u32Of(v) else 0;
            const set = if (find(info, STA_INFO_STA_FLAGS)) |fl| std.mem.readInt(u32, fl[4..8], .little) else 0;
            lib.print("wifi_join: GET_STATION: rx {d} tx {d} flags {x}\n", .{ rx, tx, set });
        }
    } else lib.print("wifi_join: GET_STATION: no station\n", .{});
    _ = ackOf(seq);
    // The AP's view, as it was when told to stop (not this program's
    // with `radio`).
    if (ap_child == 0) return;
    _ = lib.syscall(Sys.write, ap_stop, @intFromPtr("x"), 1);
    var c: ap.Counters = .{};
    _ = lib.syscall(Sys.read, ap_result, @intFromPtr(&c), @sizeOf(ap.Counters));
    lib.print("wifi_join: the AP: stage {d}, pairwise key {}, auths {d} assocs {d} handshakes {d}; data frames {d} ({d} passed over), EAPOL {d} ({d} turned down, last {s}), dropped {d}; arps {d} echoes {d}; forgotten {d} times (last {c}); SAE commits again {d}; sends refused {d} (errno {d})\n", .{
        c.stage, c.keyed,  c.auths,   c.assocs,      c.handshakes,    c.data_rx,     c.data_ignored, c.eapol_rx, c.eapol_errors, std.mem.sliceTo(&c.eapol_error, 0), c.rx_dropped,
        c.arps,  c.echoes, c.forgets, c.forgot_last, c.commits_again, c.send_errors, c.send_errno,
    });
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
