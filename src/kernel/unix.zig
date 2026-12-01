//! Unix-domain sockets (`AF_UNIX`): sockets between the processes of one
//! machine, with no network in between. Stream sockets (a connection:
//! bytes in order, each end with a buffer the other writes into) and
//! datagram sockets (messages, each kept whole, with who sent it).
//!
//! A socket may be bound to a name: a path in a filesystem (`bind` makes
//! an entry there, and `connect` finds the socket through it: the path is
//! looked up like any other, so a process's view decides what it can
//! reach), or an abstract name (bytes that start with a NUL, in a table of
//! their own, gone with the socket). `syscall.zig` reads the addresses
//! and looks the paths up; what is here knows a path-bound socket by the
//! number its filesystem entry holds.
//!
//! An abstract name is no path, so a view's paths cannot hide it. A
//! socket bound to one keeps the view of the process that bound it, and
//! a process with a view reaches (`connect`, `sendto`) only the names
//! bound in that same view or in one narrowed from it (`view.reaches`, as
//! Landlock's scope for abstract sockets); any other is not there for it:
//! `ECONNREFUSED`, as for a name nobody has. A process with no view
//! reaches all of them. The check is at the socket found, not at the name.
//!
//! The names themselves are one space for every view. So that a process
//! in a view cannot take a well-known name before the service outside
//! binds it (its clients would connect to the wrong one), nor learn from
//! `EADDRINUSE` what is bound outside, a view can list the names its
//! processes may bind, by their beginnings (`view.narrowNames`,
//! `myos_names`): `bind` of any other is `EACCES`, said before the name
//! is looked for. A view that lists none may bind any, as before; a
//! launcher gives a server its names and everything else none.
//!
//! A stream socket that listens gets a new socket for every `connect`:
//! the connection is made at once (the client's `connect` returns when
//! there is room in the listener's queue, as on Linux), and `accept`
//! takes it from the queue.
//!
//! One spinlock (rank `condition`) covers every socket: who is bound,
//! each buffer, each queue, and what waiters wait under. Unix sockets are
//! not where a machine's cores meet today; a lock per connection is the
//! step after that shows in a profile.
//!
//! Lifetime: a socket is counted. Its descriptor holds one reference, and
//! each connected end holds one on its peer, so a write never finds its
//! peer's memory gone; when an end is closed it lets go of its peer and
//! tells it (end of data for its reads, a broken connection for its
//! writes).

const std = @import("std");

const heap = @import("heap.zig");
const kview = @import("view.zig");
const open_file = @import("open_file.zig");
const readiness = @import("readiness.zig");
const SpinLock = @import("sync/spinlock.zig").SpinLock;
const io = @import("io.zig");
const timer = @import("timer.zig");

/// Bytes a stream socket's end holds before its peer's writes wait.
pub const STREAM_BUFFER = 64 * 1024;
/// Bytes of datagrams (and their records) a datagram socket holds.
pub const DGRAM_BUFFER = 64 * 1024;
/// The longest datagram: what fits the queue with room for others.
pub const DGRAM_MAX = 16 * 1024;
/// Connections a listener holds until they are accepted.
const BACKLOG = 16;
/// `sizeof(sun_path)`.
pub const NAME_MAX = 108;

/// A stream socket (a connection) or a datagram one.
pub const Kind = enum { stream, dgram };

/// A socket's address as `sun_path` has it: a path, or an abstract name
/// (its first byte is 0, and every byte of `len` counts). `len` 0: none.
pub const Name = struct {
    len: u8 = 0,
    bytes: [NAME_MAX]u8 = undefined,

    /// The name `text` (cut to `NAME_MAX`).
    pub fn of(text: []const u8) Name {
        var n: Name = .{ .len = @intCast(@min(text.len, NAME_MAX)) };
        @memcpy(n.bytes[0..n.len], text[0..n.len]);
        return n;
    }

    /// The name's bytes.
    pub fn slice(n: *const Name) []const u8 {
        return n.bytes[0..n.len];
    }

    /// Whether it is an abstract name (its first byte 0).
    pub fn abstract(n: *const Name) bool {
        return n.len != 0 and n.bytes[0] == 0;
    }
};

/// Who made a socket (`SO_PEERCRED` tells its peer).
pub const Cred = struct { pid: u32 = 0, uid: u32 = 0, gid: u32 = 0 };

