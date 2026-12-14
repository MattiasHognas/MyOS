//! evdev, Linux's interface to input devices, as far as it needs no
//! kernel: what a device can report and what it reports, the queue of
//! each open file of it, the `EVIOC*` requests by number, and the texts
//! of its directory in `/sys`. Tested on the host
//! (`tests/host/evdev_test.zig`); `evdev.zig` puts it between the drivers,
//! the device nodes and the programs.
//!
//! The rules are Linux's (`drivers/input/input.c`, `evdev.c`), since
//! Debian's compositors, libinput and libevdev run on it unchanged:
//!
//! - A driver reports values (type, code, value) and ends a packet with
//!   `EV_SYN`/`SYN_REPORT`. A value the device cannot report is dropped,
//!   and so is one that changes nothing: a key already down pressed again
//!   (but `2`, a repeat, passes), a switch or a light already so, a
//!   relative axis that moved by 0, an absolute axis at the value it had
//!   (within its fuzz). The values of a packet wait in the device until
//!   its `SYN_REPORT`, and go to the open files together, each stamped
//!   with the time the packet ended; a packet with nothing in it is not
//!   passed on. A packet longer than the device's room is cut with a
//!   `SYN_REPORT` of its own.
//! - Each open file has a ring of events, a power of two long (at least
//!   64, eight packets of the device's usual size). A reader sees only
//!   whole packets. When the ring is full, everything unread is dropped
//!   and the reader finds `SYN_DROPPED` and the newest event, and then
//!   reads on from the next whole packet; it asks the device's state
//!   again (`EVIOCGKEY`, ...), which takes the events of that kind out of
//!   its ring, so that what it reads after is the change from what it
//!   was told.
//! - An open file may take the device for itself (`EVIOCGRAB`): the others
//!   get nothing until it lets go. It may be cut off (`EVIOCREVOKE`), may
//!   choose its clock (`EVIOCSCLOCKID`: the wall clock by default, or the
//!   monotonic one, which libinput chooses) and may ask for only some
//!   events (`EVIOCSMASK`).

const std = @import("std");

/// Event types, `EV_*`.
pub const EV = struct {
    pub const SYN: u16 = 0x00;
    pub const KEY: u16 = 0x01;
    pub const REL: u16 = 0x02;
    pub const ABS: u16 = 0x03;
    pub const MSC: u16 = 0x04;
    pub const SW: u16 = 0x05;
    pub const LED: u16 = 0x11;
    pub const SND: u16 = 0x12;
    pub const REP: u16 = 0x14;
    pub const FF: u16 = 0x15;
    pub const PWR: u16 = 0x16;
    pub const FF_STATUS: u16 = 0x17;
    pub const MAX: u16 = 0x1f;
    pub const CNT: u16 = MAX + 1;
};

/// `EV_SYN`'s codes.
pub const SYN = struct {
    pub const REPORT: u16 = 0;
    pub const CONFIG: u16 = 1;
    pub const MT_REPORT: u16 = 2;
    pub const DROPPED: u16 = 3;
};

/// The highest code of each type, and how many there are.
pub const KEY_MAX: u16 = 0x2ff;
pub const KEY_CNT: u16 = KEY_MAX + 1;
pub const REL_MAX: u16 = 0x0f;
pub const REL_CNT: u16 = REL_MAX + 1;
pub const ABS_MAX: u16 = 0x3f;
pub const ABS_CNT: u16 = ABS_MAX + 1;
pub const SW_MAX: u16 = 0x10;
pub const SW_CNT: u16 = SW_MAX + 1;
pub const MSC_MAX: u16 = 0x07;
pub const MSC_CNT: u16 = MSC_MAX + 1;
pub const LED_MAX: u16 = 0x0f;
pub const LED_CNT: u16 = LED_MAX + 1;
pub const SND_MAX: u16 = 0x07;
pub const SND_CNT: u16 = SND_MAX + 1;
pub const FF_MAX: u16 = 0x7f;
pub const FF_CNT: u16 = FF_MAX + 1;
pub const REP_MAX: u16 = 0x01;
pub const PROP_MAX: u16 = 0x1f;
pub const PROP_CNT: u16 = PROP_MAX + 1;

/// The codes this kernel's drivers report, and those the rules above
/// look at.
pub const REL_X: u16 = 0x00;
pub const REL_Y: u16 = 0x01;
pub const REL_HWHEEL: u16 = 0x06;
pub const REL_WHEEL: u16 = 0x08;
pub const REL_WHEEL_HI_RES: u16 = 0x0b;
pub const ABS_X: u16 = 0x00;
pub const ABS_Y: u16 = 0x01;
pub const ABS_MT_SLOT: u16 = 0x2f;
pub const ABS_MT_TOUCH_MAJOR: u16 = 0x30;
pub const ABS_MT_POSITION_X: u16 = 0x35;
pub const ABS_MT_TRACKING_ID: u16 = 0x39;
pub const ABS_MT_TOOL_Y: u16 = 0x3d;
pub const MSC_SCAN: u16 = 0x04;
pub const LED_NUML: u16 = 0x00;
pub const LED_CAPSL: u16 = 0x01;
pub const LED_SCROLLL: u16 = 0x02;
pub const LED_COMPOSE: u16 = 0x03;
pub const LED_KANA: u16 = 0x04;
pub const REP_DELAY: u16 = 0x00;
pub const REP_PERIOD: u16 = 0x01;
pub const BTN_LEFT: u16 = 0x110;
pub const BTN_RIGHT: u16 = 0x111;
pub const BTN_MIDDLE: u16 = 0x112;
pub const BTN_SIDE: u16 = 0x113;
pub const BTN_EXTRA: u16 = 0x114;
pub const BTN_TOUCH: u16 = 0x14a;
/// The lowest key code a module alias lists (`KEY_MIN_INTERESTING`).
pub const KEY_MUTE: u16 = 113;

/// Buses (`struct input_id`'s `bustype`).
pub const BUS = struct {
    pub const USB: u16 = 0x03;
    pub const VIRTUAL: u16 = 0x06;
    pub const I8042: u16 = 0x11;
};

/// What `EVIOCGVERSION` gives.
pub const VERSION: i32 = 0x010001;

