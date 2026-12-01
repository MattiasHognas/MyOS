//! What the check that a CPU's TSC is in step with the boot CPU's
//! (`clock.syncCpu`) makes of its readings, as pure functions: no kernel
//! dependencies, tested on the host.
//!
//! The two CPUs read their TSCs in turn under one lock, each reading after
//! the one before it, and every reading is compared with the one before
//! it when that was the other CPU's. A reading handed from the boot CPU to
//! the new one comes out `latency + offset` later (the new CPU's TSC being
//! `offset` ahead), one handed back `latency - offset`; the least of each
//! over the run is the fastest the lock was handed on. Either below 0 is a
//! warp: time went back between two CPUs, which a thread that learns
//! another's time through memory could see as well. Half the difference
//! of the two is the offset, the latency taken to be the same both ways
//! (as NTP takes it): what moving the new CPU's TSC by puts it in step,
//! not merely `latency` from it, as moving it by the warp alone (Linux's
//! way) does.

const std = @import("std");

/// The least gap seen each way over a run, in TSC cycles (negative: a warp).
pub const Run = struct {
    to_new: i64 = std.math.maxInt(i64),
    to_boot: i64 = std.math.maxInt(i64),
    /// Readings made, on both CPUs.
    reads: u64 = 0,

    /// A reading `now` on the new CPU (`new`) or the boot CPU, after
    /// `prev`, read on the new CPU or not (`prev_new`); `prev` 0 is none.
    pub fn note(self: *Run, prev: u64, prev_new: bool, now: u64, new: bool) void {
        self.reads += 1;
        if (prev == 0 or prev_new == new) return; // the same CPU's: in order on its own
        const gap: i64 = @bitCast(now -% prev);
        if (new) self.to_new = @min(self.to_new, gap) else self.to_boot = @min(self.to_boot, gap);
    }

    /// Whether either CPU read an earlier time than the other had.
    pub fn warped(self: Run) bool {
        return self.to_new < 0 or self.to_boot < 0;
    }

    /// The most time went back (cycles), the new CPU's TSC behind and
    /// ahead of the boot CPU's.
    pub fn behind(self: Run) u64 {
        return if (self.to_new < 0) @intCast(-self.to_new) else 0;
    }
    pub fn ahead(self: Run) u64 {
        return if (self.to_boot < 0) @intCast(-self.to_boot) else 0;
    }

    /// Whether the lock went both ways at least once: else nothing was
    /// measured.
    pub fn complete(self: Run) bool {
        return self.to_new != std.math.maxInt(i64) and self.to_boot != std.math.maxInt(i64);
    }

    /// How far the new CPU's TSC is ahead of the boot CPU's (cycles;
    /// negative: behind).
    pub fn offset(self: Run) i64 {
        return @divTrunc(self.to_new - self.to_boot, 2);
    }
};

/// What to do after a run: nothing (the TSCs are in step), run again (the
/// lock did not go both ways: a virtual CPU stopped by its host for the
/// whole run, say), move the new CPU's TSC by this many cycles and run
/// again, or give up on the TSC.
pub const Verdict = union(enum) { in_step, again, move: i64, give_up };

/// The most runs `clock.syncCpu` makes for a CPU.
pub const MAX_RUNS = 4;

/// After run number `runs` (from 1); `moved`: the TSC was moved before
/// it; `can_move`: the CPU has `IA32_TSC_ADJUST`. A TSC is moved once,
/// as Linux does; one still out of step after that is given up on, as is
/// one not measured in `MAX_RUNS` runs.
pub fn verdict(run: Run, runs: u32, moved: bool, can_move: bool) Verdict {
    if (!run.complete()) return if (runs < MAX_RUNS) .again else .give_up;
    if (!run.warped()) return .in_step;
    if (moved or !can_move or runs >= MAX_RUNS) return .give_up;
    const by = -run.offset();
    // (A warp both ways at once, or one with no offset, is not an offset
    // a move would cure.)
    if (by == 0 or (run.to_new < 0 and run.to_boot < 0)) return .give_up;
    return .{ .move = by };
}
