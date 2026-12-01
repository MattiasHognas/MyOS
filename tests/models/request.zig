//! Model of a request that ends in a callback while its submitter may
//! give up on it (`src/kernel/io_core.zig`, "Lifetime"; `io.Waiter.waitAlone`):
//! a request no queue holds, ended by another CPU (an interrupt, another
//! object's change) with a compare-and-swap, and cancelled the same way
//! by its submitter when its time runs out or a signal comes.
//!
//! The request lives in the submitter's stack frame; when the submitter
//! returns the frame is gone and the thread may exit.
//!
//! What must hold: the submitter always returns; it says "ended" exactly
//! when the ender won (so a result is taken once, or not at all); and the
//! ender neither touches the request nor wakes the thread after the
//! submitter has gone.

pub const Config = struct {
    /// How the ender says it is done with the request.
    states: enum {
        /// `ending` at the compare-and-swap, `ended` after the callback;
        /// a submitter that finds it ending waits for ended.
        ending_then_ended,
        /// `ended` at the compare-and-swap: the submitter sees it over
        /// while the callback still runs.
        ended_at_once,
    } = .ending_then_ended,
};

pub fn Model(comptime cfg: Config) type {
    return struct {
        const Pc = enum(u8) { loop, block, asleep, cancel, wait_over, leave, done };
        const Req = enum(u8) { queued, ending, ended, cancelled };
        const EnderPc = enum(u8) { idle, callback, wake, mark, end };
        const Outcome = enum(u8) { none, ended, gave_up };

        pub const State = struct {
            pc: Pc = .loop,
            req: Req = .queued,
            blocked: bool = false,
            permit: bool = false,
            /// Its time ran out (or a signal came): it stops waiting.
            give_up: bool = false,
            outcome: Outcome = .none,
            frame_alive: bool = true,
            thread_alive: bool = true,
            ender: EnderPc = .idle,
            /// The ender won the race (its compare-and-swap succeeded).
            ender_won: bool = false,
            touched_dead_frame: bool = false,
            touched_dead_thread: bool = false,
        };

        /// The submitter, the ender, the timeout (or signal), the ender
        /// never coming.
        pub const action_count = 4;

        pub fn initial() State {
            return .{};
        }

        fn wake(n: *State) void {
            if (!n.thread_alive) n.touched_dead_thread = true;
            n.permit = true;
            n.blocked = false;
        }

        fn touch(n: *State) void {
            if (!n.frame_alive) n.touched_dead_frame = true;
        }

        fn over(r: Req) bool {
            return r == .ended or r == .cancelled;
        }

        fn submitter(s: State) ?State {
            var n = s;
            switch (s.pc) {
                .loop => n.pc = if (s.req == .queued and !s.give_up) .block else .cancel,
                .block => if (s.permit) {
                    n.permit = false;
                    n.pc = .loop;
                } else {
                    n.blocked = true;
                    n.pc = .asleep;
                },
                .asleep => {
                    if (s.blocked) return null;
                    n.permit = false;
                    n.pc = .loop;
                },
                // `cancelAlone`: a compare-and-swap from queued.
                .cancel => if (s.req == .queued) {
                    n.req = .cancelled;
                    n.outcome = .gave_up;
                    n.pc = .leave;
                } else {
                    n.outcome = .ended;
                    n.pc = .wait_over;
                },
                // `waitOver`.
                .wait_over => {
                    if (!over(s.req)) return null;
                    n.pc = .leave;
                },
                .leave => {
                    n.frame_alive = false;
                    n.thread_alive = false;
                    n.pc = .done;
                },
                .done => return null,
            }
            return n;
        }

        fn ender(s: State) ?State {
            var n = s;
            switch (s.ender) {
                // `endAlone`: a compare-and-swap from queued.
                .idle => {
                    if (s.req != .queued) {
                        n.ender = .end;
                        return n;
                    }
                    touch(&n);
                    n.req = if (cfg.states == .ended_at_once) .ended else .ending;
                    n.ender_won = true;
                    n.ender = .callback;
                },
                // The callback reads the request (the thread to wake) ...
                .callback => {
                    touch(&n);
                    n.ender = .wake;
                },
                // ... and wakes it.
                .wake => {
                    wake(&n);
                    n.ender = .mark;
                },
                // `ended`, the last touch.
                .mark => {
                    if (cfg.states == .ending_then_ended) {
                        touch(&n);
                        n.req = .ended;
                    }
                    n.ender = .end;
                },
                .end => return null,
            }
            return n;
        }

        pub fn step(s: State, action: usize) ?State {
            var n = s;
            switch (action) {
                0 => return submitter(s),
                1 => return ender(s),
                2 => {
                    if (s.give_up) return null;
                    n.give_up = true;
                    // The timer wakes it (its own rules: `timeout.zig`).
                    if (s.thread_alive) {
                        n.permit = true;
                        n.blocked = false;
                    }
                    return n;
                },
                else => {
                    if (s.ender != .idle) return null;
                    n.ender = .end; // never comes: only giving up ends the wait
                    return n;
                },
            }
        }

        pub fn invariant(s: State) ?[]const u8 {
            if (s.touched_dead_frame) return "the ender used the request after the submitter had returned";
            if (s.touched_dead_thread) return "a thread was woken after it had gone";
            if (s.pc == .done and (s.outcome == .ended) != s.ender_won) return "the submitter's result does not say whether the request ended";
            return null;
        }

        pub fn finished(s: State) bool {
            return s.pc == .done and s.ender == .end;
        }

        pub fn actionName(action: usize) []const u8 {
            const names = [action_count][]const u8{ "submitter", "ender", "timeout or signal", "ender never comes" };
            return names[action];
        }
    };
}
