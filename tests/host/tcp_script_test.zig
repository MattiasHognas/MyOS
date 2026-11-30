//! The scripts of `tests/tcp-scripts/` played against the TCP core
//! (`tcp_script.zig`), and the runner's own checks: a script that says
//! what the core does not do fails, and says where.

const std = @import("std");
const scripts = @import("tcp_scripts");
const runner = @import("tcp_script.zig");

fn play(name: []const u8, text: []const u8) !void {
    var r = runner.Runner.init(std.testing.allocator, name);
    defer r.deinit();
    r.run(text) catch |e| {
        if (e == error.ScriptFailed) std.debug.print("\n{s}\n", .{r.failure()});
        return e;
    };
}

test "every TCP script in tests/tcp-scripts plays as written" {
    var failed: usize = 0;
    for (scripts.all) |s| play(s.name, s.text) catch {
        failed += 1;
    };
    if (failed != 0) {
        std.debug.print("{d} of {d} scripts failed\n", .{ failed, scripts.all.len });
        return error.ScriptsFailed;
    }
}

/// Play `text`, which must fail; what the runner says.
fn failing(text: []const u8, buf: []u8) ![]const u8 {
    var r = runner.Runner.init(std.testing.allocator, "t.pkt");
    defer r.deinit();
    r.run(text) catch |e| {
        if (e != error.ScriptFailed) return e;
        const m = r.failure();
        @memcpy(buf[0..m.len], m);
        return buf[0..m.len];
    };
    return error.ScriptDidNotFail;
}

fn has(m: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, m, part) == null) {
        std.debug.print("\nwanted \"{s}\" in:\n{s}\n", .{ part, m });
        return error.NotSaid;
    }
}

const listen_lines =
    \\0 socket(..., SOCK_STREAM, IPPROTO_TCP) = 3
    \\+0 bind(3, ..., ...) = 0
    \\+0 listen(3, 1) = 0
    \\+0 < S 0:0(0) win 65535 <mss 1460,sackOK,TS val 100 ecr 0,nop,wscale 7>
    \\
;

test "TCP script runner: a segment that differs fails, with what was sent" {
    var buf: [4096]u8 = undefined;
    var m = try failing(listen_lines ++ "+0 > S. 0:0(0) ack 2 <...>\n", &buf);
    try has(m, "t.pkt:5: the acknowledgment differs");
    try has(m, "sent:   > S. 0:0(0) ack 1 win 65535 <mss 1460,sackOK,TS val 0 ecr 100,wscale 1>");
    m = try failing(listen_lines ++ "+0 > S. 0:0(0) ack 1 <mss 1460,sackOK,TS val 0 ecr 100,nop,wscale 7>\n", &buf);
    try has(m, "the window scale option differs");
    m = try failing(listen_lines ++ "+0 > S 0:0(0) ack 1 <...>\n", &buf);
    try has(m, "the flags differs");
    m = try failing(listen_lines ++ "+0 > S. 0:0(0) ack 1 <mss 1460,sackOK,TS val 0 ecr 99,nop,wscale 1>\n", &buf);
    try has(m, "the timestamp echoed differs");
    m = try failing(listen_lines ++ "+0 > S. 0:0(0) ack 1 win 1000 <...>\n", &buf);
    try has(m, "the window differs");
}

test "TCP script runner: too early, too late, never, and a segment the script does not have" {
    var buf: [4096]u8 = undefined;
    // The SYN+ACK goes at once, not 0.1 s later.
    var m = try failing(listen_lines ++ "+.1 > S. 0:0(0) ack 1 <...>\n", &buf);
    try has(m, "sent at 0.000000 s, not when the script says");
    // It goes again after a second, not half of one.
    m = try failing(listen_lines ++ "+0 > S. 0:0(0) ack 1 <...>\n+.5 > S. 0:0(0) ack 1 <...>\n", &buf);
    try has(m, "nothing was sent");
    // Not in the script: the SYN+ACK, before the next line.
    m = try failing(listen_lines ++ "+.1 < . 1:1(0) ack 1 win 257\n", &buf);
    try has(m, "t.pkt:5: a segment the script does not have was sent");
    // Calls' results.
    m = try failing(listen_lines ++ "+0 > S. 0:0(0) ack 1 <...>\n+0 accept(3, ..., ...) = 4\n", &buf);
    try has(m, "accept would wait");
    m = try failing("0 socket(..., SOCK_STREAM, IPPROTO_TCP) = 4\n", &buf);
    try has(m, "returned 3 , not 4");
}

test "TCP script runner: what it does not take is refused, not passed over" {
    var buf: [4096]u8 = undefined;
    var m = try failing("`sysctl -q net.ipv4.tcp_sack=0`\n", &buf);
    try has(m, "shell commands are not run");
    m = try failing(listen_lines ++ "+0 > S. 0:0(0) ack 1 <...>\n+0 %{ print(tcpi_rto) }%\n", &buf);
    try has(m, "only `assert` here");
    m = try failing(listen_lines ++ "+0 > S. 0:0(0) ack 1 <...>\n+0 %{ assert tcpi_snd_cwnd == 11 }%\n", &buf);
    try has(m, "`tcpi_snd_cwnd` is 10: not == 11");
    m = try failing("0 socket(..., SOCK_STREAM, IPPROTO_TCP) = 3\n+0 setsockopt(3, SOL_TCP, TCP_CONGESTION, \"bbr\", 3) = 0\n", &buf);
    try has(m, "not a value here");
    m = try failing("--tolerance_usecs=1000\n--congestion_control=bbr\n", &buf);
    try has(m, "t.pkt:2: an option this runner does not know");
}
