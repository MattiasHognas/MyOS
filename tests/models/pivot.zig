//! Model of `pivot_root` for every process of a mount table
//! (`src/kernel/process.zig`, `pivotBegin` and `pivotEnd`;
//! `src/kernel/vfs.zig`, `pivotBind` and `pivotLeave`;
//! `src/kernel/view.zig`, `gate`): one process pivots the table while
//! another process of it, with three threads, walks a path, makes a
//! child and narrows its view.
//!
//! A view is never changed: a process has the root its view has, and gets
//! another root by getting another view. The pivot, with the gate held:
//! notes the views the table's processes have that have the old root
//! (`pivotNote`, under the process tree's lock, one step here), and makes
//! one with the new root from each; mounts the old root below the new one
//! (`pivotBind`: the table has both then); gives every process that has a
//! view it noted the one made from it (`pivotPut`, under the tree's lock,
//! one step); takes the old root's mounts out of the table (`pivotLeave`);
//! lets the gate go.
//!
//! The other process's threads. The walker (`syscall.zig`,
//! `Path.fromWalk`): reads its process's view, then looks in the table
//! for a name both roots have, by that view's root; if it finds nothing
//! and the view is its process's no more, it walks again. Twice. The
//! one that forks (`forkProcess`): reads the view for the child, and as
//! the child becomes one of the processes (under the tree's lock) looks
//! again and gives it the view the parent has then (`forkFsStands`). The
//! one that narrows (`narrowAll`): takes the gate, puts a view made from
//! its process's in its place, lets the gate go.
//!
//! What must hold: no walk finds nothing (the name is in the old root and
//! in the new one), and once all have ended, the process and its child
//! have the new root.
//!
//! The rules under test can be switched off one by one (`Config`), to show
//! that the model notices.

pub const Config = struct {
    /// A narrowing takes the gate a pivot holds. Off: it puts its view
    /// in between the pivot's look and its giving, and the pivot, which
    /// made nothing from that view, leaves the process its old root.
    narrowing_gated: bool = true,
    /// A child gets the view its parent has as it becomes one of the
    /// processes. Off: the one read when the fork began, which the pivot
    /// replaced in the parent meanwhile and did not find in the child.
    fork_looks_again: bool = true,
    /// A walk that found nothing by a view that is its process's no more
    /// is made again. Off: it says there is nothing.
    walk_again: bool = true,
    /// The old root's mounts leave the table after every process was
    /// given its view. Off: before, and a walk by the view its process
    /// still has finds nothing.
    leave_last: bool = true,
};

const walks = 2;

/// A view, by what it is made of: the root it has, and whether it was
/// narrowed.
const View = packed struct(u8) {
    new_root: bool = false,
    narrowed: bool = false,
    _: u6 = 0,
};

