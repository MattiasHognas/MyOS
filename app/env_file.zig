//! `/etc/environment` as `init` reads it: `NAME=value` lines, in the form
//! Linux's `pam_env` reads the file in. A line starting with `#` is a
//! comment, a blank one nothing; `export ` before the name is allowed
//! and means nothing more (the file is often written as shell); the value
//! is taken as it stands, or from between a pair of single or double
//! quotes, which are taken away. There is no `$NAME` in a value and no
//! backslash: nothing in the file is expanded, as `pam_env` does with it.
//!
//! A line that is wrong (no `=`, a name that is not one, a quote not
//! closed, something after the closing quote, longer than `MAX_LINE`) is
//! said to be so, with its number, and the others are read: one bad line
//! is never a reason for the rest of the file not to count.
//!
//! And the environment the variables go to: a fixed store, which a
//! variable set again replaces in. No system calls: tested on the host
//! (`tests/host/env_file_test.zig`).

const std = @import("std");

/// The longest line read, without its newline: a longer one is wrong.
/// Linux allows a single variable up to 128 KiB (`MAX_ARG_STRLEN`); a
/// line of the file is a variable a person wrote, and 4 KiB is the
/// shell's line too.
pub const MAX_LINE = 4096;

/// What is wrong with a line.
pub const Problem = enum {
    no_equals,
    bad_name,
    unclosed_quote,
    after_quote,
    too_long,

    pub fn text(p: Problem) []const u8 {
        return switch (p) {
            .no_equals => "no '=' in it",
            .bad_name => "not a variable's name before the '='",
            .unclosed_quote => "a quote is not closed",
            .after_quote => "something after the closing quote",
            .too_long => "too long",
        };
    }
};

pub const Line = union(enum) {
    /// Blank, or a comment.
    nothing,
    set: struct { name: []const u8, value: []const u8 },
    wrong: Problem,
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r';
}

/// A name as the shell takes one: a letter or `_`, then letters, digits
/// and `_`.
pub fn isName(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s, 0..) |c, i| {
        const ok = c == '_' or std.ascii.isAlphabetic(c) or (i > 0 and std.ascii.isDigit(c));
        if (!ok) return false;
    }
    return true;
}

/// One line of the file, without its newline.
pub fn parseLine(raw: []const u8) Line {
    if (raw.len > MAX_LINE) return .{ .wrong = .too_long };
    // (A `\r` at the end, from a file written elsewhere, is space too.)
    const line = std.mem.trim(u8, raw, " \t\r");
    if (line.len == 0 or line[0] == '#') return .nothing;
    var rest = line;
    if (std.mem.startsWith(u8, rest, "export") and rest.len > 6 and isSpace(rest[6])) {
        rest = std.mem.trimStart(u8, rest[6..], " \t");
    }
    const eq = std.mem.indexOfScalar(u8, rest, '=') orelse return .{ .wrong = .no_equals };
    const name = rest[0..eq];
    if (!isName(name)) return .{ .wrong = .bad_name };
    var value = rest[eq + 1 ..];
    if (value.len > 0 and (value[0] == '"' or value[0] == '\'')) {
        const end = std.mem.indexOfScalarPos(u8, value, 1, value[0]) orelse return .{ .wrong = .unclosed_quote };
        if (end + 1 != value.len) return .{ .wrong = .after_quote };
        value = value[1..end];
    }
    return .{ .set = .{ .name = name, .value = value } };
}

/// The lines of a file's text, with their numbers (from 1).
pub const Lines = struct {
    text: []const u8,
    pos: usize = 0,
    number: usize = 0,

    pub const Next = struct { number: usize, line: Line };

    pub fn next(it: *Lines) ?Next {
        if (it.pos >= it.text.len) return null;
        const end = std.mem.indexOfScalarPos(u8, it.text, it.pos, '\n') orelse it.text.len;
        const raw = it.text[it.pos..end];
        it.pos = end + 1;
        it.number += 1;
        return .{ .number = it.number, .line = parseLine(raw) };
    }
};

/// An environment of at most `count` variables and `bytes` bytes of
/// `NAME=value` text, as `execve` takes one: a list ending in null.
pub fn Env(comptime bytes: usize, comptime count: usize) type {
    return struct {
        const Self = @This();

        store: [bytes]u8 = undefined,
        used: usize = 0,
        list: [count:null]?[*:0]const u8 = @splat(null),
        len: usize = 0,

        /// Set `name` to `value`, in the place it had if it was set
        /// already; false if there is no room.
        pub fn set(e: *Self, name: []const u8, value: []const u8) bool {
            const need = name.len + 1 + value.len + 1;
            if (need > e.store.len - e.used) return false;
            const at = e.find(name) orelse blk: {
                if (e.len == count) return false;
                e.len += 1;
                break :blk e.len - 1;
            };
            const s = e.store[e.used..][0..need];
            @memcpy(s[0..name.len], name);
            s[name.len] = '=';
            @memcpy(s[name.len + 1 ..][0..value.len], value);
            s[need - 1] = 0;
            e.list[at] = @ptrCast(s.ptr);
            e.used += need;
            return true;
        }

        /// Set `entry` (`NAME=value`); false if it has no `=` or there is
        /// no room.
        pub fn setEntry(e: *Self, entry: []const u8) bool {
            const eq = std.mem.indexOfScalar(u8, entry, '=') orelse return false;
            return e.set(entry[0..eq], entry[eq + 1 ..]);
        }

        fn find(e: *const Self, name: []const u8) ?usize {
            for (e.list[0..e.len], 0..) |p, i| {
                const s = std.mem.span(p.?);
                if (s.len > name.len and s[name.len] == '=' and std.mem.startsWith(u8, s, name)) return i;
            }
            return null;
        }

        /// The value of `name`, or null.
        pub fn get(e: *const Self, name: []const u8) ?[]const u8 {
            const i = e.find(name) orelse return null;
            return std.mem.span(e.list[i].?)[name.len + 1 ..];
        }
    };
}
