//! The other end of the kernel's network tests, on the host
//! (`scripts/test-qemu.sh` starts it for every boot of the test suite).
//!
//! All on the loopback interface, which QEMU's user networking reaches as
//! 10.0.2.2 from the guest:
//!
//! - A TCP echo server on a port of its own choosing: every byte that
//!   comes goes back.
//! - The same for UDP, on the same port number: every datagram goes back
//!   to where it came from.
//! - A caller: it connects to the port QEMU forwards into the guest,
//!   sends a line and expects the kernel's answer. It starts when the echo
//!   server has had its first connection, which the kernel makes with its
//!   listener already there: before that, each try would be a frame for a
//!   kernel that is running other tests (ones that time things).
//! - A web client: when a connection to the echo server begins with the
//!   line "http-ready <kind>", a server in the guest says it listens on
//!   the forwarded port: a page of its is fetched, then "/quit".
//! - A source: a connection to the echo server that begins with the line
//!   "source" is sent 64 KiB for every byte that comes after it (the
//!   stream's byte i is `pattern(i)`), for a flood from the host and the
//!   benchmark of receiving (`tools/bench`).
//! - A flood of datagrams: a datagram "flood N SIZE" to the UDP echo port
//!   is answered with N datagrams of SIZE bytes (each starting with its
//!   number, 4 bytes little-endian), as fast as the host's loopback takes
//!   them.
//! - The cable: a connection that begins with the line "link-cycle MS"
//!   has the guest's network card's link taken down for MS milliseconds
//!   and brought up again, through QEMU's monitor (QMP, on a port of its
//!   own that QEMU listens on); then it is echoed as any other.
//!
//! Usage: net-peer <ports-file> <log-file>
//!
//! Writes "<echo port> <forwarded port> <monitor port>" to the ports file
//! once the echo server listens, and what happened to the log file, a
//! line each, which the test script reads: "echo: N bytes" for each
//! connection echoed, "udp echo: datagram N, M bytes", "caller: ok",
//! "http: ok <kind>: <page>", "source: N bytes", "udp flood: N
//! datagrams", "link: down for MS ms, up again". Runs until it is killed.
//!
//! `net-peer --serve <dir> <port-file> <log-file>` is a web server of the
//! files of one directory instead, as Debian's archive answers (`serve`),
//! on a port of its choosing written to the port file.
//!
//! Linux only, with the system calls themselves: it is a test tool for a
//! Linux host, and needs nothing of a network library.

const std = @import("std");
const linux = std.os.linux;
const served = @import("served.zig");

const PING = "ping from the host\n";
const PONG = "pong from MyOS\n";
const LOOPBACK: u32 = 0x7F00_0001;

var log_fd: i32 = -1;
/// The echo server has had a connection, from start to end.
var echoed = std.atomic.Value(bool).init(false);
/// The kinds of servers that said they are ready go through here to the
/// web client, a byte each ('g' for Go, 'a' for ASP.NET Core).
var ready_pipe: [2]i32 = .{ -1, -1 };
var forwarded_port: u16 = 0;
/// Where QEMU's monitor listens (QMP).
var monitor_port: u16 = 0;

/// The value of a system call, or null if it failed.
fn ok(rc: usize) ?usize {
    return if (@as(isize, @bitCast(rc)) < 0 and @as(isize, @bitCast(rc)) > -4096) null else rc;
}

/// One line to the log: a single write to a file opened for appending, so
/// lines of several threads do not mix.
fn log(comptime fmt: []const u8, args: anytype) void {
    var buf: [2048]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch return;
    _ = linux.write(log_fd, line.ptr, line.len);
}

fn sleepMs(ms: u64) void {
    const ts: linux.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast(ms % 1000 * 1_000_000) };
    _ = linux.nanosleep(&ts, null);
}

fn address(port: u16) linux.sockaddr.in {
    return .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, LOOPBACK) };
}

