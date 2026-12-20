//! Open files: what a file descriptor refers to.
//!
//! A descriptor is an index into its process's table of open files
//! (`Process.files`). Several descriptors can refer to one open file
//! (`dup`); it goes when the last of them is closed and no system call is
//! using it any more.
//!
//! ## What is whose
//!
//! - **The open file** holds the offset, what it was opened for, the
//!   `O_APPEND` and `O_NONBLOCK` flags, and what it is open on (a file, a
//!   pipe end, the terminal). Every descriptor on it shares them: `dup`,
//!   `fork` and `execve` make descriptors on the same open file, never a
//!   new one, so a parent and its child read on from the same offset, as
//!   on Linux. Its reference count and these fields are changed
//!   atomically, since the processes that share it have locks of their
//!   own (`retain`, `unref`, `offset`).
//! - **The descriptor** holds only `FD_CLOEXEC` (`Process.fd_info`),
//!   set by `O_CLOEXEC` and the like, cleared by `dup` and `dup2`.
//! - **Inheritance**: a child made by `fork` gets a copy of the table,
//!   each descriptor on the same open file with its flag; `execve` closes
//!   the descriptors marked close-on-exec and keeps the others; threads
//!   share one table. A process the kernel starts gets 0, 1 and 2 on the
//!   terminal and nothing else.
//!
//! ## A descriptor of a name only (`O_PATH`)
//!
//! An open file made with `O_PATH` (`path_flags`) is of what a path came
//! to and opens nothing of it: no device's driver hears of it, a FIFO is
//! not waited for, and nothing is asked of the file's own permission. A
//! directory is held as any open directory is (`dir`), a file of a
//! filesystem by its node, and the path it was found by is kept with it
//! (`path`); what is neither (a symbolic link itself, a device's node, a
//! FIFO, a socket's name, a text the kernel makes) is of the kind `path`
//! and is its path, read where a call asks about it: it is whatever has
//! that name then, and nothing once the name is gone, where Linux still
//! has the thing itself (nothing in the VFS holds one of those without
//! opening it). The system calls
//! that read, write or change through a descriptor do not find such an
//! open file (`syscall.getFile`: `EBADF`); those that only say what it is
//! or start a path at it do (`syscall.getFileAny`: `fstat`, `fstatfs`,
//! `dup`, `fcntl` for the descriptor's flags, `fchdir`, a path from it,
//! `AT_EMPTY_PATH`, passing it over a socket, and its link in
//! `/proc/self/fd`, through which an `open` opens the thing itself).
//!
//! ## Taken back
//!
//! An open file can be revoked (`revoke.zig`): since `dup`, `fork` and
//! passing a descriptor over a socket all make descriptors on the same
//! open file, every one of them loses it at once. The calls that go
//! through a descriptor to its object no longer find it
//! (`syscall.getFile`: `ENODEV`); those of `getFileAny`, and `close`,
//! still do.

const std = @import("std");
const heap = @import("heap.zig");
const epoll = @import("epoll.zig");
const flock = @import("flock.zig");
const pipe = @import("pipe.zig");
const vfs = @import("vfs.zig");
const filemap = @import("filemap.zig");

