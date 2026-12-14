//! Model checks of the kernel's blocking protocols for several CPUs.
//!
//! Each model (`sleep_wake.zig`, `timeout.zig`, `mutex.zig`, `rwlock.zig`, `request.zig`, `names_grace.zig`, `mount_pin.zig`, `attrs_kept.zig`, `pivot.zig`) describes a
//! protocol as `docs/locking.md` says it works, and is checked here in
//! every order its steps can happen (`tools/modelcheck`). Each rule the
//! protocol depends on can be switched off, and for each there is a test
//! that expects the check to fail then, and how: a model that could not
//! fail would prove nothing.
//!
//! Run with `zig build check-models`.

const std = @import("std");
const testing = std.testing;
const modelcheck = @import("modelcheck");

const sleep_wake = @import("sleep_wake.zig");
const timeout = @import("timeout.zig");
const mutex = @import("mutex.zig");
const request = @import("request.zig");
const rwlock = @import("rwlock.zig");
const names_grace = @import("names_grace.zig");
const mount_pin = @import("mount_pin.zig");
const attrs_kept = @import("attrs_kept.zig");
const pivot = @import("pivot.zig");

/// More than any model here needs; reaching it means a model grew by mistake.
const max_states = 2_000_000;

/// Check `Model` and expect the outcome `want` (null: no failure). On any
/// other outcome, print what was found and the steps that lead to it.
fn expectOutcome(comptime Model: type, want: ?modelcheck.Kind) !void {
    var result = try modelcheck.check(Model, testing.allocator, max_states);
    defer result.deinit();
    if (result.kind() != want) {
        result.dump();
        return error.UnexpectedOutcome;
    }
}

/// As `expectOutcome` for an invariant violation, which must be `message`.
fn expectViolation(comptime Model: type, message: []const u8) !void {
    var result = try modelcheck.check(Model, testing.allocator, max_states);
    defer result.deinit();
    if (result.kind() != .invariant or !std.mem.eql(u8, result.failure.?.message, message)) {
        result.dump();
        return error.UnexpectedOutcome;
    }
}

test "sleep and wake: no wake-up lost, no thread queued twice or on two CPUs" {
    try expectOutcome(sleep_wake.Model(.{}), null);
}

test "sleep and wake: checking the condition outside the lock loses a wake-up" {
    try expectOutcome(sleep_wake.Model(.{ .check_under_lock = false }), .stuck);
}

test "sleep and wake: releasing the scheduler lock before the switch puts a thread on two CPUs" {
    try expectViolation(sleep_wake.Model(.{ .hold_across_switch = false, .wake_idle_in_place = false }), "a thread runs on two CPUs at once");
}

test "sleep and wake: releasing the scheduler lock before the switch strands a thread woken in place" {
    // "Blocked, with a CPU on its stack" means "idling" only because the
    // lock covers the switch. Without that, the waker can find a thread
    // that is just leaving, tell it to carry on, and nobody ever runs it.
    try expectOutcome(sleep_wake.Model(.{ .hold_across_switch = false }), .stuck);
}

test "sleep and wake: without timeouts, waking after releasing the condition's lock is safe too" {
    // A waiter that joined the queue blocks exactly once for it and cannot
    // leave before it is woken, so the waker never finds it gone. With
    // timeouts that is no longer true: see the timeout model.
    try expectOutcome(sleep_wake.Model(.{ .wake_under_lock = false }), null);
}

test "sleep and wake: waking a thread whose CPU idles on its stack as if it had left puts it on two CPUs" {
    try expectViolation(sleep_wake.Model(.{ .wake_idle_in_place = false }), "a thread runs on two CPUs at once");
}

test "timeout: the waiter returns, knows whether it was woken, and is not touched afterwards" {
    try expectOutcome(timeout.Model(.{}), null);
}

test "timeout: a callback the waiter does not wait for touches the waiter after it returned" {
    // The shortest way there ends in a wake of the thread that has gone;
    // a write to the timer in its dead stack frame is a few steps further.
    try expectViolation(timeout.Model(.{ .callback = .unsynchronized }), "a thread was woken after it had gone");
}

test "timeout: one flag set before the wake lets the waiter go while the callback still wakes it" {
    try expectViolation(timeout.Model(.{ .callback = .one_flag_before_wake }), "a thread was woken after it had gone");
}

test "timeout: one flag set after the wake loses the wake-up" {
    try expectOutcome(timeout.Model(.{ .callback = .one_flag_after_wake }), .stuck);
}

test "timeout: waking after releasing the condition's lock wakes a thread that has gone" {
    try expectViolation(timeout.Model(.{ .wake_under_lock = false }), "a thread was woken after it had gone");
}

test "mutex: one owner at a time, and every thread gets in every time, with spinners taking it first and hand-overs asked for" {
    try expectOutcome(mutex.Model(.{}), null);
}

test "mutex: looking and taking in two steps lets two threads in" {
    try expectOutcome(mutex.Model(.{ .internal_lock = false }), .invariant);
}

test "mutex: a woken waiter that looks and joins the queue again in two steps can sleep on a free mutex for good" {
    try expectOutcome(mutex.Model(.{ .requeue_under_lock = false }), .stuck);
}

test "rwlock: a writer is alone inside, and every thread gets in, spinners too" {
    try expectOutcome(rwlock.Model(.{}), null);
}

