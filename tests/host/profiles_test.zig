//! Host tests for profiles: the text a person writes
//! (`app/profile_text.zig`) and the table the kernel takes
//! (`src/kernel/profile_table.zig`).

const std = @import("std");
const text = @import("profile_text");
const table = @import("profile_table");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn ok(s: []const u8) !text.Profile {
    return switch (text.parse(s)) {
        .ok => |p| p,
        .wrong => error.TestUnexpectedResult,
    };
}

fn wrong(s: []const u8) !text.Wrong {
    return switch (text.parse(s)) {
        .ok => error.TestUnexpectedResult,
        .wrong => |w| w,
    };
}

test "the words of a profile" {
    const p = try ok(
        \\# curl
        \\use command
        \\read /etc/ssl /usr/share/ca-certificates   # certificates
        \\write ~/Downloads
        \\
        \\net connect any
        \\net listen 127.0.0.1:8080
        \\names myos-
        \\limit files 64
        \\limit memory 64M
        \\limit processes 8
        \\limit gpu 256M
    );
    try expectEqualStrings("command", p.use.?);
    try expectEqual(@as(usize, 2), p.nreads);
    try expectEqualStrings("/usr/share/ca-certificates", p.reads[1]);
    try expectEqualStrings("~/Downloads", p.writes[0]);
    try expectEqual(@as(usize, 2), p.nrules);
    try expectEqualStrings("myos-", p.names[0]);
    try expectEqual(@as(u64, 64), p.limits.files);
    try expectEqual(@as(u64, 64 << 20), p.limits.memory);
    try expectEqual(@as(u64, 8), p.limits.processes);
    try expectEqual(@as(u64, 256 << 20), p.limits.gpu);
    try expect(!p.no_net);
}

test "a target of net" {
    const any = text.target(text.CONNECT, "any").?;
    try expectEqual(table.rule(1, .{ 0, 0, 0, 0 }, 0, 0, 65535), any);
    try expectEqual(table.rule(2, .{ 10, 0, 2, 0 }, 24, 80, 443), text.target(2, "10.0.2.0/24:80-443").?);
    try expectEqual(table.rule(1, .{ 127, 0, 0, 1 }, 32, 0, 65535), text.target(1, "127.0.0.1").?);
    try expectEqual(table.rule(2, .{ 0, 0, 0, 0 }, 0, 8080, 8080), text.target(2, ":8080").?);
    for ([_][]const u8{ "", "1.2.3", "1.2.3.4.5", "256.0.0.1", "1.2.3.4/33", ":80-70", ":x", "1.2.3.4:" }) |t| {
        try expect(text.target(1, t) == null);
    }
}

test "a wrong line refuses the file, and says which" {
    try expectEqual(text.Wrong{ .line = 2, .problem = .unknown_word }, try wrong("read /usr\nrun /bin/sh\n"));
    try expectEqual(text.Problem.bad_path, (try wrong("read usr")).problem);
    try expectEqual(text.Problem.bad_path, (try wrong("write /usr/../etc")).problem);
    try expectEqual(text.Problem.bad_path, (try wrong("read /usr/")).problem);
    try expectEqual(text.Problem.bad_path, (try wrong("read")).problem);
    try expectEqual(text.Problem.bad_net, (try wrong("net")).problem);
    try expectEqual(text.Problem.bad_net, (try wrong("net none any")).problem);
    try expectEqual(text.Problem.bad_net, (try wrong("net send any")).problem);
    try expectEqual(text.Problem.bad_target, (try wrong("net connect 1.2.3")).problem);
    try expectEqual(text.Problem.bad_limit, (try wrong("limit files")).problem);
    try expectEqual(text.Problem.bad_limit, (try wrong("limit files 0")).problem);
    try expectEqual(text.Problem.bad_limit, (try wrong("limit cpu 5")).problem);
    try expectEqual(text.Problem.bad_use, (try wrong("use ../etc")).problem);
    try expectEqual(text.Problem.use_twice, (try wrong("use a\nuse b")).problem);
    try expectEqual(text.Problem.bad_name, (try wrong("names")).problem);
    var many: [70 * 4]u8 = undefined;
    var n: usize = 0;
    for (0..65) |i| {
        const s = std.fmt.bufPrint(many[n..], "/{c}{c} ", .{ 'a' + @as(u8, @intCast(i / 26)), 'a' + @as(u8, @intCast(i % 26)) }) catch unreachable;
        n += s.len;
    }
    var line: [400]u8 = undefined;
    const l = std.fmt.bufPrint(&line, "read {s}", .{many[0..n]}) catch unreachable;
    try expectEqual(text.Problem.too_many_paths, (try wrong(l)).problem);
}