/// A socket of `kind` bound to `port` of the loopback address (0: a port
/// the host chooses); the socket and the port it got.
fn bound(kind: u32, port: u16) ?struct { fd: i32, port: u16 } {
    const fd: i32 = @intCast(ok(linux.socket(linux.AF.INET, kind, 0)) orelse return null);
    const one: u32 = 1;
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&one), 4);
    var a = address(port);
    if (ok(linux.bind(fd, @ptrCast(&a), @sizeOf(linux.sockaddr.in))) == null) {
        _ = linux.close(fd);
        return null;
    }
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    _ = linux.getsockname(fd, @ptrCast(&a), &len);
    return .{ .fd = fd, .port = std.mem.bigToNative(u16, a.port) };
}

/// A connection to `port` of the loopback address, which gives up a read
/// after `seconds`.
fn connectTo(port: u16, seconds: i64) ?i32 {
    const fd: i32 = @intCast(ok(linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0)) orelse return null);
    const timeout: linux.timeval = .{ .sec = seconds, .usec = 0 };
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.RCVTIMEO, std.mem.asBytes(&timeout), @sizeOf(linux.timeval));
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.SNDTIMEO, std.mem.asBytes(&timeout), @sizeOf(linux.timeval));
    const a = address(port);
    if (ok(linux.connect(fd, @ptrCast(&a), @sizeOf(linux.sockaddr.in))) == null) {
        _ = linux.close(fd);
        return null;
    }
    return fd;
}

fn writeAll(fd: i32, data: []const u8) bool {
    var done: usize = 0;
    while (done < data.len) {
        const n = ok(linux.write(fd, data.ptr + done, data.len - done)) orelse return false;
        if (n == 0) return false;
        done += n;
    }
    return true;
}

/// Read until `buf` is full or the other end closes (or is silent for
/// the socket's timeout); how much.
fn readAll(fd: i32, buf: []u8) usize {
    var have: usize = 0;
    while (have < buf.len) {
        const n = ok(linux.read(fd, buf.ptr + have, buf.len - have)) orelse break;
        if (n == 0) break;
        have += n;
    }
    return have;
}

/// One connection to the echo server: everything back, until its end.
fn echo(fd: i32) void {
    var buf: [65536]u8 = undefined;
    var total: usize = 0;
    var failed = false;
    var first = true;
    while (true) {
        const n = ok(linux.read(fd, &buf, buf.len)) orelse {
            failed = true;
            break;
        };
        if (n == 0) break;
        var rest = buf[0..n];
        if (first) {
            first = false;
            // A server in the guest says it is ready, and of which kind.
            const prefix = "http-ready ";
            if (std.mem.startsWith(u8, rest, prefix)) {
                const kind: u8 = if (n > prefix.len) buf[prefix.len] else '?';
                _ = linux.write(ready_pipe[1], @ptrCast(&kind), 1);
            }
            if (std.mem.startsWith(u8, rest, "source\n")) return source(fd, n - "source\n".len);
            // The cable out for a while; then an echo as any other (the
            // command itself is not echoed).
            if (std.mem.startsWith(u8, rest, "link-cycle ")) {
                const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
                linkCycle(std.fmt.parseInt(u64, rest["link-cycle ".len..end], 10) catch 0);
                rest = rest[@min(end + 1, rest.len)..];
            }
        }
        if (!writeAll(fd, rest)) {
            failed = true;
            break;
        }
        total += rest.len;
    }
    _ = linux.close(fd);
    if (failed) log("echo: failed after {d} bytes", .{total}) else log("echo: {d} bytes", .{total});
    echoed.store(true, .release);
}

