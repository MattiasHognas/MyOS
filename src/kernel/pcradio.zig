//! A Wi-Fi radio whose driver is a process: the kernel's side of the
//! memory the two share (what is in it, and the calls, are
//! `drivers/pcidev_uapi.zig`, "A Wi-Fi radio whose driver is the
//! process").
//!
//! A device is made a radio before its driver runs (`make`, by
//! `driver_programs.zig` for the devices a radio's driver matches, or by
//! a test); its driver attaches through the claim of the device's slot
//! (`pcidev.zig`) and the station (`wlan.zig`) comes then, on the radio's
//! `Backend`: `wlan0` and its wiphy are there while a driver is. The
//! driver's end, a kill among the ways, detaches it; the station goes on
//! a thread of the kernel's (it waits for the station's own threads,
//! which may not be done where the claim ends), and the next attach waits
//! for that.
//!
//! What the station asks (frames to send, a channel, a scan, and what its
//! network is now) is copied
//! into the next slot of the kernel's ring under the slot's lock, and the
//! process told if it had emptied the ring. What the process tells comes
//! in on `WIFI_KICK`, on its thread: each entry copied out of its slot
//! into the radio's own buffer before anything looks at it, the slot
//! given back, and the copy handed to the station, under the radio's
//! receive mutex (the station takes its own mutex and may send).

const std = @import("std");

const abi = @import("abi");
const E = abi.E;
const uapi = @import("../drivers/pcidev_uapi.zig");
const memfd = @import("memfd.zig");
const pmm = @import("pmm.zig");
const uaccess = @import("uaccess.zig");
const pcidev = @import("pcidev.zig");
const thread = @import("thread.zig");
const timer = @import("timer.zig");
const wlan = @import("wlan.zig");
const Mutex = @import("sync/mutex.zig").Mutex;

const log = std.log.scoped(.pcradio);

fn err(e: E) u64 {
    return abi.err(e);
}

/// The most radios with drivers in processes.
pub const MAX_RADIOS = 2;

const PAGES: usize = @intCast(uapi.WIFI_SIZE / 4096);

/// How long an attach waits for the last driver's station to go.
const GONE_WAIT_MS = 5000;

pub const Radio = struct {
    slot: *pcidev.Slot,
    /// Under the slot's lock: the claim attached and its shared memory,
    /// page by page.
    claim: ?*pcidev.Claim = null,
    pages: [PAGES]u64 = undefined,
    /// Under the slot's lock: the kernel's entries put in so far.
    tx_head: u32 = 0,
    /// Under the receive mutex: the process's entries taken in so far,
    /// and the copy of the one being taken.
    rx_mutex: Mutex = .{},
    rx_tail: u32 = 0,
    rx_buf: [uapi.WIFI_BUF]u8 = undefined,
    /// The station is on it (from the attach until it has gone).
    plugged: std.atomic.Value(bool) = .init(false),
    /// Its driver ended and its station is to go.
    going: std.atomic.Value(bool) = .init(false),
    /// The attach is done: its station there, its wiphy known.
    ready: std.atomic.Value(bool) = .init(false),
    wiphy: u32 = 0,
    stats: Stats = .{},
};

/// What a radio did, counted from boot.
pub const Stats = struct {
    /// Entries put into the kernel's ring, refused because it was full or
    /// no driver was attached, and the times the driver was told.
    sent: u64 = 0,
    full: u64 = 0,
    detached: u64 = 0,
    told: u64 = 0,
    /// Frames taken in, scans ended, transmit statuses taken, entries
    /// refused (a length, kind or count that cannot be), counters that
    /// could not be, `WIFI_KICK`s.
    received: u64 = 0,
    scans_done: u64 = 0,
    statuses: u64 = 0,
    bad_entries: u64 = 0,
    bad_counters: u64 = 0,
    kicks: u64 = 0,
    /// Drivers attached, ever, and stations gone after them; attaches
    /// refused for the driver's version.
    attaches: u64 = 0,
    unplugged: u64 = 0,
    bad_versions: u64 = 0,
    /// Times the driver said it could not follow the station's network.
    link_failures: u64 = 0,
};

var radios: [MAX_RADIOS]Radio = undefined;
var n_radios: usize = 0;

fn count(field: *u64) void {
    _ = @atomicRmw(u64, field, .Add, 1, .monotonic);
}

pub fn all() []Radio {
    return radios[0..n_radios];
}

/// Make the device of `slot` a radio: its driver may attach. Null when
/// no radio is left.
pub fn make(slot: *pcidev.Slot) ?*Radio {
    if (slot.radio) |r| return r;
    if (n_radios == MAX_RADIOS) return null;
    const r = &radios[n_radios];
    r.* = .{ .slot = slot };
    n_radios += 1;
    @atomicStore(?*Radio, &slot.radio, r, .release);
    return r;
}

