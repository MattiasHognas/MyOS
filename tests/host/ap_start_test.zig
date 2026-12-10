//! Host tests for who decides about a CPU being started
//! (`src/arch/x86_64/ap_start.zig`).

const std = @import("std");
const ap_start = @import("ap_start");
const expect = std.testing.expect;

test "a CPU that enters in time is waited for: the boot CPU cannot give up on it" {
    var s: ap_start.Start = .{};
    try expect(!s.alive());
    try expect(s.claim());
    try expect(s.alive());
    try expect(!s.abandon());
    try expect(s.alive());
}

test "a CPU given up on that enters later halts: its claim fails, and stays failed" {
    var s: ap_start.Start = .{};
    try expect(s.abandon());
    try expect(!s.claim());
    try expect(!s.alive());
    try expect(!s.claim());
}

const Race = struct {
    s: ap_start.Start = .{},
    go: std.atomic.Value(bool) = .init(false),
    claimed: bool = false,

    fn cpu(r: *Race) void {
        while (!r.go.load(.acquire)) std.atomic.spinLoopHint();
        r.claimed = r.s.claim();
    }
};

test "a claim and a give-up at the same moment: exactly one wins" {
    for (0..200) |_| {
        var r: Race = .{};
        const t = try std.Thread.spawn(.{}, Race.cpu, .{&r});
        r.go.store(true, .release);
        const abandoned = r.s.abandon();
        t.join();
        try expect(abandoned != r.claimed);
        try expect(r.s.alive() == r.claimed);
    }
}