/// Every datagram that comes to `fd` goes back to its sender.
fn udpEcho(fd: i32) void {
    var buf: [65536]u8 = undefined;
    var count: usize = 0;
    while (true) {
        var from: linux.sockaddr.in = undefined;
        var from_len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
        const n = ok(linux.recvfrom(fd, &buf, buf.len, 0, @ptrCast(&from), &from_len)) orelse continue;
        if (std.mem.startsWith(u8, buf[0..n], "flood ")) {
            flood(fd, buf[0..n], &from, from_len);
            continue;
        }
        _ = linux.sendto(fd, &buf, n, 0, @ptrCast(&from), from_len);
        count += 1;
        log("udp echo: datagram {d}, {d} bytes", .{ count, n });
    }
}

/// "flood N SIZE": N datagrams of SIZE bytes back to `from`, each with its
/// number first. In bursts of eight with a pause between: QEMU's user
/// networking takes one datagram from its socket per round of its loop,
/// and what does not fit in that socket's buffer meanwhile would be lost
/// here, on the host, before the guest's card ever saw it.
fn flood(fd: i32, request: []const u8, from: *const linux.sockaddr.in, from_len: linux.socklen_t) void {
    var words = std.mem.tokenizeAny(u8, request["flood ".len..], " \n");
    const n = std.fmt.parseInt(u32, words.next() orelse "", 10) catch return;
    const size = @max(4, @min(std.fmt.parseInt(usize, words.next() orelse "", 10) catch return, 1472));
    var datagram: [1472]u8 = @splat(0x5a);
    for (0..n) |i| {
        std.mem.writeInt(u32, datagram[0..4], @intCast(i), .little);
        _ = linux.sendto(fd, &datagram, size, 0, @ptrCast(from), from_len);
        if (i % 8 == 7) {
            const ts: linux.timespec = .{ .sec = 0, .nsec = 200_000 };
            _ = linux.nanosleep(&ts, null);
        }
    }
    log("udp flood: {d} datagrams of {d} bytes", .{ n, size });
}

/// The byte at position `i` of a stream the source sends (as the kernel
/// test's `tcpPattern`).
fn pattern(i: usize) u8 {
    return @truncate(i *% 31 +% (i >> 8));
}

/// A connection that asked for a source: 64 KiB for each byte that comes
/// (`asked` of them came with the request), until it ends.
fn source(fd: i32, asked: usize) void {
    var chunk: [65536]u8 = undefined;
    var sent: usize = 0;
    var owed = asked;
    var failed = false;
    while (true) {
        while (owed > 0) : (owed -= 1) {
            for (&chunk, 0..) |*b, i| b.* = pattern(sent + i);
            if (!writeAll(fd, &chunk)) {
                failed = true;
                break;
            }
            sent += chunk.len;
        }
        if (failed) break;
        var more: [256]u8 = undefined;
        owed = ok(linux.read(fd, &more, more.len)) orelse break;
        if (owed == 0) break;
    }
    _ = linux.close(fd);
    if (failed) log("source: failed after {d} bytes", .{sent}) else log("source: {d} bytes", .{sent});
}

/// The guest's card's link down for `ms`, then up again, through QEMU's
/// monitor (QMP: a line of JSON each way; events may come between).
fn linkCycle(ms: u64) void {
    const fd = connectTo(monitor_port, 5) orelse return log("link: failed: no monitor", .{});
    defer _ = linux.close(fd);
    if (!qmpAnswer(fd, "QMP")) return log("link: failed: no greeting", .{});
    if (!qmp(fd, "{\"execute\":\"qmp_capabilities\"}\n")) return log("link: failed: capabilities", .{});
    if (!qmp(fd, "{\"execute\":\"set_link\",\"arguments\":{\"name\":\"net0\",\"up\":false}}\n")) return log("link: failed: down", .{});
    sleepMs(ms);
    if (!qmp(fd, "{\"execute\":\"set_link\",\"arguments\":{\"name\":\"net0\",\"up\":true}}\n")) return log("link: failed: up", .{});
    log("link: down for {d} ms, up again", .{ms});
}