/// What a file descriptor points at: the node plus the current read position.
pub const OpenFile = struct {
    /// What the descriptor is for.
    kind: Kind = .file,
    /// The file, for `kind == .file`. The open file holds it
    /// (`vfs.release` when it goes), unless its text is `generated`.
    node: vfs.Node = undefined,
    /// Where the next `read` or `write` goes; read and changed with
    /// `getOffset`, `setOffset` and `advance` (atomically: see above).
    offset: u64 = 0,
    /// What the descriptor was opened for (`O_RDONLY`, `O_WRONLY`,
    /// `O_RDWR`), and `O_APPEND`: every write goes to the end.
    readable: bool = true,
    writable: bool = false,
    append: bool = false,
    /// For a file whose contents were made when it was opened (the text
    /// files of `/proc`): the memory `node` reads from, freed with the
    /// open file. Such a file cannot be mapped, since a mapping would
    /// outlive it.
    generated: ?[]u8 = null,
    /// For a directory: the directory itself (`vfs.Dir`: the same one
    /// after a `rename` of it or of a directory above it, and known to be
    /// gone once it is removed), held once. `offset` is then the place in
    /// its listing.
    dir: ?*vfs.Dir = null,
    /// For a file of a filesystem: the mount it was opened in (Linux's
    /// `f_path.mnt`), whose flags its changes and mappings ask
    /// (`vfs.mountFlagsOf`). None for one of no mount.
    mount: vfs.MountRef = .{},
    /// For a file open for writing: the path it was opened by, absolute
    /// and normalized, in memory of the open file's own (what watchers
    /// are told changes by: `inotify.zig`). For one made with `O_PATH`:
    /// the path it was found by, which one of the kind `path` is.
    path: []u8 = &.{},
    /// The counter, for an eventfd; the watch list, for an epoll instance.
    eventfd: *epoll.EventFd = undefined,
    epoll: *epoll.Epoll = undefined,
    /// The pipe, for the two pipe kinds.
    pipe: *pipe.Pipe = undefined,
    /// The instance, for an inotify descriptor.
    inotify: *@import("inotify.zig").Instance = undefined,
    /// The socket, for a socket's descriptor.
    socket: *@import("socket.zig").Socket = undefined,
    /// The pseudo-terminal, for its two ends.
    pty: *@import("pty.zig").Pty = undefined,
    /// The process, for a pidfd (`pidfd.zig`): its handle, held.
    pidfd: *@import("pidfd.zig").Handle = undefined,
    /// The timer, for a timerfd.
    timerfd: *@import("timerfd.zig").TimerFd = undefined,
    /// The open file of an input device, for `input`.
    input: *@import("input/evdev.zig").Client = undefined,
    /// The open file of the DRM device, for its descriptors (`drm/drm.zig`).
    drm: *@import("drm/drm.zig").File = undefined,
    /// The claim of a PCI device handed to a process, for `pcidev`
    /// (`pcidev.zig`).
    pcidev: *@import("pcidev.zig").Claim = undefined,
    /// The open file of a node a driver serves, for `served` (`pcnode.zig`).
    served: *@import("pcnode.zig").File = undefined,
    /// The fences, for a sync file (`sync_file.zig`).
    sync_file: *@import("sync_file.zig").SyncFile = undefined,
    /// The object, for a DRM sync object's descriptor (`drm/syncobj.zig`).
    syncobj: *@import("drm/syncobj.zig").Syncobj = undefined,
    /// The signals a signalfd is for; changed by `signalfd` on it, so read
    /// and written atomically.
    signal_mask: u64 = 0,
    /// `O_NONBLOCK`: reads and writes that would wait fail with `EAGAIN`.
    /// Read and written atomically: descriptors of several processes may
    /// share the open file (after `fork`).
    nonblock: bool = false,
    /// Not 0 for an open file made with `O_PATH`, which opens nothing
    /// (above): the flags `fcntl(F_GETFL)` says of it (`O_PATH`, and
    /// `O_DIRECTORY` and `O_NOFOLLOW` if they were given). Never changed
    /// once it is made.
    path_flags: u32 = 0,
    /// A reference for each descriptor, of any process, and one for every
    /// system call that is using the file right now: another thread may
    /// close the descriptor meanwhile. Changed atomically (`retain`,
    /// `unref`), since processes that share the file have locks of their
    /// own.
    refs: u32 = 1,
    /// A number no other open file has had since boot, given out the
    /// first time it is asked for (`id`). 0 until then. Not the address:
    /// a new open file may be put where a closed one was.
    serial: u64 = 0,
    /// Set once `flock` has been asked for on it: its locks are given up
    /// when it goes (`destroy`).
    locked: bool = false,
    /// Taken back (`revoke.zig`): nothing more is done through any
    /// descriptor of it, in any process. Set once, never cleared; read
    /// and written atomically.
    revoked: bool = false,
    /// The epoll watches on it (`epoll.zig`, under its registry lock):
    /// they end with it.
    epoll_watches: ?*epoll.Watch = null,
    /// For a thread's `comm` in `/proc` opened for writing: whose name a
    /// write sets.
    comm_target: ?struct { pid: u64, tid: u64 } = null,
    /// For a process's `loginuid` in `/proc` opened for writing: whose. A
    /// write sets it, the process's own only (`process.setLoginUid`).
    loginuid_target: ?u64 = null,
    /// For a device's `uevent` file in `/sys` opened for writing: which
    /// (the generated file's kind and argument, `procfs.ueventDevice`); a
    /// write sends the event it names (`uevent.written`).
    uevent_target: ?struct { file: u8, arg: u8 } = null,
    /// For a device opened by its node (`syscall.openNode`): what `stat`
    /// said of the node, which `fstat` says too. `rdev` 0: not opened so.
    device: DeviceNode = .{},
    /// For a file on a disk opened for writing: its object, held, with
    /// this open file one of its writers (`filemap.writerOf`), so that no
    /// program runs from it meanwhile (`ETXTBSY`). Given up when it goes.
    writer: ?*filemap.FileObject = null,
};

/// `of`, a file being opened for writing, one of its file's writers
/// (`writer`), before it is truncated: `TextBusy` (`ETXTBSY`) while a
/// program runs from it, as on Linux.
pub fn startWriting(of: *OpenFile) error{ TextBusy, OutOfMemory }!void {
    of.writer = try filemap.writerOf(&of.node);
}