test "a profile built on a ready one: both, and net none takes the network away" {
    const base = try ok("read /usr /etc\nwrite ~ /tmp\nnet connect any\nlimit files 100\nlimit gpu 64M");
    const own = try ok("use base\nread /srv\nwrite /tmp\nlimit files 50");
    const m = text.merge(&base, &own).?;
    try expectEqual(@as(usize, 3), m.nreads);
    try expectEqual(@as(usize, 2), m.nwrites); // /tmp once
    try expectEqual(@as(usize, 1), m.nrules);
    try expectEqual(@as(u64, 50), m.limits.files);
    try expectEqual(@as(u64, 64 << 20), m.limits.gpu); // the base's, which own left as it was
    const off = try ok("use base\nnet none");
    const m2 = text.merge(&base, &off).?;
    try expectEqual(@as(usize, 0), m2.nrules);
    try expect(m2.no_net);
}

test "where a profile file is says whose it is" {
    var buf: [256]u8 = undefined;
    try expectEqualStrings("/usr/bin/curl", text.programOf("usr/bin/curl", &buf).?);
    try expect(text.programOf("command", &buf) == null); // a ready one
    try expect(text.programOf("usr//bin", &buf) == null);
    try expect(text.isReadyName("dotnet-app"));
    try expect(!text.isReadyName(".hidden"));
    try expect(!text.isReadyName("a/b"));
}

test "a table made and read back, checked whole" {
    var buf: [4096]u8 = undefined;
    var w = table.Writer.init(&buf);
    try w.program("/usr/bin/curl", &.{ "/usr", "~/.config" }, &.{"/tmp"}, &.{"x"}, &.{table.rule(1, .{ 0, 0, 0, 0 }, 0, 80, 443)}, .{ .files = 10, .gpu = 1 << 30 });
    try w.home(1000, "/home/alice");
    try w.system("/usr");
    const counts = try table.validate(w.bytes());
    try expectEqual(@as(usize, 1), counts.programs);
    try expectEqual(@as(usize, 1), counts.homes);
    try expectEqual(@as(usize, 1), counts.system);
    var records: table.Records = .{ .table = w.bytes() };
    const rec = records.next().?;
    const p = try table.programOf(rec.body);
    try expectEqualStrings("/usr/bin/curl", p.path);
    var it = p.reads.iterator();
    try expectEqualStrings("/usr", it.next().?);
    try expectEqualStrings("~/.config", it.next().?);
    try expect(it.next() == null);
    try expectEqual(@as(usize, 1), p.ruleCount());
    try expectEqual(@as(u64, 10), p.limits.files);
    try expectEqual(@as(u64, 1 << 30), p.limits.gpu);
    try expectEqualStrings("/home/alice", table.homeOf(w.bytes(), 1000).?);
    try expect(table.homeOf(w.bytes(), 1001) == null);

    // Cut inside a record, or a path that is not plain: refused whole.
    var ends: [4]usize = undefined;
    var nends: usize = 0;
    var rs: table.Records = .{ .table = w.bytes() };
    while (rs.next()) |r| : (nends += 1) ends[nends] = r.offset + 8 + r.body.len;
    for (9..w.len) |cut| {
        if (std.mem.indexOfScalar(usize, ends[0..nends], cut) != null) continue;
        try std.testing.expectError(error.Invalid, table.validate(w.bytes()[0..cut]));
    }
    var bad: [4096]u8 = undefined;
    var w2 = table.Writer.init(&bad);
    try w2.program("/usr/bin/x", &.{"/usr/../etc"}, &.{}, &.{}, &.{}, .{});
    try std.testing.expectError(error.Invalid, table.validate(w2.bytes()));
    var w3 = table.Writer.init(&bad);
    try w3.system("relative");
    try std.testing.expectError(error.Invalid, table.validate(w3.bytes()));
    try std.testing.expectError(error.Invalid, table.validate("MYPF\x03\x00\x00\x00"));
}

test "what a profile gives is what it lists and the process had, both" {
    var out: [8][]const u8 = undefined;
    // Narrower of each pair; nothing outside both.
    const n = table.intersect(&.{ "/usr", "/home/alice" }, &.{ "/usr/lib", "/etc", "/home" }, &out);
    try expectEqual(@as(usize, 2), n);
    try expectEqualStrings("/usr/lib", out[0]);
    try expectEqualStrings("/home/alice", out[1]);
    // From everything: the list itself.
    try expectEqual(@as(usize, 2), table.intersect(&.{"/"}, &.{ "/usr", "/tmp" }, &out));
    // Nothing in common: nothing.
    try expectEqual(@as(usize, 0), table.intersect(&.{"/srv"}, &.{"/usr"}, &out));
    // `/usr` is not under `/us`.
    try expectEqual(@as(usize, 0), table.intersect(&.{"/us"}, &.{"/usr"}, &out));
}