/// Send a command to the monitor and wait for its answer: true if it
/// returned, false for an error or no answer.
fn qmp(fd: i32, command: []const u8) bool {
    if (!writeAll(fd, command)) return false;
    return qmpAnswer(fd, "\"return\"");
}

/// Read lines from the monitor until one has `want` (true) or an error
/// (false); events on the way are passed over.
fn qmpAnswer(fd: i32, want: []const u8) bool {
    var line: [4096]u8 = undefined;
    var len: usize = 0;
    while (true) {
        var c: u8 = 0;
        if (ok(linux.read(fd, @ptrCast(&c), 1)) != 1) return false;
        if (c != '\n') {
            if (len < line.len) line[len] = c;
            len += 1;
            continue;
        }
        const text = line[0..@min(len, line.len)];
        len = 0;
        if (std.mem.indexOf(u8, text, want) != null) return true;
        if (std.mem.indexOf(u8, text, "\"error\"") != null) return false;
    }
}

/// Connect into the guest through the forwarded port until the kernel
/// answers the line as it should.
fn caller() void {
    while (!echoed.load(.acquire)) sleepMs(20);
    while (true) {
        if (connectTo(forwarded_port, 5)) |fd| {
            var got: [PONG.len]u8 = undefined;
            const n = if (writeAll(fd, PING)) readAll(fd, &got) else 0;
            _ = linux.close(fd);
            if (std.mem.eql(u8, got[0..n], PONG)) return log("caller: ok", .{});
            if (n != 0) return log("caller: wrong answer \"{s}\"", .{got[0..n]});
        }
        // Nobody listens in the guest (any more: the test is over).
        sleepMs(200);
    }
}

/// Fetch `path` from the server behind the forwarded port; the body of
/// its answer (in `buf`), or null if it did not answer with 200.
/// HTTP/1.0, so the answer ends when the server closes: no lengths to
/// add up, no chunks to put together.
fn fetch(path: []const u8, buf: []u8) ?[]const u8 {
    const fd = connectTo(forwarded_port, 30) orelse return null;
    defer _ = linux.close(fd);
    var request: [256]u8 = undefined;
    const text = std.fmt.bufPrint(&request, "GET {s} HTTP/1.0\r\nHost: 127.0.0.1\r\nX-Asked-By: the host\r\n\r\n", .{path}) catch return null;
    if (!writeAll(fd, text)) return null;
    const answer = buf[0..readAll(fd, buf)];
    const end_of_status = std.mem.indexOf(u8, answer, "\r\n") orelse return null;
    if (std.mem.indexOf(u8, answer[0..end_of_status], " 200") == null) return null;
    const body = std.mem.indexOf(u8, answer, "\r\n\r\n") orelse return null;
    return answer[body + 4 ..];
}

/// For each server that says it is ready: its page, then "/quit".
fn webClient() void {
    while (true) {
        var kind: u8 = 0;
        if (ok(linux.read(ready_pipe[0], @ptrCast(&kind), 1)) != 1) continue;
        // What each server is asked, and what its answer must hold.
        const name: []const u8, const path: []const u8, const expected: []const u8 = switch (kind) {
            'g' => .{ "go", "/some/page", "MyOS: GET /some/page from the host\n" },
            'a' => .{ "aspnet", "/api/hello/host", "\"message\":\"hello host from ASP.NET Core on MyOS\",\"askedBy\":\"the host\"" },
            else => .{ "an unknown server", "/", "nothing" },
        };
        var page_buf: [16384]u8 = undefined;
        var bye_buf: [4096]u8 = undefined;
        const page = fetch(path, &page_buf) orelse {
            log("http: failed with {s}: no page", .{name});
            continue;
        };
        const bye = fetch("/quit", &bye_buf) orelse {
            log("http: failed with {s}: no answer to /quit", .{name});
            continue;
        };
        if (std.mem.indexOf(u8, page, expected) != null and std.mem.startsWith(u8, bye, "bye after 1")) {
            log("http: ok {s}: {s}", .{ name, std.mem.trim(u8, page, " \r\n") });
        } else {
            log("http: wrong answers from {s}: \"{s}\" \"{s}\"", .{ name, page, bye });
        }
    }
}