const State = enum { fresh, listening, connected, closed };

/// The most descriptors one message carries (Linux: 253).
pub const MAX_PASSED = 32;

/// What is passed along with a message (`SCM_RIGHTS`): open files, each
/// with what may be done through it (the sender's rights on its
/// descriptor: passing one on never widens them). A reference to each
/// file is the parcel's until a receiver takes it or it is let go of.
pub const Passed = struct { file: *open_file.OpenFile, rights: u16 };

/// The files of one message, waiting in the receiver's socket. Made by
/// the sender's call (`newParcel`); the receiver's call takes it out and
/// frees it (`freeParcel`).
pub const Parcel = struct {
    items: [MAX_PASSED]Passed = undefined,
    count: usize = 0,
    /// Where its message begins: for a stream, the count of bytes ever
    /// put in the receiver's buffer before it. (A datagram's is found by
    /// a mark on the datagram, in the order they came.)
    at: u64 = 0,
    next: ?*Parcel = null,
};

/// A parcel holding `items`, the files of one message.
pub fn newParcel(items: []const Passed) error{OutOfMemory}!*Parcel {
    const p = try heap.allocator.create(Parcel);
    p.* = .{ .count = items.len };
    @memcpy(p.items[0..items.len], items);
    return p;
}

/// Free a parcel whose files have been taken out (or are still the
/// sender's: a send that failed).
pub fn freeParcel(p: *Parcel) void {
    heap.allocator.destroy(p);
}

/// Let go of the files of `first` and those after it, and free them.
/// Not with the lock held: letting go of a file may close a socket.
fn dropParcels(first: ?*Parcel) void {
    var it = first;
    while (it) |p| {
        it = p.next;
        for (p.items[0..p.count]) |one| open_file.unref(one.file);
        freeParcel(p);
    }
}

/// A Unix-domain socket: its name, its peer or what it listens for, its
/// buffer, and the files passed with what is in it.
pub const Unix = struct {
    kind: Kind,
    /// Under the lock: its descriptor's, and its peer's while connected.
    refs: u32 = 1,
    state: State = .fresh,
    /// What `poll` and `epoll` wait on; and its edges, for edge-triggered
    /// `epoll`: for reading (bytes or a connection came, the end), and
    /// for writing (room, the peer gone). Reading is no edge for reading.
    source: readiness.Source = .{},
    in_version: std.atomic.Value(u64) = .init(0),
    out_version: std.atomic.Value(u64) = .init(0),
    /// What it is bound to, and for a path the number of its filesystem
    /// entry (0: not a path).
    name: Name = .{},
    fs_id: u64 = 0,
    /// The other end of a connection (stream), or where `send` goes
    /// (datagram). A reference.
    peer: ?*Unix = null,
    /// No more will come: the peer closed, or shut down its writing.
    eof: bool = false,
    /// Writes fail: the peer closed, or shut down its reading.
    broken: bool = false,
    /// Our own `shutdown`.
    shut_read: bool = false,
    shut_write: bool = false,
    /// The peer closed with bytes it had not read, or was a connection
    /// nobody accepted (stream): `ECONNRESET`, told once by a read with
    /// nothing to read or by `SO_ERROR` (Linux's `sk_err`).
    reset: bool = false,
    /// What has come and was not read: bytes (stream), or records of a
    /// length (2 bytes), the sender's name (a length byte and the name),
    /// then the data (datagram). A ring; none until it is needed.
    buf: []u8 = &.{},
    head: usize = 0,
    len: usize = 0,
    /// Threads waiting to read from it (or to accept), and threads
    /// waiting for room to write into it.
    readers: io.Queue = .{},
    writers: io.Queue = .{},
    /// For a listener: connections made and not yet accepted.
    backlog: [BACKLOG]?*Unix = @splat(null),
    cred: Cred = .{},
    /// Who is at the other end, as it was when the connection was made.
    peer_cred: Cred = .{},
    /// The next socket in the table of bound ones.
    next: ?*Unix = null,
    bound: bool = false,
    /// For an abstract name: the view of the process that bound it (a
    /// reference; null: none), which decides who reaches it.
    view: ?*kview.View = null,
    /// Files that came with messages not read yet, in the order of their
    /// messages; and (stream) how many bytes were ever put in `buf` and
    /// how many taken out, by which a parcel's message is found.
    parcels: ?*Parcel = null,
    parcels_last: ?*Parcel = null,
    written: u64 = 0,
    taken: u64 = 0,

    fn put(u: *Unix, at: usize, bytes: []const u8) void {
        const start = at % u.buf.len;
        const first = @min(bytes.len, u.buf.len - start);
        @memcpy(u.buf[start..][0..first], bytes[0..first]);
        @memcpy(u.buf[0 .. bytes.len - first], bytes[first..]);
    }

    fn get(u: *const Unix, at: usize, bytes: []u8) void {
        const start = at % u.buf.len;
        const first = @min(bytes.len, u.buf.len - start);
        @memcpy(bytes[0..first], u.buf[start..][0..first]);
        @memcpy(bytes[first..], u.buf[0 .. bytes.len - first]);
    }
};

