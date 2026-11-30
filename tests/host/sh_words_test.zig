//! Host tests for how the shell splits a line (`app/sh_words.zig`).

const std = @import("std");
const w = @import("sh_words");

fn lookup(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "HOME")) return "/root";
    if (std.mem.eql(u8, name, "EMPTY")) return "";
    return null;
}

var sp: w.Splitter = .{};

fn split(line: []const u8) w.Error![]const w.Token {
    return sp.split(line, .{ .status = 7, .lookup = lookup });
}

fn expectWords(line: []const u8, want: []const []const u8) !void {
    const toks = try split(line);
    try std.testing.expectEqual(want.len, toks.len);
    for (toks, want) |t, s| try std.testing.expectEqualStrings(s, t.word);
}

test "words split on spaces and tabs" {
    try expectWords("ls  -l\t/bin", &.{ "ls", "-l", "/bin" });
    try expectWords("   ", &.{});
    try expectWords("echo # a comment", &.{"echo"});
}

test "quotes and backslashes" {
    try expectWords("echo 'a b' \"c d\" e\\ f", &.{ "echo", "a b", "c d", "e f" });
    try expectWords("a\"b c\"d ''", &.{ "ab cd", "" });
    try expectWords("'|' \"&&\" \\;", &.{ "|", "&&", ";" });
    try expectWords("\"a \\\" \\\\ \\$\"", &.{"a \" \\ $"});
    try std.testing.expectError(error.Unterminated, split("echo 'open"));
    try std.testing.expectError(error.Unterminated, split("echo \"open"));
    try std.testing.expectError(error.Unterminated, split("echo end\\"));
}

test "dollar: status, variables, braces, and a dollar alone" {
    try expectWords("echo $? $HOME ${HOME}x $NOPE. $EMPTY end", &.{ "echo", "7", "/root", "/rootx", ".", "", "end" });
    try expectWords("echo '$HOME' \"$HOME\" $ a$", &.{ "echo", "$HOME", "/root", "$", "a$" });
    try std.testing.expectError(error.Unterminated, split("echo ${HOME"));
}

test "operators, with and without spaces around them" {
    const toks = try split("a|b && c||d; e < in > out >> app 2> err 2>> err2 2>&1 & f&");
    const ops = [_]w.Op{ .pipe, .and_and, .or_or, .semicolon, .in, .out, .append, .err_out, .err_append, .err_to_out, .background, .background };
    var seen: usize = 0;
    for (toks) |t| switch (t) {
        .op => |o| {
            try std.testing.expectEqual(ops[seen], o);
            seen += 1;
        },
        .word => {},
    };
    try std.testing.expectEqual(ops.len, seen);
    const piped = try split("a|b");
    try std.testing.expectEqual(3, piped.len);
    try std.testing.expectEqualStrings("a", piped[0].word);
    try std.testing.expectEqual(w.Op.pipe, piped[1].op);
}

test "limits" {
    var long: [9000]u8 = undefined;
    @memset(&long, 'x');
    try std.testing.expectError(error.TooLong, split(&long));
    var many: [600]u8 = undefined;
    for (0..300) |i| {
        many[2 * i] = 'a';
        many[2 * i + 1] = ' ';
    }
    try std.testing.expectError(error.TooMany, split(&many));
}

fn expectParts(line: []const u8, want: []const struct { []const u8, ?w.Op }) !void {
    var pos: usize = 0;
    for (want) |p| {
        const got = w.nextPart(line, &pos) orelse return error.TooFewParts;
        try std.testing.expectEqualStrings(p[0], got.text);
        try std.testing.expectEqual(p[1], got.sep);
    }
    try std.testing.expect(w.nextPart(line, &pos) == null);
}

test "a line's pipelines, one at a time, as they were typed" {
    try expectParts("false; echo $?", &.{ .{ "false", .semicolon }, .{ " echo $?", null } });
    try expectParts("a && b || c & d", &.{ .{ "a ", .and_and }, .{ " b ", .or_or }, .{ " c ", .background }, .{ " d", null } });
    try expectParts("ls | wc -l", &.{.{ "ls | wc -l", null }}); // a pipe is inside a pipeline
    try expectParts("a;b", &.{ .{ "a", .semicolon }, .{ "b", null } });
    try expectParts("a;", &.{.{ "a", .semicolon }}); // nothing after the last separator
    try expectParts("", &.{});
    try expectParts("   ", &.{.{ "   ", null }});
    try expectParts(";;", &.{ .{ "", .semicolon }, .{ "", .semicolon } });
    // What hides a separator: quotes, a backslash, braces, a comment; and
    // `2>&1` is not one.
    try expectParts("echo 'a;b' \"c && d\" e\\;f; g", &.{ .{ "echo 'a;b' \"c && d\" e\\;f", .semicolon }, .{ " g", null } });
    try expectParts("echo \"a\\\";b\"; c", &.{ .{ "echo \"a\\\";b\"", .semicolon }, .{ " c", null } });
    try expectParts("echo ${A;B}; c", &.{ .{ "echo ${A;B}", .semicolon }, .{ " c", null } });
    try expectParts("make 2>&1 | head; x", &.{ .{ "make 2>&1 | head", .semicolon }, .{ " x", null } });
    try expectParts("a > f 2>&1 & b", &.{ .{ "a > f 2>&1 ", .background }, .{ " b", null } });
    try expectParts("echo a # not; this", &.{.{ "echo a # not; this", null }});
    try expectParts("echo a#b; c", &.{ .{ "echo a#b", .semicolon }, .{ " c", null } }); // no comment inside a word
    // What is not closed runs to the end, for `split` to refuse.
    try expectParts("echo 'open; b", &.{.{ "echo 'open; b", null }});
    try expectParts("echo \"open; b", &.{.{ "echo \"open; b", null }});
    try expectParts("echo ${open; b", &.{.{ "echo ${open; b", null }});
    try expectParts("echo end\\", &.{.{ "echo end\\", null }});
}

test "each pipeline split on its own gives the tokens of the whole line" {
    // The words of a line are the same whether it is split whole or
    // pipeline by pipeline (with nothing that changes between them).
    const lines = [_][]const u8{
        "a b; c 'd;e' && f \"g || h\" | i > j 2>&1 & k",
        "x\\;y; ${HOME};$?;'';  # tail; more",
        "one||two&&three;four&five",
    };
    var whole_sp: w.Splitter = .{};
    for (lines) |line| {
        const whole = try whole_sp.split(line, .{ .status = 7, .lookup = lookup });
        var at: usize = 0;
        var pos: usize = 0;
        while (w.nextPart(line, &pos)) |part| {
            for (try split(part.text)) |t| {
                switch (t) {
                    .word => |word| try std.testing.expectEqualStrings(whole[at].word, word),
                    .op => |op| try std.testing.expectEqual(whole[at].op, op),
                }
                at += 1;
            }
            if (part.sep) |sep| {
                try std.testing.expectEqual(sep, whole[at].op);
                at += 1;
            }
        }
        try std.testing.expectEqual(whole.len, at);
    }
}