/// What `startWriting` took, given up (by `destroy`, or by an open that
/// fails after it).
pub fn stopWriting(of: *OpenFile) void {
    if (of.writer) |fo| filemap.putWriter(fo);
    of.writer = null;
}

/// What `stat` said of a device's node when it was opened by it.
pub const DeviceNode = struct {
    ino: u64 = 0,
    dev: u32 = 0,
    rdev: u32 = 0,
    /// Its type and permission bits (`st_mode`).
    mode: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
};

var next_serial: std.atomic.Value(u64) = .init(1);

/// The file `of` is open on, as its locks know it (`flock`, record
/// locks): the mount's device number and the file's inode number, which
/// are the same for every open of it, by any name and from inside a
/// `chroot`, as on Linux. Not the node's own data: a filesystem may
/// give each open a node of its own (myfs does), and two opens of one
/// file would then never be in each other's way. A file of no mount or
/// without a number (a memory file) is known by its node, of which
/// there is one.
pub fn lockKey(of: *const OpenFile) flock.Key {
    if (of.node.dev != 0 and of.node.ino != 0) return .{ .a = of.node.dev, .b = of.node.ino };
    return .{ .a = @intFromPtr(of.node.ops), .b = of.node.ctx };
}

/// `of.serial`, given out now if `of` has none yet. What `epoll` keeps to
/// know a watched open file again.
pub fn id(of: *OpenFile) u64 {
    const have = @atomicLoad(u64, &of.serial, .acquire);
    if (have != 0) return have;
    const fresh = next_serial.fetchAdd(1, .monotonic);
    return @cmpxchgStrong(u64, &of.serial, 0, fresh, .acq_rel, .acquire) orelse fresh;
}

/// What an open descriptor refers to.
pub const Kind = enum {
    /// A file of the filesystem: read with an offset.
    file,
    /// The console: what a process starts with as descriptors 0, 1 and 2.
    /// Writing prints; reading takes the lines the terminal has edited
    /// from the keyboard and the serial line (`tty.zig`).
    console,
    /// The reading and the writing end of a pipe (`pipe.zig`).
    pipe_read,
    pipe_write,
    /// Both ends of one pipe: a FIFO opened for reading and writing.
    pipe_both,
    /// A directory: listed with `getdents64`, and what paths relative to
    /// its descriptor start from.
    directory,
    /// `/dev/null`: reads find the end, writes are thrown away.
    null_device,
    /// `/dev/zero`: reads give zero bytes, writes are thrown away.
    zero_device,
    /// `/dev/urandom` and `/dev/random`: reads give random bytes, writes
    /// are thrown away.
    random_device,
    /// `/dev/full`: reads give zero bytes, writes find no room (`ENOSPC`).
    full_device,
    /// A counter to wait on (`eventfd`), and a set of descriptors to wait
    /// on together (`epoll_create1`): `epoll.zig`.
    eventfd,
    epoll,
    /// Signals of a set, read as `signalfd_siginfo` records (`signalfd`).
    signalfd,
    /// An `inotify` instance: events of watched files, read as records.
    inotify,
    /// A socket (`socket.zig`).
    socket,
    /// The master and the slave end of a pseudo-terminal (`pty.zig`):
    /// `/dev/ptmx` and `/dev/pts/<n>`.
    pty_master,
    pty_slave,
    /// A process (`pidfd_open`, `CLONE_PIDFD`): signalled and waited for
    /// through it, readable once it has ended (`pidfd.zig`).
    pidfd,
    /// A timer, read as the count of its expirations (`timerfd.zig`).
    timerfd,
    /// An input device's event device (`input/evdev.zig`):
    /// `/dev/input/event<n>`.
    input,
    /// `/dev/dri/card0`: the display, through Linux's DRM ioctls, readable
    /// when an event is there (`drm/drm.zig`).
    drm,
    /// `/dev/bus/pci/<address>`: a PCI device claimed by the open file,
    /// readable when an interrupt came (`pcidev.zig`).
    pcidev,
    /// `/dev/<name>` of a device whose driver is a process: its `open`s
    /// and `ioctl`s forwarded to the driver (`pcnode.zig`).
    served,
    /// A sync file: fences of a device's work, readable once all of
    /// them are signalled (`sync_file.zig`).
    sync_file,
    /// A DRM sync object as a descriptor (`SYNCOBJ_HANDLE_TO_FD`), which a
    /// DRM file takes back as a handle; nothing else (`drm/syncobj.zig`).
    syncobj,
    /// A name and nothing opened (`O_PATH` of what is neither a directory
    /// nor a file of a filesystem: a symbolic link itself, a device's
    /// node, a FIFO, a socket's name, a text the kernel makes): the path
    /// in `path`, and for a device's node what `stat` said, in `device`.
    path,
};