var lock: SpinLock = .{ .rank = .condition };
/// The sockets that are bound.
var bound_list: ?*Unix = null;
var next_fs_id: std.atomic.Value(u64) = .init(1);

/// A number for a socket's filesystem entry (`bindPath`).
pub fn newId() u64 {
    return next_fs_id.fetchAdd(1, .monotonic);
}

/// `u` may be ready for something it was not, for reading, writing or
/// both: tell who polls it. With the lock.
fn moved(u: *Unix, for_in: bool, for_out: bool) void {
    if (for_in) _ = u.in_version.fetchAdd(1, .monotonic);
    if (for_out) _ = u.out_version.fetchAdd(1, .monotonic);
    u.source.changed();
}

fn free(source: *readiness.Source) void {
    const u: *Unix = @fieldParentPtr("source", source);
    heap.allocator.free(u.buf);
    heap.allocator.destroy(u);
}

/// Let go of one reference to `u`; true if it was the last, and the
/// caller frees it once the lock is released (`finish`). With the lock.
fn release(u: *Unix) bool {
    u.refs -= 1;
    return u.refs == 0;
}

/// Sockets to free once the lock is released: a few at most (an end, its
/// peer, what waited in a listener's queue).
const Gone = struct {
    list: [2 * BACKLOG + 2]*Unix = undefined,
    n: usize = 0,

    fn add(g: *Gone, u: *Unix) void {
        g.list[g.n] = u;
        g.n += 1;
    }

    fn finish(g: *Gone) void {
        // (The memory goes when nobody waits on its readiness any more.)
        for (g.list[0..g.n]) |u| {
            // Nobody can read from it any more: what was passed to it and
            // not received is let go of.
            const left = u.parcels;
            u.parcels = null;
            u.parcels_last = null;
            dropParcels(left);
            u.source.retire(free);
        }
    }
};

/// A new socket of `kind`, owned by `cred` (what `SO_PEERCRED` tells).
pub fn create(kind: Kind, cred: Cred) error{OutOfMemory}!*Unix {
    const u = try heap.allocator.create(Unix);
    u.* = .{ .kind = kind, .cred = cred };
    // A datagram socket can be sent to from the start.
    if (kind == .dgram) {
        u.buf = heap.allocator.alloc(u8, DGRAM_BUFFER) catch {
            heap.allocator.destroy(u);
            return error.OutOfMemory;
        };
    }
    return u;
}

/// Two sockets connected to each other (`socketpair`).
pub fn pair(kind: Kind, cred: Cred) error{OutOfMemory}![2]*Unix {
    const a = try create(kind, cred);
    errdefer destroy(a);
    const b = try create(kind, cred);
    errdefer destroy(b);
    if (kind == .stream) {
        a.buf = try heap.allocator.alloc(u8, STREAM_BUFFER);
        b.buf = try heap.allocator.alloc(u8, STREAM_BUFFER);
    }
    const held = lock.acquire();
    defer lock.release(held);
    a.peer = b;
    b.peer = a;
    a.refs += 1;
    b.refs += 1;
    a.peer_cred = cred;
    b.peer_cred = cred;
    if (kind == .stream) {
        a.state = .connected;
        b.state = .connected;
    }
    return .{ a, b };
}

fn unbindLocked(u: *Unix) void {
    var link = &bound_list;
    while (link.*) |one| : (link = &one.next) {
        if (one != u) continue;
        link.* = u.next;
        u.next = null;
        return;
    }
}

