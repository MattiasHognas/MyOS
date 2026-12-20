//! A Wi-Fi station in the kernel: the 802.11 station layer
//! (`net/station.zig`) on a radio that sends and takes frames as they
//! are, with what the kernel gives it: a mutex, the radio's frames
//! (heard on the radio's thread), `nl80211` above it (`wireless.zig`,
//! the joining commands as `radio.Mlme`), a scan done in software
//! (probes on each channel, what answers reported) or by the radio
//! itself, the deadlines of a join, and its network device
//! (`net/links.zig`: packet sockets send through it and take what it
//! receives).
//!
//! The radio is the virtual pair's first (`net/hwsim.zig`,
//! `plugVirtual`) or a card whose driver is a process (`pcradio.zig`,
//! `plug`): either gives its `Backend`, and hands what it hears to
//! `receive`. There is one station at a time. What the station layer has
//! to tell `nl80211` is queued and told by a thread of its own, never
//! from a call `nl80211` made with its mutex held. Lock order:
//! `nl80211`'s mutex, then the station's; the station's is never held
//! while `nl80211` is called.

const std = @import("std");
const heap = @import("heap.zig");
const io = @import("io.zig");
const clock = @import("clock.zig");
const thread = @import("thread.zig");
const timer = @import("timer.zig");
const Mutex = @import("sync/mutex.zig").Mutex;
const SpinLock = @import("sync/spinlock.zig").SpinLock;
const wireless = @import("wireless.zig");
const station = @import("net/station.zig");
const hwsim = @import("net/hwsim.zig");
const links = @import("net/links.zig");
const radio = wireless.radio;
const nl80211 = wireless.nl80211;

pub const Addr = [6]u8;
pub const BAND_2GHZ = radio.BAND_2GHZ;
pub const BAND_5GHZ = radio.BAND_5GHZ;

/// What the station asks of its radio. Each is called with no spinlock
/// held, perhaps with the station's mutex or `nl80211`'s, and never waits.
pub const Backend = struct {
    ctx: *anyopaque,
    /// Send a frame as it is on the channel the radio is on: whether it
    /// was taken (one not taken is lost, as on the air).
    send: *const fn (ctx: *anyopaque, frame: []const u8) bool,
    /// Go to channel `freq`.
    set_channel: *const fn (ctx: *anyopaque, freq: u32) void,
    /// For a radio that scans by itself: scan as asked (whether it was
    /// taken), what it hears meanwhile handed to `receive`, its end to
    /// `scanEnded`; and stop it.
    scan: ?*const fn (ctx: *anyopaque, req: *const OffloadScan) bool = null,
    abort_scan: ?*const fn (ctx: *anyopaque) void = null,
    /// For a radio whose firmware keeps the BSS: the station's network
    /// changed (told before the frame of the step that changed it).
    link: ?*const fn (ctx: *anyopaque, l: *const Link) void = null,
};

/// The station's network as a radio is told it: the BSSID while it joins
/// or is joined (zero: none), its association ID while associated, the
/// BSS's channel.
pub const Link = struct {
    bssid: Addr = @splat(0),
    assoc: bool = false,
    aid: u16 = 0,
    freq: u32 = 0,

    fn eql(a: *const Link, b: *const Link) bool {
        return std.mem.eql(u8, &a.bssid, &b.bssid) and a.assoc == b.assoc and a.aid == b.aid and a.freq == b.freq;
    }
};

/// A scan handed to a radio that scans by itself: the channels the rules
/// allow, those where it may only listen (a bit per channel), the SSIDs
/// to probe for, the elements to add to its probes.
pub const OffloadScan = struct {
    freqs: []const u32,
    passive: u64,
    ssids: []const [32]u8,
    ssid_lens: []const u8,
    ie: []const u8,
};