pub fn header(r: *Radio) *uapi.WifiHeader {
    return @ptrCast(@alignCast(pmm.physToVirt(r.pages[0])));
}

fn bytesAt(r: *Radio, offset: u64) [*]u8 {
    return pmm.physToVirt(r.pages[@intCast(offset / 4096)]) + @as(usize, @intCast(offset % 4096));
}

fn attached(r: *Radio) bool {
    return @atomicLoad(?*pcidev.Claim, &r.claim, .acquire) != null;
}

/// An entry into the kernel's ring: `kind`, `freq`, and `body` copied
/// into its slot by `fill` (`body.len` bytes). Whether it was put in.
fn put(r: *Radio, kind: u16, freq: u32, len: usize, ctx: anytype, comptime fill: fn (@TypeOf(ctx), []u8) void) bool {
    if (len > uapi.WIFI_BUF) return false;
    const s = r.slot;
    const held = s.lock.acquire();
    defer s.lock.release(held);
    const claim = r.claim orelse {
        count(&r.stats.detached);
        return false;
    };
    const h = header(r);
    const head = r.tx_head;
    const tail = @atomicLoad(u32, &h.tx_tail, .acquire);
    const filled = uapi.wifiFilled(head, tail) orelse uapi.WIFI_SLOTS;
    if (filled >= uapi.WIFI_SLOTS) {
        count(&r.stats.full);
        return false;
    }
    fill(ctx, bytesAt(r, uapi.wifiTxBuf(head))[0..len]);
    h.tx[head % uapi.WIFI_SLOTS] = .{ .kind = kind, .len = @intCast(len), .freq = freq };
    @atomicStore(u32, &h.tx_head, head +% 1, .seq_cst);
    r.tx_head = head +% 1;
    count(&r.stats.sent);
    asm volatile ("mfence" ::: .{ .memory = true });
    if (uapi.netMustTell(head, @atomicLoad(u32, &h.tx_tail, .seq_cst))) {
        count(&r.stats.told);
        pcidev.eventLocked(claim);
    }
    return true;
}

fn copyBytes(src: []const u8, dst: []u8) void {
    @memcpy(dst, src);
}

fn fillNothing(_: void, _: []u8) void {}

fn fillScan(req: *const wlan.OffloadScan, dst: []u8) void {
    const s: *align(1) uapi.WifiScan = @ptrCast(dst.ptr);
    s.* = scanOf(req);
}

/// What the kernel's ring carries for the scan `req`.
pub fn scanOf(req: *const wlan.OffloadScan) uapi.WifiScan {
    var s: uapi.WifiScan = .{};
    const n = @min(req.freqs.len, uapi.WIFI_SCAN_FREQS);
    s.n_freqs = @intCast(n);
    @memcpy(s.freqs[0..n], req.freqs[0..n]);
    s.passive = req.passive;
    const k = @min(req.ssids.len, uapi.WIFI_SCAN_SSIDS);
    s.n_ssids = @intCast(k);
    for (0..k) |i| {
        s.ssid_len[i] = @min(req.ssid_lens[i], 32);
        s.ssids[i] = req.ssids[i];
    }
    const ie = @min(req.ie.len, uapi.WIFI_SCAN_IE);
    s.ie_len = @intCast(ie);
    @memcpy(s.ie[0..ie], req.ie[0..ie]);
    return s;
}

// The station's calls (`wlan.Backend`).

fn ctxOf(ctx: *anyopaque) *Radio {
    return @ptrCast(@alignCast(ctx));
}

fn send(ctx: *anyopaque, frame: []const u8) bool {
    return put(ctxOf(ctx), uapi.WIFI_TX_FRAME, 0, frame.len, frame, copyBytes);
}

fn setChannel(ctx: *anyopaque, freq: u32) void {
    _ = put(ctxOf(ctx), uapi.WIFI_TX_CHANNEL, freq, 0, {}, fillNothing);
}

fn scan(ctx: *anyopaque, req: *const wlan.OffloadScan) bool {
    return put(ctxOf(ctx), uapi.WIFI_TX_SCAN, 0, @sizeOf(uapi.WifiScan), req, fillScan);
}

fn abortScan(ctx: *anyopaque) void {
    _ = put(ctxOf(ctx), uapi.WIFI_TX_SCAN_ABORT, 0, 0, {}, fillNothing);
}

fn fillLink(l: *const wlan.Link, dst: []u8) void {
    const out: *align(1) uapi.WifiLink = @ptrCast(dst.ptr);
    out.* = linkOf(l);
}

