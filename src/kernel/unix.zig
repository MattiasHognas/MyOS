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
//! Who is at the other end is told as Linux tells it (`SO_PEERCRED`,
//! `SO_PEERGROUPS`): for a pair, the caller of `socketpair`; for a
//! connection, the client as it was at `connect` to the server's end,
//! and the caller of `listen` as it was then to the client; a datagram
//! socket's `connect` takes nobody's. Kept by a reference to the
//! groups' list (`Peer`). Who sent a message (`SCM_CREDENTIALS`) goes
//! with it: what the sender said, or the sender's own when either end
//! asked (`SO_PASSCRED`), in a datagram's record, and for a stream as a
//! mark where the sender changes (`Marks`), at which a read that asks
//! ends.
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
const kcred = @import("cred.zig");
const thread = @import("thread.zig");
const kview = @import("view.zig");
const open_file = @import("open_file.zig");
const readiness = @import("readiness.zig");
const SpinLock = @import("sync/spinlock.zig").SpinLock;
const io = @import("io.zig");
const clock = @import("clock.zig");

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

/// What a socket is made as (`socket`'s type): a stream, datagrams, or a
/// connection whose messages are kept apart (`SOCK_SEQPACKET`): a stream
/// socket (`Kind.stream`) that is `seqpacket`.
pub const Type = enum { stream, dgram, seqpacket };

/// The messages a `SOCK_SEQPACKET` end holds unread; a sender of one more
/// waits, as for room (Linux counts each message's memory against the
/// buffer, and an empty one costs some).
const MESSAGES = 64;
/// Where each message not read yet ends in a `SOCK_SEQPACKET` stream
/// (a count of bytes ever put in its buffer, as `Unix.written`).
const Ends = struct {
    items: [MESSAGES]u64 = undefined,
    first: usize = 0,
    count: usize = 0,

    fn front(e: *const Ends) u64 {
        return e.items[e.first];
    }
};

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

/// Who is at the other end of a connection (`SO_PEERCRED`,
/// `SO_PEERGROUPS`), as it was when the connection was made: its
/// process, its effective user and group, and its supplementary groups
/// by a reference to its list (`cred.Groups`, shared as Linux shares the
/// `struct cred` a socket keeps: never a copy of the list).
pub const Peer = struct {
    pid: u32,
    uid: u32,
    gid: u32,
    groups: ?*kcred.Groups,

    /// The calling thread's, with a reference to its groups.
    fn now() Peer {
        const me = thread.current();
        if (me.groups) |g| g.retain();
        return .{
            .pid = if (me.process) |p| @intCast(p.pid) else 0,
            .uid = me.cred.uid[kcred.EFFECTIVE],
            .gid = me.cred.gid[kcred.EFFECTIVE],
            .groups = me.groups,
        };
    }

    /// A second reference to the same.
    fn copy(p: Peer) Peer {
        if (p.groups) |g| g.retain();
        return p;
    }

    /// Give the groups' reference up. Not with the lock held: the last
    /// frees the list.
    pub fn release(p: Peer) void {
        if (p.groups) |g| g.release(heap.allocator);
    }
};

/// Who a message says sent it (`SCM_CREDENTIALS`): a process, a user and
/// a group. Said by the sender, checked (`syscall.zig`), or put on by
/// the kernel; none is `.{}` (Linux's message without them: told as
/// process 0 and the user and group 65534).
pub const Creds = struct {
    pid: u32 = 0,
    uid: u32 = kcred.NONE,
    gid: u32 = kcred.NONE,

    /// What the kernel says of the calling thread: its process, its real
    /// user and its real group (Linux's `current_uid_gid`).
    pub fn now() Creds {
        const me = thread.current();
        return .{
            .pid = if (me.process) |p| @intCast(p.pid) else 0,
            .uid = me.cred.uid[kcred.REAL],
            .gid = me.cred.gid[kcred.REAL],
        };
    }

    fn eql(a: Creds, b: Creds) bool {
        return a.pid == b.pid and a.uid == b.uid and a.gid == b.gid;
    }
};