/// The virtual radio's address and what a radio is: 2.4 and 5 GHz, the
/// ciphers of WPA2 and WPA3 in software, SAE, the control port over
/// `nl80211`.
pub const ADDR: Addr = .{ 0x02, 0x00, 0x00, 0x00, 0x00, 0x00 };
const ciphers = [_]u32{ radio.CIPHER_CCMP, radio.CIPHER_GCMP, radio.CIPHER_CCMP_256, radio.CIPHER_GCMP_256, radio.CIPHER_BIP_CMAC_128, radio.CIPHER_BIP_GMAC_128, radio.CIPHER_BIP_GMAC_256, radio.CIPHER_BIP_CMAC_256 };
const desc: radio.Description = blk: {
    var d: radio.Description = .{
        .perm_addr = ADDR,
        .ciphers = &ciphers,
        .interface_modes = 1 << nl80211.IFTYPE.STATION,
        .features = nl80211.FEATURE.SAE,
        .max_scan_ssids = 4,
        .max_scan_ie_len = 256,
        .available_antennas_tx = 1,
        .available_antennas_rx = 1,
    };
    d.bands[radio.BAND_2GHZ] = .{ .channels = &radio.channels_2ghz, .rates = &radio.rates_2ghz };
    d.bands[radio.BAND_5GHZ] = .{ .channels = &radio.channels_5ghz, .rates = &radio.rates_5ghz };
    // As mac80211 gives a station: any management frame sent, action
    // frames and probe requests taken.
    d.mgmt_tx[nl80211.IFTYPE.STATION] = 0xFFFF;
    d.mgmt_rx[nl80211.IFTYPE.STATION] = 1 << 13 | 1 << 4;
    for ([_]u32{ nl80211.EXT_FEATURE_CONTROL_PORT_OVER_NL80211, nl80211.EXT_FEATURE_CONTROL_PORT_NO_PREAUTH }) |f| d.ext_features[f / 8] |= 1 << (f % 8);
    break :blk d;
};

const MAX_SCAN_FREQS = 64;
/// How long a scan listens on a channel: after its probes, and where it
/// may not send any (a beacon comes every 100 TUs).
const DWELL_ACTIVE_MS = 20;
const DWELL_PASSIVE_MS = 110;
/// How often a join's deadline is looked at.
const TICK_MS = 50;

const Wlan = struct {
    mutex: Mutex = .{},
    st: station.Station,
    out: station.Out = .{},
    be: Backend,
    /// What the radio is: the template with its address and bands.
    desc: radio.Description,
    /// The virtual pair's radio it is on, when it is (`plugVirtual`).
    hw: ?u1 = null,
    wiphy: u32 = 0,
    ifindex: u32 = 0,
    /// The interface is up, and its port open (as last told to `links`).
    up: bool = false,
    carrier: bool = false,
    /// The network the radio was last told of (`Backend.link`).
    told_link: Link = .{},
    /// The channel and signal of the frame being taken.
    rx_freq: u32 = 0,
    rx_signal: i8 = 0,

    scan_freqs: [MAX_SCAN_FREQS]u32 = undefined,
    n_freqs: usize = 0,
    scan_ssids: [4][32]u8 = undefined,
    scan_ssid_lens: [4]u8 = undefined,
    n_ssids: usize = 0,
    scan_ie: [256]u8 = undefined,
    scan_ie_len: usize = 0,
    scan_seq: u12 = 0,
    scanning: std.atomic.Value(bool) = .init(false),
    abort: std.atomic.Value(bool) = .init(false),
    /// A thread looks at the join's deadline (set and cleared with the
    /// mutex held).
    ticking: bool = false,
    /// Threads of its own running (scans, deadlines).
    threads: std.atomic.Value(u32) = .init(0),
    /// What its scans did (for the tests).
    scans: ScanStats = .{},
};

/// What the station's scans did, counted since it came: channels
/// scanned, passed over (not the radio's, or disabled), scanned
/// actively and passively; probes sent; beacons and probe responses
/// taken as results, refused by `nl80211`, and heard with no scan
/// running; every frame heard; the flags of the last channel looked at.
pub const ScanStats = struct {
    scans: u32 = 0,
    channels: u32 = 0,
    skipped: u32 = 0,
    active: u32 = 0,
    passive: u32 = 0,
    probes: u32 = 0,
    results: u32 = 0,
    refused: u32 = 0,
    late: u32 = 0,
    heard: u32 = 0,
    last_flags: u32 = 0,
    /// Scans handed to a radio that scans by itself.
    offloaded: u32 = 0,
};

/// The one station there is (the threads it starts find it here).
var the: ?*Wlan = null;

// What is told to `nl80211`, in order, by a thread of its own.