/// A bit map of `cnt` bits, in words of 64 as Linux keeps it in
/// `unsigned long`s: in memory, bit `n` is bit `n % 8` of byte `n / 8`.
pub fn Bits(comptime cnt: u16) type {
    return struct {
        words: [WORDS]u64 = @splat(0),

        const Self = @This();
        pub const WORDS = (@as(usize, cnt) + 63) / 64;
        pub const COUNT = cnt;

        pub fn has(self: *const Self, bit: usize) bool {
            if (bit >= cnt) return false;
            return self.words[bit / 64] & (@as(u64, 1) << @intCast(bit % 64)) != 0;
        }

        pub fn set(self: *Self, bit: usize) void {
            if (bit >= cnt) return;
            self.words[bit / 64] |= @as(u64, 1) << @intCast(bit % 64);
        }

        pub fn put(self: *Self, bit: usize, on: bool) void {
            if (bit >= cnt) return;
            const m = @as(u64, 1) << @intCast(bit % 64);
            if (on) self.words[bit / 64] |= m else self.words[bit / 64] &= ~m;
        }

        pub fn count(self: *const Self) usize {
            var n: usize = 0;
            for (self.words) |w| n += @popCount(w);
            return n;
        }

        /// Its bytes, as a program is given them.
        pub fn bytes(self: *const Self) []const u8 {
            return std.mem.sliceAsBytes(&self.words);
        }
    };
}

pub const EvBits = Bits(EV.CNT);
pub const KeyBits = Bits(KEY_CNT);
pub const RelBits = Bits(REL_CNT);
pub const AbsBits = Bits(ABS_CNT);
pub const MscBits = Bits(MSC_CNT);
pub const LedBits = Bits(LED_CNT);
pub const SndBits = Bits(SND_CNT);
pub const FfBits = Bits(FF_CNT);
pub const SwBits = Bits(SW_CNT);
pub const PropBits = Bits(PROP_CNT);

/// `struct input_id`.
pub const Id = extern struct {
    bustype: u16 = 0,
    vendor: u16 = 0,
    product: u16 = 0,
    version: u16 = 0,
};

/// `struct input_absinfo`.
pub const AbsInfo = extern struct {
    value: i32 = 0,
    minimum: i32 = 0,
    maximum: i32 = 0,
    fuzz: i32 = 0,
    flat: i32 = 0,
    resolution: i32 = 0,
};

/// `struct input_event` on x86-64: the time as `struct timeval`.
pub const InputEvent = extern struct {
    sec: i64,
    usec: i64,
    type: u16,
    code: u16,
    value: i32,
};

comptime {
    std.debug.assert(@sizeOf(InputEvent) == 24);
    std.debug.assert(@sizeOf(AbsInfo) == 24);
    std.debug.assert(@sizeOf(Id) == 8);
}

/// What a device can report, as its driver says when it registers it.
pub const Caps = struct {
    ev: EvBits = .{},
    key: KeyBits = .{},
    rel: RelBits = .{},
    abs: AbsBits = .{},
    msc: MscBits = .{},
    led: LedBits = .{},
    snd: SndBits = .{},
    ff: FfBits = .{},
    sw: SwBits = .{},
    prop: PropBits = .{},
    /// The range of each absolute axis it has (`value` is kept in
    /// `Device.abs`).
    absinfo: [ABS_CNT]AbsInfo = @splat(.{}),
};

/// The clocks an open file's events may be stamped by
/// (`EVIOCSCLOCKID`).
pub const Clock = enum { realtime, monotonic, boottime };

/// The clock of a clock ID (`CLOCK_REALTIME`, `CLOCK_MONOTONIC`,
/// `CLOCK_BOOTTIME`); null for any other.
pub fn clockOf(id: u32) ?Clock {
    return switch (id) {
        0 => .realtime,
        1 => .monotonic,
        7 => .boottime,
        else => null,
    };
}

/// The time a packet ended, by each clock: nanoseconds since the epoch
/// and since boot (the machine does not sleep, so boot time is
/// monotonic time).
pub const Time = struct {
    real: u64 = 0,
    mono: u64 = 0,

    fn of(t: Time, clock: Clock) struct { sec: i64, usec: i64 } {
        const ns = switch (clock) {
            .realtime => t.real,
            .monotonic, .boottime => t.mono,
        };
        return .{ .sec = @intCast(ns / std.time.ns_per_s), .usec = @intCast(ns % std.time.ns_per_s / std.time.ns_per_us) };
    }
};

/// How many of each type `EVIOCSMASK` keeps a mask for (Linux's
/// `evdev_get_mask_cnt`); 0 for a type that has none.
pub fn maskCount(t: u32) u16 {
    return switch (t) {
        0 => EV.CNT,
        EV.KEY => KEY_CNT,
        EV.REL => REL_CNT,
        EV.ABS => ABS_CNT,
        EV.MSC => MSC_CNT,
        EV.SW => SW_CNT,
        EV.LED => LED_CNT,
        EV.SND => SND_CNT,
        EV.FF => FF_CNT,
        else => 0,
    };
}

/// The masks of an open file (`EVIOCSMASK`): each type's codes it wants,
/// or every code where no mask was set.
pub const Masks = struct {
    ev: ?EvBits = null,
    key: ?KeyBits = null,
    rel: ?RelBits = null,
    abs: ?AbsBits = null,
    msc: ?MscBits = null,
    sw: ?SwBits = null,
    led: ?LedBits = null,
    snd: ?SndBits = null,
    ff: ?FfBits = null,

    /// The mask of type `t` as bytes, null where none is set (or the type
    /// has none: `maskCount` is 0).
    pub fn bytesOf(m: *const Masks, t: u32) ?[]const u8 {
        return switch (t) {
            0 => if (m.ev) |*b| b.bytes() else null,
            EV.KEY => if (m.key) |*b| b.bytes() else null,
            EV.REL => if (m.rel) |*b| b.bytes() else null,
            EV.ABS => if (m.abs) |*b| b.bytes() else null,
            EV.MSC => if (m.msc) |*b| b.bytes() else null,
            EV.SW => if (m.sw) |*b| b.bytes() else null,
            EV.LED => if (m.led) |*b| b.bytes() else null,
            EV.SND => if (m.snd) |*b| b.bytes() else null,
            EV.FF => if (m.ff) |*b| b.bytes() else null,
            else => null,
        };
    }

    /// Set the mask of type `t` from `src` (bytes as `Bits.bytes`; what
    /// is past them is cleared, what is past the type's codes not read).
    pub fn set(m: *Masks, t: u32, src: []const u8) void {
        switch (t) {
            0 => m.ev = fill(EvBits, src),
            EV.KEY => m.key = fill(KeyBits, src),
            EV.REL => m.rel = fill(RelBits, src),
            EV.ABS => m.abs = fill(AbsBits, src),
            EV.MSC => m.msc = fill(MscBits, src),
            EV.SW => m.sw = fill(SwBits, src),
            EV.LED => m.led = fill(LedBits, src),
            EV.SND => m.snd = fill(SndBits, src),
            EV.FF => m.ff = fill(FfBits, src),
            else => {},
        }
    }

    fn fill(comptime B: type, src: []const u8) B {
        var b: B = .{};
        const dst = std.mem.sliceAsBytes(&b.words);
        const n = @min(src.len, dst.len);
        @memcpy(dst[0..n], src[0..n]);
        // Bits past the type's last code stay clear.
        var bit: usize = B.COUNT;
        while (bit < B.WORDS * 64) : (bit += 1) b.words[bit / 64] &= ~(@as(u64, 1) << @intCast(bit % 64));
        return b;
    }

    /// Whether an event of `t`, `code` is kept from the open file
    /// (Linux's `__evdev_is_filtered`): `EV_SYN` never is.
    pub fn filtered(m: *const Masks, t: u16, code: u16) bool {
        if (t == EV.SYN) return false;
        if (m.ev) |*b| if (!b.has(t)) return true;
        const bytes = m.bytesOf(t) orelse return false;
        if (code >= maskCount(t)) return false;
        return bytes[code / 8] & (@as(u8, 1) << @intCast(code % 8)) == 0;
    }
};