/// What a message is sent with, of who sent it: what the sender said
/// (`SCM_CREDENTIALS`), or nothing, and then the sender's own if either
/// end asked for them (`SO_PASSCRED`), as Linux's `maybe_add_creds`.
fn credsFor(said: ?Creds, from: *const Unix, to: *const Unix) Creds {
    if (said) |c| return c;
    return if (from.passcred or to.passcred or to.unaccepted) Creds.now() else .{};
}

/// Where in a stream the sender changes (`Creds`): the bytes from `at`
/// on came with `creds`. A stream's bytes are one run while the same
/// sender sends them, as Linux never glues two writers' messages for a
/// reader that asks who sent them.
const Mark = struct { at: u64, creds: Creds };
/// The changes a stream holds unread; a sender that would make one more
/// waits, as for room (Linux counts each message's memory against the
/// buffer).
const MARKS = 16;
const Marks = struct {
    items: [MARKS]Mark = undefined,
    first: usize = 0,
    count: usize = 0,

    fn at(m: *const Marks, i: usize) *const Mark {
        return &m.items[(m.first + i) % MARKS];
    }
};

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
    /// `SOCK_SEQPACKET` (a stream socket): each write is a message, sent
    /// whole or not at all, and a read ends at its end (what does not fit
    /// is lost). `ends` says where the unread ones end.
    seqpacket: bool = false,
    ends: ?*Ends = null,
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
    /// Who is at the other end, as it was when the connection was made
    /// (`connect`, `socketpair`); for a listener, who called `listen`,
    /// which its clients are told. Null: nobody (Linux's: process 0,
    /// user and group -1). Its groups' reference is the socket's.
    peer_cred: ?Peer = null,
    /// `SO_PASSCRED`: what it reads comes with who sent it.
    passcred: bool = false,
    /// A connection's end in a listener's queue, not yet accepted: what
    /// is sent to it comes with who sent it, as the program that accepts
    /// it may ask (Linux's `unix_passcred_enabled`, for a socket with no
    /// `sk_socket` yet).
    unaccepted: bool = false,
    /// Stream: where in what is unread the sender changes (null until
    /// one does), who sent the last byte put in `buf`, and who sent the
    /// byte at `taken`.
    marks: ?*Marks = null,
    write_creds: Creds = .{},
    read_creds: Creds = .{},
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
    if (u.peer_cred) |c| c.release();
    if (u.marks) |m| heap.allocator.destroy(m);
    if (u.ends) |e| heap.allocator.destroy(e);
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

/// A new socket of the type `t`.
pub fn create(t: Type) error{OutOfMemory}!*Unix {
    const kind: Kind = if (t == .dgram) .dgram else .stream;
    const u = try heap.allocator.create(Unix);
    u.* = .{ .kind = kind, .seqpacket = t == .seqpacket };
    // A datagram socket can be sent to from the start.
    if (kind == .dgram) {
        u.buf = heap.allocator.alloc(u8, DGRAM_BUFFER) catch {
            heap.allocator.destroy(u);
            return error.OutOfMemory;
        };
    }
    return u;
}