const Pending = struct {
    next: ?*Pending = null,
    ev: union(enum) {
        frame: struct { cmd: u8 },
        timeout: struct { cmd: u8, bssid: Addr },
        connect: struct { bssid: Addr, status: u16 },
        disconnect: struct { reason: u16, by_ap: bool },
        control_port: struct { src: Addr, ethertype: u16, unencrypted: bool },
        rx_mgmt: struct { freq: u32, signal: i32 },
    },
    ifindex: u32,
    /// The frame or payload, and the elements (the heap's).
    a: []u8 = &.{},
    b: []u8 = &.{},
    c: []u8 = &.{},

    fn free(p: *Pending) void {
        heap.allocator.free(p.a);
        heap.allocator.free(p.b);
        heap.allocator.free(p.c);
        heap.allocator.destroy(p);
    }
};

var pending_lock: SpinLock = .{};
var pending_head: ?*Pending = null;
var pending_tail: ?*Pending = null;
var pending_wait: io.Queue = .{};
var telling: bool = false;
var teller_started = false;

fn dupe(b: []const u8) ?[]u8 {
    if (b.len == 0) return &.{};
    return heap.allocator.dupe(u8, b) catch null;
}

/// Queue `p` (its slices copied already) to be told.
fn queue(p: *Pending) void {
    const held = pending_lock.acquire();
    defer pending_lock.release(held);
    if (pending_tail) |t| t.next = p else pending_head = p;
    pending_tail = p;
    _ = pending_wait.endAll(0);
}

fn post(ifindex: u32, ev: @FieldType(Pending, "ev"), a: []const u8, b: []const u8, c: []const u8) void {
    const p = heap.allocator.create(Pending) catch return;
    p.* = .{ .ev = ev, .ifindex = ifindex };
    p.a = dupe(a) orelse return p.free();
    p.b = dupe(b) orelse return p.free();
    p.c = dupe(c) orelse return p.free();
    queue(p);
}

/// The station layer's events of the last step, queued. With the
/// station's mutex held (the slices are its `Out`'s).
fn postEvents(w: *Wlan) void {
    for (w.out.eventList()) |e| switch (e) {
        .auth => |f| post(w.ifindex, .{ .frame = .{ .cmd = nl80211.CMD.AUTHENTICATE } }, f, &.{}, &.{}),
        .auth_timeout => |b| post(w.ifindex, .{ .timeout = .{ .cmd = nl80211.CMD.AUTHENTICATE, .bssid = b } }, &.{}, &.{}, &.{}),
        .assoc_timeout => |b| post(w.ifindex, .{ .timeout = .{ .cmd = nl80211.CMD.ASSOCIATE, .bssid = b } }, &.{}, &.{}, &.{}),
        .assoc => |x| post(w.ifindex, .{ .frame = .{ .cmd = nl80211.CMD.ASSOCIATE } }, x.frame, x.req_ie, &.{}),
        .connect => |x| post(w.ifindex, .{ .connect = .{ .bssid = x.bssid, .status = x.status } }, &.{}, x.req_ie, x.resp_ie),
        .leave => |x| post(w.ifindex, .{ .frame = .{ .cmd = if (x.disassoc) nl80211.CMD.DISASSOCIATE else nl80211.CMD.DEAUTHENTICATE } }, x.frame, &.{}, &.{}),
        .disconnect => |x| post(w.ifindex, .{ .disconnect = .{ .reason = x.reason, .by_ap = x.by_ap } }, &.{}, &.{}, &.{}),
        .control_port => |x| post(w.ifindex, .{ .control_port = .{ .src = x.src, .ethertype = x.ethertype, .unencrypted = x.unencrypted } }, x.payload, &.{}, &.{}),
        .unprot_leave => |x| post(w.ifindex, .{ .frame = .{ .cmd = if (x.disassoc) nl80211.CMD.UNPROT_DISASSOCIATE else nl80211.CMD.UNPROT_DEAUTHENTICATE } }, x.frame, &.{}, &.{}),
        .rx_mgmt => |f| post(w.ifindex, .{ .rx_mgmt = .{ .freq = w.rx_freq, .signal = w.rx_signal } }, f, &.{}, &.{}),
    };
}