test "rwlock: looking and taking in two steps lets a writer in with a reader" {
    try expectViolation(rwlock.Model(.{ .internal_lock = false }), "a writer is inside with another thread");
}

test "rwlock: a spinner that gives up and joins a queue without looking again can sleep on a free lock for good" {
    try expectOutcome(rwlock.Model(.{ .recheck_after_spin = false }), .stuck);
}

test "rwlock: a last reader that hands nothing over leaves a writer waiting for good" {
    try expectOutcome(rwlock.Model(.{ .last_reader_hands = false }), .stuck);
}

test "request: ended once or cancelled once, and not touched after its submitter returned" {
    try expectOutcome(request.Model(.{}), null);
}

test "request: marked ended before its callback, it is used after its submitter returned" {
    try expectViolation(request.Model(.{ .states = .ended_at_once }), "the ender used the request after the submitter had returned");
}

test "names' grace period: no entry is read after it was freed" {
    try expectOutcome(names_grace.Model(.{}), null);
}

test "names' grace period: a release store taking an entry out lets synchronize free it under a lookup" {
    // The store waits in the writer's store buffer while `synchronize`
    // reads an even count; a lookup begins, still finds the entry, and
    // reads it freed: what the host test "lookups on several threads"
    // hit in about one run of 40 before the store was made an `xchg`.
    try expectViolation(names_grace.Model(.{ .unlink_seq_cst = false }), "a lookup read an entry after it was freed");
}

test "names' grace period: a read section begun with a plain store is not seen by synchronize" {
    try expectViolation(names_grace.Model(.{ .begin_rmw = false }), "a lookup read an entry after it was freed");
}

test "mount hold: a filesystem is never used after its unmount took it apart" {
    try expectOutcome(mount_pin.Model(.{}), null);
}

test "mount hold: a count put up with a plain store is not seen by the unmount" {
    // The count waits in the walker's store buffer while it finds the slot
    // live again and the unmount reads 0.
    try expectViolation(mount_pin.Model(.{ .count_locked = false }), "a walk used the filesystem after it was taken apart");
}

test "mount hold: a slot closed with a plain store is still live to a walk that counted itself" {
    try expectViolation(mount_pin.Model(.{ .close_locked = false }), "a walk used the filesystem after it was taken apart");
}

test "mount hold: a walk that does not look again after counting itself is unmounted under" {
    try expectViolation(mount_pin.Model(.{ .look_again = false }), "a walk used the filesystem after it was taken apart");
}

test "directories' bits kept: a lookup takes one walk's two words, and a walk is decided by what the directory had while it walked" {
    try expectOutcome(attrs_kept.Model(.{}), null);
}

test "directories' bits kept: a first word not made none before the second is written lets a lookup pair it with another walk's owner" {
    // The old first word read, the new owner written and read, the old
    // first word read again: it did not change.
    try expectViolation(attrs_kept.Model(.{ .zero_first = false }), "a lookup took two words no walk wrote together");
}

test "directories' bits kept: a lookup that does not read the first word again takes whatever owner is there" {
    try expectViolation(attrs_kept.Model(.{ .reread = false }), "a lookup took two words no walk wrote together");
}

test "directories' bits kept: a stamp read after the filesystem was asked keeps what a change replaced" {
    // Asked before the change, stamped after it: right for ever after.
    try expectViolation(attrs_kept.Model(.{ .stamp_before_asking = false }), "a walk was decided by what a change replaced before the walk began");
}

test "directories' bits kept: what is asked while a change is in progress is not to be kept" {
    // The count is up and the change not made: the old bits, stamped with
    // the new count.
    try expectViolation(attrs_kept.Model(.{ .look_at_changing = false }), "a walk was decided by what a change replaced before the walk began");
}

test "directories' bits kept: a change made before the count goes up is not seen by a walk between the two" {
    try expectViolation(attrs_kept.Model(.{ .count_before_change = false }), "a walk was decided by what a change replaced before the walk began");
}

test "directories' bits kept: writers that do not take turns leave one walk's bits with another's owner" {
    try expectOutcome(attrs_kept.Model(.{ .writers_take_turns = false }), .invariant);
}

test "pivot_root for a table's processes: every process and a child made meanwhile get the new root, and no walk finds nothing" {
    try expectOutcome(pivot.Model(.{}), null);
}

test "pivot_root for a table's processes: a narrowing that does not wait for the pivot leaves its process the old root" {
    // (Its walks find nothing either, the shorter way to see it.)
    try expectOutcome(pivot.Model(.{ .narrowing_gated = false }), .invariant);
}

test "pivot_root for a table's processes: a child given the view read when its fork began keeps the old root" {
    try expectViolation(pivot.Model(.{ .fork_looks_again = false }), "a child made beside the pivot kept the old root");
}

test "pivot_root for a table's processes: a walk by the old root that is not made again finds nothing once its mounts left" {
    try expectViolation(pivot.Model(.{ .walk_again = false }), "a walk found nothing where both roots have the name");
}

test "pivot_root for a table's processes: the old root's mounts taken out before the processes have their views, a walk finds nothing" {
    try expectViolation(pivot.Model(.{ .leave_last = false }), "a walk found nothing where both roots have the name");
}