/// `u` is closing, or its connection is cut: its peer is told and let go;
/// with `reset` it finds an error too (see `Unix.reset`).
fn dropPeerLocked(u: *Unix, gone: *Gone, reset: bool) void {
    const p = u.peer orelse return;
    u.peer = null;
    if (u.kind == .stream) {
        p.eof = true;
        p.broken = true;
        if (reset) p.reset = true;
        _ = p.readers.endAll(0);
        _ = p.writers.endAll(0);
        moved(p, true, true);
    }
    if (release(p)) gone.add(p);
}

/// The last descriptor on it is closed.
pub fn destroy(u: *Unix) void {
    var gone: Gone = .{};
    var unreceived: ?*Parcel = null;
    defer dropParcels(unreceived); // after `gone.finish`, with no lock held
    var view: ?*kview.View = null;
    defer if (view) |v| kview.release(v);
    {
        const held = lock.acquire();
        defer lock.release(held);
        u.state = .closed;
        // Nobody will read from it: what was passed to it is let go of
        // now, though its memory may stay while its peer holds it.
        unreceived = u.parcels;
        u.parcels = null;
        u.parcels_last = null;
        if (u.bound) unbindLocked(u);
        u.bound = false;
        view = u.view;
        u.view = null;
        // Whoever writes to it, or waits for it, finds it gone.
        u.eof = true;
        u.broken = true;
        _ = u.readers.endAll(0);
        _ = u.writers.endAll(0);
        // Connections nobody accepted: their clients find the end.
        for (&u.backlog) |*slot| {
            const pending = slot.* orelse continue;
            slot.* = null;
            pending.state = .closed;
            dropPeerLocked(pending, &gone, true);
            if (release(pending)) gone.add(pending);
        }
        dropPeerLocked(u, &gone, u.len != 0); // with bytes nobody will read: a reset
        if (release(u)) gone.add(u);
    }
    gone.finish();
}

pub const BindError = error{ AlreadyBound, InUse, NotAllowed };

/// Bind `u` to `name`: an abstract name (checked against the others
/// here), bound in the view `view` of the process binding it (kept by the
/// socket: see the top), or a path whose filesystem entry the caller has
/// made with the number `fs_id`.
pub fn bind(u: *Unix, name: Name, fs_id: u64, view: ?*kview.View) BindError!void {
    const held = lock.acquire();
    defer lock.release(held);
    if (u.bound) return error.AlreadyBound;
    if (name.abstract()) {
        // A view that lists the names its processes may bind allows no
        // other (`view.narrowNames`), and says so before it says whether
        // the name is taken: what is bound outside its names is not its
        // to learn.
        if (!kview.allowsName(view, name.slice()[1..])) return error.NotAllowed;
        var other = bound_list;
        while (other) |one| : (other = one.next) {
            if (one.name.abstract() and std.mem.eql(u8, one.name.slice(), name.slice())) return error.InUse;
        }
        if (view) |v| kview.retain(v);
        u.view = view;
    }
    u.name = name;
    u.fs_id = fs_id;
    u.bound = true;
    u.next = bound_list;
    bound_list = u;
}

/// Whether `u` has a name.
pub fn isBound(u: *Unix) bool {
    const held = lock.acquire();
    defer lock.release(held);
    return u.bound;
}

/// Where a `connect` or `sendto` is to go: the socket whose filesystem
/// entry has this number (the path was looked up in the caller's view),
/// or the one bound to this abstract name if the caller's view (`from`)
/// reaches it (see the top).
pub const Target = union(enum) {
    fs_id: u64,
    abstract: struct { name: Name, from: ?*const kview.View },
};

fn findLocked(target: Target, kind: Kind) ?*Unix {
    var other = bound_list;
    while (other) |one| : (other = one.next) {
        if (one.kind != kind) continue;
        switch (target) {
            .fs_id => |id| if (one.fs_id == id and id != 0) return one,
            .abstract => |want| if (one.name.abstract() and std.mem.eql(u8, one.name.slice(), want.name.slice())) {
                // Out of the caller's reach, the name is nobody's for it.
                return if (kview.reaches(want.from, one.view)) one else null;
            },
        }
    }
    return null;
}