fn teller() void {
    while (true) {
        const p = blk: {
            const held = pending_lock.acquire();
            defer pending_lock.release(held);
            while (pending_head == null) _ = io.waitKillable(&pending_wait, &pending_lock);
            const p = pending_head.?;
            pending_head = p.next;
            if (pending_head == null) pending_tail = null;
            telling = true;
            break :blk p;
        };
        switch (p.ev) {
            .frame => |x| wireless.mlmeFrame(p.ifindex, x.cmd, p.a, p.b),
            .timeout => |x| wireless.mlmeTimeout(p.ifindex, x.cmd, x.bssid),
            .connect => |x| wireless.connectResult(p.ifindex, x.bssid, x.status, p.b, p.c),
            .disconnect => |x| wireless.disconnected(p.ifindex, x.reason, x.by_ap),
            .control_port => |x| _ = wireless.controlPortRx(p.ifindex, x.src, x.ethertype, x.unencrypted, p.a),
            .rx_mgmt => |x| _ = wireless.rxMgmt(p.ifindex, x.freq, x.signal, p.a),
        }
        p.free();
        const held = pending_lock.acquire();
        telling = false;
        pending_lock.release(held);
    }
}

/// Whether everything queued has been told.
fn told() bool {
    const held = pending_lock.acquire();
    defer pending_lock.release(held);
    return pending_head == null and !telling;
}

// A step of the station layer and what it asks for.

/// Send what the last step asked to, give its frame to the network
/// device and queue its events. With the mutex held. Whether the link's
/// state changed (to be told once the mutex is let go).
fn finish(w: *Wlan) bool {
    tellRadioLink(w);
    if (w.out.tx) |f| _ = w.be.send(w.be.ctx, f);
    if (w.out.deliver) |e| links.deliver(w.ifindex, e);
    postEvents(w);
    w.out.reset();
    const carrier = w.st.portOpen();
    if (carrier == w.carrier) return false;
    w.carrier = carrier;
    return true;
}

/// The station's network as it is after a step, told to a radio that
/// keeps the BSS if it changed. With the mutex held.
fn tellRadioLink(w: *Wlan) void {
    const tell = w.be.link orelse return;
    const s = &w.st;
    var now: Link = .{};
    if (s.state != .idle) {
        now.bssid = s.bssid;
        now.freq = s.freq;
    }
    if (s.state == .associated) {
        now.assoc = true;
        now.aid = s.aid;
    }
    if (now.eql(&w.told_link)) return;
    w.told_link = now;
    tell(w.be.ctx, &now);
}

fn tellLink(w: *Wlan, changed: bool) void {
    if (changed) links.setState(w.ifindex, w.up, w.carrier);
}

/// Look at the join's deadline from a thread of its own while there is
/// one. With the mutex held.
fn watchDeadline(w: *Wlan) void {
    if (w.ticking or w.st.deadline == null) return;
    _ = w.threads.fetchAdd(1, .acq_rel);
    w.ticking = true;
    _ = thread.spawn(ticker, null) catch {
        w.ticking = false;
        _ = w.threads.fetchSub(1, .acq_rel);
    };
}

fn ticker() void {
    const w = the.?;
    defer _ = w.threads.fetchSub(1, .acq_rel);
    while (true) {
        timer.sleepMs(TICK_MS);
        w.mutex.lock();
        w.st.tick(clock.nanos(), &w.out);
        const changed = finish(w);
        const more = w.st.deadline != null;
        if (!more) w.ticking = false;
        w.mutex.unlock();
        tellLink(w, changed);
        if (!more) return;
    }
}

/// A frame the radio of `Backend.ctx` `ctx` heard, from its driver (on
/// the driver's thread, with no spinlock held). Nothing if the station
/// there is is not on that radio.
pub fn receive(ctx: *anyopaque, f: []const u8, freq: u32, signal_dbm: i8) void {
    const w = the orelse return;
    if (w.be.ctx != ctx) return;
    heard(w, f, freq, signal_dbm);
}

