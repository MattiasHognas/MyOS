//! Model of what the VFS keeps of a directory's permission bits and owner
//! with its entry in the cache of names (`src/kernel/dirattrs.zig`,
//! `names_core.zig`'s `attrsOf` and `setAttrs`, `vfs.zig`'s `searchable`
//! and `attrsChange`): walks that ask the filesystem and keep what it
//! said, a walk that is decided by what is kept, and changes of the bits
//! and of the owner beside them.
//!
//! The directory is given new bits (`chmod`), then a new owner (`chown`):
//! three states, each a pair of bits and owner, and a fourth pair, the old
//! bits with the new owner, that it never has. A change counts itself in,
//! puts the machine's count of such changes up, is made by the
//! filesystem, and counts itself out. Two walks fill: each reads the
//! count (its stamp), looks whether a change is in progress (then it
//! keeps nothing), asks the filesystem, and, under the lock of the
//! entry's group, writes the two words unless what is there is as new:
//! the first word (bits and stamp) made none, the second (owner) written,
//! then the first. One walk reads: the first word, the second, the first
//! again (given up if it changed), and then the count: it is decided by
//! the pair if the count is still the stamp.
//!
//! Every step is one read or one write of memory, in one order for all
//! (the words and the counts are written with locked instructions in the
//! kernel, `seq_cst`, and x86 lets no load see a store out of order).
//!
//! What must hold:
//!
//! - the two words a lookup takes are a pair some walk wrote (`find`'s
//!   promise, whatever its caller does with them);
//! - a walk decided by what is kept is decided by a pair the directory
//!   had at some moment between that walk's beginning and its end: never
//!   by the pair it never had, and never by one a change replaced before
//!   the walk began.
//!
//! The rules under test can be switched off one by one (`Config`), to show
//! that the model notices.

pub const Config = struct {
    /// A writer makes the first word none before it writes the second.
    /// Off: a lookup can read the old first word, the new second, and
    /// the old first again.
    zero_first: bool = true,
    /// A lookup reads the first word again after the second. Off: it
    /// takes whatever second word is there.
    reread: bool = true,
    /// A walk that fills reads the count before it asks the filesystem.
    /// Off: after, so what it was told before a change is stamped as if
    /// read after it.
    stamp_before_asking: bool = true,
    /// A walk that fills keeps nothing if a change is in progress when it
    /// has read the count. Off: what it is told before the change is made
    /// is stamped with the count the change already put up.
    look_at_changing: bool = true,
    /// A change puts the count up before the filesystem makes it. Off:
    /// after, and what is kept still counts as right between the two.
    count_before_change: bool = true,
    /// The writers of an entry's words take turns (the group's lock).
    /// Off: two walks' words are interleaved.
    writers_take_turns: bool = true,
};

/// The directory's states: its bits (0 old, 1 new) and its owner.
const State3 = struct { mode: u8, owner: u8 };
const states = [3]State3{ .{ .mode = 0, .owner = 0 }, .{ .mode = 1, .owner = 0 }, .{ .mode = 1, .owner = 1 } };

/// The first word: bits and stamp; stamp 0: none.
const Word = struct { mode: u8 = 0, stamp: u8 = 0 };