/// One open file of a device: its ring of events and its settings.
pub const Client = struct {
    /// A power of two long (`bufferSize`); the caller's memory.
    buffer: []InputEvent,
    /// Where the next event goes, the next one to be read, and the end of
    /// the last whole packet: a reader reads up to it.
    head: u32 = 0,
    tail: u32 = 0,
    packet_head: u32 = 0,
    clock: Clock = .realtime,
    revoked: bool = false,
    masks: Masks = .{},
    /// A whole packet came since the caller last looked: its readers are
    /// to be woken.
    woken: bool = false,
    /// The next open file of the device.
    next: ?*Client = null,

    fn mask(c: *const Client) u32 {
        return @intCast(c.buffer.len - 1);
    }

    /// Whether a whole packet waits to be read.
    pub fn readable(c: *const Client) bool {
        return c.packet_head != c.tail;
    }

    /// Linux's `__pass_event`: put `ev` on the ring; a full ring drops
    /// everything unread but `SYN_DROPPED` and `ev`.
    pub fn pass(c: *Client, ev: InputEvent) void {
        c.buffer[c.head] = ev;
        c.head = (c.head + 1) & c.mask();
        if (c.head == c.tail) {
            c.tail = (c.head -% 2) & c.mask();
            c.buffer[c.tail] = .{ .sec = ev.sec, .usec = ev.usec, .type = EV.SYN, .code = SYN.DROPPED, .value = 0 };
            c.packet_head = c.tail;
        }
        if (ev.type == EV.SYN and ev.code == SYN.REPORT) c.packet_head = c.head;
    }

    /// The next event of a whole packet, taken off the ring.
    pub fn fetch(c: *Client) ?InputEvent {
        if (c.packet_head == c.tail) return null;
        const ev = c.buffer[c.tail];
        c.tail = (c.tail + 1) & c.mask();
        return ev;
    }

    /// Linux's `__evdev_queue_syn_dropped`: a `SYN_DROPPED` stamped `t`,
    /// seen once the next packet ends.
    pub fn queueDropped(c: *Client, t: Time) void {
        const at = t.of(c.clock);
        c.buffer[c.head] = .{ .sec = at.sec, .usec = at.usec, .type = EV.SYN, .code = SYN.DROPPED, .value = 0 };
        c.head = (c.head + 1) & c.mask();
        if (c.head == c.tail) {
            c.tail = (c.head -% 1) & c.mask();
            c.packet_head = c.tail;
        }
    }

    /// Linux's `__evdev_flush_queue`: the events of type `t` taken out of
    /// the ring, and the packets left with nothing in them.
    pub fn flushType(c: *Client, t: u16) void {
        std.debug.assert(t != EV.SYN);
        var head = c.tail;
        c.packet_head = c.tail;
        var num: u32 = 1; // a leading SYN_REPORT is kept
        var i = c.tail;
        while (i != c.head) : (i = (i + 1) & c.mask()) {
            const ev = c.buffer[i];
            const is_report = ev.type == EV.SYN and ev.code == SYN.REPORT;
            if (ev.type == t) continue;
            if (is_report and num == 0) continue;
            if (head != i) c.buffer[head] = ev;
            num += 1;
            head = (head + 1) & c.mask();
            if (is_report) {
                num = 0;
                c.packet_head = head;
            }
        }
        c.head = head;
    }

    /// Linux's `evdev_set_clk_type`: another clock; what is waiting is
    /// dropped (with `SYN_DROPPED`), as its times are by the other.
    pub fn setClock(c: *Client, clock: Clock, t: Time) void {
        if (c.clock == clock) return;
        c.clock = clock;
        if (c.head != c.tail) {
            c.head = c.tail;
            c.packet_head = c.tail;
            c.queueDropped(t);
        }
    }

    /// Linux's `evdev_pass_values` to this client.
    fn passValues(c: *Client, vals: []const Value, t: Time) void {
        if (c.revoked) return;
        const at = t.of(c.clock);
        for (vals) |v| {
            if (c.masks.filtered(v.type, v.code)) continue;
            if (v.type == EV.SYN and v.code == SYN.REPORT) {
                if (c.packet_head == c.head) continue; // an empty packet
                c.woken = true;
            }
            c.pass(.{ .sec = at.sec, .usec = at.usec, .type = v.type, .code = v.code, .value = v.value });
        }
    }
};

/// A value as a driver reports it.
pub const Value = struct { type: u16, code: u16, value: i32 };

/// Values one packet may hold before it is cut (`max_vals`), at most.
pub const MAX_VALS = 64;

/// How many events a packet of a device of `caps` has at most, as Linux
/// estimates it (`input_estimate_events_per_packet`).
pub fn eventsPerPacket(caps: *const Caps) u32 {
    var mt_slots: u32 = 0;
    if (caps.abs.has(ABS_MT_TRACKING_ID)) {
        const r = caps.absinfo[ABS_MT_TRACKING_ID];
        const n: i64 = @as(i64, r.maximum) - r.minimum + 1;
        mt_slots = @intCast(std.math.clamp(n, 2, 32));
    } else if (caps.abs.has(ABS_MT_POSITION_X)) mt_slots = 2;
    var events: u32 = mt_slots + 1;
    if (caps.ev.has(EV.ABS)) {
        for (0..ABS_CNT) |i| {
            if (!caps.abs.has(i)) continue;
            events += if (isMtAxis(@intCast(i))) mt_slots else 1;
        }
    }
    if (caps.ev.has(EV.REL)) events += @intCast(caps.rel.count());
    return events + 7; // room for keys and MSC
}

fn isMtValue(code: u16) bool {
    return code >= ABS_MT_TOUCH_MAJOR and code <= ABS_MT_TOOL_Y;
}

fn isMtAxis(code: u16) bool {
    return code == ABS_MT_SLOT or isMtValue(code);
}

/// The length of an open file's ring for a device of `caps`: eight of its
/// packets, at least 64 events, rounded up to a power of two (Linux's
/// `evdev_compute_buffer_size`).
pub fn bufferSize(caps: *const Caps) u32 {
    const n = @max(eventsPerPacket(caps) * 8, 64);
    return std.math.ceilPowerOfTwo(u32, n) catch unreachable;
}