/// A frame heard on the radio (the air's thread).
fn heard(ctx: *anyopaque, f: []const u8, freq: u32, signal_dbm: i8) void {
    const w: *Wlan = @ptrCast(@alignCast(ctx));
    _ = @atomicRmw(u32, &w.scans.heard, .Add, 1, .monotonic);
    if (station.scanResult(f)) |h| {
        if (!w.scanning.load(.acquire)) {
            _ = @atomicRmw(u32, &w.scans.late, .Add, 1, .monotonic);
            return;
        }
        const taken = wireless.scanResult(w.wiphy, .{
            .bssid = h.bssid,
            .freq = freq,
            .tsf = h.beacon.timestamp,
            .beacon_interval = h.beacon.interval,
            .capability = h.beacon.capability,
            .signal_mbm = @as(i32, signal_dbm) * 100,
            .ies = h.beacon.ies,
            .probe_response = h.probe_response,
        });
        _ = @atomicRmw(u32, if (taken) &w.scans.results else &w.scans.refused, .Add, 1, .monotonic);
        return;
    }
    w.mutex.lock();
    // (Where an action frame for the programs registered for it was heard.)
    w.rx_freq = freq;
    w.rx_signal = signal_dbm;
    w.st.receive(f, signal_dbm, clock.nanos(), &w.out);
    const changed = finish(w);
    w.mutex.unlock();
    tellLink(w, changed);
}

// The radio's operations, as `nl80211` calls them (its mutex held).

fn ctxOf(ctx: *anyopaque) *Wlan {
    return @ptrCast(@alignCast(ctx));
}

fn stationError(e: station.Error) radio.Error {
    return switch (e) {
        error.Busy => error.Busy,
        error.NotSupported => error.NotSupported,
        error.Invalid => error.Invalid,
        error.NotConnected => error.NotConnected,
        error.Already => error.Already,
        error.NotFound => error.NotFound,
        error.NoLink => error.NoLink,
    };
}

fn scan(ctx: *anyopaque, req: *const radio.ScanRequest) radio.Error!void {
    const w = ctxOf(ctx);
    if (w.scanning.load(.acquire)) return error.Busy;
    if (req.freqs.len > MAX_SCAN_FREQS or req.ssids.len > w.scan_ssids.len or req.ie.len > w.scan_ie.len) return error.Invalid;
    @memcpy(w.scan_freqs[0..req.freqs.len], req.freqs);
    w.n_freqs = req.freqs.len;
    for (req.ssids, 0..) |s, k| {
        @memcpy(w.scan_ssids[k][0..s.len], s);
        w.scan_ssid_lens[k] = @intCast(s.len);
    }
    w.n_ssids = req.ssids.len;
    @memcpy(w.scan_ie[0..req.ie.len], req.ie);
    w.scan_ie_len = req.ie.len;
    w.abort.store(false, .release);
    w.scanning.store(true, .release);
    _ = w.threads.fetchAdd(1, .acq_rel);
    _ = thread.spawn(scanner, null) catch {
        w.scanning.store(false, .release);
        _ = w.threads.fetchSub(1, .acq_rel);
        return error.NoMemory;
    };
}

fn abortScan(ctx: *anyopaque) void {
    const w = ctxOf(ctx);
    w.abort.store(true, .release);
    // A scan the radio runs by itself: it is told, and its end follows.
    if (w.be.abort_scan) |f| if (w.scanning.load(.acquire)) f(w.be.ctx);
}

