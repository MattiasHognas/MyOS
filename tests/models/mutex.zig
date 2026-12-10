//! Model of the mutex on several CPUs (`docs/locking.md`): `Mutex.lock` and
//! `unlock` in `src/kernel/sync/mutex.zig`, which leaves the mutex free at
//! `unlock` and wakes the longest waiter to take it, lets a thread that
//! comes first (spinning, or just arriving) take it before, and hands it
//! over to a woken waiter that has waited long and asked for it.
//!
//! Three threads each take the mutex twice and release it.
//!
//! What must hold: at most one thread is inside at a time, it is the one
//! the mutex names as its owner, and every thread gets in every time (no
//! wake-up lost, nobody left asleep on a free mutex).
//!
//! Blocking and waking are single actions here; `sleep_wake.zig` models
//! what is inside them. Each thread has two actions: the second is the
//! other choice where the code has one (a spinner gives up and sleeps, as
//! it does at once when another thread spins, or one waits for its CPU; a
//! woken waiter that loses the mutex again has waited long, and asks for
//! it to be handed over).

pub const Config = struct {
    /// `lock` looks at the owner and takes the mutex (or joins the waiters)
    /// under the mutex's internal spinlock. Off: it looks, then acts, as
    /// is enough on one CPU with interrupts off.
    internal_lock: bool = true,
    /// A woken waiter that finds the mutex taken again looks and joins the
    /// queue again in one step under the internal spinlock. Off: it looks,
    /// then joins, and an `unlock` in between wakes nobody.
    requeue_under_lock: bool = true,
};

pub const threads = 3;
const rounds = 2;
const none = threads;

pub fn Model(comptime cfg: Config) type {
    return struct {
        const Pc = enum(u8) { lock, take, spin, sleep, join, block, asleep, inside, done };

        pub const State = struct {
            /// Thread number + 1, or 0 for nobody.
            owner: u8 = 0,
            handoff: bool = false,
            queue: [threads]u8 = @splat(none),
            queue_len: u8 = 0,
            pc: [threads]Pc = @splat(.lock),
            blocked: [threads]bool = @splat(false),
            permit: [threads]bool = @splat(false),
            /// Woken at least once in this `lock`: joins at the head.
            woken: [threads]bool = @splat(false),
            /// It chose to ask for the hand-over when it joins (`.join`).
            asks: [threads]bool = @splat(false),
            left: [threads]u8 = @splat(rounds),
        };

        pub const action_count = 2 * threads;

        pub fn initial() State {
            return .{};
        }

        fn join(n: *State, i: u8, first: bool) void {
            if (first) {
                var k: usize = n.queue_len;
                while (k > 0) : (k -= 1) n.queue[k] = n.queue[k - 1];
                n.queue[0] = i;
            } else n.queue[n.queue_len] = i;
            n.queue_len += 1;
            n.pc[i] = .block;
        }

        fn popFirst(n: *State) ?u8 {
            if (n.queue_len == 0) return null;
            const t = n.queue[0];
            for (0..threads - 1) |k| n.queue[k] = n.queue[k + 1];
            n.queue[threads - 1] = none;
            n.queue_len -= 1;
            n.permit[t] = true;
            n.blocked[t] = false;
            return t;
        }

        fn enter(n: *State, i: u8) void {
            n.owner = i + 1;
            n.pc[i] = .inside;
            n.woken[i] = false;
        }

        /// The sleeping part of `lock` (`Mutex.sleepFor`), under the lock.
        fn sleepStep(s: State, n: *State, i: u8, other: bool) void {
            if (s.owner == i + 1) return enter(n, i); // handed over
            if (s.owner == 0) {
                n.handoff = false;
                return enter(n, i);
            }
            const asks = other and s.woken[i];
            if (!cfg.requeue_under_lock and s.woken[i]) {
                n.asks[i] = asks;
                n.pc[i] = .join;
                return;
            }
            if (asks) n.handoff = true;
            join(n, i, s.woken[i]);
        }

        pub fn step(s: State, action: usize) ?State {
            const i: u8 = @intCast(action % threads);
            const other = action >= threads;
            var n = s;
            switch (s.pc[i]) {
                .lock => {
                    if (other) return null;
                    if (s.owner == 0 and !s.handoff) {
                        if (cfg.internal_lock) enter(&n, i) else n.pc[i] = .take;
                    } else n.pc[i] = .spin;
                },
                .take => {
                    if (other) return null;
                    enter(&n, i);
                },
                .spin => if (other) {
                    n.pc[i] = .sleep; // gives up
                } else {
                    if (s.owner == 0 and !s.handoff) enter(&n, i) else return null;
                },
                .sleep => sleepStep(s, &n, i, other),
                .join => {
                    if (other) return null;
                    if (s.asks[i]) n.handoff = true;
                    join(&n, i, true);
                },
                .block => {
                    if (other) return null;
                    if (s.permit[i]) {
                        n.permit[i] = false;
                        n.woken[i] = true;
                        n.pc[i] = .sleep;
                    } else {
                        n.blocked[i] = true;
                        n.pc[i] = .asleep;
                    }
                },
                .asleep => {
                    if (other or s.blocked[i]) return null;
                    n.permit[i] = false;
                    n.woken[i] = true;
                    n.pc[i] = .sleep;
                },
                // unlock, under the internal lock: handed to the head of
                // the queue if it asked, else left free and the head woken.
                .inside => {
                    if (other) return null;
                    if (s.handoff) {
                        n.handoff = false;
                        n.owner = if (popFirst(&n)) |t| t + 1 else 0;
                    } else {
                        n.owner = 0;
                        _ = popFirst(&n);
                    }
                    n.left[i] -= 1;
                    n.pc[i] = if (n.left[i] == 0) .done else .lock;
                },
                .done => return null,
            }
            return n;
        }

        pub fn invariant(s: State) ?[]const u8 {
            var inside: u8 = 0;
            for (s.pc, 0..) |pc, i| {
                if (pc != .inside) continue;
                inside += 1;
                if (s.owner != i + 1) return "a thread is inside without being the owner";
            }
            if (inside > 1) return "two threads are inside at once";
            return null;
        }

        pub fn finished(s: State) bool {
            for (s.pc) |pc| {
                if (pc != .done) return false;
            }
            return s.owner == 0 and s.queue_len == 0;
        }

        pub fn actionName(action: usize) []const u8 {
            const names = [action_count][]const u8{ "thread 0", "thread 1", "thread 2", "thread 0 (other choice)", "thread 1 (other choice)", "thread 2 (other choice)" };
            return names[action];
        }
    };
}