pub const Error = error{
    /// Not possible for this socket as it is.
    Invalid,
    /// Nobody listens there, or the datagram socket there is gone.
    Refused,
    /// It would have to wait, and was asked not to.
    Again,
    /// A signal came while it waited.
    Interrupted,
    /// Not connected, and no address given.
    NotConnected,
    /// Connected already.
    IsConnected,
    /// Nothing more can be written: the peer is gone or has shut down.
    Broken,
    /// Longer than a datagram may be.
    TooLong,
    /// The peer closed with bytes it had not read (`Unix.reset`).
    Reset,
    OutOfMemory,
};

/// `listen`: a bound stream socket takes connections.
pub fn listen(u: *Unix) Error!void {
    const held = lock.acquire();
    defer lock.release(held);
    if (u.kind != .stream) return error.Invalid;
    if (u.state == .listening) return;
    if (u.state != .fresh or !u.bound) return error.Invalid;
    u.state = .listening;
}

/// `connect`. A stream socket: to the listener at `target`, made at once
/// and queued for its `accept` (waiting for room in the queue unless
/// `nonblock`, and until `deadline` at the latest: ticks of the timer,
/// `SO_SNDTIMEO`; then `error.Again`, as on Linux). A datagram socket:
/// `target` becomes where `send` goes.
pub fn connect(u: *Unix, target: Target, nonblock: bool, deadline: ?u64) Error!void {
    if (u.kind == .dgram) {
        var gone: Gone = .{};
        defer gone.finish();
        const held = lock.acquire();
        defer lock.release(held);
        const to = findLocked(target, .dgram) orelse return error.Refused;
        dropPeerLocked(u, &gone, false);
        u.peer = to;
        to.refs += 1;
        u.peer_cred = to.cred;
        return;
    }
    // The server's end, made before the lock is taken: it may not be
    // needed (nobody listening), and is then freed.
    const end = try create(.stream, .{});
    var used = false;
    defer if (!used) destroy(end);
    end.buf = try heap.allocator.alloc(u8, STREAM_BUFFER);
    const mine = try heap.allocator.alloc(u8, STREAM_BUFFER);
    var mine_used = false;
    defer if (!mine_used) heap.allocator.free(mine);

    const held = lock.acquire();
    defer lock.release(held);
    while (true) {
        switch (u.state) {
            .fresh => {},
            .connected => return error.IsConnected,
            else => return error.Invalid,
        }
        const listener = findLocked(target, .stream) orelse return error.Refused;
        if (listener.state != .listening) return error.Refused;
        const slot = for (&listener.backlog) |*s| {
            if (s.* == null) break s;
        } else {
            if (nonblock) return error.Again;
            const now = timer.now();
            if (deadline) |d| if (now >= d) return error.Again;
            // Until an `accept` makes room. The listener may be gone by
            // then: looked up again.
            listener.refs += 1;
            const woken = if (deadline) |d|
                io.waitTimeoutKillable(&listener.writers, &lock, d - now) != .interrupted
            else
                io.waitKillable(&listener.writers, &lock);
            if (release(listener)) {
                // (Closed meanwhile, and we were its last holder.)
                listener.source.retire(free);
            }
            if (!woken) return error.Interrupted;
            continue;
        };
        end.state = .connected;
        end.name = listener.name;
        end.fs_id = 0;
        end.cred = listener.cred;
        end.peer_cred = u.cred;
        end.peer = u;
        u.refs += 1;
        u.buf = mine;
        mine_used = true;
        u.peer = end;
        end.refs += 1;
        u.peer_cred = listener.cred;
        u.state = .connected;
        slot.* = end; // the queue holds `end`'s first reference until `accept`
        used = true;
        _ = listener.readers.endAll(0);
        moved(listener, true, false); // a connection to accept
        moved(u, true, true);
        return;
    }
}

/// `accept`: the next connection of the listener `l`, as a socket.
pub fn accept(l: *Unix, nonblock: bool) Error!*Unix {
    const held = lock.acquire();
    defer lock.release(held);
    while (true) {
        if (l.state != .listening) return error.Invalid;
        for (&l.backlog) |*slot| {
            const end = slot.* orelse continue;
            slot.* = null;
            _ = l.writers.endAll(0); // room in the queue
            return end;
        }
        if (nonblock) return error.Again;
        if (!io.waitKillable(&l.readers, &lock)) return error.Interrupted;
    }
}

