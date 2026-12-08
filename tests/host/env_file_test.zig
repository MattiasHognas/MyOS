//! Host tests for how `init` reads `/etc/environment` (`app/env_file.zig`).

const std = @import("std");
const ef = @import("env_file");

fn expectSet(line: []const u8, name: []const u8, value: []const u8) !void {
    switch (ef.parseLine(line)) {
        .set => |s| {
            try std.testing.expectEqualStrings(name, s.name);
            try std.testing.expectEqualStrings(value, s.value);
        },
        else => return error.TestUnexpectedResult,
    }
}

fn expectWrong(line: []const u8, p: ef.Problem) !void {
    try std.testing.expectEqual(ef.Line{ .wrong = p }, ef.parseLine(line));
}

test "plain lines, comments and blank lines" {
    try expectSet("LANG=C.UTF-8", "LANG", "C.UTF-8");
    try expectSet("  EDITOR=vi  ", "EDITOR", "vi");
    try expectSet("EMPTY=", "EMPTY", "");
    try expectSet("A=b=c", "A", "b=c");
    try expectSet("_x9=1", "_x9", "1");
    try expectSet("CRLF=yes\r", "CRLF", "yes");
    try std.testing.expectEqual(ef.Line.nothing, ef.parseLine(""));
    try std.testing.expectEqual(ef.Line.nothing, ef.parseLine("   \t"));
    try std.testing.expectEqual(ef.Line.nothing, ef.parseLine("# PATH=/nowhere"));
    try std.testing.expectEqual(ef.Line.nothing, ef.parseLine("   # indented comment"));
}

test "export before the name" {
    try expectSet("export PAGER=less", "PAGER", "less");
    try expectSet("export\tPAGER=less", "PAGER", "less");
    try expectSet("export   PAGER='less -R'", "PAGER", "less -R");
    // A name that only begins with the word is a name.
    try expectSet("exported=1", "exported", "1");
    try expectSet("export=1", "export", "1");
}

test "quoted values" {
    try expectSet("GREETING=\"hello world\"", "GREETING", "hello world");
    try expectSet("GREETING='hello world'", "GREETING", "hello world");
    try expectSet("Q=\"it's\"", "Q", "it's");
    try expectSet("Q='say \"hi\"'", "Q", "say \"hi\"");
    try expectSet("Q=\"\"", "Q", "");
    // Nothing is expanded in the file: `$` and `\` are kept.
    try expectSet("P=\"$HOME/bin\"", "P", "$HOME/bin");
    try expectSet("P=a\\b", "P", "a\\b");
    // A quote that is not first is part of the value.
    try expectSet("Q=it's", "Q", "it's");
}

test "lines that are wrong" {
    try expectWrong("just words", .no_equals);
    try expectWrong("export", .no_equals);
    try expectWrong("=value", .bad_name);
    try expectWrong("1ABC=x", .bad_name);
    try expectWrong("A-B=x", .bad_name);
    try expectWrong("A B=x", .bad_name);
    try expectWrong("export export X=1", .bad_name);
    try expectWrong("Q=\"open", .unclosed_quote);
    try expectWrong("Q='open", .unclosed_quote);
    try expectWrong("Q=\"a\"b", .after_quote);
    try expectWrong("Q='a' # comment", .after_quote);
    var long: [ef.MAX_LINE + 1]u8 = @splat('a');
    long[0] = 'A';
    long[1] = '=';
    try expectWrong(&long, .too_long);
    try expectSet(long[0..ef.MAX_LINE], "A", long[2..ef.MAX_LINE]);
}

test "a file's lines, with their numbers, the wrong ones among them" {
    const text =
        \\# The system's environment
        \\LANG=C.UTF-8
        \\
        \\not a line
        \\export EDITOR="vi"
        \\BROKEN='x
        \\LAST=no newline
    ;
    var it: ef.Lines = .{ .text = text };
    var sets: usize = 0;
    var wrong = [_]usize{ 0, 0 };
    var n_wrong: usize = 0;
    var numbers: usize = 0;
    while (it.next()) |l| {
        numbers = l.number;
        switch (l.line) {
            .nothing => {},
            .set => sets += 1,
            .wrong => {
                wrong[n_wrong] = l.number;
                n_wrong += 1;
            },
        }
    }
    try std.testing.expectEqual(@as(usize, 7), numbers);
    try std.testing.expectEqual(@as(usize, 3), sets);
    try std.testing.expectEqual(@as(usize, 2), n_wrong);
    try std.testing.expectEqual([_]usize{ 4, 6 }, wrong);
    var empty: ef.Lines = .{ .text = "" };
    try std.testing.expect(empty.next() == null);
}

test "the environment: the file over the defaults" {
    var env: ef.Env(256, 4) = .{};
    try std.testing.expect(env.setEntry("PATH=/bin"));
    try std.testing.expect(env.setEntry("HOME=/root"));
    try std.testing.expect(!env.setEntry("no equals"));
    // Set again: in its own place, with the new value.
    try std.testing.expect(env.set("PATH", "/usr/bin:/bin"));
    try std.testing.expectEqual(@as(usize, 2), env.len);
    try std.testing.expectEqualStrings("PATH=/usr/bin:/bin", std.mem.span(env.list[0].?));
    try std.testing.expectEqualStrings("/root", env.get("HOME").?);
    // A name that only begins another is another.
    try std.testing.expect(env.get("HOM") == null);
    try std.testing.expect(env.set("HOMEDIR", "/x"));
    try std.testing.expectEqualStrings("/root", env.get("HOME").?);
    try std.testing.expect(env.list[env.len] == null);
}

test "the environment: no room is said, never overrun" {
    var env: ef.Env(16, 2) = .{};
    try std.testing.expect(env.set("A", "1"));
    try std.testing.expect(env.set("B", "2"));
    try std.testing.expect(!env.set("C", "3")); // no slot left
    try std.testing.expect(!env.set("A", "a value too long")); // no bytes left
    try std.testing.expectEqualStrings("1", env.get("A").?);
    try std.testing.expect(env.list[2] == null);
}
