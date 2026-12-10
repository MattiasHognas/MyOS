//! A reader-writer lock for kernel code that may block while holding it:
//! any number of readers at once, or one writer.
//!
//! Like `Mutex` it leaves interrupts on, is never taken from an interrupt
//! handler or with a spinlock held, and spins before it sleeps, as
//! Linux's rwsem does (`rwsem_optimistic_spin`), by the mutex's rules
//! (`mutex.spinStart`): a reader while a writer that runs is inside, a
//! writer while a writer that runs or readers are inside; one spinner at
//! a time, none with interrupts off, and it stops when another thread
//! waits for its CPU. A spinner comes in only when nobody waits, so
//! those queued keep their turn. With four threads creating files in
//! myfs, readers of the tree slept 91 000 times waiting for its writers
//! before (2026-12-10, `docs/development.md`). Its
//! state (the readers inside, the writer, who waits) is under a spinlock
//! inside it (`guard`), held for a few instructions; looking at the state
//! and taking the lock, or joining a queue, is one step under it
//! (`tests/models/rwlock.zig`).
//!
//! **Fair both ways.** A reader that comes while a writer waits waits
//! behind it, so readers that keep coming do not keep a writer out; a
//! writer that leaves lets in every reader waiting then, before the next
//! writer, so writers that keep coming do not keep readers out. As with
//! `Mutex`, the lock is handed over: the threads woken are inside before
//! they run (a reader's count is taken for it, a writer is made the
//! owner), and nobody can come in between.
//!
//! Not recursive: a reader that takes it again while a writer waits
//! waits for good (the writer waits for the first hold), so a caller
//! never takes it twice. Locking it for writing twice panics.

const std = @import("std");
const thread = @import("../thread.zig");
const mutex = @import("mutex.zig");
const clock = @import("../clock.zig");
const WaitQueue = @import("wait_queue.zig").WaitQueue;
const spinlock = @import("spinlock.zig");
const SpinLock = spinlock.SpinLock;
const panicFmt = @import("../debug/panic.zig").panicFmt;

const Thread = thread.Thread;