/// A device: what it can report, its state, the packet it is putting
/// together, and its open files.
pub const Device = struct {
    caps: Caps = .{},
    /// What is down, on or closed now.
    key: KeyBits = .{},
    led: LedBits = .{},
    snd: SndBits = .{},
    sw: SwBits = .{},
    /// The repeat delay and period (ms), for a device with `EV_REP`.
    rep: [2]i32 = .{ 0, 0 },
    vals: [MAX_VALS]Value = undefined,
    num_vals: u32 = 0,
    max_vals: u32 = MAX_VALS,
    clients: ?*Client = null,
    grab: ?*Client = null,

    /// Ready to take values: `EV_SYN` always reported, `KEY_RESERVED`
    /// never, a repeat of 250 ms and 33 ms for a device with `EV_REP`
    /// (Linux's `input_register_device`), and the packet's room.
    pub fn init(d: *Device, caps: *const Caps) void {
        d.* = .{};
        d.caps = caps.*;
        d.caps.ev.set(EV.SYN);
        d.caps.key.put(0, false);
        if (d.caps.ev.has(EV.REP)) d.rep = .{ 250, 33 };
        d.max_vals = @min(eventsPerPacket(&d.caps) + 2, MAX_VALS);
    }

    pub fn attach(d: *Device, c: *Client) void {
        c.next = d.clients;
        d.clients = c;
    }

    /// `c` taken off the device, and its grab given up.
    pub fn detach(d: *Device, c: *Client) void {
        if (d.grab == c) d.grab = null;
        var link = &d.clients;
        while (link.*) |one| : (link = &one.next) {
            if (one == c) {
                link.* = c.next;
                c.next = null;
                return;
            }
        }
    }

    /// A value from the driver (Linux's `input_event`), or written by a
    /// program (`input_inject_event`): kept or dropped by the rules at
    /// the top, the packet passed on at its end. `t` is the time now.
    pub fn handle(d: *Device, typ: u16, code: u16, value: i32, t: Time) void {
        if (!d.caps.ev.has(typ)) return;
        var v = value;
        const disp = d.disposition(typ, code, &v);
        if (!disp.handlers) return;
        d.vals[d.num_vals] = .{ .type = typ, .code = code, .value = v };
        d.num_vals += 1;
        if (disp.flush) {
            if (d.num_vals >= 2) d.passValues(d.vals[0..d.num_vals], t);
            d.num_vals = 0;
        } else if (d.num_vals >= d.max_vals - 2) {
            d.vals[d.num_vals] = .{ .type = EV.SYN, .code = SYN.REPORT, .value = 0 };
            d.num_vals += 1;
            d.passValues(d.vals[0..d.num_vals], t);
            d.num_vals = 0;
        }
    }

    const Disposition = struct { handlers: bool = false, flush: bool = false };

    /// Linux's `input_get_disposition`: whether the value goes on, and
    /// the device's state changed by it.
    fn disposition(d: *Device, typ: u16, code: u16, value: *i32) Disposition {
        const pass: Disposition = .{ .handlers = true };
        switch (typ) {
            EV.SYN => return switch (code) {
                SYN.CONFIG, SYN.MT_REPORT => pass,
                SYN.REPORT => .{ .handlers = true, .flush = true },
                else => .{},
            },
            EV.KEY => {
                if (!d.caps.key.has(code)) return .{};
                if (value.* == 2) return pass; // a repeat changes no state
                if (d.key.has(code) == (value.* != 0)) return .{};
                d.key.put(code, value.* != 0);
                return pass;
            },
            EV.SW => {
                if (!d.caps.sw.has(code) or d.sw.has(code) == (value.* != 0)) return .{};
                d.sw.put(code, value.* != 0);
                return pass;
            },
            EV.ABS => {
                if (!d.caps.abs.has(code)) return .{};
                if (code == ABS_MT_SLOT) return .{}; // no multi-touch state is kept
                if (isMtValue(code)) return pass;
                const info = &d.caps.absinfo[code];
                value.* = defuzz(value.*, info.value, info.fuzz);
                if (value.* == info.value) return .{};
                info.value = value.*;
                return pass;
            },
            EV.REL => return if (d.caps.rel.has(code) and value.* != 0) pass else .{},
            EV.MSC => return if (d.caps.msc.has(code)) pass else .{},
            EV.LED => {
                if (!d.caps.led.has(code) or d.led.has(code) == (value.* != 0)) return .{};
                d.led.put(code, value.* != 0);
                return pass;
            },
            EV.SND => {
                if (!d.caps.snd.has(code)) return .{};
                d.snd.put(code, value.* != 0);
                return pass;
            },
            EV.REP => {
                if (code > REP_MAX or value.* < 0 or d.rep[code] == value.*) return .{};
                d.rep[code] = value.*;
                return pass;
            },
            EV.FF => return if (value.* >= 0) pass else .{},
            EV.PWR => return pass,
            else => return .{},
        }
    }

    fn passValues(d: *Device, vals: []const Value, t: Time) void {
        if (d.grab) |g| return g.passValues(vals, t);
        var c = d.clients;
        while (c) |one| : (c = one.next) one.passValues(vals, t);
    }

    /// `EVIOCGRAB` with a nonzero argument: `EBUSY` if any open file has
    /// the device already.
    pub fn grabFor(d: *Device, c: *Client) error{Busy}!void {
        if (d.grab != null) return error.Busy;
        d.grab = c;
    }

    /// `EVIOCGRAB` with 0: `EINVAL` unless `c` has it.
    pub fn ungrab(d: *Device, c: *Client) error{Invalid}!void {
        if (d.grab != c) return error.Invalid;
        d.grab = null;
    }

    /// `EVIOCREVOKE`: `c` gets nothing more, and lets go of a grab.
    pub fn revoke(d: *Device, c: *Client) void {
        c.revoked = true;
        if (d.grab == c) d.grab = null;
    }
};

/// Linux's `input_defuzz_abs_event`: a value within the axis's fuzz of
/// the last one is pulled towards it (C's division, which rounds to 0).
pub fn defuzz(value: i32, old: i32, fuzz: i32) i32 {
    if (fuzz != 0) {
        const v: i64 = value;
        const o: i64 = old;
        const f: i64 = fuzz;
        if (v > o - @divTrunc(f, 2) and v < o + @divTrunc(f, 2)) return old;
        if (v > o - f and v < o + f) return @intCast(@divTrunc(o * 3 + v, 4));
        if (v > o - f * 2 and v < o + f * 2) return @intCast(@divTrunc(o + v, 2));
    }
    return value;
}

// Requests by number (`ioctl`): Linux's `_IOC` encoding, direction in
// the top two bits, then 14 bits of size, the type, the number.

pub const IOC_NONE: u32 = 0;
pub const IOC_WRITE: u32 = 1;
pub const IOC_READ: u32 = 2;

pub fn ioc(dir: u32, typ: u8, nr: u8, size: u32) u32 {
    return dir << 30 | (size & 0x3fff) << 16 | @as(u32, typ) << 8 | nr;
}

