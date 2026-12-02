//! Model of the grace period of the VFS's cache of names on x86
//! (`src/kernel/names_core.zig`, "Reading without locks"; `names.zig`'s
//! read sections): a writer takes an entry out of its chain and frees it
//! once `synchronize` has seen no read section that may still have it,
//! while a lookup on another CPU begins read sections and walks the chain.
//!
//! The chain is A then B; the writer takes A out (`unlinkRetire`), then
//! `synchronize` reads the reader's CPU's count of read sections and, if
//! it is odd, waits for it to change; then A is freed. The reader looks
//! up twice: each lookup is its count up by one (`readBegin`), the chain's
//! head read, the entry it found read, the count up by one (`readEnd`).
//!
//! Unlike the other models, memory is x86's, not one order of all steps:
//! each CPU's plain stores wait in its store buffer (one store deep here),
//! and the CPU's later loads of other addresses can go first; a locked
//! instruction (`xchg`, `lock xadd`: a sequentially consistent store or a
//! read-modify-write) empties the buffer first. Emptying a buffer is an
//! action of its own, which can happen at any time.
//!
//! What must hold: no entry is read after it was freed.
//!
//! The rules under test can be switched off one by one (`Config`), to show
//! that the model notices.

pub const Config = struct {
    /// The writer's store that takes A out is sequentially consistent (an
    /// `xchg`). Off: a release store (a plain `mov`), which waits in the
    /// store buffer while `synchronize` reads the count.
    unlink_seq_cst: bool = true,
    /// A read section begins with a read-modify-write of the count (a
    /// `lock xadd`). Off: a plain store, which waits in the store buffer
    /// while the reader reads the chain.
    begin_rmw: bool = true,
};

/// Lookups the reader makes.
const lookups = 2;

/// An entry: none, A (the head, taken out), B (after it).
const none: u8 = 0;
const a: u8 = 1;
const b: u8 = 2;

pub fn Model(comptime cfg: Config) type {
    return struct {
        const WriterPc = enum(u8) { unlink, sync_read, sync_wait, free, done };
        const ReaderPc = enum(u8) { begin, load_head, read, end, done };

        pub const State = struct {
            /// The chain's head and the reader's count, as memory has them.
            head: u8 = a,
            count: u8 = 0,
            a_freed: bool = false,

            /// The writer's store buffer: the head's new value, or none.
            writer_buffer: u8 = none,
            writer: WriterPc = .unlink,
            /// The count `synchronize` read.
            seen: u8 = 0,

            /// The reader's store buffer: the count's new value, if any.
            reader_buffered: bool = false,
            reader_buffer: u8 = 0,
            reader: ReaderPc = .begin,
            /// The entry the lookup found.
            found: u8 = none,
            done_lookups: u8 = 0,

            read_freed: bool = false,
        };

        /// The writer, the reader, the writer's buffer emptied, the
        /// reader's buffer emptied.
        pub const action_count = 4;

        pub fn initial() State {
            return .{};
        }

        fn writer(s: State) ?State {
            var n = s;
            switch (s.writer) {
                .unlink => {
                    if (cfg.unlink_seq_cst) n.head = b else n.writer_buffer = b;
                    n.writer = .sync_read;
                },
                // The count as memory has it: the writer has no store of it.
                .sync_read => {
                    n.seen = s.count;
                    n.writer = if (s.count & 1 == 0) .free else .sync_wait;
                },
                .sync_wait => {
                    if (s.count == s.seen) return null;
                    n.writer = .free;
                },
                .free => {
                    n.a_freed = true;
                    n.writer = .done;
                },
                .done => return null,
            }
            return n;
        }

        /// The reader's count as it sees it (its own buffered store first).
        fn readerCount(s: State) u8 {
            return if (s.reader_buffered) s.reader_buffer else s.count;
        }

        /// A locked instruction of the reader: its buffer emptied first.
        fn drainReader(n: *State) void {
            if (n.reader_buffered) n.count = n.reader_buffer;
            n.reader_buffered = false;
        }

        fn reader(s: State) ?State {
            var n = s;
            switch (s.reader) {
                .begin => {
                    if (cfg.begin_rmw) {
                        drainReader(&n);
                        n.count += 1;
                    } else {
                        if (s.reader_buffered) return null; // one store deep
                        n.reader_buffer = readerCount(s) + 1;
                        n.reader_buffered = true;
                    }
                    n.reader = .load_head;
                },
                // The head as memory has it: the reader has no store of it.
                .load_head => {
                    n.found = s.head;
                    n.reader = .read;
                },
                .read => {
                    if (s.found == a and s.a_freed) n.read_freed = true;
                    n.reader = .end;
                },
                .end => {
                    drainReader(&n);
                    n.count += 1;
                    n.found = none;
                    n.done_lookups += 1;
                    n.reader = if (n.done_lookups == lookups) .done else .begin;
                },
                .done => return null,
            }
            return n;
        }

        pub fn step(s: State, action: usize) ?State {
            var n = s;
            switch (action) {
                0 => return writer(s),
                1 => return reader(s),
                2 => {
                    if (s.writer_buffer == none) return null;
                    n.head = s.writer_buffer;
                    n.writer_buffer = none;
                },
                else => {
                    if (!s.reader_buffered) return null;
                    drainReader(&n);
                },
            }
            return n;
        }

        pub fn invariant(s: State) ?[]const u8 {
            if (s.read_freed) return "a lookup read an entry after it was freed";
            return null;
        }

        pub fn finished(s: State) bool {
            return s.writer == .done and s.reader == .done and s.writer_buffer == none and !s.reader_buffered;
        }

        pub fn actionName(action: usize) []const u8 {
            const names = [action_count][]const u8{ "writer", "reader", "writer's store buffer empties", "reader's store buffer empties" };
            return names[action];
        }
    };
}