/// A scan in software: on each channel, a probe for each SSID asked for
/// (none where the rules forbid sending, or when none was asked: then it
/// only listens), then a while to hear the answers. On a radio that scans
/// by itself the channels the rules allow are handed to it, each marked
/// passive or not, and its end comes from it (`scanEnded`).
fn scanner() void {
    const w = the.?;
    defer _ = w.threads.fetchSub(1, .acq_rel);
    var buf: [700]u8 = undefined;
    const offload = w.be.scan != null;
    var list: [MAX_SCAN_FREQS]u32 = undefined;
    var n_list: usize = 0;
    var passive: u64 = 0;
    w.scans.scans += 1;
    for (w.scan_freqs[0..w.n_freqs]) |freq| {
        if (w.abort.load(.acquire)) break;
        const ch = wireless.channel(w.wiphy, freq) orelse {
            w.scans.skipped += 1;
            continue;
        };
        w.scans.last_flags = ch.flags;
        if (ch.flags & radio.Channel.DISABLED != 0) {
            w.scans.skipped += 1;
            continue;
        }
        const active = w.n_ssids != 0 and ch.flags & radio.Channel.NO_IR == 0;
        w.scans.channels += 1;
        if (active) w.scans.active += 1 else w.scans.passive += 1;
        if (offload) {
            if (!active) passive |= @as(u64, 1) << @intCast(n_list);
            list[n_list] = freq;
            n_list += 1;
            continue;
        }
        w.be.set_channel(w.be.ctx, freq);
        if (active) for (0..w.n_ssids) |k| {
            w.scan_seq +%= 1;
            const rates: []const u8 = if (freq < 3000) &.{ 0x82, 0x84, 0x8b, 0x96, 0x0c, 0x12, 0x18, 0x24 } else &.{ 0x8c, 0x12, 0x98, 0x24, 0xb0, 0x48, 0x60, 0x6c };
            if (station.probeRequest(&buf, w.st.own, w.scan_seq, w.scan_ssids[k][0..w.scan_ssid_lens[k]], rates, w.scan_ie[0..w.scan_ie_len])) |p| {
                if (w.be.send(w.be.ctx, p)) w.scans.probes += 1;
            }
        };
        timer.sleepMs(if (active) DWELL_ACTIVE_MS else DWELL_PASSIVE_MS);
    }
    if (offload and n_list != 0 and !w.abort.load(.acquire)) {
        const req: OffloadScan = .{
            .freqs = list[0..n_list],
            .passive = passive,
            .ssids = w.scan_ssids[0..w.n_ssids],
            .ssid_lens = w.scan_ssid_lens[0..w.n_ssids],
            .ie = w.scan_ie[0..w.scan_ie_len],
        };
        if (w.be.scan.?(w.be.ctx, &req)) {
            w.scans.offloaded += 1;
            return;
        }
        // Not taken (the radio's driver gone, or its ring full): ended.
        w.abort.store(true, .release);
    }
    // Back to the BSS's channel.
    if (!offload) {
        w.mutex.lock();
        if (w.st.state != .idle) w.be.set_channel(w.be.ctx, w.st.freq);
        w.mutex.unlock();
    }
    const aborted = w.abort.load(.acquire);
    w.scanning.store(false, .release);
    wireless.scanDone(w.wiphy, aborted);
}

/// The scan a radio that scans by itself said has ended (on its driver's
/// thread): told to `nl80211` once, and only if one was running.
pub fn scanEnded(ctx: *anyopaque, aborted: bool) void {
    const w = the orelse return;
    if (w.be.ctx != ctx or w.be.scan == null) return;
    if (!w.scanning.swap(false, .acq_rel)) return;
    wireless.scanDone(w.wiphy, aborted or w.abort.load(.acquire));
}

fn auth(ctx: *anyopaque, req: *const radio.AuthRequest) radio.Error!void {
    const w = ctxOf(ctx);
    w.mutex.lock();
    defer w.mutex.unlock();
    w.be.set_channel(w.be.ctx, req.freq);
    w.st.authenticate(req.bssid, req.freq, req.ssid, req.auth_type, req.ie, req.auth_data, clock.nanos(), &w.out) catch |e| return stationError(e);
    _ = finish(w);
    watchDeadline(w);
}

fn assoc(ctx: *anyopaque, req: *const radio.AssocRequest) radio.Error!void {
    const w = ctxOf(ctx);
    w.mutex.lock();
    defer w.mutex.unlock();
    w.st.associate(req.bssid, .{
        .mfp = req.use_mfp,
        .control_port = req.control_port,
        .control_port_ethertype = req.control_port_ethertype,
        .control_port_over_nl80211 = req.control_port_over_nl80211,
        .privacy = req.privacy,
    }, req.ie, clock.nanos(), &w.out) catch |e| return stationError(e);
    _ = finish(w);
    watchDeadline(w);
}

fn deauth(ctx: *anyopaque, ifindex: u32, bssid: Addr, reason: u16, local: bool, disassoc: bool) radio.Error!void {
    _ = ifindex;
    const w = ctxOf(ctx);
    const changed = blk: {
        w.mutex.lock();
        defer w.mutex.unlock();
        w.st.leave(bssid, reason, local, disassoc, &w.out) catch |e| return stationError(e);
        break :blk finish(w);
    };
    tellLink(w, changed);
}

fn addKey(ctx: *anyopaque, req: *const radio.KeyRequest) radio.Error!void {
    const w = ctxOf(ctx);
    w.mutex.lock();
    defer w.mutex.unlock();
    w.st.addKey(req.idx, req.cipher, req.data, req.seq, req.pairwise) catch |e| return stationError(e);
}