pub fn Model(comptime cfg: Config) type {
    return struct {
        const ChangerPc = enum(u8) { count_in, step_a, step_b, count_out, done };
        const FillerPc = enum(u8) { stamp, look, ask, stamp_late, lock, older, zero, owner, word, unlock, done };
        const ReaderPc = enum(u8) { begin, first, second, again, count, done };

        const Filler = struct {
            pc: FillerPc = .stamp,
            stamp: u8 = 0,
            /// The state the filesystem told it.
            got: u8 = 0,
            wrote: bool = false,
        };

        pub const State = struct {
            /// The count of changes begun, and those in progress.
            gen: u8 = 1,
            changing: u8 = 0,
            /// The directory's state in its filesystem.
            fs: u8 = 0,
            /// The entry's two words, and its group's lock.
            word: Word = .{},
            owner: u8 = 0,
            locked: bool = false,

            changer: ChangerPc = .count_in,
            /// The change being made: 0 (the bits), 1 (the owner).
            change: u8 = 0,
            fillers: [2]Filler = .{ .{}, .{} },

            reader: ReaderPc = .begin,
            /// The directory's state when the reading walk began.
            began_at: u8 = 0,
            first: Word = .{},
            second: u8 = 0,

            torn: bool = false,
            mixed: bool = false,
            stale: bool = false,
        };

        /// The changer, the two fillers, the reader.
        pub const action_count = 4;

        pub fn initial() State {
            return .{};
        }

        fn changer(s: State) ?State {
            var n = s;
            switch (s.changer) {
                .count_in => {
                    n.changing += 1;
                    n.changer = .step_a;
                },
                // The count up and the change made, in the order the
                // rule says.
                .step_a => {
                    if (cfg.count_before_change) n.gen += 1 else n.fs += 1;
                    n.changer = .step_b;
                },
                .step_b => {
                    if (cfg.count_before_change) n.fs += 1 else n.gen += 1;
                    n.changer = .count_out;
                },
                .count_out => {
                    n.changing -= 1;
                    n.change += 1;
                    n.changer = if (n.change == 2) .done else .count_in;
                },
                .done => return null,
            }
            return n;
        }

        fn filler(s: State, i: usize) ?State {
            var n = s;
            const f = &n.fillers[i];
            switch (f.pc) {
                .stamp => {
                    if (cfg.stamp_before_asking) f.stamp = s.gen;
                    f.pc = .look;
                },
                .look => f.pc = if (cfg.look_at_changing and s.changing != 0) .done else .ask,
                .ask => {
                    f.got = s.fs;
                    f.pc = if (cfg.stamp_before_asking) .lock else .stamp_late;
                },
                .stamp_late => {
                    f.stamp = s.gen;
                    f.pc = .lock;
                },
                .lock => {
                    if (cfg.writers_take_turns) {
                        if (s.locked) return null;
                        n.locked = true;
                    }
                    f.pc = .older;
                },
                // What is there is as new: nothing written.
                .older => f.pc = if (s.word.stamp >= f.stamp) .unlock else if (cfg.zero_first) .zero else .owner,
                .zero => {
                    n.word = .{};
                    f.pc = .owner;
                },
                .owner => {
                    n.owner = states[f.got].owner;
                    f.pc = .word;
                },
                .word => {
                    n.word = .{ .mode = states[f.got].mode, .stamp = f.stamp };
                    f.wrote = true;
                    f.pc = .unlock;
                },
                .unlock => {
                    if (cfg.writers_take_turns) n.locked = false;
                    f.pc = .done;
                },
                .done => return null,
            }
            return n;
        }

        /// Whether some walk wrote the first word `w` with the owner `o`.
        fn written(s: State, w: Word, o: u8) bool {
            for (s.fillers) |f| {
                if (f.pc == .stamp or f.pc == .look or f.pc == .ask or f.pc == .stamp_late) continue;
                if (f.stamp == w.stamp and states[f.got].mode == w.mode and states[f.got].owner == o) return true;
            }
            return false;
        }

        fn reader(s: State) ?State {
            var n = s;
            switch (s.reader) {
                .begin => {
                    n.began_at = s.fs;
                    n.reader = .first;
                },
                .first => {
                    n.first = s.word;
                    // None kept: the walk asks the filesystem.
                    n.reader = if (s.word.stamp == 0) .done else .second;
                },
                .second => {
                    n.second = s.owner;
                    n.reader = if (cfg.reread) .again else .count;
                    if (!cfg.reread and !written(s, s.first, s.owner)) n.torn = true;
                },
                .again => {
                    if (s.word.stamp != s.first.stamp or s.word.mode != s.first.mode) {
                        n.reader = .done;
                    } else {
                        if (!written(s, s.first, s.second)) n.torn = true;
                        n.reader = .count;
                    }
                },
                .count => {
                    if (s.first.stamp == s.gen) {
                        // Decided by the pair: which state is it?
                        var at: ?u8 = null;
                        for (states, 0..) |st, i| {
                            if (st.mode == s.first.mode and st.owner == s.second) at = @intCast(i);
                        }
                        if (at) |i| {
                            if (i < s.began_at or i > s.fs) n.stale = true;
                        } else n.mixed = true;
                    }
                    n.reader = .done;
                },
                .done => return null,
            }
            return n;
        }

        pub fn step(s: State, action: usize) ?State {
            return switch (action) {
                0 => changer(s),
                1 => filler(s, 0),
                2 => filler(s, 1),
                else => reader(s),
            };
        }

        pub fn invariant(s: State) ?[]const u8 {
            if (s.torn) return "a lookup took two words no walk wrote together";
            if (s.mixed) return "a walk was decided by bits and an owner the directory never had together";
            if (s.stale) return "a walk was decided by what a change replaced before the walk began";
            return null;
        }

        pub fn finished(s: State) bool {
            return s.changer == .done and s.fillers[0].pc == .done and s.fillers[1].pc == .done and s.reader == .done and !s.locked;
        }

        pub fn actionName(action: usize) []const u8 {
            const names = [action_count][]const u8{ "changer", "first filling walk", "second filling walk", "reading walk" };
            return names[action];
        }
    };
}
