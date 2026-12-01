//! A reader-writer lock for kernel code that may block while holding it:
//! any number of readers at once, or one writer.
//!
//! Like `Mutex` it sleeps instead of spinning, leaves interrupts on, and
//! is never taken from an interrupt handler or with a spinlock held. Its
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

const thread = @import("../thread.zig");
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

    /// Take it shared, sleeping while a writer is inside or waits.
    pub fn lockShared(self: *RwLock) void {
        const held = self.guard.acquire();
        defer self.guard.release(held);
        spinlock.assertHeld(1, "locking a reader-writer lock"); // it may sleep
        if (self.writer == null and self.writers_waiting == 0) {
            self.readers += 1;
            return;
        }
        self.readers_waiting += 1;
        const mine = self.round;
        // `unlock` counts this reader in before it wakes it.
        while (self.round == mine) self.reader_queue.wait(&self.guard);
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
        const held = self.guard.acquire();
        defer self.guard.release(held);
        spinlock.assertHeld(1, "locking a reader-writer lock");
        const me = thread.current();
        if (self.writer == me) panicFmt("rwlock: thread {d} locks a lock it writes already", .{me.id});
        if (self.writer == null and self.readers == 0) {
            self.writer = me;
            return;
        }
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
