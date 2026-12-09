//! Who decides about a CPU that is being started (`smp.start`): the CPU,
//! by saying it runs, or the boot CPU, by giving up on it. No kernel
//! dependencies; tested on the host.
//!
//! The boot CPU gives a parked CPU its entry point and waits for it. A
//! CPU that has not run a single instruction of the kernel by the
//! deadline is given up on; one that has is waited for to the end, as
//! Linux waits for a CPU once it has shown it is alive (`cpuhp_bp_sync_alive`).
//! Exactly one of the two wins, by one compare-and-swap each: a CPU that
//! finds itself given up on halts where it is, before it touches anything
//! another CPU uses, and a boot CPU that finds the CPU alive goes on
//! waiting. Before this a CPU stopped by its host past the deadline went
//! on later regardless: it counted itself online beside the next CPU
//! started, both taking the same number (seen in CI, 2026-12-09).

const std = @import("std");

pub const State = enum(u8) {
    /// Given its entry point, not yet in it.
    started,
    /// In the kernel: the boot CPU waits for it to come up.
    alive,
    /// Given up on: it must never run kernel code past its first check.
    abandoned,
};

pub const Start = struct {
    state: std.atomic.Value(State) = .init(.started),

    /// The new CPU, first thing in its entry point: true if it may go on,
    /// false if the boot CPU has given up on it (it must halt there).
    pub fn claim(s: *Start) bool {
        return s.state.cmpxchgStrong(.started, .alive, .acq_rel, .acquire) == null;
    }

    /// The boot CPU, at the deadline: true if the CPU is given up on now,
    /// false if it said it is alive first (it is to be waited for).
    pub fn abandon(s: *Start) bool {
        return s.state.cmpxchgStrong(.started, .abandoned, .acq_rel, .acquire) == null;
    }

    /// Whether the CPU has said it runs.
    pub fn alive(s: *const Start) bool {
        return s.state.load(.acquire) == .alive;
    }
};
