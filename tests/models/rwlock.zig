//! Model of the reader-writer lock on several CPUs (`docs/locking.md`):
//! `RwLock.lockShared`, `unlockShared`, `lock` and `unlock` in
//! `src/kernel/sync/rwlock.zig`, which hands the lock over to the threads
//! it wakes: every reader waiting when a writer leaves, else the writer
//! that waited longest.
//!
//! Two readers and two writers each take the lock once and let it go.
//!
//! What must hold: a writer inside is alone, and every thread gets in.
//!
//! Blocking and waking are single actions here, as in `mutex.zig`.

pub const Config = struct {
    /// Looking at the state and taking the lock (or joining a queue) is
    /// one step under the lock's guard. Off: two steps.
    internal_lock: bool = true,
    /// The last reader out hands the lock to a writer waiting. Off: it
    /// only leaves.
    last_reader_hands: bool = true,
};

pub const threads = 4;
const none = threads;
/// Threads 0 and 1 read, 2 and 3 write.
fn isReader(i: u8) bool {
    return i < 2;
}

pub fn Model(comptime cfg: Config) type {
    return struct {
        const Pc = enum(u8) { lock, take, block, asleep, recheck, inside, done };

        pub const State = struct {
            readers: u8 = 0,
            /// Thread number + 1, or 0.
            writer: u8 = 0,
            readers_waiting: u8 = 0,
            round: u8 = 0,
            /// The round each reader waits to move.
            mine: [threads]u8 = @splat(0),
            reader_queue: [threads]bool = @splat(false),
            writers_waiting: u8 = 0,
            writer_queue: [threads]u8 = @splat(none),
            writer_queue_len: u8 = 0,
            pc: [threads]Pc = @splat(.lock),
            blocked: [threads]bool = @splat(false),
            permit: [threads]bool = @splat(false),
        };

        pub const action_count = threads;

        pub fn initial() State {
            return .{};
        }

        fn wake(n: *State, t: u8) void {
            n.permit[t] = true;
            n.blocked[t] = false;
        }

        fn mayEnter(s: *const State, i: u8) bool {
            return if (isReader(i)) s.writer == 0 and s.writers_waiting == 0 else s.writer == 0 and s.readers == 0;
        }

        fn enter(n: *State, i: u8) void {
            if (isReader(i)) n.readers += 1 else n.writer = i + 1;
            n.pc[i] = .inside;
        }

        fn join(n: *State, i: u8) void {
            if (isReader(i)) {
                n.readers_waiting += 1;
                n.mine[i] = n.round;
                n.reader_queue[i] = true;
            } else {
                n.writers_waiting += 1;
                n.writer_queue[n.writer_queue_len] = i;
                n.writer_queue_len += 1;
            }
            n.pc[i] = .block;
        }

        fn handToWriter(n: *State) void {
            if (n.writer_queue_len == 0) return;
            const t = n.writer_queue[0];
            for (0..threads - 1) |k| n.writer_queue[k] = n.writer_queue[k + 1];
            n.writer_queue[threads - 1] = none;
            n.writer_queue_len -= 1;
            n.writers_waiting -= 1;
            n.writer = t + 1;
            wake(n, t);
        }

        pub fn step(s: State, action: usize) ?State {
            const i: u8 = @intCast(action);
            var n = s;
            switch (s.pc[i]) {
                .lock => if (mayEnter(&s, i)) {
                    if (cfg.internal_lock) enter(&n, i) else n.pc[i] = .take;
                } else join(&n, i),
                .take => enter(&n, i),
                .block => if (s.permit[i]) {
                    n.permit[i] = false;
                    n.pc[i] = .recheck;
                } else {
                    n.blocked[i] = true;
                    n.pc[i] = .asleep;
                },
                .asleep => {
                    if (s.blocked[i]) return null;
                    n.permit[i] = false;
                    n.pc[i] = .recheck;
                },
                .recheck => {
                    const in = if (isReader(i)) s.round != s.mine[i] else s.writer == i + 1;
                    n.pc[i] = if (in) .inside else .block;
                },
                .inside => {
                    if (isReader(i)) {
                        n.readers -= 1;
                        if (cfg.last_reader_hands and n.readers == 0 and n.writers_waiting != 0) handToWriter(&n);
                    } else {
                        n.writer = 0;
                        if (n.readers_waiting != 0) {
                            n.readers += n.readers_waiting;
                            n.readers_waiting = 0;
                            n.round +%= 1;
                            for (0..threads) |t| if (n.reader_queue[t]) {
                                n.reader_queue[t] = false;
                                wake(&n, @intCast(t));
                            };
                        } else if (n.writers_waiting != 0) handToWriter(&n);
                    }
                    n.pc[i] = .done;
                },
                .done => return null,
            }
            return n;
        }

        pub fn invariant(s: State) ?[]const u8 {
            var readers: u8 = 0;
            var writers: u8 = 0;
            for (s.pc, 0..) |pc, i| {
                if (pc != .inside) continue;
                if (isReader(@intCast(i))) readers += 1 else {
                    writers += 1;
                    if (cfg.internal_lock and s.writer != i + 1) return "a writer is inside without being the owner";
                }
            }
            if (writers > 1 or (writers == 1 and readers > 0)) return "a writer is inside with another thread";
            return null;
        }

        pub fn finished(s: State) bool {
            for (s.pc) |pc| {
                if (pc != .done) return false;
            }
            return s.writer == 0 and s.readers == 0 and s.writers_waiting == 0 and s.readers_waiting == 0;
        }

        pub fn actionName(action: usize) []const u8 {
            const names = [action_count][]const u8{ "reader 0", "reader 1", "writer 2", "writer 3" };
            return names[action];
        }
    };
}