fn iocSize(cmd: u32) u32 {
    return (cmd >> 16) & 0x3fff;
}

fn iocDir(cmd: u32) u32 {
    return cmd >> 30;
}

fn iocNr(cmd: u32) u8 {
    return @truncate(cmd);
}

fn iocType(cmd: u32) u8 {
    return @truncate(cmd >> 8);
}

/// The size of `struct input_keymap_entry`, `struct ff_effect` and
/// `struct input_mask` on x86-64.
const KEYMAP_ENTRY_SIZE = 40;
const FF_EFFECT_SIZE = 48;
const MASK_SIZE = 16;

pub const EVIOCGVERSION = ioc(IOC_READ, 'E', 0x01, 4);
pub const EVIOCGID = ioc(IOC_READ, 'E', 0x02, 8);
pub const EVIOCGREP = ioc(IOC_READ, 'E', 0x03, 8);
pub const EVIOCSREP = ioc(IOC_WRITE, 'E', 0x03, 8);
pub const EVIOCGKEYCODE = ioc(IOC_READ, 'E', 0x04, 8);
pub const EVIOCGKEYCODE_V2 = ioc(IOC_READ, 'E', 0x04, KEYMAP_ENTRY_SIZE);
pub const EVIOCSKEYCODE = ioc(IOC_WRITE, 'E', 0x04, 8);
pub const EVIOCSKEYCODE_V2 = ioc(IOC_WRITE, 'E', 0x04, KEYMAP_ENTRY_SIZE);
pub const EVIOCSFF = ioc(IOC_WRITE, 'E', 0x80, FF_EFFECT_SIZE);
pub const EVIOCRMFF = ioc(IOC_WRITE, 'E', 0x81, 4);
pub const EVIOCGEFFECTS = ioc(IOC_READ, 'E', 0x84, 4);
pub const EVIOCGRAB = ioc(IOC_WRITE, 'E', 0x90, 4);
pub const EVIOCREVOKE = ioc(IOC_WRITE, 'E', 0x91, 4);
pub const EVIOCGMASK = ioc(IOC_READ, 'E', 0x92, MASK_SIZE);
pub const EVIOCSMASK = ioc(IOC_WRITE, 'E', 0x93, MASK_SIZE);
pub const EVIOCSCLOCKID = ioc(IOC_WRITE, 'E', 0xa0, 4);

pub fn EVIOCGNAME(len: u32) u32 {
    return ioc(IOC_READ, 'E', 0x06, len);
}
pub fn EVIOCGPHYS(len: u32) u32 {
    return ioc(IOC_READ, 'E', 0x07, len);
}
pub fn EVIOCGUNIQ(len: u32) u32 {
    return ioc(IOC_READ, 'E', 0x08, len);
}
pub fn EVIOCGPROP(len: u32) u32 {
    return ioc(IOC_READ, 'E', 0x09, len);
}
pub fn EVIOCGMTSLOTS(len: u32) u32 {
    return ioc(IOC_READ, 'E', 0x0a, len);
}
pub fn EVIOCGKEY(len: u32) u32 {
    return ioc(IOC_READ, 'E', 0x18, len);
}
pub fn EVIOCGLED(len: u32) u32 {
    return ioc(IOC_READ, 'E', 0x19, len);
}
pub fn EVIOCGSND(len: u32) u32 {
    return ioc(IOC_READ, 'E', 0x1a, len);
}
pub fn EVIOCGSW(len: u32) u32 {
    return ioc(IOC_READ, 'E', 0x1b, len);
}
pub fn EVIOCGBIT(ev: u8, len: u32) u32 {
    return ioc(IOC_READ, 'E', 0x20 + ev, len);
}
pub fn EVIOCGABS(abs: u8) u32 {
    return ioc(IOC_READ, 'E', 0x40 + abs, @sizeOf(AbsInfo));
}
pub fn EVIOCSABS(abs: u8) u32 {
    return ioc(IOC_WRITE, 'E', 0xc0 + abs, @sizeOf(AbsInfo));
}

/// What a request number asks for, in the order Linux's `evdev_do_ioctl`
/// looks: the requests of fixed size, then those whose size is the
/// caller's buffer, then `EVIOCGBIT`, `EVIOCGABS` and `EVIOCSABS` by
/// their number's range. `invalid` (`EINVAL`) for any other, a terminal's
/// requests among them.
pub const Request = union(enum) {
    version,
    id,
    get_rep,
    set_rep,
    get_keycode,
    set_keycode,
    set_ff,
    remove_ff,
    effects,
    grab,
    revoke,
    get_mask,
    set_mask,
    clock_id,
    /// The caller's buffer's size.
    prop: u32,
    mt_slots: u32,
    key: u32,
    led: u32,
    snd: u32,
    sw: u32,
    name: u32,
    phys: u32,
    uniq: u32,
    bits: struct { type: u8, size: u32 },
    get_abs: struct { axis: u8, size: u32 },
    set_abs: struct { axis: u8, size: u32 },
    invalid,
};

pub fn decode(cmd: u32) Request {
    switch (cmd) {
        EVIOCGVERSION => return .version,
        EVIOCGID => return .id,
        EVIOCGREP => return .get_rep,
        EVIOCSREP => return .set_rep,
        EVIOCGKEYCODE, EVIOCGKEYCODE_V2 => return .get_keycode,
        EVIOCSKEYCODE, EVIOCSKEYCODE_V2 => return .set_keycode,
        EVIOCRMFF => return .remove_ff,
        EVIOCGEFFECTS => return .effects,
        EVIOCGRAB => return .grab,
        EVIOCREVOKE => return .revoke,
        EVIOCGMASK => return .get_mask,
        EVIOCSMASK => return .set_mask,
        EVIOCSCLOCKID => return .clock_id,
        else => {},
    }
    const size = iocSize(cmd);
    const masked = cmd & ~(@as(u32, 0x3fff) << 16);
    if (masked == EVIOCGPROP(0)) return .{ .prop = size };
    if (masked == EVIOCGMTSLOTS(0)) return .{ .mt_slots = size };
    if (masked == EVIOCGKEY(0)) return .{ .key = size };
    if (masked == EVIOCGLED(0)) return .{ .led = size };
    if (masked == EVIOCGSND(0)) return .{ .snd = size };
    if (masked == EVIOCGSW(0)) return .{ .sw = size };
    if (masked == EVIOCGNAME(0)) return .{ .name = size };
    if (masked == EVIOCGPHYS(0)) return .{ .phys = size };
    if (masked == EVIOCGUNIQ(0)) return .{ .uniq = size };
    if (masked == EVIOCSFF & ~(@as(u32, 0x3fff) << 16)) return .set_ff;
    if (iocType(cmd) != 'E') return .invalid;
    const nr = iocNr(cmd);
    const ev_max: u8 = EV.MAX;
    const abs_max: u8 = ABS_MAX;
    if (iocDir(cmd) == IOC_READ) {
        if (nr & ~ev_max == 0x20) return .{ .bits = .{ .type = nr & ev_max, .size = size } };
        if (nr & ~abs_max == 0x40) return .{ .get_abs = .{ .axis = nr & abs_max, .size = size } };
    }
    if (iocDir(cmd) == IOC_WRITE) {
        if (nr & ~abs_max == 0xc0) return .{ .set_abs = .{ .axis = nr & abs_max, .size = size } };
    }
    return .invalid;
}