/// What the kernel's ring carries for the station's network `l`.
pub fn linkOf(l: *const wlan.Link) uapi.WifiLink {
    if (!l.assoc) return .{ .bssid = l.bssid, .freq = l.freq };
    return .{
        .bssid = l.bssid,
        .assoc = 1,
        .aid = l.aid,
        .freq = l.freq,
        .rates = l.rates & uapi.WIFI_RATES_ALL,
        .flags = if (l.short_slot) uapi.WIFI_LINK_SHORT_SLOT else 0,
        .beacon_int = l.beacon_int,
        .dtim_period = l.dtim_period,
    };
}

fn linkChanged(ctx: *anyopaque, l: *const wlan.Link) void {
    _ = put(ctxOf(ctx), uapi.WIFI_TX_LINK, l.freq, @sizeOf(uapi.WifiLink), l, fillLink);
}

// The driver's calls.

/// `WIFI_ATTACH`: the claim becomes the radio's driver, and the station
/// comes on it.
pub fn attach(claim: *pcidev.Claim, arg: u64) u64 {
    const s = claim.slot;
    const r = s.radio orelse return err(.NODEV);
    var req: uapi.WifiAttach = undefined;
    uaccess.copyFromUser(std.mem.asBytes(&req), arg) catch return err(.FAULT);
    // A driver built for other entries than the kernel's is refused
    // before anything is made, and told which the kernel's are.
    if (!uapi.wifiVersionOk(&req)) {
        log.warn("{s}: a radio driver of version {d} refused, the kernel's is {d}", .{ s.nodeName(), req.version, uapi.WIFI_VERSION });
        count(&r.stats.bad_versions);
        req.version = uapi.WIFI_VERSION;
        uaccess.copyToUser(arg, std.mem.asBytes(&req)) catch return err(.FAULT);
        return err(.PROTONOSUPPORT);
    }
    if (!uapi.wifiAttachValid(&req)) return err(.INVAL);
    // The last driver's station gone first.
    var waited: u64 = 0;
    while (r.plugged.load(.acquire)) : (waited += 10) {
        if (waited >= GONE_WAIT_MS) return err(.BUSY);
        timer.sleepMs(10);
    }
    const mem = memfd.createAnonymous(uapi.WIFI_SIZE) catch return err(.NOMEM);
    var pages: [PAGES]u64 = undefined;
    if (!memfd.makeAll(mem, &pages)) {
        memfd.release(mem);
        return err(.NOMEM);
    }
    {
        const held = s.lock.acquire();
        defer s.lock.release(held);
        if (claim.wifi_mem != null or r.claim != null) {
            memfd.release(mem);
            return err(.BUSY);
        }
        claim.wifi_mem = mem;
        @memcpy(&r.pages, &pages);
        r.tx_head = 0;
        r.rx_tail = 0;
        r.going.store(false, .release);
        @atomicStore(?*pcidev.Claim, &r.claim, claim, .release);
    }
    var bands: u32 = 0;
    if (req.bands & uapi.WIFI_BAND_2GHZ != 0) bands |= 1 << wlan.BAND_2GHZ;
    if (req.bands & uapi.WIFI_BAND_5GHZ != 0) bands |= 1 << wlan.BAND_5GHZ;
    const scans = req.flags & uapi.WIFI_F_SCAN != 0;
    const be: wlan.Backend = .{
        .ctx = r,
        .send = send,
        .set_channel = setChannel,
        .scan = if (scans) scan else null,
        .abort_scan = if (scans) abortScan else null,
        .link = linkChanged,
    };
    r.plugged.store(true, .release);
    r.wiphy = wlan.plug(be, req.mac, bands) orelse {
        r.plugged.store(false, .release);
        const held = s.lock.acquire();
        defer s.lock.release(held);
        @atomicStore(?*pcidev.Claim, &r.claim, null, .release);
        return err(.BUSY);
    };
    count(&r.stats.attaches);
    r.ready.store(true, .release);
    log.info("{s}: radio driver attached, {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}, wiphy {d}", .{ s.nodeName(), req.mac[0], req.mac[1], req.mac[2], req.mac[3], req.mac[4], req.mac[5], r.wiphy });
    req.wiphy = r.wiphy;
    req.size = uapi.WIFI_SIZE;
    req.offset = uapi.WIFI_OFFSET;
    uaccess.copyToUser(arg, std.mem.asBytes(&req)) catch return err(.FAULT);
    return 0;
}

