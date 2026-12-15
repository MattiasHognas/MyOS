//! Host tests for device events (`src/kernel/uevent_core.zig`): what a
//! write to a `uevent` file asks for, as Linux's `kobject_synth_uevent`
//! reads it, and the message's form and limits.

const std = @import("std");
const u = @import("uevent_core");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

var synth: u.Synth = undefined;

test "an action alone: SYNTH_UUID=0; a trailing newline or NUL left out" {
    try u.parseWrite("change\n", &synth);
    try expectEqual(u.Action.change, synth.action);
    try expectEqualStrings("SYNTH_UUID=0\x00", synth.vars());
    try u.parseWrite("add", &synth);
    try expectEqual(u.Action.add, synth.action);
    try u.parseWrite("remove\x00", &synth);
    try expectEqual(u.Action.remove, synth.action);
    for ([_][]const u8{ "move", "online", "offline", "bind", "unbind" }) |a| try u.parseWrite(a, &synth);
}

test "no action, or another word" {
    try expectError(error.Invalid, u.parseWrite("", &synth));
    try expectError(error.Invalid, u.parseWrite("\n", &synth));
    try expectError(error.Invalid, u.parseWrite("ad", &synth));
    try expectError(error.Invalid, u.parseWrite("adds", &synth));
    try expectError(error.Invalid, u.parseWrite("ADD", &synth));
    try expectError(error.Invalid, u.parseWrite(" add", &synth));
}

test "a UUID and arguments" {
    try u.parseWrite("add 01234567-89ab-cdef-0123-456789ABCDEF A=1 key2=Value\n", &synth);
    try expectEqual(u.Action.add, synth.action);
    try expectEqualStrings("SYNTH_UUID=01234567-89ab-cdef-0123-456789ABCDEF\x00SYNTH_ARG_A=1\x00SYNTH_ARG_key2=Value\x00", synth.vars());
    // The UUID alone.
    try u.parseWrite("change 01234567-89ab-cdef-0123-456789abcdef", &synth);
    try expectEqualStrings("SYNTH_UUID=01234567-89ab-cdef-0123-456789abcdef\x00", synth.vars());
}

test "arguments refused as Linux refuses them" {
    const uuid = "01234567-89ab-cdef-0123-456789abcdef";
    try expectError(error.Invalid, u.parseWrite("add ", &synth));
    try expectError(error.Invalid, u.parseWrite("add not-a-uuid", &synth));
    try expectError(error.Invalid, u.parseWrite("add 01234567+89ab-cdef-0123-456789abcdef", &synth));
    try expectError(error.Invalid, u.parseWrite("add 0123456789ab-cdef-0123-456789abcdefgh", &synth));
    try expectError(error.Invalid, u.parseWrite("add " ++ uuid ++ "X=1", &synth)); // no space after it
    try expectError(error.Invalid, u.parseWrite("add " ++ uuid ++ " ", &synth));
    try expectError(error.Invalid, u.parseWrite("add " ++ uuid ++ " A", &synth));
    try expectError(error.Invalid, u.parseWrite("add " ++ uuid ++ " A=", &synth));
    try expectError(error.Invalid, u.parseWrite("add " ++ uuid ++ " =1", &synth));
    try expectError(error.Invalid, u.parseWrite("add " ++ uuid ++ " a-b=1", &synth));
    try expectError(error.Invalid, u.parseWrite("add " ++ uuid ++ " a=1-2", &synth));
    try expectError(error.Invalid, u.parseWrite("add " ++ uuid ++ " a=1  b=2", &synth));
}

test "a message in Linux's form and order" {
    var buf: [u.BUFFER_SIZE]u8 = undefined;
    const msg = try u.build(&buf, .{
        .action = .add,
        .devpath = "/devices/virtual/input/input3/event3",
        .subsystem = "input",
        .synth = "SYNTH_UUID=0\x00",
        .device = "MAJOR=13\nMINOR=67\nDEVNAME=input/event3\n",
        .seqnum = 42,
    });
    try expectEqualStrings("add@/devices/virtual/input/input3/event3\x00ACTION=add\x00DEVPATH=/devices/virtual/input/input3/event3\x00" ++
        "SUBSYSTEM=input\x00SYNTH_UUID=0\x00MAJOR=13\x00MINOR=67\x00DEVNAME=input/event3\x00SEQNUM=42\x00", msg);
}

test "past Linux's limits: 2048 bytes, 64 strings" {
    var buf: [u.BUFFER_SIZE + 100]u8 = undefined;
    var long: [2102]u8 = @splat('a');
    @memcpy(long[0..2], "X=");
    try expectError(error.NoRoom, u.build(&buf, .{ .action = .change, .devpath = "/d", .subsystem = "s", .device = &long, .seqnum = 1 }));
    var lines: [70 * 4]u8 = undefined;
    for (0..70) |i| @memcpy(lines[i * 4 ..][0..4], "A=1\n");
    try expectError(error.NoRoom, u.build(&buf, .{ .action = .change, .devpath = "/d", .subsystem = "s", .device = &lines, .seqnum = 1 }));
    // 60 lines and the four of its own fit.
    _ = try u.build(&buf, .{ .action = .change, .devpath = "/d", .subsystem = "s", .device = lines[0 .. 60 * 4], .seqnum = 1 });
}