/// A node for a file that is `text` in memory, numbered `ino` (not where
/// the text is: that would tell `fstat`'s caller where the kernel is).
pub fn memoryNode(text: []const u8, ino: u64) vfs.Node {
    return .{ .size = text.len, .ctx = @intFromPtr(text.ptr), .ops = &memory_ops, .ino = ino };
}

const memory_ops = vfs.Ops{ .read = readMemory };

fn readMemory(node: *const vfs.Node, offset: u64, buf: []u8) usize {
    if (offset >= node.size) return 0;
    const data: [*]const u8 = @ptrFromInt(node.ctx);
    const n = @min(buf.len, node.size - offset);
    @memcpy(buf[0..n], data[offset..][0..n]);
    return n;
}

/// Free an open file whose last reference is gone, and tell what it was
/// open on.
pub fn destroy(of: *OpenFile) void {
    if (@atomicLoad(?*epoll.Watch, &of.epoll_watches, .acquire) != null) epoll.forgetFile(&of.epoll_watches);
    if (@atomicLoad(bool, &of.locked, .acquire)) {
        flock.releaseAll(id(of));
        @import("reclock.zig").releaseOwner(.{ .open_file = id(of) }, null); // its OFD locks
    }
    switch (of.kind) {
        .pipe_read => pipe.closeEnd(of.pipe, .read),
        .pipe_write => pipe.closeEnd(of.pipe, .write),
        .pipe_both => {
            pipe.closeEnd(of.pipe, .write);
            pipe.closeEnd(of.pipe, .read);
        },
        .file => {
            // The last descriptor of a file written through: watchers hear it.
            if (of.writable and of.path.len != 0) @import("inotify.zig").notify(of.path, @import("inotify.zig").IN.CLOSE_WRITE, 0, false);
            stopWriting(of);
            if (of.generated == null) vfs.release(&of.node);
        },
        .eventfd => epoll.destroyEventFd(of.eventfd),
        .inotify => @import("inotify.zig").destroy(of.inotify),
        .socket => @import("socket.zig").destroy(of.socket),
        .pty_master => @import("pty.zig").closeMaster(of.pty),
        .pty_slave => @import("pty.zig").closeSlave(of.pty),
        .input => @import("input/evdev.zig").close(of.input),
        .epoll => epoll.destroyEpoll(of.epoll),
        .pidfd => @import("pidfd.zig").put(of.pidfd),
        .timerfd => @import("timerfd.zig").destroy(of.timerfd),
        .drm => @import("drm/drm.zig").close(of.drm),
        .pcidev => @import("pcidev.zig").close(of.pcidev),
        .served => @import("pcnode.zig").close(of.served),
        .sync_file => @import("sync_file.zig").destroy(of.sync_file),
        .syncobj => @import("drm/syncobj.zig").release(of.syncobj),
        .console, .null_device, .zero_device, .random_device, .full_device, .directory, .signalfd, .path => {},
    }
    freeContents(of);
    heap.allocator.destroy(of);
}

/// Free the memory an open file owns besides itself.
pub fn freeContents(of: *OpenFile) void {
    if (of.generated) |text| heap.allocator.free(text);
    if (of.path.len != 0) heap.allocator.free(of.path);
    if (of.dir) |d| vfs.dirs.release(d);
    of.generated = null;
    of.path = &.{};
    of.dir = null;
}

/// Take another reference to `of`; the caller holds one already.
pub fn retain(of: *OpenFile) void {
    _ = @atomicRmw(u32, &of.refs, .Add, 1, .monotonic);
}

/// Give up a reference to `of`; frees it with the last one.
pub fn unref(of: *OpenFile) void {
    if (@atomicRmw(u32, &of.refs, .Sub, 1, .acq_rel) == 1) destroy(of);
}

/// Whether `of` has been taken back (`revoke.zig`).
pub fn isRevoked(of: *const OpenFile) bool {
    return @atomicLoad(bool, &of.revoked, .seq_cst);
}

/// Whether `O_NONBLOCK` is set.
pub fn isNonblocking(of: *const OpenFile) bool {
    return @atomicLoad(bool, &of.nonblock, .monotonic);
}

/// Set or clear `O_NONBLOCK`.
pub fn setNonblocking(of: *OpenFile, on: bool) void {
    @atomicStore(bool, &of.nonblock, on, .monotonic);
}

/// The file offset.
pub fn getOffset(of: *const OpenFile) u64 {
    return @atomicLoad(u64, &of.offset, .monotonic);
}

/// Move the file offset to `to`.
pub fn setOffset(of: *OpenFile, to: u64) void {
    @atomicStore(u64, &of.offset, to, .monotonic);
}

/// Move the offset on by `n`; returns where it was.
pub fn advance(of: *OpenFile, n: u64) u64 {
    return @atomicRmw(u64, &of.offset, .Add, n, .monotonic);
}