pub fn Model(comptime cfg: Config) type {
    return struct {
        const PivotPc = enum(u8) { gate, note, bind, first, second, ungate, done };
        const WalkerPc = enum(u8) { read, look, done };
        const ForkPc = enum(u8) { read, link, done };
        const NarrowPc = enum(u8) { gate, put, done };

        pub const State = struct {
            /// The table: the old root's mounts where the old root names
            /// them, and the old root below the new one. (The new root's
            /// mount is where it is all along.)
            old_there: bool = true,
            bound: bool = false,
            /// Who holds the gate: 0 none, 1 the pivot, 2 the narrowing.
            gate: u8 = 0,

            /// The process's view, and its child's once it is one of the
            /// processes.
            view: View = .{},
            child: bool = false,
            child_view: View = .{},

            pivot: PivotPc = .gate,
            /// The views the pivot noted: the plain one, the narrowed one.
            noted_plain: bool = false,
            noted_narrowed: bool = false,

            walker: WalkerPc = .read,
            walker_view: View = .{},
            walks_done: u8 = 0,
            lost: bool = false,

            fork: ForkPc = .read,
            fork_view: View = .{},

            narrow: NarrowPc = .gate,
        };

        /// The pivot, the walker, the fork, the narrowing.
        pub const action_count = 4;

        pub fn initial() State {
            return .{};
        }

        fn noted(s: State, v: View) bool {
            if (v.new_root) return false;
            return if (v.narrowed) s.noted_narrowed else s.noted_plain;
        }

        /// `pivotPut` for one process.
        fn put(s: State, v: *View) void {
            if (noted(s, v.*)) v.new_root = true;
        }

        fn give(n: *State) void {
            put(n.*, &n.view);
            if (n.child) put(n.*, &n.child_view);
        }

        fn pivot(s: State) ?State {
            var n = s;
            switch (s.pivot) {
                .gate => {
                    if (s.gate != 0) return null;
                    n.gate = 1;
                    n.pivot = .note;
                },
                .note => {
                    for ([_]View{ s.view, s.child_view }, 0..) |v, i| {
                        if (i == 1 and !s.child) continue;
                        if (v.new_root) continue;
                        if (v.narrowed) n.noted_narrowed = true else n.noted_plain = true;
                    }
                    n.pivot = .bind;
                },
                .bind => {
                    n.bound = true;
                    n.pivot = .first;
                },
                .first => {
                    if (cfg.leave_last) give(&n) else n.old_there = false;
                    n.pivot = .second;
                },
                .second => {
                    if (cfg.leave_last) n.old_there = false else give(&n);
                    n.pivot = .ungate;
                },
                .ungate => {
                    n.gate = 0;
                    n.pivot = .done;
                },
                .done => return null,
            }
            return n;
        }

        fn walker(s: State) ?State {
            var n = s;
            switch (s.walker) {
                .read => {
                    n.walker_view = s.view;
                    n.walker = .look;
                },
                .look => {
                    // By the new root the name is in the new root's
                    // mount; by the old one, in the old root's.
                    const found = s.walker_view.new_root or s.old_there;
                    if (!found and cfg.walk_again and s.walker_view != s.view) {
                        n.walker = .read;
                        return n;
                    }
                    if (!found) n.lost = true;
                    n.walks_done += 1;
                    n.walker = if (n.walks_done == walks) .done else .read;
                },
                .done => return null,
            }
            return n;
        }

        fn fork(s: State) ?State {
            var n = s;
            switch (s.fork) {
                .read => {
                    n.fork_view = s.view;
                    n.fork = .link;
                },
                .link => {
                    n.child = true;
                    n.child_view = if (cfg.fork_looks_again) s.view else s.fork_view;
                    n.fork = .done;
                },
                .done => return null,
            }
            return n;
        }

        fn narrow(s: State) ?State {
            var n = s;
            switch (s.narrow) {
                .gate => {
                    if (cfg.narrowing_gated) {
                        if (s.gate != 0) return null;
                        n.gate = 2;
                    }
                    n.narrow = .put;
                },
                .put => {
                    // (Read and put under the lock a pivot gives views
                    // under: one step.)
                    n.view.narrowed = true;
                    if (cfg.narrowing_gated) n.gate = 0;
                    n.narrow = .done;
                },
                .done => return null,
            }
            return n;
        }

        pub fn step(s: State, action: usize) ?State {
            return switch (action) {
                0 => pivot(s),
                1 => walker(s),
                2 => fork(s),
                else => narrow(s),
            };
        }

        pub fn invariant(s: State) ?[]const u8 {
            if (s.lost) return "a walk found nothing where both roots have the name";
            if (finished(s)) {
                if (!s.view.new_root) return "a process of the table kept the old root";
                if (!s.child_view.new_root) return "a child made beside the pivot kept the old root";
            }
            return null;
        }

        pub fn finished(s: State) bool {
            return s.pivot == .done and s.walker == .done and s.fork == .done and s.narrow == .done;
        }

        pub fn actionName(action: usize) []const u8 {
            const names = [action_count][]const u8{ "pivot", "walker", "fork", "narrowing" };
            return names[action];
        }
    };
}
