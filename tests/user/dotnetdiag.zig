//! `/test/dotnetdiag`: the .NET runtime's diagnostics port, spoken to as
//! `dotnet-counters` and `dotnet-trace` do: a real server at the other
//! end of a Unix-domain socket.
//!
//! The runtime makes a socket `$TMPDIR/dotnet-diagnostic-<pid>-<key>-socket`
//! when it starts, and a thread of it waits there for commands. Started
//! with `DOTNET_DefaultDiagnosticPortSuspend=1` it does not run the
//! program until a client tells it to. This program starts the fixture
//! given as its argument that way, finds the socket, and
//!
//! - asks for the process's information (command set 4, command 0): the
//!   answer is "OK" and begins with the process's ID;
//! - tells the runtime to go on (command set 4, command 1): "OK";
//!
//! each on a connection of its own, as the tools do. Then the program
//! runs, and its exit status is what it would have been.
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

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

/// The header of every message, both ways: a magic, the message's whole
/// length, a command set and a command, and two bytes kept for later.
const MAGIC = "DOTNET_IPC_V1\x00";
const HEADER = MAGIC.len + 6;
const SET_PROCESS = 4;
const SET_SERVER = 0xFF;
const PROCESS_INFO = 0;
const RESUME = 1;
const OK = 0;

var child_pid: u64 = 0;

fn sleepMs(ms: u64) void {
    const ts: abi.TimeSpec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast(ms % 1000 * 1_000_000) };
    _ = lib.syscall(Sys.nanosleep, @intFromPtr(&ts), 0, 0);
}

/// The path of the child's diagnostics socket into `out`, once it is
/// there; null if it does not come within a minute, or the child ends.
fn findSocket(out: *[108]u8) ?usize {
    var prefix_buf: [48]u8 = undefined;
    const prefix = std.fmt.bufPrint(&prefix_buf, "dotnet-diagnostic-{d}-", .{child_pid}) catch return null;
    var waited: u64 = 0;
    while (waited < 60_000) : (waited += 20) {
        const dir = lib.syscall(Sys.open, @intFromPtr("/tmp"), abi.O.RDONLY | abi.O.DIRECTORY, 0);
        if (lib.isError(dir)) return null;
        defer _ = lib.close(dir);
        var entries: [2048]u8 align(8) = undefined;
        while (true) {
            const n = lib.syscall(Sys.getdents64, dir, @intFromPtr(&entries), entries.len);
            if (lib.isError(n) or n == 0) break;
            var at: usize = 0;
            while (at + 19 < n) {
                const reclen = std.mem.readInt(u16, entries[at + 16 ..][0..2], .little);
                if (reclen < 20 or at + reclen > n) break;
                const name = std.mem.sliceTo(entries[at + 19 .. at + reclen], 0);
                if (std.mem.startsWith(u8, name, prefix) and std.mem.endsWith(u8, name, "-socket")) {
                    const path = std.fmt.bufPrint(out, "/tmp/{s}", .{name}) catch return null;
                    return path.len;
                }
                at += reclen;
            }
        }
        // (Gone already: it did not wait for us.)
        var status: i32 = 0;
        if (lib.syscall6(Sys.wait4, child_pid, @intFromPtr(&status), 1, 0, 0, 0) == child_pid) return null; // WNOHANG
        sleepMs(20);
    }
    return null;
}

/// One command to the runtime at `path`, on a connection of its own: its
/// answer's payload into `payload`, and how long that is; null if the
/// answer is not "OK" or anything else goes wrong (`check` says where).
fn command(path: []const u8, id: u8, payload: []u8, check: u64) usize {
    const s = lib.syscall(Sys.socket, abi.AF.UNIX, abi.SOCK.STREAM, 0);
    expect(!lib.isError(s), check);
    var addr: abi.SockaddrUn = .{};
    @memcpy(addr.path[0..path.len], path);
    expect(lib.syscall(Sys.connect, s, @intFromPtr(&addr), 2 + path.len + 1) == 0, check + 1);
    var request: [HEADER]u8 = undefined;
    @memcpy(request[0..MAGIC.len], MAGIC);
    std.mem.writeInt(u16, request[MAGIC.len..][0..2], HEADER, .little);
    request[MAGIC.len + 2] = SET_PROCESS;
    request[MAGIC.len + 3] = id;
    request[MAGIC.len + 4] = 0;
    request[MAGIC.len + 5] = 0;
    expect(lib.syscall(Sys.write, s, @intFromPtr(&request), HEADER) == HEADER, check + 2);
    // The answer's header, then as much payload as it says.
    var answer: [HEADER]u8 = undefined;
    var have: usize = 0;
    while (have < HEADER) {
        const n = lib.read(s, answer[have..]);
        expect(!lib.isError(n) and n != 0, check + 3);
        have += n;
    }
    expect(std.mem.eql(u8, answer[0..MAGIC.len], MAGIC), check + 4);
    const size: usize = std.mem.readInt(u16, answer[MAGIC.len..][0..2], .little);
    expect(answer[MAGIC.len + 2] == SET_SERVER and answer[MAGIC.len + 3] == OK and size >= HEADER, check + 5);
    const want = @min(size - HEADER, payload.len);
    have = 0;
    while (have < want) {
        const n = lib.read(s, payload[have..want]);
        expect(!lib.isError(n) and n != 0, check + 6);
        have += n;
    }
    expect(lib.close(s) == 0, check + 7);
    return have;
}

pub fn main() noreturn {
    const argv = lib.argv();
    expect(argv.len == 2, 1);
    const program: [*:0]const u8 = argv[1];

    child_pid = lib.syscall(Sys.fork, 0, 0, 0);
    expect(!lib.isError(child_pid), 2);
    if (child_pid == 0) {
        const child_argv = [_:null]?[*:0]const u8{ program, "resumed" };
        const child_env = [_:null]?[*:0]const u8{ "TMPDIR=/tmp", "HOME=/tmp", "DOTNET_DefaultDiagnosticPortSuspend=1", "GREETING=hi dotnet diagnostics" };
        _ = lib.syscall(Sys.execve, @intFromPtr(program), @intFromPtr(&child_argv), @intFromPtr(&child_env));
        lib.exit(127);
    }

    var path_buf: [108]u8 = undefined;
    const path_len = findSocket(&path_buf) orelse {
        _ = lib.syscall(Sys.kill, child_pid, 9, 0);
        lib.exit(3);
    };
    const path = path_buf[0..path_len];

    // It waits for a client: it has not run the program, and has not ended.
    sleepMs(200);
    var status: i32 = 0;
    expect(lib.syscall6(Sys.wait4, child_pid, @intFromPtr(&status), 1, 0, 0, 0) == 0, 4);

    // Who are you? The answer begins with the process's ID.
    var info: [512]u8 = undefined;
    const got = command(path, PROCESS_INFO, &info, 10);
    expect(got >= 8 and std.mem.readInt(u64, info[0..8], .little) == child_pid, 20);

    // Go on. Then the program runs, and ends as it would have: the
    // fixture's exit status is the number of its arguments.
    _ = command(path, RESUME, &info, 30);
    expect(lib.syscall6(Sys.wait4, child_pid, @intFromPtr(&status), 0, 0, 0, 0) == child_pid, 40);
    expect(status & 0x7f == 0 and (status >> 8) & 0xff == 1, 41);
    lib.exit(0);
}