fn delKey(ctx: *anyopaque, ifindex: u32, idx: u8, mac: ?Addr) radio.Error!void {
    _ = ifindex;
    const w = ctxOf(ctx);
    w.mutex.lock();
    defer w.mutex.unlock();
    w.st.delKey(idx, mac != null) catch |e| return stationError(e);
}

fn authorize(ctx: *anyopaque, ifindex: u32, mac: Addr, authorized: bool) radio.Error!void {
    _ = ifindex;
    const w = ctxOf(ctx);
    const changed = blk: {
        w.mutex.lock();
        defer w.mutex.unlock();
        w.st.authorize(mac, authorized) catch |e| return stationError(e);
        break :blk finish(w);
    };
    tellLink(w, changed);
}

fn stationInfo(ctx: *anyopaque, ifindex: u32, mac: Addr) ?radio.StationInfo {
    _ = ifindex;
    const w = ctxOf(ctx);
    w.mutex.lock();
    defer w.mutex.unlock();
    const s = &w.st;
    if (s.state != .associated or !std.mem.eql(u8, &mac, &s.bssid)) return null;
    const now = clock.nanos();
    return .{
        .inactive_ms = @intCast(@min((now -| s.last_rx) / std.time.ns_per_ms, std.math.maxInt(u32))),
        .rx_bytes = s.counters.rx_bytes,
        .tx_bytes = s.counters.tx_bytes,
        .rx_packets = s.counters.rx_packets,
        .tx_packets = s.counters.tx_packets,
        .signal_dbm = s.signal_dbm,
        .tx_rate = 540,
        .connected_s = @intCast(@min((now -| s.connected_at) / std.time.ns_per_s, std.math.maxInt(u32))),
        .authorized = s.authorized,
        .authenticated = true,
        .associated = true,
        .mfp = s.mfp,
    };
}

fn mgmtTx(ctx: *anyopaque, ifindex: u32, freq: u32, f: []const u8) radio.Error!void {
    _ = ifindex;
    _ = freq;
    const w = ctxOf(ctx);
    w.mutex.lock();
    defer w.mutex.unlock();
    w.st.sendMgmt(f, &w.out) catch |e| return stationError(e);
    _ = finish(w);
}

fn controlPortTx(ctx: *anyopaque, req: *const radio.ControlPortTx) radio.Error!void {
    const w = ctxOf(ctx);
    w.mutex.lock();
    defer w.mutex.unlock();
    w.st.sendControlPort(req.dest, req.ethertype, req.unencrypted, req.payload, &w.out) catch |e| return stationError(e);
    _ = finish(w);
}

const mlme: radio.Mlme = .{
    .auth = auth,
    .assoc = assoc,
    .deauth = deauth,
    .add_key = addKey,
    .del_key = delKey,
    .authorize = authorize,
    .station = stationInfo,
    .mgmt_tx = mgmtTx,
    .control_port_tx = controlPortTx,
};
const ops: radio.Ops = .{ .scan = scan, .abort_scan = abortScan, .mlme = &mlme };

// The network device.

fn linkSend(ctx: *anyopaque, frame: []const u8) links.SendError!void {
    const w = ctxOf(ctx);
    if (frame.len < 14) return error.TooLong;
    if (frame.len > station.MAX_ETH) return error.TooLong;
    w.mutex.lock();
    defer w.mutex.unlock();
    // (Not associated, or the port closed to it: lost, as Linux's card
    // without its carrier loses it.)
    if (w.st.sendData(frame, &w.out)) _ = finish(w);
}

fn linkSetUp(ctx: *anyopaque, up: bool) bool {
    const w = ctxOf(ctx);
    if (!wireless.setUp(w.ifindex, up)) return false;
    w.up = up;
    links.setState(w.ifindex, up, w.carrier and up);
    return true;
}

// Coming and going.

/// Held while a station comes or goes.
var plugging: Mutex = .{};

/// The hwsim radio's calls (its first radio's).
fn hwsimSend(_: *anyopaque, f: []const u8) bool {
    return hwsim.send(0, f);
}
fn hwsimSetChannel(_: *anyopaque, freq: u32) void {
    hwsim.setChannel(0, freq);
}

