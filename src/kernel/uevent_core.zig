//! Device events (`uevent`s) as Linux's kernel sends them on
//! `NETLINK_KOBJECT_UEVENT`: the message's form, and what a write to a
//! device's `uevent` file in `/sys` asks for (Linux's
//! `kobject_synth_uevent`: `udevadm trigger` writes `add` or `change`
//! there to have every device told again).
//!
//! A message is `ACTION@DEVPATH`, then `KEY=VALUE` strings, each ended
//! by a NUL: `ACTION`, `DEVPATH` and `SUBSYSTEM` first, then those a
//! write asked for (`SYNTH_UUID`, `SYNTH_ARG_<key>`), then the device's
//! own (its `uevent` file's lines: `MAJOR`, `MINOR`, `DEVNAME`, an input
//! device's `PRODUCT`, `NAME`, `EV`...), then `SEQNUM` last; at most
//! 2048 bytes and 64 strings (`UEVENT_BUFFER_SIZE`, `UEVENT_NUM_ENVP`),
//! as on Linux.
//!
//! No kernel dependencies: host-tested (`tests/host/uevent_test.zig`).

const std = @import("std");

/// Linux's `UEVENT_BUFFER_SIZE` and `UEVENT_NUM_ENVP`.
pub const BUFFER_SIZE = 2048;
pub const VARS_MAX = 64;

/// What happened to a device (`enum kobject_action`), by Linux's names.
pub const Action = enum {
    add,
    remove,
    change,
    move,
    online,
    offline,
    bind,
    unbind,

    pub fn name(a: Action) []const u8 {
        return @tagName(a);
    }
};

/// What a write to a `uevent` file asks for: the action, and the
/// strings it adds to the message (`SYNTH_UUID=...`, `SYNTH_ARG_...`),
/// each ended by a NUL, in `vars`.
pub const Synth = struct {
    action: Action,
    buf: [BUFFER_SIZE]u8 = undefined,
    len: usize = 0,

    pub fn vars(s: *const Synth) []const u8 {
        return s.buf[0..s.len];
    }

    fn add(s: *Synth, comptime fmt: []const u8, args: anytype) error{Invalid}!void {
        const out = std.fmt.bufPrint(s.buf[s.len..], fmt ++ "\x00", args) catch return error.Invalid;
        s.len += out.len;
    }
};

/// `text` written to a `uevent` file, read as Linux reads it: an action
/// (`add`, `change`, `remove`...), alone or followed by a space, a UUID
/// and `KEY=VALUE` pairs (letters and digits only), a space between
/// each; a trailing newline or NUL left out. Alone, the event has
/// `SYNTH_UUID=0`. `error.Invalid` (`EINVAL`) for anything else.
pub fn parseWrite(text: []const u8, out: *Synth) error{Invalid}!void {
    var buf = text;
    if (buf.len != 0 and (buf[buf.len - 1] == '\n' or buf[buf.len - 1] == 0)) buf = buf[0 .. buf.len - 1];
    if (buf.len == 0) return error.Invalid;
    const space = std.mem.indexOfScalar(u8, buf, ' ');
    const word = buf[0 .. space orelse buf.len];
    const action = std.meta.stringToEnum(Action, word) orelse return error.Invalid;
    out.* = .{ .action = action };
    const args = if (space) |s| text[s + 1 ..] else {
        try out.add("SYNTH_UUID=0", .{});
        return;
    };
    try parseArgs(args, out);
}

/// The UUID and the pairs after the action (Linux's
/// `kobject_action_args`).
fn parseArgs(text: []const u8, out: *Synth) error{Invalid}!void {
    var buf = text;
    if (buf.len != 0 and (buf[buf.len - 1] == '\n' or buf[buf.len - 1] == 0)) buf = buf[0 .. buf.len - 1];
    const UUID_LEN = 36;
    if (buf.len < UUID_LEN or !uuidValid(buf[0..UUID_LEN])) return error.Invalid;
    try out.add("SYNTH_UUID={s}", .{buf[0..UUID_LEN]});
    var at: usize = UUID_LEN;
    while (at < buf.len) {
        if (buf[at] != ' ') return error.Invalid;
        at += 1;
        const key_end = wordEnd(buf, at, '=') orelse return error.Invalid;
        if (key_end >= buf.len) return error.Invalid; // no `=`
        const value_at = key_end + 1;
        if (value_at >= buf.len) return error.Invalid; // nothing after it
        const value_end = wordEnd(buf, value_at, ' ') orelse return error.Invalid;
        try out.add("SYNTH_ARG_{s}={s}", .{ buf[at..key_end], buf[value_at..value_end] });
        at = value_end;
    }
}

/// Where the word at `at` ends: at `delim` or the text's end; null if
/// it is empty or has anything but letters and digits.
fn wordEnd(buf: []const u8, at: usize, delim: u8) ?usize {
    var i = at;
    while (i < buf.len and buf[i] != delim) : (i += 1) {
        if (!std.ascii.isAlphanumeric(buf[i])) return null;
    }
    return if (i == at) null else i;
}

/// Linux's `uuid_is_valid`: 8-4-4-4-12 hexadecimal digits.
fn uuidValid(s: []const u8) bool {
    if (s.len != 36) return false;
    for (s, 0..) |c, i| {
        if (i == 8 or i == 13 or i == 18 or i == 23) {
            if (c != '-') return false;
        } else if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

/// What a message is made from.
pub const Event = struct {
    action: Action,
    /// The device's directory below `/sys` (`/devices/...`).
    devpath: []const u8,
    subsystem: []const u8,
    /// Strings ended by NULs (`Synth.vars`), or none.
    synth: []const u8 = "",
    /// The device's `uevent` file: `KEY=VALUE` lines.
    device: []const u8 = "",
    seqnum: u64,
};

/// The message of `e`, in `buf` (`BUFFER_SIZE` is enough for any that
/// may be sent); `error.NoRoom` past Linux's limits (`ENOMEM` there).
pub fn build(buf: []u8, e: Event) error{NoRoom}![]u8 {
    var w: Writer = .{ .buf = buf[0..@min(buf.len, BUFFER_SIZE)] };
    try w.raw("{s}@{s}", .{ e.action.name(), e.devpath });
    try w.vari("ACTION={s}", .{e.action.name()});
    try w.vari("DEVPATH={s}", .{e.devpath});
    try w.vari("SUBSYSTEM={s}", .{e.subsystem});
    var synth = std.mem.splitScalar(u8, e.synth, 0);
    while (synth.next()) |v| if (v.len != 0) try w.vari("{s}", .{v});
    var lines = std.mem.splitScalar(u8, e.device, '\n');
    while (lines.next()) |l| if (l.len != 0) try w.vari("{s}", .{l});
    try w.vari("SEQNUM={d}", .{e.seqnum});
    return buf[0..w.len];
}

const Writer = struct {
    buf: []u8,
    len: usize = 0,
    vars: usize = 0,

    fn raw(w: *Writer, comptime fmt: []const u8, args: anytype) error{NoRoom}!void {
        const out = std.fmt.bufPrint(w.buf[w.len..], fmt ++ "\x00", args) catch return error.NoRoom;
        w.len += out.len;
    }

    fn vari(w: *Writer, comptime fmt: []const u8, args: anytype) error{NoRoom}!void {
        if (w.vars == VARS_MAX) return error.NoRoom;
        w.vars += 1;
        try w.raw(fmt, args);
    }
};