test "~ is the home of who runs the program" {
    var buf: [64]u8 = undefined;
    try expectEqualStrings("/home/alice", table.expand("~", "/home/alice", 1000, &buf).?);
    try expectEqualStrings("/home/alice/.config", table.expand("~/.config", "/home/alice", 1000, &buf).?);
    try expectEqualStrings("/.config", table.expand("~/.config", "/", 1000, &buf).?);
    try expect(table.expand("~", null, 1000, &buf) == null);
    try expectEqualStrings("/usr", table.expand("/usr", null, 1000, &buf).?);
}

test "$XDG_RUNTIME_DIR is the runtime directory of who runs the program" {
    var buf: [64]u8 = undefined;
    try expectEqualStrings("/run/user/1000", table.expand("$XDG_RUNTIME_DIR", null, 1000, &buf).?);
    try expectEqualStrings("/run/user/1001/wayland-1", table.expand("$XDG_RUNTIME_DIR/wayland-1", "/home/bo", 1001, &buf).?);
    try expectEqualStrings("/run/user/4294967295", table.expand("$XDG_RUNTIME_DIR", null, 0xFFFF_FFFF, &buf).?);
    try expectEqual(table.RUNTIME_MAX, "/run/user/4294967295".len);
    try expect(table.isProfilePath("$XDG_RUNTIME_DIR"));
    try expect(table.isProfilePath("$XDG_RUNTIME_DIR/wayland-1"));
    try expect(!table.isProfilePath("$XDG_RUNTIME_DIRX"));
    try expect(!table.isProfilePath("$XDG_RUNTIME_DIR/"));
    try expect(!table.isProfilePath("$XDG_RUNTIME_DIR/../x"));
    var small: [12]u8 = undefined;
    try expect(table.expand("$XDG_RUNTIME_DIR/wayland-1", null, 1000, &small) == null);
}

test "a person is a user ID from 1000 to 59999" {
    try expect(!table.isPerson(0));
    try expect(!table.isPerson(42));
    try expect(table.isPerson(1000));
    try expect(table.isPerson(59999));
    try expect(!table.isPerson(65534));
}

/// The ready profile `name` (app/profiles), with what it uses merged in
/// as the loader does.
fn ready(name: []const u8) !text.Profile {
    const ready_all = @import("ready_profiles").all;
    for (ready_all) |r| {
        if (!std.mem.eql(u8, r[0], name)) continue;
        const own = try ok(r[1]);
        const base_name = own.use orelse return own;
        const base = try ready(base_name);
        return text.merge(&base, &own) orelse error.TestUnexpectedResult;
    }
    return error.TestUnexpectedResult;
}

fn has(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

test "the ready profiles read as the loader reads them, each what it is for" {
    for (@import("ready_profiles").all) |r| {
        try expect(text.isReadyName(r[0]));
        _ = try ready(r[0]);
    }
    // A command: the system's tree to read, its home and /tmp to change,
    // no network.
    const command = try ready("command");
    try expect(has(command.readList(), "/usr") and has(command.writeList(), "~") and has(command.writeList(), "/tmp"));
    try expect(!has(command.readList(), "/home") and !has(command.readList(), "/root"));
    try expectEqual(@as(usize, 0), command.nrules);
    // .NET: connects out, does not listen.
    const dotnet = try ready("dotnet-app");
    try expectEqual(@as(usize, 1), dotnet.nrules);
    const r0 = std.mem.bytesToValue(extern struct { actions: u32, addr: [4]u8, prefix: u8, pad: [3]u8, lo: u16, hi: u16 }, &dotnet.rules[0]);
    try expectEqual(@as(u32, 1), r0.actions);
    // A Go server: listens and connects.
    const go = try ready("go-server");
    var actions: u32 = 0;
    for (go.ruleList()) |rule| actions |= std.mem.readInt(u32, rule[0..4], @import("builtin").cpu.arch.endian());
    try expectEqual(@as(u32, 3), actions & 3);
    // A graphical program: its runtime directory; a compositor: the
    // display and input devices and no network.
    try expect(has((try ready("graphical-app")).writeList(), "$XDG_RUNTIME_DIR"));
    const compositor = try ready("compositor");
    try expect(has(compositor.readList(), "/dev/dri") and has(compositor.readList(), "/dev/input"));
    try expectEqual(@as(usize, 0), compositor.nrules);
    try expect(compositor.no_net);
}