/// Write `data` to a stream socket's peer: all of it, waiting for room,
/// or with `nonblock` what fits now. How much.
pub fn send(u: *Unix, data: []const u8, nonblock: bool) Error!usize {
    return sendWith(u, data, nonblock, null);
}

/// `send`, with files passed along (`parcel`): they travel with the first
/// byte, and are the receiver's socket's once that byte is in (then the
/// call does not fail any more; before, they stay the caller's). At
/// least one byte must be sent with them (`Invalid`), as on Linux.
pub fn sendWith(u: *Unix, data: []const u8, nonblock: bool, parcel: ?*Parcel) Error!usize {
    const held = lock.acquire();
    defer lock.release(held);
    if (u.kind != .stream) return error.Invalid;
    if (parcel != null and data.len == 0) return error.Invalid;
    var done: usize = 0;
    while (done < data.len) {
        if (u.state != .connected) return if (done != 0) done else error.NotConnected;
        const p = u.peer orelse return if (done != 0) done else error.Broken;
        if (u.shut_write or u.broken) return if (done != 0) done else error.Broken;
        const room = p.buf.len - p.len;
        if (room == 0) {
            if (nonblock) return if (done != 0) done else error.Again;
            // `p` stays (we hold it) while we wait for its reader.
            if (!io.waitKillable(&p.writers, &lock)) return if (done != 0) done else error.Interrupted;
            continue;
        }
        const n = @min(room, data.len - done);
        if (done == 0) {
            if (parcel) |pc| {
                pc.at = p.written;
                pc.next = null;
                if (p.parcels_last) |last| last.next = pc else p.parcels = pc;
                p.parcels_last = pc;
            }
        }
        p.put(p.head + p.len, data[done..][0..n]);
        p.len += n;
        p.written += n;
        done += n;
        _ = p.readers.endAll(0);
        moved(p, true, false);
    }
    return done;
}

/// Read from a stream socket: what has come, up to `buf.len`; 0 at the
/// end (the peer closed or shut down its writing, or we shut down our
/// reading). Waits for something unless `nonblock`. With `peek` it is
/// left there.
pub fn recv(u: *Unix, buf: []u8, nonblock: bool, peek: bool) Error!usize {
    // Files that came with what is read here are not received: let go of.
    var parcel: ?*Parcel = null;
    defer dropParcels(parcel);
    return recvWith(u, buf, nonblock, peek, &parcel);
}

/// `recv`, and the files that were passed along with what it reads
/// (`parcel`: the caller's from here on, to take the files out of and
/// free). A read ends where the next message with files begins, so the
/// files of two messages are never mixed up; one that only looks
/// (`peek`) gets none.
pub fn recvWith(u: *Unix, buf: []u8, nonblock: bool, peek: bool, parcel: *?*Parcel) Error!usize {
    const held = lock.acquire();
    defer lock.release(held);
    parcel.* = null;
    if (u.kind != .stream) return error.Invalid;
    while (true) {
        if (u.state != .connected and u.state != .closed) return error.NotConnected;
        if (u.len != 0 and buf.len != 0) {
            var n = @min(buf.len, u.len);
            // Up to where the next message with files begins; or, if one
            // begins right here, up to the one after it.
            var mine: ?*Parcel = null;
            var boundary = u.parcels;
            if (boundary) |first| {
                if (first.at == u.taken) {
                    mine = first;
                    boundary = first.next;
                }
            }
            if (boundary) |b| n = @intCast(@min(n, b.at - u.taken));
            u.get(u.head, buf[0..n]);
            if (!peek) {
                if (mine) |m| {
                    u.parcels = m.next;
                    if (u.parcels == null) u.parcels_last = null;
                    m.next = null;
                    parcel.* = m;
                }
                u.taken += n;
                u.head = (u.head + n) % u.buf.len;
                u.len -= n;
                _ = u.writers.endAll(0); // room for the peer's writes
                if (u.peer) |p| moved(p, false, true); // room: for the writer only
            }
            return n;
        }
        if (buf.len == 0) return 0;
        if (u.reset) {
            u.reset = false; // told once; the end after that
            return error.Reset;
        }
        if (u.eof or u.shut_read) return 0;
        if (nonblock) return error.Again;
        if (!io.waitKillable(&u.readers, &lock)) return error.Interrupted;
    }
}