/// The bit map `EVIOCGBIT(type)` gives, and its length to Linux (whole
/// words of its type's highest code); null for a type it gives none of
/// (`EINVAL`).
pub fn bitsOf(caps: *const Caps, typ: u8) ?[]const u8 {
    return switch (typ) {
        0 => caps.ev.bytes(),
        EV.KEY => caps.key.bytes(),
        EV.REL => caps.rel.bytes(),
        EV.ABS => caps.abs.bytes(),
        EV.MSC => caps.msc.bytes(),
        EV.LED => caps.led.bytes(),
        EV.SND => caps.snd.bytes(),
        EV.FF => caps.ff.bytes(),
        EV.SW => caps.sw.bytes(),
        else => null,
    };
}

/// How much of a string a request gives a buffer of `size`: the string
/// and its NUL, cut at the buffer (without a NUL then), as Linux's
/// `str_to_user`.
pub fn stringLength(s: []const u8, size: u32) usize {
    return @min(s.len + 1, size);
}

// The device's directory in `/sys`.

/// The files of an input device's directory, and of its event device's.
pub const Attr = enum(u5) {
    name,
    phys,
    uniq,
    properties,
    modalias,
    uevent,
    event_dev,
    event_uevent,
    id_bustype,
    id_vendor,
    id_product,
    id_version,
    cap_ev,
    cap_key,
    cap_rel,
    cap_abs,
    cap_msc,
    cap_led,
    cap_snd,
    cap_ff,
    cap_sw,
};

/// What a text of the directory is made from.
pub const Info = struct {
    index: u32,
    name: []const u8,
    phys: []const u8,
    uniq: []const u8,
    id: Id,
    caps: *const Caps,
};

/// The device numbers of the event devices: Linux's `INPUT_MAJOR`, the
/// minors from 64 (`EVDEV_MINOR_BASE`), 32 of them (`EVDEV_MINORS`).
pub const MAJOR = 13;
pub const MINOR_BASE = 64;
pub const MAX_DEVICES = 32;

/// A text being written into memory of the caller's; what does not fit
/// is cut.
pub const Text = struct {
    buf: []u8,
    len: usize = 0,

    pub fn print(t: *Text, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(t.buf[t.len..], fmt, args) catch {
            t.len = t.buf.len;
            return;
        };
        t.len += s.len;
    }

    pub fn text(t: *const Text) []const u8 {
        return t.buf[0..t.len];
    }
};

/// Linux's `input_print_bitmap`: the words from the highest down, in
/// hexadecimal, a space between them, leading empty words left out; a
/// single 0 for an empty map.
pub fn printBits(t: *Text, words: []const u64) void {
    const at = t.len;
    var i = words.len;
    while (i > 0) {
        i -= 1;
        if (words[i] != 0 or t.len != at) t.print("{x}", .{words[i]});
        if (t.len != at and i > 0) t.print(" ", .{});
    }
    if (t.len == at) t.print("0", .{});
}

/// Linux's `input_print_modalias`: the IDs, then each kind's codes.
pub fn printModalias(t: *Text, info: Info) void {
    const c = info.caps;
    t.print("input:b{X:0>4}v{X:0>4}p{X:0>4}e{X:0>4}-", .{ info.id.bustype, info.id.vendor, info.id.product, info.id.version });
    printCodes(t, 'e', &c.ev.words, 0, EV.MAX);
    printCodes(t, 'k', &c.key.words, KEY_MUTE, KEY_MAX);
    printCodes(t, 'r', &c.rel.words, 0, REL_MAX);
    printCodes(t, 'a', &c.abs.words, 0, ABS_MAX);
    printCodes(t, 'm', &c.msc.words, 0, MSC_MAX);
    printCodes(t, 'l', &c.led.words, 0, LED_MAX);
    printCodes(t, 's', &c.snd.words, 0, SND_MAX);
    printCodes(t, 'f', &c.ff.words, 0, FF_MAX);
    printCodes(t, 'w', &c.sw.words, 0, SW_MAX);
}

/// The codes from `min` to below `max` that are set, each in upper-case
/// hexadecimal and a comma (`input_print_modalias_bits`).
fn printCodes(t: *Text, letter: u8, words: []const u64, min: u16, max: u16) void {
    t.print("{c}", .{letter});
    var i: usize = min;
    while (i < max) : (i += 1) {
        if (words[i / 64] & (@as(u64, 1) << @intCast(i % 64)) != 0) t.print("{X},", .{i});
    }
}

/// The text of `attr` of the device `info`.
pub fn attrText(t: *Text, attr: Attr, info: Info) void {
    const c = info.caps;
    switch (attr) {
        .name => t.print("{s}\n", .{info.name}),
        .phys => t.print("{s}\n", .{info.phys}),
        .uniq => t.print("{s}\n", .{info.uniq}),
        .properties => line(t, &c.prop.words),
        .modalias => {
            printModalias(t, info);
            t.print("\n", .{});
        },
        // What `input_dev_uevent` gives (the driver core's own lines are
        // for a device with a number, which this one is not).
        .uevent => {
            t.print("PRODUCT={x}/{x}/{x}/{x}\n", .{ info.id.bustype, info.id.vendor, info.id.product, info.id.version });
            t.print("NAME=\"{s}\"\n", .{info.name});
            if (info.phys.len != 0) t.print("PHYS=\"{s}\"\n", .{info.phys});
            if (info.uniq.len != 0) t.print("UNIQ=\"{s}\"\n", .{info.uniq});
            keyLine(t, "PROP", &c.prop.words);
            keyLine(t, "EV", &c.ev.words);
            if (c.ev.has(EV.KEY)) keyLine(t, "KEY", &c.key.words);
            if (c.ev.has(EV.REL)) keyLine(t, "REL", &c.rel.words);
            if (c.ev.has(EV.ABS)) keyLine(t, "ABS", &c.abs.words);
            if (c.ev.has(EV.MSC)) keyLine(t, "MSC", &c.msc.words);
            if (c.ev.has(EV.LED)) keyLine(t, "LED", &c.led.words);
            if (c.ev.has(EV.SND)) keyLine(t, "SND", &c.snd.words);
            if (c.ev.has(EV.FF)) keyLine(t, "FF", &c.ff.words);
            if (c.ev.has(EV.SW)) keyLine(t, "SW", &c.sw.words);
            t.print("MODALIAS=", .{});
            printModalias(t, info);
            t.print("\n", .{});
        },
        .event_dev => t.print("{d}:{d}\n", .{ MAJOR, MINOR_BASE + info.index }),
        .event_uevent => t.print("MAJOR={d}\nMINOR={d}\nDEVNAME=input/event{d}\n", .{ MAJOR, MINOR_BASE + info.index, info.index }),
        .id_bustype => t.print("{x:0>4}\n", .{info.id.bustype}),
        .id_vendor => t.print("{x:0>4}\n", .{info.id.vendor}),
        .id_product => t.print("{x:0>4}\n", .{info.id.product}),
        .id_version => t.print("{x:0>4}\n", .{info.id.version}),
        .cap_ev => line(t, &c.ev.words),
        .cap_key => line(t, &c.key.words),
        .cap_rel => line(t, &c.rel.words),
        .cap_abs => line(t, &c.abs.words),
        .cap_msc => line(t, &c.msc.words),
        .cap_led => line(t, &c.led.words),
        .cap_snd => line(t, &c.snd.words),
        .cap_ff => line(t, &c.ff.words),
        .cap_sw => line(t, &c.sw.words),
    }
}

