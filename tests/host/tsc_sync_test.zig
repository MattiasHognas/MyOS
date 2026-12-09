//! Host tests for what the TSC check at bring-up makes of its readings
//! (`src/kernel/tsc_sync.zig`).

const std = @import("std");
const sync = @import("tsc_sync");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A run of `rounds` handovers each way between a boot CPU and a new CPU
/// whose TSC is `offset` cycles ahead, the lock taking `latency` cycles
/// to go from one to the other.
fn simulate(offset: i64, latency: u64, rounds: usize) sync.Run {
    var run: sync.Run = .{};
    var boot: u64 = 1_000_000; // the boot CPU's TSC
    var prev: u64 = 0;
    var prev_new = false;
    for (0..rounds) |_| {
        // The boot CPU reads, then the new CPU, each `latency` later.
        run.note(prev, prev_new, boot, false);
        prev = boot;
        prev_new = false;
        boot += latency;
        const new: u64 = @intCast(@as(i64, @intCast(boot)) + offset);
        run.note(prev, prev_new, new, true);
        prev = new;
        prev_new = true;
        boot += latency;
    }
    return run;
}

test "TSCs in step: no warp, nothing to move" {
    const run = simulate(0, 100, 1000);
    try expect(run.complete());
    try expect(!run.warped());
    try expectEqual(@as(i64, 0), run.offset());
    try expectEqual(sync.Verdict.in_step, sync.verdict(run, 1, false, true));
}

test "an offset smaller than the latency cannot be seen, and is left" {
    const run = simulate(60, 100, 1000);
    try expect(!run.warped());
    try expectEqual(sync.Verdict.in_step, sync.verdict(run, 1, false, true));
}

test "a TSC ahead: the boot CPU reads back, and it is moved back by the offset" {
    const run = simulate(400, 100, 1000);
    try expect(run.warped());
    try expectEqual(@as(u64, 300), run.ahead());
    try expectEqual(@as(u64, 0), run.behind());
    try expectEqual(@as(i64, 400), run.offset());
    try expectEqual(sync.Verdict{ .move = -400 }, sync.verdict(run, 1, false, true));
    // Moved, it is in step.
    try expectEqual(sync.Verdict.in_step, sync.verdict(simulate(400 - 400, 100, 1000), 2, true, true));
}

test "a TSC behind: the new CPU reads back, and it is moved forward" {
    const run = simulate(-8000, 50, 1000);
    try expectEqual(@as(u64, 7950), run.behind());
    try expectEqual(@as(u64, 0), run.ahead());
    try expectEqual(sync.Verdict{ .move = 8000 }, sync.verdict(run, 1, false, true));
}

test "the same CPU's readings are not compared" {
    var run: sync.Run = .{};
    run.note(0, false, 500, false);
    run.note(500, false, 400, false); // (not possible: but not a warp between CPUs)
    run.note(400, false, 300, false);
    try expect(!run.complete());
    try expect(!run.warped());
}

test "given up on: still out of step after a move, no TSC_ADJUST, warps both ways" {
    const ahead = simulate(400, 100, 10);
    try expectEqual(sync.Verdict.give_up, sync.verdict(ahead, 2, true, true));
    try expectEqual(sync.Verdict.give_up, sync.verdict(ahead, 1, false, false));
    var both = ahead;
    both.to_new = -5;
    try expectEqual(sync.Verdict.give_up, sync.verdict(both, 1, false, true));
}

test "a run in which the lock did not go both ways is made again, up to MAX_RUNS" {
    var run: sync.Run = .{};
    run.note(0, false, 100, false);
    run.note(100, false, 300, true); // only boot -> new
    try expect(!run.complete());
    try expectEqual(sync.Verdict.again, sync.verdict(run, 1, false, true));
    try expectEqual(sync.Verdict.again, sync.verdict(run, sync.MAX_RUNS - 1, false, true));
    try expectEqual(sync.Verdict.give_up, sync.verdict(run, sync.MAX_RUNS, false, true));
}

test "a gap across the TSC's wrap is a small one" {
    var run: sync.Run = .{};
    const top = std.math.maxInt(u64);
    run.note(top - 10, false, 20, true); // wrapped: 31 later
    run.note(20, true, 50, false);
    try expectEqual(@as(i64, 31), run.to_new);
    try expectEqual(@as(i64, 30), run.to_boot);
    try expect(!run.warped());
}

test "a run the new CPU missed all of is still taken up: it reads once and runs again" {
    // The new CPU asks, then is stopped by its host while the boot CPU
    // takes the run up and ends it: it must not wait for a step it never
    // saw (CI, 2026-12-09: it waited forever).
    var h: sync.Handshake = .{};
    try expect(!h.pending());
    h.ask();
    try expect(h.pending());
    try expect(!h.begun());
    h.begin();
    h.end(); // the boot CPU's whole part, before the new CPU looks
    try expect(!h.pending());
    try expect(h.begun());
    try expect(h.over());
    h.finish();
    try expect(!h.pending());
    // Its run met nothing of the boot CPU's: run again.
    var run: sync.Run = .{};
    run.note(0, false, 1000, true);
    try expectEqual(sync.Verdict.again, sync.verdict(run, 1, false, false));
    h.ask();
    try expect(h.pending());
}

test "a run taken up while the new CPU waits: it sees it begun, then over" {
    var h: sync.Handshake = .{};
    h.ask();
    h.begin();
    try expect(h.begun());
    try expect(!h.over());
    h.end();
    try expect(h.over());
}

const Pair = struct {
    h: sync.Handshake = .{},
    done: std.atomic.Value(bool) = .init(false),
    answered: std.atomic.Value(usize) = .init(0),

    /// The boot CPU: takes up each run asked for, reads a while, ends it.
    fn boot(p: *Pair) void {
        while (!p.done.load(.acquire)) {
            if (!p.h.pending()) {
                std.atomic.spinLoopHint();
                continue;
            }
            p.h.begin();
            for (0..10_000) |_| std.atomic.spinLoopHint(); // its part of a run
            p.h.end();
            _ = p.answered.fetchAdd(1, .release);
        }
    }
};

test "runs on two threads, the new CPU stopped past the boot CPU's part each time, all end" {
    var p: Pair = .{};
    const t = try std.Thread.spawn(.{}, Pair.boot, .{&p});
    defer t.join();
    defer p.done.store(true, .release);
    for (0..20) |i| {
        p.h.ask();
        // Stopped by its host until the boot CPU's part of the run is over.
        while (p.answered.load(.acquire) == i) std.atomic.spinLoopHint();
        try expect(p.h.begun()); // (waiting to see it read would wait forever)
        try expect(p.h.over());
        p.h.finish();
    }
}
