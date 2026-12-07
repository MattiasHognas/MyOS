//! Model of holding a mount against its unmount on x86
//! (`src/kernel/vfs.zig`, "Mounts"; `pin`, `unpin`, `unmount`): a path
//! walk takes a hold of the mount it uses by counting itself on its own
//! CPU's count, with no lock and no write to memory other CPUs write,
//! while another CPU unmounts.
//!
//! The walker (`pin`): looks at the slot's state (not live: no hold);
//! its CPU's count up by one; the state looked at again (not live: the
//! count down again, no hold); then it uses the filesystem, and lets go
//! (the count down). The unmounter (`unmount`): the state from live to
//! closed; the walker's CPU's count read; not 0: the state live again,
//! and the unmount has failed (`Busy`); 0: the filesystem is taken apart.
//! The unmounter tries twice, so that a failed unmount followed by
//! another is covered, and the walker walks twice.
//!
//! Memory is x86's, as in `names_grace.zig`: each CPU's plain stores wait
//! in its store buffer (one store deep here), its later loads of other
//! addresses can go first, and a locked instruction (`lock xadd`, `lock
//! cmpxchg`, `xchg`) empties the buffer first. Emptying a buffer is an
//! action of its own.
//!
//! What must hold: the filesystem is never used after it was taken apart.
//!
//! The rules under test can be switched off one by one (`Config`), to show
//! that the model notices.

pub const Config = struct {
    /// The hold's count goes up with a locked instruction (`fetchAdd`, a
    /// `lock xadd`). Off: a plain store, which waits in the store buffer
    /// while the walker looks at the state again.
    count_locked: bool = true,
    /// The unmounter closes the slot with a locked instruction (a `lock
    /// cmpxchg`). Off: a plain store, which waits in the store buffer
    /// while the unmounter reads the count.
    close_locked: bool = true,
    /// The walker looks at the state again after its count went up. Off:
    /// only before.
    look_again: bool = true,
};

const walks = 2;
const unmounts = 2;

const live: u8 = 1;
const closed: u8 = 0;

pub fn Model(comptime cfg: Config) type {
    return struct {
        const WalkerPc = enum(u8) { look, count, look_again, back_off, use, let_go, done };
        const UnmounterPc = enum(u8) { close, read_count, reopen, take_apart, done };

        pub const State = struct {
            /// The slot's state and the walker's CPU's count, as memory
            /// has them.
            state: u8 = live,
            count: u8 = 0,
            taken_apart: bool = false,

            walker: WalkerPc = .look,
            /// The walker's store buffer: the count's new value, if any.
            walker_buffered: bool = false,
            walker_buffer: u8 = 0,
            walks_done: u8 = 0,

            unmounter: UnmounterPc = .close,
            /// The unmounter's store buffer: the state's new value, if any.
            unmounter_buffered: bool = false,
            unmounter_buffer: u8 = 0,
            unmounts_done: u8 = 0,

            used_after: bool = false,
        };

        /// The walker, the unmounter, the walker's buffer emptied, the
        /// unmounter's buffer emptied.
        pub const action_count = 4;

        pub fn initial() State {
            return .{};
        }

        /// The count as the walker sees it (its own buffered store first).
        fn walkerCount(s: State) u8 {
            return if (s.walker_buffered) s.walker_buffer else s.count;
        }

        fn drainWalker(n: *State) void {
            if (n.walker_buffered) n.count = n.walker_buffer;
            n.walker_buffered = false;
        }

        /// The state as the unmounter sees it.
        fn unmounterState(s: State) u8 {
            return if (s.unmounter_buffered) s.unmounter_buffer else s.state;
        }

        fn drainUnmounter(n: *State) void {
            if (n.unmounter_buffered) n.state = n.unmounter_buffer;
            n.unmounter_buffered = false;
        }

        /// The walker's count becomes `value`: a locked instruction, or
        /// (with the rule off) a plain store. False if the plain store
        /// has to wait for the buffer.
        fn setCount(n: *State, value: u8) bool {
            if (cfg.count_locked) {
                drainWalker(n);
                n.count = value;
                return true;
            }
            if (n.walker_buffered) return false; // one store deep
            n.walker_buffer = value;
            n.walker_buffered = true;
            return true;
        }

        fn nextWalk(n: *State) void {
            n.walks_done += 1;
            n.walker = if (n.walks_done == walks) .done else .look;
        }

        fn walker(s: State) ?State {
            var n = s;
            switch (s.walker) {
                // The state as memory has it: the walker has no store of it.
                .look => {
                    if (s.state == live) n.walker = .count else nextWalk(&n);
                },
                .count => {
                    if (!setCount(&n, walkerCount(s) + 1)) return null;
                    n.walker = if (cfg.look_again) .look_again else .use;
                },
                .look_again => n.walker = if (s.state == live) .use else .back_off,
                .back_off => {
                    if (!setCount(&n, walkerCount(s) - 1)) return null;
                    nextWalk(&n);
                },
                .use => {
                    if (s.taken_apart) n.used_after = true;
                    n.walker = .let_go;
                },
                .let_go => {
                    if (!setCount(&n, walkerCount(s) - 1)) return null;
                    nextWalk(&n);
                },
                .done => return null,
            }
            return n;
        }

        fn nextUnmount(n: *State) void {
            n.unmounts_done += 1;
            n.unmounter = if (n.unmounts_done == unmounts) .done else .close;
        }

        fn unmounter(s: State) ?State {
            var n = s;
            switch (s.unmounter) {
                .close => {
                    if (cfg.close_locked) {
                        drainUnmounter(&n);
                        n.state = closed;
                    } else {
                        if (s.unmounter_buffered) return null;
                        n.unmounter_buffer = closed;
                        n.unmounter_buffered = true;
                    }
                    n.unmounter = .read_count;
                },
                // The count as memory has it: the unmounter has no store
                // of it.
                .read_count => n.unmounter = if (s.count == 0) .take_apart else .reopen,
                // Busy: live again (a locked store), and perhaps again.
                .reopen => {
                    drainUnmounter(&n);
                    n.state = live;
                    nextUnmount(&n);
                },
                .take_apart => {
                    n.taken_apart = true;
                    n.unmounter = .done;
                },
                .done => return null,
            }
            return n;
        }

        pub fn step(s: State, action: usize) ?State {
            var n = s;
            switch (action) {
                0 => return walker(s),
                1 => return unmounter(s),
                2 => {
                    if (!s.walker_buffered) return null;
                    drainWalker(&n);
                },
                else => {
                    if (!s.unmounter_buffered) return null;
                    drainUnmounter(&n);
                },
            }
            return n;
        }

        pub fn invariant(s: State) ?[]const u8 {
            if (s.used_after) return "a walk used the filesystem after it was taken apart";
            return null;
        }

        pub fn finished(s: State) bool {
            return s.walker == .done and s.unmounter == .done and !s.walker_buffered and !s.unmounter_buffered;
        }

        pub fn actionName(action: usize) []const u8 {
            const names = [action_count][]const u8{ "walker", "unmounter", "walker's store buffer empties", "unmounter's store buffer empties" };
            return names[action];
        }
    };
}