fn spawn(comptime f: anytype, args: anytype) void {
    const t = std.Thread.spawn(.{}, f, args) catch {
        log("no thread for a part of the peer", .{});
        return;
    };
    t.detach();
}

/// `--serve DIR`: the files of DIR to whoever asks, over HTTP, as Debian's
/// snapshot archive answers (for the "userland" scenario's
/// `userland install debian`): `GET /file/<name>` is the file with its
/// `Content-Length`; `GET /pool/<name>` is a `302 FOUND` to
/// `/file/<name>`; anything else is a 404. `/file/./<name>` is
/// `/file/<name>`: what `apt` asks of an archive whose files are all in
/// one directory (`deb http://host/file ./`); and `<name>` may be a path
/// below DIR, as Debian's own archive is laid out (`deb
/// http://host/file/debian trixie main`). `served.zig` has the rules.
/// One connection at a time, closed after its answer. Logs
/// "serve: <status> <path> <bytes>", "serve: failed <path> 0" for an
/// answer that could not be sent, and "serve: no request (<n> bytes)"
/// for a connection that ended without one.
fn serve(dir_path: [*:0]const u8, server: i32) u8 {
    const dir: i32 = @intCast(ok(linux.open(dir_path, .{ .DIRECTORY = true, .CLOEXEC = true }, 0)) orelse return 3);
    while (true) {
        const conn: i32 = @intCast(ok(linux.accept4(server, null, null, linux.SOCK.CLOEXEC)) orelse continue);
        defer _ = linux.close(conn);
        var req: [4096]u8 = undefined;
        var have: usize = 0;
        while (std.mem.indexOf(u8, req[0..have], "\r\n\r\n") == null and have < req.len) {
            const n = ok(linux.read(conn, req[have..].ptr, req.len - have)) orelse break;
            if (n == 0) break;
            have += n;
        }
        // (A connection that ends without a request, or whose answer
        // cannot be sent, is logged too: a fetch that failed on the way
        // shows here whether it ever reached the server.)
        const line_end = std.mem.indexOfScalar(u8, req[0..have], '\r') orelse {
            log("serve: no request ({d} bytes)", .{have});
            continue;
        };
        var words = std.mem.tokenizeScalar(u8, req[0..line_end], ' ');
        _ = words.next(); // GET
        const path = words.next() orelse continue;
        var head: [512]u8 = undefined;
        const not_found = "HTTP/1.1 404 NOT FOUND\r\nConnection: close\r\nContent-Length: 0\r\n\r\n";
        var name_buf: [256]u8 = undefined;
        const name = switch (served.answer(path, &name_buf)) {
            .none => {
                _ = writeAll(conn, not_found);
                log("serve: 404 {s} 0", .{path});
                continue;
            },
            .moved => |to| {
                const body = "<html>moved</html>\n";
                const text = std.fmt.bufPrint(&head, "HTTP/1.1 302 FOUND\r\nConnection: close\r\nContent-Length: {d}\r\nlocation: /file/{s}\r\ncontent-type: text/html; charset=utf-8\r\n\r\n" ++ body, .{ body.len, to }) catch continue;
                _ = writeAll(conn, text);
                log("serve: 302 {s} 0", .{path});
                continue;
            },
            .file => |file| file,
        };
        var zname: [257]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&zname, "{s}", .{name}, 0) catch continue;
        const fd: i32 = @intCast(ok(linux.openat(dir, z, .{ .CLOEXEC = true }, 0)) orelse {
            _ = writeAll(conn, not_found);
            log("serve: 404 {s} 0", .{path});
            continue;
        });
        defer _ = linux.close(fd);
        var st: linux.Statx = undefined;
        _ = ok(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true, .TYPE = true }, &st)) orelse continue;
        // (A directory of the archive is no file to send.)
        if (st.mode & linux.S.IFMT != linux.S.IFREG) {
            _ = writeAll(conn, not_found);
            log("serve: 404 {s} 0", .{path});
            continue;
        }
        const text = std.fmt.bufPrint(&head, "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n", .{st.size}) catch continue;
        if (!writeAll(conn, text)) {
            log("serve: failed {s} 0", .{path});
            continue;
        }
        var buf: [65536]u8 = undefined;
        var sent: u64 = 0;
        while (true) {
            const n = ok(linux.read(fd, &buf, buf.len)) orelse break;
            if (n == 0 or !writeAll(conn, buf[0..n])) break;
            sent += n;
        }
        log("serve: 200 {s} {d}", .{ path, sent });
    }
}