pub const RwLock = struct {
    /// Protects everything below.
    guard: SpinLock = .{ .rank = .condition },
    /// Readers inside.
    readers: u32 = 0,
    /// The writer inside, or null.
    writer: ?*Thread = null,
    /// Readers waiting, and the round of readers let in at once (a
    /// waiting reader is in when it moves).
    readers_waiting: u32 = 0,
    round: u64 = 0,
    reader_queue: WaitQueue = .{},
    writers_waiting: u32 = 0,
    writer_queue: WaitQueue = .{},
    /// A thread spins for the lock (`mutex.spinStart`): one at a time.
    spinner: bool = false,

    /// Take it shared: at once if no writer is inside or waits, else
    /// spinning while the writer inside runs, else sleeping.
    pub fn lockShared(self: *RwLock) void {
        {
            const held = self.guard.acquire();
            defer self.guard.release(held);
            spinlock.assertHeld(1, "locking a reader-writer lock"); // it may sleep
            if (self.readFree()) return;
        }
        if (self.spinShared()) return;
        const held = self.guard.acquire();
        defer self.guard.release(held);
        if (self.readFree()) return;
        self.readers_waiting += 1;
        const mine = self.round;
        // `unlock` counts this reader in before it wakes it.
        while (self.round == mine) self.reader_queue.wait(&self.guard);
    }

    /// In as a reader if no writer is inside or waits; `guard` held.
    fn readFree(self: *RwLock) bool {
        if (self.writer != null or self.writers_waiting != 0) return false;
        self.readers += 1;
        return true;
    }

    /// Wait on this CPU while a writer that runs is inside (and none
    /// waits): it is out in microseconds, before a sleeper could have been
    /// woken. True if this thread is in as a reader.
    fn spinShared(self: *RwLock) bool {
        if (!mutex.spinStart(&self.spinner)) return false;
        defer mutex.spinEnd(&self.spinner);
        const until = clock.rdtsc() +| mutex.spin_cycles;
        while (true) {
            if (@atomicLoad(u32, &self.writers_waiting, .monotonic) != 0) return false;
            if (@atomicLoad(?*Thread, &self.writer, .monotonic)) |w| {
                if (!mutex.running(w)) return false;
            } else {
                const held = self.guard.acquire();
                defer self.guard.release(held);
                return self.readFree();
            }
            if (mutex.spinOver(until)) return false;
            std.atomic.spinLoopHint();
        }
    }

    /// Wait on this CPU while the lock is held, by a writer that runs or by
    /// readers (who are out soon: Linux's rwsem spins on readers for a
    /// while, as here), and nobody waits for it. True if this thread is in
    /// as the writer.
    fn spinWriter(self: *RwLock, me: *Thread) bool {
        if (!mutex.spinStart(&self.spinner)) return false;
        defer mutex.spinEnd(&self.spinner);
        const until = clock.rdtsc() +| mutex.spin_cycles;
        while (true) {
            if (@atomicLoad(u32, &self.writers_waiting, .monotonic) != 0) return false;
            if (@atomicLoad(u32, &self.readers_waiting, .monotonic) != 0) return false;
            if (@atomicLoad(?*Thread, &self.writer, .monotonic)) |w| {
                if (!mutex.running(w)) return false;
            } else if (@atomicLoad(u32, &self.readers, .monotonic) == 0) {
                const held = self.guard.acquire();
                defer self.guard.release(held);
                return self.writeFree(me);
            }
            if (mutex.spinOver(until)) return false;
            std.atomic.spinLoopHint();
        }
    }

    /// In as the writer if nobody is inside; `guard` held.
    fn writeFree(self: *RwLock, me: *Thread) bool {
        if (self.writer != null or self.readers != 0) return false;
        self.writer = me;
        return true;
    }

    /// Take it shared if that needs no wait.
    pub fn tryLockShared(self: *RwLock) bool {
        const held = self.guard.acquire();
        defer self.guard.release(held);
        if (self.writer != null or self.writers_waiting != 0) return false;
        self.readers += 1;
        return true;
    }

    pub fn unlockShared(self: *RwLock) void {
        const held = self.guard.acquire();
        defer self.guard.release(held);
        if (self.readers == 0) panicFmt("rwlock: a reader leaves a lock nobody reads", .{});
        self.readers -= 1;
        if (self.readers == 0 and self.writers_waiting != 0) self.handToWriter();
    }

    /// Take it alone, sleeping while anyone is inside.
    pub fn lock(self: *RwLock) void {
        const me = thread.current();
        {
            const held = self.guard.acquire();
            defer self.guard.release(held);
            spinlock.assertHeld(1, "locking a reader-writer lock");
            if (self.writer == me) panicFmt("rwlock: thread {d} locks a lock it writes already", .{me.id});
            if (self.writeFree(me)) return;
        }
        if (self.spinWriter(me)) return;
        const held = self.guard.acquire();
        defer self.guard.release(held);
        if (self.writeFree(me)) return;
        self.writers_waiting += 1;
        // `unlock` and `unlockShared` make this thread the writer before
        // they wake it.
        while (self.writer != me) self.writer_queue.wait(&self.guard);
    }

    pub fn unlock(self: *RwLock) void {
        const held = self.guard.acquire();
        defer self.guard.release(held);
        const me = thread.current();
        if (self.writer != me) panicFmt("rwlock: thread {d} unlocks a lock it does not write", .{me.id});
        self.writer = null;
        if (self.readers_waiting != 0) {
            // Every reader waiting is in, at once.
            self.readers += self.readers_waiting;
            self.readers_waiting = 0;
            self.round +%= 1;
            _ = self.reader_queue.wakeAll();
        } else if (self.writers_waiting != 0) self.handToWriter();
    }

    /// Under the guard, nobody inside: the writer that waited longest is.
    fn handToWriter(self: *RwLock) void {
        self.writer = self.writer_queue.wakeOne();
        if (self.writer != null) self.writers_waiting -= 1;
    }

    /// Whether the calling thread writes it.
    pub fn heldByMe(self: *RwLock) bool {
        const held = self.guard.acquire();
        defer self.guard.release(held);
        return self.writer == thread.current();
    }
};