/// A station made for radio `be` with address `addr` and the bands in
/// `bands` (a bit per `radio.BAND_*`), not yet anywhere, or null.
fn make(be: Backend, addr: Addr, bands: u32) ?*Wlan {
    if (the != null) return null;
    if (!teller_started) {
        _ = thread.spawn(teller, null) catch return null;
        teller_started = true;
    }
    const w = heap.allocator.create(Wlan) catch return null;
    w.* = .{ .st = .{ .own = addr }, .be = be, .desc = desc };
    w.desc.perm_addr = addr;
    for (0..radio.NUM_BANDS) |b| {
        if (bands & (@as(u32, 1) << @intCast(b)) == 0) w.desc.bands[b] = null;
    }
    return w;
}

/// `w` made `nl80211`'s radio with its interface `wlan0`, down, and the
/// stack's link: its wiphy's number, or null.
fn register(w: *Wlan) ?u32 {
    const idx = wireless.addRadio(.{ .ctx = w, .ops = &ops, .desc = &w.desc }, "wlan0") orelse return null;
    w.wiphy = idx;
    w.ifindex = wireless.firstInterface(idx);
    var l: links.Link = .{ .index = w.ifindex, .mac = w.st.own, .ctx = w, .send = linkSend, .set_up = linkSetUp, .dhcp = true };
    @memcpy(l.name[0..5], "wlan0");
    l.name_len = 5;
    _ = links.add(l);
    return idx;
}

/// The station on the virtual pair's first radio, as `wlan0`, its
/// interface down: its wiphy's number, or null (no memory, or one is
/// there already).
pub fn plugVirtual() ?u32 {
    plugging.lock();
    defer plugging.unlock();
    const w = make(.{ .ctx = @ptrCast(&hwsim.stats), .send = hwsimSend, .set_channel = hwsimSetChannel }, ADDR, 1 << radio.BAND_2GHZ | 1 << radio.BAND_5GHZ) orelse return null;
    w.hw = 0;
    the = w;
    if (!hwsim.attach(0, heard, w)) {
        the = null;
        heap.allocator.destroy(w);
        return null;
    }
    return register(w) orelse {
        hwsim.detach(0);
        the = null;
        heap.allocator.destroy(w);
        return null;
    };
}

/// The station on a card's radio (`pcradio.zig`), as `wlan0`, its
/// interface down: its wiphy's number, or null (no memory, or a station
/// is there already). What the radio hears comes to `receive`.
pub fn plug(be: Backend, addr: Addr, bands: u32) ?u32 {
    plugging.lock();
    defer plugging.unlock();
    const w = make(be, addr, bands) orelse return null;
    the = w;
    return register(w) orelse {
        the = null;
        heap.allocator.destroy(w);
        return null;
    };
}

/// Bring `wlan0` up or down, as `SIOCSIFFLAGS` would.
pub fn setUp(up: bool) bool {
    const w = the orelse return false;
    return linkSetUp(w, up);
}

/// The station goes, once its threads are done and what it had to tell
/// is told (within a few seconds): whether they were.
pub fn unplug() bool {
    plugging.lock();
    defer plugging.unlock();
    return unplugLocked();
}

/// The station on the radio of `Backend.ctx` `ctx` goes, as `unplug`;
/// false if the station there is is on another (or none is there).
pub fn unplugRadio(ctx: *anyopaque) bool {
    plugging.lock();
    defer plugging.unlock();
    const w = the orelse return false;
    if (w.be.ctx != ctx) return false;
    return unplugLocked();
}

fn unplugLocked() bool {
    const w = the orelse return false;
    links.remove(w.ifindex);
    w.abort.store(true, .release);
    wireless.removeRadio(w.wiphy);
    if (w.hw) |hw| hwsim.detach(hw);
    var waited: usize = 0;
    while (w.threads.load(.acquire) != 0 or !told()) : (waited += 1) {
        if (waited == 3000) return false;
        timer.sleepMs(1);
    }
    the = null;
    heap.allocator.destroy(w);
    return true;
}

/// What its scans did (for the tests).
pub fn scanStats() ?ScanStats {
    const w = the orelse return null;
    return w.scans;
}

/// Whether the radio hears through the station there is (for the tests).
pub fn listening() bool {
    const w = the orelse return false;
    const hw = w.hw orelse return false;
    return hwsim.listener(hw) == @as(*anyopaque, w);
}

/// What the station has counted (for the tests).
pub fn counters() ?station.Counters {
    const w = the orelse return null;
    w.mutex.lock();
    defer w.mutex.unlock();
    return w.st.counters;
}