pub fn main(init: std.process.Init.Minimal) u8 {
    const args = init.args.vector;
    if (args.len == 5 and std.mem.eql(u8, std.mem.span(args[1]), "--serve")) {
        log_fd = @intCast(ok(linux.open(args[4], .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, 0o644)) orelse return 3);
        const server = bound(linux.SOCK.STREAM, 0) orelse return 4;
        if (ok(linux.listen(server.fd, 8)) == null) return 4;
        var line_buf: [16]u8 = undefined;
        const line = std.fmt.bufPrint(&line_buf, "{d}\n", .{server.port}) catch return 7;
        const ports_fd: i32 = @intCast(ok(linux.open(args[3], .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644)) orelse return 7);
        _ = writeAll(ports_fd, line);
        _ = linux.close(ports_fd);
        return serve(args[2], server.fd);
    }
    if (args.len != 3) {
        _ = linux.write(2, "usage: net-peer <ports-file> <log-file>\n", 40);
        return 2;
    }
    const ports_path = std.mem.span(args[1]);
    log_fd = @intCast(ok(linux.open(args[2], .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, 0o644)) orelse return 3);
    if (ok(linux.pipe2(&ready_pipe, .{})) == null) return 3;

    const server = bound(linux.SOCK.STREAM, 0) orelse return 4;
    if (ok(linux.listen(server.fd, 8)) == null) return 4;
    // The same number for UDP; and two ports that are free now, for QEMU
    // to forward from and for its monitor to listen on (it binds them
    // when it starts, a moment later).
    const udp = bound(linux.SOCK.DGRAM, server.port) orelse return 5;
    const probe = bound(linux.SOCK.STREAM, 0) orelse return 6;
    const probe_monitor = bound(linux.SOCK.STREAM, 0) orelse return 6;
    forwarded_port = probe.port;
    monitor_port = probe_monitor.port;
    _ = linux.close(probe.fd);
    _ = linux.close(probe_monitor.fd);

    // The ports, in a file that is there only when it is whole.
    var name_buf: [512]u8 = undefined;
    const tmp_text = std.fmt.bufPrint(&name_buf, "{s}.tmp\x00", .{ports_path}) catch return 7;
    const tmp_path: [*:0]const u8 = @ptrCast(tmp_text.ptr);
    const ports_fd: i32 = @intCast(ok(linux.open(tmp_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644)) orelse return 7);
    var line_buf: [32]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buf, "{d} {d} {d}\n", .{ server.port, forwarded_port, monitor_port }) catch return 7;
    if (!writeAll(ports_fd, line)) return 7;
    _ = linux.close(ports_fd);
    if (ok(linux.rename(tmp_path, args[1])) == null) return 7;

    spawn(caller, .{});
    spawn(webClient, .{});
    spawn(udpEcho, .{udp.fd});
    while (true) {
        const conn = ok(linux.accept4(server.fd, null, null, 0)) orelse continue;
        spawn(echo, .{@as(i32, @intCast(conn))});
    }
}