fn line(t: *Text, words: []const u64) void {
    printBits(t, words);
    t.print("\n", .{});
}

fn keyLine(t: *Text, key: []const u8, words: []const u64) void {
    t.print("{s}=", .{key});
    printBits(t, words);
    t.print("\n", .{});
}

/// What a path below `/sys` is, of the input devices': their
/// directories in `/sys/devices/virtual/input`, the links to them in
/// `/sys/class/input` and `/sys/dev/char`.
pub const SysNode = union(enum) {
    directory,
    file: struct { attr: Attr, index: u8 },
    /// The link's target, in the caller's buffer.
    link: []const u8,
};

const DEVICES = "/sys/devices/virtual/input";
const CLASS = "/sys/class/input";
const DEV_CHAR = "/sys/dev/char";

/// The files of a device's directory, of `id`, of `capabilities` and of
/// its event device's, by name, in a listing's order.
const top_files = [_]struct { []const u8, Attr }{
    .{ "modalias", .modalias },
    .{ "name", .name },
    .{ "phys", .phys },
    .{ "properties", .properties },
    .{ "uevent", .uevent },
    .{ "uniq", .uniq },
};
const id_files = [_]struct { []const u8, Attr }{
    .{ "bustype", .id_bustype },
    .{ "product", .id_product },
    .{ "vendor", .id_vendor },
    .{ "version", .id_version },
};
const cap_files = [_]struct { []const u8, Attr }{
    .{ "abs", .cap_abs },
    .{ "ev", .cap_ev },
    .{ "ff", .cap_ff },
    .{ "key", .cap_key },
    .{ "led", .cap_led },
    .{ "msc", .cap_msc },
    .{ "rel", .cap_rel },
    .{ "snd", .cap_snd },
    .{ "sw", .cap_sw },
};
const event_files = [_]struct { []const u8, Attr }{
    .{ "dev", .event_dev },
    .{ "uevent", .event_uevent },
};

/// The number after `prefix` in `name` ("input3": 3), below `count`.
fn indexIn(name: []const u8, prefix: []const u8, count: usize) ?u8 {
    if (!begins(name, prefix)) return null;
    const digits = name[prefix.len..];
    if (digits.len == 0 or (digits.len > 1 and digits[0] == '0')) return null;
    const n = std.fmt.parseInt(u8, digits, 10) catch return null;
    return if (n < count) n else null;
}

/// Whether `name` is the event device of the device `index`.
fn isEvent(name: []const u8, index: u8, count: usize) bool {
    return if (indexIn(name, "event", count)) |i| i == index else false;
}

fn findIn(table: anytype, name: []const u8) ?Attr {
    for (table) |e| if (same(e[0], name)) return e[1];
    return null;
}

/// What `path` (absolute, normalized) is, with `count` devices: null if
/// it is not below the input devices' directories (the caller looks
/// elsewhere), `error.NotFound` if it is and names nothing. A link's
/// target is written into `buf`.
///
/// (Each of the three directories in a function of its own, and a
/// device's node made after its names were looked at: this is asked for
/// every entry of a listing of `/sys`, deep under a walk.)
pub fn sysFind(path: []const u8, count: usize, buf: []u8) error{NotFound}!?SysNode {
    if (begins(path, CLASS ++ "/")) return sysClass(path[CLASS.len + 1 ..], count, buf);
    if (begins(path, DEV_CHAR ++ "/")) return sysDevChar(path[DEV_CHAR.len + 1 ..], count, buf);
    if (!begins(path, DEVICES ++ "/")) return null;
    return sysDevice(path[DEVICES.len + 1 ..], count, buf);
}

fn sysClass(name: []const u8, count: usize, buf: []u8) error{NotFound}!?SysNode {
    if (indexIn(name, "input", count)) |i| return .{ .link = try fmtLink(buf, "../../devices/virtual/input/input{d}", .{i}) };
    if (indexIn(name, "event", count)) |i| return .{ .link = try fmtLink(buf, "../../devices/virtual/input/input{d}/event{d}", .{ i, i }) };
    return error.NotFound;
}

fn sysDevChar(name: []const u8, count: usize, buf: []u8) error{NotFound}!?SysNode {
    const colon = std.mem.indexOfScalar(u8, name, ':') orelse return error.NotFound;
    if (!same(name[0..colon], "13")) return error.NotFound;
    const minor = std.fmt.parseInt(u32, name[colon + 1 ..], 10) catch return error.NotFound;
    if (minor < MINOR_BASE or minor - MINOR_BASE >= count) return error.NotFound;
    const i = minor - MINOR_BASE;
    return .{ .link = try fmtLink(buf, "../../devices/virtual/input/input{d}/event{d}", .{ i, i }) };
}

/// `sysFind` of what is below the devices' directory, `rest`.
fn sysDevice(rest: []const u8, count: usize, buf: []u8) error{NotFound}!?SysNode {
    var parts = std.mem.splitScalar(u8, rest, '/');
    const index = indexIn(parts.first(), "input", count) orelse return error.NotFound;
    const second = parts.next() orelse return .directory;
    const third = parts.next();
    if (parts.next() != null) return error.NotFound;
    const event = isEvent(second, index, count);
    return sysDeviceNode(second, third, index, event, buf);
}

