//! `/test/dns`: a name server for the tests, on the loopback address
//! (UDP port 53), so that looking a name up needs nothing outside the
//! machine. The kernel's test names 127.0.0.1 as the name server and runs
//! programs that call `getaddrinfo` beside it.
//!
//! It knows two names: `myos.test` is 10.1.2.3 and `loop.test` is
//! 127.0.0.1 (A records); asked for their IPv6 addresses it says there is
//! none (no error, no answer); every other name does not exist (NXDOMAIN). A question it cannot read
//! gets no answer.
//!
//! It ends, with 0, when no question has come for a while after the
//! first; with 1 if none came at all in ten seconds; with 2 if it could
//! not start.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;

/// The names it knows, as a question spells them, and their addresses:
/// one that is nowhere, and one that is this machine (so that a program
/// given the name can go on and reach something).
const Known = struct { name: []const u8, address: [4]u8 };
const KNOWN = [_]Known{
    .{ .name = "\x04myos\x04test\x00", .address = .{ 10, 1, 2, 3 } },
    .{ .name = "\x04loop\x04test\x00", .address = .{ 127, 0, 0, 1 } },
};
const TYPE_A = 1;
const TYPE_AAAA = 28;

/// The answer to the question in `q` into `out`; its length, or null if
/// `q` is no question this can read.
fn answer(q: []const u8, out: []u8) ?usize {
    // A header (12 bytes), one question: a name, a type and a class.
    if (q.len < 12 + 1 + 4 or q[2] & 0x80 != 0) return null; // (an answer is no question)
    if (std.mem.readInt(u16, q[4..6], .big) != 1) return null;
    var at: usize = 12;
    while (at < q.len and q[at] != 0) {
        if (q[at] & 0xC0 != 0) return null; // no pointers in a question
        at += 1 + @as(usize, q[at]);
    }
    if (at + 5 > q.len) return null;
    const name = q[12 .. at + 1];
    const qtype = std.mem.readInt(u16, q[at + 1 ..][0..2], .big);
    const question_end = at + 5;
    if (question_end + 16 > out.len) return null;

    var lowered: [64]u8 = undefined;
    var address: ?[4]u8 = null;
    if (name.len <= lowered.len) {
        const lower = std.ascii.lowerString(&lowered, name);
        for (KNOWN) |k| {
            if (std.mem.eql(u8, lower, k.name)) address = k.address;
        }
    }
    const known = address != null;
    @memcpy(out[0..question_end], q[0..question_end]);
    out[2] = 0x84 | (q[2] & 0x01); // an answer, with authority; "recursion desired" as it was asked
    out[3] = if (known) 0x80 else 0x83; // recursion available; NXDOMAIN for what is not known
    @memset(out[6..12], 0); // no answers, authorities or extras, unless:
    var len = question_end;
    if (known and qtype == TYPE_A) {
        out[7] = 1;
        const record = [_]u8{ 0xC0, 12, 0, TYPE_A, 0, 1, 0, 0, 0, 60, 0, 4 } ++ address.?; // the name again (a pointer), IN, 60 s
        @memcpy(out[len..][0..record.len], &record);
        len += record.len;
    }
    return len;
}

pub fn main() noreturn {
    const fd = lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.DGRAM, 0);
    if (lib.isError(fd)) lib.exit(2);
    var addr: abi.SockaddrIn = .{ .addr = .{ 127, 0, 0, 1 } };
    std.mem.writeInt(u16, &addr.port, 53, .big);
    if (lib.syscall(Sys.bind, fd, @intFromPtr(&addr), @sizeOf(abi.SockaddrIn)) != 0) lib.exit(2);

    var served: usize = 0;
    var question: [512]u8 = undefined;
    var reply: [512]u8 = undefined;
    while (true) {
        var polled: abi.PollFd = .{ .fd = @intCast(fd), .events = abi.POLL.IN, .revents = 0 };
        const ready = lib.syscall(Sys.poll, @intFromPtr(&polled), 1, if (served == 0) 10_000 else 1500);
        if (lib.isError(ready)) continue;
        if (ready == 0) lib.exit(if (served == 0) 1 else 0);
        var from: abi.SockaddrIn = .{};
        var from_len: u32 = @sizeOf(abi.SockaddrIn);
        const n = lib.syscall6(Sys.recvfrom, fd, @intFromPtr(&question), question.len, 0, @intFromPtr(&from), @intFromPtr(&from_len));
        if (lib.isError(n)) continue;
        served += 1;
        const len = answer(question[0..n], &reply) orelse continue;
        _ = lib.syscall6(Sys.sendto, fd, @intFromPtr(&reply), len, 0, @intFromPtr(&from), from_len);
    }
}