/// `WIFI_KICK`: what the driver put in, taken in.
pub fn kick(claim: *pcidev.Claim) u64 {
    const r = claim.slot.radio orelse return err(.NODEV);
    if (@atomicLoad(?*pcidev.Claim, &r.claim, .acquire) != claim) return err(.INVAL);
    count(&r.stats.kicks);
    return if (takeIn(r)) 0 else err(.INVAL);
}

/// An entry of the process's ring read out of the memory it can write
/// at any time: each field loaded exactly once, through a volatile
/// pointer. A plain copy would not do: the compiler may read the shared
/// memory again where the copy is used, after the check.
fn entryOnce(shared: *const uapi.WifiEntry) uapi.WifiEntry {
    const v: *const volatile uapi.WifiEntry = shared;
    return .{ .kind = v.kind, .flags = v.flags, .len = v.len, .freq = v.freq, .signal = v.signal };
}

fn takeIn(r: *Radio) bool {
    r.rx_mutex.lock();
    defer r.rx_mutex.unlock();
    if (!attached(r)) return true;
    const h = header(r);
    while (true) {
        const head = @atomicLoad(u32, &h.rx_head, .acquire);
        const n = uapi.wifiFilled(head, r.rx_tail) orelse {
            count(&r.stats.bad_counters);
            return false;
        };
        if (n == 0) return true;
        for (0..n) |_| {
            const i = r.rx_tail;
            // The entry copied, then what it says checked: each field
            // read once (`entryOnce`), so that what is checked is what
            // is used whatever the process writes meanwhile.
            const e = entryOnce(&h.rx[i % uapi.WIFI_SLOTS]);
            const frame_ok = e.kind == uapi.WIFI_RX_FRAME and e.len >= uapi.WIFI_MIN_FRAME and e.len <= uapi.WIFI_BUF;
            if (frame_ok) @memcpy(r.rx_buf[0..e.len], bytesAt(r, uapi.wifiRxBuf(i))[0..e.len]);
            r.rx_tail = i +% 1;
            @atomicStore(u32, &h.rx_tail, r.rx_tail, .release);
            if (frame_ok) {
                count(&r.stats.received);
                const signal: i8 = @intCast(std.math.clamp(e.signal, -128, 0));
                wlan.receive(r, r.rx_buf[0..e.len], e.freq, signal);
            } else if (e.kind == uapi.WIFI_RX_SCAN_DONE) {
                count(&r.stats.scans_done);
                wlan.scanEnded(r, e.flags & uapi.WIFI_SCAN_ABORTED != 0);
            } else if (e.kind == uapi.WIFI_RX_TX_STATUS and e.freq <= uapi.WIFI_STATUS_MAX and e.signal >= 0 and e.signal <= uapi.WIFI_STATUS_MAX) {
                count(&r.stats.statuses);
                wlan.txStatus(r, e.freq, @intCast(e.signal));
            } else if (e.kind == uapi.WIFI_RX_LINK_FAILED) {
                count(&r.stats.link_failures);
                wlan.linkFailed(r);
            } else count(&r.stats.bad_entries);
        }
    }
}

/// The claim is let go of (`pcidev.release`): no driver from here on, the
/// shared memory the caller's to free, the station to go on a thread of
/// the kernel's.
pub fn detach(claim: *pcidev.Claim) void {
    const r = claim.slot.radio orelse return;
    {
        const held = claim.slot.lock.acquire();
        defer claim.slot.lock.release(held);
        if (r.claim != claim) return;
        @atomicStore(?*pcidev.Claim, &r.claim, null, .release);
        r.ready.store(false, .release);
    }
    if (!r.plugged.load(.acquire)) return;
    r.going.store(true, .release);
    _ = thread.spawn(unplugGone, null) catch {
        log.err("{s}: no thread to take its station away", .{claim.slot.nodeName()});
        return;
    };
}

/// Each radio whose driver ended without its station: the station taken
/// away.
fn unplugGone() void {
    for (radios[0..n_radios]) |*r| {
        if (!r.going.swap(false, .acq_rel)) continue;
        if (!wlan.unplugRadio(r)) log.warn("{s}: its station did not go in time", .{r.slot.nodeName()});
        count(&r.stats.unplugged);
        r.plugged.store(false, .release);
    }
}

/// Whether the radio has a driver attached and its station.
pub fn isUp(r: *Radio) bool {
    return attached(r) and r.ready.load(.acquire);
}

/// The driver's own counters in the shared memory, for the tests; null
/// while no driver is attached.
pub fn counters(r: *Radio) ?[32]u64 {
    const held = r.slot.lock.acquire();
    defer r.slot.lock.release(held);
    if (r.claim == null) return null;
    var out: [32]u64 = undefined;
    for (&out, &header(r).counters) |*d, *w| d.* = @atomicLoad(u64, w, .monotonic);
    return out;
}