/// The error `u` has for `SO_ERROR` (`ECONNRESET`: `Unix.reset`), told once.
pub fn takeError(u: *Unix) bool {
    const held = lock.acquire();
    defer lock.release(held);
    defer u.reset = false;
    return u.reset;
}

const RECORD = 3;

/// The bytes that can be read from `u` now without waiting (`FIONREAD`):
/// all that is there of a stream, the next datagram's of a datagram
/// socket.
pub fn readableBytes(u: *Unix) usize {
    const held = lock.acquire();
    defer lock.release(held);
    if (u.len == 0) return 0;
    if (u.kind == .stream) return u.len;
    var record: [RECORD]u8 = undefined;
    u.get(u.head, &record);
    return std.mem.readInt(u16, record[0..2], .little) & ~WITH_PARCEL;
}

/// Send `data` as one datagram from `u`: to `target`, or to its peer.
/// Waits for room in the receiver's queue unless `nonblock`.
pub fn sendTo(u: *Unix, target: ?Target, data: []const u8, nonblock: bool) Error!usize {
    return sendToWith(u, target, data, nonblock, null);
}

/// A datagram's length in its record, and the mark that files came with
/// it (a datagram is 16 KiB at the most: the top bit is free).
const WITH_PARCEL: u16 = 0x8000;

/// `sendTo`, with files passed along (`parcel`): the receiver's socket's
/// once the datagram is queued; the caller's if the call fails.
pub fn sendToWith(u: *Unix, target: ?Target, data: []const u8, nonblock: bool, parcel: ?*Parcel) Error!usize {
    if (data.len > DGRAM_MAX) return error.TooLong;
    const held = lock.acquire();
    defer lock.release(held);
    if (u.kind != .dgram) return error.Invalid;
    while (true) {
        if (u.shut_write) return error.Broken;
        const to = if (target) |t| findLocked(t, .dgram) orelse return error.Refused else u.peer orelse return error.NotConnected;
        if (to.state == .closed) return error.Refused;
        // A connected socket hears only its peer.
        if (to.peer) |only| {
            if (only != u) return error.Refused;
        }
        const need = RECORD + u.name.len + data.len;
        if (to.buf.len - to.len < need) {
            if (nonblock) return error.Again;
            to.refs += 1;
            const woken = io.waitKillable(&to.writers, &lock);
            if (release(to)) to.source.retire(free);
            if (!woken) return error.Interrupted;
            continue;
        }
        var record: [RECORD]u8 = undefined;
        std.mem.writeInt(u16, record[0..2], @as(u16, @intCast(data.len)) | (if (parcel != null) WITH_PARCEL else 0), .little);
        record[2] = u.name.len;
        if (parcel) |pc| {
            pc.next = null;
            if (to.parcels_last) |last| last.next = pc else to.parcels = pc;
            to.parcels_last = pc;
        }
        var at = to.head + to.len;
        to.put(at, &record);
        at += RECORD;
        to.put(at, u.name.slice());
        at += u.name.len;
        to.put(at, data);
        to.len += need;
        _ = to.readers.endAll(0);
        moved(to, true, false);
        return data.len;
    }
}

/// The next datagram that came for `u`: as much of it as `buf` holds
/// (the rest is lost), and who sent it. With `peek` it stays.
pub fn recvFrom(u: *Unix, buf: []u8, from: ?*Name, nonblock: bool, peek: bool, full: ?*usize) Error!usize {
    var parcel: ?*Parcel = null;
    defer dropParcels(parcel); // not received: let go of
    return recvFromWith(u, buf, from, nonblock, peek, &parcel, full);
}