/// For `sysDevice`: the node `second` (and `third` in it) of the device
/// `index`; `event`: `second` is the device's event device.
fn sysDeviceNode(second: []const u8, third: ?[]const u8, index: u8, event: bool, buf: []u8) error{NotFound}!?SysNode {
    if (third) |leaf| {
        if (same(second, "id")) return .{ .file = .{ .attr = findIn(id_files, leaf) orelse return error.NotFound, .index = index } };
        if (same(second, "capabilities")) return .{ .file = .{ .attr = findIn(cap_files, leaf) orelse return error.NotFound, .index = index } };
        if (event) {
            if (findIn(event_files, leaf)) |a| return .{ .file = .{ .attr = a, .index = index } };
            if (same(leaf, "device")) return .{ .link = try fmtLink(buf, "../../input{d}", .{index}) };
            if (same(leaf, "subsystem")) return .{ .link = try fmtLink(buf, "../../../../../class/input", .{}) };
        }
        return error.NotFound;
    }
    if (same(second, "id") or same(second, "capabilities")) return .directory;
    if (event) return .directory;
    if (same(second, "subsystem")) return .{ .link = try fmtLink(buf, "../../../../class/input", .{}) };
    if (findIn(top_files, second)) |a| return .{ .file = .{ .attr = a, .index = index } };
    return error.NotFound;
}

fn fmtLink(buf: []u8, comptime fmt: []const u8, args: anytype) error{NotFound}![]const u8 {
    return std.fmt.bufPrint(buf, fmt, args) catch error.NotFound;
}

/// An entry of a listing of an input directory.
pub const SysEntry = struct {
    name: []const u8,
    kind: enum { directory, file, link },
};

/// The entry at `at.*` of the directory `dir`, with `at` moved past it;
/// null after the last, and for a directory that is not the input
/// devices' (`/sys/class/input`, `/sys/dev/char`,
/// `/sys/devices/virtual/input` and what is below it). The name is
/// written into `name_buf`.
pub fn sysNext(dir: []const u8, at: *u64, count: usize, name_buf: []u8) ?SysEntry {
    var out: ?SysEntry = null;
    if (sysNextFlat(dir, at, count, name_buf, &out)) return out;
    return sysNextDevice(dir, at, count, name_buf);
}

/// For `sysNext`: the next entry of one of the three directories that
/// have one entry or two a device, into `out` (null after the last).
/// False if `dir` is none of them. (In parts, each with one name to
/// write: a listing of `/sys` is under a walk, and the text is written
/// deep below this.)
fn sysNextFlat(dir: []const u8, at: *u64, count: usize, name_buf: []u8, out: *?SysEntry) bool {
    if (same(dir, CLASS)) {
        if (at.* >= 2 * count) return true;
        defer at.* += 1;
        out.* = classEntry(at.*, name_buf);
        return true;
    }
    if (same(dir, DEV_CHAR)) {
        if (at.* >= count) return true;
        defer at.* += 1;
        out.* = numbered(name_buf, "{d}:{d}", .{ MAJOR, MINOR_BASE + at.* }, .link);
        return true;
    }
    if (same(dir, DEVICES)) {
        if (at.* >= count) return true;
        defer at.* += 1;
        out.* = numbered(name_buf, "input{d}", .{at.*}, .directory);
        return true;
    }
    return false;
}

/// The entry at `at` of `/sys/class/input`: a device's `eventN`, then
/// its `inputN`.
fn classEntry(at: u64, name_buf: []u8) ?SysEntry {
    const i = at / 2;
    return if (at % 2 == 0) numbered(name_buf, "event{d}", .{i}, .link) else numbered(name_buf, "input{d}", .{i}, .link);
}

/// An entry whose name is `fmt` of `args`, written into `buf`; null if
/// it does not fit.
fn numbered(buf: []u8, comptime fmt: []const u8, args: anytype, kind: @FieldType(SysEntry, "kind")) ?SysEntry {
    return .{ .name = std.fmt.bufPrint(buf, fmt, args) catch return null, .kind = kind };
}

/// For `sysNext`: the next entry of a device's directory below
/// `/sys/devices/virtual/input`, or of one in it.
fn sysNextDevice(dir: []const u8, at: *u64, count: usize, name_buf: []u8) ?SysEntry {
    if (!begins(dir, DEVICES ++ "/")) return null;
    var parts = std.mem.splitScalar(u8, dir[DEVICES.len + 1 ..], '/');
    const index = indexIn(parts.first(), "input", count) orelse return null;
    const second = parts.next();
    if (parts.next() != null) return null;
    const pos = at.*;
    at.* += 1;
    if (second) |sub| {
        const table: []const struct { []const u8, Attr } = if (same(sub, "id"))
            &id_files
        else if (same(sub, "capabilities"))
            &cap_files
        else if (isEvent(sub, index, count)) {
            if (pos < event_files.len) return copyName(name_buf, event_files[@intCast(pos)][0], .file);
            if (pos == event_files.len) return copyName(name_buf, "device", .link);
            if (pos == event_files.len + 1) return copyName(name_buf, "subsystem", .link);
            return null;
        } else return null;
        if (pos >= table.len) return null;
        return copyName(name_buf, table[@intCast(pos)][0], .file);
    }
    // The device's directory: its files, `capabilities`, `id`, its event
    // device and `subsystem`.
    if (pos < top_files.len) return copyName(name_buf, top_files[@intCast(pos)][0], .file);
    return switch (pos - top_files.len) {
        0 => copyName(name_buf, "capabilities", .directory),
        1 => copyName(name_buf, "id", .directory),
        2 => numbered(name_buf, "event{d}", .{index}, .directory),
        3 => copyName(name_buf, "subsystem", .link),
        else => null,
    };
}

fn copyName(buf: []u8, name: []const u8, kind: @FieldType(SysEntry, "kind")) ?SysEntry {
    if (name.len > buf.len) return null;
    @memcpy(buf[0..name.len], name);
    return .{ .name = buf[0..name.len], .kind = kind };
}

/// A file's argument in `/sys` (`procfs.SysEntry.arg`, eight bits): the
/// device's index in the low five, the attribute's place among the eight
/// of its group in the high three; the group (`attr / 8`) chooses the
/// file kind.
pub fn argOf(attr: Attr, index: u8) struct { group: u2, arg: u8 } {
    const a: u8 = @backingInt(attr);
    return .{ .group = @intCast(a / 8), .arg = (a % 8) << 5 | (index & 31) };
}

/// What `argOf` made, back.
pub fn attrOf(group: u2, arg: u8) ?struct { attr: Attr, index: u8 } {
    const a: u8 = @as(u8, group) * 8 + (arg >> 5);
    const attr = std.enums.fromInt(Attr, @as(u5, @truncate(a))) orelse return null;
    if (a > 31) return null;
    return .{ .attr = attr, .index = arg & 31 };
}

/// Whether `a` and `b` are the same bytes. A loop of its own, not
/// `std.mem.eql`: these names are compared at the bottom of the deepest
/// path the kernel has (a directory of `/sys` opened: the walk, the
/// listing, each entry asked what it is), and a Debug build's
/// `std.mem.eql` takes over a kilobyte of stack there.
fn same(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}

/// Whether `text` begins with `prefix` (`same`).
fn begins(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and same(text[0..prefix.len], prefix);
}