/// Two sockets connected to each other (`socketpair`), each telling the
/// other is the caller.
pub fn pair(t: Type) error{OutOfMemory}![2]*Unix {
    const kind: Kind = if (t == .dgram) .dgram else .stream;
    const a = try create(t);
    errdefer destroy(a);
    const b = try create(t);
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
    a.peer_cred = Peer.now();
    b.peer_cred = Peer.now();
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

fn findLocked(target: Target, kind: Kind, seqpacket: bool) ?*Unix {
    var other = bound_list;
    while (other) |one| : (other = one.next) {
        if (one.kind != kind or one.seqpacket != seqpacket) continue;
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

/// `listen`: a bound stream socket takes connections. The caller is who
/// its clients are told is at the other end (`SO_PEERCRED`), as of this
/// call, which says so again when it is made again (Linux's
/// `init_peercred` in `unix_listen`).
pub fn listen(u: *Unix) Error!void {
    var old: ?Peer = null;
    defer if (old) |c| c.release(); // outside the lock
    const me = Peer.now();
    var used = false;
    defer if (!used) me.release();
    const held = lock.acquire();
    defer lock.release(held);
    if (u.kind != .stream) return error.Invalid;
    if (u.state != .listening and (u.state != .fresh or !u.bound)) return error.Invalid;
    u.state = .listening;
    old = u.peer_cred;
    u.peer_cred = me;
    used = true;
}

/// `connect`. A stream socket: to the listener at `target`, made at once
/// and queued for its `accept` (waiting for room in the queue unless
/// `nonblock`, and until `deadline` at the latest: `clock.nanos`,
/// `SO_SNDTIMEO`; then `error.Again`, as on Linux). A datagram socket:
/// `target` becomes where `send` goes.
pub fn connect(u: *Unix, target: Target, nonblock: bool, deadline: ?u64) Error!void {
    if (u.kind == .dgram) {
        var gone: Gone = .{};
        defer gone.finish();
        const held = lock.acquire();
        defer lock.release(held);
        const to = findLocked(target, .dgram, false) orelse return error.Refused;
        dropPeerLocked(u, &gone, false);
        u.peer = to;
        to.refs += 1;
        // (Who is there is not taken: Linux tells it of a pair only.)
        return;
    }
    // The server's end, made before the lock is taken: it may not be
    // needed (nobody listening), and is then freed.
    const end = try create(if (u.seqpacket) .seqpacket else .stream);
    end.peer_cred = Peer.now(); // the client, as it is now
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
        const listener = findLocked(target, .stream, u.seqpacket) orelse return error.Refused;
        if (listener.state != .listening) return error.Refused;
        const slot = for (&listener.backlog) |*s| {
            if (s.* == null) break s;
        } else {
            if (nonblock) return error.Again;
            if (deadline) |d| if (clock.nanos() >= d) return error.Again;
            // Until an `accept` makes room. The listener may be gone by
            // then: looked up again.
            listener.refs += 1;
            const woken = if (deadline) |d|
                io.waitUntilKillable(&listener.writers, &lock, d) != .interrupted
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
        // Asking who sent what comes is the listener's from the start,
        // so what the client sends before `accept` comes with it too (as
        // Linux has it since 6.15, which copies the flag at `connect`).
        end.passcred = listener.passcred;
        end.peer = u;
        u.refs += 1;
        u.buf = mine;
        mine_used = true;
        u.peer = end;
        end.refs += 1;
        u.peer_cred = if (listener.peer_cred) |c| c.copy() else null;
        u.state = .connected;
        end.unaccepted = true;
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
            end.passcred = l.passcred; // the listener's, as it is now (Linux's `unix_sock_inherit_flags`)
            end.unaccepted = false;
            return end;
        }
        if (nonblock) return error.Again;
        if (!io.waitKillable(&l.readers, &lock)) return error.Interrupted;
    }
}

/// Write `data` to a stream socket's peer: all of it, waiting for room,
/// or with `nonblock` what fits now. How much.
pub fn send(u: *Unix, data: []const u8, nonblock: bool) Error!usize {
    return sendWith(u, data, nonblock, null, null);
}

/// Note in `p`'s stream that the bytes from here on came with `c`, if
/// that is not who sent the last ones. False if it holds as many changes
/// as it may (`MARKS`): the sender waits, as for room.
fn markLocked(p: *Unix, c: Creds) error{OutOfMemory}!bool {
    if (c.eql(p.write_creds)) return true;
    const m = p.marks orelse blk: {
        const m = try heap.allocator.create(Marks);
        m.* = .{};
        p.marks = m;
        break :blk m;
    };
    if (m.count == MARKS) return false;
    m.items[(m.first + m.count) % MARKS] = .{ .at = p.written, .creds = c };
    m.count += 1;
    p.write_creds = c;
    return true;
}

/// Let go of the changes of sender that `u`'s reads have gone past: who
/// sent the byte at `taken` is `read_creds` then.
fn passMarksLocked(u: *Unix) void {
    const m = u.marks orelse return;
    while (m.count != 0 and m.at(0).at <= u.taken) {
        u.read_creds = m.at(0).creds;
        m.first = (m.first + 1) % MARKS;
        m.count -= 1;
    }
}

/// `send`, with files passed along (`parcel`): they travel with the first
/// byte, and are the receiver's socket's once that byte is in (then the
/// call does not fail any more; before, they stay the caller's). At
/// least one byte must be sent with them (`Invalid`), as on Linux. The
/// bytes come with who sent them: `said` (`SCM_CREDENTIALS`, checked by
/// the caller), or the sender's own if either end asked (`credsFor`).
pub fn sendWith(u: *Unix, data: []const u8, nonblock: bool, parcel: ?*Parcel, said: ?Creds) Error!usize {
    const held = lock.acquire();
    defer lock.release(held);
    if (u.kind != .stream) return error.Invalid;
    if (u.seqpacket) return sendMessageLocked(u, data, nonblock, parcel, said);
    if (parcel != null and data.len == 0) return error.Invalid;
    var done: usize = 0;
    while (done < data.len) {
        if (u.state != .connected) return if (done != 0) done else error.NotConnected;
        const p = u.peer orelse return if (done != 0) done else error.Broken;
        if (u.shut_write or u.broken) return if (done != 0) done else error.Broken;
        const room = p.buf.len - p.len;
        // (A change of sender is noted only where there is room for a
        // byte after it.)
        const marked = room != 0 and (markLocked(p, credsFor(said, u, p)) catch return if (done != 0) done else error.OutOfMemory);
        if (!marked) {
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

/// `sendWith` of a `SOCK_SEQPACKET` end: `data` as one message, put in
/// whole once the peer has room for all of it and for one more message
/// (`MESSAGES`), waiting for that unless `nonblock`. `error.TooLong` for
/// one longer than the peer's buffer (`EMSGSIZE`). One of no bytes is a
/// message too. With the lock.
fn sendMessageLocked(u: *Unix, data: []const u8, nonblock: bool, parcel: ?*Parcel, said: ?Creds) Error!usize {
    if (data.len > STREAM_BUFFER) return error.TooLong;
    while (true) {
        if (u.state != .connected) return error.NotConnected;
        const p = u.peer orelse return error.Broken;
        if (u.shut_write or u.broken) return error.Broken;
        const ends = p.ends orelse blk: {
            const e = heap.allocator.create(Ends) catch return error.OutOfMemory;
            e.* = .{};
            p.ends = e;
            break :blk e;
        };
        const fits = p.buf.len - p.len >= data.len and ends.count < MESSAGES;
        const marked = fits and (markLocked(p, credsFor(said, u, p)) catch return error.OutOfMemory);
        if (!marked) {
            if (nonblock) return error.Again;
            if (!io.waitKillable(&p.writers, &lock)) return error.Interrupted;
            continue;
        }
        if (parcel) |pc| {
            pc.at = p.written;
            pc.next = null;
            if (p.parcels_last) |last| last.next = pc else p.parcels = pc;
            p.parcels_last = pc;
        }
        p.put(p.head + p.len, data);
        p.len += data.len;
        p.written += data.len;
        ends.items[(ends.first + ends.count) % MESSAGES] = p.written;
        ends.count += 1;
        _ = p.readers.endAll(0);
        moved(p, true, false);
        return data.len;
    }
}

/// Read from a stream socket: what has come, up to `buf.len`; 0 at the
/// end (the peer closed or shut down its writing, or we shut down our
/// reading). Waits for something unless `nonblock`. With `peek` it is
/// left there.
/// `recv` of a `SOCK_SEQPACKET` socket: the next message, up to
/// `buf.len` of it; `full` its whole length.
pub fn recvMessage(u: *Unix, buf: []u8, nonblock: bool, peek: bool, full: *usize) Error!usize {
    var parcel: ?*Parcel = null;
    defer dropParcels(parcel);
    var creds: ?Creds = null;
    return recvWith(u, buf, nonblock, peek, &parcel, &creds, full);
}

pub fn recv(u: *Unix, buf: []u8, nonblock: bool, peek: bool) Error!usize {
    // Files that came with what is read here are not received: let go of.
    var parcel: ?*Parcel = null;
    defer dropParcels(parcel);
    var creds: ?Creds = null;
    return recvWith(u, buf, nonblock, peek, &parcel, &creds, null);
}

/// `recv`, and the files that were passed along with what it reads
/// (`parcel`: the caller's from here on, to take the files out of and
/// free). A read ends where the next message with files begins, so the
/// files of two messages are never mixed up; one that only looks
/// (`peek`) gets none. With `SO_PASSCRED` on `u`, `creds` is who sent
/// what it reads (all 0 if nothing), and a read ends where the sender
/// changes; without, it is null. Of a `SOCK_SEQPACKET` end, one message
/// (`recvMessageLocked`), whose whole length goes to `full`.
pub fn recvWith(u: *Unix, buf: []u8, nonblock: bool, peek: bool, parcel: *?*Parcel, creds: *?Creds, full: ?*usize) Error!usize {
    const held = lock.acquire();
    defer lock.release(held);
    parcel.* = null;
    // With nothing read, Linux's are all 0 (its `scm_cookie` as cleared).
    creds.* = if (u.passcred) Creds{ .pid = 0, .uid = 0, .gid = 0 } else null;
    if (u.kind != .stream) return error.Invalid;
    if (u.seqpacket) return recvMessageLocked(u, buf, nonblock, peek, parcel, creds, full);
    while (true) {
        if (u.state != .connected and u.state != .closed) return error.NotConnected;
        if (u.len != 0 and buf.len != 0) {
            var n = @min(buf.len, u.len);
            passMarksLocked(u);
            if (u.passcred) {
                creds.* = u.read_creds;
                if (u.marks) |m| if (m.count != 0) {
                    n = @intCast(@min(n, m.at(0).at - u.taken));
                };
            }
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
                passMarksLocked(u); // (room for the changes a writer waits to make)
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

/// `recvWith` of a `SOCK_SEQPACKET` end: the next message, as much of it
/// as `buf` holds, the rest lost unless only looked at (`peek`); its
/// whole length in `full`. With the lock.
fn recvMessageLocked(u: *Unix, buf: []u8, nonblock: bool, peek: bool, parcel: *?*Parcel, creds: *?Creds, full: ?*usize) Error!usize {
    while (true) {
        if (u.state != .connected and u.state != .closed) return error.NotConnected;
        if (u.ends) |e| if (e.count != 0) {
            const size: usize = @intCast(e.front() - u.taken);
            const n = @min(buf.len, size);
            passMarksLocked(u);
            if (u.passcred) creds.* = u.read_creds;
            if (full) |f| f.* = size;
            u.get(u.head, buf[0..n]);
            if (!peek) {
                if (u.parcels) |first| if (first.at == u.taken) {
                    u.parcels = first.next;
                    if (u.parcels == null) u.parcels_last = null;
                    first.next = null;
                    parcel.* = first;
                };
                u.taken += size;
                passMarksLocked(u);
                u.head = (u.head + size) % u.buf.len;
                u.len -= size;
                e.first = (e.first + 1) % MESSAGES;
                e.count -= 1;
                _ = u.writers.endAll(0);
                if (u.peer) |p| moved(p, false, true);
            }
            return n;
        };
        if (u.reset) {
            u.reset = false;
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
    if (u.seqpacket) {
        const e = u.ends orelse return 0;
        return if (e.count == 0) 0 else @intCast(e.front() - u.taken);
    }
    if (u.len == 0) return 0;
    if (u.kind == .stream) return u.len;
    var record: [RECORD]u8 = undefined;
    u.get(u.head, &record);
    return std.mem.readInt(u16, record[0..2], .little) & ~WITH_PARCEL;
}

/// Send `data` as one datagram from `u`: to `target`, or to its peer.
/// Waits for room in the receiver's queue unless `nonblock`.
pub fn sendTo(u: *Unix, target: ?Target, data: []const u8, nonblock: bool) Error!usize {
    return sendToWith(u, target, data, nonblock, null, null);
}

/// A datagram's length in its record, and the mark that files came with
/// it (a datagram is 16 KiB at the most: the top bit is free).
const WITH_PARCEL: u16 = 0x8000;
/// The length of the sender's name in its record, and the mark that who
/// sent it follows the name (`Creds`; a name is 108 bytes at the most).
const WITH_CREDS: u8 = 0x80;
const CREDS_SIZE: usize = 12;

/// `sendTo`, with files passed along (`parcel`): the receiver's socket's
/// once the datagram is queued; the caller's if the call fails. The
/// datagram comes with who sent it: `said` (`SCM_CREDENTIALS`, checked
/// by the caller), or the sender's own if either end asked
/// (`credsFor`).
pub fn sendToWith(u: *Unix, target: ?Target, data: []const u8, nonblock: bool, parcel: ?*Parcel, said: ?Creds) Error!usize {
    if (data.len > DGRAM_MAX) return error.TooLong;
    const held = lock.acquire();
    defer lock.release(held);
    if (u.kind != .dgram) return error.Invalid;
    while (true) {
        if (u.shut_write) return error.Broken;
        const to = if (target) |t| findLocked(t, .dgram, false) orelse return error.Refused else u.peer orelse return error.NotConnected;
        if (to.state == .closed) return error.Refused;
        // A connected socket hears only its peer.
        if (to.peer) |only| {
            if (only != u) return error.Refused;
        }
        const creds = credsFor(said, u, to);
        const with_creds = !creds.eql(.{});
        const need = RECORD + u.name.len + (if (with_creds) CREDS_SIZE else 0) + data.len;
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
        record[2] = u.name.len | (if (with_creds) WITH_CREDS else 0);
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
        if (with_creds) {
            var bytes: [CREDS_SIZE]u8 = undefined;
            std.mem.writeInt(u32, bytes[0..4], creds.pid, .little);
            std.mem.writeInt(u32, bytes[4..8], creds.uid, .little);
            std.mem.writeInt(u32, bytes[8..12], creds.gid, .little);
            to.put(at, &bytes);
            at += CREDS_SIZE;
        }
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
    var creds: ?Creds = null;
    return recvFromWith(u, buf, from, nonblock, peek, &parcel, full, &creds);
}

/// `recvFrom`, and the files that were passed along with the datagram
/// (`parcel`: the caller's from here on; none when only looking), how
/// long the datagram was (`full`, for `MSG_TRUNC`), and, with
/// `SO_PASSCRED` on `u`, who sent it (`creds`: none if it came without;
/// null without `SO_PASSCRED` or a datagram).
pub fn recvFromWith(u: *Unix, buf: []u8, from: ?*Name, nonblock: bool, peek: bool, parcel: *?*Parcel, full: ?*usize, creds: *?Creds) Error!usize {
    const held = lock.acquire();
    defer lock.release(held);
    parcel.* = null;
    creds.* = null;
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
            const name_len: usize = record[2] & ~WITH_CREDS;
            if (from) |f| {
                f.len = @intCast(name_len);
                u.get(u.head + RECORD, f.bytes[0..name_len]);
            }
            const creds_len: usize = if (record[2] & WITH_CREDS != 0) CREDS_SIZE else 0;
            if (u.passcred) creds.* = .{};
            if (creds_len != 0 and u.passcred) {
                var bytes: [CREDS_SIZE]u8 = undefined;
                u.get(u.head + RECORD + name_len, &bytes);
                creds.* = .{
                    .pid = std.mem.readInt(u32, bytes[0..4], .little),
                    .uid = std.mem.readInt(u32, bytes[4..8], .little),
                    .gid = std.mem.readInt(u32, bytes[8..12], .little),
                };
            }
            const n = @min(size, buf.len);
            if (full) |f| f.* = size;
            u.get(u.head + RECORD + name_len + creds_len, buf[0..n]);
            if (!peek) {
                const whole = RECORD + name_len + creds_len + size;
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
            const messages = if (u.ends) |e| e.count != 0 else false;
            return .{
                .in = u.len != 0 or messages or no_more_in,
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

/// Who is at the other end (`SO_PEERCRED`, `SO_PEERGROUPS`), with a
/// reference to its groups the caller gives up (`Peer.release`); null if
/// nobody (see `Unix.peer_cred`). What a connection was made with stays
/// after the peer closes, as on Linux.
pub fn peerCred(u: *Unix) ?Peer {
    const held = lock.acquire();
    defer lock.release(held);
    return if (u.peer_cred) |c| c.copy() else null;
}

/// `SO_PASSCRED`: whether what `u` reads comes with who sent it.
pub fn setPassCred(u: *Unix, on: bool) void {
    const held = lock.acquire();
    defer lock.release(held);
    u.passcred = on;
}

pub fn passCred(u: *Unix) bool {
    const held = lock.acquire();
    defer lock.release(held);
    return u.passcred;
}

/// Whether `u` listens for connections.
pub fn isListening(u: *Unix) bool {
    const held = lock.acquire();
    defer lock.release(held);
    return u.state == .listening;
}