/// `recvFrom`, and the files that were passed along with the datagram
/// (`parcel`: the caller's from here on; none when only looking), and how
/// long the datagram was (`full`, for `MSG_TRUNC`).
pub fn recvFromWith(u: *Unix, buf: []u8, from: ?*Name, nonblock: bool, peek: bool, parcel: *?*Parcel, full: ?*usize) Error!usize {
    const held = lock.acquire();
    defer lock.release(held);
    parcel.* = null;
    if (u.kind != .dgram) return error.Invalid;
    while (true) {
        if (u.len != 0) {
            var record: [RECORD]u8 = undefined;
            u.get(u.head, &record);
            const marked = std.mem.readInt(u16, record[0..2], .little);
            const size: usize = marked & ~WITH_PARCEL;
            if (!peek and marked & WITH_PARCEL != 0) {
                if (u.parcels) |m| {
                    u.parcels = m.next;
                    if (u.parcels == null) u.parcels_last = null;
                    m.next = null;
                    parcel.* = m;
                }
            }
            const name_len: usize = record[2];
            if (from) |f| {
                f.len = @intCast(name_len);
                u.get(u.head + RECORD, f.bytes[0..name_len]);
            }
            const n = @min(size, buf.len);
            if (full) |f| f.* = size;
            u.get(u.head + RECORD + name_len, buf[0..n]);
            if (!peek) {
                const whole = RECORD + name_len + size;
                u.head = (u.head + whole) % u.buf.len;
                u.len -= whole;
                _ = u.writers.endAll(0);
            }
            return n;
        }
        if (u.shut_read) return 0;
        if (nonblock) return error.Again;
        if (!io.waitKillable(&u.readers, &lock)) return error.Interrupted;
    }
}

/// `shutdown`: no more reading (`read`), no more writing (`write`), or both.
pub fn shutdown(u: *Unix, read: bool, write: bool) Error!void {
    const held = lock.acquire();
    defer lock.release(held);
    if (u.kind == .stream and u.state != .connected) return error.NotConnected;
    if (read) u.shut_read = true;
    if (write) u.shut_write = true;
    if (u.kind == .stream) {
        if (u.peer) |p| {
            if (write) p.eof = true;
            if (read) p.broken = true;
            _ = p.readers.endAll(0);
            _ = p.writers.endAll(0);
            moved(p, true, true);
        }
    }
    _ = u.readers.endAll(0);
    _ = u.writers.endAll(0);
    moved(u, true, true);
}

/// What `poll` is to say of `u`.
pub const Ready = struct { in: bool = false, out: bool = false, rdhup: bool = false, hup: bool = false, err: bool = false };

/// As Linux's `unix_poll` and `unix_dgram_poll` say it: reading is shut
/// down by our `SHUT_RD` or the peer's `SHUT_WR` or close (readable, and
/// `POLLRDHUP`), writing by our `SHUT_WR` or the peer's `SHUT_RD` or
/// close; both: `POLLHUP`. Writable while the peer has room, or is gone
/// (a write fails at once), whatever our own `shutdown` says. A datagram
/// socket has only its own `shutdown`.
pub fn ready(u: *Unix) Ready {
    const held = lock.acquire();
    defer lock.release(held);
    if (u.kind == .dgram) return .{
        .in = u.len != 0 or u.shut_read,
        .out = true,
        .rdhup = u.shut_read,
        .hup = u.shut_read and u.shut_write,
    };
    switch (u.state) {
        .listening => {
            for (u.backlog) |slot| if (slot != null) return .{ .in = true };
            return .{};
        },
        .fresh => return .{ .out = true, .hup = true },
        .connected, .closed => {
            const room = if (u.peer) |p| p.buf.len - p.len != 0 else true;
            const no_more_in = u.eof or u.shut_read;
            const no_more_out = u.broken or u.shut_write;
            return .{
                .in = u.len != 0 or no_more_in,
                .out = room,
                .rdhup = no_more_in,
                .hup = no_more_in and no_more_out,
                .err = u.reset,
            };
        },
    }
}

/// The name `u` is bound to (none: `len` 0).
pub fn localName(u: *Unix) Name {
    const held = lock.acquire();
    defer lock.release(held);
    return u.name;
}

/// The name of `u`'s peer; null if it has none.
pub fn peerName(u: *Unix) ?Name {
    const held = lock.acquire();
    defer lock.release(held);
    if (u.kind == .stream and u.state != .connected) return null;
    const p = u.peer orelse return if (u.kind == .stream and u.state == .connected) Name{} else null;
    return p.name;
}

/// Who is at the other end (`SO_PEERCRED`); null if not connected.
pub fn peerCred(u: *Unix) ?Cred {
    const held = lock.acquire();
    defer lock.release(held);
    if (u.kind == .stream and u.state != .connected) return null;
    if (u.kind == .dgram and u.peer == null) return null;
    return u.peer_cred;
}

/// Whether `u` listens for connections.
pub fn isListening(u: *Unix) bool {
    const held = lock.acquire();
    defer lock.release(held);
    return u.state == .listening;
}
