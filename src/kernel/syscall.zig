//! System calls: the kernel side of the ABI in `abi/linux.zig`.
//!
//! The ABI is Linux's for x86-64: the number is in RAX, up to six arguments
//! in RDI, RSI, RDX, R10, R8 and R9, and the result comes back in RAX, as a
//! value or as a negated error number (`abi.err`). `docs/syscalls.md` lists
//! the calls. User memory is never dereferenced directly: data is copied to
//! and from kernel buffers with `uaccess`, which fails cleanly on bad pointers.

const std = @import("std");
const kinotify = @import("inotify.zig");
const ktimerfd = @import("timerfd.zig");
const kposix_timer = @import("posix_timer.zig");
const kshm = @import("shm.zig");
const ksocket = @import("socket.zig");
const kunix = @import("unix.zig");
const kbpf = @import("bpf.zig");
const kuevent = @import("uevent.zig");
const scm_creds = @import("scm_creds.zig");
const knetlink = @import("netlink.zig");
const kpacket = @import("packet_socket.zig");
const blk_device = @import("block/device.zig");
const devnode = @import("block/devnode.zig");
const devices = @import("devices.zig");
const Special = devices.Special;
const devtmpfs = @import("fs/devtmpfs.zig");
const tmpfs = @import("fs/tmpfs.zig");
const devpts = @import("fs/devpts.zig");
const proc_fs = @import("fs/proc.zig");
const sysfs = @import("fs/sysfs.zig");
const seed_dev = @import("block/seed.zig");
const knetgrant = @import("netgrant.zig");
const knet = @import("net/stack.zig");
const reclock = @import("reclock.zig");
const kfifo = @import("fifo.zig");
const memfd = @import("memfd.zig");
const rseq = @import("rseq.zig");
const root = @import("root");
const build_options = @import("build_options");

const abi = @import("abi");
const Sys = abi.Sys;
const err = abi.err;
const cpu = @import("../arch/x86_64/cpu.zig");
const nospec = @import("../arch/x86_64/nospec.zig");
const arch = @import("../arch/x86_64/syscall.zig");
const tty = @import("tty.zig");
const kpty = @import("pty.zig");
const kevdev = @import("input/evdev.zig");
const signal = @import("signal.zig");
const heap = @import("heap.zig");
const proc = @import("process.zig");
const thread = @import("thread.zig");
const ipi = @import("../arch/x86_64/ipi.zig");
const percpu = @import("../arch/x86_64/percpu.zig");
const kfutex = @import("futex.zig");
const kpipe = @import("pipe.zig");
const kclock = @import("clock.zig");
const cputime = @import("cputime.zig");
const readiness = @import("readiness.zig");
const kepoll = @import("epoll.zig");
const kpidfd = @import("pidfd.zig");
const kdrm = @import("drm/drm.zig");
const kserved_drm = @import("drm/served.zig");
const ksync_file = @import("sync_file.zig");
const kpcidev = @import("pcidev.zig");
const kpcnode = @import("pcnode.zig");
const open_file = @import("open_file.zig");
const krevoke = @import("revoke.zig");
const procfs = @import("procfs.zig");
const kstats = @import("stats.zig");
const stack_probe = @import("stack_probe.zig");
const kflock = @import("flock.zig");
const OpenFile = open_file.OpenFile;
const pmm = @import("pmm.zig");
const futex = kfutex; // its clock helpers read better by this name
const random = @import("random.zig");
const timer = @import("timer.zig");
const uaccess = @import("uaccess.zig");
const user_memory = @import("user_memory.zig");
const user_range = @import("user_range.zig");
const vfs = @import("vfs.zig");
const pagecache = @import("pagecache.zig");
const kview = @import("view.zig");
const kviewids = @import("viewids.zig");
const kprofiles = @import("profiles.zig");
const kprofile_table = @import("profile_table.zig");
const kcred = @import("cred.zig");
const perm = @import("permission.zig");
const uts = @import("uts.zig");
const fatfs = @import("fs/fatfs.zig");
const fat32 = @import("fs/fat32.zig");
const blockfs = @import("fs/blockfs.zig");
const power = @import("../firmware/power.zig");
const erofsfs = @import("fs/erofsfs.zig");
const myfsfs = @import("fs/myfsfs.zig");

const log = std.log.scoped(.syscall);

/// Size of the kernel bounce buffer used to move data to and from user space.
const CHUNK = 256;

/// The buffer a file's data moves through between the filesystem and
/// user space: `CHUNK` bytes on the stack, or for a file on a disk
/// (`vfs.Ops.on_disk`) and more than that to move, up to 64 KiB of the
/// heap, so that its filesystem is called once a block and not 16 times
/// (the stack one if there is no memory).
const Bounce = struct {
    buf: []u8,
    owned: bool,

    const BIG = 64 * 1024;

    fn of(node: *const vfs.Node, len: u64, chunk: *[CHUNK]u8) Bounce {
        if (!node.ops.on_disk or len <= CHUNK) return .{ .buf = chunk, .owned = false };
        const b = heap.allocator.alloc(u8, @intCast(@min(len, BIG))) catch return .{ .buf = chunk, .owned = false };
        return .{ .buf = b, .owned = true };
    }

    fn deinit(b: Bounce) void {
        if (b.owned) heap.allocator.free(b.buf);
    }
};

/// `AT_FDCWD` as a system call argument.
const CWD: u64 = @bitCast(@as(i64, abi.AT_FDCWD));

/// A descriptor argument as Linux reads it: an `int`, the low 32 bits of
/// the register, the rest ignored. C libraries pass one that way: glibc
/// puts `AT_FDCWD` in with a 32-bit move (`mov $0xffffff9c, %edi`), which
/// leaves the upper half zero; read whole, that is no descriptor at all
/// (busybox's `stat` and `ls` failed with `EBADF` on every relative path).
/// Negative ones come out as numbers no descriptor has.
fn fdArg(v: u64) u64 {
    return @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(v))))));
}

/// A path a program gave, walked: absolute and plain, relative to the
/// process's working directory, or to the directory a descriptor is open
/// on, unless it starts with a slash. The text is copied from the
/// program once and walked where it lies (`vfs.walkGiven`,
/// `Walking.prepareGiven`); in a view that moves it is made plain first
/// (`vfs.normalize`) and walked from a copy. It lives in heap memory,
/// three buffers of `PATH_MAX` bytes being too much for a kernel stack:
/// `deinit` when done.
const Path = struct {
    storage: []u8,
    text: []const u8,
    /// The last part of the path as the program gave it, before symbolic
    /// links were followed: the name `execve` gives a process, as Linux's
    /// `comm` does.
    plain_name: []const u8 = &.{},
    /// The whole path as the program named it: absolute and plain, no
    /// link followed, and in a view that moves as the view shows it.
    /// What a script is told it was run by (`execve`). Empty where it was
    /// named from a base the view does not show.
    named: []const u8 = &.{},
    /// The program ended it with a slash: it has to name a directory.
    directory_wanted: bool,
    /// What the walk of the path found it to name in its filesystem
    /// (`vfs.walk`): `namedWalked` and the calls it is given to walk
    /// nothing again. What it was when the path was made: for the first
    /// look at the path, not after the call has changed a name.
    walked: vfs.Walked = .{},
    /// The path began at a held directory (the working directory, a
    /// descriptor's), whose path was read at the count `seen`
    /// (`vfs.dirs`): `movedSince`.
    relative: bool = false,
    seen: u64 = 0,
    /// The path is that of a held directory that was removed, itself
    /// (`.` there), for a caller that acts on the object
    /// (`fromObjects`; `walked.object` is set): held here.
    object: ?*vfs.Dir = null,
    /// The walk went through a link: `named` and `plain_name` are of the
    /// path it came to, until `namedAgain` (`execve` alone asks).
    linked: bool = false,

    fn deinit(self: *Path) void {
        if (self.object) |d| vfs.dirs.release(d);
        putPathBuffer(self.storage);
    }

    /// Whether a directory was renamed or removed, or is being, since
    /// the path was made from a held directory: what a call after the
    /// walk asked a filesystem by the path's text may have been asked by
    /// a path that directory no longer has, and the call that failed so
    /// is made again from its walk.
    fn movedSince(self: *const Path) bool {
        return self.relative and !vfs.dirs.steady(self.seen);
    }

    const Result = union(enum) { path: Path, fail: u64 };

    /// The path at the user address `ptr`, relative to `dirfd` (`CWD` for
    /// the working directory). Errors are system call results: `EFAULT`
    /// if it cannot be read, `ENAMETOOLONG` if it or what it comes to does
    /// not fit `PATH_MAX` bytes or has a part of more than 255, `ENOENT`
    /// if it is empty, `EBADF` and `ENOTDIR` for a `dirfd` that is not an
    /// open directory (only looked at for a relative path), `ENOMEM`,
    /// `ELOOP` for more than 40 symbolic links.
    ///
    /// Symbolic links are followed in every part of the path, the last
    /// too: `fromNoFollow` leaves the last one alone (unless the path ends
    /// in a slash, which asks for what it points to).
    inline fn from(dirfd: u64, ptr: u64) Result {
        return fromFollowing(dirfd, ptr, true);
    }

    inline fn fromNoFollow(dirfd: u64, ptr: u64) Result {
        return fromFollowing(dirfd, ptr, false);
    }

    /// `from` (`fromNoFollow` without `follow_last`) of a path the kernel
    /// has copied already: the path of a `sockaddr_un`, which ends where
    /// its length does if it has no NUL before (Linux's
    /// `unix_mkname_bsd`), so is not a string to read at the address.
    fn fromGiven(dirfd: u64, text: []const u8, follow_last: bool) Result {
        return fromWalk(dirfd, 0, follow_last, false, text);
    }

    /// `raw`, a relative path, made absolute and plain in `out` from the
    /// held directory `d`, as it is now: its path is read with nothing
    /// held and nothing written, and what was made of it used only if no
    /// directory was renamed or removed meanwhile (`vfs.dirs`), else
    /// made again. Into `w`: the count the directory was read at
    /// (`seen`), whether the path is a shown one (`shown`: as
    /// `plainFromUser`), and where the walk starts (`from`): at the
    /// directory, if the path stays in it and the directory has a place
    /// to start at, with none of the names above it looked at; else at
    /// the root. A start at the directory takes along what the object
    /// keeps of the directory's permission bits (`vfs.From.of`), read
    /// here, while the caller has the object: the walk is made after
    /// the caller let it go, and reads nothing of it.
    ///
    /// A path that stays in a directory that was removed names nothing
    /// (`error.NotFound`, as Linux's `ENOENT` there), but the directory
    /// itself (`.`) for a caller that acts on the object (`w.objects`):
    /// it is handed over held (`w.object`), as Linux's `stat(".")` and
    /// `openat(fd, ".")` there are of the directory that is no more. One
    /// that leaves it by `..` is taken from where it was.
    ///
    /// A path that leaves the directory by `..` starts at the directory
    /// above it that it stays in, where the tree of held directories
    /// knows it (`vfs.dirs.handlesOf`): `..` is the directory's parent,
    /// as Linux's `d_parent`, wherever it is now, and is walked from its
    /// object, not from the root; in one that was removed, nothing is
    /// found. One moved out of its mount's reach through another mount
    /// (`vfs.dirs.isOutside`) is taken as removed.
    fn fromHeld(d: *vfs.Dir, v: ?*const kview.View, raw: []const u8, out: []u8, base_buf: []u8, w: *Walking) vfs.Error![]const u8 {
        const moving = kview.isMoving(v);
        while (true) {
            const s = vfs.dirs.seen();
            const text = vfs.dirs.textOf(d);
            const handles = vfs.dirs.handlesOf(d);
            var is_shown = moving;
            const base = if (moving) kview.shownOf(v, text, base_buf) orelse blk: {
                is_shown = false;
                break :blk text;
            } else text;
            const result = vfs.normalize(out, base, raw);
            var inside = false;
            var itself = false;
            var starts = false;
            var up: ?vfs.Above = null;
            if (result) |plain| {
                inside = kview.within(plain, base);
                itself = inside and plain.len == base.len;
                starts = inside;
            } else |_| {}
            // (Most paths have no `..`: nothing more is read of them.)
            if (!is_shown and handles.len > 1 and std.mem.indexOf(u8, raw, "..") != null) up = vfs.Above.of(d, text, handles, raw, s);
            const outside = vfs.dirs.isOutside(d);
            const gone = vfs.dirs.isGone(d) or outside;
            const start: vfs.From = if (up) |a| a.from else .of(d, text.len, s);
            if (!vfs.dirs.still(s)) continue;
            w.relative = true;
            w.shown = is_shown;
            w.seen = s;
            w.from = start;
            // (Its text is where it was last seen through its mount, which
            // nothing goes by: no path is made from it.)
            if (outside) inside = true;
            if (up) |a| if (!outside) {
                if (a.gone) return error.NotFound;
                return result;
            };
            if (!starts or gone) w.from.id = 0;
            if (gone and inside) {
                if (!(w.objects and itself)) return error.NotFound;
                w.object = vfs.dirs.retain(d);
            }
            return result;
        }
    }

    /// The first half of `fromFollowing`: the path at the user address
    /// `ptr` copied into `raw_buf` and made absolute and plain in `out`
    /// (`w.plain`), against the working directory or the directory
    /// `w.dirfd`; 0, the system call's error, or `AGAIN`. Its own
    /// function, not inlined: its temporaries stay out of the frame that
    /// is on the stack while links are followed (through a filesystem on
    /// a disk, the deepest the kernel's stack goes).
    ///
    /// In a view that moves (`view.zig`) the path is made plain as it is
    /// shown, so that `..` stays at the view's root: against the working
    /// directory or the directory as the view shows it, in `base_buf`
    /// (`w.shown`: the walk then makes it the path it is). A base the
    /// view does not show (one from before the view, which an open
    /// directory is a capability to) is taken as the path it is: what the
    /// path comes to is then held to the view's paths alone, as in a view
    /// that does not move.
    ///
    /// `AGAIN`: the path is relative, and a directory is being renamed or
    /// removed (`vfs.dirs.isMoving`): the base's path may be behind its
    /// filesystem, and the caller waits for the move and comes again.
    ///
    /// (The copy from user memory and the rest in frames of their own:
    /// the copy can fault, and the page be read from a disk on top of it,
    /// with no more than the frames of its callers under it.)
    noinline fn plainFromUser(p: *proc.Process, v: ?*const kview.View, w: *Walking, ptr: u64, raw_buf: []u8, out: []u8, base_buf: []u8) u64 {
        var len: usize = 0;
        const failed = rawFromUser(w, ptr, raw_buf, &len);
        if (failed != 0) return failed;
        return plainOf(p, v, w, raw_buf[0..len], out, base_buf);
    }

    /// For `plainFromUser`: the path as the program gave it, into
    /// `raw_buf`, its length into `len`; 0, or the error.
    noinline fn rawFromUser(w: *const Walking, ptr: u64, raw_buf: []u8, len: *usize) u64 {
        if (w.given) |g| {
            if (g.len >= raw_buf.len) return err(.NAMETOOLONG);
            @memcpy(raw_buf[0..g.len], g);
            len.* = g.len;
            return 0;
        }
        len.* = uaccess.copyStringFromUser(raw_buf, ptr) catch |e| return switch (e) {
            error.Fault => err(.FAULT),
            error.TooLong => err(.NAMETOOLONG),
        };
        return 0;
    }

    /// For `plainFromUser`: the path `raw` as the program gave it made
    /// plain, into `out`.
    noinline fn plainOf(p: *proc.Process, v: ?*const kview.View, w: *Walking, raw: []const u8, out: []u8, base_buf: []u8) u64 {
        const len = raw.len;
        if (len == 0) return err(.NOENT);
        w.shown = kview.isMoving(v);
        w.directory_wanted = raw[len - 1] == '/';
        // The base is a held directory, read as it is now (`fromHeld`):
        // the working directory is the process's while its lock is held,
        // a descriptor's while this call holds the open file.
        const result = if (raw[0] == '/')
            vfs.normalize(out, "/", raw)
        else held: {
            if (vfs.dirs.isMoving()) return AGAIN;
            if (w.dirfd == CWD) {
                const held = p.files_lock.acquire();
                defer p.files_lock.release(held);
                break :held fromHeld(proc.cwdSlot(p).*.?, v, raw, out, base_buf, w);
            }
            w.relative_to_dir = true;
            var rights: proc.Rights = undefined;
            const of = getFileRights(w.dirfd, &rights) orelse return badFd(w.dirfd);
            defer putFile(of);
            if (!rights.lookup) return err(.PERM);
            if (of.kind != .directory) return err(.NOTDIR);
            break :held fromHeld(of.dir.?, v, raw, out, base_buf, w);
        };
        w.plain = result catch |e| return vfsError(e);
        return 0;
    }

    /// `plainOf` for a view that does not move: nothing is made plain.
    /// The path as the program gave it, `len` bytes copied to where the
    /// walk reads it (`Walking.area`, at `Walking.GIVEN_AT`), is set up to be
    /// walked as it is (`vfs.walkGiven`): from the root if it begins with
    /// a slash, else from the working directory or the directory
    /// `w.dirfd`, whose path is copied in front of it (`heldGiven`). 0,
    /// the system call's error, or `AGAIN`, as `plainFromUser`.
    noinline fn givenOf(p: *proc.Process, w: *Walking, len: usize) u64 {
        if (len == 0) return err(.NOENT);
        const raw = w.area()[Walking.GIVEN_AT..][0..len];
        w.directory_wanted = raw[len - 1] == '/';
        w.g = .{ .buf = w.storage, .split = abi.PATH_MAX, .base = Walking.GIVEN_AT, .len = 0, .pos = Walking.GIVEN_AT, .end = @intCast(Walking.GIVEN_AT + len) };
        if (raw[0] == '/') return 0;
        if (vfs.dirs.isMoving()) return AGAIN;
        const result = held: {
            if (w.dirfd == CWD) {
                const held = p.files_lock.acquire();
                defer p.files_lock.release(held);
                break :held heldGiven(proc.cwdSlot(p).*.?, w, raw);
            }
            w.relative_to_dir = true;
            var rights: proc.Rights = undefined;
            const of = getFileRights(w.dirfd, &rights) orelse return badFd(w.dirfd);
            defer putFile(of);
            if (!rights.lookup) return err(.PERM);
            if (of.kind != .directory) return err(.NOTDIR);
            break :held heldGiven(of.dir.?, w, raw);
        };
        result catch |e| return vfsError(e);
        return 0;
    }

    /// `fromHeld` for a path walked as it was given: the path of the
    /// held directory `d`, as it is now, copied in front of the relative
    /// path `raw` (which is at `Walking.GIVEN_AT` of `w.area()`), a byte left
    /// between the two for the slash, and where the walk starts
    /// (`w.from`, `w.g`): at the directory. The path is not read here
    /// beyond the `.` and `..` it begins with: what comes after is the
    /// walk's.
    ///
    /// A path that begins with `..` starts at the directory above that
    /// those lead to, where the tree of held directories knows it
    /// (`vfs.Above`): the parent of a held directory is its parent
    /// wherever it is now, and is walked from its object; where the tree
    /// does not know it, at the path the directory's has above it, from
    /// the root. In a directory that was removed nothing is found
    /// (`error.NotFound`), but the directory itself (a path of `.` alone)
    /// for a caller that acts on the object, and what `..` leads to.
    /// The rest as `fromHeld`.
    fn heldGiven(d: *vfs.Dir, w: *Walking, raw: []const u8) vfs.Error!void {
        var lead: usize = 0;
        var ups: usize = 0;
        while (lead < raw.len) {
            if (raw[lead] == '/') {
                lead += 1;
            } else if (raw[lead] != '.') {
                break;
            } else if (lead + 1 == raw.len or raw[lead + 1] == '/') {
                lead += 1;
            } else if (raw[lead + 1] == '.' and (lead + 2 == raw.len or raw[lead + 2] == '/')) {
                lead += 2;
                ups += 1;
            } else break;
        }
        const itself = ups == 0 and lead == raw.len;
        const area = w.area();
        while (true) {
            const s = vfs.dirs.seen();
            const text = vfs.dirs.textOf(d);
            const up: ?vfs.Above = if (ups != 0) vfs.Above.of(d, text, vfs.dirs.handlesOf(d), raw[0..lead], s) else null;
            const outside = vfs.dirs.isOutside(d);
            const gone = vfs.dirs.isGone(d) or outside;
            var start: vfs.From = .of(d, text.len, s);
            var len = text.len;
            if (up) |a| {
                start = a.from;
                len = @min(a.from.len, text.len);
            } else if (ups != 0) {
                // Not known to the tree: by the path, from the root.
                start.id = 0;
                for (0..ups) |_| len = @max(std.mem.lastIndexOfScalar(u8, text[0..len], '/') orelse 0, 1);
                start.len = @intCast(len);
            }
            // (The root's path is the slash every path walked begins
            // with: none of it is copied.)
            const kept = if (len <= 1) 0 else len;
            const fits = kept < abi.PATH_MAX;
            if (fits) @memcpy(area[Walking.GIVEN_AT - 1 - kept ..][0..kept], text[0..kept]);
            if (!vfs.dirs.still(s)) continue;
            if (!fits) return error.NameTooLong;
            w.relative = true;
            w.seen = s;
            w.from = start;
            w.g.base = @intCast(Walking.GIVEN_AT - 1 - kept);
            w.g.len = @intCast(kept);
            if (ups != 0) w.g.pos = @intCast(Walking.GIVEN_AT + lead);
            if (up) |a| if (!outside) {
                if (a.gone) return error.NotFound;
                return;
            };
            if (ups != 0 or gone) w.from.id = 0;
            // (One outside its mount's reach has no path to go by: its
            // text is where it was last seen through the mount.)
            if (gone and (ups == 0 or outside)) {
                if (!(w.objects and itself)) return error.NotFound;
                w.object = vfs.dirs.retain(d);
            }
            return;
        }
    }

    /// For `execve` of a path that went through a link (`linked`): the
    /// path as the program named it, absolute and plain with no link
    /// followed (`named`, `plain_name`), which the walk does not make:
    /// read from the program again and made plain, in the buffer the
    /// walk read links' targets into. Left as the path the walk came to
    /// where the path has a `..` in it (after a link that is the
    /// directory above what the link leads to, which the text does not
    /// say), and where it cannot be read or made now.
    noinline fn namedAgain(self: *Path, dirfd_arg: u64, ptr: u64) void {
        const p = thread.current().process orelse return;
        const raw_buf = heap.allocator.alloc(u8, abi.PATH_MAX) catch return;
        defer heap.allocator.free(raw_buf);
        const len = uaccess.copyStringFromUser(raw_buf, ptr) catch return;
        const raw = raw_buf[0..len];
        if (len == 0) return;
        var parts = std.mem.splitScalar(u8, raw, '/');
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part, "..")) return;
        }
        const out = self.storage[0 .. abi.PATH_MAX - 1];
        var plain: []const u8 = undefined;
        if (raw[0] == '/') {
            plain = vfs.normalize(out, "/", raw) catch return;
        } else {
            const dirfd = fdArg(dirfd_arg);
            const base = (if (dirfd == CWD) cwd: {
                const d = cwdHeld(p);
                defer vfs.dirs.release(d);
                break :cwd DirText.of(d);
            } else dirTextOf(dirfd)) orelse return;
            defer base.deinit();
            plain = vfs.normalize(out, base.text, raw) catch return;
        }
        self.named = plain;
        self.plain_name = if (std.mem.lastIndexOfScalar(u8, plain, '/')) |i| plain[i + 1 ..] else plain;
    }

    /// (Its frame, and `Walking.walk`'s, are on the stack under the walk,
    /// which goes deep, through links, an overlay and a filesystem on a
    /// disk: what comes before and after the walk is done in functions of
    /// their own in a Debug build, which inlines nothing; a release build
    /// inlines them, `Walk.stepIn`.)
    inline fn fromFollowing(dirfd_arg: u64, ptr: u64, follow_last: bool) Result {
        return fromWalk(dirfd_arg, ptr, follow_last, false, null);
    }

    /// `fromFollowing` for a caller that acts on the object where the
    /// path ends at a link that leads to one and the link is followed
    /// (`/proc/self/fd/<n>`, `/proc/self/cwd`: `objectOf`), or is that of
    /// a held directory that was removed (`.` in it): the walk stops
    /// there (`Path.walked.object`), and the caller has to look. Other
    /// callers follow such a link by its text, as any, and find nothing
    /// in a removed directory.
    inline fn fromObjects(dirfd_arg: u64, ptr: u64, follow_last: bool) Result {
        return fromWalk(dirfd_arg, ptr, follow_last, true, null);
    }

    fn fromWalk(dirfd_arg: u64, ptr: u64, follow_last: bool, objects: bool, given: ?[]const u8) Result {
        const p = thread.current().process orelse return .{ .fail = err(.NOSYS) };
        const storage = getPathBuffer() orelse return .{ .fail = err(.NOMEM) };
        var w: Walking = .{ .storage = storage, .dirfd = fdArg(dirfd_arg), .follow = follow_last, .objects = objects, .given = given };
        // (The steps are part of this function in a release build, as
        // they were when nothing else made them: `again` makes them too,
        // and a function made in two places is not inlined by itself.)
        // (A Debug build makes the steps as plain calls: an `@call` there
        // keeps a copy of its arguments' tuple in this frame, which is
        // under the whole walk.)
        var fail: u64 = undefined;
        if (small_frames) {
            fail = w.prepare(p, ptr);
            if (fail == 0) fail = if (w.as_given) w.walkGiven() else w.walk();
            if (fail == 0) fail = w.finish();
        } else {
            fail = @call(hot_call, Walking.prepare, .{ &w, p, ptr });
            if (fail == 0) fail = if (w.as_given) @call(hot_call, Walking.walkGiven, .{&w}) else @call(hot_call, Walking.walk, .{&w});
            if (fail == 0) fail = @call(hot_call, Walking.finish, .{&w});
        }
        w.over();
        // A path from a held directory, with a directory renamed or
        // removed beside its walk: made and walked again (`again`). A
        // path from the root reads nothing of a held directory.
        if (fail == AGAIN or w.relative and !vfs.dirs.steady(w.seen) or w.stale(fail)) fail = again(&w, p, ptr, follow_last);
        if (fail != 0) {
            if (w.object) |d| vfs.dirs.release(d);
            putPathBuffer(storage);
            return .{ .fail = fail };
        }
        return .{ .path = .{ .storage = storage, .text = w.text, .plain_name = w.plain_name, .named = w.named, .directory_wanted = w.directory_wanted, .walked = w.walked, .relative = w.relative, .seen = w.seen, .object = w.object, .linked = w.as_given and w.g.linked } };
    }

    /// `fromObjects`, the path made in `out` and the system call's error
    /// returned (0: none; `out` is not to be used after another). For
    /// `stat`, whose frame is on the stack under a filesystem read cold
    /// (the deepest the test suite goes): a `Result` taken apart there
    /// is the path twice in that frame. The same steps as `fromWalk`.
    inline fn fromObjectsInto(out: *Path, dirfd_arg: u64, ptr: u64, follow_last: bool) u64 {
        return fromWalkInto(out, dirfd_arg, ptr, follow_last, true, null);
    }

    /// `fromWalk`, the path made in `out` (`fromObjectsInto`; `pathInto`
    /// of a path not followed at its end).
    fn fromWalkInto(out: *Path, dirfd_arg: u64, ptr: u64, follow_last: bool, objects: bool, given: ?[]const u8) u64 {
        const p = thread.current().process orelse return err(.NOSYS);
        const storage = getPathBuffer() orelse return err(.NOMEM);
        var w: Walking = .{ .storage = storage, .dirfd = fdArg(dirfd_arg), .follow = follow_last, .objects = objects, .given = given };
        // (A Debug build makes the steps as plain calls: an `@call` there
        // keeps a copy of its arguments' tuple in this frame, which is
        // under the whole walk.)
        var fail: u64 = undefined;
        if (small_frames) {
            fail = w.prepare(p, ptr);
            if (fail == 0) fail = if (w.as_given) w.walkGiven() else w.walk();
            if (fail == 0) fail = w.finish();
        } else {
            fail = @call(hot_call, Walking.prepare, .{ &w, p, ptr });
            if (fail == 0) fail = if (w.as_given) @call(hot_call, Walking.walkGiven, .{&w}) else @call(hot_call, Walking.walk, .{&w});
            if (fail == 0) fail = @call(hot_call, Walking.finish, .{&w});
        }
        w.over();
        if (fail == AGAIN or w.relative and !vfs.dirs.steady(w.seen) or w.stale(fail)) fail = again(&w, p, ptr, follow_last);
        if (fail != 0) {
            if (w.object) |d| vfs.dirs.release(d);
            putPathBuffer(storage);
            return fail;
        }
        w.pathInto(out);
        return 0;
    }

    /// How often a path from a held directory is walked again because a
    /// directory was renamed or removed beside its walk, before it is
    /// walked with no such change beside it (`vfs.dirs.movesLock`).
    const AGAIN_TRIES = 4;

    /// `fromWalk`'s walk made again: a path from a held directory is
    /// walked by the path that directory had when the walk began, and a
    /// directory was renamed or removed meanwhile (which may have been
    /// that one, or one above it), so what the walk found, or did not
    /// find, may be of the old path. The move is waited for, and the
    /// path made and walked again; after `AGAIN_TRIES` times with the
    /// moves held off, so a program that renames directories without end
    /// starves nobody and no walk ever goes by a path its filesystem has
    /// left.
    noinline fn again(w: *Walking, p: *proc.Process, ptr: u64, follow_last: bool) u64 {
        var tries: u8 = 0;
        var locked = false;
        defer if (locked) vfs.dirs.movesUnlock();
        while (true) : (tries += 1) {
            if (w.object) |d| vfs.dirs.release(d);
            if (tries < AGAIN_TRIES) {
                vfs.dirs.awaitMoves();
            } else if (!locked) {
                vfs.dirs.movesLock();
                locked = true;
            }
            w.* = .{ .storage = w.storage, .dirfd = w.dirfd, .follow = follow_last, .objects = w.objects, .given = w.given };
            const fail = w.all(p, ptr);
            if (fail == AGAIN) continue;
            if (w.stale(fail)) continue;
            if (!w.relative or locked or vfs.dirs.steady(w.seen)) return fail;
        }
    }

    /// `fromFollowing`'s walk of a path, in the steps it is made in.
    const Walking = struct {
        /// The `Path`'s buffers: what the program gave, the path made
        /// plain, and the path walked to (before, where a base is shown).
        storage: []u8,
        dirfd: u64,
        /// The last part's link is followed.
        follow: bool,
        plain: []const u8 = &.{},
        directory_wanted: bool = false,
        /// The path is relative to a directory's descriptor.
        relative_to_dir: bool = false,
        /// The path is a shown one, of a view that moves.
        shown: bool = false,
        /// Within the process's view, everywhere on the way
        /// (`view.zig`); relative to an open directory, anywhere beneath
        /// it as well.
        reach: Reach = .{ .view = null, .beneath = null },
        allowed: ?vfs.Allowed = null,
        text: []const u8 = &.{},
        plain_name: []const u8 = &.{},
        named: []const u8 = &.{},
        walked: vfs.Walked = .{},
        /// The path began at a held directory (the working directory, a
        /// descriptor's), whose path was read at the count `seen`
        /// (`vfs.dirs.seen`), and whose place the walk starts at
        /// (`from`; its `id` 0: at the root).
        relative: bool = false,
        seen: u64 = 0,
        from: vfs.From = .{ .slot = 0, .instance = 0, .id = 0, .handle = 0, .len = 0, .seen = 0 },
        /// The walk stops at a link that leads to an object (`vfs.walk`).
        objects: bool = false,
        /// The path is that of a held directory that was removed, itself,
        /// for a caller that acts on the object (`fromHeld`): held.
        object: ?*vfs.Dir = null,
        /// The path as the kernel has it already, instead of a string at
        /// the user address (`fromGiven`): a `sockaddr_un`'s, which need
        /// not end in a NUL.
        given: ?[]const u8 = null,
        /// The path is walked as it was given (`prepareGiven`, in a view
        /// that does not move): where it and the directory it starts at
        /// are, and whether the walk went through a link (`vfs.Given`).
        as_given: bool = false,
        g: vfs.Given = undefined,

        /// Where a path walked as it was given is copied to in `area`:
        /// the program's text from here on, the path of the directory a
        /// relative one starts at in front of it.
        const GIVEN_AT = abi.PATH_MAX;

        /// For a path walked as it was given: where it is walked, the
        /// second and third of the `Path`'s buffers as one. The first is
        /// where a link's target is read.
        fn area(w: *const Walking) []u8 {
            return w.storage[abi.PATH_MAX..];
        }

        fn rawBuf(w: *const Walking) []u8 {
            return w.storage[0..abi.PATH_MAX];
        }

        /// One byte less than the buffer: a path is at most `PATH_MAX - 1`
        /// bytes, so that it fits a buffer of `PATH_MAX` with its NUL.
        fn followedBuf(w: *const Walking) []u8 {
            return w.storage[2 * abi.PATH_MAX ..][0 .. abi.PATH_MAX - 1];
        }

        /// The walk is over, or was not made: what said where it may
        /// reach is given back, and what the walk asked of the held
        /// directory it started at is kept with that directory
        /// (`keepStart`).
        fn over(w: *Walking) void {
            w.reach.deinit();
            if (w.from.fresh) w.keepStart();
        }

        /// A checked walk asked the filesystem for the permission bits
        /// of the held directory it started at, and has them in its
        /// start (`vfs.From.fresh`): they are kept in the directory's
        /// object, for the next walk from it. The walk had no hold of
        /// the object (the path is made while the caller has the
        /// directory, and walked after), so it is taken again here, as
        /// the path was made from it: the working directory under the
        /// process's lock, a descriptor's by its open file. That may be
        /// another object by now (the working directory was changed,
        /// the descriptor closed and its number given again), and the
        /// bits are kept only where it is one of the same directory
        /// (`vfs.From.keep`). Seldom: once for a directory, and again
        /// after a `chmod` or `chown` of any.
        noinline fn keepStart(w: *Walking) void {
            const p = thread.current().process orelse return;
            if (w.dirfd == CWD) {
                const held = p.files_lock.acquire();
                defer p.files_lock.release(held);
                w.from.keep(proc.cwdSlot(p).*.?);
                return;
            }
            const of = getFile(w.dirfd) orelse return;
            defer putFile(of);
            if (of.kind == .directory) w.from.keep(of.dir.?);
        }

        /// Whether the walk, which failed with `fail`, went by a view
        /// that is the caller's no more: a `pivot_root` of its table gave
        /// its process the view with the new root beside the walk, and
        /// the mounts the old root named may have left the table. Walked
        /// again, by the view it has now. (A walk that came to a path in
        /// no mount by such a view says `AGAIN` itself, `Reach.atEnd`;
        /// one that found its name is asked nothing.)
        inline fn stale(w: *const Walking, fail: u64) bool {
            if (fail == 0) return false;
            return w.staleNow();
        }

        noinline fn staleNow(w: *const Walking) bool {
            @branchHint(.cold);
            return w.reach.view != viewNow();
        }

        /// The steps, one after another; 0, the system call's error, or
        /// `AGAIN`.
        fn all(w: *Walking, p: *proc.Process, ptr: u64) u64 {
            var fail = w.prepare(p, ptr);
            if (fail == 0) fail = if (w.as_given) w.walkGiven() else w.walk();
            if (fail == 0) fail = w.finish();
            w.over();
            return fail;
        }

        /// The path at the user address `ptr` made plain, and what may be
        /// reached set up; 0, the system call's error, or `AGAIN`.
        fn prepare(w: *Walking, p: *proc.Process, ptr: u64) u64 {
            const out = w.storage[abi.PATH_MAX..][0 .. abi.PATH_MAX - 1];
            const v = proc.viewOf(p);
            w.reach.view = v; // (what a walk that fails is asked by: `fromWalk`)
            // Only a view that moves has its paths made plain before the
            // walk: any other path is walked as it was given.
            if (!kview.isMoving(v)) return w.prepareGiven(p, v, ptr);
            // (`plainFromUser`'s two steps, each from this frame: the copy,
            // which can fault, has nothing more under it.)
            var len: usize = 0;
            var failed = rawFromUser(w, ptr, w.rawBuf(), &len);
            if (failed != 0) return failed;
            failed = plainOf(p, v, w, w.rawBuf()[0..len], out, w.followedBuf());
            if (failed != 0) return failed;
            if (w.shown or !kview.isMoving(v)) w.named = w.plain;
            // A shown path is made the path it is by the walk, which asks
            // the view of that.
            w.reach = .{
                .view = v,
                // (Only a view asks what is beneath: without one, all is
                // reached.)
                .beneath = if (w.relative_to_dir and v != null) dirTextOf(w.dirfd) else null,
                .shown = w.shown,
            };
            if (!w.shown and !w.reach.allows(w.plain)) return err(.NOENT);
            w.allowed = w.reach.check();
            w.follow = w.follow or w.directory_wanted;
            return 0;
        }

        /// `prepare` for a path walked as it was given: copied once, to
        /// where it is walked (`givenOf`), with no pass over it.
        fn prepareGiven(w: *Walking, p: *proc.Process, v: ?*kview.View, ptr: u64) u64 {
            w.as_given = true;
            var len: usize = 0;
            var failed = rawFromUser(w, ptr, w.area()[GIVEN_AT..], &len);
            if (failed != 0) return failed;
            failed = givenOf(p, w, len);
            if (failed != 0) return failed;
            // (The view is asked of each path the walk reaches, and of
            // the one it comes to.)
            w.reach = .{ .view = v, .beneath = if (w.relative_to_dir and v != null) dirTextOf(w.dirfd) else null };
            w.allowed = w.reach.check();
            w.follow = w.follow or w.directory_wanted;
            return 0;
        }

        /// The one walk of the path this call makes: its links followed,
        /// and what it names found on the way. What the program gave is
        /// no longer needed: its buffer is space to work in. From a frame
        /// that holds nothing else. (A removed directory itself is not
        /// walked to: its path names nothing, or another.)
        fn walk(w: *Walking) u64 {
            if (w.object != null) {
                w.text = w.plain;
                w.walked = .{ .object = true };
                return 0;
            }
            w.text = vfs.walk(w.followedBuf(), w.rawBuf(), w.plain, w.follow, w.allowed, &w.walked, w.objects, if (w.from.id != 0) &w.from else null) catch |e| return walkErrno(e);
            return 0;
        }

        /// `walk` for a path walked as it was given (`as_given`,
        /// `vfs.walkGiven`), which its callers make in its place.
        ///
        /// (Its frame is under the whole walk: the removed directory
        /// itself, which is not walked, is seen to in a function of its
        /// own.)
        fn walkGiven(w: *Walking) u64 {
            if (w.object != null) return w.objectGiven();
            w.text = vfs.walkGiven(&w.g, w.follow, w.allowed, &w.walked, w.objects, if (w.from.id != 0) &w.from else null) catch |e| return walkErrno(e);
            return 0;
        }

        fn objectGiven(w: *Walking) u64 {
            if (w.g.len == 0) w.area()[w.g.base] = '/';
            w.text = w.area()[w.g.base..][0..@max(w.g.len, 1)];
            w.walked = .{ .object = true };
            return 0;
        }

        /// The path of a walk that came to one, into `out`. (Made here,
        /// after the walk: the frame the walk is under holds no path of
        /// its own.)
        fn pathInto(w: *const Walking, out: *Path) void {
            out.* = .{ .storage = w.storage, .text = w.text, .plain_name = w.plain_name, .named = w.named, .directory_wanted = w.directory_wanted, .walked = w.walked, .relative = w.relative, .seen = w.seen, .object = w.object, .linked = w.as_given and w.g.linked };
        }

        fn finish(w: *Walking) u64 {
            if (w.object == null) {
                const fail = w.reach.atEnd(w.text, &w.walked);
                if (fail != 0) return fail;
            }
            // (Walked as given: the path named is the one the walk came
            // to, but through a link, `Path.namedAgain`.)
            if (w.as_given) {
                w.named = w.text;
                w.plain = w.text;
            }
            w.plain_name = if (std.mem.lastIndexOfScalar(u8, w.plain, '/')) |i| w.plain[i + 1 ..] else w.plain;
            return 0;
        }
    };
};

/// How a function on the way of every path is called where it is also
/// called from a place that is seldom gone through (a walk made again):
/// made part of its caller in a release build, which would leave it a
/// function of its own for having two callers; in a Debug build a call,
/// which keeps frames apart (the stack is measured there).
const hot_call: std.builtin.CallModifier = if (small_frames) .auto else .always_inline;

/// A Debug build, whose frames hold every temporary and are what the
/// stack is measured by: `stat` and `open` have their path made through
/// a pointer there (`Path.fromObjectsInto`: a `Result` taken apart is
/// the path twice in a frame that is under a filesystem). A release
/// build keeps its values in registers and has small frames either way.
const small_frames = @import("builtin").mode == .debug;

/// What a step of a system call says when it is to be made again from
/// its walk (a directory was renamed or removed beside it): no error
/// number of Linux's, and no result.
const AGAIN: u64 = @bitCast(@as(i64, -4097));

/// The system call's error for what a walk of a path said.
noinline fn walkErrno(e: (vfs.Error || error{Loop})) u64 {
    return switch (e) {
        error.Loop => err(.LOOP),
        else => |other| vfsError(other),
    };
}

/// The bytes of a `Path`'s buffers: three of `PATH_MAX`.
const PATH_BUFFER = 3 * abi.PATH_MAX;

/// A `Path`'s buffer kept for the next one, one a CPU (Linux's
/// `names_cache`): 12 KiB is a large block of the heap, cut from its
/// first-fit list under the heap's one lock, which every system call that
/// takes a path took twice, on every CPU. Taken and put back by an atomic
/// swap on the slot of the CPU the caller is on (any slot is right: a
/// thread moved meanwhile puts it back on another CPU's). Each slot on a
/// cache line of its own: eight to a line, every path a CPU took wrote
/// the line the others' slots were on.
const PathSlot = struct {
    b: std.atomic.Value(?*[PATH_BUFFER]u8) align(64) = .init(null),
    /// What this CPU remembers of the directories paths were given from
    /// (`HeldHints`): here, on the line every path takes anyway.
    held: HeldHints.Set = .{},
};
var path_buffers: [percpu.MAX_CPUS]PathSlot = @splat(.{});

fn pathSlot() *std.atomic.Value(?*[PATH_BUFFER]u8) {
    const id: usize = if (percpu.currentIfReady()) |c| c.id else 0;
    return &path_buffers[id].b;
}

/// A buffer for a `Path`: the one this CPU keeps, or a new one; null
/// without memory.
fn getPathBuffer() ?[]u8 {
    const flags = cpu.saveAndDisableInterrupts();
    const kept = pathSlot().swap(null, .acquire);
    cpu.restoreInterrupts(flags);
    if (kept) |b| return b;
    const b = heap.allocator.alloc(u8, PATH_BUFFER) catch return null;
    return b;
}

/// The buffer of a `Path` done with: kept for the next one if this CPU
/// keeps none, else given back.
fn putPathBuffer(storage: []u8) void {
    const b: *[PATH_BUFFER]u8 = storage[0..PATH_BUFFER];
    const flags = cpu.saveAndDisableInterrupts();
    const kept = pathSlot().cmpxchgStrong(null, b, .release, .monotonic) == null;
    cpu.restoreInterrupts(flags);
    if (!kept) heap.allocator.free(storage);
}

/// Every buffer kept given back to the heap: for tests that count what
/// the kernel holds.
pub fn dropPathBuffers() void {
    for (&path_buffers) |*slot| {
        if (slot.b.swap(null, .acquire)) |b| heap.allocator.free(b);
    }
}

/// `myos_view(paths, count)` (MyOS's own): narrow the caller's view of the
/// filesystem (`view.zig`) to the `count` absolute paths in the array at
/// `paths`, and what is under them. Its threads and the children it makes
/// from then on see that much; it can never see more again. In a view that
/// moves the paths are shown ones, kept as the paths they are. `EPERM` for a
/// path it does not see all of now; `EINVAL` for none, more than 64, or
/// one that is not absolute; `EFAULT`, `ENOMEM`, `ENAMETOOLONG`. Narrowed
/// without `CAP_SYS_ADMIN`, set-ID programs run in it as their caller
/// (`unprivilegedView`).
fn sysView(paths_ptr: u64, count: u64) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    if (count == 0 or count > 64) return err(.INVAL);
    const storage = heap.allocator.alloc(u8, count * abi.PATH_MAX + abi.PATH_MAX) catch return err(.NOMEM);
    defer heap.allocator.free(storage);
    var list: [64][]const u8 = undefined;
    const raw = storage[count * abi.PATH_MAX ..];
    const v = viewNow();
    for (0..count) |i| {
        const ptr = fromUser(u64, paths_ptr + i * 8) orelse return err(.FAULT);
        const len = uaccess.copyStringFromUser(raw, ptr) catch |e| return switch (e) {
            error.Fault => err(.FAULT),
            error.TooLong => err(.NAMETOOLONG),
        };
        if (len == 0 or raw[0] != '/') return err(.INVAL);
        const own = storage[i * abi.PATH_MAX ..][0 .. abi.PATH_MAX - 1];
        const plain = vfs.normalize(own, "/", raw[0..len]) catch |e| return vfsError(e);
        // (The shown path made the path it is in its own buffer, where
        // `raw` is copied from first.)
        list[i] = if (kview.isMoving(v)) blk: {
            @memcpy(raw[0..plain.len], plain);
            break :blk kview.realOf(v, raw[0..plain.len], own) orelse return err(.NAMETOOLONG);
        } else plain;
    }
    proc.setView(p, list[0..count], unprivilegedView()) catch |e| return switch (e) {
        error.Wider => err(.PERM),
        error.OutOfMemory => err(.NOMEM),
    };
    return 0;
}

/// `myos_ids(users, nusers, groups, ngroups)` (MyOS's own): narrow the
/// users and groups the caller's view lets it take (`viewids.zig`) to the
/// `nusers` user IDs at `users` and the `ngroups` group IDs at `groups`
/// (`u32` each). From then on its threads and the children it makes can
/// take no other, with any privilege: `setuid` and the rest say `EPERM`.
/// A view of its own, narrowed from the one it had (with its paths; for
/// abstract Unix-domain names, `view.reaches`). `EPERM` for an ID it may
/// not take now; `EINVAL` for an empty list, one of more than 16, or
/// lists that leave out an ID it holds (real, effective, saved, or a
/// supplementary group); `EFAULT`, `ENOMEM`. Without `CAP_SYS_ADMIN`, set-ID
/// programs run in it as their caller (`unprivilegedView`).
fn sysViewIds(users_ptr: u64, nusers: u64, groups_ptr: u64, ngroups: u64) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    if (nusers == 0 or nusers > kviewids.MAX or ngroups == 0 or ngroups > kviewids.MAX) return err(.INVAL);
    var users: [kviewids.MAX]u32 = undefined;
    var groups: [kviewids.MAX]u32 = undefined;
    for (0..nusers) |i| users[i] = fromUser(u32, users_ptr + i * 4) orelse return err(.FAULT);
    for (0..ngroups) |i| groups[i] = fromUser(u32, groups_ptr + i * 4) orelse return err(.FAULT);
    proc.setViewIds(p, users[0..nusers], groups[0..ngroups], unprivilegedView()) catch |e| return switch (e) {
        error.Wider => err(.PERM),
        error.Invalid, error.Held => err(.INVAL),
        error.OutOfMemory => err(.NOMEM),
    };
    return 0;
}

/// `myos_names(names, count)` (MyOS's own): narrow the abstract
/// Unix-domain names the caller may bind (`view.narrowNames`) to those
/// that begin with one of the `count` prefixes at `names` (an array of
/// `struct iovec`: a pointer and a length each, the bytes after the NUL
/// an abstract name begins with; any byte may be in them). With none, it
/// may bind no abstract name. Its threads and the children it makes from
/// then on may bind that much (`bind` says `EACCES` for any other); names
/// it has bound stay. A view of its own, narrowed from the one it had.
/// `EPERM` for a prefix it may not bind all of now; `EINVAL` for more
/// than 16, or one longer than 107 bytes; `EFAULT`, `ENOMEM`. Without
/// `CAP_SYS_ADMIN`, set-ID programs run in it as their caller
/// (`unprivilegedView`).
fn sysViewNames(names_ptr: u64, count: u64) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    if (count > kview.NAMES_MAX) return err(.INVAL);
    const storage = heap.allocator.alloc(u8, kview.NAMES_MAX * kview.NAME_MAX) catch return err(.NOMEM);
    defer heap.allocator.free(storage);
    var list: [kview.NAMES_MAX][]const u8 = undefined;
    for (0..count) |i| {
        const v = readIoVec(names_ptr, i) orelse return err(.FAULT);
        if (v.len > kview.NAME_MAX) return err(.INVAL);
        const bytes = storage[i * kview.NAME_MAX ..][0..@intCast(v.len)];
        if (bytes.len != 0) {
            if (!user_range.valid(v.base, v.len)) return err(.FAULT);
            uaccess.copyFromUser(bytes, v.base) catch return err(.FAULT);
        }
        list[i] = bytes;
    }
    proc.setViewNames(p, list[0..count], unprivilegedView()) catch |e| return switch (e) {
        error.Wider => err(.PERM),
        error.OutOfMemory => err(.NOMEM),
    };
    return 0;
}

/// `myos_profiles(table, len)` (MyOS's own): the table of profiles the
/// kernel applies at `execve` (`profiles.zig`) replaced whole by the
/// `len` bytes at `table` (`profile_table.zig`), checked all through
/// first; on an error nothing changes. A program started from then on
/// gets what the new table says, a running one keeps what it got. Only
/// with `CAP_MAC_ADMIN` (user 0's), as Linux asks it to load AppArmor's
/// policy, and not from a process a profile confines (one whose view
/// has a write limit): it would widen what the programs it starts get.
/// With `table` and `len` 0, anyone asks how many programs the table
/// loaded has: `ENOENT` while none is. `EPERM`, `EINVAL` for a table
/// that is not one or is larger than 1 MiB, `EFAULT`, `ENOMEM`.
fn sysProfiles(table_ptr: u64, len: u64) u64 {
    if (table_ptr == 0 and len == 0) return kprofiles.count() orelse err(.NOENT);
    if (!kcred.capable(&thread.current().cred, .mac_admin)) return err(.PERM);
    if (viewNow()) |v| if (v.writes != null) return err(.PERM);
    if (len > kprofile_table.MAX_BYTES or len < 8) return err(.INVAL);
    if (!user_range.valid(table_ptr, len)) return err(.FAULT);
    const bytes = heap.allocator.alloc(u8, @intCast(len)) catch return err(.NOMEM);
    uaccess.copyFromUser(bytes, table_ptr) catch {
        heap.allocator.free(bytes);
        return err(.FAULT);
    };
    const n = kprofiles.load(bytes) catch |e| return switch (e) {
        error.Invalid => err(.INVAL),
        error.OutOfMemory => err(.NOMEM),
    };
    return n;
}

/// Give the calling process a view whose root is the directory `root`
/// (the path it is; `view.rooted`): a view of its own made from the one
/// it has, which its threads and the children it makes from then on
/// have. With `strict` (`myos_view_move`), `EPERM` for a root the view
/// does not reach all of now; else what it reaches stays what it was, of
/// what is below the root. With `nosuid`, set-ID bits count for nothing
/// in the new view (`view.markNosuid`). `ENOMEM`.
fn changeRoot(p: *proc.Process, top: []const u8, strict: bool, nosuid: bool) u64 {
    while (true) {
        const v = viewNow();
        const new = kview.rooted(v, top, strict) catch |e| return switch (e) {
            error.Wider => err(.PERM),
            error.OutOfMemory => err(.NOMEM),
        };
        if (nosuid) kview.markNosuid(new);
        if (proc.swapView(p, v, new)) return 0;
        // Another thread changed the view meanwhile: made again from it.
    }
}

/// `EPERM` unless the calling thread has `CAP_SYS_ADMIN` (`BLKFLSBUF`).
fn seedMayNotFree() ?u64 {
    const p = thread.current().process orelse return err(.PERM);
    return mayNotMove(p, .sys_admin);
}

/// Whether a view the calling thread narrows or moves now is one in
/// which set-ID bits count for nothing (`view.markNosuid`): it has no
/// `CAP_SYS_ADMIN`, which Linux asks to change what a process sees
/// outside a user namespace of its own.
fn unprivilegedView() bool {
    return !kcred.capable(&thread.current().cred, .sys_admin);
}

/// `EPERM` unless the calling thread has `cap` (`cred.capable`):
/// `CAP_SYS_CHROOT` for `chroot`, `CAP_SYS_ADMIN` for the rest, as Linux.
fn mayNotMove(p: *proc.Process, cap: kcred.Cap) ?u64 {
    _ = p; // the caller, whose thread's capabilities decide
    return if (!kcred.capable(&thread.current().cred, cap)) err(.PERM) else null;
}

/// `chroot(path)`: the directory at `path` is the calling process's `/`
/// from now on (its view's root: `view.rooted`), and its threads' and
/// the children's it makes. As Linux's, it is the process's root and no
/// mount: the mount table is the one it was, so what is mounted below
/// the directory, before or after, is seen from it, and what is mounted
/// elsewhere is out of reach. `..` at the new root stays there, links
/// are read from it, the working directory is left where it is (a path
/// relative to it, if it is outside, reaches only what the view does,
/// and `getcwd` says it after "(unreachable)"); `EPERM` without
/// `CAP_SYS_CHROOT`; `ENOTDIR`, and the path errors.
fn sysChroot(path_ptr: u64) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    var given = switch (Path.from(CWD, path_ptr)) {
        .path => |g| g,
        .fail => |e| return e,
    };
    defer given.deinit();
    switch (namedWalked(&given)) {
        .directory => {},
        .none => return missing(given.text, &given.walked),
        else => return err(.NOTDIR),
    }
    if (!perm.mayDir(given.text, &given.walked, perm.MAY_EXEC)) return err(.ACCES);
    if (mayNotMove(p, .sys_chroot)) |e| return e;
    return changeRoot(p, given.text, false, false);
}

/// `pivot_root(new_root, put_old)`: the mount at `new_root` is the
/// calling process's root from now on, and the root it had, with what
/// is mounted in it, is at `put_old` (at or below `new_root`) until an
/// `umount2` takes it away (`vfs.pivot`: nothing else is left in the
/// table, so `umount2(put_old, MNT_DETACH)` leaves the new root and what
/// is mounted in it). The working directory, if it was the old root, is
/// the new one; one elsewhere in the old root is where that is now,
/// below `put_old`. With `put_old` the new root itself
/// (`pivot_root(".", ".")`), the old root is on top of the new one,
/// where nothing sees it, and `umount2(".", MNT_DETACH)` takes it away
/// (`unmountStacked`).
///
/// Linux's rules and errors, in its order: `EPERM` without
/// `CAP_SYS_ADMIN`, before a path is read; `ENOTDIR` and the path errors
/// for either; `EBUSY` for a `new_root` or `put_old` in the mount the
/// root is in now; `EINVAL` for a `new_root` that is no mount point, a
/// root now that is none (a `chroot` into a directory), a `put_old` not
/// at or below `new_root`. `EBUSY` also for a `put_old` below `new_root`
/// that is a mount point already (mounts are not laid over each other
/// here). `ENOMEM`; `ENOSPC` when the mount table is full.
///
/// As on Linux, it is the mount table that is pivoted: every process and
/// thread that sees the caller's table and had the caller's root has the
/// new one from then on, and the new root for its working directory if
/// that was the old root (`chroot_fs_refs`); one with another root (a
/// `chroot` of its own) keeps it, and one with a table of its own is not
/// touched (`pivotTo`). Only the machine's table is never pivoted: a
/// caller that sees it, or a table that is not its own to change, gets a
/// copy first, as `unshare(CLONE_NEWNS)` makes one, and pivots that.
fn sysPivotRoot(new_ptr: u64, old_ptr: u64) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    if (mayNotMove(p, .sys_admin)) |e| return e;
    var new = switch (Path.from(CWD, new_ptr)) {
        .path => |g| g,
        .fail => |e| return e,
    };
    defer new.deinit();
    var old = switch (Path.from(CWD, old_ptr)) {
        .path => |g| g,
        .fail => |e| return e,
    };
    defer old.deinit();
    for ([_]*const Path{ &new, &old }) |t| switch (namedWalked(t)) {
        .directory => {},
        .none => return missing(t.text, &t.walked),
        else => return err(.NOTDIR),
    };
    const first = pivotTo(p, new.text, old.text);
    // As a mount's (`mountCall`): tried once more when it found no room
    // only because the mounts of ended views were not taken apart yet.
    if (first != err(.NOSPC) or !blockfs.roomForMount()) return first;
    return pivotTo(p, new.text, old.text);
}

/// What `vfs.pivot` said, as `pivot_root`'s error.
fn pivotErrno(e: vfs.PivotError) u64 {
    return switch (e) {
        error.Busy => err(.BUSY),
        error.Invalid => err(.INVAL),
        error.OutOfMemory => err(.NOMEM),
        error.TooManyMounts => err(.NOSPC),
    };
}

/// The rest of `pivot_root`, with its two paths walked (the paths they
/// are). The caller's table is changed where it is if it is a view's own
/// (`view.inOwn`: after `unshare(CLONE_NEWNS)`, a mount, an earlier
/// `pivot_root`); the machine's, and that of a view the caller's was
/// only made from, is not: the caller gets a copy of its own first
/// (`view.unshared`), as before its first mount. Then, each step leaving
/// every process whole if the next fails: a view with the new root made
/// for each process and thread of the table that has the old one
/// (`proc.pivotBegin`); the old root mounted at `put_old`
/// (`vfs.pivotBind`); the views put in, the new root made the working
/// directory of those that worked in the old one, and the old root's
/// mounts taken out of the table (`proc.pivotEnd`).
noinline fn pivotTo(p: *proc.Process, new: []const u8, put_old: []const u8) u64 {
    const top = heap.allocator.dupe(u8, kview.rootOf(viewNow())) catch return err(.NOMEM);
    defer heap.allocator.free(top);
    // Asked of the table as it is, before anything is made.
    vfs.pivotChecked(top, new, put_old) catch |e| return pivotErrno(e);
    // Where the caller's working directory is, if not at the old root.
    const was = blk: {
        const cwd = cwdHeld(p);
        defer vfs.dirs.release(cwd);
        break :blk DirText.of(cwd) orelse return err(.NOMEM);
    };
    defer was.deinit();
    blockfs.startReleaser();
    const stacked = put_old.len == new.len;
    const pv = while (true) {
        break proc.pivotBegin(p, top, new, stacked) catch |e| switch (e) {
            error.OutOfMemory => return err(.NOMEM),
            // Another thread gave the process another root meanwhile.
            error.Changed => return err(.BUSY),
            error.NotOwn => {
                // A table of its own, which what follows changes.
                const v = viewNow();
                const a = kview.unshared(v) catch return err(.NOMEM);
                _ = proc.swapView(p, v, a);
                continue;
            },
        };
    };
    vfs.pivotBind(heap.allocator, top, new, put_old) catch |e| {
        proc.pivotEnd(pv, false, stacked);
        return pivotErrno(e);
    };
    proc.pivotEnd(pv, true, stacked);
    if (!stacked and !was.gone and was.text.len != top.len and kview.within(was.text, top) and !kview.within(was.text, new)) {
        // In the old root, which is at `put_old` now: held there.
        const tail = was.text[if (top.len == 1) 0 else top.len..];
        const moved = std.mem.concat(heap.allocator, u8, &.{ put_old, tail }) catch return 0;
        defer heap.allocator.free(moved);
        if (vfs.holdDirAt(moved)) |d| setCwdTo(d);
    }
    return 0;
}

/// `myos_view_move(moves, count)` (MyOS's own): the caller's view shows
/// directories at other places from now on: the `count` pairs at `moves`
/// (`abi.ViewMove`: a path shown, absolute, and the directory it is,
/// named as the caller names it now, links followed), one of them shown
/// at `/` (of several, the last). That one is the view's root from then
/// on (`view.rooted`, as `chroot`'s); each other is mounted at its shown
/// place below that root, which must be a directory there (`vfs.bind`,
/// in a mount table of the caller's own). Its threads and the children
/// it makes from then on see that, and only what it reached of it
/// before. The root alone is for anyone, a launcher too: `EPERM` for a
/// directory it does not see all of now (nothing is widened); the other
/// pairs are mounts, and need `CAP_SYS_ADMIN` as `mount` does (`EPERM`).
/// `EINVAL` for none, more than 16, a shown path that is not absolute,
/// or none at `/`; `ENOENT` and `ENOTDIR` for a shown place that is no
/// directory below the root, `EBUSY` for one that is a mount point;
/// `ENOTDIR`, and the path errors for a directory; `EFAULT`, `ENOMEM`,
/// `ENOSPC` when the mount table is full. Made without `CAP_SYS_ADMIN`,
/// set-ID programs run in it as their caller (`unprivilegedView`): a
/// caller cannot show `/etc` or the loader's directory from elsewhere to
/// `su`.
fn sysViewMove(moves_ptr: u64, count: u64) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    if (count == 0 or count > kview.MOVES_MAX) return err(.INVAL);
    var list: [kview.MOVES_MAX]kview.Move = undefined;
    var n: usize = 0;
    defer for (list[0..n]) |m| {
        heap.allocator.free(m.shown);
        heap.allocator.free(m.real);
    };
    var root_at: ?usize = null;
    const text = heap.allocator.alloc(u8, 2 * abi.PATH_MAX) catch return err(.NOMEM);
    defer heap.allocator.free(text);
    for (0..count) |i| {
        if (movePair(moves_ptr + i * @sizeOf(abi.ViewMove), text, &list[n])) |e| return e;
        if (list[n].shown.len == 1) root_at = n;
        n += 1;
    }
    return viewMoved(p, list[0..n], root_at orelse return err(.INVAL), text);
}

/// The rest of `myos_view_move`, with its pairs read: the pairs that are
/// not at `/` mounted below the root to be (`moves[root_at]`), then the
/// root. `text` is room for a path.
noinline fn viewMoved(p: *proc.Process, moves: []const kview.Move, root_at: usize, text: []u8) u64 {
    const top = moves[root_at].real;
    const before = viewNow();
    for (moves) |m| {
        if (!kview.covers(before, m.real)) return err(.PERM);
    }
    var binds: usize = 0;
    for (moves) |m| {
        if (m.shown.len != 1) binds += 1;
    }
    if (binds != 0) {
        if (mayMount()) |e| return e;
        blockfs.startReleaser();
        while (true) {
            const v = viewNow();
            const own = kview.unshared(v) catch return err(.NOMEM);
            if (proc.swapView(p, v, own)) break;
        }
        var made: usize = 0;
        const failed: u64 = for (moves) |m| {
            if (m.shown.len == 1) continue;
            const target = shownBelow(top, m.shown, text) orelse break err(.NAMETOOLONG);
            const e = bindShown(m.real, target);
            if (e != 0) break e;
            made += 1;
        } else 0;
        if (failed != 0) {
            // Those made are taken away again.
            for (moves) |m| {
                if (m.shown.len == 1) continue;
                if (made == 0) break;
                made -= 1;
                const target = shownBelow(top, m.shown, text) orelse continue;
                vfs.unbind(target, true) catch {};
            }
            return failed;
        }
    }
    return changeRoot(p, top, true, unprivilegedView());
}

/// The path of `shown` below the root `top`, in `out`; null if it does
/// not fit.
fn shownBelow(top: []const u8, shown: []const u8, out: []u8) ?[]const u8 {
    const head = if (top.len == 1) "" else top;
    if (head.len + shown.len > out.len) return null;
    @memcpy(out[0..head.len], head);
    @memcpy(out[head.len..][0..shown.len], shown);
    return out[0 .. head.len + shown.len];
}

/// For `myos_view_move`: the directory `real` mounted at `target` (the
/// path it is), which must be a directory; 0, or the error.
noinline fn bindShown(real: []const u8, target: []const u8) u64 {
    switch (named(target)) {
        .directory => {},
        .none => return err(.NOENT),
        else => return err(.NOTDIR),
    }
    vfs.bind(heap.allocator, real, target, false) catch |e| return switch (e) {
        error.NotFound => err(.NOENT),
        error.Busy => err(.BUSY),
        error.OutOfMemory => err(.NOMEM),
        error.TooManyMounts => err(.NOSPC),
    };
    return 0;
}

/// One pair of `myos_view_move`, at the user address `at`, read into
/// `out` (its two paths on the heap); `text` is room to work in, two
/// `PATH_MAX`. Null, or the error. Not inlined: the walk of its path is
/// a frame of its own.
noinline fn movePair(at: u64, text: []u8, out: *kview.Move) ?u64 {
    const raw = text[0..abi.PATH_MAX];
    const plain_buf = text[abi.PATH_MAX..];
    const pair = fromUser(abi.ViewMove, at) orelse return err(.FAULT);
    const len = uaccess.copyStringFromUser(raw, pair.shown) catch |e| return switch (e) {
        error.Fault => err(.FAULT),
        error.TooLong => err(.NAMETOOLONG),
    };
    if (len == 0 or raw[0] != '/') return err(.INVAL);
    const shown = vfs.normalize(plain_buf[0 .. abi.PATH_MAX - 1], "/", raw[0..len]) catch |e| return vfsError(e);
    var dir = switch (Path.from(CWD, pair.path)) {
        .path => |g| g,
        .fail => |e| return e,
    };
    defer dir.deinit();
    switch (namedWalked(&dir)) {
        .directory => {},
        .none => return missing(dir.text, &dir.walked),
        else => return err(.NOTDIR),
    }
    const shown_copy = heap.allocator.dupe(u8, shown) catch return err(.NOMEM);
    const real_copy = heap.allocator.dupe(u8, dir.text) catch {
        heap.allocator.free(shown_copy);
        return err(.NOMEM);
    };
    out.* = .{ .shown = shown_copy, .real = real_copy };
    return null;
}

/// `umount2` of the root of the calling process's view (`chroot`,
/// `pivot_root`), or, after `pivot_root(".", ".")`, of the old root that
/// is on top of it (`view.View.stacked`): named as the root itself (the
/// working directory there, `.`: what container runtimes do), or as a
/// directory of the old root, out of the view's reach by now (one held
/// open across the pivot, the working directory by `fchdir`: `bwrap`).
/// With `MNT_DETACH` the old root is gone, once (`EBUSY` without it: it
/// is in use); the root itself is never taken away (`EBUSY`). Null if
/// `target` is neither (the call goes on as for a mount).
fn unmountStacked(p: *proc.Process, target_ptr: u64, flags: u64) ?u64 {
    const v = viewNow();
    if (!kview.isMoving(v)) return null;
    const storage = getPathBuffer() orelse return err(.NOMEM);
    defer putPathBuffer(storage);
    // (The path as it is given, with no walk: what the working directory
    // is called now is enough, also beside a rename.)
    var plain: Path.Walking = .{ .storage = storage, .dirfd = CWD, .follow = false };
    defer if (plain.object) |d| vfs.dirs.release(d);
    var failed: u64 = AGAIN;
    while (failed == AGAIN) {
        vfs.dirs.awaitMoves();
        failed = Path.plainFromUser(p, v, &plain, target_ptr, storage[0..abi.PATH_MAX], storage[abi.PATH_MAX..][0 .. abi.PATH_MAX - 1], storage[2 * abi.PATH_MAX ..][0 .. abi.PATH_MAX - 1]);
    }
    if (failed != 0) return failed;
    const at_root = plain.shown and plain.plain.len == 1;
    const outside = !plain.shown and !kview.within(plain.plain, kview.rootOf(v));
    if (!at_root and !outside) return null;
    if (!kview.isStacked(v)) return if (at_root) err(.BUSY) else null;
    if (mayNotMove(p, .sys_admin)) |e| return e;
    if (flags & ~@as(u64, abi.UMOUNT.NOFOLLOW | abi.UMOUNT.DETACH) != 0) return err(.INVAL);
    if (flags & abi.UMOUNT.DETACH == 0) return err(.BUSY);
    _ = kview.takeStacked(v);
    return 0;
}

/// `myos_net(rules, count)` (MyOS's own): narrow what of the network the
/// caller may use (`netgrant.zig`) to the `count` rules at `rules`; with
/// none, to nothing. Its threads and the children it makes from then on
/// may do that much; it can never do more again. Sockets it has stay as
/// they are. `EPERM` for a rule that allows what it may not do now;
/// `EINVAL` for more than 16 rules or one that is none; `EFAULT`, `ENOMEM`.
fn sysNet(rules_ptr: u64, count: u64) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    if (count > knetgrant.MAX_RULES) return err(.INVAL);
    var rules: [knetgrant.MAX_RULES]knetgrant.Rule = undefined;
    for (rules[0..count], 0..) |*r, i| {
        r.* = fromUser(knetgrant.Rule, rules_ptr + i * @sizeOf(knetgrant.Rule)) orelse return err(.FAULT);
    }
    proc.setNetGrant(p, rules[0..count]) catch |e| return switch (e) {
        error.Wider => err(.PERM),
        error.Invalid => err(.INVAL),
        error.OutOfMemory => err(.NOMEM),
    };
    return 0;
}

/// `myos_socket_net(fd, rules, count)` (MyOS's own): narrow what may
/// still be done with the socket `fd` (where it may connect, send and
/// bind) to the `count` rules at `rules` (`NetRule`, as `myos_net`'s);
/// with none, to nothing: it can then only go on as what it is. The
/// socket carries that from then on, whoever holds it: a process it is
/// handed to (`SCM_RIGHTS`, `fork`, `execve`) may do with it what the
/// rules allow, also when its own grant allows less, and no more than
/// that when its own allows more. `EPERM` for a rule that allows what may
/// not be done with the socket now (by its own grant, or else the
/// caller's); `EINVAL` for more than 16 rules or one that is none;
/// `ENOTSOCK`, `EBADF`, `EFAULT`, `ENOMEM`.
fn sysSocketNet(fd: u64, rules_ptr: u64, count: u64) u64 {
    const of = getFile(fd) orelse return badFd(fd);
    defer putFile(of);
    if (of.kind != .socket) return err(.NOTSOCK);
    if (count > knetgrant.MAX_RULES) return err(.INVAL);
    var rules: [knetgrant.MAX_RULES]knetgrant.Rule = undefined;
    for (rules[0..count], 0..) |*r, i| {
        r.* = fromUser(knetgrant.Rule, rules_ptr + i * @sizeOf(knetgrant.Rule)) orelse return err(.FAULT);
    }
    const mine = proc.netGrantHeld();
    defer if (mine) |g| knetgrant.release(g, heap.allocator);
    ksocket.narrowGrant(of.socket, rules[0..count], mine) catch |e| return switch (e) {
        error.Wider => err(.PERM),
        error.Invalid => err(.INVAL),
        error.OutOfMemory => err(.NOMEM),
    };
    return 0;
}

/// Whether `action` (`knetgrant.CONNECT` or `BIND`) to `addr`:`port` may
/// be done with the socket `of`: by the grant the socket carries, if it
/// carries one (`myos_socket_net`), else by the calling process's.
fn socketNetAllows(of: *OpenFile, action: u32, addr: u32, port: u16) bool {
    return ksocket.grantAllows(of.socket, action, addr, port) orelse proc.netAllows(action, addr, port);
}

/// Whether a raw socket `of` may send: what it sends names its own
/// destination, any address, so only by a grant that reaches every one,
/// the socket's own if it carries one (`myos_socket_net`), else the
/// calling process's, as a packet socket is made.
fn rawSendAllowed(of: *OpenFile) bool {
    if (@atomicLoad(?*knetgrant.Grant, &of.socket.grant, .acquire)) |g| return knetgrant.allowsLink(g);
    return proc.netAllowsLink();
}

/// The rights of descriptor `fd` of the calling process (`proc.Rights`);
/// all of them for one that is not open (the call says `EBADF` itself).
fn rightsOf(fd_arg: u64) proc.Rights {
    const fd = fdArg(fd_arg);
    const p = thread.current().process orelse return .all;
    const held = p.files_lock.acquire();
    defer p.files_lock.release(held);
    if (fd >= p.files.len) return .all;
    const at = nospec.index(fd, p.files.len);
    if (p.files[at] == null) return .all;
    return p.fd_info[at].rights;
}

/// True if descriptor `fd` lacks the right `right` (a field of
/// `proc.Rights`).
fn lacks(fd: u64, comptime right: []const u8) bool {
    return !@field(rightsOf(fd), right);
}

/// `myos_rights(fd, mask)` (MyOS's own): keep only the rights of `mask`
/// on descriptor `fd` (`proc.Rights`: bit 0 read, 1 write, 2 seek, 3
/// map, 4 stat, 5 lookup, 6 ioctl, 7 attributes, 8 lock, 9 poll, 10 revoke); returns
/// the rights it has now, so a mask of all ones only asks. Rights are
/// never widened, and a `dup` or a child after `fork` has the same.
/// `EBADF`.
fn sysRights(fd: u64, mask: u64) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    const held = p.files_lock.acquire();
    defer p.files_lock.release(held);
    if (fd >= p.files.len) return err(.BADF);
    const at = nospec.index(fd, p.files.len);
    if (p.files[at] == null) return err(.BADF);
    const kept = p.fd_info[at].rights.within(@truncate(mask));
    p.fd_info[at].rights = kept;
    return kept.bits();
}

/// `myos_revoke(fd)` (MyOS's own): take back the open file of `fd` from
/// every descriptor on it, in this process and every other (`revoke.zig`):
/// the calls through them fail with `ENODEV` from then on, a call waiting
/// in one ends with it, `poll` says hung up and in error. Needs the
/// descriptor's `revoke` right (`EPERM`), which a giver keeps and leaves
/// out of the copy it hands on. `ENODEV` if it is taken back already,
/// `EBADF` for a descriptor not open or made with `O_PATH`.
fn sysRevoke(fd: u64) u64 {
    var rights: proc.Rights = undefined;
    const of = getFileRights(fd, &rights) orelse return badFd(fd);
    defer putFile(of);
    if (of.path_flags != 0) return err(.BADF);
    if (!rights.revoke) return err(.PERM);
    return if (krevoke.revoke(of, sourceOf(of))) 0 else err(.NODEV);
}

/// `myos_end_session(session)` (MyOS's own): `SIGKILL` to every process
/// of the login session `session` but the caller, as Linux's
/// `cgroup.kill` ends a control group: in one step, so a process that
/// forks meanwhile leaves no child behind (`proc.endSession`). How many
/// had not ended yet (0: none is left; a login calls it until then).
/// Needs `CAP_KILL` (`EPERM`); `EINVAL` for no session (`(u32)-1`).
fn sysEndSession(session: u64) u64 {
    const p = thread.current().process orelse return err(.PERM);
    if (!kcred.capable(&thread.current().cred, .kill)) return err(.PERM);
    if (session >= proc.ID_UNSET) return err(.INVAL);
    return proc.endSession(@intCast(session), p);
}

/// What a path may name: what the process's view shows, and with
/// `beneath` (a directory it has open, which is a capability, as in
/// Capsicum) what is under that directory too. With no view, everything.
const Reach = struct {
    view: ?*kview.View,
    /// The path of the open directory the path is relative to, as it was
    /// when the call began.
    beneath: ?DirText,
    /// The path is a shown one, of a view that moves: the walk makes it
    /// the path it is by the view's moves.
    shown: bool = false,

    fn deinit(self: *Reach) void {
        if (self.beneath) |t| t.deinit();
        self.beneath = null;
    }

    /// `allows` of the path a walk came to, which it found in the mount
    /// `walked` says: 0, `ENOENT`, or `AGAIN` for a path in no mount by
    /// a view that is the caller's no more: a `pivot_root` of its table
    /// gave it the view with the new root beside the walk, and the
    /// mounts its root named have left the table; the path is walked
    /// again by the view it has now. (With no view everything is
    /// allowed, and no table is pivoted under a process without one.)
    fn atEnd(self: *const Reach, path: []const u8, walked: *const vfs.Walked) u64 {
        const v = self.view orelse return 0;
        if (!self.allows(path)) return err(.NOENT);
        if (walked.instance == 0 and v != viewNow()) return AGAIN;
        return 0;
    }

    fn allows(self: *const Reach, path: []const u8) bool {
        if (kview.sees(self.view, path)) return true;
        const dir = self.beneath orelse return false;
        return kview.within(path, dir.text);
    }

    /// For the walk: also the directories on the way to `beneath`.
    fn check(self: *const Reach) ?vfs.Allowed {
        const view = self.view orelse return null;
        return .{ .ctx = self, .root = if (self.shown) view.root else "", .allows = struct {
            fn f(ctx: *const anyopaque, path: []const u8) bool {
                const r: *const Reach = @ptrCast(@alignCast(ctx));
                if (r.allows(path)) return true;
                const dir = r.beneath orelse return false;
                return kview.within(dir.text, path);
            }
        }.f };
    }
};

/// The path a held directory has now, copied to memory of the heap's:
/// for a caller that uses it for longer than a copy takes (the object's
/// own text is rewritten by a `rename`, `vfs.dirs`). `deinit` when done.
const DirText = struct {
    storage: []u8,
    text: []const u8,
    /// The directory was removed: `text` is where it was.
    gone: bool,
    /// The count it was read at (`vfs.dirs.steady`).
    seen: u64 = 0,

    /// Null without memory.
    fn of(d: *const vfs.Dir) ?DirText {
        while (true) {
            // (As long as it is now: longer by the time it is copied,
            // and it is asked again.)
            const storage = heap.allocator.alloc(u8, @max(vfs.dirs.textOf(d).len, 1)) catch return null;
            if (vfs.dirs.copy(d, storage)) |c| return .{ .storage = storage, .text = c.text, .gone = c.gone, .seen = c.seen };
            heap.allocator.free(storage);
        }
    }

    fn deinit(t: DirText) void {
        heap.allocator.free(t.storage);
    }
};

/// The path now of the directory `dirfd` is open on (`DirText`); null if
/// it is not an open directory, or without memory.
fn dirTextOf(dirfd: u64) ?DirText {
    const of = getFileAny(dirfd) orelse return null;
    defer putFile(of);
    if (of.kind != .directory) return null;
    return DirText.of(of.dir.?);
}

/// The calling process's working directory, held once more: `release`.
fn cwdHeld(p: *proc.Process) *vfs.Dir {
    const held = p.files_lock.acquire();
    defer p.files_lock.release(held);
    return vfs.dirs.retain(proc.cwdSlot(p).*.?);
}

/// The Linux error number for what the filesystem layer said.
fn vfsError(e: vfs.Error) u64 {
    return switch (e) {
        error.NotFound => err(.NOENT),
        error.NotDirectory => err(.NOTDIR),
        error.IsDirectory => err(.ISDIR),
        error.NameTooLong => err(.NAMETOOLONG),
        error.Exists => err(.EXIST),
        error.NotEmpty => err(.NOTEMPTY),
        error.NoSpace => err(.NOSPC),
        error.ReadOnly => err(.ROFS),
        error.Invalid => err(.INVAL),
        error.TooLarge => err(.FBIG),
        error.Busy => err(.BUSY),
        error.CrossDevice => err(.XDEV),
        error.NotPermitted => err(.PERM),
        error.Io => err(.IO),
        error.TooManyLinks => err(.MLINK),
        error.AccessDenied => err(.ACCES),
    };
}

/// The strings of an argument or environment list copied from user
/// space: the strings themselves in one block, and a slice for each.
/// Both grow as the list is read: most lists are a few hundred bytes, and
/// one may be megabytes (`abi.ARG_MAX`).
const StringList = struct {
    storage: []u8 = &.{},
    /// The first `len` are set, and point into `storage`.
    slots: [][]const u8 = &.{},
    len: usize = 0,

    const STORAGE_FIRST = 1024;
    const SLOTS_FIRST = 16;

    fn items(self: StringList) []const []const u8 {
        return self.slots[0..self.len];
    }

    fn deinit(self: StringList) void {
        heap.allocator.free(self.slots);
        heap.allocator.free(self.storage);
    }

    /// Room for one more string's slice; false without memory.
    fn growSlots(self: *StringList) bool {
        if (self.len < self.slots.len) return true;
        self.slots = heap.allocator.realloc(self.slots, @max(2 * self.slots.len, SLOTS_FIRST)) catch return false;
        return true;
    }

    /// `storage` made `size` bytes, the strings in it kept; false without
    /// memory. The block may move: the slices are set to where it is now.
    fn growStorage(self: *StringList, size: usize) bool {
        const before = @intFromPtr(self.storage.ptr);
        self.storage = heap.allocator.realloc(self.storage, size) catch return false;
        for (self.slots[0..self.len]) |*s| s.* = self.storage[@intFromPtr(s.ptr) - before ..][0..s.len];
        return true;
    }
};

/// Copy the NULL-terminated array of NUL-terminated strings at the user
/// address `ptr` (as `execve` takes them). A null `ptr` is an empty list.
/// `bytes_left` is how many bytes are still allowed, as Linux counts them
/// (each string with its NUL, and the pointer to it); it is reduced by
/// what was used. Errors are syscall results: `EFAULT`, `E2BIG` (one
/// string longer than `abi.ARG_STRLEN_MAX`, or too long together),
/// `ENOMEM`.
fn copyStringList(ptr: u64, bytes_left: *usize) union(enum) { list: StringList, fail: u64 } {
    var list: StringList = .{};
    var used: usize = 0;
    while (ptr != 0) {
        var word: [8]u8 = undefined;
        const fail: ?u64 = blk: {
            const at = std.math.add(u64, ptr, list.len * 8) catch break :blk err(.FAULT);
            uaccess.copyFromUser(&word, at) catch break :blk err(.FAULT);
            const string = std.mem.readInt(u64, &word, .little);
            if (string == 0) break :blk null;
            if (bytes_left.* <= 8) break :blk err(.@"2BIG");
            // The most this string may be, its NUL included.
            const most = @min(abi.ARG_STRLEN_MAX, bytes_left.* - 8);
            if (!list.growSlots()) break :blk err(.NOMEM);
            const len = while (true) {
                const room = list.storage[used..];
                const into = room[0..@min(room.len, most)];
                if (uaccess.copyStringFromUser(into, string)) |l| break l else |e| switch (e) {
                    error.Fault => break :blk err(.FAULT),
                    error.TooLong => {
                        if (into.len == most) break :blk err(.@"2BIG");
                        // (More room than before: `room.len` is under `most`.)
                        const size = @min(@max(2 * list.storage.len, StringList.STORAGE_FIRST), used + most);
                        if (!list.growStorage(size)) break :blk err(.NOMEM);
                    },
                }
            };
            list.slots[list.len] = list.storage[used..][0..len];
            list.len += 1;
            used += len + 1;
            bytes_left.* -= len + 1 + 8;
            continue;
        };
        if (fail) |e| {
            list.deinit();
            return .{ .fail = e };
        }
        break;
    }
    return .{ .list = list };
}

/// `execve` and `execveat` (with `dirfd` and `flags` 0 or `AT_FDCWD`):
/// replace the program of the calling process with the one at the user
/// path `ptr` (`proc.execve`). Returns only on an error, leaving the
/// program as it was: those of `Path.from`, `ENOENT`, `ENOEXEC`, `E2BIG`,
/// `EFAULT`, `ENOMEM`, `EINTR` (another thread replaced or ended the
/// process first).
///
/// (The files are looked up and read deep under this frame and the next,
/// through links, an overlay and a filesystem on a disk: they are kept
/// small, what is done before and after in functions of their own.)
fn sysExecve(f: *arch.Frame, dirfd: u64, ptr: u64, argv: u64, envp: u64) u64 {
    // (Made in place, `fromWalkInto`: this frame is under the program's
    // run, whose interpreter is looked up with each link on the way
    // checked, the deepest a Debian boot goes.)
    var given: Path = undefined;
    const failed = Path.fromWalkInto(&given, dirfd, ptr, true, false, null);
    if (failed != 0) return failed;
    defer given.deinit();
    if (given.linked) given.namedAgain(dirfd, ptr);
    return execGiven(f, &given, argv, envp);
}

/// `sysExecve` once the path is walked: the arguments and the
/// environment copied, and the program run.
noinline fn execGiven(f: *arch.Frame, given: *const Path, argv: u64, envp: u64) u64 {
    var exec: ExecArgs = undefined;
    const fail = exec.copy(given, argv, envp);
    if (fail != 0) return fail;
    defer exec.deinit();
    proc.execve(f, &exec.req) catch |e| return execErrno(e);
    return 0; // the new program's RAX, which `proc.execve` cleared too
}

/// What `execve` is given beside its path, copied from the program.
const ExecArgs = struct {
    args: StringList,
    env: StringList,
    /// What `proc.execve` is asked: the path as walked and as the view
    /// shows it (what the program is given: a script's interpreter,
    /// `AT_EXECFN`), and the lists.
    req: proc.Exec,
    /// The program's own path, copied, for an `execve` of
    /// `/proc/self/exe` (null: none).
    program: ?[]u8 = null,

    /// The lists at `argv` and `envp` copied; 0, or the system call's
    /// error (then nothing is held).
    noinline fn copy(exec: *ExecArgs, given: *const Path, argv: u64, envp: u64) u64 {
        var bytes_left: usize = argLimit();
        exec.args = switch (copyStringList(argv, &bytes_left)) {
            .list => |l| l,
            .fail => |e| return e,
        };
        exec.env = switch (copyStringList(envp, &bytes_left)) {
            .list => |l| l,
            .fail => |e| {
                exec.args.deinit();
                return e;
            },
        };
        // The path as the view shows it; the path walked is the one it
        // is. One the view does not show (a program in a directory open
        // before a `chroot`) is given by its name only.
        // `/proc/self/exe`: the program the process runs, by its own path,
        // view or not (as Linux's link leads to the file itself).
        exec.program = null;
        var path = given.text;
        if (namedWalked(given) == .exe_link) {
            exec.program = heap.allocator.dupe(u8, thread.current().process.?.name) catch {
                exec.deinit();
                return err(.NOMEM);
            };
            path = exec.program.?;
        }
        const shown = kview.shownOf(viewNow(), path, given.storage[0 .. abi.PATH_MAX - 1]) orelse given.plain_name;
        // A script is told the path it was run by, not where its links
        // led (Debian's `addgroup` is a link to `adduser`, which looks at
        // the name it is given to know which it is).
        exec.req = .{ .path = path, .shown = shown, .script = if (given.named.len != 0) given.named else shown, .name = given.plain_name, .argv = exec.args.items(), .envp = exec.env.items() };
        return 0;
    }

    fn deinit(exec: *const ExecArgs) void {
        if (exec.program) |p| heap.allocator.free(p);
        exec.env.deinit();
        exec.args.deinit();
    }
};

/// How many bytes `execve` lets the arguments and the environment take
/// together (each string with its NUL, and its pointer), as Linux's
/// `bprm_stack_limits`: a quarter of the caller's stack limit
/// (`RLIMIT_STACK`), so that the new program has the rest of its stack,
/// but never under 32 pages (Linux's `ARG_MAX`, which it has always
/// allowed). At most `abi.ARG_MAX`, 2 MiB, a quarter of the default
/// limit (Linux allows up to 6 MiB with a larger one).
fn argLimit() usize {
    const p = thread.current().process.?;
    const stack = @atomicLoad(u64, &p.other_limits[abi.RLIMIT.STACK].cur, .monotonic);
    return @max(@min(stack / 4, abi.ARG_MAX), 32 * 4096);
}

/// The system call's error for what `proc.execve` said.
noinline fn execErrno(e: proc.ExecError) u64 {
    return switch (e) {
        error.FileNotFound => err(.NOENT),
        error.OutOfMemory, error.TooLarge => err(.NOMEM),
        error.ArgumentsTooLong => err(.@"2BIG"),
        error.Interrupted => err(.INTR),
        error.ReadFailed, error.NotExecutable => err(.NOEXEC),
        error.AccessDenied => err(.ACCES),
        error.TextBusy => err(.TXTBSY),
    };
}

/// `write`: print `count` bytes at the user address `ptr` to the console.
/// Only descriptors 1 and 2 can be written; anything else is `EBADF` (files
/// are read-only). Returns the number of bytes written, which is short if a
/// later part of the buffer cannot be read, or `EFAULT` if none of it can.
/// Whether the descriptor behind `of` is non-blocking.
fn nonblocking(of: *OpenFile) bool {
    return open_file.isNonblocking(of);
}

/// `read` from a pipe: what is there, up to `len` bytes, waiting only
/// while there is nothing. The bytes come out of the pipe before they are
/// copied to the program; if that copy faults they are lost with `EFAULT`.
fn pipeRead(of: *OpenFile, ptr: u64, len: u64) u64 {
    if (!user_range.valid(ptr, len)) return err(.FAULT);
    var chunk: [CHUNK]u8 = undefined;
    const want: usize = @intCast(@min(CHUNK, len));
    switch (kpipe.read(of.pipe, chunk[0..want], nonblocking(of))) {
        .bytes => |n| {
            uaccess.copyToUser(ptr, chunk[0..n]) catch return err(.FAULT);
            return n;
        },
        .again => return err(.AGAIN),
        .killed => return err(.INTR),
    }
}

/// `write` to a pipe: all of it, waiting for room. Up to a pipe's size
/// (`PIPE_BUF`) it goes in as one piece, never mixed with another
/// writer's bytes; a larger write goes in pieces of that size. It is
/// short only if a later piece cannot be read from the program, finds
/// the reader gone, or on a non-blocking descriptor: there up to `CHUNK`
/// bytes go in whole or not at all (`EAGAIN`), and more takes the room
/// there is (`EAGAIN` when there is none). A piece is
/// copied from the program whole before it is put in: up to `CHUNK`
/// bytes through the stack, more through the heap (`ENOMEM` if there is
/// none, as Linux's when it has no page for them).
fn pipeWrite(of: *OpenFile, ptr: u64, len: u64) u64 {
    if (!user_range.valid(ptr, len)) return err(.FAULT);
    const nonblock = nonblocking(of);
    var chunk: [CHUNK]u8 = undefined;
    const big = len > CHUNK;
    const buf: []u8 = if (big) heap.allocator.alloc(u8, @intCast(@min(len, kpipe.SIZE))) catch return err(.NOMEM) else &chunk;
    defer if (big) heap.allocator.free(buf);
    var done: u64 = 0;
    while (done < len) {
        const part = buf[0..@intCast(@min(buf.len, len - done))];
        uaccess.copyFromUser(part, ptr + done) catch return if (done == 0) err(.FAULT) else done;
        switch (kpipe.write(of.pipe, part, nonblock, !big)) {
            .bytes => |n| done += n,
            .again => return if (done == 0) err(.AGAIN) else done,
            // And SIGPIPE, which ends the program unless it handles or
            // ignores it (as most that use pipes do).
            .broken => {
                const me = thread.current();
                _ = proc.withThread(me.process.?, me.id, signal.sendThreadLocked, 13);
                return if (done == 0) err(.PIPE) else done;
            },
            .killed => return if (done == 0) err(.INTR) else done,
        }
    }
    return done;
}

/// `pipe` and `pipe2`: make a pipe and store its reading and its writing
/// descriptor at `fds`. `EINVAL` for flags other than `O_NONBLOCK` and
/// `O_CLOEXEC`, `EMFILE`, `ENOMEM`, `EFAULT` (then nothing stays open).
fn sysPipe(fds_ptr: u64, flags: u64) u64 {
    if (flags & ~@as(u64, abi.O.NONBLOCK | abi.O.CLOEXEC) != 0) return err(.INVAL);
    const p = thread.current().process orelse return err(.BADF);
    const nonblock = flags & abi.O.NONBLOCK != 0;
    const r = heap.allocator.create(OpenFile) catch return err(.NOMEM);
    const w = heap.allocator.create(OpenFile) catch {
        heap.allocator.destroy(r);
        return err(.NOMEM);
    };
    const pp = kpipe.create() catch {
        heap.allocator.destroy(r);
        heap.allocator.destroy(w);
        return err(.NOMEM);
    };
    // From here the open files own the pipe: destroying both frees it.
    r.* = .{ .kind = .pipe_read, .pipe = pp, .nonblock = nonblock };
    w.* = .{ .kind = .pipe_write, .pipe = pp, .nonblock = nonblock };
    const cloexec = flags & abi.O.CLOEXEC != 0;
    const rfd = installFileFlags(p, r, 0, cloexec) orelse {
        open_file.destroy(r);
        open_file.destroy(w);
        return err(.MFILE);
    };
    const wfd = installFileFlags(p, w, 0, cloexec) orelse {
        _ = sysClose(rfd);
        open_file.destroy(w);
        return err(.MFILE);
    };
    const out = [2]i32{ @intCast(rfd), @intCast(wfd) };
    if (!toUser(fds_ptr, out)) {
        _ = sysClose(rfd);
        _ = sysClose(wfd);
        return err(.FAULT);
    }
    return 0;
}

/// `write` and `pwrite64` to a file: at `at`, or (null) at the
/// descriptor's offset, which moves on, or at the file's end for a
/// descriptor opened with `O_APPEND`. Short only if the space runs out,
/// part of the buffer cannot be read, or it would go past the caller's
/// `RLIMIT_FSIZE` (`sizeLimited`); `ENOSPC`, `EFBIG`, `EFAULT` if
/// nothing could be written.
///
/// Two threads appending through one descriptor at once may write over
/// each other: the end is looked at and written to in two steps.
fn fileWrite(of: *OpenFile, ptr: u64, count: u64, at: ?u64) u64 {
    if (!user_range.valid(ptr, count)) return err(.FAULT);
    var offset = at orelse blk: {
        if (of.append) break :blk vfs.sizeOf(&of.node);
        break :blk open_file.getOffset(of);
    };
    const len = sizeLimited(of, offset, count);
    if (abi.isError(len)) return len;
    if (len != 0) if (removePrivs(&of.node)) |e| return e;
    var chunk: [CHUNK]u8 = undefined;
    const bounce = Bounce.of(&of.node, len, &chunk);
    defer bounce.deinit();
    var done: u64 = 0;
    var failure: ?u64 = null;
    while (done < len) {
        const part = bounce.buf[0..@intCast(@min(bounce.buf.len, len - done))];
        uaccess.copyFromUser(part, ptr + done) catch {
            failure = err(.FAULT);
            break;
        };
        const n = vfs.write(&of.node, offset, part) catch |e| {
            failure = vfsError(e);
            break;
        };
        done += n;
        offset += n;
        if (n < part.len) {
            failure = err(.NOSPC);
            break;
        }
    }
    if (at == null) open_file.setOffset(of, offset);
    if (done != 0 and of.path.len != 0) kinotify.notify(of.path, kinotify.IN.MODIFY, 0, false);
    return if (done == 0) failure orelse 0 else done;
}

/// The calling process's `RLIMIT_FSIZE`, the largest a regular file may
/// grow by its writes and truncations; null when it has none (the
/// default), and then nothing more is looked at.
inline fn fileSizeLimit() ?u64 {
    const p = thread.current().process orelse return null;
    const limit = @atomicLoad(u64, &p.other_limits[abi.RLIMIT.FSIZE].cur, .monotonic);
    return if (limit == abi.RLIM_INFINITY) null else limit;
}

/// How many of `count` bytes a write at `offset` to the open file `of`
/// may write under the caller's `RLIMIT_FSIZE` (Linux's
/// `generic_write_check_limits`): all of them, or those below the
/// limit; for one that starts at or past it nothing, `EFBIG` with
/// `SIGXFSZ` sent (`pastSizeLimit`). Only a regular file has the limit
/// (not a device, nor a file of `/proc`), and a write of nothing never
/// meets it. What every write to a file asks: `write`, `pwrite64`, their
/// vector forms, `sendfile` and `copy_file_range`.
fn sizeLimited(of: *const OpenFile, offset: u64, count: u64) u64 {
    const limit = fileSizeLimit() orelse return count;
    if (count == 0 or of.generated != null or devnode.of(&of.node) != null) return count;
    if (offset >= limit) return pastSizeLimit();
    return @min(count, limit - offset);
}

/// Whether the regular file of `node` may be made `length` long under
/// the caller's `RLIMIT_FSIZE` (Linux's `inode_newsize_ok`): null if
/// so, as always when it does not grow; else `EFBIG`, `SIGXFSZ` sent.
/// For `truncate`, `ftruncate` and `fallocate`, before anything changes.
fn growthLimited(node: *const vfs.Node, length: u64) ?u64 {
    const limit = fileSizeLimit() orelse return null;
    if (length <= limit or length <= vfs.sizeOf(node) or devnode.of(node) != null) return null;
    return pastSizeLimit();
}

/// `growthLimited` for the file at `path` (as walked, `walked`), for
/// `truncate`: found only when there is a limit.
fn growthLimitedAt(path: []const u8, walked: ?*const vfs.Walked, length: u64) ?u64 {
    if (fileSizeLimit() == null) return null;
    const node = (if (walked) |w| vfs.lookupWalked(path, w) else vfs.lookup(path)) orelse return null;
    defer vfs.release(&node);
    return growthLimited(&node, length);
}

/// Whether the next buffer of a `writev` or `pwritev` to `fd` (at `at`,
/// or the descriptor's offset or end) would start at or past the
/// caller's `RLIMIT_FSIZE`. Linux cuts the whole vector at the limit and
/// sends no signal when some of it was written; here each buffer is a
/// write of its own, so the call ends before the one that would meet
/// the limit and send it.
fn atSizeLimit(fd: u64, at: ?u64) bool {
    const limit = fileSizeLimit() orelse return false;
    const of = getFile(fd) orelse return false;
    defer putFile(of);
    if (of.kind != .file or of.generated != null or devnode.of(&of.node) != null) return false;
    const offset = at orelse if (of.append) vfs.sizeOf(&of.node) else open_file.getOffset(of);
    return offset >= limit;
}

/// A file would go past `RLIMIT_FSIZE`: `SIGXFSZ` to the calling thread
/// (it ends the process unless handled or ignored, as on Linux), and
/// `EFBIG`.
noinline fn pastSizeLimit() u64 {
    const me = thread.current();
    _ = proc.withThread(me.process.?, me.id, signal.sendThreadLocked, signal.SIG.XFSZ);
    return err(.FBIG);
}

/// Before a write to or truncation of the regular file of `node` by the
/// calling thread: its set-user-ID bit, and its set-group-ID bit where
/// the group may run it, cleared unless the thread has `CAP_FSETID`
/// (Linux's `file_remove_privs`, `cred.privsRemovedByWrite`). Null, or
/// the error the change met (the write is not made then, as on Linux).
fn removePrivs(node: *const vfs.Node) ?u64 {
    const mode = vfs.modeOfNode(node) orelse return null;
    const kill = kcred.privsRemovedByWrite(&thread.current().cred, mode);
    if (kill == 0) return null;
    vfs.setNodeMode(node, @intCast(mode & ~kill)) catch |e| return vfsError(e);
    return null;
}

/// `removePrivs` of the file at `path` (as walked, `walked`), for a
/// truncation by path.
fn removePrivsAt(path: []const u8, walked: ?*const vfs.Walked) ?u64 {
    const m = fileMetaAt(path, walked) orelse return null;
    const kill = kcred.privsRemovedByWrite(&thread.current().cred, m.mode);
    if (kill == 0) return null;
    vfs.setModeWalked(path, walked, @intCast(m.mode & ~kill)) catch |e| return changeError(e);
    return null;
}

/// The mode, owner and times of the file at `path` (as walked, `walked`),
/// by its node (a filesystem in memory says a file's by its node alone);
/// null where they are not kept.
fn fileMetaAt(path: []const u8, walked: ?*const vfs.Walked) ?vfs.Meta {
    const node = (if (walked) |w| vfs.lookupWalked(path, w) else vfs.lookup(path)) orelse return null;
    defer vfs.release(&node);
    return vfs.metaOf(&node);
}

/// `pwrite64`: `write` to a file at `offset`, leaving the descriptor's
/// own offset alone. `ESPIPE` for what has no offsets, `EBADF` if it is
/// not open for writing.
fn sysPwrite(fd: u64, ptr: u64, count: u64, offset: u64) u64 {
    const of = getFileWith(fd, "write") orelse return badFd(fd);
    defer putFile(of);
    if (of.kind != .file) return err(.SPIPE);
    if (!of.writable) return err(.BADF);
    if (offset > std.math.maxInt(i64)) return err(.INVAL);
    return fileWrite(of, ptr, @min(count, abi.MAX_RW_COUNT), offset);
}

/// `ftruncate` and `truncate`: make a file exactly `length` bytes, cutting
/// it short or letting it end in zeroes. `EINVAL` for a descriptor that
/// is not a file open for writing, or a negative length; `EFBIG`;
/// for a path also `EISDIR`, `ENOENT`, `EROFS`.
fn sysFtruncate(fd: u64, length: u64) u64 {
    if (lacks(fd, "attrs")) return err(.PERM);
    const of = getFile(fd) orelse return badFd(fd);
    defer putFile(of);
    if (of.kind != .file or !of.writable or length > std.math.maxInt(i64)) return err(.INVAL);
    if (of.generated == null) if (growthLimited(&of.node, length)) |e| return e;
    if (removePrivs(&of.node)) |e| return e;
    vfs.truncate(&of.node, length) catch |e| return vfsError(e);
    if (of.path.len != 0) kinotify.notify(of.path, kinotify.IN.MODIFY, 0, false);
    return 0;
}

/// `fsync` and `fdatasync`: what was written to the file is on the medium
/// once they return 0; `EIO` if a write-back or flush of it failed, then
/// and every time after until it is rewritten or truncated (on myfs: until
/// the volume is mounted again; `docs/persistence.md`). A file kept in
/// memory only (the image, `/tmp`) has nothing to put anywhere, nor has a
/// directory of theirs; a directory of a filesystem on a disk is put on
/// the medium with what is in it (`vfs.syncHeld`: for myfs, a commit):
/// the filesystem it was opened in, wherever it is renamed to, and one
/// removed since too (its removal is put there), as Linux's.
fn sysFsync(fd: u64, data_only: bool) u64 {
    const of = getFile(fd) orelse return badFd(fd);
    defer putFile(of);
    if (of.kind == .directory) {
        const dir = DirText.of(of.dir.?) orelse return err(.NOMEM);
        defer dir.deinit();
        vfs.syncHeld(of.dir.?, dir.text) catch |e| return vfsError(e);
        return 0;
    }
    if (of.kind != .file) return 0;
    vfs.sync(&of.node, data_only) catch |e| return vfsError(e);
    return 0;
}

/// `sync` and `syncfs`: every filesystem on a disk committed (myfs), and
/// every cached object written back and flushed. Errors are not told
/// (Linux's `sync` returns nothing; `syncfs` should tell its own
/// filesystem's, a task in `docs/todo.md`): they stay, for the next
/// `fsync` of each.
fn sysSync() u64 {
    _ = vfs.syncAll(); // the filesystems on disks: a commit each
    _ = pagecache.syncAll();
    return 0;
}

/// End the machine as a reboot command says: every filesystem committed
/// and out of the table, the network's lease given back, then the
/// firmware. (Linux leaves the syncing to the caller -- "reboot doesn't
/// sync: do that yourself before calling this"; MyOS does it here, so a
/// reboot cannot lose what a `sync` would have saved.) `pub` for the test
/// kernel's scenarios, which reach the path a command of its own has no
/// command for (HALT).
pub fn rebootCommand(cmd: u32) noreturn {
    _ = vfs.syncAll();
    _ = pagecache.syncAll();
    const left = vfs.unmountForShutdown();
    if (left != 0) log.info("{d} mounts are still in use; left in place", .{left});
    _ = knet.release();
    log.info("ending the machine", .{});
    switch (cmd) {
        abi.REBOOT.CMD_RESTART => power.reset(),
        abi.REBOOT.CMD_HALT => power.halt(),
        abi.REBOOT.CMD_POWER_OFF => power.powerOff(),
        else => unreachable, // the checks above refuse anything else
    }
    unreachable;
}

/// `reboot(magic1, magic2, cmd, arg)`: restart, halt or power off the
/// machine, as Linux's `reboot` gives it -- the magic numbers and the
/// commands as Linux's, the arguments as Linux reads them (the lower
/// halves of the registers; `arg` is ignored, as with Linux's RESTART).
/// Only with `CAP_SYS_BOOT`, as on Linux, and no view
/// (`mayNotPrivileged`). What a command cannot be is refused as Linux
/// refuses it: the
/// permission first, then the magic, then the command.
fn sysReboot(magic1: u64, magic2: u64, cmd: u64, arg: u64) u64 {
    _ = arg;
    if (mayNotPrivileged(.sys_boot)) |e| return e;
    if (@as(u32, @truncate(magic1)) != abi.REBOOT.MAGIC1) return err(.INVAL);
    const m2 = @as(u32, @truncate(magic2));
    if (m2 != abi.REBOOT.MAGIC2 and m2 != abi.REBOOT.MAGIC2A and
        m2 != abi.REBOOT.MAGIC2B and m2 != abi.REBOOT.MAGIC2C) return err(.INVAL);
    switch (@as(u32, @truncate(cmd))) {
        abi.REBOOT.CMD_RESTART => rebootCommand(abi.REBOOT.CMD_RESTART),
        abi.REBOOT.CMD_HALT => rebootCommand(abi.REBOOT.CMD_HALT),
        abi.REBOOT.CMD_POWER_OFF => rebootCommand(abi.REBOOT.CMD_POWER_OFF),
        else => return err(.INVAL),
    }
}

/// `msync`: the range must be mapped (`ENOMEM`), start on a page and
/// have sensible flags (`EINVAL`). With `MS_SYNC`, the shared mappings of
/// files on a disk in it are written back to their files and put on the
/// medium (`filemap.zig`; `EIO` if that failed) before it returns.
/// `MS_ASYNC` asks nothing more, as on Linux since 2.6.19: the cache
/// writes dirty pages back anyway. Files kept in memory (memory files,
/// `/tmp`) are their mappings' pages themselves: nothing to write.
fn sysMsync(addr: u64, length: u64, flags: u64) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    if (addr % 4096 != 0 or flags & ~@as(u64, abi.MSYNC.ASYNC | abi.MSYNC.SYNC | abi.MSYNC.INVALIDATE) != 0) return err(.INVAL);
    if (flags & abi.MSYNC.ASYNC != 0 and flags & abi.MSYNC.SYNC != 0) return err(.INVAL);
    if (length == 0) return 0;
    if (addr +% length < addr) return err(.NOMEM);
    if (!user_memory.isCovered(p, addr, length)) return err(.NOMEM);
    if (flags & abi.MSYNC.SYNC != 0) return user_memory.syncFileMappings(p, addr, length);
    return 0;
}

/// How many times a system call that acts on what the walk of its path
/// found is made, when the VFS refuses it because the path names
/// something else by the time it acts (`vfs.ChangeError.Stale`: a change
/// of that name came between): the path is walked again and looked at
/// again, as Linux's `retry_estale` walks again with `LOOKUP_REVAL`. The
/// last time it goes by the path alone, as such a call did before it had
/// the walk's answer (`vfs.noteByPath` counts that).
const TRIES = 4;

/// What a try of such a call gives when it is to be made again: no
/// system call result (none of these gives one so large but an error).
const STALE: u64 = 1 << 63;

/// `vfsError`, with `STALE` for `error.Stale`.
fn changeError(e: vfs.ChangeError) u64 {
    return switch (e) {
        error.Stale => STALE,
        else => |other| vfsError(other),
    };
}

/// `f(args, by_path)` made until it gives something else than `STALE`,
/// at most `TRIES` times, the last with `by_path` (when it hands the VFS
/// no walk's answer and cannot be refused). A try that found nothing
/// (`ENOENT`, `ENOTDIR`) while a directory was renamed or removed beside
/// it is made again too: the name may have been asked for by a path a
/// directory above it had left. The last try is walked and made with no
/// move of a directory beside it (`vfs.dirs.movesLock`; one the call
/// makes itself, a `rename` of a directory or an `rmdir`, is announced
/// under it), so its path is the one the walk found all along, as
/// `madeTries`' is.
fn walkedTries(comptime f: anytype, args: anytype) u64 {
    for (0..TRIES - 1) |_| {
        const seen = vfs.dirs.seen();
        const r = @call(.never_inline, f, args ++ .{false});
        if (r == STALE) continue;
        if ((r == err(.NOENT) or r == err(.NOTDIR)) and !vfs.dirs.steady(seen)) {
            vfs.dirs.awaitMoves();
            continue;
        }
        return r;
    }
    vfs.noteByPath();
    vfs.dirs.movesLock();
    defer vfs.dirs.movesUnlock();
    return @call(.never_inline, f, args ++ .{true});
}

/// `f(args)` for a call that makes a name where the walk of its path
/// found nothing (`mkdir`, `symlink`, `mknod`, a socket's `bind`), made
/// again from a new walk while it gives `STALE` (the directory the walk
/// found is not the one the path names by the time the name is made: a
/// directory was renamed or removed and another put at its path, which
/// is never made in for it), the last time with no move of a directory
/// beside its walk and the making (`vfs.dirs.movesLock`), when what the
/// walk found is what the path names.
fn madeTries(comptime f: anytype, args: anytype) u64 {
    for (0..TRIES - 1) |_| {
        const r = @call(.never_inline, f, args);
        if (r != STALE) return r;
        vfs.dirs.awaitMoves();
    }
    vfs.dirs.movesLock();
    defer vfs.dirs.movesUnlock();
    const r = @call(.never_inline, f, args);
    // (Not so with the moves held off; if it were, the directory is not
    // the one walked to.)
    return if (r == STALE) err(.NOENT) else r;
}

/// What the walk of `given` found, for the VFS; null on the last try of
/// `walkedTries` (by the path).
fn answerOf(given: *const Path, by_path: bool) ?*const vfs.Walked {
    return if (by_path) null else &given.walked;
}

/// What `given` names, by its walk unless `by_path` (`namedWalked`).
fn namedTry(given: *const Path, by_path: bool) Named {
    return namedBy(given.text, answerOf(given, by_path));
}

fn sysTruncate(path_ptr: u64, length: u64) u64 {
    return walkedTries(truncateTry, .{ path_ptr, length });
}

fn truncateTry(path_ptr: u64, length: u64, by_path: bool) u64 {
    var given = switch (Path.from(CWD, path_ptr)) {
        .path => |p| p,
        .fail => |e| return e,
    };
    defer given.deinit();
    if (length > std.math.maxInt(i64)) return err(.INVAL);
    switch (namedTry(&given, by_path)) {
        .none => return missing(given.text, answerOf(&given, by_path)),
        .directory => return err(.ISDIR),
        .file => {},
        else => return err(.INVAL),
    }
    if (truncateRefused(given.text)) |e| return e;
    var writer: ?*@import("filemap.zig").FileObject = null;
    if (truncateWriter(given.text, &writer)) |e| return e;
    defer if (writer) |fo| @import("filemap.zig").putWriter(fo);
    if (growthLimitedAt(given.text, answerOf(&given, by_path), length)) |e| return e;
    // (A file of the image: copied to the state first.)
    if (removePrivsAt(given.text, answerOf(&given, by_path))) |e| return e;
    vfs.truncateWalked(given.text, answerOf(&given, by_path), length) catch |e| return changeError(e);
    kinotify.notify(given.text, kinotify.IN.MODIFY, 0, false);
    return 0;
}

/// `mkdir` and `mkdirat`: make an empty directory. `EEXIST`, `ENOENT` or
/// `ENOTDIR` for the directory it is to go into, `EROFS`, `ENOSPC`. In
/// the mount the walk ended in, its entry in the cache of names removed by
/// the directory the walk found (`vfs.mkdirWalked`); its mode and owner
/// are given after, by its path (the filesystem's `mkdir` takes none).
fn sysMkdir(dirfd: u64, path_ptr: u64, mode: u64) u64 {
    return madeTries(mkdirTry, .{ dirfd, path_ptr, mode });
}

fn mkdirTry(dirfd: u64, path_ptr: u64, mode: u64) u64 {
    var given = switch (Path.fromNoFollow(dirfd, path_ptr)) {
        .path => |p| p,
        .fail => |e| return e,
    };
    defer given.deinit();
    if (namedWalked(&given) != .none) return err(.EXIST);
    if (makeRefused(given.text, &given.walked)) |e| return e;
    // The directory is made with its mode and owner in the same change,
    // as Linux does; no separate `setMode` and owner call follows.
    const made = madeBy(given.text, &given.walked, mode, true, 0o755);
    vfs.mkdirWalked(given.text, &given.walked, made.mode, made.uid, made.gid) catch |e| return changeError(e);
    kinotify.notify(given.text, kinotify.IN.CREATE, 0, true);
    return 0;
}

/// `unlink`, `rmdir` and `unlinkat`: take a file's name away (the file
/// lives while it is open), or remove an empty directory. `ENOENT`,
/// `EISDIR` and `ENOTDIR` for the wrong one of the two, `ENOTEMPTY`,
/// `EROFS`, `EBUSY` for a mount point, `EINVAL` for unknown flags. What
/// is removed is what the walk found and was looked at (`walkedTries`).
fn sysUnlink(dirfd: u64, path_ptr: u64, flags: u64) u64 {
    return walkedTries(unlinkTry, .{ dirfd, path_ptr, flags });
}

fn unlinkTry(dirfd: u64, path_ptr: u64, flags: u64, by_path: bool) u64 {
    if (flags & ~@as(u64, abi.AT_REMOVEDIR) != 0) return err(.INVAL);
    // (The path through `pathInto` and what it names looked at in
    // `unlinkKind`: this frame is on the stack under the walk and under
    // the filesystem's removal, each read cold from a disk.)
    var given: Path = undefined;
    const failed = pathInto(dirfd, path_ptr, &given);
    if (failed != 0) return failed;
    defer given.deinit();
    const directory = flags & abi.AT_REMOVEDIR != 0;
    const refused = unlinkKind(&given, by_path, directory);
    if (refused != 0) return refused;
    const w = answerOf(&given, by_path);
    (if (directory) vfs.rmdirWalked(given.text, w) else vfs.unlinkWalked(given.text, w)) catch |e| return changeError(e);
    kinotify.notify(given.text, kinotify.IN.DELETE, 0, directory);
    return 0;
}

/// For `unlinkTry`: 0 if what `given` names may be removed by the caller
/// and is of the kind asked for (`directory`: `rmdir`), or the error.
fn unlinkKind(given: *const Path, by_path: bool, directory: bool) u64 {
    const what = namedTry(given, by_path);
    // The directory's permission first, then what the name is, as Linux's
    // `may_delete`.
    if (what == .file or what == .directory or what == .symlink or what == .fifo or what == .socket or what == .node) {
        if (removeRefused(given.text, answerOf(given, by_path), what == .directory)) |e| return e;
    }
    switch (what) {
        .none => return missing(given.text, answerOf(given, by_path)),
        .file => if (directory or given.directory_wanted) return err(.NOTDIR),
        .directory => if (!directory) return err(.ISDIR),
        .symlink => if (directory) return err(.NOTDIR), // the link goes, not what it points to
        // A FIFO's name goes, its pipe staying with whoever has it open;
        // a device's node, the device staying.
        .fifo, .socket, .node => if (directory or given.directory_wanted) return err(.NOTDIR),
        // The resolver's configuration the kernel stands in with: the
        // filesystem has no file there to take away (`rm -f` before a
        // real one is written).
        .generated => |g| return if (g.file == .resolv_conf) err(.NOENT) else err(.PERM),
        // What this kernel itself puts into /proc stays.
        else => return err(.PERM),
    }
    return 0;
}

/// `rename`, `renameat` and `renameat2`: give a file or directory another
/// name, replacing a file of that name or an empty directory. Within one
/// filesystem (`EXDEV`). `ENOENT`, `EISDIR`, `ENOTDIR`, `ENOTEMPTY`,
/// `EINVAL` for a directory moved into itself or for flags (none is
/// supported), `EROFS`, `EBUSY`, `ENOSPC`.
fn sysRename(old_dirfd: u64, old_ptr: u64, new_dirfd: u64, new_ptr: u64, flags: u64) u64 {
    return walkedTries(renameTry, .{ old_dirfd, old_ptr, new_dirfd, new_ptr, flags });
}

fn renameTry(old_dirfd: u64, old_ptr: u64, new_dirfd: u64, new_ptr: u64, flags: u64, by_path: bool) u64 {
    if (flags != 0) return err(.INVAL);
    // (The paths through `pathInto`, the answer about the old name in
    // `renamedKind` and the notes after in `renamed`: this frame is on
    // the stack while the filesystem renames, which with a file replaced
    // whose blocks are freed is the deepest a system call goes.)
    var old: Path = undefined;
    const old_failed = pathInto(old_dirfd, old_ptr, &old);
    if (old_failed != 0) return old_failed;
    defer old.deinit();
    var new: Path = undefined;
    const new_failed = pathInto(new_dirfd, new_ptr, &new);
    if (new_failed != 0) return new_failed;
    defer new.deinit();
    var is_dir = false;
    const refused = renamedKind(&old, by_path, &is_dir);
    if (refused != 0) return refused;
    if (renameRefused(old.text, answerOf(&old, by_path), new.text, answerOf(&new, by_path), is_dir, namedTry(&new, by_path))) |e| return e;
    vfs.renameWalked(old.text, answerOf(&old, by_path), new.text, answerOf(&new, by_path)) catch |e| return changeError(e);
    renamed(old.text, new.text, is_dir);
    return 0;
}

/// `Path.fromNoFollow` into `out`: 0, or the error to return.
inline fn pathInto(dirfd: u64, ptr: u64, out: *Path) u64 {
    return Path.fromWalkInto(out, dirfd, ptr, false, false, null);
}

/// For `renameTry`: whether what `old` names is a directory, into
/// `is_dir`; 0, or the error if it is nothing or nothing to rename.
fn renamedKind(old: *Path, by_path: bool, is_dir: *bool) u64 {
    is_dir.* = switch (namedTry(old, by_path)) {
        .none => return missing(old.text, answerOf(old, by_path)),
        .directory => true,
        .file, .symlink, .fifo, .socket, .node => false,
        else => return err(.PERM),
    };
    return 0;
}

/// For `renameTry`: the two halves of the move told to who watches, one
/// cookie for both, and the watches follow.
fn renamed(old: []const u8, new: []const u8, is_dir: bool) void {
    const cookie = kinotify.newCookie();
    kinotify.notify(old, kinotify.IN.MOVED_FROM, cookie, is_dir);
    kinotify.notify(new, kinotify.IN.MOVED_TO, cookie, is_dir);
    kinotify.moved(old, new);
}

/// `fchmod`: a file's or directory's permission bits, where they are kept
/// (`/tmp`, myfs, and FAT32's read-only bit); `EROFS` elsewhere. Kept,
/// reported by `stat`, and changed by Linux's rule (`cred.chmod`): only
/// by the owner or a thread with `CAP_FOWNER` (`EPERM`), the set-group-ID
/// bit dropped for a caller outside the file's group without
/// `CAP_FSETID`. The rule is decided by the object changed: the open
/// file's node, a held directory with no rename of a directory beside
/// (`vfs.dirs.movesLock`), a terminal's node by its number. A directory
/// removed since it was opened is changed where it is kept
/// (`changeGoneDir`), as Linux changes the inode of one. A descriptor
/// made with `O_PATH` is none here (`EBADF`) but with `any`, for
/// `fchmodat2` with `AT_EMPTY_PATH`, as Linux's: one that is a name and
/// nothing else is changed by its name (`chmodName`).
fn sysFchmod(fd: u64, mode: u64, any: bool) u64 {
    if (lacks(fd, "attrs")) return err(.PERM);
    const of = (if (any) getFileAny(fd) else getFile(fd)) orelse return badFd(fd);
    defer putFile(of);
    switch (of.kind) {
        .file => {
            if (of.generated != null or of.node.ops.set_mode == null or vfs.mountFlagsOf(of.mount).read_only or outsideWriteLimit(of)) return err(.ROFS);
            const bits = modeChange(nodeAttrs(&of.node), mode) catch |e| return vfsError(e);
            vfs.setNodeMode(&of.node, bits) catch |e| return vfsError(e);
            if (of.path.len != 0) kinotify.notify(of.path, kinotify.IN.ATTRIB, 0, false);
            return 0;
        },
        .directory => {
            vfs.dirs.movesLock();
            defer vfs.dirs.movesUnlock();
            const dir = DirText.of(of.dir.?) orelse return err(.NOMEM);
            defer dir.deinit();
            if (dir.gone) return changeGoneDir(of.dir.?, dir.text, .{ .mode = mode });
            if (vfs.mountFlagsAt(dir.text).read_only) return err(.ROFS);
            vfs.setModeChecked(dir.text, null, chmodDecision(&mode)) catch |e| return byPathError(e);
            kinotify.notify(dir.text, kinotify.IN.ATTRIB, 0, true);
            return 0;
        },
        // The terminal's node in `/dev/pts`, as `chmod` of it (`mesg`).
        .pty_slave => {
            const t = kpty.find(of.pty.index) orelse return err(.NOENT);
            const bits = modeChange(.{ .mode = t.mode, .uid = t.uid, .gid = t.gid }, mode) catch |e| return vfsError(e);
            return if (kpty.setMode(of.pty.index, bits)) 0 else err(.NOENT);
        },
        // A socket: taken and not kept. (The .NET runtime sets the bits of
        // its diagnostics socket before binding it. On Linux they become
        // the bits of the name `bind` makes; here the name is made with
        // the umask's.) Its inode is its maker's on Linux, which a socket
        // here does not keep: every caller is taken for it, so the rule
        // has nothing to refuse.
        .socket => return 0,
        .path => return if (of.path.len == 0) err(.ROFS) else chmodName(of.path, mode),
        else => return err(.ROFS),
    }
}

/// Whether a change of the file `of` is open on (its mode, owner, times)
/// is outside what the caller's view lets it change (`vfs.mayChange`), by
/// the path it was opened by: as through a read-only mount. A file open
/// for writing was allowed when it was opened.
fn outsideWriteLimit(of: *const OpenFile) bool {
    return !of.writable and of.path.len != 0 and !vfs.mayChange(of.path);
}

/// `sysFchmod` of a descriptor that is the name `path` and nothing else
/// (`open_file.Kind.path`): as `chmod` of the name, a link at its end not
/// followed (`chmodTry`; a link is refused, `EOPNOTSUPP`).
noinline fn chmodName(path: []const u8, mode_asked: u64) u64 {
    var mode = mode_asked;
    switch (named(path)) {
        .none => return err(.NOENT),
        .symlink, .exe_link => return if (vfs.mountFlagsAt(path).read_only) err(.ROFS) else err(.OPNOTSUPP),
        else => {},
    }
    if (vfs.mountFlagsAt(path).read_only) return err(.ROFS);
    vfs.setModeChecked(path, null, chmodDecision(&mode)) catch |e| return byPathError(e);
    kinotify.notify(path, kinotify.IN.ATTRIB, 0, false);
    return 0;
}

/// The mode, owner and group of the file of `node`, which a `chmod` or
/// `chown` of it is decided by; the image's files are user 0's.
fn nodeAttrs(node: *const vfs.Node) vfs.Attrs {
    if (vfs.metaOf(node)) |m| return .{ .mode = m.mode, .uid = m.uid, .gid = m.gid };
    return .{ .mode = vfs.modeOfNode(node) orelse 0, .uid = 0, .gid = 0 };
}

/// The bits a `chmod` to `mode` gives a file that has `now`, by the
/// calling thread (`cred.chmod`), or `error.NotPermitted`.
fn modeChange(now: vfs.Attrs, mode: u64) vfs.Error!u16 {
    const me = thread.current();
    const groups: []const u32 = if (me.groups) |g| g.ids else &.{};
    const bits = kcred.chmod(&me.cred, groups, .{ now.uid, now.gid }, @truncate(mode & 0o7777)) catch return error.NotPermitted;
    return @intCast(bits);
}

/// `modeChange` to the mode at `mode`, for the VFS to decide by the
/// object it changes (`vfs.setModeChecked`).
fn chmodDecision(mode: *const u64) vfs.ModeDecision {
    return .{ .ctx = mode, .f = struct {
        fn f(ctx: *const anyopaque, now: vfs.Attrs) vfs.Error!u16 {
            const m: *const u64 = @ptrCast(@alignCast(ctx));
            return modeChange(now, m.*);
        }
    }.f };
}

/// `ownerChange` to the user and group at `asked`, for the VFS to decide
/// by the object it changes (`vfs.setOwnerChecked`).
fn chownDecision(asked: *const [2]u64) vfs.OwnerDecision {
    return .{ .ctx = asked, .f = struct {
        fn f(ctx: *const anyopaque, now: vfs.Attrs) vfs.Error![2]?u32 {
            const a: *const [2]u64 = @ptrCast(@alignCast(ctx));
            return ownerChange(.{ now.uid, now.gid }, a[0], a[1]) orelse error.NotPermitted;
        }
    }.f };
}

/// The error number of a change by the path alone, which is never
/// refused as stale (`vfs.settle`).
fn byPathError(e: vfs.ChangeError) u64 {
    return switch (e) {
        error.Stale => err(.NOENT),
        else => |other| vfsError(other),
    };
}

/// `chmod`, `fchmodat` and `fchmodat2`: the same by path (links followed;
/// a link's own bits cannot change). `fchmodat2` has flags, which is how
/// the C library's `fchmodat` gets its own: `AT_SYMLINK_NOFOLLOW` (what
/// is named is not followed if it is a link, and a link is refused,
/// `EOPNOTSUPP`, as on Linux) and `AT_EMPTY_PATH` (an empty path: the
/// descriptor itself, as `fchmod`). `ENOENT`, `EROFS`, `EPERM` (Linux's
/// rule, as `fchmod`), `EINVAL` for other flags. The rule is decided by
/// what the walk found, and the change made only if the name still names
/// it (`vfs.setModeChecked`).
fn sysChmod(dirfd: u64, path_ptr: u64, mode: u64, flags: u64) u64 {
    if (flags & ~@as(u64, abi.AT_SYMLINK_NOFOLLOW | abi.AT_EMPTY_PATH) != 0) return err(.INVAL);
    if (flags & abi.AT_EMPTY_PATH != 0) {
        var first: [1]u8 = undefined;
        uaccess.copyFromUser(&first, path_ptr) catch return err(.FAULT);
        if (first[0] == 0) return sysFchmod(dirfd, mode, true);
    }
    return walkedTries(chmodTry, .{ dirfd, path_ptr, mode, flags & abi.AT_SYMLINK_NOFOLLOW != 0 });
}

fn chmodTry(dirfd: u64, path_ptr: u64, mode: u64, no_follow: bool, by_path: bool) u64 {
    var given = switch (Path.fromFollowing(dirfd, path_ptr, !no_follow)) {
        .path => |p| p,
        .fail => |e| return e,
    };
    defer given.deinit();
    const what = namedTry(&given, by_path);
    if (what == .none) return missing(given.text, answerOf(&given, by_path));
    // Through a read-only mount: nothing (Linux's `chmod_common` asks
    // `mnt_want_write` first).
    if (vfs.mountFlagsWalked(given.text, answerOf(&given, by_path)).read_only) return err(.ROFS);
    if (what == .symlink) return err(.OPNOTSUPP);
    vfs.setModeChecked(given.text, answerOf(&given, by_path), chmodDecision(&mode)) catch |e| return changeError(e);
    kinotify.notify(given.text, kinotify.IN.ATTRIB, 0, what == .directory);
    return 0;
}

/// The `chown` family: a file's owner and group (`-1` leaves one as it
/// is), kept where its filesystem keeps them (`/tmp`; `EROFS` elsewhere).
/// As on Linux: a thread with `CAP_CHOWN` may give any; another may give
/// its own file to a group it is in, and nothing else (`EPERM`). Links are
/// followed but by `lchown` and `AT_SYMLINK_NOFOLLOW`. Of what is not a
/// directory (a file, a device node, a FIFO, a socket), the set-user-ID
/// bit and the set-group-ID bit (where the group may run it) are cleared,
/// whoever makes the call (`vfs.withoutSetid`, Linux's `chown_common`),
/// in the same change as the owner (`vfs.Fs.set_owner`, as Linux's
/// `notify_change` with `ATTR_UID` and `ATTR_KILL_SUID` together): an
/// `execve` never finds the new owner with the bits still set. The rule
/// is decided by the object changed (`vfs.setOwnerChecked`).
fn sysChown(dirfd: u64, path_ptr: u64, uid: u64, gid: u64, flags: u64, follow: bool) u64 {
    if (flags & ~@as(u64, abi.AT_SYMLINK_NOFOLLOW | abi.AT_EMPTY_PATH) != 0) return err(.INVAL);
    if (flags & abi.AT_EMPTY_PATH != 0) {
        // The descriptor itself, if the path is empty.
        var first: [1]u8 = undefined;
        uaccess.copyFromUser(&first, path_ptr) catch return err(.FAULT);
        if (first[0] == 0) return sysFchown(dirfd, uid, gid, true);
    }
    const no_follow = !follow or flags & abi.AT_SYMLINK_NOFOLLOW != 0;
    return walkedTries(chownTry, .{ dirfd, path_ptr, uid, gid, no_follow });
}

fn chownTry(dirfd: u64, path_ptr: u64, uid: u64, gid: u64, no_follow: bool, by_path: bool) u64 {
    var given = switch (Path.fromFollowing(dirfd, path_ptr, !no_follow)) {
        .path => |p| p,
        .fail => |e| return e,
    };
    defer given.deinit();
    const w = answerOf(&given, by_path);
    const what = namedTry(&given, by_path);
    if (what == .none) return missing(given.text, w);
    if (!vfs.isWritableWalked(given.text, w)) return err(.ROFS);
    const asked = [2]u64{ uid, gid };
    vfs.setOwnerChecked(given.text, w, what != .directory, chownDecision(&asked)) catch |e| return changeError(e);
    kinotify.notify(given.text, kinotify.IN.ATTRIB, 0, what == .directory);
    return 0;
}

fn sysFchown(fd: u64, uid: u64, gid: u64, any: bool) u64 {
    if (lacks(fd, "attrs")) return err(.PERM);
    const of = (if (any) getFileAny(fd) else getFile(fd)) orelse return badFd(fd);
    defer putFile(of);
    switch (of.kind) {
        .file => {
            if (of.generated != null or of.node.ops.set_owner == null or vfs.mountFlagsOf(of.mount).read_only or outsideWriteLimit(of)) return err(.ROFS);
            const now = nodeAttrs(&of.node);
            const change = ownerChange(.{ now.uid, now.gid }, uid, gid) orelse return err(.PERM);
            vfs.setNodeOwner(&of.node, change[0], change[1], true) catch |e| return vfsError(e);
            return 0;
        },
        .directory => {
            // No rename of a directory meanwhile: the path is the held
            // directory's from the look to the change.
            vfs.dirs.movesLock();
            defer vfs.dirs.movesUnlock();
            const dir = DirText.of(of.dir.?) orelse return err(.NOMEM);
            defer dir.deinit();
            if (dir.gone) return changeGoneDir(of.dir.?, dir.text, .{ .owner = .{ uid, gid } });
            if (!vfs.isWritablePath(dir.text)) return err(.ROFS);
            const asked = [2]u64{ uid, gid };
            vfs.setOwnerChecked(dir.text, null, false, chownDecision(&asked)) catch |e| return byPathError(e);
            return 0;
        },
        // The terminal's node in `/dev/pts`, as `chown` of it.
        .pty_slave => {
            const t = kpty.find(of.pty.index) orelse return err(.NOENT);
            const change = ownerChange(.{ t.uid, t.gid }, uid, gid) orelse return err(.PERM);
            return if (kpty.setOwner(of.pty.index, change[0], change[1], true)) 0 else err(.NOENT);
        },
        // A pipe's or a socket's: an inode of their own on Linux, its
        // maker's, which they do not keep here (every caller is taken for
        // it). Linux's rule is asked all the same, and nothing is kept.
        .pipe_read, .pipe_write, .pipe_both, .socket => {
            const cred = credNow();
            const own = [2]u32{ cred.uid[proc.Cred.FS], cred.gid[proc.Cred.FS] };
            _ = ownerChange(own, uid, gid) orelse return err(.PERM);
            return 0;
        },
        // (With `AT_EMPTY_PATH` only: a name and nothing else, changed by it.)
        .path => return if (of.path.len == 0) 0 else chownName(of.path, uid, gid),
        else => return 0,
    }
}

/// `sysFchown` of a descriptor that is the name `path` and nothing else
/// (`open_file.Kind.path`): as `lchown` of the name (`chownTry`), the
/// link's own owner for a link.
noinline fn chownName(path: []const u8, uid: u64, gid: u64) u64 {
    if (named(path) == .none) return err(.NOENT);
    if (!vfs.isWritablePath(path)) return err(.ROFS);
    const asked = [2]u64{ uid, gid };
    vfs.setOwnerChecked(path, null, true, chownDecision(&asked)) catch |e| return byPathError(e);
    kinotify.notify(path, kinotify.IN.ATTRIB, 0, false);
    return 0;
}

/// What a `chown` of something owned by `now` (user, group) to `uid` and
/// `gid` (`-1`: as it is) sets, or null if the caller may not: Linux's
/// rule (`cred.chown`), by the calling thread's filesystem user and its
/// groups; and a user or group other than the one it has only where the
/// caller's view lists it (`view.allowsOwner`): a process bound to its
/// users cannot make files that look like another's, `CAP_CHOWN` or not.
fn ownerChange(now: [2]u32, uid: u64, gid: u64) ?[2]?u32 {
    const me = thread.current();
    const groups: []const u32 = if (me.groups) |g| g.ids else &.{};
    const change = kcred.chown(&me.cred, groups, now, @truncate(uid), @truncate(gid)) catch return null;
    const new_uid: ?u32 = if (change[0]) |u| (if (u != now[0]) u else null) else null;
    const new_gid: ?u32 = if (change[1]) |g| (if (g != now[1]) g else null) else null;
    if (!proc.viewAllowsOwner(new_uid, new_gid)) return null;
    return change;
}

/// What `fchmod`, `fchown` or `futimens` asks of a directory that is no
/// more (`changeGoneDir`).
const GoneChange = union(enum) {
    mode: u64,
    /// The user and group asked (`-1`: as it is).
    owner: [2]u64,
    /// The access and modification times (null: as it is).
    times: [2]?i64,
};

/// `GoneChange` of the directory `d`, removed (its path was `was_at`),
/// on what is kept of it (`vfs.dirs.changeLast`), as Linux changes the
/// inode of a removed directory still open: decided by Linux's rules on
/// its mode and owner as kept, and made only if they are still that by
/// the time it is made (else decided again). Its change time is now.
/// The system call's result.
fn changeGoneDir(d: *vfs.Dir, was_at: []const u8, asked: GoneChange) u64 {
    const Change = struct {
        /// What the change was decided by (made up as `fstat` makes it,
        /// if nobody noted it), and what it sets.
        by: abi.Stat,
        to: abi.Stat,

        fn apply(ctx: *anyopaque, last: *[vfs.dirs.LAST]u8, noted: bool) bool {
            const c: *const @This() = @ptrCast(@alignCast(ctx));
            const st: *abi.Stat = @ptrCast(@alignCast(last));
            if (!noted) st.* = c.by;
            if (st.mode != c.by.mode or st.uid != c.by.uid or st.gid != c.by.gid) return false;
            st.mode = c.to.mode;
            st.uid = c.to.uid;
            st.gid = c.to.gid;
            st.atime = c.to.atime;
            st.mtime = c.to.mtime;
            st.ctime = c.to.ctime;
            return true;
        }
    };
    const now: i64 = @intCast(kclock.wallNanos());
    while (true) {
        var c: Change = undefined;
        statGoneDir(d, was_at, &c.by);
        c.to = c.by;
        const attrs: vfs.Attrs = .{ .mode = @truncate(c.by.mode & 0o7777), .uid = c.by.uid, .gid = c.by.gid };
        switch (asked) {
            .mode => |m| {
                const bits = modeChange(attrs, m) catch |e| return vfsError(e);
                c.to.mode = abi.S.IFDIR | bits;
            },
            .owner => |o| {
                const change = ownerChange(.{ attrs.uid, attrs.gid }, o[0], o[1]) orelse return err(.PERM);
                if (change[0]) |u| c.to.uid = u;
                if (change[1]) |g| c.to.gid = g;
            },
            .times => |t| {
                if (t[0] == null and t[1] == null) return 0; // (nothing to change, as Linux's)
                if (t[0]) |a| c.to.atime = timeSpecOf(a);
                if (t[1]) |m| c.to.mtime = timeSpecOf(m);
            },
        }
        c.to.ctime = timeSpecOf(now);
        // (Gone for good: never null here.)
        if (vfs.dirs.changeLast(d, &c, Change.apply) orelse true) return 0;
    }
}

/// `umask`: set the calling process's creation mask, return the old one.
fn sysUmask(mask: u64) u64 {
    const p = thread.current().process orelse return 0o022;
    return proc.umaskOf(p).swap(@truncate(mask & 0o777), .acq_rel);
}

/// The mode and owner a new file (`dir` false) or directory at `path`
/// asked for with `mode` gets (`cred.made`, Linux's `vfs_prepare_mode`
/// and `inode_init_owner`): the bits less the calling process's umask (a
/// directory only `0o1777` of them), the calling thread's filesystem
/// user, and its filesystem group or, in a set-group-ID directory, that
/// directory's group (a directory its set-group-ID bit too). A kernel
/// thread's gets `fallback`.
fn madeBy(path: []const u8, walked: *const vfs.Walked, mode: u64, dir: bool, fallback: u16) vfs.Made {
    const me = thread.current();
    const fs_uid = me.cred.uid[proc.Cred.FS];
    const p = me.process orelse return .{ .mode = fallback, .uid = fs_uid, .gid = me.cred.gid[proc.Cred.FS] };
    const groups: []const u32 = if (me.groups) |g| g.ids else &.{};
    const m = kcred.made(&me.cred, groups, parentAttrs(path, walked), @truncate(mode & 0o7777), proc.umaskOf(p).load(.monotonic), dir);
    return .{ .mode = @intCast(m.mode), .uid = fs_uid, .gid = m.gid };
}

/// The mode and group of the directory `path` is to be made in (a walk's
/// answer, `walked` its walk's): by the handle the walk found the
/// directory by, where its filesystem says them of one
/// (`vfs.parentAttrs`), so no path is walked for them again; else by its
/// path. Null if its mount is gone.
fn parentAttrs(path: []const u8, walked: *const vfs.Walked) ?kcred.Parent {
    const a = vfs.parentAttrs(path, walked) orelse return null;
    return .{ .mode = a.mode, .gid = a.gid };
}

/// A write to a thread's `comm` in `/proc`: its new name, the first 15
/// bytes up to a newline. `ESRCH` if the thread is gone.
fn writeComm(pid: u64, tid: u64, ptr: u64, count: u64) u64 {
    var buf: [16]u8 = undefined;
    const n: usize = @intCast(@min(count, buf.len));
    uaccess.copyFromUser(buf[0..n], ptr) catch return err(.FAULT);
    const name = std.mem.sliceTo(buf[0..n], '\n');
    const p = thread.current().process orelse return err(.SRCH);
    if (p.pid != pid) return err(.SRCH);
    return if (proc.setThreadName(p, tid, name)) count else err(.SRCH);
}

/// A write to `/proc/<pid>/loginuid` opened at offset `offset`: the
/// user ID in decimal (a newline after it allowed), as Linux's
/// `proc_loginuid_write`. `EPERM` for another process's, or where the
/// caller may not change it (`process.setLoginUid`); `EINVAL` for a text
/// that is no number or a write past the start; `E2BIG` for a page or
/// more.
noinline fn writeLoginUid(pid: u64, offset: u64, ptr: u64, count: u64) u64 {
    const p = thread.current().process orelse return err(.PERM);
    if (p.pid != pid) return err(.PERM);
    if (count >= 4096) return err(.@"2BIG");
    if (offset != 0) return err(.INVAL);
    var buf: [16]u8 = undefined;
    if (count > buf.len) return err(.INVAL);
    const n: usize = @intCast(count);
    uaccess.copyFromUser(buf[0..n], ptr) catch return err(.FAULT);
    const text = std.mem.trimEnd(u8, buf[0..n], "\n");
    const uid = std.fmt.parseInt(u32, text, 10) catch return err(.INVAL);
    proc.setLoginUid(p, &thread.current().cred, uid) catch return err(.PERM);
    return count;
}

/// A write to a device's `uevent` file in `/sys` (the generated file
/// `file` of argument `arg`): the event it asks for (`add`, `change`,
/// `remove`..., with a UUID and arguments) sent as the kernel's
/// (`uevent.written`), with the device's `uevent` lines as they are now.
/// `EINVAL` for a text that asks for none; the whole count otherwise, as
/// Linux's `uevent_store`.
fn writeUevent(file: u8, arg: u8, ptr: u64, count: u64) u64 {
    const f = std.enums.fromInt(procfs.File, file) orelse return err(.INVAL);
    var path_buf: [96]u8 = undefined;
    const dev = procfs.ueventDevice(f, arg, &path_buf) orelse return err(.INVAL);
    if (count > kuevent.core.BUFFER_SIZE) return err(.INVAL);
    const text = heap.allocator.alloc(u8, @intCast(count)) catch return err(.NOMEM);
    defer heap.allocator.free(text);
    uaccess.copyFromUser(text, ptr) catch return err(.FAULT);
    const p = thread.current().process orelse return err(.INVAL);
    const lines = procfs.generateArg(f, p, arg) catch return err(.NOMEM);
    defer heap.allocator.free(lines);
    kuevent.written(text, dev.devpath, dev.subsystem, lines) catch |e| return switch (e) {
        error.Invalid => err(.INVAL),
        error.OutOfMemory, error.NoRoom => err(.NOMEM),
    };
    return count;
}

fn sysWrite(fd: u64, ptr: u64, count: u64) u64 {
    if (lacks(fd, "write")) return err(.BADF);
    {
        const of = getFile(fd) orelse return badFd(fd);
        defer putFile(of);
        switch (of.kind) {
            .console => {},
            .pty_master, .pty_slave => return ptyWrite(of, ptr, @min(count, abi.MAX_RW_COUNT)),
            .input => return if (of.writable) kevdev.write(of.input, ptr, count) else err(.BADF),
            .pipe_write, .pipe_both => return pipeWrite(of, ptr, @min(count, abi.MAX_RW_COUNT)),
            .full_device => return err(.NOSPC), // `/dev/full`: no room, ever
            .null_device, .zero_device, .random_device => {
                // Thrown away unread; only an address outside user space is refused.
                const len = @min(count, abi.MAX_RW_COUNT);
                return if (user_range.valid(ptr, len)) len else err(.FAULT);
            },
            .file => {
                if (!of.writable) return err(.BADF);
                if (of.comm_target) |t| return writeComm(t.pid, t.tid, ptr, count);
                if (of.loginuid_target) |pid| return writeLoginUid(pid, of.offset, ptr, count);
                if (of.uevent_target) |t| return writeUevent(t.file, t.arg, ptr, count);
                return fileWrite(of, ptr, @min(count, abi.MAX_RW_COUNT), null);
            },
            .eventfd => return eventFdWrite(of, ptr, count),
            .socket => return socketSend(of, ptr, count, 0),
            .pipe_read, .directory, .epoll, .path, .sync_file, .syncobj => return err(.BADF),
            .inotify => return err(.INVAL),
            .signalfd, .pidfd, .timerfd => return err(.INVAL),
            .drm => return err(.INVAL), // it has no `write`, as Linux's
            .pcidev, .served => return err(.INVAL),
        }
    }
    return consoleWrite(ptr, count);
}

/// `write` to the console. (Its buffer is not in `sysWrite`'s frame,
/// which is under every other kind of write, a file's on a disk too.)
fn consoleWrite(ptr: u64, count: u64) u64 {
    const len = @min(count, abi.MAX_RW_COUNT);
    if (!user_range.valid(ptr, len)) return err(.FAULT);
    var chunk: [CHUNK]u8 = undefined;
    var done: u64 = 0;
    while (done < len) {
        const part = chunk[0..@intCast(@min(CHUNK, len - done))];
        uaccess.copyFromUser(part, ptr + done) catch break;
        root.print("{s}", .{part});
        done += part.len;
    }
    if (done == 0 and len != 0) return err(.FAULT);
    return done;
}

/// `readv`: `read` into up to 1024 buffers, one after the other; a
/// buffer that is not filled ends it, as it would end a single `read`.
/// `EINVAL` for too many buffers or lengths that do not add up, `EFAULT`
/// for a vector that cannot be read, and the errors of `read` if nothing
/// was read before they happened.
fn sysReadv(fd: u64, iov: u64, count: u64) u64 {
    if (lacks(fd, "read")) return err(.BADF);
    if (count > abi.IOV_MAX) return err(.INVAL);
    if (!isOpen(fd)) return err(.BADF);
    var total: u64 = 0;
    for (0..count) |i| {
        const v = readIoVec(iov, i) orelse return err(.FAULT);
        total = std.math.add(u64, total, v.len) catch return err(.INVAL);
        if (total > abi.MAX_RW_COUNT) return err(.INVAL);
    }
    var done: u64 = 0;
    for (0..count) |i| {
        const v = readIoVec(iov, i) orelse break;
        if (v.len == 0) continue;
        const n = sysRead(fd, v.base, v.len);
        if (abi.isError(n)) return if (done == 0) n else done;
        done += n;
        if (n < v.len) break;
    }
    return done;
}

/// `writev`: `write` from the `count` buffers described by the `iovec`
/// array at the user address `iov`, in order. Returns the total written,
/// short if a buffer cannot be read; `EINVAL` for more than `IOV_MAX`
/// buffers or lengths that add up past what one call may transfer;
/// `EFAULT` if the array, or the first buffer with anything in it, cannot
/// be read; `EBADF` as for `write`.
fn sysWritev(fd: u64, iov: u64, count: u64) u64 {
    if (lacks(fd, "write")) return err(.BADF);
    {
        const of = getFile(fd) orelse return badFd(fd);
        defer putFile(of);
        if ((of.kind == .file and !of.writable) or of.kind == .pipe_read or of.kind == .directory) return err(.BADF);
    }
    if (count > abi.IOV_MAX) return err(.INVAL);
    var total: u64 = 0;
    // First pass: the lengths, before anything is written.
    for (0..count) |i| {
        const v = readIoVec(iov, i) orelse return err(.FAULT);
        total = std.math.add(u64, total, v.len) catch return err(.INVAL);
        if (total > abi.MAX_RW_COUNT) return err(.INVAL);
    }
    var done: u64 = 0;
    for (0..count) |i| {
        const v = readIoVec(iov, i) orelse break;
        if (v.len == 0) continue;
        // Cut at the size limit as one write would be, without the signal.
        if (done != 0 and atSizeLimit(fd, null)) break;
        const n = sysWrite(fd, v.base, v.len);
        if (abi.isError(n)) return if (done == 0) n else done;
        done += n;
        if (n < v.len) break; // a short write ends the call
    }
    return done;
}

/// The caller's descriptors as the DRM device's PRIME calls need them.
const drm_descriptors: kdrm.Descriptors = .{ .dmabuf = drmDmabufOf, .install = drmInstallDmabuf, .sync = sync_descriptors, .syncobj = syncobj_descriptors };

/// The caller's descriptors as DRM's sync objects need them.
const syncobj_descriptors: kdrm.syncobj.Descriptors = .{ .object = syncobjOf, .install = installSyncobj, .eventfd = eventfdOf, .sync = sync_descriptors };

/// The sync object descriptor `fd` is, held; null for no descriptor or
/// one of anything else.
fn syncobjOf(fd: i32) ?*kdrm.syncobj.Syncobj {
    if (fd < 0) return null;
    const of = getFile(@intCast(fd)) orelse return null;
    defer putFile(of);
    if (of.kind != .syncobj) return null;
    kdrm.syncobj.retain(of.syncobj);
    return of.syncobj;
}

/// A new descriptor of the sync object `o`, taking its hold: closed by
/// `execve`, as Linux's `drm_syncobj_get_fd` makes each.
fn installSyncobj(o: *kdrm.syncobj.Syncobj) kdrm.syncobj.Descriptors.Installed {
    const p = thread.current().process orelse {
        kdrm.syncobj.release(o);
        return .{ .err = .BADF };
    };
    const of = heap.allocator.create(OpenFile) catch {
        kdrm.syncobj.release(o);
        return .{ .err = .NOMEM };
    };
    of.* = .{ .kind = .syncobj, .syncobj = o };
    const fd = installFileFlags(p, of, 0, true) orelse {
        open_file.destroy(of);
        return .{ .err = .MFILE };
    };
    return .{ .fd = @intCast(fd) };
}

/// The eventfd descriptor `fd` is, held (Linux's `eventfd_ctx_fdget`:
/// `EBADF` for no descriptor, `EINVAL` for one of anything else).
fn eventfdOf(fd: i32) kdrm.syncobj.Descriptors.GotEventfd {
    if (fd < 0) return .{ .err = .BADF };
    const of = getFile(@intCast(fd)) orelse return .{ .err = .BADF };
    if (of.kind != .eventfd) {
        putFile(of);
        return .{ .err = .INVAL };
    }
    // Held as the open file, not as a call on it: it may wait long.
    open_file.retain(of);
    putFile(of);
    return .{ .ok = .{ .ctx = of, .signal = signalEventfd, .release = releaseEventfd } };
}

fn signalEventfd(ctx: *anyopaque) void {
    const of: *OpenFile = @ptrCast(@alignCast(ctx));
    _ = kepoll.eventWrite(of.eventfd, 1, true);
}

fn releaseEventfd(ctx: *anyopaque) void {
    open_file.unref(@ptrCast(@alignCast(ctx)));
}

/// The memory of the `dma-buf` descriptor `fd` is, or the buffer in a
/// device's memory it is of, held (`EBADF` for no descriptor, `EINVAL`
/// for one of anything else).
fn drmDmabufOf(fd: i32) kdrm.Descriptors.Dmabuf {
    if (fd < 0) return .{ .err = .BADF };
    const of = getFile(@intCast(fd)) orelse return .{ .err = .BADF };
    defer putFile(of);
    if (of.kind != .file) return .{ .err = .INVAL };
    if (kdrm.bar_mem.ofDmabuf(&of.node)) |m| {
        kdrm.bar_mem.retain(m);
        return .{ .bar = m };
    }
    const o = memfd.fromNode(&of.node) orelse return .{ .err = .INVAL };
    if (!@atomicLoad(bool, &o.dmabuf, .acquire)) return .{ .err = .INVAL };
    memfd.retain(o);
    return .{ .mem = o };
}

/// A new descriptor of the `dma-buf` that is `node`, taking its hold: a
/// file of the memory, as a `memfd`'s is, or of the buffer in a device's
/// memory, so it maps, seeks to its size and is passed as any descriptor
/// is.
fn drmInstallDmabuf(node: vfs.Node, writable: bool, cloexec: bool) kdrm.Descriptors.Installed {
    const p = thread.current().process orelse {
        vfs.release(&node);
        return .{ .err = .BADF };
    };
    const of = heap.allocator.create(OpenFile) catch {
        vfs.release(&node);
        return .{ .err = .NOMEM };
    };
    of.* = .{ .kind = .file, .node = node, .readable = true, .writable = writable };
    const fd = installFileFlags(p, of, 0, cloexec) orelse {
        open_file.destroy(of);
        return .{ .err = .MFILE };
    };
    return .{ .fd = @intCast(fd) };
}

/// The caller's descriptors as sync files' calls and the GPU's fences
/// need them.
const sync_descriptors: ksync_file.Descriptors = .{ .fences = syncFencesOf, .install = installSyncFile };

/// The fences of the sync file `fd` is, each held (`ENOENT` for no
/// descriptor or one of anything else).
fn syncFencesOf(fd: i32) ksync_file.Descriptors.Got {
    if (fd < 0) return .{ .err = .NOENT };
    const of = getFile(@intCast(fd)) orelse return .{ .err = .NOENT };
    defer putFile(of);
    if (of.kind != .sync_file) return .{ .err = .NOENT };
    return .{ .list = ksync_file.fencesOf(of.sync_file) catch return .{ .err = .NOMEM } };
}

/// A new descriptor of the sync file `s`, closed by `execve`, as Linux
/// makes each (read only, as an anonymous file of no `read`).
fn installSyncFile(s: *ksync_file.SyncFile) ksync_file.Descriptors.Installed {
    const p = thread.current().process orelse {
        ksync_file.destroy(s);
        return .{ .err = .BADF };
    };
    const of = heap.allocator.create(OpenFile) catch {
        ksync_file.destroy(s);
        return .{ .err = .NOMEM };
    };
    of.* = .{ .kind = .sync_file, .sync_file = s, .readable = true };
    const fd = installFileFlags(p, of, 0, true) orelse {
        open_file.destroy(of);
        return .{ .err = .MFILE };
    };
    return .{ .fd = @intCast(fd) };
}

/// `ioctl` on a `dma-buf`: `DMA_BUF_IOCTL_SYNC` (`dma_buf_ioctl`), whose
/// flags are checked as Linux checks them (`EINVAL` for one unknown, or
/// for neither reading nor writing named); `ENOTTY` for anything else.
fn dmabufIoctl(request: u64, arg: u64) u64 {
    const SYNC: u32 = 0x4008_6200; // _IOW('b', 0, struct dma_buf_sync)
    const READ: u64 = 1;
    const WRITE: u64 = 2;
    const END: u64 = 4;
    if (@as(u32, @truncate(request)) != SYNC) return err(.NOTTY);
    var flags: u64 = 0;
    uaccess.copyFromUser(std.mem.asBytes(&flags), arg) catch return err(.FAULT);
    if (flags & ~(READ | WRITE | END) != 0) return err(.INVAL);
    if (flags & (READ | WRITE) == 0) return err(.INVAL);
    return 0;
}

/// Entry `index` of the `iovec` array at the user address `iov`, or null
/// if it cannot be read.
fn readIoVec(iov: u64, index: usize) ?abi.IoVec {
    var v: abi.IoVec = undefined;
    const at = std.math.add(u64, iov, index * @sizeOf(abi.IoVec)) catch return null;
    uaccess.copyFromUser(std.mem.asBytes(&v), at) catch return null;
    return v;
}

/// `ioctl`: on any descriptor `FIONBIO`, `FIOCLEX` and `FIONCLEX`; the
/// terminal's requests on the console (attributes, window
/// size, the foreground group, what is typed), `FIONREAD` on a socket or a pipe,
/// the interface requests of `netlink.zig` on any socket, and a block
/// device's size. Anything else on an open descriptor is `ENOTTY` ("not a
/// terminal", which is how a C library asks whether to buffer its output
/// by line); a descriptor that is not open is `EBADF`.
fn sysIoctl(fd: u64, request: u64, arg: u64) u64 {
    if (lacks(fd, "ioctl")) return err(.NOTTY); // as for what is no terminal: programs go on without
    const of = getFile(fd) orelse return badFd(fd);
    // What every descriptor takes before its kind's own requests
    // (Linux's `do_vfs_ioctl`): close-on-exec set and cleared, and
    // `O_NONBLOCK` set or cleared from an `int` (Rust's standard library
    // sets it so).
    switch (@as(u32, @truncate(request))) {
        abi.TIOC.FIOCLEX, abi.TIOC.FIONCLEX => {
            putFile(of);
            return setCloexec(fd, @as(u32, @truncate(request)) == abi.TIOC.FIOCLEX);
        },
        abi.TIOC.FIONBIO => {
            defer putFile(of);
            var on: i32 = 0;
            uaccess.copyFromUser(std.mem.asBytes(&on), arg) catch return err(.FAULT);
            open_file.setNonblocking(of, on != 0);
            return 0;
        },
        else => {},
    }
    const kind = of.kind;
    // A socket has one: how much there is to read (glibc's resolver asks
    // before it reads an answer).
    const pending: usize = if (kind == .socket and request == abi.TIOC.FIONREAD) ksocket.pending(of.socket) else 0;
    // A pipe or FIFO too, at either end (`pipe_ioctl`): swaybar asks how
    // much its status command has written before it reads.
    const in_pipe: usize = if ((kind == .pipe_read or kind == .pipe_write or kind == .pipe_both) and request == abi.TIOC.FIONREAD) kpipe.available(of.pipe) else 0;
    // A block device says how large it is: its bytes (`BLKGETSIZE64`),
    // its blocks of 512 bytes (`BLKGETSIZE`), its block (`BLKSSZGET`).
    const disk: ?*const blk_device.Device = if (kind == .file) devnode.of(&of.node) else null;
    if (kind == .pty_master or kind == .pty_slave) {
        defer putFile(of);
        return ptyIoctl(of, request, arg);
    }
    if (kind == .input) {
        defer putFile(of);
        // `EVIOCREVOKE` takes back the open file, as on Linux by any
        // holder of it: `EINVAL` for an argument that is not 0.
        if (kevdev.isRevoke(request)) {
            if (arg != 0) return err(.INVAL);
            _ = krevoke.revoke(of, sourceOf(of));
            return 0;
        }
        return kevdev.ioctl(of.input, request, arg);
    }
    if (kind == .drm) {
        defer putFile(of);
        return kdrm.ioctl(of.drm, request, arg, drm_descriptors);
    }
    // A `dma-buf` (a DRM buffer's memory, `drm.zig`, or a buffer in a
    // device's memory, `drm/bar_mem.zig`): its one request,
    // `DMA_BUF_IOCTL_SYNC`, which has nothing to do here, the CPU being
    // the only one to touch the memory, or reaching a device's through a
    // write-combining mapping.
    const dmabuf = kind == .file and (kdrm.bar_mem.ofDmabuf(&of.node) != null or if (memfd.fromNode(&of.node)) |o| @atomicLoad(bool, &o.dmabuf, .acquire) else false);
    if (kind == .pcidev) {
        defer putFile(of);
        return kpcidev.ioctl(of.pcidev, request, arg);
    }
    if (kind == .served) {
        defer putFile(of);
        return kpcnode.ioctl(of.served, request, arg);
    }
    if (kind == .sync_file) {
        defer putFile(of);
        return ksync_file.ioctl(of.sync_file, request, arg, sync_descriptors);
    }
    putFile(of);
    if (dmabuf) return dmabufIoctl(request, arg);
    if (disk) |d| switch (request) {
        0x8008_1272 => return if (toUser(arg, devnode.bytes(d))) 0 else err(.FAULT),
        0x1260 => return if (toUser(arg, @as(u64, devnode.bytes(d) / 512))) 0 else err(.FAULT),
        0x1268 => return if (toUser(arg, @as(u32, d.block_size))) 0 else err(.FAULT),
        // `BLKROGET`: 1 for a device that cannot be written (the seed,
        // the boot files), else 0.
        0x125e => return if (toUser(arg, @as(i32, @intFromBool(d.ops.write == null)))) 0 else err(.FAULT),
        // `BLKFLSBUF`: the seed's memory given back (`block/seed.zig`), by
        // `CAP_SYS_ADMIN` only, as on Linux; nothing is cached
        // for another device.
        0x1261 => return if (seedMayNotFree()) |e| e else blk: {
            _ = seed_dev.giveBack(d);
            break :blk 0;
        },
        else => return err(.NOTTY),
    };
    if ((kind == .pipe_read or kind == .pipe_write or kind == .pipe_both) and request == abi.TIOC.FIONREAD) {
        return if (toUser(arg, @as(i32, @intCast(in_pipe)))) 0 else err(.FAULT);
    }
    if (kind == .socket and request == abi.TIOC.FIONREAD) {
        return if (toUser(arg, @as(i32, @intCast(@min(pending, std.math.maxInt(i32)))))) 0 else err(.FAULT);
    }
    // The interfaces' questions, on any socket (`netlink.zig`): what
    // `if_nametoindex` and `if_indextoname` ask, and .NET with them.
    if (kind == .socket and request == knetlink.SIOCSIFFLAGS) {
        var r: [knetlink.IFREQ]u8 = undefined;
        uaccess.copyFromUser(&r, arg) catch return err(.FAULT);
        const e = knetlink.setInterfaceFlags(&r, netAdmin());
        return if (e != 0) err(@fromBackingInt(@intCast(e))) else 0;
    }
    if (kind == .socket and knetlink.isInterfaceIoctl(request)) {
        var r: [knetlink.IFREQ]u8 = undefined;
        uaccess.copyFromUser(&r, arg) catch return err(.FAULT);
        const e = knetlink.interfaceIoctl(request, &r);
        if (e != 0) return err(@fromBackingInt(@intCast(e)));
        uaccess.copyToUser(arg, &r) catch return err(.FAULT);
        return 0;
    }
    // Otherwise only the terminal has requests; for everything else this
    // is how a C library finds out that its output is not a terminal.
    if (kind != .console) return err(.NOTTY);
    switch (request) {
        abi.TIOC.TCGETS => return if (toUser(arg, tty.getAttributes())) 0 else err(.FAULT),
        abi.TIOC.TCSETS, abi.TIOC.TCSETSW, abi.TIOC.TCSETSF => {
            const t = fromUser(abi.Termios, arg) orelse return err(.FAULT);
            // TCSETSW waits for output to be sent; output is sent at once.
            tty.setAttributes(t, request == abi.TIOC.TCSETSF);
            return 0;
        },
        abi.TIOC.TIOCGWINSZ => return if (toUser(arg, tty.windowSize())) 0 else err(.FAULT),
        abi.TIOC.TIOCSWINSZ => {
            const size = fromUser(abi.WinSize, arg) orelse return err(.FAULT);
            if (tty.setWindowSize(size)) {
                // A new size: the foreground group hears of it (SIGWINCH).
                const fg = proc.foregroundGroup();
                const g = if (fg != 0) fg else proc.groupOf(0, .group) orelse thread.current().process.?.pid;
                _ = proc.signalGroup(g, signal.SIG.WINCH);
            }
            return 0;
        },
        abi.TIOC.FIONREAD => return if (toUser(arg, @as(i32, @intCast(tty.available())))) 0 else err(.FAULT),
        abi.TIOC.TCFLSH => {
            // 0 and 2 flush what was typed; 1, output, has nothing waiting.
            if (arg > 2) return err(.INVAL);
            if (arg != 1) tty.flushInput();
            return 0;
        },
        // The foreground process group: the one Ctrl+C goes to. Until a
        // shell sets one, the caller's own group stands in.
        abi.TIOC.TIOCGPGRP => {
            const fg = proc.foregroundGroup();
            const p = thread.current().process.?;
            const g = if (fg != 0) fg else proc.groupOf(0, .group) orelse p.pid;
            return if (toUser(arg, @as(i32, @intCast(g)))) 0 else err(.FAULT);
        },
        abi.TIOC.TIOCSPGRP => {
            const g = fromUser(i32, arg) orelse return err(.FAULT);
            if (g <= 0) return err(.INVAL);
            // From the background: SIGTTOU to the caller's group, which
            // stops it, unless it blocks or ignores that (as shells do).
            if (backgroundStops(signal.SIG.TTOU)) |e| return e;
            return switch (proc.setForegroundGroup(@intCast(g))) {
                .ok => 0,
                .no_such => err(.PERM),
            };
        },
        else => return err(.INVAL),
    }
}

/// Whether a terminal opened for reading (`readable`), or not, may become
/// the caller's controlling terminal by `TIOCSCTTY`: only one open for
/// reading, or by a thread with `CAP_SYS_ADMIN` (Linux's `tiocsctty`).
/// Opening one makes it the controlling terminal only if it is open for
/// reading, whatever the capabilities (`tty_open_proc_set_tty`).
fn cttyReadable(readable: bool) bool {
    return readable or kcred.capable(&thread.current().cred, .sys_admin);
}

/// `ioctl` on either end of a pseudo-terminal: the terminal's requests
/// (settings, window size, foreground group, session, what waits), and
/// the master's own (`TIOCGPTN`, `TIOCSPTLCK`, `TIOCGPTLCK`,
/// `TIOCGPTPEER`). The job-control requests on the slave need it to be
/// the caller's controlling terminal, as on Linux (`ENOTTY` otherwise).
fn ptyIoctl(of: *OpenFile, request: u64, arg: u64) u64 {
    const t = of.pty;
    const master = of.kind == .pty_master;
    switch (request) {
        abi.TIOC.TCGETS => return if (toUser(arg, kpty.getAttributes(t))) 0 else err(.FAULT),
        abi.TIOC.TCSETS, abi.TIOC.TCSETSW, abi.TIOC.TCSETSF => {
            const term = fromUser(abi.Termios, arg) orelse return err(.FAULT);
            kpty.setAttributes(t, term, request == abi.TIOC.TCSETSF);
            return 0;
        },
        abi.TIOC.TIOCGWINSZ => return if (toUser(arg, kpty.windowSize(t))) 0 else err(.FAULT),
        abi.TIOC.TIOCSWINSZ => {
            const size = fromUser(abi.WinSize, arg) orelse return err(.FAULT);
            kpty.setWindowSize(t, size);
            return 0;
        },
        abi.TIOC.FIONREAD => return if (toUser(arg, @as(i32, @intCast(kpty.available(t, master))))) 0 else err(.FAULT),
        abi.TIOC.TIOCOUTQ => return if (toUser(arg, @as(i32, @intCast(kpty.available(t, !master))))) 0 else err(.FAULT),
        abi.TIOC.TCFLSH => {
            if (arg > 2) return err(.INVAL);
            // Seen from the master, its input is the slave's output.
            kpty.flush(t, if (master and arg != 2) 1 - arg else arg);
            return 0;
        },
        // `tcdrain` and `tcsendbreak`, and `tcflow`: output is never held.
        abi.TIOC.TCSBRK, abi.TIOC.TCXONC => return 0,
        abi.TIOC.TIOCGPGRP => {
            if (!master and !proc.isControllingPty(t)) return err(.NOTTY);
            return if (toUser(arg, @as(i32, @intCast(proc.ptyGroups(t).foreground)))) 0 else err(.FAULT);
        },
        abi.TIOC.TIOCGSID => {
            if (!master and !proc.isControllingPty(t)) return err(.NOTTY);
            const sid = proc.ptyGroups(t).session;
            if (sid == 0) return err(.NOTTY);
            return if (toUser(arg, @as(i32, @intCast(sid)))) 0 else err(.FAULT);
        },
        abi.TIOC.TIOCSPGRP => {
            const g = fromUser(i32, arg) orelse return err(.FAULT);
            if (g < 0) return err(.INVAL);
            if (proc.isControllingPty(t) and proc.inBackgroundOn(t)) if (backgroundStopsOn(signal.SIG.TTOU)) |e| return e;
            return switch (proc.setPtyForeground(t, @intCast(g))) {
                .ok => 0,
                .not_controlling => err(.NOTTY),
                .no_such => err(.PERM),
            };
        },
        abi.TIOC.TIOCSCTTY => {
            if (master) return err(.PERM); // (Linux takes the slave of a master; nothing asks it so)
            // Another session's only with 1 and `CAP_SYS_ADMIN`, as Linux.
            const steal = arg == 1 and kcred.capable(&thread.current().cred, .sys_admin);
            proc.acquirePty(t, steal, cttyReadable(of.readable)) catch return err(.PERM);
            return 0;
        },
        abi.TIOC.TIOCNOTTY => {
            proc.releasePty(t) catch return err(.NOTTY);
            return 0;
        },
        abi.TIOC.TIOCGPTN => {
            if (!master) return err(.NOTTY);
            return if (toUser(arg, @as(u32, t.index))) 0 else err(.FAULT);
        },
        abi.TIOC.TIOCSPTLCK => {
            if (!master) return err(.NOTTY);
            const lock = fromUser(i32, arg) orelse return err(.FAULT);
            kpty.setLocked(t, lock != 0);
            return 0;
        },
        abi.TIOC.TIOCGPTLCK => {
            if (!master) return err(.NOTTY);
            return if (toUser(arg, @as(i32, @intFromBool(kpty.isLocked(t))))) 0 else err(.FAULT);
        },
        abi.TIOC.TIOCGPTPEER => return if (master) openPeer(t, arg) else err(.NOTTY),
        else => return err(.NOTTY),
    }
}

/// `TIOCGPTPEER`: open the slave of the master's pseudo-terminal, with the
/// flags `O_RDWR`, `O_NOCTTY`, `O_NONBLOCK` and `O_CLOEXEC` in `flags`,
/// as a new descriptor; no path is looked up, so a view that hides
/// `/dev/pts` does not stop it (why Linux has it).
fn openPeer(t: *kpty.Pty, flags: u64) u64 {
    const allowed: u64 = abi.O.ACCMODE | abi.O.NOCTTY | abi.O.NONBLOCK | abi.O.CLOEXEC;
    if (flags & ~allowed != 0) return err(.INVAL);
    const p = thread.current().process orelse return err(.BADF);
    kpty.retain(t);
    _ = kpty.addSlave(t) catch |e| {
        kpty.unrefOpen(t);
        return switch (e) {
            error.NotFound => err(.IO),
            error.Locked => err(.IO),
        };
    };
    if (flags & abi.O.NOCTTY == 0) proc.acquirePty(t, false, flags & abi.O.ACCMODE != abi.O.WRONLY) catch {};
    var opened: OpenFile = .{ .kind = .pty_slave, .pty = t, .writable = true };
    return installOpened(p, "", flags, &opened);
}
/// A process in the background that uses the terminal as only the
/// foreground may: `sig` (`SIGTTIN` for a read, `SIGTTOU`) goes to its
/// process group, which stops, and the call returns `EINTR`, to be made
/// again once it is continued. If the caller blocks or ignores `sig`,
/// nothing is sent: the call fails with `EIO` for a read and goes ahead
/// otherwise, as on Linux; in an orphaned group it fails with `EIO`.
/// Null: go ahead.
fn backgroundStops(sig: u32) ?u64 {
    if (!proc.inBackground()) return null;
    if (!signal.wouldTake(sig)) return if (sig == signal.SIG.TTIN) err(.IO) else null;
    if (proc.ownGroupOrphaned()) return err(.IO); // nobody to continue it
    const g = proc.groupOf(0, .group) orelse return null;
    _ = proc.signalGroup(g, sig);
    return err(.INTR);
}

/// `read` from the terminal: a line, or each key without line editing.
fn consoleRead(of: *OpenFile, ptr: u64, len: u64) u64 {
    if (!user_range.valid(ptr, len)) return err(.FAULT);
    if (backgroundStops(signal.SIG.TTIN)) |e| return e;
    var chunk: [CHUNK]u8 = undefined;
    const want: usize = @intCast(@min(CHUNK, len));
    switch (tty.read(chunk[0..want], nonblocking(of))) {
        .bytes => |n| {
            uaccess.copyToUser(ptr, chunk[0..n]) catch return err(.FAULT);
            return n;
        },
        .again => return err(.AGAIN),
        .killed => return err(.INTR),
    }
}

/// A pseudo-terminal's end as the `pty.zig` calls take it.
fn ptyEnd(of: *OpenFile) struct { t: *kpty.Pty, master: bool } {
    return .{ .t = of.pty, .master = of.kind == .pty_master };
}

/// `read` from either end of a pseudo-terminal: the slave reads what was
/// typed (a line at most, or each key without line editing), the master
/// what the slave wrote. A process in the background on its controlling
/// pseudo-terminal that reads the slave gets `SIGTTIN`, as on the console.
fn ptyRead(of: *OpenFile, ptr: u64, len: u64) u64 {
    if (!user_range.valid(ptr, len)) return err(.FAULT);
    const end = ptyEnd(of);
    if (!end.master and proc.inBackgroundOn(end.t)) if (backgroundStopsOn(signal.SIG.TTIN)) |e| return e;
    var chunk: [CHUNK]u8 = undefined;
    var done: u64 = 0;
    while (done < len) {
        const want: usize = @intCast(@min(CHUNK, len - done));
        // Only the first part waits; the slave gives one line a read.
        const nonblock = done != 0 or nonblocking(of);
        const r = if (end.master) kpty.readMaster(end.t, chunk[0..want], nonblock) else kpty.readSlave(end.t, chunk[0..want], nonblock);
        switch (r) {
            .bytes => |n| {
                uaccess.copyToUser(ptr + done, chunk[0..n]) catch return if (done != 0) done else err(.FAULT);
                done += n;
                if (n < want or !end.master) break;
            },
            .again => return if (done != 0) done else err(.AGAIN),
            .killed => return if (done != 0) done else err(.INTR),
            .hung_up => return if (done != 0) done else err(.IO),
        }
    }
    return done;
}

/// `write` to either end of a pseudo-terminal: the master types on the
/// slave, the slave writes for the master to read. `EIO` once the other
/// end is gone.
fn ptyWrite(of: *OpenFile, ptr: u64, len: u64) u64 {
    if (!user_range.valid(ptr, len)) return err(.FAULT);
    var chunk: [CHUNK]u8 = undefined;
    var done: u64 = 0;
    while (done < len) {
        const part = chunk[0..@intCast(@min(CHUNK, len - done))];
        uaccess.copyFromUser(part, ptr + done) catch return if (done != 0) done else err(.FAULT);
        const n = ptyWriteKernel(of, part);
        if (abi.isError(n)) return if (done != 0) done else n;
        done += n;
        if (n < part.len) break;
    }
    return done;
}

/// `data`, the kernel's, written to an end of a pseudo-terminal.
fn ptyWriteKernel(of: *OpenFile, data: []const u8) u64 {
    const end = ptyEnd(of);
    const r = if (end.master) kpty.writeMaster(end.t, data, nonblocking(of)) else kpty.writeSlave(end.t, data, nonblocking(of));
    return switch (r) {
        .bytes => |n| n,
        .again => err(.AGAIN),
        .killed => err(.INTR),
        .hung_up => err(.IO),
    };
}

/// `backgroundStops` for a caller already known to be in the background
/// on its controlling pseudo-terminal.
fn backgroundStopsOn(sig: u32) ?u64 {
    if (!signal.wouldTake(sig)) return if (sig == signal.SIG.TTIN) err(.IO) else null;
    if (proc.ownGroupOrphaned()) return err(.IO);
    const g = proc.groupOf(0, .group) orelse return null;
    _ = proc.signalGroup(g, sig);
    return err(.INTR);
}
/// `prctl`: `PR_SET_NAME` and `PR_GET_NAME`, the calling thread's name
/// (at most 15 bytes; what `pthread_setname_np` and `pthread_getname_np`
/// use for the caller); `PR_GET_DUMPABLE` and `PR_SET_DUMPABLE`, whether
/// the process is dumpable (`Process.dumpable`); and the calling
/// thread's capabilities (`cred.zig`, Linux's `cap_task_prctl`): the
/// bounding set (`PR_CAPBSET_READ`, `PR_CAPBSET_DROP`), the secure bits
/// (`PR_GET_SECUREBITS`, `PR_SET_SECUREBITS`, `PR_GET_KEEPCAPS`,
/// `PR_SET_KEEPCAPS`), the ambient set (`PR_CAP_AMBIENT`) and
/// `PR_SET_NO_NEW_PRIVS` with `PR_GET_NO_NEW_PRIVS`; `PR_SET_PDEATHSIG`
/// and `PR_GET_PDEATHSIG`; `PR_SET_CHILD_SUBREAPER` and `PR_GET_CHILD_SUBREAPER`. Other
/// options are not offered (`EINVAL`): runtimes try a few (naming their
/// mappings, for one) and go on.
fn sysPrctl(option: u64, arg: u64, arg3: u64, arg4: u64, arg5: u64) u64 {
    const PR = abi.PR;
    const me = thread.current();
    const p = me.process orelse return err(.INVAL);
    switch (option) {
        PR.SET_NAME => {
            var buf: [16]u8 = @splat(0);
            // Up to 16 bytes, a NUL among them or not: the name is the first 15.
            var n: usize = 0;
            while (n < 16) : (n += 1) {
                const c = fromUser(u8, arg + n) orelse return err(.FAULT);
                if (c == 0) break;
                buf[n] = c;
            }
            _ = proc.setThreadName(p, me.id, buf[0..@min(n, 15)]);
            return 0;
        },
        PR.GET_NAME => {
            var buf: [16]u8 = undefined;
            const own = proc.threadName(p, me.id, &buf) orelse "";
            var out: [16]u8 = @splat(0);
            const name = if (own.len != 0) own else procfs.commOf(p);
            @memcpy(out[0..name.len], name);
            uaccess.copyToUser(arg, &out) catch return err(.FAULT);
            return 0;
        },
        // Whether the process is dumpable (`Process.dumpable`): 0 or 1 may
        // be set, as on Linux (2, "only by user 0", is not settable).
        PR.GET_DUMPABLE => return p.dumpable.load(.acquire),
        PR.SET_DUMPABLE => {
            if (arg > 1) return err(.INVAL);
            p.dumpable.store(@intCast(arg), .release);
            return 0;
        },
        // The calling thread's timer slack: how much later than asked its
        // sleeps and waits with a timeout may end (`timer.userDeadline`),
        // in nanoseconds; 0 sets the default again, 50 µs, as Linux's.
        PR.SET_TIMERSLACK => {
            @atomicStore(u64, &me.timer_slack_ns, if (arg == 0) timer.DEFAULT_SLACK_NS else arg, .monotonic);
            return 0;
        },
        PR.GET_TIMERSLACK => return @atomicLoad(u64, &me.timer_slack_ns, .monotonic),
        // The signal the process gets when its parent ends
        // (`proc.reparentChildren`); udev's workers and pagers ask for one.
        PR.SET_PDEATHSIG => {
            if (arg > abi.NSIG) return err(.INVAL);
            proc.setPdeathSignal(p, @intCast(arg));
            return 0;
        },
        PR.GET_PDEATHSIG => return if (toUser(arg, @as(i32, proc.pdeathSignal(p)))) 0 else err(.FAULT),
        // Whether it adopts what its descendants leave when they end
        // (`proc.reparentChildren`).
        PR.SET_CHILD_SUBREAPER => {
            proc.setChildSubreaper(p, arg != 0);
            return 0;
        },
        PR.GET_CHILD_SUBREAPER => return if (toUser(arg, @as(i32, @intFromBool(proc.isChildSubreaper(p))))) 0 else err(.FAULT),
        PR.CAPBSET_READ => {
            if (!kcred.validCap(arg)) return err(.INVAL);
            return (me.cred.bounding >> @intCast(arg)) & 1;
        },
        PR.CAPBSET_DROP => return newOwnCred(kcred.dropBound(&me.cred, arg)),
        PR.GET_SECUREBITS => return me.cred.securebits,
        PR.SET_SECUREBITS => return newOwnCred(kcred.setSecurebits(&me.cred, arg)),
        PR.GET_KEEPCAPS => return @intFromBool(me.cred.securebits & kcred.SECURE.KEEP_CAPS != 0),
        PR.SET_KEEPCAPS => return newOwnCred(kcred.setKeepcaps(&me.cred, arg)),
        PR.CAP_AMBIENT => {
            const r = kcred.changeAmbient(&me.cred, arg, arg3, arg4 | arg5) catch |e| return credErr(e);
            return switch (r) {
                .is_set => |set| @intFromBool(set),
                .cred => |c| newOwnCred(c),
            };
        },
        // Once set, never cleared: `execve`, `fork` and `clone` keep it.
        PR.SET_NO_NEW_PRIVS => {
            if (arg != 1 or arg3 | arg4 | arg5 != 0) return err(.INVAL);
            var c = me.cred;
            c.no_new_privs = true;
            return newOwnCred(c);
        },
        PR.GET_NO_NEW_PRIVS => {
            if (arg | arg3 | arg4 | arg5 != 0) return err(.INVAL);
            return @intFromBool(me.cred.no_new_privs);
        },
        else => return err(.INVAL),
    }
}

/// A `cred.Error` as the error number Linux returns for it.
fn credErr(e: kcred.Error) u64 {
    return switch (e) {
        error.Invalid => err(.INVAL),
        error.NotPermitted => err(.PERM),
    };
}

/// Make `c` the calling thread's credentials (a change of its
/// capabilities, which leaves its IDs as they are): 0, or the error the
/// change was refused with.
fn newOwnCred(c: kcred.Error!kcred.Cred) u64 {
    const new = c catch |e| return credErr(e);
    if (std.meta.eql(new, thread.current().cred)) return 0;
    proc.changeOwnCred(new, null) catch return err(.PERM);
    return 0;
}

/// `arch_prctl`: set or read the FS or GS base of the calling thread,
/// where a program keeps its thread-local data. A base must be an address
/// in user space (`EPERM` otherwise, as on Linux): the kernel tells its own
/// GS base from a program's by exactly that (`idt.zig`). `EINVAL` for an
/// unknown code, `EFAULT` if the result cannot be stored.
fn sysArchPrctl(code: u64, addr: u64) u64 {
    switch (code) {
        abi.ARCH.SET_FS, abi.ARCH.SET_GS => {
            if (!user_range.valid(addr, 1)) return err(.PERM); // below the end of user space
            thread.setUserBase(if (code == abi.ARCH.SET_FS) .fs else .gs, addr);
            return 0;
        },
        abi.ARCH.GET_FS, abi.ARCH.GET_GS => {
            const bases = thread.userBases();
            const value = if (code == abi.ARCH.GET_FS) bases.fs else bases.gs;
            uaccess.copyToUser(addr, std.mem.asBytes(&value)) catch return err(.FAULT);
            return 0;
        },
        else => return err(.INVAL),
    }
}

/// `set_tid_address`: remember where the thread's exit is to be announced
/// and return its ID. When the thread ends, the kernel writes 0 there and
/// wakes a futex waiter on it (`process.zig`), as `pthread_join` expects.
fn sysSetTidAddress(ptr: u64) u64 {
    const me = thread.current();
    me.clear_child_tid = ptr;
    return me.id;
}

/// The open file behind descriptor `fd` of the current process, with a
/// reference taken for the caller, who gives it back with `putFile`; null
/// if `fd` is out of range, not open, or the thread has no process. The
/// reference keeps the file there while another thread closes the descriptor.
///
/// Null too for a descriptor made with `O_PATH`, which is of a name and
/// has nothing open to read, write or change through (Linux's `fdget`:
/// `EBADF`); the calls that take one all the same ask `getFileAny`.
/// And null for an open file taken back (`revoke.zig`), which `badFd`
/// tells apart (`ENODEV`); `getFileRevoked` finds that one too.
fn getFile(fd_arg: u64) ?*OpenFile {
    const fd = fdArg(fd_arg);
    const p = thread.current().process orelse return null;
    const held = p.files_lock.acquire();
    defer p.files_lock.release(held);
    if (fd >= p.files.len) return null;
    const of = p.files[nospec.index(fd, p.files.len)] orelse return null;
    if (of.path_flags != 0) return null;
    if (!enterCall(of)) return null;
    open_file.retain(of);
    return of;
}

/// The calling thread named as in a call through `of` (`revoke.enter`):
/// false, and named in none, if `of` is revoked. Under the descriptor
/// table's lock, which the revoke takes to look for the threads
/// (`revoke.endCalls`): it either is seen here or finds the thread.
fn enterCall(of: *OpenFile) bool {
    krevoke.enter(of);
    if (!open_file.isRevoked(of)) return true;
    krevoke.leave(of);
    return false;
}

/// `getFile`, of an open file taken back as well: for `poll`, `select`
/// and `epoll`, which report it hung up and in error.
fn getFileRevoked(fd_arg: u64) ?*OpenFile {
    const fd = fdArg(fd_arg);
    const p = thread.current().process orelse return null;
    const held = p.files_lock.acquire();
    defer p.files_lock.release(held);
    if (fd >= p.files.len) return null;
    const of = p.files[nospec.index(fd, p.files.len)] orelse return null;
    if (of.path_flags != 0) return null;
    open_file.retain(of);
    return of;
}

/// The error for a descriptor `getFile` (or `getFileWith`,
/// `getFileRights`) did not give: `ENODEV` if it is open on a file taken
/// back (`revoke.zig`; Linux's answer for a device that is gone), else
/// `EBADF`.
fn badFd(fd_arg: u64) u64 {
    const fd = fdArg(fd_arg);
    const p = thread.current().process orelse return err(.BADF);
    const held = p.files_lock.acquire();
    defer p.files_lock.release(held);
    if (fd >= p.files.len) return err(.BADF);
    const of = p.files[nospec.index(fd, p.files.len)] orelse return err(.BADF);
    return if (of.path_flags == 0 and open_file.isRevoked(of)) err(.NODEV) else err(.BADF);
}

/// `getFile`, of a descriptor made with `O_PATH` as well (Linux's
/// `fdget_raw`): for the calls that say what a descriptor is of, copy
/// it, or start a path at it, and open, read and change nothing through
/// it.
fn getFileAny(fd_arg: u64) ?*OpenFile {
    const fd = fdArg(fd_arg);
    const p = thread.current().process orelse return null;
    const held = p.files_lock.acquire();
    defer p.files_lock.release(held);
    if (fd >= p.files.len) return null;
    const of = p.files[nospec.index(fd, p.files.len)] orelse return null;
    open_file.retain(of);
    return of;
}

/// `getFile` of a descriptor that has the right `right` (`lacks`): null
/// also if it lacks it. The table's lock taken once for both (a `read`
/// took it twice, which its threads met at: `rightsOf`, then `getFile`).
fn getFileWith(fd_arg: u64, comptime right: []const u8) ?*OpenFile {
    const fd = fdArg(fd_arg);
    const p = thread.current().process orelse return null;
    const held = p.files_lock.acquire();
    defer p.files_lock.release(held);
    if (fd >= p.files.len) return null;
    const at = nospec.index(fd, p.files.len);
    const of = p.files[at] orelse return null;
    if (!@field(p.fd_info[at].rights, right) or of.path_flags != 0) return null;
    if (!enterCall(of)) return null;
    open_file.retain(of);
    return of;
}

/// `getFile`, and the descriptor's rights into `rights`: the table's lock
/// taken once for both (a path relative to a descriptor took it twice,
/// `getFile` and `lacks`).
fn getFileRights(fd_arg: u64, rights: *proc.Rights) ?*OpenFile {
    const fd = fdArg(fd_arg);
    const p = thread.current().process orelse return null;
    const held = p.files_lock.acquire();
    defer p.files_lock.release(held);
    if (fd >= p.files.len) return null;
    const at = nospec.index(fd, p.files.len);
    const of = p.files[at] orelse return null;
    if (!enterCall(of)) return null;
    rights.* = p.fd_info[at].rights;
    open_file.retain(of);
    return of;
}

/// Give back a reference from `getFile`; the file is freed with its last one.
/// The thread is in a call through it no more (`revoke.leave`).
fn putFile(of: *OpenFile) void {
    krevoke.leave(of);
    open_file.unref(of);
}

/// True if `fd` is an open file.
fn isOpen(fd: u64) bool {
    const of = getFile(fd) orelse return false;
    putFile(of);
    return true;
}

/// `open` and `openat`: open the file or directory at a path and return
/// the lowest free descriptor for it. Where the filesystem can be
/// written (`/tmp`), `O_CREAT` makes a file that is not there (`EEXIST`
/// with `O_EXCL` if it is), `O_TRUNC` empties one opened for writing and
/// `O_APPEND` sends every write to its end; elsewhere opening for
/// writing or creating is `EROFS`. A device's node opens the device of
/// its number (`openNode`), which may be opened for writing (a block
/// device: `EACCES`). A directory can be opened for
/// reading only (`EISDIR`), to be listed (`getdents64`) or to open what
/// is in it. `ENOTDIR` for `O_DIRECTORY` or a path ending in a slash that
/// names something else. `ENOENT`, `EMFILE`, `ENOMEM`, and what `Path.from`
/// says.
noinline fn sysOpenAt(dirfd: u64, ptr: u64, flags: u64, mode: u64) u64 {
    // (A descriptor of the name only: nothing of this is its way.)
    if (flags & abi.O.PATH != 0) return @call(.always_tail, openPathAt, .{ dirfd, ptr, flags, mode });
    // (From a directory, for reading: by its object first. Either way
    // from a frame of its own, with this one gone.)
    if (fdArg(dirfd) != CWD and flags & ~OPEN_HELD_FLAGS == 0) return @call(.always_tail, openFromDir, .{ dirfd, ptr, flags, mode });
    return @call(.always_tail, openAtByText, .{ dirfd, ptr, flags, mode });
}

/// How many `openat` calls came to the last try, with the moves of
/// directories held off (`openAtAgain`). Read by tests.
pub var locked_opens: std.atomic.Value(u64) = .init(0);

/// In the test kernel: how many of the next `openat` calls have every try
/// but the last turned back (`AGAIN`) before they are made, so that the
/// last try is seen to open what it is to (set by tests).
pub var force_locked_opens: std.atomic.Value(u32) = .init(0);

/// One of `force_locked_opens` taken, if any is left.
fn lockedOpenForced() bool {
    return takeForced(&force_locked_opens);
}

/// In the test kernel: how many of the next `open` calls with `O_CREAT`
/// (not `O_EXCL`) of a file that is there take it to be made by another
/// between their look and their making (`openCreated`'s `error.Exists`),
/// so that the open of what the other made is seen (set by tests).
pub var force_lost_creates: std.atomic.Value(u32) = .init(0);

// A path from a held directory, by its object
//
// `stat` and a plain `open` of names given from a directory's descriptor
// are answered from the directory's object and
// the cache of names, where that says all there is to say
// (`vfs.walkHeld`): the directory's path is not read, no path is made,
// and no filesystem is given one. What is found is read by its handle.
// Anything out of the ordinary (a view, a mount below the directory, a
// link or `..` in the path, a name the cache has not, a filesystem that
// does not answer by a handle, an error to tell) is left to the call's
// own way by the path's text, as if this had not been tried: nothing here
// changes anything before it is sure of its answer.
//
// It is tried by the system call, before anything else, for a call that
// names a directory (`sysOpenAt`, `sysNewfstatat`, `sysStatx`), in
// functions the others never enter: a call that names none, which most
// are and which most often gives a whole path from the root, runs what
// it ran before, and one compare of the descriptor argument. So a name
// given from the working directory is walked by the text as before.

/// The walk of the path at the user address `ptr`, given from the
/// directory `dirfd`, by the directory's object
/// (`vfs.walkHeld`): what it came to, in `walked`, and its last name
/// with the slash before it, in `name` (in a path's buffer, taken once
/// the directory is known to be one to walk from so and left in `kept`
/// for the caller to give back). False where the call is to go by the
/// path's text.
///
/// Where the mounts lie below the directory is found out here if it is
/// not known (`vfs.noteBelow`), by the directory's text, read as the
/// walk by the text reads it: once for an object, and again after a
/// mount is made or a directory moves.
noinline fn heldWalk(dirfd: u64, ptr: u64, kept: *?[]u8, walked: *vfs.Walked, name: *[]const u8) bool {
    const p = thread.current().process orelse return false;
    // The directory, held by its open file while it is walked from.
    var rights: proc.Rights = undefined;
    const of = getFileRights(fdArg(dirfd), &rights) orelse return false;
    defer putFile(of);
    if (!rights.lookup or of.kind != .directory) return false;
    const d = of.dir.?;
    const seen = vfs.dirs.seen();
    if (!vfs.belowNoted(d, seen)) {
        vfs.noteBelow(d, vfs.dirs.textOf(d), seen);
        if (!vfs.dirs.still(seen)) return false;
    }
    if (!vfs.heldClear(d, seen) or vfs.dirs.isGone(d) or vfs.dirs.isOutside(d)) {
        HeldHints.never(p, fdArg(dirfd));
        return false;
    }
    const storage = getPathBuffer() orelse return false;
    kept.* = storage;
    storage[0] = '/';
    const len = uaccess.copyStringFromUser(storage[1..abi.PATH_MAX], ptr) catch return false;
    const rel = storage[1..][0..len];
    // (A path from the root is not the directory's.)
    if (len == 0 or rel[0] == '/') return false;
    const found = vfs.walkHeld(rel, &vfs.From.of(d, 0, seen), walked);
    HeldHints.tried(p, fdArg(dirfd), found);
    if (!found) return false;
    const cut = if (std.mem.lastIndexOfScalar(u8, rel, '/')) |i| i + 1 else 0;
    name.* = storage[cut .. len + 1];
    return true;
}

/// What is remembered of the directories paths were given from, so that
/// a walk by the object is not tried where it was just found to be of no
/// use, and the call pays for one walk, not two. After a try whose names
/// the cache of names did not have, or whose path was not plain names
/// (`tried`), the next call from that directory goes by the text at
/// once, then the next two after another such try, up to 64; a try that
/// found its names ends it. A directory that is walked from by the text
/// for what lies below it or what its filesystem is (`never`) is left
/// alone for 64 calls at once. So such a directory is tried once in 65
/// calls, and a tree walked for the first time likewise.
///
/// Kept a CPU (on the line of its path buffer, `PathSlot`, which every
/// path takes anyway), a few directories each, by the process and the
/// descriptor argument, and read and written with nothing held: they are
/// hints. A
/// descriptor number that is another directory's by the next call, a
/// thread that moved to another CPU, or two that wrote one at once make
/// one wrong for 64 calls at most, which go by the text. (Not kept with
/// the thread: a field more in `Thread` moved the others, and a `stat`
/// was 20 ns slower, 2026-12-14.)
const HeldHints = struct {
    const Hint = struct {
        /// The process and the descriptor argument (`keyOf`); 0: none.
        key: u64 = 0,
        /// How many of the next calls go by the text with nothing tried.
        skip: u8 = 0,
        /// How many the last try that came to nothing made that.
        after_miss: u8 = 0,
    };

    const Set = struct {
        hints: [3]Hint = @splat(.{}),
    };

    const MOST = 64;

    fn set() *Set {
        const id: usize = if (percpu.currentIfReady()) |c| c.id else 0;
        return &path_buffers[id].held;
    }

    fn keyOf(p: *const proc.Process, dirfd: u64) u64 {
        return (@as(u64, @intFromPtr(p)) << 20) ^ (dirfd +% 1);
    }

    fn find(key: u64) ?*Hint {
        for (&set().hints) |*h| if (h.key == key) return h;
        return null;
    }

    /// The hint of `key`, made in the place of the one least in the way
    /// (one that says nothing) if there is none.
    fn of(key: u64) *Hint {
        if (find(key)) |h| return h;
        const hints = &set().hints;
        var at: *Hint = &hints[key % hints.len];
        for (hints) |*h| if (h.skip == 0 and h.after_miss == 0) {
            at = h;
            break;
        };
        at.* = .{ .key = key };
        return at;
    }

    /// Whether the next call of `p` from `dirfd` is to go by the text at
    /// once; counted, if so.
    fn skips(p: *const proc.Process, dirfd: u64) bool {
        const h = find(keyOf(p, dirfd)) orelse return false;
        if (h.skip == 0) return false;
        h.skip -%= 1;
        return true;
    }

    /// The directory `dirfd` of `p` is not one to walk from by its object.
    fn never(p: *const proc.Process, dirfd: u64) void {
        const h = of(keyOf(p, dirfd));
        h.after_miss = MOST;
        h.skip = MOST;
    }

    /// A walk by the object from `dirfd` of `p` came to nothing (`found`
    /// false), or found its names.
    fn tried(p: *const proc.Process, dirfd: u64, found: bool) void {
        if (found) {
            if (find(keyOf(p, dirfd))) |h| h.after_miss = 0;
            return;
        }
        const h = of(keyOf(p, dirfd));
        h.after_miss = if (h.after_miss == 0) 1 else @min(h.after_miss *| 2, MOST);
        h.skip = h.after_miss;
    }
};

/// Whether a path given from the directory `dirfd` may be one for
/// `heldWalk`: from a directory that the hints do not say is to be
/// walked from by the text (`HeldHints`), by a caller with no view (its thread's own or its process's),
/// with no directory being renamed or removed. Asked before anything is
/// set up for the walk, and nothing of the program's is read for it: a
/// directory that is not walked from by its object costs this and no
/// more.
fn heldMay(dirfd: u64) bool {
    const p = thread.current().process orelse return false;
    if (HeldHints.skips(p, fdArg(dirfd))) return false;
    if (proc.viewOf(p) != null) return false;
    return !vfs.dirs.isMoving();
}

/// `statPath` by the directory's object (`heldWalk`): of a file or a
/// directory, what its filesystem says by its handle (`vfs.statHeld`).
/// A name that is nothing's is answered too: `out` says so by a mode of
/// 0, which nothing has (`heldStatSaid`). False, with `out` as it was or
/// half filled in, where the call is to go by the path's text.
fn statByHeld(dirfd: u64, ptr: u64, out: *abi.Stat) bool {
    var storage: ?[]u8 = null;
    defer if (storage) |s| putPathBuffer(s);
    var walked: vfs.Walked = undefined;
    var name: []const u8 = undefined;
    if (!heldWalk(dirfd, ptr, &storage, &walked, &name)) return false;
    if (walked.kind == .none) {
        out.mode = 0;
        return heldNothing(name);
    }
    var fm: vfs.FileMeta = undefined;
    if (!vfs.statHeld(&walked, &fm)) return false;
    if (walked.kind == .file) {
        statOfMeta(fm.size, &fm.meta, out);
        return true;
    }
    // (As `directoryStat`; one its filesystem does not number is numbered
    // by its path.)
    if (fm.meta.ino == 0) return false;
    out.* = .{};
    out.nlink = 2;
    out.mode = abi.S.IFDIR;
    metaStat(out, &fm.meta);
    return true;
}

/// What `statAt` returns once `statByHeld` answered into `out`: nothing,
/// or `ENOENT` for a name that is nothing's.
fn heldStatSaid(out: *const abi.Stat) ?u64 {
    return if (out.mode == 0) err(.NOENT) else null;
}

/// `newfstatat` of a path given from the directory `dirfd`: by the
/// directory's object where that says it all (`statDirHeld`), else what
/// the call does for any path, from a frame of its own once this one is
/// gone, so that the walk by the text goes as deep as it did.
noinline fn newfstatatFromDir(dirfd: u64, path_ptr: u64, stat_ptr: u64, flags: u64) u64 {
    const said = statDirHeld(dirfd, path_ptr, flags, stat_ptr, false);
    if (said != AGAIN) return said;
    return @call(.always_tail, newfstatatByText, .{ dirfd, path_ptr, stat_ptr, flags });
}

/// `statx` of a path given from the directory `dirfd`, as
/// `newfstatatFromDir`.
noinline fn statxFromDir(dirfd: u64, path_ptr: u64, flags: u64, mask: u64, buf: u64) u64 {
    const sync_bits: u64 = 0x6000; // AT_STATX_FORCE_SYNC, AT_STATX_DONT_SYNC
    const said = statDirHeld(dirfd, path_ptr, flags & ~sync_bits, buf, true);
    if (said != AGAIN) return said;
    return @call(.always_tail, statxByText, .{ dirfd, path_ptr, flags, mask, buf });
}

/// The answer of `newfstatat` (or of `statx`, in its structure) at
/// `buf` by the directory's object (`statByHeld`), or `AGAIN` if the
/// path's text is to be walked: only with the flags that change nothing
/// of it (a link is the text's either way, and nothing is mounted by a
/// walk). (Its `Stat` is off the stack before that walk.)
noinline fn statDirHeld(dirfd: u64, path_ptr: u64, flags: u64, buf: u64, comptime statx: bool) u64 {
    if (flags & ~@as(u64, abi.AT_SYMLINK_NOFOLLOW | 0x800) != 0) return AGAIN; // 0x800: AT_NO_AUTOMOUNT
    if (!heldMay(dirfd)) return AGAIN;
    var st: abi.Stat = undefined;
    if (!statByHeld(dirfd, path_ptr, &st)) return AGAIN;
    if (heldStatSaid(&st)) |e| return e;
    if (statx) return statxToUser(buf, &st);
    return if (toUserFrom(buf, &st)) 0 else err(.FAULT);
}

/// `newfstatat` by the path's text.
noinline fn newfstatatByText(dirfd: u64, path_ptr: u64, stat_ptr: u64, flags: u64) u64 {
    var st: abi.Stat = undefined;
    if (statAt(dirfd, path_ptr, flags, &st)) |e| return e;
    return if (toUserFrom(stat_ptr, &st)) 0 else err(.FAULT);
}

/// `statx` by the path's text.
noinline fn statxByText(dirfd: u64, path_ptr: u64, flags: u64, mask: u64, buf: u64) u64 {
    _ = mask;
    const sync_bits: u64 = 0x6000; // AT_STATX_FORCE_SYNC, AT_STATX_DONT_SYNC
    var st: abi.Stat = undefined;
    if (statAt(dirfd, path_ptr, flags & ~sync_bits, &st)) |e| return e;
    return statxToUser(buf, &st);
}

/// `openat` of a path given from the directory `dirfd`, with flags that
/// only read (`OPEN_HELD_FLAGS`): by the directory's object where that
/// says it all (`openByHeld`), else as any `open`, from a frame of its
/// own once this one is gone. (Not by the object while a test has every
/// try by the text turned back.)
noinline fn openFromDir(dirfd: u64, ptr: u64, flags: u64, mode: u64) u64 {
    const opened = openDirHeld(dirfd, ptr, flags);
    if (opened != AGAIN) return opened;
    return @call(.always_tail, openAtByText, .{ dirfd, ptr, flags, mode });
}

/// For `openFromDir`: what the call returns by the directory's object,
/// or `AGAIN` if the path's text is to be walked.
noinline fn openDirHeld(dirfd: u64, ptr: u64, flags: u64) u64 {
    if (!heldMay(dirfd) or (build_options.is_test and force_locked_opens.load(.monotonic) != 0)) return AGAIN;
    return openByHeld(dirfd, ptr, flags) orelse AGAIN;
}

/// `openat` by the path's text.
noinline fn openAtByText(dirfd: u64, ptr: u64, flags: u64, mode: u64) u64 {
    if (comptime build_options.is_test) if (lockedOpenForced()) return openAtAgain(dirfd, ptr, flags, mode, true);
    const r = @call(hot_call, openAtOnce, .{ dirfd, ptr, flags, mode, false });
    return if (r == AGAIN) openAtAgain(dirfd, ptr, flags, mode, false) else r;
}

/// Whether a last name the cache of names says is nothing's (`name`, with
/// the slash before it) is nothing to the caller too: but for the
/// resolver's configuration, which the kernel stands in with where the
/// filesystem has none (`namedBy`, by the whole path).
fn heldNothing(name: []const u8) bool {
    return !std.mem.eql(u8, name, "/resolv.conf");
}

/// The flags of an `open` that only reads what is there: `openByHeld`
/// opens no other. (`O_LARGEFILE` is what every open has here.)
const OPEN_HELD_FLAGS: u64 = abi.O.CLOEXEC | abi.O.DIRECTORY | abi.O.NONBLOCK | abi.O.NOFOLLOW | 0o100000;

/// `sysOpenAt` by the directory's object (`heldWalk`), of a file or a
/// directory opened for reading and nothing else: read by the caller's
/// permission, as `openRefused` asks it, and opened by its handle
/// (`vfs.fileHeld`, `vfs.holdHeld`). Null, with nothing opened, where
/// the call is to go by the path's text, which also says every error but
/// that of a full table of descriptors.
noinline fn openByHeld(dirfd: u64, ptr: u64, flags: u64) ?u64 {
    const p = thread.current().process orelse return null;
    var storage: ?[]u8 = null;
    defer if (storage) |s| putPathBuffer(s);
    var walked: vfs.Walked = undefined;
    var name: []const u8 = undefined;
    if (!heldWalk(dirfd, ptr, &storage, &walked, &name)) return null;
    if (walked.kind == .none) return if (heldNothing(name)) err(.NOENT) else null;
    const is_dir = walked.kind == .directory;
    if (!is_dir and (walked.kind != .file or flags & abi.O.DIRECTORY != 0)) return null;
    if (!perm.mayAnyway(perm.MAY_READ, is_dir)) {
        var fm: vfs.FileMeta = undefined;
        if (!vfs.statHeld(&walked, &fm)) return null;
        if (!perm.may(.{ .mode = fm.meta.mode, .uid = fm.meta.uid, .gid = fm.meta.gid }, perm.MAY_READ, is_dir)) return null;
    }
    const opened = heap.allocator.create(OpenFile) catch return null;
    opened.* = .{};
    if (is_dir) {
        opened.kind = .directory;
        opened.dir = (vfs.holdHeld(&walked, name) catch null) orelse {
            heap.allocator.destroy(opened);
            return null;
        };
    } else {
        opened.node = vfs.fileHeld(&walked, name[1..]) orelse {
            heap.allocator.destroy(opened);
            return null;
        };
        opened.mount = vfs.mountRefHeld(&walked);
        opened.readable = true;
    }
    return installMade(p, "", flags, opened);
}

/// One of `counter`'s left taken, if any is.
fn takeForced(counter: *std.atomic.Value(u32)) bool {
    var left = counter.load(.monotonic);
    while (left != 0) left = counter.cmpxchgWeak(left, left - 1, .monotonic, .monotonic) orelse return true;
    return false;
}

/// `sysOpenAt`, once: its result, or `AGAIN` if it is to be made again
/// from its walk, since a directory was renamed or removed beside it: a
/// directory to be opened may have another path by now (`openDirectory`),
/// and a path from a held directory that named nothing after its walk
/// may have been asked about by a path that directory no longer has
/// (`Path.movedSince`). With `sure`, with no such change beside it
/// (`vfs.dirs.movesLock`), and never `AGAIN`; the moves are let go on as
/// soon as it is known that nothing is opened or made by its path in a
/// filesystem (`openNamed`; opening a FIFO waits).
fn openAtOnce(dirfd: u64, ptr: u64, flags: u64, mode: u64, comptime sure: bool) u64 {
    var locked = sure;
    if (sure) vfs.dirs.movesLock();
    defer if (locked) vfs.dirs.movesUnlock();
    // O_NOFOLLOW: a link as the last part is refused (ELOOP) instead of
    // followed.
    // (As `statPath`: the frame is under a filesystem that makes a file.)
    var given: Path = undefined;
    if (small_frames) {
        const failed = Path.fromObjectsInto(&given, dirfd, ptr, flags & abi.O.NOFOLLOW == 0);
        if (failed != 0) return failed;
    } else switch (Path.fromObjects(dirfd, ptr, flags & abi.O.NOFOLLOW == 0)) {
        .path => |p| given = p,
        .fail => |e| return e,
    }
    defer given.deinit();
    // A link to an object (`/proc/self/fd/<n>`), or a removed directory
    // itself: the object is opened.
    if (given.walked.object) return openObject(&given, flags);
    const r = openNamed(&given, flags, mode, &locked);
    if (!sure and (r == err(.NOENT) or r == err(.NOTDIR)) and given.movedSince()) return AGAIN;
    return r;
}

/// `sysOpenAt` made again; `forced`: every try but the last is taken to
/// be turned back, unmade (`force_locked_opens`).
noinline fn openAtAgain(dirfd: u64, ptr: u64, flags: u64, mode: u64, forced: bool) u64 {
    var tries: u8 = 0;
    while (tries < Path.AGAIN_TRIES) : (tries += 1) {
        vfs.dirs.awaitMoves();
        const r = if (forced) AGAIN else openAtOnce(dirfd, ptr, flags, mode, false);
        if (r != AGAIN) return r;
    }
    _ = locked_opens.fetchAdd(1, .monotonic);
    return openAtOnce(dirfd, ptr, flags, mode, true);
}

// A descriptor of a name only (`O_PATH`)
//
// What the path comes to is found as any `open` finds it, in the caller's
// view and with the directories above searched by the caller, and then
// kept, not opened (`open_file.zig`): nothing is asked of its own
// permission, a device's node opens no device (the first open of a
// display makes nobody its master), a FIFO is not waited for. With
// `O_NOFOLLOW` a symbolic link at the end is what the descriptor is of.
// In functions the other opens never enter.

/// The flags an `open` with `O_PATH` keeps: every other is ignored, the
/// way of reading and writing too, as on Linux (`build_open_how`).
const OPEN_PATH_FLAGS: u64 = abi.O.PATH | abi.O.CLOEXEC | abi.O.DIRECTORY | abi.O.NOFOLLOW;

/// `sysOpenAt` with `O_PATH`: made again from its walk while a directory
/// is renamed or removed beside it, the last time with the moves held
/// off, as any `open` (`openAtOnce`, `openAtAgain`).
noinline fn openPathAt(dirfd: u64, ptr: u64, flags_given: u64, mode: u64) u64 {
    _ = mode;
    const flags = flags_given & OPEN_PATH_FLAGS;
    var tries: u8 = 0;
    while (tries < Path.AGAIN_TRIES) : (tries += 1) {
        const r = openPathOnce(dirfd, ptr, flags, false);
        if (r != AGAIN) return r;
        vfs.dirs.awaitMoves();
    }
    return openPathOnce(dirfd, ptr, flags, true);
}

/// `openPathAt`, once; `AGAIN` as `openAtOnce` says it, never with `sure`.
noinline fn openPathOnce(dirfd: u64, ptr: u64, flags: u64, sure: bool) u64 {
    if (sure) vfs.dirs.movesLock();
    defer if (sure) vfs.dirs.movesUnlock();
    var given: Path = undefined;
    const failed = Path.fromObjectsInto(&given, dirfd, ptr, flags & abi.O.NOFOLLOW == 0);
    if (failed != 0) return failed;
    defer given.deinit();
    const r = if (given.walked.object) openPathObject(&given, flags) else openPathNamed(&given, flags, sure);
    if (!sure and (r == err(.NOENT) or r == err(.NOTDIR)) and given.movedSince()) return AGAIN;
    return r;
}

/// The rest of `openPathOnce` for what the walk of `given` found in a
/// filesystem: `ENOENT` for nothing, `ENOTDIR` for `O_DIRECTORY` or a
/// path ending in a slash that names something else (a link not followed
/// too, as Linux's).
noinline fn openPathNamed(given: *const Path, flags: u64, sure: bool) u64 {
    const p = thread.current().process orelse return err(.BADF);
    const path = given.text;
    const what = namedWalked(given);
    if (what == .none) return missing(path, &given.walked);
    if (what != .directory and (given.directory_wanted or flags & abi.O.DIRECTORY != 0)) return err(.NOTDIR);
    const opened = heap.allocator.create(OpenFile) catch return err(.NOMEM);
    opened.* = .{ .readable = false, .path_flags = @intCast(flags & ~@as(u64, abi.O.CLOEXEC)) };
    const failed: ?u64 = switch (what) {
        .none => unreachable,
        .directory => dir: {
            opened.kind = .directory;
            opened.dir = vfs.holdDir(path, &given.walked, sure) catch |e| break :dir heldError(e);
            break :dir null;
        },
        .file => pathFile(path, &given.walked, sure, opened),
        // The program the process runs, or with `O_NOFOLLOW` the link.
        .exe_link => if (flags & abi.O.NOFOLLOW == 0) pathFile(path, null, sure, opened) else pathName(path, null, opened),
        .node => |n| pathName(path, &n, opened),
        .symlink, .fifo, .socket, .generated => pathName(path, null, opened),
    };
    if (failed) |e| {
        open_file.freeContents(opened);
        heap.allocator.destroy(opened);
        return e;
    }
    return installPath(p, opened, flags, .all);
}

/// `openPathNamed` of a file of a filesystem at `path`: its node held,
/// as an open of it for reading holds it (`openFile`), and nothing
/// asked of its bits.
fn pathFile(path: []const u8, walked: ?*const vfs.Walked, sure: bool, opened: *OpenFile) ?u64 {
    opened.path = heap.allocator.dupe(u8, path) catch return err(.NOMEM);
    const node = if (walked) |found| (vfs.fileWalked(path, found) catch
        if (sure) fileAt(path) else return AGAIN) else fileAt(path);
    opened.node = node orelse return err(.NOENT);
    opened.mount = vfs.mountRefWalked(path, walked);
    return null;
}

/// `openPathNamed` of what is neither a directory nor a file of a
/// filesystem: the name at `path` and nothing else (`Kind.path`); for a
/// device's node (`node`) what `stat` says of it now, which `fstat` says.
fn pathName(path: []const u8, node: ?*const devices.Node, opened: *OpenFile) ?u64 {
    opened.kind = .path;
    opened.path = heap.allocator.dupe(u8, path) catch return err(.NOMEM);
    if (node) |n| pathDevice(path, n, opened);
    return null;
}

/// For `pathName`: `opened.device` of the device's node `n` at `path`
/// (as `openNode` notes it; its `Stat` in this frame alone).
noinline fn pathDevice(path: []const u8, n: *const devices.Node, opened: *OpenFile) void {
    var st: abi.Stat = undefined;
    statNodeInto(path, null, n.*, &st);
    opened.device = .{ .ino = st.ino, .dev = @intCast(st.dev), .rdev = n.rdev, .mode = st.mode, .uid = st.uid, .gid = st.gid };
}

/// An open file made with `O_PATH` (`of`, on the heap) in a descriptor
/// of `p` with `rights`, or freed with what it holds (`EMFILE`).
fn installPath(p: *proc.Process, of: *OpenFile, flags: u64, rights: proc.Rights) u64 {
    return installFileWith(p, of, 0, .{ .cloexec = flags & abi.O.CLOEXEC != 0, .rights = rights }) orelse {
        open_file.destroy(of);
        return err(.MFILE);
    };
}

/// `openPathOnce` of a path that ends at a link to an object, followed
/// (`/proc/self/fd/<n>`, `/proc/self/cwd`), or is a removed directory
/// itself: a descriptor of the same object, with no more rights than the
/// descriptor the link is of has (it is no way around them: what is
/// opened through the new one is asked by its rights, `reopen`). `ENXIO`
/// for what has no name and no file to hold (a pipe, a socket), `ENOENT`
/// if the descriptor was closed meanwhile.
noinline fn openPathObject(given: *const Path, flags: u64) u64 {
    const p = thread.current().process orelse return err(.BADF);
    const obj = objectOf(given) orelse return err(.NOENT);
    defer obj.deinit();
    const opened = heap.allocator.create(OpenFile) catch return err(.NOMEM);
    opened.* = .{ .readable = false, .path_flags = @intCast(flags & ~@as(u64, abi.O.CLOEXEC)) };
    var rights: proc.Rights = .all;
    const failed: ?u64 = switch (obj) {
        .dir => |d| dir: {
            opened.kind = .directory;
            opened.dir = vfs.dirs.retain(d);
            break :dir null;
        },
        .file => |f| file: {
            rights = rightsOf(f.fd);
            if (f.of.kind != .directory and (given.directory_wanted or flags & abi.O.DIRECTORY != 0)) break :file err(.NOTDIR);
            break :file pathOfOpen(f.of, opened);
        },
    };
    if (failed) |e| {
        open_file.freeContents(opened);
        heap.allocator.destroy(opened);
        return e;
    }
    return installPath(p, opened, flags, rights);
}

/// For `openPathObject`: `opened` made a descriptor of the name only of
/// what the open file `of` is open on.
fn pathOfOpen(of: *OpenFile, opened: *OpenFile) ?u64 {
    if (of.path.len != 0) opened.path = heap.allocator.dupe(u8, of.path) catch return err(.NOMEM);
    if (of.dir) |d| {
        opened.kind = .directory;
        opened.dir = vfs.dirs.retain(d);
        return null;
    }
    // A device opened by its node, or the name of one: the node again.
    if (of.device.rdev != 0) {
        opened.kind = .path;
        opened.device = of.device;
        return null;
    }
    switch (of.kind) {
        .path => opened.kind = .path,
        .file => if (of.generated) |text| {
            // A text made when it was opened: the same text, a copy.
            const copy = heap.allocator.dupe(u8, text) catch return err(.NOMEM);
            opened.generated = copy;
            opened.node = open_file.memoryNode(copy, of.node.ino);
            opened.node.dev = of.node.dev;
        } else {
            vfs.retain(&of.node);
            opened.node = of.node;
            opened.mount = of.mount;
        },
        else => return err(.NXIO),
    }
    return null;
}

/// `openObject` of an open file that is a name and nothing else
/// (`Kind.path`, no device's node); null for any other object, which is
/// `openObject`'s. What the name names now is opened as `flags` say, as
/// any `open` of it by that path, the link at its end not followed (a
/// symbolic link: `ELOOP`, as Linux's; a socket's name: `ENXIO`;
/// `ENOENT` if nothing has the name any more; `ENOTDIR` if a directory
/// was asked for). No more than the descriptor's rights allow (`EPERM`).
noinline fn openPathAgain(obj: *const Object, directory_wanted: bool, flags: u64) ?u64 {
    if (obj.* != .file) return null;
    const of = obj.file.of;
    const fd = obj.file.fd;
    if (of.kind != .path or of.device.rdev != 0) return null;
    if (directory_wanted) return err(.NOTDIR);
    const access = flags & abi.O.ACCMODE;
    if (access != abi.O.WRONLY and lacks(fd, "read") or access != abi.O.RDONLY and lacks(fd, "write")) return err(.PERM);
    var given: Path = .{ .storage = &.{}, .text = of.path, .directory_wanted = false };
    if (given.text.len == 0) return err(.NXIO);
    // (The link to the program a process runs is a link too.)
    if (named(given.text) == .exe_link) return err(.LOOP);
    var locked = false;
    return openNamed(&given, flags & ~@as(u64, abi.O.CREAT), 0, &locked);
}

/// What a link that leads to an object led to (`vfs.What.magic`,
/// `proc_fs.linkedOf`), held for the caller: `deinit`.
const Object = union(enum) {
    /// An open file of the caller's, and the descriptor it is in.
    file: struct { of: *OpenFile, fd: u64 },
    /// Its working directory.
    dir: *vfs.Dir,

    fn deinit(o: Object) void {
        switch (o) {
            .file => |f| putFile(f.of),
            .dir => |d| vfs.dirs.release(d),
        }
    }
};

/// The object the walk of `given` stopped at a link to
/// (`given.walked.object`); null if it is no more (the descriptor was
/// closed since).
fn objectOf(given: *const Path) ?Object {
    const p = thread.current().process orelse return null;
    // A removed directory itself (`Path.fromHeld`).
    if (given.object) |d| return .{ .dir = vfs.dirs.retain(d) };
    switch (proc_fs.linkedOf(given.walked.handle) orelse return null) {
        // (The process's: its main thread's, as `/proc/self` is.)
        .cwd => return .{ .dir = proc.cwdHeldOf(p) orelse return null },
        .fd => |fd| return .{ .file = .{ .of = getFileAny(fd) orelse return null, .fd = fd } },
    }
}

/// `open` of a path that ends at a link to an object: a new open file on
/// the object itself, whatever its name is by now and whether it has one
/// (a pipe, a file removed since, a directory renamed). As Linux's: a
/// pipe's is a new end of it, for reading or writing as asked; a
/// directory's a new listing of the same directory; a file's has an
/// offset of its own. No more than the descriptor's rights allow
/// (`EPERM`). `ENXIO` for what has nothing to open (a socket, an
/// eventfd), `ENOENT` if the descriptor was closed meanwhile.
noinline fn openObject(given: *const Path, flags: u64) u64 {
    const p = thread.current().process orelse return err(.BADF);
    const access = flags & abi.O.ACCMODE;
    if (access == abi.O.ACCMODE) return err(.INVAL);
    if (flags & (abi.O.CREAT | abi.O.EXCL) == abi.O.CREAT | abi.O.EXCL) return err(.EXIST);
    const directory_wanted = given.directory_wanted or flags & abi.O.DIRECTORY != 0;
    const obj = objectOf(given) orelse return err(.NOENT);
    defer obj.deinit();
    if (openPathAgain(&obj, directory_wanted, flags)) |r| return r;
    var opened: OpenFile = .{};
    var path: []const u8 = "";
    const failed: ?u64 = switch (obj) {
        .dir => |d| heldDirRefused(d, flags) orelse openHeldDir(d, access, &opened),
        .file => |f| if (f.of.kind == .directory)
            (if (lacks(f.fd, "lookup")) err(.PERM) else heldDirRefused(f.of.dir.?, flags) orelse openHeldDir(f.of.dir.?, access, &opened))
        else if (directory_wanted) err(.NOTDIR) else blk: {
            path = f.of.path;
            break :blk reopen(f.of, f.fd, flags, &opened);
        },
    };
    if (failed) |e| return e;
    return installOpened(p, path, flags, &opened);
}

/// `openObject`'s permission for the held directory `d`, opened with
/// `flags` through a link to it: read, as any `open` of a directory reads
/// it (`EACCES`), with `O_NOATIME` only by its owner (`EPERM`); null to go
/// on. One opened for writing is left to `openHeldDir` (`EISDIR`, which
/// Linux says first).
fn heldDirRefused(d: *const vfs.Dir, flags: u64) ?u64 {
    if (flags & abi.O.ACCMODE != abi.O.RDONLY) return null;
    const noatime = flags & abi.O.NOATIME != 0 and !perm.ownerAnyway();
    if (perm.mayAnyway(perm.MAY_READ, true) and !noatime) return null;
    const a = heldDirAttrs(d) orelse return null;
    if (!perm.mayAnyway(perm.MAY_READ, true) and !perm.may(a, perm.MAY_READ, true)) return err(.ACCES);
    if (noatime and !perm.mayNoatime(a.uid)) return err(.PERM);
    return null;
}

/// `openObject`'s permission for the open file `of` (no directory),
/// opened again with `flags` through a link to it, as any `open` of the
/// file it is open on (Linux's `may_open` of the inode the link leads
/// to): a file's or a device node's bits for reading and writing as
/// asked (`O_TRUNC` writes) (`EACCES`), `O_NOATIME` only by its owner
/// (`EPERM`). What has no bits of a filesystem (a pipe, a text of
/// `/proc`) asks nothing here. Null to go on.
fn reopenRefused(of: *OpenFile, flags: u64) ?u64 {
    const access = flags & abi.O.ACCMODE;
    var mask: u32 = 0;
    if (access != abi.O.WRONLY) mask |= perm.MAY_READ;
    if (access != abi.O.RDONLY or flags & abi.O.TRUNC != 0) mask |= perm.MAY_WRITE;
    const noatime = flags & abi.O.NOATIME != 0 and !perm.ownerAnyway();
    if (perm.mayAnyway(mask, false) and !noatime) return null;
    const a: vfs.Attrs = if (of.device.rdev != 0)
        .{ .mode = @truncate(of.device.mode & 0o7777), .uid = of.device.uid, .gid = of.device.gid }
    else if (of.kind == .file and of.generated == null)
        vfs.attrsOfNode(&of.node)
    else
        return null;
    if (!perm.mayAnyway(mask, false) and !perm.may(a, mask, false)) return err(.ACCES);
    if (noatime and !perm.mayNoatime(a.uid)) return err(.PERM);
    return null;
}

/// `openObject` of a held directory: an open file of its own on the same
/// directory.
fn openHeldDir(d: *vfs.Dir, access: u64, opened: *OpenFile) ?u64 {
    if (access != abi.O.RDONLY) return err(.ISDIR);
    opened.kind = .directory;
    opened.dir = vfs.dirs.retain(d);
    return null;
}

/// `openObject` of the open file `of`, which is the caller's descriptor
/// `fd` and no directory: what it is open on, opened again into `opened`.
noinline fn reopen(of: *OpenFile, fd: u64, flags: u64, opened: *OpenFile) ?u64 {
    const access = flags & abi.O.ACCMODE;
    const reads = access != abi.O.WRONLY;
    const writes = access != abi.O.RDONLY;
    if (reads and lacks(fd, "read") or writes and lacks(fd, "write")) return err(.PERM);
    if (reopenRefused(of, flags)) |e| return e;
    // A device opened by its node: the device of its number again, with
    // what its driver asks of whoever opens it.
    if (of.device.rdev != 0) {
        const failed: ?u64 = if (of.device.mode & abi.S.IFMT == abi.S.IFBLK) openBlock(of.device.rdev, flags, opened) else openChar(of.device.rdev, flags, opened);
        if (failed) |e| return e;
        opened.device = of.device;
        return null;
    }
    switch (of.kind) {
        .file => {
            // A text made when it was opened: the same text, a copy.
            if (of.generated) |text| {
                if (writes) return err(.ACCES);
                const copy = heap.allocator.dupe(u8, text) catch return err(.NOMEM);
                opened.generated = copy;
                opened.node = open_file.memoryNode(copy, of.node.ino);
                opened.node.dev = of.node.dev;
                return null;
            }
            if (writes and (!vfs.isWritable(&of.node) or vfs.mountFlagsOf(of.mount).read_only)) return err(.ROFS);
            vfs.retain(&of.node);
            opened.node = of.node;
            opened.mount = of.mount;
            opened.readable = reads;
            opened.writable = writes;
            opened.append = flags & abi.O.APPEND != 0;
            if (writes) if (startWriting(opened)) |e| return e;
            if (flags & abi.O.TRUNC != 0 and writes) {
                if (removePrivs(&opened.node)) |e| {
                    open_file.stopWriting(opened);
                    vfs.release(&opened.node);
                    return e;
                }
                vfs.truncate(&opened.node, 0) catch |e| {
                    open_file.stopWriting(opened);
                    vfs.release(&opened.node);
                    return vfsError(e);
                };
            }
        },
        .console => {
            opened.kind = .console;
            opened.writable = true;
        },
        // A pipe: a new end of it, the one asked for whichever the
        // descriptor is; it does not wait for the other end, as Linux's
        // does not for a pipe with no name.
        .pipe_read, .pipe_write, .pipe_both => {
            opened.pipe = of.pipe;
            if (reads) kpipe.openEnd(of.pipe, .read);
            if (writes) kpipe.openEnd(of.pipe, .write);
            opened.kind = if (reads and writes) .pipe_both else if (reads) .pipe_read else .pipe_write;
            opened.readable = reads;
            opened.writable = writes;
        },
        .pty_slave => {
            opened.pty = kpty.openSlave(of.pty.index) catch |e| return switch (e) {
                error.NotFound => err(.NXIO),
                error.Locked => err(.IO),
            };
            opened.kind = .pty_slave;
            opened.writable = true;
        },
        .null_device, .zero_device, .random_device, .full_device => opened.kind = of.kind,
        // (A directory is the caller's to open: `openObject`.)
        .directory, .socket, .eventfd, .epoll, .signalfd, .inotify, .pty_master, .pidfd, .timerfd, .input, .drm, .pcidev, .served, .sync_file, .syncobj, .path => return err(.NXIO),
    }
    return null;
}

/// `open`'s permission, of what the walk of `given` came to (`what`) as
/// `flags` asks it (Linux's `may_open` and `may_o_create`): a file, a
/// device's node or a FIFO is read and written by its bits (`O_TRUNC`
/// writes too, but a FIFO's), a directory read; a name to be made needs
/// the directory it is in written and searched (`EROFS` first where
/// nothing can be made there). A file `O_CREAT` makes is opened however
/// its bits are, as on Linux. `EACCES` (`ENOENT` or `ENOTDIR` for a name
/// to be made where its directory is not there: `parentRefused`), or
/// null to go on. (The kernel's
/// texts in `/proc` and `/sys` are asked by theirs: `generatedRefused`.)
noinline fn openRefused(given: *const Path, what: *const Named, flags: u64) ?u64 {
    const path = given.text;
    const walked = &given.walked;
    const access = flags & abi.O.ACCMODE;
    var mask: u32 = 0;
    if (access != abi.O.WRONLY) mask |= perm.MAY_READ;
    if (access != abi.O.RDONLY) mask |= perm.MAY_WRITE;
    const allowed = switch (what.*) {
        .none => flags & abi.O.CREAT == 0 or given.directory_wanted or
            perm.mayMakeIn(path, walked) or !vfs.isWritableWalked(path, walked),
        .directory => access != abi.O.RDONLY or perm.mayDir(path, walked, mask),
        .file => fileMay(path, walked, if (flags & abi.O.TRUNC != 0) mask | perm.MAY_WRITE else mask),
        .node, .fifo => perm.mayAnyway(mask, false) or
            perm.may(vfs.attrsWalked(path, walked, false) orelse return null, mask, false),
        else => true,
    };
    if (allowed) return null;
    // A name to be made under a directory that is not there: what the
    // walk says, as for the other calls that make names.
    if (what.* == .none) if (parentRefused(path)) |e| return e;
    return err(.ACCES);
}

/// What `open` asks of the mount the walk of `given` came to before the
/// caller's permission, in Linux's order (`open_last_lookups`, `do_open`,
/// `may_open`): a name to be made, or a file to be emptied (`O_TRUNC`),
/// where nothing can be changed (`EROFS`: the filesystem's or the
/// mount's); a device's node under `MS_NODEV` (`EACCES`). (A file
/// opened for writing is `EROFS` after its permission: `openFile`.) Only
/// an open that may change or open a device asks. Null to go on.
fn openMountRefused(given: *const Path, what: *const Named, flags: u64) ?u64 {
    switch (what.*) {
        .none => if (flags & abi.O.CREAT != 0 and !given.directory_wanted and flags & abi.O.DIRECTORY == 0 and
            (!vfs.isWritableWalked(given.text, &given.walked) or !vfs.mayChangeName(given.text))) return err(.ROFS),
        .file => if (flags & abi.O.TRUNC != 0 and !vfs.isWritableWalked(given.text, &given.walked)) return err(.ROFS),
        .node => if (vfs.mountFlagsWalked(given.text, &given.walked).nodev) return err(.ACCES),
        else => {},
    }
    return null;
}

/// `open` with `O_NOATIME` of what the walk of `given` came to (`what`),
/// once its bits allowed the open (Linux's `may_open`): only by its owner
/// or with `CAP_FOWNER` (`EPERM`, open(2)). A file `O_CREAT` makes is the
/// caller's own. Null to go on.
noinline fn noatimeRefused(given: *const Path, what: *const Named, flags: u64) ?u64 {
    if (flags & abi.O.NOATIME == 0 or perm.ownerAnyway()) return null;
    const path = given.text;
    const walked = &given.walked;
    const owner: u32 = switch (what.*) {
        .file => blk: {
            var fm: vfs.FileMeta = undefined;
            switch (vfs.statFile(path, walked, &fm)) {
                .none, .stale => return null,
                .meta => break :blk fm.meta.uid,
                .node => |node| {
                    defer vfs.release(&node);
                    break :blk vfs.attrsOfNode(&node).uid;
                },
            }
        },
        .directory => (vfs.attrsWalked(path, walked, true) orelse return null).uid,
        .node, .fifo => (vfs.attrsWalked(path, walked, false) orelse return null).uid,
        .generated => blk: {
            var m: vfs.Meta = undefined;
            break :blk if (vfs.metaAt(path, &m)) m.uid else 0;
        },
        else => return null,
    };
    return if (perm.mayNoatime(owner)) null else err(.PERM);
}

/// Whether the calling thread may do `mask` to the file at `path`, which
/// `walked` found: by its metadata, with no node made where its
/// filesystem can say it so (`vfs.statFile`). True for a file gone since
/// the walk (the call finds that out itself).
fn fileMay(path: []const u8, walked: *const vfs.Walked, mask: u32) bool {
    if (perm.mayAnyway(mask, false)) return true;
    var fm: vfs.FileMeta = undefined;
    switch (vfs.statFile(path, walked, &fm)) {
        .none, .stale => return true,
        .meta => return perm.may(.{ .mode = fm.meta.mode, .uid = fm.meta.uid, .gid = fm.meta.gid }, mask, false),
        .node => |node| {
            defer vfs.release(&node);
            return perm.mayFile(&node, mask);
        },
    }
}

/// For the calls that make a name at `path` (a walk's answer, `walked`
/// its walk's; null: by the path): `EACCES` unless the directory it is
/// in may be written and searched (`perm.mayMakeIn`), where something can
/// be made there at all (the call says `EROFS` otherwise, as Linux's,
/// which asks that first). `EROFS` here where the mount is read-only
/// (Linux's `filename_create` asks `mnt_want_write` before
/// `may_create`). Null to go on.
fn makeRefused(path: []const u8, walked: ?*const vfs.Walked) ?u64 {
    if (vfs.mountFlagsWalked(path, walked).read_only or !vfs.mayChangeName(path)) return err(.ROFS);
    if (perm.mayMakeIn(path, walked) or !vfs.isWritableWalked(path, walked)) return null;
    if (parentRefused(path)) |e| return e;
    return err(.ACCES);
}

/// For `makeRefused`: what Linux's walk to the directory a name is to be
/// made in answers before that directory's permissions are asked:
/// `ENOENT` where it is not there (as Rust's `create_dir_all` needs, to
/// make the directories above first), `ENOTDIR` where something on the
/// way is no directory, `EACCES` where the deepest directory there is on
/// the way may not be searched. Null where it is a directory.
fn parentRefused(path: []const u8) ?u64 {
    var dir = parentPath(path);
    switch (named(dir)) {
        .directory => return null,
        .none => {},
        else => return err(.NOTDIR),
    }
    while (dir.len > 1) {
        dir = parentPath(dir);
        switch (named(dir)) {
            .directory => break,
            .none => {},
            else => return err(.NOTDIR),
        }
    }
    if (!perm.mayDir(dir, null, perm.MAY_EXEC)) return err(.ACCES);
    return err(.NOENT);
}

/// The directory `path` (absolute) is in: "/" for a name at the root.
fn parentPath(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return "/";
    return if (slash == 0) "/" else path[0..slash];
}

/// For the calls that remove a name at `path` or rename it away (a
/// walk's answer, `walked` its walk's; null: by the path), which names a
/// directory if `dir`: `EACCES` unless the directory it is in may be
/// written and searched, `EPERM` if that directory is sticky and the
/// caller owns neither it nor what the name names (`perm.mayRemoveFrom`),
/// where the filesystem can be changed at all (`EROFS` otherwise, from
/// the call). `EROFS` first where the mount the name is in is read-only
/// (Linux's `mnt_want_write` before `may_delete`). Null to go on.
fn removeRefused(path: []const u8, walked: ?*const vfs.Walked, dir: bool) ?u64 {
    if (vfs.nameMountFlagsWalked(path, walked).read_only) return err(.ROFS);
    const r = perm.mayRemoveFrom(path, walked, if (dir) .directory else .other);
    if (r == .yes or !vfs.isWritableWalked(path, walked)) return null;
    return if (r == .sticky) err(.PERM) else err(.ACCES);
}

/// For `rename` of `old` to `new` (walks' answers, `old_w` and `new_w`
/// theirs; null: by the paths), `old` a directory if `dir` and `new`
/// naming `target` now: `old` removed from its directory and `new` made
/// in its own, or removed first if something has the name
/// (`removeRefused`, `makeRefused`); and a directory moved to another
/// directory written itself (its `..` changes: Linux's `vfs_rename`).
/// Null to go on.
fn renameRefused(old: []const u8, old_w: ?*const vfs.Walked, new: []const u8, new_w: ?*const vfs.Walked, dir: bool, target: Named) ?u64 {
    // One end's mount read-only and the other's not: two mounts (`EXDEV`,
    // which Linux asks before `EROFS`).
    if (vfs.nameMountFlagsWalked(old, old_w).read_only != vfs.nameMountFlagsWalked(new, new_w).read_only) return err(.XDEV);
    if (removeRefused(old, old_w, dir)) |e| return e;
    if (target == .none) {
        if (makeRefused(new, new_w)) |e| return e;
    } else if (removeRefused(new, new_w, target == .directory)) |e| return e;
    if (!dir or sameDir(old, new)) return null;
    if (perm.mayDir(old, old_w, perm.MAY_WRITE)) return null;
    return err(.ACCES);
}

/// `truncate`'s permission (Linux's `vfs_truncate`): the file at `path`
/// written (`EACCES`), where its filesystem can be (`EROFS` otherwise,
/// from the call); `EROFS` first where its mount is read-only. Null to
/// go on.
fn truncateRefused(path: []const u8) ?u64 {
    if (vfs.mountFlagsAt(path).read_only) return err(.ROFS);
    if (perm.mayAnyway(perm.MAY_WRITE, false) or !vfs.isWritablePath(path)) return null;
    const node = vfs.lookup(path) orelse return null;
    defer vfs.release(&node);
    return if (perm.mayFile(&node, perm.MAY_WRITE)) null else err(.ACCES);
}

/// `utimensat`'s permission on what has `a`, a directory if `dir`
/// (Linux's `setattr_prepare` and `may_setattr`): times named only by
/// its owner or with `CAP_FOWNER` (`EPERM`); the time now by them, or by
/// whoever may write it (`EACCES`). Null to go on.
fn timesRefused(a: vfs.Attrs, dir: bool, times_named: bool) ?u64 {
    if (kcred.ownerOrCapable(perm.credNow(), a.uid)) return null;
    if (times_named) return err(.PERM);
    return if (perm.may(a, perm.MAY_WRITE, dir)) null else err(.ACCES);
}

/// `timesRefused` of what `path` names (`what`, a file, a directory or a
/// link), which the walk `walked` found (null: by the path). Nothing is
/// read of it for a caller with `CAP_FOWNER`.
fn timesRefusedAt(path: []const u8, walked: ?*const vfs.Walked, what: Named, times_named: bool) ?u64 {
    if (kcred.capable(perm.credNow(), .fowner)) return null;
    if (what == .file) {
        const node = (if (walked) |w| vfs.lookupWalked(path, w) else vfs.lookup(path)) orelse return null;
        defer vfs.release(&node);
        return timesRefused(vfs.attrsOfNode(&node), false, times_named);
    }
    const a = vfs.attrsWalked(path, walked, what == .directory) orelse return null;
    return timesRefused(a, what == .directory, times_named);
}

/// Whether the last names of `a` and `b` are in the same directory.
fn sameDir(a: []const u8, b: []const u8) bool {
    const ca = std.mem.lastIndexOfScalar(u8, a, '/') orelse 0;
    const cb = std.mem.lastIndexOfScalar(u8, b, '/') orelse 0;
    return std.mem.eql(u8, a[0..ca], b[0..cb]);
}

/// The rest of `open` once the path is resolved. Not inlined: its
/// temporaries stay out of the frame that is on the stack while the path
/// is looked up. Each kind of thing is opened by a function of its own,
/// into `opened`: what each needs is in its own frame, not in this one,
/// which is on the stack under all of them (they go deep: a file on a
/// disk, a text of `/proc` formatted).
///
/// `locked`: the caller keeps directories from being renamed or removed
/// (`openAtOnce`'s `sure`), the last try, which is not made again: kept
/// while what the path names in a filesystem is opened or made (a
/// directory held by its path; a file's node asked for by its path where
/// a change in its mount came after the walk; a file made in the
/// directory the path names), so that none of these goes by a path a
/// directory above has left. Let go here for anything else (opening a
/// FIFO waits for its other end).
noinline fn openNamed(given: *const Path, flags: u64, mode: u64, locked: *bool) u64 {
    const p = thread.current().process orelse return err(.BADF);
    const sure = locked.*;
    // (What the path names, and whether it may be opened so, by
    // `openWhat`; each kind opened from `openAs`: what the checks take is
    // in no frame that is on the stack under the opening.)
    var what: Named = undefined;
    if (openWhat(given, flags, locked, &what)) |e| return e;
    // The open file is made on the heap before what it opens is (as
    // Linux's `alloc_empty_file`), not in this frame, which is under the
    // deepest of them (a file made in a filesystem on a disk).
    const opened = emptyOpenFile() orelse return err(.NOMEM);
    if (openAs(p, given, &what, flags, mode, sure, opened)) |e| {
        heap.allocator.destroy(opened);
        return e;
    }
    return installMade(p, given.text, flags, opened);
}

/// For `openNamed`: what `given` names, into `what`, and the moves let go
/// (`locked`) for what is not opened under them; null, or the error of an
/// open that is refused before anything is opened.
fn openWhat(given: *const Path, flags: u64, locked: *bool, out: *Named) ?u64 {
    var what = namedWalked(given);
    if (locked.* and what != .directory and what != .file and what != .none) {
        vfs.dirs.movesUnlock();
        locked.* = false;
    }
    // The resolver's configuration the kernel stands in with where the
    // filesystem has none (`named`) gives way to a real one: `O_CREAT`
    // makes the file, as if nothing were there.
    if (flags & abi.O.CREAT != 0 and what == .generated and what.generated.file == .resolv_conf) what = .none;
    if (comptime build_options.is_test) if (what == .file and flags & (abi.O.CREAT | abi.O.EXCL) == abi.O.CREAT and takeForced(&force_lost_creates)) {
        what = .none;
    };
    const access = flags & abi.O.ACCMODE;
    if (access == abi.O.ACCMODE) return err(.INVAL);
    if (what != .none and flags & (abi.O.CREAT | abi.O.EXCL) == abi.O.CREAT | abi.O.EXCL) return err(.EXIST);
    if (openMountRefused(given, &what, flags)) |e| return e;
    if (openRefused(given, &what, flags)) |e| return e;
    if (noatimeRefused(given, &what, flags)) |e| return e;
    out.* = what;
    return null;
}

/// For `openNamed`: `what`, which `given` names, opened into `opened` by
/// its kind's function; null, or the error.
fn openAs(p: *proc.Process, given: *const Path, what: *const Named, flags: u64, mode: u64, sure: bool, opened: *OpenFile) ?u64 {
    const path = given.text;
    const directory_wanted = given.directory_wanted or flags & abi.O.DIRECTORY != 0;
    return switch (what.*) {
        .symlink => err(.LOOP),
        .none => openCreated(path, &given.walked, flags, mode, directory_wanted, sure, opened),
        .directory => openDirectory(path, &given.walked, flags & abi.O.ACCMODE, sure, opened),
        .node => |n| if (directory_wanted) err(.NOTDIR) else openNode(path, n, flags, opened),
        // A socket's name is not opened: it is connected to (Linux's error).
        .socket => err(.NXIO),
        .fifo => |id| if (directory_wanted) err(.NOTDIR) else openFifo(id, flags, opened),
        .generated => if (directory_wanted) err(.NOTDIR) else openGenerated(p, what, path, flags & abi.O.ACCMODE, opened),
        .file => if (directory_wanted) err(.NOTDIR) else openFile(path, &given.walked, flags, sure, opened),
        .exe_link => if (directory_wanted) err(.NOTDIR) else openFile(path, null, flags, sure, opened),
    };
}

/// An open file with nothing in it yet, on the heap; null without
/// memory. (Its first state is made in this frame, not in `openNamed`'s.)
fn emptyOpenFile() ?*OpenFile {
    const opened = heap.allocator.create(OpenFile) catch return null;
    opened.* = .{};
    return opened;
}

/// `openNamed` of a path that names nothing: made with `O_CREAT`. `AGAIN`
/// if the directory the walk found is not the one the path names by the
/// time the file is made (`vfs.createAs`' `error.Stale`), unless the
/// caller keeps directories where they are (`sure`).
noinline fn openCreated(path: []const u8, walked: *const vfs.Walked, flags: u64, mode: u64, directory_wanted: bool, sure: bool, opened: *OpenFile) ?u64 {
    if (flags & abi.O.CREAT == 0) return missing(path, walked);
    if (directory_wanted) return err(.ISDIR); // Linux's answer to creating "name/"
    const access = flags & abi.O.ACCMODE;
    var made = true;
    const as = madeBy(path, walked, mode, false, 0o644);
    vfs.createAsInto(path, walked, &as, &opened.node) catch |e| {
        if (notCreated(e, path, flags, sure, opened)) |failed| return failed;
        made = false;
    };
    opened.mount = vfs.mountRefWalked(path, walked);
    opened.readable = access != abi.O.WRONLY;
    opened.writable = access != abi.O.RDONLY;
    opened.append = flags & abi.O.APPEND != 0;
    if (opened.writable) if (startWriting(opened)) |e| return e;
    if (made) kinotify.notify(path, kinotify.IN.CREATE, 0, false);
    return null;
}

/// `openCreated`'s permission for the file at `path` another made first,
/// opened with `flags`: its bits read and written as asked (`O_TRUNC`
/// writes) (`EACCES`), `O_NOATIME` only by its owner (`EPERM`), as for
/// any file that was there. Null to go on.
noinline fn lostCreateRefused(path: []const u8, flags: u64) ?u64 {
    const access = flags & abi.O.ACCMODE;
    var mask: u32 = 0;
    if (access != abi.O.WRONLY) mask |= perm.MAY_READ;
    if (access != abi.O.RDONLY or flags & abi.O.TRUNC != 0) mask |= perm.MAY_WRITE;
    const noatime = flags & abi.O.NOATIME != 0 and !perm.ownerAnyway();
    if (perm.mayAnyway(mask, false) and !noatime) return null;
    const node = vfs.lookup(path) orelse return null; // (the caller finds that out)
    defer vfs.release(&node);
    if (!perm.mayFile(&node, mask)) return err(.ACCES);
    if (noatime and !perm.mayNoatime(vfs.attrsOfNode(&node).uid)) return err(.PERM);
    return null;
}

/// For `openCreated`: what a file that was not made (`e`) comes to:
/// the error, or null with the file another made at `path` meanwhile in
/// `opened`. A frame of its own: not under the make.
noinline fn notCreated(e: vfs.ChangeError, path: []const u8, flags: u64, sure: bool, opened: *OpenFile) ?u64 {
    switch (e) {
        // Another thread made it between the look and now: opened as it
        // is, its mode and owner the other's, with what any open of it
        // asks (as on Linux, whose `O_CREAT` that finds a file opens it
        // by `may_open`).
        error.Exists => {
            if (flags & abi.O.EXCL != 0) return err(.EXIST);
            if (lostCreateRefused(path, flags)) |refused| return refused;
            if (flags & abi.O.ACCMODE != abi.O.RDONLY) vfs.prepareWrite(path, null, flags & abi.O.TRUNC == 0) catch |e2| return byPathError(e2);
            opened.node = vfs.lookup(path) orelse return err(.NOENT);
            return null;
        },
        // (Not so on the last try, with the moves held off.)
        error.Stale => return if (sure) err(.NOENT) else AGAIN,
        else => |other| return vfsError(other),
    }
}

/// `openNamed` of a directory: for reading only. The open file holds
/// the directory as an object, made by what the walk found (`walked`):
/// `AGAIN` if a name was changed in its mount since that walk (the
/// directory may have been renamed, and `path` be another's), unless the
/// caller keeps directories where they are (`sure`).
noinline fn openDirectory(path: []const u8, walked: *const vfs.Walked, access: u64, sure: bool, opened: *OpenFile) ?u64 {
    if (access != abi.O.RDONLY) return err(.ISDIR);
    opened.kind = .directory;
    opened.dir = vfs.holdDir(path, walked, sure) catch |e| return heldError(e);
    return null;
}

/// What a system call says when a directory could not be held
/// (`vfs.holdDir`).
fn heldError(e: vfs.HoldError) u64 {
    return switch (e) {
        error.Stale => AGAIN,
        error.OutOfMemory => err(.NOMEM),
        error.NotFound => err(.NOENT),
    };
}

/// `openNamed` of a device node at `path`: the device of its number,
/// whatever the node's name and filesystem (`devices.zig`); what `stat`
/// says of the node is kept for `fstat`. `ENXIO` for a number no device
/// has, as on Linux.
noinline fn openNode(path: []const u8, node: devices.Node, flags: u64, opened: *OpenFile) ?u64 {
    const failed: ?u64 = switch (node.type) {
        .block => openBlock(node.rdev, flags, opened),
        .char => openChar(node.rdev, flags, opened),
    };
    if (failed) |e| return e;
    var st: abi.Stat = undefined;
    statNodeInto(path, null, node, &st);
    opened.device = .{ .ino = st.ino, .dev = @intCast(st.dev), .rdev = node.rdev, .mode = st.mode, .uid = st.uid, .gid = st.gid };
    return null;
}

/// `openNode` of a block device: its bytes (`devnode.zig`), by whichever
/// node names its number, `/dev`'s or one `mknod` made anywhere. Written
/// only with `CAP_DAC_OVERRIDE` and no view (`EACCES`), only a device
/// that can be (`EROFS`), and
/// only while no volume is open on it or on its disk or partitions
/// (`EBUSY`, `devnode.claimWrite`), which then is not mounted until it
/// is closed.
fn openBlock(rdev: u32, flags: u64, opened: *OpenFile) ?u64 {
    const d = devnode.byNumber(rdev) orelse return err(.NXIO);
    const access = flags & abi.O.ACCMODE;
    if (access != abi.O.RDONLY) {
        if (mayNotPrivileged(.dac_override) != null) return err(.ACCES);
        if (d.ops.write == null) return err(.ROFS);
        opened.node = devnode.claimWrite(d) orelse return err(.BUSY);
        opened.writable = true;
    } else opened.node = devnode.node(d);
    opened.readable = access != abi.O.WRONLY;
    return null;
}

/// `openNode` of a character device, by its driver.
fn openChar(rdev: u32, flags: u64, opened: *OpenFile) ?u64 {
    const c = devices.charOf(rdev) orelse return err(.NXIO);
    // (These may be opened for writing: what is written is thrown away,
    // or, for `/dev/full`, refused.)
    opened.kind = switch (c.driver) {
        .null => .null_device,
        .zero => .zero_device,
        .full => .full_device,
        .random, .urandom => .random_device,
        .console => blk: {
            opened.writable = true;
            break :blk .console;
        },
        .tty => return openControlling(opened),
        .ptmx => return openPtmx(opened),
        .pts => return openPts(c.index, flags, opened),
        .input => return openInput(c.index, flags, opened),
        .drm => return openDrm(c.index, flags, opened),
        .pcidev => return openPcidev(c.index, flags, opened),
        .served => return openServed(c.index, flags, opened),
    };
    return null;
}

/// `openNode` of a DRM device's primary node (`/dev/dri/card<n>`): a new
/// open file of it, master if nobody is (`drm/drm.zig`). `ENXIO` for a
/// card there is not.
noinline fn openDrm(minor: u32, flags: u64, opened: *OpenFile) ?u64 {
    if (minor >= kserved_drm.FIRST_MINOR) {
        // A render node a driver that is a process serves
        // (`drm/served.zig`): its open asked of the driver, as a node's
        // it serves (`openServed`).
        var refused: u64 = 0;
        opened.drm = kserved_drm.open(minor, flags, &refused) catch |e| return switch (e) {
            error.NoDevice => if (kserved_drm.byMinor(minor) == null) err(.NXIO) else err(.NODEV),
            error.Interrupted => err(.INTR),
            error.OutOfMemory => err(.NOMEM),
            error.Refused => refused,
        };
    } else opened.drm = kdrm.open(minor) catch |e| return switch (e) {
        error.NoDevice => err(.NXIO),
        error.OutOfMemory => err(.NOMEM),
    };
    opened.kind = .drm;
    const access = flags & abi.O.ACCMODE;
    opened.readable = access != abi.O.WRONLY;
    opened.writable = access != abi.O.RDONLY;
    return null;
}

/// `openNode` of a PCI device's node (`/dev/bus/pci/<address>`): the
/// device claimed for the new open file (`pcidev.zig`). `EPERM` without
/// `CAP_SYS_RAWIO`, `EBUSY` while another open file has it, `ENXIO` for
/// a device that cannot be handed out.
noinline fn openPcidev(minor: u32, flags: u64, opened: *OpenFile) ?u64 {
    if (!kcred.capable(&thread.current().cred, .sys_rawio)) return err(.PERM);
    opened.pcidev = kpcidev.open(minor) catch |e| return switch (e) {
        error.NoDevice => err(.NXIO),
        error.Busy => err(.BUSY),
        error.OutOfMemory => err(.NOMEM),
    };
    opened.kind = .pcidev;
    const access = flags & abi.O.ACCMODE;
    opened.readable = access != abi.O.WRONLY;
    opened.writable = access != abi.O.RDONLY;
    return null;
}

/// `openNode` of a node a driver that is a process serves (`/dev/<name>`,
/// `pcnode.zig`): the open told the driver, which may refuse it with an
/// error of its own. `ENXIO` for a node no driver made, `ENODEV` when no
/// driver came within 5 s or it ended meanwhile.
noinline fn openServed(minor: u32, flags: u64, opened: *OpenFile) ?u64 {
    var refused: u64 = 0;
    opened.served = kpcnode.open(minor, flags, &refused) catch |e| return switch (e) {
        error.NoDevice => if (kpcnode.byMinor(minor) == null) err(.NXIO) else err(.NODEV),
        error.Interrupted => err(.INTR),
        error.OutOfMemory => err(.NOMEM),
        error.Refused => refused,
    };
    opened.kind = .served;
    const access = flags & abi.O.ACCMODE;
    opened.readable = access != abi.O.WRONLY;
    opened.writable = access != abi.O.RDONLY;
    return null;
}

/// `openNamed` of `/dev/ptmx`: a new pseudo-terminal, its master end;
/// the slave is locked until `unlockpt`. `ENOSPC` when there are as many
/// as there may be.
noinline fn openPtmx(opened: *OpenFile) ?u64 {
    const cred = credNow();
    const t = kpty.create(cred.uid[proc.Cred.EFFECTIVE], cred.gid[proc.Cred.EFFECTIVE]) catch |e| return switch (e) {
        error.NoSpace => err(.NOSPC),
        error.OutOfMemory => err(.NOMEM),
    };
    opened.kind = .pty_master;
    opened.pty = t;
    opened.writable = true;
    return null;
}

/// `openNode` of a slave of a pseudo-terminal (`/dev/pts/<n>`): of `n`.
/// `EIO` while it is locked. A session leader without a controlling
/// terminal takes it as its own unless `O_NOCTTY`.
noinline fn openPts(n: u32, flags: u64, opened: *OpenFile) ?u64 {
    const t = kpty.openSlave(n) catch |e| return switch (e) {
        error.NotFound => err(.NXIO), // gone since its node was looked at, or a node made for none
        error.Locked => err(.IO),
    };
    opened.kind = .pty_slave;
    opened.pty = t;
    opened.writable = true;
    if (flags & abi.O.NOCTTY == 0) proc.acquirePty(t, false, flags & abi.O.ACCMODE != abi.O.WRONLY) catch {};
    return null;
}

/// `openNode` of an input device's event device (`/dev/input/event<n>`):
/// an open file of its own on it.
noinline fn openInput(index: u32, flags: u64, opened: *OpenFile) ?u64 {
    opened.input = kevdev.open(index) catch |e| return switch (e) {
        error.NoDevice => err(.NXIO),
        error.OutOfMemory => err(.NOMEM),
    };
    const access = flags & abi.O.ACCMODE;
    opened.kind = .input;
    opened.readable = access != abi.O.WRONLY;
    opened.writable = access != abi.O.RDONLY;
    return null;
}

/// `openNamed` of `/dev/tty`: the caller's controlling pseudo-terminal's
/// slave, or the console for a process that has none (as the processes
/// the kernel starts have the console).
noinline fn openControlling(opened: *OpenFile) ?u64 {
    opened.writable = true;
    const t = proc.controllingPty() orelse {
        opened.kind = .console;
        return null;
    };
    _ = kpty.addSlave(t) catch {
        kpty.unrefOpen(t);
        return err(.IO); // hung up
    };
    opened.kind = .pty_slave;
    opened.pty = t;
    return null;
}
/// `openNamed` of the FIFO `id`.
noinline fn openFifo(id: u64, flags: u64, opened: *OpenFile) ?u64 {
    const access = flags & abi.O.ACCMODE;
    if (access == abi.O.RDWR) {
        // Both ends at once, without waiting (as on Linux).
        opened.pipe = kfifo.openBoth(id) catch |e| return switch (e) {
            error.NoReader => unreachable, // it is its own reader
            error.Interrupted => err(.INTR),
            error.OutOfMemory => err(.NOMEM),
        };
        opened.kind = .pipe_both;
        opened.readable = true;
        opened.writable = true;
    } else {
        // One end of its pipe, after the other end has come (`fifo.zig`).
        const end: kpipe.End = if (access == abi.O.RDONLY) .read else .write;
        opened.pipe = kfifo.open(id, end, flags & abi.O.NONBLOCK != 0) catch |e| return switch (e) {
            error.NoReader => err(.NXIO),
            error.Interrupted => err(.INTR),
            error.OutOfMemory => err(.NOMEM),
        };
        opened.kind = if (end == .read) .pipe_read else .pipe_write;
        opened.readable = end == .read;
        opened.writable = end == .write;
    }
    return null;
}

/// `openNamed` of a text made when it is opened (`procfs.zig`), at
/// `path`: numbered, and on the device, as `stat` gives it
/// (`generatedStat`).
noinline fn openGenerated(p: *proc.Process, what: *const Named, path: []const u8, access: u64, opened: *OpenFile) ?u64 {
    const g = what.generated;
    if (generatedRefused(p, &g, path, access)) |e| return e;
    // A thread's name can be written (`pthread_setname_np` does it so):
    // the caller's own threads only.
    const comm_file = g.file == .comm or g.file == .task_comm;
    const uevent_file = isUeventFile(g.file, g.arg);
    if (access != abi.O.RDONLY and uevent_file) {
        // A device's `uevent` file: a write sends an event.
        if (vfs.mountFlagsAt(path).read_only) return err(.ROFS);
        opened.uevent_target = .{ .file = @intCast(@backingInt(g.file)), .arg = g.arg };
        opened.writable = true;
        opened.readable = access == abi.O.RDWR;
    } else if (access != abi.O.RDONLY) {
        if (g.file == .loginuid) {
            // Its own process's alone takes a write (`writeLoginUid`).
            if (vfs.mountFlagsAtRaw(path).read_only) return err(.ROFS);
            opened.loginuid_target = if (g.pid == 0) p.pid else g.pid;
            opened.writable = true;
            opened.readable = access == abi.O.RDWR;
        } else {
            if (!comm_file) return err(.ROFS);
            if (g.pid != 0 and g.pid != p.pid) return err(.ACCES);
            if (vfs.mountFlagsAtRaw(path).read_only) return err(.ROFS);
            opened.comm_target = .{ .pid = p.pid, .tid = if (g.file == .task_comm) g.tid else p.pid };
            opened.writable = true;
            opened.readable = access == abi.O.RDWR;
        }
    }
    const text = if (g.file == .task_comm or g.file == .task_stat or g.file == .task_status) blk: {
        const target = if (g.pid == 0 or g.pid == p.pid) p else proc.findRetained(g.pid) orelse return err(.NOENT);
        defer if (target != p) proc.release(target);
        break :blk (procfs.generateThread(g.file, target, g.tid) catch return err(.NOMEM)) orelse return err(.NOENT);
    } else if (g.pid == 0 or g.pid == p.pid) procfs.generateArg(g.file, p, g.arg) catch return err(.NOMEM) else blk: {
        const other = proc.findRetained(g.pid) orelse return err(.NOENT);
        defer proc.release(other);
        break :blk procfs.generate(g.file, other) catch return err(.NOMEM);
    };
    opened.generated = text;
    opened.node = open_file.memoryNode(text, if (g.ino != 0) g.ino else pathIno(path, ""));
    opened.node.dev = if (g.dev != 0) g.dev else vfs.devAt(path);
    return null;
}

/// Whether the generated file `file` of argument `arg` is a device's
/// `uevent` file. Not inlined: its buffer would be in `openGenerated`'s
/// frame, on one of the deepest paths.
noinline fn isUeventFile(file: procfs.File, arg: u8) bool {
    var path_buf: [96]u8 = undefined;
    return procfs.ueventDevice(file, arg, &path_buf) != null;
}

/// `openGenerated`'s permission, for the caller `p`, of the text `g` at
/// `path` opened as `access` asks: its bits and owner as `stat` says them
/// (`generatedStat`), read and written by them as any file's
/// (`EACCES`); and another process's `maps` and `environ` only for who
/// may trace it (`perm.mayTraceRead`, `EACCES` as Linux's `mm_access`).
/// Null to go on (what may be written at all is `openGenerated`'s).
noinline fn generatedRefused(p: *proc.Process, g: *const Generated, path: []const u8, access: u64) ?u64 {
    var mask: u32 = 0;
    if (access != abi.O.WRONLY) mask |= perm.MAY_READ;
    if (access != abi.O.RDONLY) mask |= perm.MAY_WRITE;
    if (!perm.mayAnyway(mask, false)) {
        var m: vfs.Meta = undefined;
        if (g.dev != 0 and vfs.metaAt(path, &m) and !perm.may(.{ .mode = m.mode & 0o7777, .uid = m.uid, .gid = m.gid }, mask, false)) return err(.ACCES);
    }
    if ((g.file == .maps or g.file == .environ) and g.pid != 0 and g.pid != p.pid) {
        const other = proc.findRetained(g.pid) orelse return err(.NOENT);
        defer proc.release(other);
        const c = proc.credOf(other);
        if (!perm.mayTraceRead(&c, false, other.dumpable.load(.acquire) == 1)) return err(.ACCES);
    }
    return null;
}

/// `openNamed` of a file of the filesystem (or the program's own, for
/// `/proc/self/exe`).
///
/// `walked`: the path was found to name a file of its filesystem by its
/// walk, whose node is the file the walk found (`vfs.fileWalked`: by its
/// handle where that lasts, wherever its name is by then; null if it was
/// removed just now); null: what it names is asked (`fileAt`). `AGAIN` if
/// what the walk found is not there any more (removed, or asked for by
/// the path and the directory the walk found it in is not the one the
/// path names by then), unless the caller keeps directories where they
/// are (`sure`): then it is asked for by the path, which names what the
/// walk found but for a file renamed over it meanwhile.
noinline fn openFile(path: []const u8, walked: ?*const vfs.Walked, flags: u64, sure: bool, opened: *OpenFile) ?u64 {
    const access = flags & abi.O.ACCMODE;
    // A file of the image, under the state laid over it, is copied to the
    // state first (its data too, unless it is to be emptied): the one the
    // walk found, as the overlay looks under its lock. After that, what
    // the walk found is not what the path names.
    var w = walked;
    if (access != abi.O.RDONLY) {
        // Not through a read-only mount: after the permission, as Linux's
        // `do_dentry_open` asks `mnt_want_write`.
        if (vfs.mountFlagsWalked(path, walked).read_only) return err(.ROFS);
        vfs.prepareWrite(path, if (sure) null else walked, flags & abi.O.TRUNC == 0) catch |e| switch (e) {
            error.Stale => return AGAIN,
            else => |other| return vfsError(other),
        };
        if (walked) |found| if (found.lower) {
            w = null;
        };
    }
    const node = if (w) |found| (vfs.fileWalked(path, found) catch
        // (On the last try, with the moves held off: by the path.)
        if (sure) fileAt(path) else return AGAIN) else fileAt(path);
    opened.node = node orelse return err(.NOENT);
    opened.mount = vfs.mountRefWalked(path, walked);
    if (access != abi.O.RDONLY and !vfs.isWritable(&opened.node)) {
        vfs.release(&opened.node);
        return err(.ROFS);
    }
    opened.readable = access != abi.O.WRONLY;
    opened.writable = access != abi.O.RDONLY;
    opened.append = flags & abi.O.APPEND != 0;
    if (opened.writable) if (startWriting(opened)) |e| return e;
    if (flags & abi.O.TRUNC != 0 and opened.writable) {
        if (removePrivs(&opened.node)) |e| {
            open_file.stopWriting(opened);
            vfs.release(&opened.node);
            return e;
        }
        vfs.truncate(&opened.node, 0) catch |e| {
            open_file.stopWriting(opened);
            vfs.release(&opened.node);
            return vfsError(e);
        };
        kinotify.notify(path, kinotify.IN.MODIFY, 0, false);
    }
    return null;
}

/// For `truncate` by a path: the file at `path` one of its writers while
/// it is cut (`filemap.writerOf`, into `writer`), before anything of it
/// changes; `ETXTBSY` while a program runs from it, as on Linux. Null to
/// go on.
fn truncateWriter(path: []const u8, writer: *?*@import("filemap.zig").FileObject) ?u64 {
    const node = vfs.lookup(path) orelse return null; // (gone: the cut says so)
    defer vfs.release(&node);
    writer.* = @import("filemap.zig").writerOf(&node) catch |e| return switch (e) {
        error.TextBusy => err(.TXTBSY),
        error.OutOfMemory => err(.NOMEM),
    };
    return null;
}

/// `opened`, a file being opened for writing, one of its file's writers
/// (`open_file.startWriting`): `ETXTBSY` while a program runs from it, and
/// then its node let go.
fn startWriting(opened: *OpenFile) ?u64 {
    open_file.startWriting(opened) catch |e| {
        vfs.release(&opened.node);
        return switch (e) {
            error.TextBusy => err(.TXTBSY),
            error.OutOfMemory => err(.NOMEM),
        };
    };
    return null;
}

/// An open file made in the caller's frame (`opened`) in a descriptor
/// of its own: copied to the heap first.
fn installOpened(p: *proc.Process, path: []const u8, flags: u64, opened: *OpenFile) u64 {
    // Allocated before the table is locked, and freed again if it is full.
    const of = heap.allocator.create(OpenFile) catch {
        open_file.stopWriting(opened);
        if (opened.kind == .file and opened.generated == null) vfs.release(&opened.node);
        if (opened.kind == .pty_master) kpty.closeMaster(opened.pty);
        if (opened.kind == .pty_slave) kpty.closeSlave(opened.pty);
        if (opened.kind == .input) kevdev.close(opened.input);
        open_file.freeContents(opened);
        return err(.NOMEM);
    };
    of.* = opened.*;
    return installMade(p, path, flags, of);
}

/// `installOpened` of an open file made on the heap already (`of`):
/// given to the process, or freed with what it holds.
fn installMade(p: *proc.Process, path: []const u8, flags: u64, of: *OpenFile) u64 {
    of.nonblock = flags & abi.O.NONBLOCK != 0;
    // A file open for writing keeps its path: what it is changed through
    // is told to watchers by it (`inotify`), and its closing too.
    if (of.kind == .file and of.writable and of.generated == null and of.comm_target == null) {
        of.path = heap.allocator.dupe(u8, path) catch {
            open_file.stopWriting(of);
            vfs.release(&of.node);
            open_file.freeContents(of);
            heap.allocator.destroy(of);
            return err(.NOMEM);
        };
    }
    return installFileFlags(p, of, 0, flags & abi.O.CLOEXEC != 0) orelse {
        open_file.destroy(of);
        return err(.MFILE);
    };
}

/// Put `of` in the lowest free descriptor of `p` that is at least `from`
/// and within the process's limit, and return it; null if there is none.
/// The reference the caller holds becomes the descriptor's.
fn installFile(p: *proc.Process, of: *OpenFile, from: usize) ?usize {
    return installFileFlags(p, of, from, false);
}

/// `installFile`, with the descriptor closed by `execve` if `cloexec`.
fn installFileFlags(p: *proc.Process, of: *OpenFile, from: usize, cloexec: bool) ?usize {
    return installFileWith(p, of, from, .{ .cloexec = cloexec });
}

/// `installFile`, with what the descriptor carries (`proc.Fd`): a `dup`
/// keeps the rights of the descriptor it copies.
fn installFileWith(p: *proc.Process, of: *OpenFile, from: usize, info: proc.Fd) ?usize {
    const limit = @min(proc.MAX_FILES, p.limits.max_files);
    while (true) {
        const len = blk: {
            const held = p.files_lock.acquire();
            defer p.files_lock.release(held);
            var fd = from;
            while (fd < @min(p.files.len, limit)) : (fd += 1) {
                if (p.files[fd] != null) continue;
                p.files[fd] = of;
                p.fd_info[fd] = info;
                return fd;
            }
            break :blk p.files.len;
        };
        // None free in the table as it is: a longer one, if the limit
        // allows, and again (another thread may take what was added).
        const need = @max(len, from) + 1;
        if (need > limit or !proc.growFiles(p, need)) return null;
    }
}

/// `dup` and `fcntl(F_DUPFD)`: a second descriptor for what `fd` refers
/// to, the lowest free one that is at least `from`. Both share the file
/// and its offset. `EBADF`, `EINVAL` (no such descriptor number), `EMFILE`.
fn sysDup(fd: u64, from: u64, cloexec: bool) u64 {
    const p = thread.current().process orelse return err(.BADF);
    if (from >= @min(proc.MAX_FILES, p.limits.max_files)) return err(.INVAL);
    const of = getFileAny(fd) orelse return err(.BADF);
    // The reference from `getFile` becomes the new descriptor's; the
    // rights go with it.
    return installFileWith(p, of, @intCast(from), .{ .cloexec = cloexec, .rights = rightsOf(fd) }) orelse {
        putFile(of);
        return err(.MFILE);
    };
}

/// `dup2` and `dup3`: make `new` refer to what `old` does, closing what
/// `new` referred to. With `same_is_error`, `old == new` is `EINVAL`
/// (`dup3`); otherwise it does nothing and returns `new` (`dup2`).
fn sysDup2(old: u64, new: u64, same_is_error: bool, cloexec: bool) u64 {
    const p = thread.current().process orelse return err(.BADF);
    const of = getFileAny(old) orelse return err(.BADF);
    const rights = rightsOf(old);
    if (new >= @min(proc.MAX_FILES, p.limits.max_files)) {
        putFile(of);
        return err(.BADF);
    }
    if (old == new) {
        putFile(of);
        return if (same_is_error) err(.INVAL) else new;
    }
    // The table only ever grows, so once it is long enough it stays so.
    if (!proc.growFiles(p, @intCast(new + 1))) {
        putFile(of);
        return err(.NOMEM);
    }
    const replaced = blk: {
        const held = p.files_lock.acquire();
        defer p.files_lock.release(held);
        const at = nospec.index(new, p.files.len);
        const before = p.files[at];
        p.files[at] = of; // with the reference from `getFile`
        p.fd_info[at] = .{ .cloexec = cloexec, .rights = rights };
        break :blk before;
    };
    if (replaced) |r| {
        proc.descriptorClosed(p, r);
        putFile(r);
    }
    return new;
}

/// Read up to `len` bytes of the open file `of` from `offset` into the
/// user buffer at `ptr`. Returns the number of bytes read, short if a
/// later part of the buffer cannot be written, or `EFAULT` if none could;
/// `EIO` if the file's device fails (or its filesystem finds it damaged)
/// before anything was read, else what was read before that.
///
/// A file whose pages the page cache has (`vfs.Ops.read_user`) is copied
/// from them straight into the buffer, as Linux's `filemap_read` copies:
/// no buffer of the kernel's between, which cost a second copy and, for
/// more than 256 bytes, a block of the heap (a cached 64 KiB `read` took
/// 4.5 to 4.9 times Linux's time so, measured 2026-12-01). That copy
/// resolves no fault (it is made deep in a filesystem): a page of the
/// buffer that is not there yet stops it, and the rest of that page goes
/// through a buffer here (`readThrough`), whose copy brings the page in,
/// or finds it bad; then the copy goes on from the next.
fn readAt(of: *OpenFile, offset: u64, ptr: u64, len: u64) u64 {
    if (!user_range.valid(ptr, len)) return err(.FAULT);
    if (of.node.ops.read_user == null) return readThrough(of, offset, ptr, len);
    var done: u64 = 0;
    while (done < len) {
        const r = vfs.readUser(&of.node, offset + done, ptr + done, @intCast(len - done)) catch |e| {
            if (done == 0) return vfsError(e);
            break;
        };
        done += r.n;
        if (!r.stopped) break; // all of it, or the end of the file
        const addr = ptr + done;
        const piece = @min(len - done, pmm.PAGE_SIZE - addr % pmm.PAGE_SIZE);
        const n = readThrough(of, offset + done, addr, piece);
        if (abi.isError(n)) return if (done == 0) n else done;
        done += n;
        if (n < piece) break; // the end of the file, or a bad page
    }
    return done;
}

/// `readAt` through a buffer of the kernel's: what the filesystem reads
/// into it is then copied to the program, a fault in that copy handled
/// as any (the page brought in, or `EFAULT`).
fn readThrough(of: *OpenFile, offset: u64, ptr: u64, len: u64) u64 {
    var chunk: [CHUNK]u8 = undefined;
    const bounce = Bounce.of(&of.node, len, &chunk);
    defer bounce.deinit();
    var done: u64 = 0;
    var faulted = false;
    while (done < len) {
        const want: usize = @intCast(@min(bounce.buf.len, len - done));
        const n = vfs.readChecked(&of.node, offset + done, bounce.buf[0..want]) catch |e| {
            if (done == 0) return vfsError(e);
            break;
        };
        if (n == 0) break; // end of file
        uaccess.copyToUser(ptr + done, bounce.buf[0..n]) catch {
            faulted = true;
            break;
        };
        done += n;
    }
    if (faulted and done == 0) return err(.FAULT);
    return done;
}

/// `read`: read up to `count` bytes from descriptor `fd` into the user
/// buffer at `ptr`, advancing the file offset by what was read. Returns the
/// number of bytes read (0 at end of file), which is short if a later part
/// of the buffer cannot be written; `EBADF` if `fd` is not an open file
/// or not open for reading; `EFAULT` if nothing could
/// be stored. On `EFAULT` the offset is unchanged.
fn sysRead(fd: u64, ptr: u64, count: u64) u64 {
    const of = getFileWith(fd, "read") orelse return badFd(fd);
    defer putFile(of);
    switch (of.kind) {
        .file => if (!of.readable) return err(.BADF),
        .pipe_read, .pipe_both => return pipeRead(of, ptr, @min(count, abi.MAX_RW_COUNT)),
        .null_device => return 0,
        .zero_device, .full_device => return zeroRead(ptr, count),
        .random_device => return sysGetRandom(ptr, count),
        .directory => return err(.ISDIR),
        .eventfd => return eventFdRead(of, ptr, count),
        .signalfd => return signalfdRead(of, ptr, count),
        .inotify => return inotifyRead(of, ptr, count),
        .timerfd => return timerfdRead(of, ptr, count),
        .socket => return socketRecv(of, ptr, count, 0),
        .epoll, .pidfd, .sync_file, .syncobj, .served => return err(.INVAL),
        .drm => return kdrm.read(of.drm, ptr, count, nonblocking(of)),
        .pcidev => return kpcidev.read(of.pcidev, ptr, count, nonblocking(of)),
        .console => return consoleRead(of, ptr, @min(count, abi.MAX_RW_COUNT)),
        .pty_master, .pty_slave => return ptyRead(of, ptr, @min(count, abi.MAX_RW_COUNT)),
        .input => return if (of.readable) kevdev.read(of.input, ptr, count, nonblocking(of)) else err(.BADF),
        .pipe_write, .path => return err(.BADF),
    }
    const start = open_file.getOffset(of);
    const done = readAt(of, start, ptr, @min(count, abi.MAX_RW_COUNT));
    if (abi.isError(done)) return done;
    // Two threads (or processes) reading one open file at once each get
    // data, and the offset moves by both amounts; which of them gets which
    // part is not defined, as on Linux.
    _ = open_file.advance(of, done);
    return done;
}

/// `pread64`: `read` from `offset`, leaving the file's own offset alone.
fn sysPread(fd: u64, ptr: u64, count: u64, offset: u64) u64 {
    const of = getFileWith(fd, "read") orelse return badFd(fd);
    defer putFile(of);
    if (of.kind != .file) return err(.SPIPE);
    if (!of.readable) return err(.BADF);
    if (offset > std.math.maxInt(i64)) return err(.INVAL);
    return readAt(of, offset, ptr, @min(count, abi.MAX_RW_COUNT));
}

/// `lseek`: move the offset of the open file `fd` and return it. `ESPIPE`
/// for the standard streams, `EINVAL` for a position before the start or
/// an unknown `whence`.
fn sysLseek(fd: u64, offset: u64, whence: u64) u64 {
    if (lacks(fd, "seek")) return err(.PERM);
    const of = getFile(fd) orelse return badFd(fd);
    defer putFile(of);
    if (of.kind == .directory) {
        // A listing can be started again, and that is all.
        if (whence != abi.SEEK.SET or offset != 0) return err(.INVAL);
        open_file.setOffset(of, 0);
        return 0;
    }
    if (of.kind != .file) return err(.SPIPE);
    // The size is asked for before the lock is taken: a filesystem may
    // sleep to answer.
    const end: i64 = if (whence == abi.SEEK.END) @intCast(vfs.sizeOf(&of.node)) else 0;
    if (whence != abi.SEEK.SET and whence != abi.SEEK.CUR and whence != abi.SEEK.END) return err(.INVAL);
    // From the current offset: compared and swapped, so that a read or
    // seek through another descriptor meanwhile is not lost.
    var current = open_file.getOffset(of);
    while (true) {
        const base: i64 = switch (whence) {
            abi.SEEK.SET => 0,
            abi.SEEK.CUR => @intCast(current),
            else => end,
        };
        const new = std.math.add(i64, base, @bitCast(offset)) catch return err(.INVAL);
        if (new < 0) return err(.INVAL);
        current = @cmpxchgWeak(u64, &of.offset, current, @intCast(new), .monotonic, .monotonic) orelse return @intCast(new);
    }
}

/// `fstat`: what kind of thing `fd` is and, for a file, how large. The
/// standard streams are character devices.
/// What a path names.
const Named = union(enum) {
    /// Nothing.
    none,
    file,
    directory,
    /// A symbolic link to the program the calling process runs
    /// (`/proc/<pid>/exe` of its own: `fs/proc.zig`), which opens, runs
    /// and is `stat`ed as that program, view or not, and is read
    /// (`readlink`) as the view shows it.
    exe_link,
    /// A symbolic link of a filesystem, not followed (the path came from
    /// `Path.fromNoFollow`): what it points to is `vfs.readLink`'s.
    symlink,
    /// A text file made when it is opened (`procfs.zig`): a file of
    /// `/proc` or `/sys` by its handle there (`proc_fs.openedOf`), or
    /// `/etc/resolv.conf` (numbered by its path: `ino` and `dev` 0).
    generated: Generated,
    /// A device node, by its type and number (`devices.zig`), whatever
    /// its name and filesystem: what opens is the device of the number.
    node: devices.Node,
    /// A FIFO (named pipe), by its word (`fifo.zig`, `devices.Special`).
    fifo: u64,
    /// A Unix-domain socket's name (`unix.zig`), by its word. The
    /// filesystem keeps it as it keeps a FIFO's, a name and a word.
    socket: u64,
};

/// What a generated file is (`proc_fs.Opened`): the text, about which
/// process (0: the caller, for the machine's), its inode number and
/// device.
const Generated = @FieldType(proc_fs.Opened, "text");

/// What `path` (absolute) names, without following a link at its end: by
/// what its filesystem says (the files of `/proc` and `/sys` by their
/// handles there: `fs/proc.zig`, `fs/sysfs.zig`).
fn named(path: []const u8) Named {
    return namedBy(path, null);
}

/// `named` of a path a program gave, by what its walk found
/// (`Path.walked`): the filesystem is not asked again. For the first look
/// at the path in a call.
fn namedWalked(given: *const Path) Named {
    return namedBy(given.text, &given.walked);
}

fn namedBy(path: []const u8, walked: ?*const vfs.Walked) Named {
    // What the filesystem has there, asked once (through the cache of
    // names): a link, a special file (a FIFO, a socket's name, a device
    // node), a file (one the kernel makes when it is opened: by its
    // handle) or a directory.
    const fs_kind = if (walked) |w| vfs.kindOfWalked(path, w) else vfs.kindOf(path);
    switch (fs_kind.kind) {
        .symlink => return .symlink,
        .fifo => {
            const s = Special.of(fs_kind.fifo);
            return switch (s.kind()) {
                .fifo => .{ .fifo = s.word },
                .socket => .{ .socket = s.word },
                .char, .block => .{ .node = s.asNode().? },
            };
        },
        .file => {
            if (!fs_kind.generated) return .file;
            return switch (proc_fs.openedOf(fs_kind.handle) orelse return .none) {
                .exe => .exe_link,
                .text => |t| .{ .generated = t },
            };
        },
        else => {},
    }
    // The resolver's configuration, unless the filesystem has a file of
    // its own there: made from what the network was told (`procfs.zig`).
    if (std.mem.eql(u8, path, "/etc/resolv.conf")) return .{ .generated = .{ .file = .resolv_conf, .ino = 0, .dev = 0 } };
    return if (fs_kind.kind == .directory or fs_kind.mount_below) .directory else .none;
}

/// Whether a name that is to be made is taken: by anything but the
/// resolver's configuration the kernel stands in with where the
/// filesystem has none, which gives way to a real file or a link
/// (`open` with `O_CREAT`, `symlink`, `link`, `rename` onto it).
fn nameTaken(what: Named) bool {
    return switch (what) {
        .none => false,
        .generated => |g| g.file != .resolv_conf,
        else => true,
    };
}

/// The error for `path` (absolute), which names nothing: `ENOTDIR` if a
/// directory it goes through is a file (`/etc/motd/x`), `ENOENT`
/// otherwise, as on Linux -- from where the walk of `path` stopped
/// (`Walked.notdir`), or, with no walk, by looking at the directories
/// above.
fn missing(path: []const u8, walked: ?*const vfs.Walked) u64 {
    // Where the walk stopped: a name above the last that is not a
    // directory is what makes it `ENOTDIR` rather than `ENOENT`. The
    // walk has looked at every name above it, so its answer is the
    // error; with no walk, the directories above are looked at, as
    // before.
    if (walked) |w| return if (w.notdir) err(.NOTDIR) else err(.NOENT);
    var end: usize = 1;
    while (std.mem.indexOfScalarPos(u8, path, end, '/')) |slash| : (end = slash + 1) {
        if (slash <= 1) continue;
        switch (named(path[0..slash])) {
            .none => return err(.NOENT),
            .directory => {},
            else => return err(.NOTDIR),
        }
    }
    return err(.NOENT);
}

/// The file `path` names, following the link if it is one. Null if it
/// names nothing or a directory. The node holds the file: `vfs.release`.
fn fileAt(path: []const u8) ?vfs.Node {
    return switch (named(path)) {
        .file => vfs.lookup(path), // null if it was removed just now
        .exe_link => vfs.lookup(thread.current().process.?.name),
        .none, .directory, .generated, .node, .symlink, .fifo, .socket => null,
    };
}

/// What `stat` says about a directory: its mount's device; its
/// filesystem's inode number, or one made of its path (`pathIno`). What
/// the walk of `path` found (`walked`), by its handle where the
/// filesystem can give it (`vfs.metaAtWalked` and friends), else by the
/// path.
fn directoryStat(path: []const u8, walked: ?*const vfs.Walked) abi.Stat {
    var st: abi.Stat = .{};
    st.nlink = 2;
    // All of it where the filesystem keeps it for directories (one on a
    // disk, `/proc`), asked once.
    var m: vfs.Meta = undefined;
    if (vfs.metaAtWalked(path, walked, &m)) {
        st.mode = abi.S.IFDIR;
        metaStat(&st, &m);
    } else directoryStatKept(path, walked, &st);
    if (st.ino == 0) st.ino = pathIno(path, "");
    return st;
}

/// `directoryStat` of a directory whose filesystem keeps no metadata for
/// it: its own bits where they are kept (`/tmp`), else those of what
/// cannot be changed.
noinline fn directoryStatKept(path: []const u8, walked: ?*const vfs.Walked, st: *abi.Stat) void {
    st.mode = abi.S.IFDIR | @as(u32, vfs.modeOfWalked(path, walked) orelse 0o555);
    if (vfs.ownerOfWalked(path, walked)) |o| {
        st.uid = o[0];
        st.gid = o[1];
    }
    st.dev = vfs.devAtWalked(path, walked);
}

/// An inode number for what its filesystem numbers not (a directory,
/// link or FIFO of a filesystem in memory, a file of `/proc`): a hash of
/// its path, `dir` and `name` joined (`name` empty: `dir` alone), so that
/// `stat` and a listing (`getdents64`) give the same; never 0. Below
/// 2^56, as every inode number here is (a lower layer's, `overlay.inoIn`,
/// then has the layer above): far from the kernel's addresses, so that no
/// number of a path can be taken for one (`/test/inodes` looks). (FNV-1a:
/// the standard library's hashes take kilobytes of stack unoptimized.)
fn pathIno(dir: []const u8, name: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (dir) |c| h = (h ^ c) *% 0x100000001b3;
    if (name.len != 0) {
        if (dir.len != 1) h = (h ^ '/') *% 0x100000001b3;
        for (name) |c| h = (h ^ c) *% 0x100000001b3;
    }
    return h >> 8 | 1;
}

/// Fill in `st` what `m` says: owner, times, links, an inode number, the
/// mount's device.
fn metaStat(st: *abi.Stat, m: *const vfs.Meta) void {
    st.mode = (st.mode & abi.S.IFMT) | m.mode;
    st.uid = m.uid;
    st.gid = m.gid;
    st.atime = timeSpecOf(m.atime);
    st.mtime = timeSpecOf(m.mtime);
    st.ctime = timeSpecOf(m.ctime);
    st.nlink = m.nlink;
    if (m.ino != 0) st.ino = m.ino;
    if (m.dev != 0) st.dev = m.dev;
}

/// What `stat` says about the text file `g` at `path` (`/proc`, `/sys`):
/// a file of no length, as on Linux, since its text does not exist until
/// it is opened; numbered by its handle, on its filesystem's device.
/// (`/etc/resolv.conf`, made so too, by its path, on the mount it is in.)
fn generatedStat(g: *const Generated, path: []const u8) abi.Stat {
    var st: abi.Stat = .{};
    st.mode = abi.S.IFREG | 0o444;
    st.dev = if (g.dev != 0) g.dev else vfs.devAt(path);
    st.ino = if (g.ino != 0) g.ino else pathIno(path, "");
    st.nlink = 1;
    // Its bits and owner as its filesystem says them (a process's files
    // its effective user's: `proc_fs.metaOf`).
    var m: vfs.Meta = undefined;
    if (g.dev != 0 and vfs.metaAt(path, &m)) {
        st.mode = abi.S.IFREG | @as(u32, m.mode & 0o7777);
        st.uid = m.uid;
        st.gid = m.gid;
    }
    return st;
}

/// What `stat` says about the device node `node` at `path`: its type and
/// number, and what its filesystem keeps of it (mode, owner, and an
/// inode number where it keeps one: devpts's, myfs's), else numbered by
/// its path; on its mount's device.
noinline fn statNodeInto(path: []const u8, walked: ?*const vfs.Walked, node: devices.Node, out: *abi.Stat) void {
    out.* = .{};
    const kind: u32 = if (node.type == .block) abi.S.IFBLK else abi.S.IFCHR;
    out.mode = kind | @as(u32, vfs.modeOfWalked(path, walked) orelse 0o600);
    if (vfs.ownerOfWalked(path, walked)) |o| {
        out.uid = o[0];
        out.gid = o[1];
    }
    out.rdev = node.rdev;
    out.dev = vfs.devAtWalked(path, walked);
    out.ino = pathIno(path, "");
    out.nlink = 1;
    out.blksize = 4096;
    var m: vfs.Meta = undefined;
    if (vfs.metaAtWalked(path, walked, &m)) metaStat(out, &m);
}

/// What `fstat` says of a device opened by its node (`openNode`): what
/// `stat` said of the node then (`OpenFile.device`).
fn deviceStat(d: *const open_file.DeviceNode) abi.Stat {
    var st: abi.Stat = .{};
    st.mode = d.mode;
    st.rdev = d.rdev;
    st.dev = d.dev;
    st.ino = d.ino;
    st.uid = d.uid;
    st.gid = d.gid;
    st.nlink = 1;
    st.blksize = 4096;
    return st;
}

/// What `fstat` says about a block device opened otherwise than by a
/// node: a block device of its number, with the size Linux gives one
/// (none: its size is asked with `BLKGETSIZE64`) and its preferred block.
noinline fn blockStat(d: *const blk_device.Device) abi.Stat {
    var st: abi.Stat = .{};
    st.mode = abi.S.IFBLK | devices.BLOCK_MODE;
    st.rdev = devnode.number(d);
    st.dev = devtmpfs.DEV;
    st.ino = devnode.ino(d);
    st.nlink = 1;
    st.blksize = 4096;
    return st;
}

/// A master end of a pseudo-terminal opened otherwise than by a node:
/// `/dev/ptmx`'s number, Linux's 5, 2.
fn ptmxStat() abi.Stat {
    var st: abi.Stat = .{};
    st.mode = abi.S.IFCHR | 0o666;
    st.rdev = devices.standardOf(.ptmx).rdev();
    st.dev = devtmpfs.DEV;
    st.blksize = 1024;
    return st;
}

/// A slave end of pseudo-terminal `index`, as `stat` of its node in
/// `/dev/pts` says (`fs/devpts.zig`; glibc's `ttyname` compares the two):
/// major 136, its number as the minor, as on Linux; its maker's, mode
/// 0620; devpts's device and inode number.
fn ptsStat(index: u32, uid: u32, gid: u32, mode: u16) abi.Stat {
    var st: abi.Stat = .{};
    st.mode = abi.S.IFCHR | @as(u32, mode);
    st.rdev = devices.makedev(devices.PTS_MAJOR, index);
    st.dev = devpts.DEV;
    st.ino = index + 3; // devpts's numbering: 1 is the root, 2 ptmx
    st.uid = uid;
    st.gid = gid;
    st.nlink = 1;
    st.blksize = 1024;
    return st;
}

/// What `stat` says about a file of the filesystem, in `st`.
fn fileStat(node: *const vfs.Node, st: *abi.Stat) void {
    const size = vfs.sizeOf(node);
    if (vfs.metaOf(node)) |m| {
        statOfMeta(size, &m, st);
        // Two files are the same file if these two are equal: a dynamic
        // loader tells by them whether it has a library already.
        st.dev = devOfNode(node);
        st.ino = vfs.inoOf(node);
        return;
    }
    st.* = .{};
    st.mode = abi.S.IFREG | @as(u32, vfs.modeOfNode(node) orelse if (vfs.isWritable(node)) 0o644 else 0o555);
    st.size = @intCast(size);
    // Blocks of 512 bytes the file takes, as Linux counts them: whole
    // blocks of the filesystem's (here, its 4 KiB page), none when empty.
    st.blocks = @intCast(if (size == 0) 0 else (size + 4095) / 4096 * 8);
    st.blksize = 4096;
    st.nlink = 1;
    // Two files are the same file if these two are equal: a dynamic
    // loader tells by them whether it has a library already.
    st.dev = devOfNode(node);
    st.ino = vfs.inoOf(node);
    // The times of the image are when the system started.
    const boot: i64 = @intCast(kclock.bootWallNanos());
    st.atime = timeSpecOf(boot);
    st.mtime = st.atime;
    st.ctime = st.atime;
}

/// The device a file's node is on: its mount's (`vfs.Node.dev`), or for
/// a file of no mount (a memory file's) an anonymous device of its own,
/// 0:1, which no mount is.
fn devOfNode(node: *const vfs.Node) u64 {
    return if (node.dev != 0) node.dev else 1;
}

/// `stat` of a file whose filesystem keeps its metadata (`m`, with its
/// permission bits, inode number and the mount's device) and is `size`
/// bytes.
fn statOfMeta(size: u64, m: *const vfs.Meta, st: *abi.Stat) void {
    st.* = .{};
    st.mode = abi.S.IFREG | @as(u32, m.mode);
    st.size = @intCast(size);
    st.blocks = @intCast(if (size == 0) 0 else (size + 4095) / 4096 * 8); // as `fileStat`
    st.blksize = 4096;
    st.dev = m.dev;
    st.ino = m.ino;
    st.uid = m.uid;
    st.gid = m.gid;
    st.atime = timeSpecOf(m.atime);
    st.mtime = timeSpecOf(m.mtime);
    st.ctime = timeSpecOf(m.ctime);
    st.nlink = m.nlink;
}

fn timeSpecOf(ns: i64) abi.TimeSpec {
    return .{ .sec = @divFloor(ns, 1_000_000_000), .nsec = @mod(ns, 1_000_000_000) };
}

/// `fallocate`: make room for `[offset, offset + len)` of a file open for
/// writing. Files take memory (in memory) or blocks (on myfs) as they are
/// written, and no room is reserved, so this only makes the file at least
/// that long (mode 0), or nothing (`FALLOC_FL_KEEP_SIZE`). `EOPNOTSUPP` for punching holes and the other
/// modes, `EBADF`, `ESPIPE` for a pipe, `EINVAL`, `EFBIG`.
fn sysFallocate(fd: u64, mode: u64, offset: u64, len: u64) u64 {
    if (lacks(fd, "attrs")) return err(.PERM);
    const KEEP_SIZE = 0x01;
    const of = getFile(fd) orelse return badFd(fd);
    defer putFile(of);
    if (of.kind == .pipe_read or of.kind == .pipe_write or of.kind == .pipe_both) return err(.SPIPE);
    if (of.kind != .file or !of.writable) return err(.BADF);
    if (len == 0 or offset > std.math.maxInt(i64) or len > std.math.maxInt(i64)) return err(.INVAL);
    if (mode & ~@as(u64, KEEP_SIZE) != 0) return err(.OPNOTSUPP);
    const end = std.math.add(u64, offset, len) catch return err(.FBIG);
    if (mode & KEEP_SIZE == 0) if (growthLimited(&of.node, end)) |e| return e;
    if (removePrivs(&of.node)) |e| return e;
    if (mode & KEEP_SIZE != 0) return 0;
    if (end > vfs.sizeOf(&of.node)) vfs.truncate(&of.node, end) catch |e| return vfsError(e);
    return 0;
}

/// `posix_fadvise` (`fadvise64`): advice on how a file will be read,
/// checked and taken (it changes nothing: files are in memory). `EINVAL`
/// for unknown advice, `ESPIPE` for a pipe, `EBADF`.
fn sysFadvise(fd: u64, advice: u64) u64 {
    const of = getFile(fd) orelse return badFd(fd);
    defer putFile(of);
    if (of.kind == .pipe_read or of.kind == .pipe_write or of.kind == .pipe_both) return err(.SPIPE);
    return if (advice <= 5) 0 else err(.INVAL); // NORMAL, RANDOM, SEQUENTIAL, WILLNEED, DONTNEED, NOREUSE
}

/// `sync_file_range`: the pages of a part of a file sent on their way to
/// the medium, which `dpkg` asks for every file it unpacks, before the
/// `fsync` that makes them safe. `SYNC_FILE_RANGE_WRITE` with
/// `SYNC_FILE_RANGE_WAIT_AFTER` writes what the file has in the cache
/// and waits for it (the whole file, not the range alone: more than was
/// asked, never less). `SYNC_FILE_RANGE_WRITE` alone starts nothing
/// here: the cache writes back by its own clock and thresholds
/// (`docs/persistence.md`), and the call promises nothing a program
/// could see. As on Linux it says nothing of the file's length or where
/// its blocks are: only `fsync` does. `EINVAL` for other flags, a
/// negative offset or length or a range past what an offset can be,
/// `ESPIPE` for what is no file, directory or disk, `EBADF`.
fn sysSyncFileRange(fd: u64, offset: u64, nbytes: u64, flags: u64) u64 {
    if (flags & ~@as(u64, abi.SYNC_FILE_RANGE.WAIT_BEFORE | abi.SYNC_FILE_RANGE.WRITE | abi.SYNC_FILE_RANGE.WAIT_AFTER) != 0) return err(.INVAL);
    const from: i64 = @bitCast(offset);
    const len: i64 = @bitCast(nbytes);
    if (from < 0 or len < 0 or from > std.math.maxInt(i64) - len) return err(.INVAL);
    const of = getFile(fd) orelse return badFd(fd);
    defer putFile(of);
    switch (of.kind) {
        .file => {},
        .directory => return 0,
        else => return err(.SPIPE),
    }
    const both = abi.SYNC_FILE_RANGE.WRITE | abi.SYNC_FILE_RANGE.WAIT_AFTER;
    if (flags & both == both) vfs.sync(&of.node, true) catch |e| return vfsError(e);
    return 0;
}

/// The extended-attribute calls (`setxattr`, `getxattr`, `listxattr`,
/// `removexattr`, and their `l` and `f` forms): no filesystem here keeps
/// extended attributes, and each answers as Linux does for such a one
/// (FAT, say): a list is empty (0), and an attribute can be neither
/// read, set nor removed (`EOPNOTSUPP`), which `ls -l`, `cp -a`, `tar`
/// and `dpkg` take as "none here". What is named is looked up first:
/// `ENOENT`, `ENOTDIR`, `EBADF`; an attribute's name must be 1 to 255
/// bytes (`ERANGE`), `EFAULT`; `EINVAL` for flags of `setxattr` other
/// than `XATTR_CREATE` and `XATTR_REPLACE`.
fn sysXattr(number: u64, f: *const arch.Frame) u64 {
    const Op = enum { set, get, list, remove };
    const op: Op, const target: enum { path, link, fd } = switch (number) {
        Sys.setxattr => .{ .set, .path },
        Sys.lsetxattr => .{ .set, .link },
        Sys.fsetxattr => .{ .set, .fd },
        Sys.getxattr => .{ .get, .path },
        Sys.lgetxattr => .{ .get, .link },
        Sys.fgetxattr => .{ .get, .fd },
        Sys.listxattr => .{ .list, .path },
        Sys.llistxattr => .{ .list, .link },
        Sys.flistxattr => .{ .list, .fd },
        Sys.removexattr => .{ .remove, .path },
        Sys.lremovexattr => .{ .remove, .link },
        Sys.fremovexattr => .{ .remove, .fd },
        else => unreachable,
    };
    // Whether what is named is under a read-only mount: a change is
    // `EROFS` there (Linux's `mnt_want_write`, after the lookup and the
    // name).
    var read_only = false;
    if (target == .fd) {
        const of = getFile(f.rdi) orelse return badFd(f.rdi);
        defer putFile(of);
        if (op == .set or op == .remove) read_only = xattrFdReadOnly(of);
    } else {
        const e = xattrNamed(f.rdi, target == .path, &read_only);
        if (e != 0) return e;
    }
    if (op == .list) return 0;
    // The attribute's name: 1 to 255 bytes (`XATTR_NAME_MAX`).
    var name: [abi.XATTR.NAME_MAX + 1]u8 = undefined;
    const len = uaccess.copyStringFromUser(&name, f.rsi) catch |e| return err(if (e == error.Fault) .FAULT else .RANGE);
    if (len == 0) return err(.RANGE);
    if (op == .set and f.r8 & ~@as(u64, abi.XATTR.CREATE | abi.XATTR.REPLACE) != 0) return err(.INVAL);
    if (read_only and (op == .set or op == .remove)) return err(.ROFS);
    return err(.OPNOTSUPP);
}

/// Whether the path at `path_ptr` names something (links followed if
/// `follow`): 0, or the error; and whether its mount is read-only, into
/// `read_only`.
noinline fn xattrNamed(path_ptr: u64, follow: bool, read_only: *bool) u64 {
    var given = switch (Path.fromFollowing(CWD, path_ptr, follow)) {
        .path => |p| p,
        .fail => |e| return e,
    };
    defer given.deinit();
    if (namedTry(&given, true) == .none) return missing(given.text, answerOf(&given, true));
    read_only.* = vfs.mountFlagsWalked(given.text, &given.walked).read_only;
    return 0;
}

/// Whether the open file `of` (a file's, a directory's) is of a
/// read-only mount, for the `f` forms of the calls that change
/// extended attributes.
noinline fn xattrFdReadOnly(of: *OpenFile) bool {
    if (of.kind == .file) return vfs.mountFlagsOf(of.mount).read_only;
    const d = of.dir orelse return false;
    const dir = DirText.of(d) orelse return false;
    defer dir.deinit();
    return !dir.gone and vfs.mountFlagsAt(dir.text).read_only;
}

/// Write `data` from the kernel to `of` (a file at `at`, or its offset; a
/// pipe; the console; /dev/null): what `sendfile` and `copy_file_range`
/// write with. Returns the bytes written or an error value.
fn writeKernel(of: *OpenFile, data: []const u8, at: ?u64) u64 {
    switch (of.kind) {
        .file => {
            if (!of.writable) return err(.BADF);
            const offset = at orelse if (of.append) vfs.sizeOf(&of.node) else open_file.getOffset(of);
            const len = sizeLimited(of, offset, data.len);
            if (abi.isError(len)) return len;
            if (len != 0) if (removePrivs(&of.node)) |e| return e;
            const n = vfs.write(&of.node, offset, data[0..@intCast(len)]) catch |e| return vfsError(e);
            if (at == null) open_file.setOffset(of, offset + n);
            if (n != 0 and of.path.len != 0) kinotify.notify(of.path, kinotify.IN.MODIFY, 0, false);
            return n;
        },
        .pipe_write, .pipe_both => return switch (kpipe.write(of.pipe, data, nonblocking(of), true)) {
            .bytes => |n| n,
            .again => err(.AGAIN),
            .broken => blk: {
                const me = thread.current();
                _ = proc.withThread(me.process.?, me.id, signal.sendThreadLocked, 13); // SIGPIPE
                break :blk err(.PIPE);
            },
            .killed => err(.INTR),
        },
        .console => {
            root.print("{s}", .{data});
            return data.len;
        },
        .null_device => return data.len,
        .socket => return socketSendKernel(of, data),
        .pty_master, .pty_slave => return ptyWriteKernel(of, data),
        else => return err(.BADF),
    }
}

/// `data`, which is the kernel's, sent on the socket `of` as `write`
/// sends a program's: all of it on a stream that waits (until the
/// socket's send timeout, if it has one), what there is room for on one
/// that does not; one datagram on a datagram socket. A connection whose
/// peer is gone is `EPIPE` and `SIGPIPE`. Netlink takes requests, not
/// files: `EINVAL`.
noinline fn socketSendKernel(of: *OpenFile, data: []const u8) u64 {
    if (of.socket.netlink != null or of.socket.packet != null) return err(.INVAL);
    if (of.socket.unix) |u| {
        if (u.kind == .dgram and data.len > kunix.DGRAM_MAX) return err(.MSGSIZE);
    }
    const deadline = socketDeadline(of, 0, of.socket.send_timeout_ms);
    const nonblock = nonblocking(of) or deadline != null;
    var done: usize = 0;
    while (true) {
        switch (ksocket.send(of.socket, data[done..], nonblock)) {
            .n => |n| done += n,
            .err => |e| if (e != .AGAIN or deadline == null) {
                if (done != 0) return done;
                if (e == .PIPE) {
                    const me = thread.current();
                    _ = proc.withThread(me.process.?, me.id, signal.sendThreadLocked, 13); // SIGPIPE
                }
                return err(e);
            },
        }
        if (done >= data.len or sendsDatagrams(of)) return done;
        // No more room: a socket that does not wait says what went; one
        // with a timeout waits for room until then.
        const until = deadline orelse return done;
        if (socketWaitUntil(of, abi.POLL.OUT, until)) |x| return if (done != 0) done else x;
    }
}

/// `sendfile`: copy up to `count` bytes from the file `in_fd` (from its
/// offset, which moves; or from `*offset_ptr`, which moves instead) to
/// `out_fd` (a file, a pipe, a socket, the console), in the kernel. Returns the
/// bytes copied. `EINVAL` if `in_fd` is not a file, `EBADF`, `EFAULT`.
fn sysSendfile(out_fd: u64, in_fd: u64, offset_ptr: u64, count: u64) u64 {
    if (lacks(in_fd, "read") or lacks(out_fd, "write")) return err(.BADF);
    const in = getFile(in_fd) orelse return badFd(in_fd);
    defer putFile(in);
    const out = getFile(out_fd) orelse return badFd(out_fd);
    defer putFile(out);
    if (in.kind != .file or !in.readable) return err(.INVAL);
    var offset: u64 = if (offset_ptr != 0) fromUser(u64, offset_ptr) orelse return err(.FAULT) else open_file.getOffset(in);
    const total = @min(count, abi.MAX_RW_COUNT);
    // In pieces of 16 KiB from the heap (a web server's file to a socket
    // went 256 bytes at a time otherwise, each a segment's worth of work);
    // from the stack's small one if there is no memory for that.
    var small: [CHUNK]u8 = undefined;
    const piece: ?[]u8 = if (total > CHUNK) heap.allocator.alloc(u8, @intCast(@min(total, SOCKET_PIECE))) catch null else null;
    defer if (piece) |p| heap.allocator.free(p);
    const chunk: []u8 = piece orelse &small;
    var done: u64 = 0;
    while (done < total) {
        const n = vfs.read(&in.node, offset, chunk[0..@intCast(@min(chunk.len, total - done))]);
        if (n == 0) break;
        const w = writeKernel(out, chunk[0..n], null);
        if (abi.isError(w)) {
            if (done == 0) return w;
            break;
        }
        done += w;
        offset += w;
        if (w < n) break;
    }
    if (offset_ptr != 0) {
        if (!toUser(offset_ptr, offset)) return err(.FAULT);
    } else open_file.setOffset(in, offset);
    return done;
}

/// `copy_file_range`: copy up to `len` bytes from one file to another in
/// the kernel, each from its offset (which moves) or from the offset
/// given (which moves instead). `flags` must be 0. `EINVAL` for a pipe
/// or the same file with ranges that overlap, `EBADF`, `EFAULT`.
fn sysCopyFileRange(in_fd: u64, off_in_ptr: u64, out_fd: u64, off_out_ptr: u64, len: u64, flags: u64) u64 {
    if (lacks(in_fd, "read") or lacks(out_fd, "write")) return err(.BADF);
    if (flags != 0) return err(.INVAL);
    const in = getFile(in_fd) orelse return badFd(in_fd);
    defer putFile(in);
    const out = getFile(out_fd) orelse return badFd(out_fd);
    defer putFile(out);
    if (in.kind != .file or out.kind != .file) return err(.INVAL);
    if (!in.readable or !out.writable) return err(.BADF);
    if (out.append) return err(.BADF);
    var off_in: u64 = if (off_in_ptr != 0) fromUser(u64, off_in_ptr) orelse return err(.FAULT) else open_file.getOffset(in);
    var off_out: u64 = if (off_out_ptr != 0) fromUser(u64, off_out_ptr) orelse return err(.FAULT) else open_file.getOffset(out);
    const total = sizeLimited(out, off_out, @min(len, abi.MAX_RW_COUNT));
    if (abi.isError(total)) return total;
    if (in.node.ctx == out.node.ctx and in.node.ops == out.node.ops and off_in < off_out + total and off_out < off_in + total) return err(.INVAL);
    if (total != 0) if (removePrivs(&out.node)) |e| return e;
    var chunk: [CHUNK]u8 = undefined;
    var done: u64 = 0;
    while (done < total) {
        const n = vfs.read(&in.node, off_in, chunk[0..@intCast(@min(CHUNK, total - done))]);
        if (n == 0) break;
        const w = vfs.write(&out.node, off_out, chunk[0..n]) catch |e| {
            if (done == 0) return vfsError(e);
            break;
        };
        done += w;
        off_in += w;
        off_out += w;
        if (w < n) break;
    }
    if (off_in_ptr != 0) {
        if (!toUser(off_in_ptr, off_in)) return err(.FAULT);
    } else open_file.setOffset(in, off_in);
    if (off_out_ptr != 0) {
        if (!toUser(off_out_ptr, off_out)) return err(.FAULT);
    } else open_file.setOffset(out, off_out);
    if (done != 0 and out.path.len != 0) kinotify.notify(out.path, kinotify.IN.MODIFY, 0, false);
    return done;
}

/// `symlink` and `symlinkat`: a symbolic link at `path` to `target`,
/// stored as given (it need not exist). `EEXIST`, `ENOENT` or `ENOTDIR`
/// for where it goes, `EROFS` outside `/tmp`, `ENAMETOOLONG`.
fn sysSymlink(target_ptr: u64, dirfd: u64, path_ptr: u64) u64 {
    // On the heap: a path's worth of bytes is too much for a kernel stack.
    const target_buf = heap.allocator.alloc(u8, abi.PATH_MAX) catch return err(.NOMEM);
    defer heap.allocator.free(target_buf);
    const target = target_buf[0 .. uaccess.copyStringFromUser(target_buf, target_ptr) catch |e| return switch (e) {
        error.Fault => err(.FAULT),
        error.TooLong => err(.NAMETOOLONG),
    }];
    if (target.len == 0) return err(.NOENT);
    return madeTries(symlinkTry, .{ target, dirfd, path_ptr });
}

fn symlinkTry(target: []const u8, dirfd: u64, path_ptr: u64) u64 {
    var given = switch (Path.fromNoFollow(dirfd, path_ptr)) {
        .path => |p| p,
        .fail => |e| return e,
    };
    defer given.deinit();
    if (nameTaken(namedWalked(&given))) return err(.EXIST);
    if (makeRefused(given.text, &given.walked)) |e| return e;
    // Its owner the caller's filesystem user and group (a set-group-ID
    // directory's group), as Linux's: whose it is decides who follows it
    // in a sticky directory (`fs.protected_symlinks`).
    const made = madeBy(given.text, &given.walked, 0o777, false, 0o777);
    vfs.symlinkWalked(given.text, &given.walked, target, made.uid, made.gid) catch |e| return changeError(e);
    kinotify.notify(given.text, kinotify.IN.CREATE, 0, false);
    return 0;
}

/// `link` and `linkat`: a second name `new` for the file `old` (a hard
/// link), in the same filesystem (`EXDEV`). `EPERM` for a directory, a
/// FIFO or a device's node; `AT_SYMLINK_FOLLOW` makes a link to what a
/// symbolic link points to (without it, Linux links the link itself:
/// refused here, `EPERM`).
/// `EEXIST`, `ENOENT`, `EROFS`, `EINVAL` for other flags.
fn sysLink(old_dirfd: u64, old_ptr: u64, new_dirfd: u64, new_ptr: u64, flags: u64) u64 {
    return walkedTries(linkTry, .{ old_dirfd, old_ptr, new_dirfd, new_ptr, flags });
}

fn linkTry(old_dirfd: u64, old_ptr: u64, new_dirfd: u64, new_ptr: u64, flags: u64, by_path: bool) u64 {
    if (flags & ~@as(u64, abi.AT_SYMLINK_FOLLOW | abi.AT_EMPTY_PATH) != 0) return err(.INVAL);
    // A link to a file by its descriptor alone: for a thread with
    // `CAP_DAC_READ_SEARCH`, as Linux 6.1's `do_linkat` (`ENOENT`).
    if (flags & abi.AT_EMPTY_PATH != 0 and !kcred.capable(&thread.current().cred, .dac_read_search)) return err(.NOENT);
    if (flags & abi.AT_EMPTY_PATH != 0) {
        const first = fromUser(u8, old_ptr) orelse return err(.FAULT);
        if (first == 0) return linkFd(old_dirfd, new_dirfd, new_ptr, by_path);
    }
    var old = switch (Path.fromFollowing(old_dirfd, old_ptr, flags & abi.AT_SYMLINK_FOLLOW != 0)) {
        .path => |p| p,
        .fail => |e| return e,
    };
    defer old.deinit();
    var new = switch (Path.fromNoFollow(new_dirfd, new_ptr)) {
        .path => |p| p,
        .fail => |e| return e,
    };
    defer new.deinit();
    switch (namedTry(&old, by_path)) {
        .none => return missing(old.text, answerOf(&old, by_path)),
        .file => {},
        .directory, .fifo, .socket, .node, .symlink => return err(.PERM),
        else => return err(.XDEV), // what the kernel itself provides
    }
    if (nameTaken(namedTry(&new, by_path))) return err(.EXIST);
    // Debian's `fs.protected_hardlinks` (`perm.mayLink`), asked before the
    // directory is (Linux's `may_linkat`, then `vfs_link`).
    if (linkRefused(old.text, answerOf(&old, by_path))) |e| return e;
    if (makeRefused(new.text, answerOf(&new, by_path))) |e| return e;
    vfs.linkWalked(old.text, answerOf(&old, by_path), new.text, answerOf(&new, by_path)) catch |e| return switch (e) {
        error.Invalid => err(.PERM),
        else => changeError(e),
    };
    kinotify.notify(new.text, kinotify.IN.CREATE, 0, false);
    kinotify.notify(old.text, kinotify.IN.ATTRIB, 0, false); // one more name
    return 0;
}

/// `linkTry` with `AT_EMPTY_PATH` and an empty path: the name `new` for
/// the file the descriptor `fd` is of. A file of a filesystem whose path
/// its open file keeps (one made with `O_PATH`, or opened for writing),
/// while that path still names it: the link is made by the path.
/// `EPERM` for what no link is made to (as `linkTry`), `EXDEV` for what
/// is in no filesystem, `ENOENT` for a file whose name is not known or
/// is another's by now.
noinline fn linkFd(fd: u64, new_dirfd: u64, new_ptr: u64, by_path: bool) u64 {
    const of = getFileAny(fd) orelse return err(.BADF);
    defer putFile(of);
    if (of.dir != null or of.device.rdev != 0) return err(.PERM);
    switch (of.kind) {
        .file => if (of.generated != null) return err(.XDEV),
        .path => return switch (named(of.path)) {
            .none => err(.NOENT),
            .fifo, .socket, .node, .symlink => err(.PERM),
            else => err(.XDEV),
        },
        else => return err(.XDEV),
    }
    if (of.path.len == 0) return err(.NOENT);
    {
        const now = vfs.lookup(of.path) orelse return err(.NOENT);
        defer vfs.release(&now);
        if (now.ino != of.node.ino or now.dev != of.node.dev) return err(.NOENT);
    }
    var new = switch (Path.fromNoFollow(new_dirfd, new_ptr)) {
        .path => |p| p,
        .fail => |e| return e,
    };
    defer new.deinit();
    if (nameTaken(namedTry(&new, by_path))) return err(.EXIST);
    if (linkRefused(of.path, null)) |e| return e;
    if (makeRefused(new.text, answerOf(&new, by_path))) |e| return e;
    vfs.linkWalked(of.path, null, new.text, answerOf(&new, by_path)) catch |e| return switch (e) {
        error.Invalid => err(.PERM),
        else => changeError(e),
    };
    kinotify.notify(new.text, kinotify.IN.CREATE, 0, false);
    kinotify.notify(of.path, kinotify.IN.ATTRIB, 0, false); // one more name
    return 0;
}

/// For `link`: a hard link to the file at `path` (a walk's answer,
/// `walked` its walk's; null: by the path) only by its owner, a caller
/// with `CAP_FOWNER`, or one that may read and write it, and it neither
/// set-user-ID nor set-group-ID and runnable by the group (`EPERM`,
/// `perm.mayLink`). Null to go on.
fn linkRefused(path: []const u8, walked: ?*const vfs.Walked) ?u64 {
    if (perm.ownerAnyway()) return null;
    const a = vfs.attrsWalked(path, walked, false) orelse return null;
    return if (perm.mayLink(a)) null else err(.PERM);
}

/// `utimensat` (and `futimens`, which is it with a null path): set a
/// file's access and modification times, to now if `times` is null, or
/// as the two `timespec`s say (`UTIME_NOW`, `UTIME_OMIT` for one of them).
/// A directory's too, and with `AT_SYMLINK_NOFOLLOW` a link's own, where
/// the filesystem keeps them by path (`vfs.setTimesAt`: myfs, and the
/// state over the image, which copies the image's up first). `EROFS` for
/// what has no times kept (the image's alone, `/tmp`'s directories),
/// `EINVAL` for a bad nanosecond value or flag, `ENOENT`, `EFAULT`.
///
/// (This frame and the next ones are under the walk of the path and
/// under the change, through an overlay into a filesystem on a disk read
/// cold, which may copy a file of a lower layer up first, with the
/// directories above it: as deep as a Debian boot goes. The arguments
/// are read in a function of their own, and the rest is given them by a
/// pointer.)
fn sysUtimensat(dirfd: u64, path_ptr: u64, times_ptr: u64, flags: u64) u64 {
    var t: Utimens = undefined;
    const r = t.make(dirfd, path_ptr, times_ptr, flags);
    if (r != AGAIN) return r;
    return walkedTries(utimensTry, .{&t});
}

/// What `utimensat` is asked: of which path, and the times to set.
const Utimens = struct {
    dirfd: u64,
    path_ptr: u64,
    flags: u64,
    /// Null: left as it is (`UTIME_OMIT`).
    atime: ?i64 = null,
    mtime: ?i64 = null,
    /// Times named (not both now): only by the owner (`timesRefused`).
    times_named: bool = false,

    /// `u` made from the system call's arguments. `AGAIN`: the path is
    /// to be walked; else the call's result (an error, or the times of
    /// the descriptor itself set).
    noinline fn make(u: *Utimens, dirfd: u64, path_ptr: u64, times_ptr: u64, flags: u64) u64 {
        if (flags & ~@as(u64, abi.AT_SYMLINK_NOFOLLOW | abi.AT_EMPTY_PATH) != 0) return err(.INVAL);
        u.* = .{ .dirfd = dirfd, .path_ptr = path_ptr, .flags = flags };
        const failed = u.timesFrom(times_ptr);
        if (failed != 0) return failed;
        if (path_ptr == 0 or flags & abi.AT_EMPTY_PATH != 0) return u.ofDescriptor();
        return AGAIN;
    }

    /// The times from the program's two `timespec`s at `times_ptr`
    /// (null: both now); 0, or the error.
    fn timesFrom(u: *Utimens, times_ptr: u64) u64 {
        const now: i64 = @intCast(kclock.wallNanos());
        u.atime = now;
        u.mtime = now;
        if (times_ptr == 0) return 0;
        var ts: [2]abi.TimeSpec = undefined;
        uaccess.copyFromUser(std.mem.sliceAsBytes(&ts), times_ptr) catch return err(.FAULT);
        u.times_named = !(ts[0].nsec == abi.UTIME_NOW and ts[1].nsec == abi.UTIME_NOW);
        u.atime = one(ts[0], now) catch return err(.INVAL);
        u.mtime = one(ts[1], now) catch return err(.INVAL);
        return 0;
    }

    /// A null path, or an empty one with `AT_EMPTY_PATH`: the times of
    /// the descriptor itself (`futimens`). `AGAIN` for a path that is
    /// not empty, to be walked.
    fn ofDescriptor(u: *const Utimens) u64 {
        if (u.path_ptr == 0) return futimens(u.dirfd, u.atime, u.mtime, u.times_named, false);
        const first = fromUser(u8, u.path_ptr) orelse return err(.FAULT);
        if (first == 0) return futimens(u.dirfd, u.atime, u.mtime, u.times_named, true);
        return AGAIN;
    }

    fn one(t: abi.TimeSpec, current: i64) error{Invalid}!?i64 {
        if (t.nsec == abi.UTIME_OMIT) return null;
        if (t.nsec == abi.UTIME_NOW) return current;
        if (t.nsec < 0 or t.nsec >= 1_000_000_000) return error.Invalid;
        return t.sec *| 1_000_000_000 +| t.nsec;
    }
};

/// `utimensat` of the descriptor `fd` itself: an open file's node; an
/// open directory where it is now, with no rename of a directory beside
/// (`vfs.dirs.movesLock`), or where it is kept once it was removed
/// (`changeGoneDir`), as Linux sets the times of the inode.
fn futimens(fd: u64, atime: ?i64, mtime: ?i64, times_named: bool, any: bool) u64 {
    const of = (if (any) getFileAny(fd) else getFile(fd)) orelse return badFd(fd);
    defer putFile(of);
    switch (of.kind) {
        .file => {
            if (of.generated != null or vfs.mountFlagsOf(of.mount).read_only or outsideWriteLimit(of)) return err(.ROFS);
            if (!perm.mayAnyway(perm.MAY_WRITE, false) or times_named) {
                if (timesRefused(vfs.attrsOfNode(&of.node), false, times_named)) |e| return e;
            }
            vfs.setTimes(&of.node, atime, mtime) catch |e| return vfsError(e);
            if (of.path.len != 0) kinotify.notify(of.path, kinotify.IN.ATTRIB, 0, false);
            return 0;
        },
        .directory => {
            vfs.dirs.movesLock();
            defer vfs.dirs.movesUnlock();
            const dir = DirText.of(of.dir.?) orelse return err(.NOMEM);
            defer dir.deinit();
            if (dir.gone) return changeGoneDir(of.dir.?, dir.text, .{ .times = .{ atime, mtime } });
            if (vfs.mountFlagsAt(dir.text).read_only) return err(.ROFS);
            if (timesRefused(vfs.attrsWalked(dir.text, null, true) orelse return err(.NOENT), true, times_named)) |e| return e;
            vfs.setTimesAt(dir.text, atime, mtime) catch |e| return vfsError(e);
            kinotify.notify(dir.text, kinotify.IN.ATTRIB, 0, true);
            return 0;
        },
        // (With `AT_EMPTY_PATH` only.) A name and nothing else: a link's
        // own times, by its name (`utimensTry`); nothing else of these
        // has times kept.
        .path => return timesName(of.path, atime, mtime, times_named),
        else => return err(.ROFS),
    }
}

/// `futimens` of a descriptor that is the name `path` and nothing else
/// (`open_file.Kind.path`).
noinline fn timesName(path: []const u8, atime: ?i64, mtime: ?i64, times_named: bool) u64 {
    if (path.len == 0 or named(path) != .symlink) return err(.ROFS);
    if (vfs.mountFlagsAt(path).read_only) return err(.ROFS);
    if (timesRefusedAt(path, null, .symlink, times_named)) |e| return e;
    vfs.setTimesWalked(path, null, atime, mtime) catch |e| return byPathError(e);
    kinotify.notify(path, kinotify.IN.ATTRIB, 0, false);
    return 0;
}

/// `utimensat` of the path `u` names, once (`walkedTries`). The path is
/// made in place, and the rest done in `utimensNamed`: this frame, under
/// the walk and the change, holds the path and nothing else.
fn utimensTry(u: *const Utimens, by_path: bool) u64 {
    var given: Path = undefined;
    const failed = Path.fromWalkInto(&given, u.dirfd, u.path_ptr, u.flags & abi.AT_SYMLINK_NOFOLLOW == 0, false, null);
    if (failed != 0) return failed;
    defer given.deinit();
    return utimensNamed(&given, u, by_path);
}

/// For `utimensTry`: the times of what the walked path `given` names.
noinline fn utimensNamed(given: *const Path, u: *const Utimens, by_path: bool) u64 {
    const walked = answerOf(given, by_path);
    const what = namedBy(given.text, walked);
    switch (what) {
        .none => return missing(given.text, walked),
        .file, .directory, .symlink => {
            if (utimensRefused(given.text, walked, what, u.times_named)) |e| return e;
            vfs.setTimesWalked(given.text, walked, u.atime, u.mtime) catch |e| return changeError(e);
        },
        .exe_link => if (exeLinkTimes(given.text, u)) |e| return e,
        else => return err(.ROFS), // devices, /proc: no times kept
    }
    kinotify.notify(given.text, kinotify.IN.ATTRIB, 0, what == .directory);
    return 0;
}

/// For `utimensNamed`: whether the times of `path` (`what`, found by the
/// walk `walked`) may not be set; null to go on. A function of its own,
/// returned before the change is made: what it reads is not on the stack
/// under the change.
noinline fn utimensRefused(path: []const u8, walked: ?*const vfs.Walked, what: Named, times_named: bool) ?u64 {
    // Through a read-only mount: nothing (Linux's `vfs_utimes` asks
    // `mnt_want_write` before the permission).
    if (vfs.mountFlagsWalked(path, walked).read_only) return err(.ROFS);
    return timesRefusedAt(path, walked, what, times_named);
}

/// For `utimensNamed`: the times of the program `path` (`/proc/<pid>/exe`)
/// leads to, by its node; null, or the error.
noinline fn exeLinkTimes(path: []const u8, u: *const Utimens) ?u64 {
    const node = fileAt(path) orelse return err(.NOENT);
    defer vfs.release(&node);
    vfs.setTimes(&node, u.atime, u.mtime) catch |e| return vfsError(e);
    return null;
}

/// `newfstatat`: `stat` of the file at a path, or of the descriptor
/// itself with an empty path and `AT_EMPTY_PATH`. `ENOENT`, `EINVAL`
/// for unknown flags, `EFAULT`.
noinline fn sysNewfstatat(dirfd: u64, path_ptr: u64, stat_ptr: u64, flags: u64) u64 {
    // (From a directory: by its object first. Either way from a frame
    // of its own, with this one gone.)
    if (fdArg(dirfd) != CWD) return @call(.always_tail, newfstatatFromDir, .{ dirfd, path_ptr, stat_ptr, flags });
    return @call(.always_tail, newfstatatByText, .{ dirfd, path_ptr, stat_ptr, flags });
}

// (The `stat` calls fill in one `Stat` through a pointer, from the system
// call down to the kind of thing it is about: a `Stat` returned from each
// function on the way was a copy in each frame, under the deepest path
// the kernel has, a `stat` that follows a link through a filesystem on a
// disk.)

/// What `newfstatat` says about `path_ptr` from `dirfd` with `flags`
/// (`AT_EMPTY_PATH`, `AT_SYMLINK_NOFOLLOW`, `AT_NO_AUTOMOUNT`), in `out`;
/// an error number, or null.
fn statAt(dirfd: u64, path_ptr: u64, flags: u64, out: *abi.Stat) ?u64 {
    if (flags & ~@as(u64, abi.AT_EMPTY_PATH | abi.AT_SYMLINK_NOFOLLOW | 0x800) != 0) return err(.INVAL); // 0x800: AT_NO_AUTOMOUNT
    if (flags & abi.AT_EMPTY_PATH != 0) {
        const first = fromUser(u8, path_ptr) orelse return err(.FAULT);
        if (first == 0) return statFd(dirfd, out);
    }
    // (Made again here, not in a frame between: a `stat` through a link
    // into a filesystem on a disk is the deepest the kernel's stack goes.)
    const r = @call(hot_call, statPath, .{ dirfd, path_ptr, flags, out, false });
    if (r == AGAIN) return statPathAgain(dirfd, path_ptr, flags, out);
    return r;
}

/// `stat` of the path at `path_ptr`, once; `AGAIN` if it is to be made
/// again from its walk: a path from a held directory named nothing after
/// its walk, and a directory was renamed or removed beside the call, so
/// the filesystem may have been asked by a path that directory no longer
/// has (`Path.movedSince`). With `sure`, with no such change beside it.
fn statPath(dirfd: u64, path_ptr: u64, flags: u64, out: *abi.Stat, comptime sure: bool) ?u64 {
    if (sure) vfs.dirs.movesLock();
    defer if (sure) vfs.dirs.movesUnlock();
    var given: Path = undefined;
    if (small_frames) {
        const failed = Path.fromObjectsInto(&given, dirfd, path_ptr, flags & abi.AT_SYMLINK_NOFOLLOW == 0);
        if (failed != 0) return failed;
    } else switch (Path.fromObjects(dirfd, path_ptr, flags & abi.AT_SYMLINK_NOFOLLOW == 0)) {
        .path => |p| given = p,
        .fail => |e| return e,
    }
    defer given.deinit();
    if (given.walked.object) return statObject(&given, out);
    const r = statNamed(&given, flags, out);
    // (`AGAIN` from what was found: not so on the last try, with the
    // moves held off.)
    if (sure and r == AGAIN) return err(.NOENT);
    if (r) |e| if (!sure and (e == err(.NOENT) or e == err(.NOTDIR)) and given.movedSince()) return AGAIN;
    return r;
}

noinline fn statPathAgain(dirfd: u64, path_ptr: u64, flags: u64, out: *abi.Stat) ?u64 {
    var tries: u8 = 0;
    while (tries < Path.AGAIN_TRIES) : (tries += 1) {
        vfs.dirs.awaitMoves();
        const r = statPath(dirfd, path_ptr, flags, out, false);
        if (r != AGAIN) return r;
    }
    return statPath(dirfd, path_ptr, flags, out, true);
}

/// `statPath` of a path that ends at a link to an object, followed
/// (`/proc/self/fd/<n>`): what `fstat` says of the object.
noinline fn statObject(given: *const Path, out: *abi.Stat) ?u64 {
    const obj = objectOf(given) orelse return err(.NOENT);
    defer obj.deinit();
    const failed = switch (obj) {
        .dir => |d| statHeldDir(d, out),
        .file => |f| if (lacks(f.fd, "stat")) err(.PERM) else statOpen(f.of, out),
    };
    if (failed) |e| return e;
    if (given.directory_wanted and out.mode & abi.S.IFMT != abi.S.IFDIR) return err(.NOTDIR);
    return null;
}

/// The rest of `statPath` once the path is resolved. What kind of thing
/// the path names is found first, in a frame of its own with nothing else
/// in it (following a link on a disk goes deep from there); then each
/// kind is filled in by a function of its own, straight into the result,
/// so that no frame here holds a `Stat` for every kind at once (measured
/// 2026-11-30: 2160 bytes in a Debug build, under the deepest path the
/// kernel has, a `stat` through a filesystem on a disk).
noinline fn statNamed(given: *const Path, flags: u64, out: *abi.Stat) ?u64 {
    const what = namedWalked(given);
    if (given.directory_wanted and what != .directory and what != .none) return err(.NOTDIR);
    return statInto(&what, given, flags, out);
}

/// `out` filled in for the thing `what` at the path `given`; an error
/// number, or null.
noinline fn statInto(what: *const Named, given: *const Path, flags: u64, out: *abi.Stat) ?u64 {
    const path = given.text;
    switch (what.*) {
        .none => return missing(path, &given.walked),
        .directory => statDirectoryInto(path, &given.walked, out),
        .file => return statNamedFile(path, &given.walked, out),
        .generated => statOtherInto(what, path, out),
        .node => |n| statNodeInto(path, &given.walked, n, out),
        .fifo, .socket => |id| statFifoInto(path, &given.walked, id, out),
        // Only seen with AT_SYMLINK_NOFOLLOW: the link itself.
        .symlink => statLinkInto(path, &given.walked, out),
        .exe_link => {
            if (flags & abi.AT_SYMLINK_NOFOLLOW == 0) return statExeInto(path, out);
            statOtherInto(what, path, out);
        },
    }
    return null;
}

/// `statInto` for what is not a file of a filesystem: a generated text,
/// `/proc/self/exe` itself. Each `Stat` built here is a temporary of this
/// frame, not of `statInto`'s, which is under the deepest path
/// (`statNamedFile` through a filesystem on a disk): kept there, they
/// made it 848 bytes in a Debug build (2026-12-01).
noinline fn statOtherInto(what: *const Named, path: []const u8, out: *abi.Stat) void {
    switch (what.*) {
        .generated => |*g| out.* = generatedStat(g, path),
        else => {
            out.* = .{};
            out.mode = abi.S.IFLNK;
            out.ino = pathIno(path, "");
            out.nlink = 1;
            // Its number, owner and device as `/proc` gives them.
            var m: vfs.Meta = undefined;
            if (vfs.metaAt(path, &m)) metaStat(out, &m) else {
                out.mode |= 0o777;
                out.dev = vfs.devAt(path);
            }
        },
    }
}

noinline fn statDirectoryInto(path: []const u8, walked: ?*const vfs.Walked, out: *abi.Stat) void {
    out.* = directoryStat(path, walked);
}

/// `statInto` for the program `/proc/self/exe` leads to.
noinline fn statExeInto(path: []const u8, out: *abi.Stat) ?u64 {
    const node = fileAt(path) orelse return err(.NOENT);
    defer vfs.release(&node);
    fileStat(&node, out);
    return null;
}

/// `stat` of the file at `path`, which `walked` is of: by the handle the
/// cache of names kept, with no node made where its filesystem can
/// (`vfs.statFile`: on myfs, no lock of the volume's), else by its node;
/// nothing is walked again either way. `AGAIN` where the file was asked
/// for by the path and the directory the walk found it in is not the one
/// the path names by then (`vfs.FileFound.stale`).
noinline fn statNamedFile(path: []const u8, walked: *const vfs.Walked, out: *abi.Stat) ?u64 {
    var fm: vfs.FileMeta = undefined;
    switch (vfs.statFile(path, walked, &fm)) {
        .none => return err(.NOENT),
        .stale => return AGAIN,
        .meta => statOfMeta(fm.size, &fm.meta, out),
        .node => |node| {
            defer vfs.release(&node);
            fileStat(&node, out);
        },
    }
    return null;
}

/// `statInto` for a FIFO or a socket's name: on its mount's device, with
/// what its filesystem keeps of it (myfs: its inode), else numbered by
/// its path.
noinline fn statFifoInto(path: []const u8, walked: ?*const vfs.Walked, id: u64, out: *abi.Stat) void {
    out.* = .{};
    const kind: u32 = if (Special.of(id).kind() == .socket) abi.S.IFSOCK else abi.S.IFIFO;
    out.mode = kind | @as(u32, vfs.modeOfWalked(path, walked) orelse 0o644);
    if (vfs.ownerOfWalked(path, walked)) |o| {
        out.uid = o[0];
        out.gid = o[1];
    }
    out.dev = vfs.devAtWalked(path, walked);
    out.ino = pathIno(path, "");
    out.nlink = 1;
    out.blksize = 4096;
    var m: vfs.Meta = undefined;
    if (vfs.metaAtWalked(path, walked, &m)) metaStat(out, &m);
}

noinline fn statLinkInto(path: []const u8, walked: ?*const vfs.Walked, out: *abi.Stat) void {
    out.* = .{};
    out.mode = abi.S.IFLNK | 0o777;
    out.size = @intCast(vfs.readLinkWalked(path, walked, &.{}) orelse 0);
    out.dev = vfs.devAtWalked(path, walked);
    out.ino = pathIno(path, ""); // the same link, the same number
    out.nlink = 1;
    // Its owner, time and number where they are kept (an image on a disk).
    var m: vfs.Meta = undefined;
    if (vfs.metaAtWalked(path, walked, &m)) metaStat(out, &m);
}

/// `mknod` and `mknodat`: a special file at the path (`devices.Special`),
/// on a filesystem that can hold one (FAT cannot: `EPERM`, as on Linux):
/// a FIFO, a socket's name (bound by nobody: connecting is refused), a
/// character or block device's node of number `dev` (Linux's encoding,
/// as `stat` gives it), or a regular file. A node opens the device of its
/// number wherever it is (`openNode`), so making one needs `CAP_MKNOD`
/// (as Linux) and no view (`EPERM`): one made inside a
/// view would reach what the view hides. `EEXIST`, `EROFS` where nothing
/// can be made, `EINVAL` for another type.
fn sysMknod(dirfd: u64, path_ptr: u64, mode: u64, dev: u64) u64 {
    return madeTries(mknodTry, .{ dirfd, path_ptr, mode, dev });
}

fn mknodTry(dirfd: u64, path_ptr: u64, mode: u64, dev: u64) u64 {
    var given = switch (Path.fromNoFollow(dirfd, path_ptr)) {
        .path => |p| p,
        .fail => |e| return e,
    };
    defer given.deinit();
    if (namedWalked(&given) != .none) return err(.EXIST);
    if (!vfs.isWritableWalked(given.text, &given.walked)) return err(.ROFS);
    if (makeRefused(given.text, &given.walked)) |e| return e;
    const S_IFMT = 0o170000;
    const special: Special = switch (mode & S_IFMT) {
        // A regular file, as `open` with `O_CREAT | O_EXCL` makes one.
        0, 0o100000 => {
            const node = if (thread.current().process != null)
                vfs.createAs(given.text, &given.walked, madeBy(given.text, &given.walked, mode, false, 0o644)) catch |e| return changeError(e)
            else
                vfs.createWalked(given.text, &given.walked) catch |e| return changeError(e);
            vfs.release(&node);
            kinotify.notify(given.text, kinotify.IN.CREATE, 0, false);
            return 0;
        },
        // A FIFO (`mkfifo`): a name whose pipe is the kernel's.
        0o010000 => Special.fifo(kfifo.newId()),
        0o140000 => Special.socket(kunix.newId()),
        0o020000, 0o060000 => blk: {
            if (mayNotPrivileged(.mknod)) |e| return e;
            const t: devices.Type = if (mode & S_IFMT == 0o060000) .block else .char;
            break :blk Special.node(.{ .type = t, .rdev = @truncate(dev) });
        },
        else => return err(.INVAL),
    };
    const made = madeBy(given.text, &given.walked, mode, false, 0o644);
    vfs.makeFifoWalked(given.text, &given.walked, special.word, made.mode, made.uid, made.gid) catch |e| return changeError(e);
    kinotify.notify(given.text, kinotify.IN.CREATE, 0, false);
    return 0;
}

/// `access`, `faccessat` and `faccessat2` (`flags`: `AT_EACCESS`,
/// `AT_SYMLINK_NOFOLLOW`): whether the caller may read, write or run
/// (`mode`'s `R_OK`, `W_OK`, `X_OK`; none: whether it is there) what the
/// path names, by its real user and group unless `AT_EACCESS`, the walk
/// of the path included (`kcred.forAccess`, Linux's
/// `access_override_creds`: the capabilities of user 0 only for a real
/// user 0). Linux's rules (`permission.zig`): a file is run only with
/// one of its execute bits, by root too; `EROFS` for writing where the
/// filesystem cannot be; `EACCES`, `ENOENT`, `EINVAL` for an unknown
/// mode or flag.
fn sysAccess(dirfd: u64, path_ptr: u64, mode: u64, flags: u64) u64 {
    if (mode & ~@as(u64, abi.ACCESS.R_OK | abi.ACCESS.W_OK | abi.ACCESS.X_OK) != 0) return err(.INVAL);
    return accessChecked(dirfd, path_ptr, @intCast(mode), flags & abi.AT_SYMLINK_NOFOLLOW == 0, flags & AT_EACCESS == 0);
}

/// The credentials `access` asks by made the ones `me`'s checks go by
/// (`Thread.checks_by`), in memory of their own (as Linux's
/// `access_override_creds` makes a new set), which the caller frees:
/// none if they are `me`'s own, as they are for a thread whose real and
/// effective IDs are one and whose capabilities are what its real user
/// gives. Off the stack: the walk of the path, which a page fault can make
/// deep, is made with them in place.
noinline fn accessCred(me: *thread.Thread) error{OutOfMemory}!?*kcred.Cred {
    const want = kcred.forAccess(&me.cred);
    if (std.meta.eql(want, me.cred)) return null;
    const by = try heap.allocator.create(kcred.Cred);
    by.* = want;
    me.checks_by = by;
    return by;
}

/// `faccessat2`'s flag: the effective IDs, not the real ones.
const AT_EACCESS = 0x200;

/// `sysAccess`, by the real IDs if `real` (the checks of the rest of the
/// call go by them: `Thread.checks_by`), else by the effective ones.
noinline fn accessChecked(dirfd: u64, path_ptr: u64, mode: u32, follow: bool, real: bool) u64 {
    const me = thread.current();
    const by = if (real) accessCred(me) catch return err(.NOMEM) else null;
    defer if (by) |b| {
        me.checks_by = null;
        heap.allocator.destroy(b);
    };
    // (Made in place, `fromObjectsInto`: this frame is under the copy of
    // the path from user memory, which can fault and read from a disk.)
    var given: Path = undefined;
    const failed = Path.fromObjectsInto(&given, dirfd, path_ptr, follow);
    if (failed != 0) return failed;
    defer given.deinit();
    if (given.walked.object) return accessObject(&given, mode);
    return accessWalked(&given, mode);
}

/// `sysAccess` of what the walk of `given` came to. Apart from the walk:
/// its stack is not on top of the walk's.
noinline fn accessWalked(given: *Path, mode: u32) u64 {
    const path = given.text;
    const what = namedWalked(given);
    if (what == .none) return missing(path, &given.walked);
    if (mode & abi.ACCESS.W_OK != 0 and !vfs.isWritableWalked(path, &given.walked)) return err(.ROFS);
    if (mode == 0) return 0;
    const allowed = switch (what) {
        .file, .exe_link => blk: {
            const node = (if (what == .file) vfs.lookupWalked(path, &given.walked) else fileAt(path)) orelse return err(.NOENT);
            defer vfs.release(&node);
            break :blk perm.mayFile(&node, mode);
        },
        .directory => perm.mayDir(path, &given.walked, mode),
        .node, .fifo, .socket, .symlink => perm.mayAnyway(mode, false) or
            perm.may(vfs.attrsWalked(path, &given.walked, false) orelse return err(.NOENT), mode, false),
        // The kernel's texts (`/proc`, `/sys`) as before: read by
        // anyone, written where they can be.
        .generated => mode & abi.ACCESS.X_OK == 0,
        .none => unreachable,
    };
    return if (allowed) 0 else err(.ACCES);
}

/// `sysAccess` of a path that ends at a link to an object: the object is
/// there (an open file, a held directory), and asked by what `fstat` says
/// of it.
noinline fn accessObject(given: *const Path, mode: u32) u64 {
    const obj = objectOf(given) orelse return err(.NOENT);
    defer obj.deinit();
    if (mode == 0) return 0;
    var st: abi.Stat = undefined;
    const failed = switch (obj) {
        .dir => |d| statHeldDir(d, &st),
        .file => |f| statOpen(f.of, &st),
    };
    if (failed) |e| return e;
    const dir = st.mode & abi.S.IFMT == abi.S.IFDIR;
    if (perm.mayAnyway(mode, dir)) return 0;
    return if (perm.may(.{ .mode = @intCast(st.mode & 0o7777), .uid = st.uid, .gid = st.gid }, mode, dir)) 0 else err(.ACCES);
}

/// `readlink` and `readlinkat`: what a symbolic link points to, without
/// a NUL, cut to `size` bytes; returns the bytes stored. The one link is
/// `/proc/self/exe`, by which a program finds its own file. `EINVAL` for
/// what exists and is no link, or a size of zero; `ENOENT`; `EFAULT`.
fn sysReadlink(dirfd: u64, path_ptr: u64, buf: u64, size: u64) u64 {
    // (The path through `pathInto`, the rest in `readlinkGiven`: this
    // frame is on the stack under the walk, which through `/sys` is among
    // the deepest a system call goes.)
    var given: Path = undefined;
    const failed = pathInto(dirfd, path_ptr, &given);
    if (failed != 0) return readlinkFd(dirfd, path_ptr, buf, size, failed);
    defer given.deinit();
    if (size == 0) return err(.INVAL);
    return readlinkGiven(&given, buf, size);
}

/// `readlinkat` of a path that was not walked (`failed`). One that came
/// to `ENOENT` from the descriptor `fd` may be empty: then it is the
/// link the descriptor is of (one made with `O_PATH` and `O_NOFOLLOW`),
/// as Linux's; `ENOENT` for an empty path from a descriptor of anything
/// else. Any other is `failed`.
noinline fn readlinkFd(fd: u64, path_ptr: u64, buf: u64, size: u64, failed: u64) u64 {
    if (failed != err(.NOENT) or fdArg(fd) == CWD) return failed;
    const first = fromUser(u8, path_ptr) orelse return err(.FAULT);
    if (first != 0) return err(.NOENT);
    if (size == 0) return err(.INVAL);
    const of = getFileAny(fd) orelse return err(.BADF);
    defer putFile(of);
    if (of.kind != .path or of.device.rdev != 0 or of.path.len == 0) return err(.NOENT);
    var given: Path = .{ .storage = &.{}, .text = of.path, .directory_wanted = false };
    const r = readlinkGiven(&given, buf, size);
    return if (r == err(.INVAL)) err(.NOENT) else r;
}

/// `readlink` of the path `given`, once walked: the link's target, as
/// much of it as fits in `size` bytes at `buf`.
noinline fn readlinkGiven(given: *Path, buf: u64, size: u64) u64 {
    const path = given.text;
    var target_buf: [384]u8 = undefined; // most targets; longer ones on the heap
    var heap_buf: ?[]u8 = null;
    defer if (heap_buf) |h| heap.allocator.free(h);
    const target = switch (namedWalked(given)) {
        .none => return missing(path, &given.walked),
        .file, .directory, .generated, .node, .fifo, .socket => return err(.INVAL),
        .symlink => blk: {
            // Another process's `/proc/<pid>/cwd` and the like, to who
            // may not trace it (Linux's `proc_pid_readlink`).
            if (given.walked.refused) return err(.ACCES);
            const len = vfs.readLinkWalked(path, &given.walked, &target_buf) orelse return err(.NOENT);
            if (len <= target_buf.len) break :blk target_buf[0..len];
            const big = heap.allocator.alloc(u8, len) catch return err(.NOMEM);
            heap_buf = big;
            const again = vfs.readLinkWalked(path, &given.walked, big) orelse return err(.NOENT);
            break :blk big[0..@min(again, big.len)];
        },
        // The name can change under another thread's feet only by the
        // process ending, and then this thread ends too. As the view
        // shows it; a program the view does not show is not told
        // (`ENOENT`: Linux gives its path outside).
        .exe_link => kview.shownOf(viewNow(), thread.current().process.?.name, &target_buf) orelse blk: {
            const big = heap.allocator.alloc(u8, abi.PATH_MAX) catch return err(.NOMEM);
            heap_buf = big;
            break :blk kview.shownOf(viewNow(), thread.current().process.?.name, big) orelse return err(.NOENT);
        },
    };
    const n = @min(target.len, size);
    uaccess.copyToUser(buf, target[0..n]) catch return err(.FAULT);
    return n;
}

/// `getcwd`: the working directory's path now (after a `rename` of it or
/// of a directory above it, its new one), as the process's view shows it.
/// Returns the length with the NUL, as the system call does; `ERANGE` if
/// the buffer is shorter, `EFAULT`. `ENOENT` for one that was removed,
/// as Linux's. One that is not below the view's root (it was the working
/// directory before a `chroot`, or is a directory of the old root after
/// a `pivot_root`) is told as Linux tells it: the path it is, after
/// "(unreachable)", which C libraries turn into `ENOENT`. `ENAMETOOLONG` for a path of `PATH_MAX` bytes or more.
fn sysGetcwd(buf: u64, size: u64) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    const cwd = cwdHeld(p);
    defer vfs.dirs.release(cwd);
    // A copy with its NUL (and where a view that moves makes its path),
    // after the path made from the tree (`vfs.dirs.pathOf`).
    const copy = heap.allocator.alloc(u8, 3 * abi.PATH_MAX) catch return err(.NOMEM);
    defer heap.allocator.free(copy);
    const now = vfs.dirs.pathOf(cwd, copy[2 * abi.PATH_MAX ..]) orelse return err(.NAMETOOLONG);
    if (now.gone) return err(.NOENT);
    const shown = kview.shownOf(viewNow(), now.text, copy[abi.PATH_MAX..][0 .. abi.PATH_MAX - 1]);
    const mark: []const u8 = if (shown == null) "(unreachable)" else "";
    const tail = shown orelse now.text;
    const len = mark.len + tail.len;
    if (len >= abi.PATH_MAX) return err(.NAMETOOLONG);
    @memcpy(copy[0..mark.len], mark);
    @memcpy(copy[mark.len..len], tail);
    copy[len] = 0;
    if (size < len + 1) return err(.RANGE);
    uaccess.copyToUser(buf, copy[0 .. len + 1]) catch return err(.FAULT);
    return len + 1;
}

/// `chdir` and `fchdir`: make the directory at a path, or the one a
/// descriptor is open on, the process's working directory, which relative
/// paths start from. `ENOENT`, `ENOTDIR`; `EACCES` for a directory the
/// caller may not search, whether named or open; `EBADF` for a descriptor
/// that is not open; `ENOMEM`.
fn sysChdir(path_ptr: u64) u64 {
    var tries: u8 = 0;
    while (tries < Path.AGAIN_TRIES) : (tries += 1) {
        const r = chdirOnce(path_ptr, false);
        if (r != AGAIN) return r;
        vfs.dirs.awaitMoves();
    }
    return chdirOnce(path_ptr, true);
}

/// `sysChdir`, once; `AGAIN` as `openAtOnce`, and `sure` as its.
fn chdirOnce(path_ptr: u64, sure: bool) u64 {
    if (sure) vfs.dirs.movesLock();
    defer if (sure) vfs.dirs.movesUnlock();
    var given = switch (Path.from(CWD, path_ptr)) {
        .path => |p| p,
        .fail => |e| return e,
    };
    defer given.deinit();
    const r = switch (namedWalked(&given)) {
        .none => missing(given.text, &given.walked),
        .directory => if (perm.mayDir(given.text, &given.walked, perm.MAY_EXEC)) setCwd(given.text, &given.walked, sure) else err(.ACCES),
        else => err(.NOTDIR),
    };
    if (!sure and (r == err(.NOENT) or r == err(.NOTDIR)) and given.movedSince()) return AGAIN;
    return r;
}

fn sysFchdir(fd: u64) u64 {
    const of = getFileAny(fd) orelse return err(.BADF);
    defer putFile(of);
    if (of.kind != .directory) return err(.NOTDIR);
    // Searched, as `chdir` searches it (Linux's `fchdir`, `MAY_EXEC`).
    if (!heldDirMay(of.dir.?, perm.MAY_EXEC)) return err(.ACCES);
    // The directory the descriptor is of, itself: wherever it is by now,
    // and a removed one too, as Linux's.
    setCwdTo(vfs.dirs.retain(of.dir.?));
    return 0;
}

/// The directory at `path` (walked: absolute, no links) is the calling
/// process's working directory from now on.
fn setCwd(path: []const u8, walked: ?*const vfs.Walked, sure: bool) u64 {
    setCwdTo(vfs.holdDir(path, walked, sure) catch |e| return heldError(e));
    return 0;
}

/// `d`, held once for this, is the calling process's working directory
/// from now on; the one before is let go.
fn setCwdTo(d: *vfs.Dir) void {
    const p = thread.current().process.?;
    const old = blk: {
        const held = p.files_lock.acquire();
        defer p.files_lock.release(held);
        const slot = proc.cwdSlot(p);
        const before = slot.*;
        slot.* = d;
        break :blk before;
    };
    if (old) |o| vfs.dirs.release(o);
}

/// `getdents64`: the next entries of the directory `fd` is open on, as
/// many as fit in `count` bytes at `buf`, in Linux's `struct
/// linux_dirent64`. Returns the bytes stored, 0 at the end. "." and ".."
/// come first. `EBADF`, `ENOTDIR`, `EFAULT`, `EINVAL` if not even one
/// entry fits.
///
/// Two threads reading one directory descriptor at once each get entries;
/// which gets which is not defined, as with a file.
fn sysGetdents64(fd: u64, buf: u64, count: u64) u64 {
    if (lacks(fd, "lookup")) return err(.PERM);
    const of = getFile(fd) orelse return badFd(fd);
    defer putFile(of);
    if (of.kind != .directory) return err(.NOTDIR);
    const len = @min(count, abi.MAX_RW_COUNT);
    if (!user_range.valid(buf, len)) return err(.FAULT);

    // A name, the records of a batch, a filesystem's stage, the
    // directory's path and room for an entry's path in a view: in the
    // buffer this CPU keeps for a path (`getPathBuffer`), so a call
    // takes nothing from the heap (a listing goes deep into a filesystem
    // from here: none of it is on the stack).
    const storage = getPathBuffer() orelse return err(.NOMEM);
    defer putPathBuffer(storage);
    // (Set up by a function of its own, `listBegin`: what that takes is
    // not in this frame, which is under the whole listing.)
    var now: DirText = undefined;
    var r: Records = undefined;
    if (listBegin(of, storage, len, &now, &r)) |e| return e;
    defer now.deinit();
    const name_buf = storage[0..ListRoom.NAME];
    var position = open_file.getOffset(of);
    var done: u64 = 0;
    // A batch at a time (`Records`): the filesystem fills the records
    // with what fits, which are then copied out at once.
    while (true) {
        r.used = 0;
        const more = r.batch(&position, name_buf);
        if (r.used == 0) {
            if (more and done == 0) return err(.INVAL); // not one entry fits
            break;
        }
        r.typeSpecials();
        uaccess.copyToUser(buf + done, r.buf[0..r.used]) catch return err(.FAULT);
        done += r.used;
        r.room -= r.used;
        if (!more) break;
    }
    open_file.setOffset(of, position);
    return done;
}

/// For `sysGetdents64` of the open directory `of`, with `len` bytes of
/// room and a path's buffer `storage`: the directory's path as it is now
/// into `now` (the caller's to `deinit`) and the records set up in `r`.
/// Null, or the call's error with nothing to give back.
noinline fn listBegin(of: *OpenFile, storage: []u8, len: u64, now: *DirText, r: *Records) ?u64 {
    const room = ListRoom.of(storage);
    // In a view: what it hides is not listed (`view.zig`).
    const v: ?*kview.View = viewNow();
    // The directory as it is named now (the listing goes by its path,
    // and a call takes one path for all it lists); a removed one has
    // nothing, not "." either (Linux's `ENOENT`). A path longer than
    // `PATH_MAX` (a directory renamed into a deep tree) from the heap.
    now.* = if (vfs.dirs.copy(of.dir.?, room.text)) |c|
        .{ .storage = &.{}, .text = c.text, .gone = c.gone, .seen = c.seen }
    else
        DirText.of(of.dir.?) orelse return err(.NOMEM);
    // (And so is a process's directory in `/proc` once the process has
    // ended: `vfs.heldLost`.)
    if (now.gone or vfs.heldLost(of.dir.?)) {
        now.deinit();
        return err(.NOENT);
    }
    r.* = .{ .buf = room.records, .stage = room.stage, .room = len, .dir = now.text, .extra = extraEntries(now.text), .view = v, .child = room.child, .held = of.dir.?, .seen = now.seen };
    return null;
}

/// What `getdents64` cuts a path's buffer (`PATH_BUFFER`) into: room for
/// a name (`vfs.NAME_MAX` and one), the records of a batch (one of the
/// longest name at least), a filesystem's stage (`vfs.List.stage`), the
/// directory's path, and an entry's path to ask a view about.
const ListRoom = struct {
    name: []u8,
    records: []u8,
    stage: []u8,
    text: []u8,
    child: []u8,

    const NAME = vfs.NAME_MAX + 1;
    const CHILD = abi.PATH_MAX + vfs.NAME_MAX + 1;
    const TEXT = abi.PATH_MAX;
    /// What is left, halved between the records and the stage.
    const RECORDS = (PATH_BUFFER - NAME - CHILD - TEXT) / 2;
    const STAGE = PATH_BUFFER - NAME - CHILD - TEXT - RECORDS;

    comptime {
        std.debug.assert(RECORDS >= abi.DIRENT_HEADER + vfs.NAME_MAX + 1 + 8);
        std.debug.assert(STAGE >= vfs.Gathered.MIN);
    }

    fn of(b: []u8) ListRoom {
        var at: usize = 0;
        const parts = [_]usize{ NAME, RECORDS, STAGE, TEXT, CHILD };
        var out: [parts.len][]u8 = undefined;
        for (parts, 0..) |n, i| {
            out[i] = b[at..][0..n];
            at += n;
        }
        return .{ .name = out[0], .records = out[1], .stage = out[2], .text = out[3], .child = out[4] };
    }
};

/// A type a record is given while its filesystem is listing it, for a
/// special file whose type is asked of the filesystem after
/// (`Records.typeSpecials`); never copied out.
const DT_LATER: u8 = 0xff;

/// The records of a `getdents64` call, a batch at a time: written into
/// `buf` as a filesystem hands its entries over (`vfs.List`), with
/// nothing asked of any filesystem meanwhile.
const Records = struct {
    buf: []u8,
    used: usize = 0,
    /// A filesystem's stage (`vfs.List.stage`).
    stage: []u8,
    /// What is left of the program's buffer.
    room: u64,
    /// The directory, as it is named now.
    dir: []const u8,
    /// What this file lists of `dir` itself (`extraEntries`).
    extra: []const ListEntry,
    /// The caller's view, and room for an entry's path to ask it with.
    view: ?*kview.View,
    child: []u8,
    /// The open directory, and the count its path was read at
    /// (`vfs.dirs.seen`): for the numbers of "." and ".." (`entryIno`).
    held: ?*const vfs.Dir = null,
    seen: u64 = 0,
    /// A record of the batch waits for its type (`DT_LATER`).
    special: bool = false,

    /// The entries from `position` on, as many as fit: "." and "..",
    /// then `extra`, then the filesystem's (`vfs.list`, their positions
    /// moved up by `LIST_BASE`). `position` is moved past the last one
    /// taken. True: stopped short of the end, for want of room.
    fn batch(r: *Records, position: *u64, name_buf: []u8) bool {
        while (position.* < LIST_BASE) {
            const index: usize = @intCast(position.*);
            const e: ListEntry = if (index < 2)
                .{ .name = if (index == 0) "." else "..", .type = abi.DT.DIR }
            else if (index - 2 < r.extra.len)
                r.extra[index - 2]
            else {
                position.* = LIST_BASE;
                break;
            };
            if (!r.add(e.name, e.type, entryIno(r.dir, e.name, r.held, r.seen), position.* + 1)) return true;
            position.* += 1;
        }
        var cookie = position.* - LIST_BASE;
        var l: vfs.List = .{ .ctx = r, .take = take, .name_buf = name_buf, .stage = r.stage };
        vfs.list(r.dir, &cookie, &l);
        position.* = cookie + LIST_BASE;
        return l.full;
    }

    /// `vfs.List.take`: a filesystem's entry, which `after` is past.
    fn take(ctx: *anyopaque, e: *const vfs.DirEntry, after: u64) bool {
        const r: *Records = @ptrCast(@alignCast(ctx));
        // Not twice, if the filesystem has a directory of that name too.
        for (r.extra) |x| {
            if (std.mem.eql(u8, x.name, e.name)) return true;
        }
        const t: u8 = switch (e.kind) {
            .directory => abi.DT.DIR,
            .file => abi.DT.REG,
            .symlink => abi.DT.LNK,
            .fifo => DT_LATER,
        };
        // An inode number, which is never 0 and is what `stat` gives:
        // the filesystem's own where it has numbers (one on a disk, a
        // file of `/tmp` or the image), else one made of the path.
        return r.add(e.name, t, if (e.ino != 0) e.ino else pathIno(r.dir, e.name), after + LIST_BASE);
    }

    /// The record of `name` into the batch (`after`: the position past
    /// it); false if it does not fit. One the caller's view hides is
    /// passed over.
    fn add(r: *Records, name: []const u8, t: u8, ino: u64, after: u64) bool {
        if (r.view != null and !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) {
            const dir = if (r.dir.len == 1) "" else r.dir;
            const child = std.fmt.bufPrint(r.child, "{s}/{s}", .{ dir, name }) catch return true;
            if (!kview.sees(r.view, child)) return true;
        }
        const size = std.mem.alignForward(usize, abi.DIRENT_HEADER + name.len + 1, 8);
        if (size > r.room - r.used or size > r.buf.len - r.used) return false;
        const record = r.buf[r.used..][0..size];
        @memset(record, 0);
        std.mem.writeInt(u64, record[0..8], ino, .little);
        std.mem.writeInt(u64, record[8..16], after, .little);
        std.mem.writeInt(u16, record[16..18], @intCast(size), .little);
        record[18] = t;
        @memcpy(record[abi.DIRENT_HEADER..][0..name.len], name);
        r.used += size;
        if (t == DT_LATER) r.special = true;
        return true;
    }

    /// The types of the batch's special files, asked of the filesystem
    /// now that it is done listing (`specialType`).
    noinline fn typeSpecials(r: *Records) void {
        if (!r.special) return;
        r.special = false;
        var at: usize = 0;
        while (at < r.used) {
            const size = std.mem.readInt(u16, r.buf[at + 16 ..][0..2], .little);
            if (r.buf[at + 18] == DT_LATER) {
                const name = std.mem.sliceTo(r.buf[at + abi.DIRENT_HEADER .. at + size], 0);
                r.buf[at + 18] = specialType(r.dir, name);
            }
            at += size;
        }
    }
};

/// The inode number of the entry `name` of the directory `dir` that its
/// filesystem numbers not: as `stat` gives it (`pathIno`; for "." and
/// "..", the directories' own, `directoryStat`, asked by the handles of
/// the held directory `held` and of the one above it where its
/// filesystem has them, `heldStat`, and by their paths else). A function
/// of its own: `directoryStat`'s `Stat` is not in `sysGetdents64`'s frame.
noinline fn entryIno(dir: []const u8, name: []const u8, held: ?*const vfs.Dir, seen: u64) u64 {
    const own = std.mem.eql(u8, name, ".");
    if (!own and !std.mem.eql(u8, name, "..")) return pathIno(dir, name);
    const cut = std.mem.lastIndexOfScalar(u8, dir, '/') orelse 0;
    const path = if (own) dir else if (cut == 0) "/" else dir[0..cut];
    var st: abi.Stat = undefined;
    if (held) |d| if (heldStat(d, seen, !own, path, &st)) return st.ino;
    return directoryStat(path, null).ino;
}

/// One entry this file lists of a directory itself (`extraEntries`).
const ListEntry = struct { name: []const u8, type: u8 };

/// Positions of a listing before what the filesystem layer gives: "."
/// and "..", then what this file adds to a directory (`extraEntries`).
/// The filesystem layer's own positions follow, moved up by `LIST_BASE`.
const LIST_BASE = 16;

/// The entries of `/` that its filesystem may not have: the places the
/// kernel mounts its own filesystems at (the initrd has no directories
/// for them). Every other directory lists only what its filesystem has.
noinline fn extraEntries(dir: []const u8) []const ListEntry {
    const DIR = abi.DT.DIR;
    if (dir.len == 1) return &.{ .{ .name = "proc", .type = DIR }, .{ .name = "dev", .type = DIR }, .{ .name = "sys", .type = DIR } };
    return &.{};
}

/// The type a listing gives the special file `name` in `dir`, by its word
/// (`devices.Special`): a FIFO, a socket's name, a character or block
/// device's node; `DT_UNKNOWN` if that cannot be found out now.
noinline fn specialType(dir: []const u8, name: []const u8) u8 {
    const path = std.mem.concat(heap.allocator, u8, &.{ dir, if (dir.len == 1) "" else "/", name }) catch return abi.DT.UNKNOWN;
    defer heap.allocator.free(path);
    const word = vfs.fifoAt(path) orelse return abi.DT.UNKNOWN;
    return switch (Special.of(word).kind()) {
        .fifo => abi.DT.FIFO,
        .socket => abi.DT.SOCK,
        .char => abi.DT.CHR,
        .block => abi.DT.BLK,
    };
}

/// `rseq`: register the calling thread's restartable-sequence area, or
/// take it back (`rseq.zig`). `EINVAL` for a bad area, length or flag,
/// `EBUSY` for the same registration twice, `EPERM` for taking one back
/// with the wrong signature, `EFAULT` for an area that cannot be written.
fn sysRseq(area: u64, len: u64, flags: u64, sig: u64) u64 {
    const t = thread.current();
    if (flags & rseq.FLAG_UNREGISTER != 0 and t.rseq.area == area and t.rseq.sig != @as(u32, @truncate(sig))) return err(.PERM);
    rseq.register(t, area, @truncate(len), @truncate(flags), @truncate(sig)) catch |e| return switch (e) {
        error.Invalid => err(.INVAL),
        error.Busy => err(.BUSY),
        error.Fault => err(.FAULT),
    };
    return 0;
}

/// `getcpu`: the CPU the caller runs on, and its NUMA node (always 0),
/// at the addresses given (either may be null).
fn sysGetcpu(cpu_out: u64, node_out: u64) u64 {
    const id: u32 = @intCast(percpu.current().id);
    const node: u32 = 0;
    if (cpu_out != 0) uaccess.copyToUser(cpu_out, std.mem.asBytes(&id)) catch return err(.FAULT);
    if (node_out != 0) uaccess.copyToUser(node_out, std.mem.asBytes(&node)) catch return err(.FAULT);
    return 0;
}

/// `set_robust_list`: a thread's list of locks to mark as abandoned if it
/// dies holding them. The address is checked and otherwise ignored: a
/// thread that dies takes its process with it (there is no shared memory
/// between processes for another one to wait on such a lock in).
fn sysSetRobustList(head: u64, size: u64) u64 {
    if (size != abi.ROBUST_LIST_HEAD_SIZE) return err(.INVAL);
    thread.current().robust_head = head; // walked when the thread ends (`robust.zig`)
    return 0;
}

/// `get_robust_list`: the head the thread `tid` (0: the caller, else one
/// of the caller's process) registered, and its size. `ESRCH`, `EFAULT`.
fn sysGetRobustList(tid: u64, head_ptr: u64, len_ptr: u64) u64 {
    const me = thread.current();
    const p = me.process orelse return err(.SRCH);
    var head: u64 = 0;
    if (tid == 0 or tid == me.id) {
        head = me.robust_head;
    } else {
        head = proc.robustHeadOf(p, tid) orelse return err(.SRCH);
    }
    if (!toUser(head_ptr, head) or !toUser(len_ptr, @as(u64, abi.ROBUST_LIST_HEAD_SIZE))) return err(.FAULT);
    return 0;
}

fn sysFstat(fd: u64, ptr: u64) u64 {
    if (lacks(fd, "stat")) return err(.PERM);
    var st: abi.Stat = undefined;
    if (statFd(fd, &st)) |e| return e;
    return if (toUserFrom(ptr, &st)) 0 else err(.FAULT);
}

/// What `fstat` says about descriptor `fd`, in `st`; an error number, or
/// null.
fn statFd(fd: u64, st: *abi.Stat) ?u64 {
    const of = getFileAny(fd) orelse return err(.BADF);
    defer putFile(of);
    return statOpen(of, st);
}

/// What `fstat` says about the open file `of`, in `st`; an error number,
/// or null.
fn statOpen(of: *OpenFile, st: *abi.Stat) ?u64 {
    st.* = .{};
    // A device opened by a node: what `stat` said of the node (a slave
    // of a pseudo-terminal as its node in `/dev/pts` is, below).
    if (of.device.rdev != 0 and of.kind != .pty_slave) {
        st.* = deviceStat(&of.device);
        return null;
    }
    switch (of.kind) {
        .console => {
            // What `stat` says of `/dev/console`, the name
            // `/proc/<pid>/fd` gives it: glibc's `ttyname` takes the two
            // for one by their device, inode and number.
            statNodeInto("/dev/console", null, .{ .type = .char, .rdev = devices.standardOf(.console).rdev() }, st);
            st.blksize = 1024;
        },
        .pipe_read, .pipe_write, .pipe_both => {
            st.mode = abi.S.IFIFO | 0o600;
            st.blksize = kpipe.SIZE;
        },
        // (Opened by a node always: above.)
        .null_device, .zero_device, .random_device, .full_device => st.mode = abi.S.IFCHR | 0o666,
        .directory => return statHeldDir(of.dir.?, st),
        // No file of any kind: what Linux says of its anonymous files.
        .eventfd, .epoll, .signalfd, .inotify, .pidfd, .timerfd, .sync_file, .syncobj => st.mode = 0o600,
        .drm, .pcidev, .served => st.mode = abi.S.IFCHR | 0o600, // (opened by its node always: above)
        .socket => st.mode = abi.S.IFSOCK | 0o777,
        .pty_master => st.* = ptmxStat(),
        .pty_slave => st.* = ptsStat(of.pty.index, of.pty.uid, of.pty.gid, of.pty.mode),
        .input => st.mode = abi.S.IFCHR | 0o600, // (opened by a node always: above)
        .path => return statName(of, st),
        .file => if (devnode.of(&of.node)) |d| {
            st.* = blockStat(d);
        } else {
            // (A text of `/proc`'s or `/sys`'s: its node has the number and
            // device `stat` gives, and its text's length.)
            fileStat(&of.node, st);
        },
    }
    return null;
}

/// `directoryStat` of the held directory `d`, or with `above` of the
/// directory above it, at `path`, by the handle its filesystem knows it
/// by, where the tree of held directories has it (`vfs.dirs.handlesOf`:
/// a filesystem whose handles of directories last), in the mount `d` is
/// held through: no path is walked for it. False where there is none to
/// ask by (the one above the root of its mount is another mount's), or a
/// directory was renamed or removed since the path was read (at the
/// count `seen`, `vfs.dirs.seen`): the caller asks by the path. In a
/// frame of its own, so that nothing of it is in the frame the path is
/// asked from.
noinline fn heldStat(d: *const vfs.Dir, seen: u64, above: bool, path: []const u8, st: *abi.Stat) bool {
    if (d.node == null) return false;
    const handles = vfs.dirs.handlesOf(d);
    const back: usize = if (above) 2 else 1;
    if (handles.len < back) return false;
    const handle = handles[handles.len - back];
    if (handle == 0 or handle == vfs.dirs.GONE or !vfs.dirs.still(seen)) return false;
    const found: vfs.Walked = .{ .instance = d.place.instance, .slot = d.place.slot, .kind = .directory, .handle = handle };
    st.* = directoryStat(path, &found);
    return true;
}

/// `statOpen` of a descriptor that is a name and nothing else
/// (`open_file.Kind.path`; a device's node is said by what was noted of
/// it when the descriptor was made): what `stat` says of the name now, a
/// link at its end not followed. `ENOENT` if nothing has the name any
/// more.
noinline fn statName(of: *const OpenFile, st: *abi.Stat) ?u64 {
    if (of.path.len == 0) return err(.NOENT);
    const given: Path = .{ .storage = &.{}, .text = of.path, .directory_wanted = false };
    const what = namedWalked(&given);
    const r = statInto(&what, &given, abi.AT_SYMLINK_NOFOLLOW, st);
    return if (r == AGAIN) err(.NOENT) else r;
}

/// `statOpen` of an open directory: what `stat` says of it where it is
/// now. One that was removed is a directory with no name left (no links,
/// as Linux's), on the device and with the number its last path gives:
/// its filesystem is not asked by a path that may be another's by now.
///
/// Its filesystem is asked by its handle of the directory where that
/// lasts (`heldStat`), else by the path it has now, with no rename of
/// a directory and no `rmdir` beside the asking: one in progress is
/// waited for, and one that began meanwhile has it asked again
/// (`vfs.dirs`).
noinline fn statHeldDir(d: *const vfs.Dir, st: *abi.Stat) ?u64 {
    var tries: u8 = 0;
    var locked = false;
    defer if (locked) vfs.dirs.movesUnlock();
    while (true) : (tries += 1) {
        if (tries < Path.AGAIN_TRIES) {
            vfs.dirs.awaitMoves();
        } else if (!locked) {
            vfs.dirs.movesLock();
            locked = true;
        }
        const now = DirText.of(d) orelse return err(.NOMEM);
        defer now.deinit();
        if (now.gone) {
            statGoneDir(d, now.text, st);
            return null;
        }
        if (!heldStat(d, now.seen, false, now.text, st)) st.* = directoryStat(now.text, null);
        if (locked or vfs.dirs.steady(now.seen)) return null;
    }
}

/// Whether the calling thread may do `mask` to the held directory `d`,
/// by its bits and owner as `fstat` says them (`statHeldDir`): `fchdir`
/// searches it, and an `open` of it through a link to it reads it. Nothing
/// is read of it for a caller whose capabilities allow it anyway.
fn heldDirMay(d: *const vfs.Dir, mask: u32) bool {
    if (perm.mayAnyway(mask, true)) return true;
    const a = heldDirAttrs(d) orelse return true; // (the call finds that out itself)
    return perm.may(a, mask, true);
}

/// The bits, owner and group of the held directory `d`, as `fstat` says
/// them (`statHeldDir`); null if they cannot be said.
fn heldDirAttrs(d: *const vfs.Dir) ?vfs.Attrs {
    var st: abi.Stat = undefined;
    if (statHeldDir(d, &st) != null) return null;
    return .{ .mode = @truncate(st.mode & 0o7777), .uid = st.uid, .gid = st.gid };
}

/// `statHeldDir` of a directory that was removed: what `stat` said of it
/// just before (kept by whoever removed it, `lastStat`), with no link
/// left, as Linux's. One nobody noted (removed by the kernel itself) is
/// a directory with no links, on the device and with the number its
/// last path gives.
fn statGoneDir(d: *const vfs.Dir, was_at: []const u8, st: *abi.Stat) void {
    if (vfs.dirs.lastOf(d, @ptrCast(st))) return;
    st.* = .{};
    st.nlink = 0;
    st.mode = abi.S.IFDIR | 0o755;
    st.dev = vfs.devAt(was_at);
    st.ino = pathIno(was_at, "");
}

comptime {
    std.debug.assert(@sizeOf(abi.Stat) == vfs.dirs.LAST and @alignOf(abi.Stat) <= 8);
}

/// What `stat` says of the directory at `path`, as it is kept for
/// whoever holds that directory once it is removed (`vfs.last_stat`,
/// `vfs.dirs.Dir.last`): with no link left.
fn lastStat(path: []const u8, out: *[vfs.dirs.LAST]u8) bool {
    const st: *abi.Stat = @ptrCast(@alignCast(out));
    st.* = directoryStat(path, null);
    st.nlink = 0;
    return true;
}

/// `statx`: `newfstatat` in Linux's newer structure, which the Zig
/// standard library uses. Every field `mask` may ask for is given
/// (`STATX_BASIC_STATS`); there are no birth times. `AT_STATX_*` sync
/// flags are accepted: nothing is cached elsewhere.
noinline fn sysStatx(dirfd: u64, path_ptr: u64, flags: u64, mask: u64, buf: u64) u64 {
    // (From a directory: by its object first. Either way from a frame
    // of its own, with this one gone.)
    if (fdArg(dirfd) != CWD) return @call(.always_tail, statxFromDir, .{ dirfd, path_ptr, flags, mask, buf });
    return @call(.always_tail, statxByText, .{ dirfd, path_ptr, flags, mask, buf });
}

/// `statx`'s structure made from `st`, at `buf`. (Not in `sysStatx`'s
/// frame, which is on the stack while the path is looked up.)
noinline fn statxToUser(buf: u64, st: *const abi.Stat) u64 {
    const ts = struct {
        fn of(t: abi.TimeSpec) abi.StatxTimestamp {
            return .{ .sec = t.sec, .nsec = @intCast(t.nsec) };
        }
    }.of;
    const x: abi.Statx = .{
        .mask = 0x7FF, // STATX_BASIC_STATS
        .blksize = @intCast(st.blksize),
        .nlink = @intCast(st.nlink),
        .uid = st.uid,
        .gid = st.gid,
        .mode = @intCast(st.mode & 0xFFFF),
        .ino = st.ino,
        .size = @bitCast(st.size),
        .blocks = @bitCast(st.blocks),
        .atime = ts(st.atime),
        .ctime = ts(st.ctime),
        .mtime = ts(st.mtime),
        .rdev_major = @intCast((st.rdev >> 8) & 0xFFF),
        .rdev_minor = @intCast(st.rdev & 0xFF),
        .dev_major = @intCast((st.dev >> 8) & 0xFFF),
        .dev_minor = @intCast(st.dev & 0xFF),
    };
    return if (toUser(buf, x)) 0 else err(.FAULT);
}

/// `preadv` and `pwritev` (and their `2` forms with `flags` 0): `pread64`
/// and `pwrite64` over the buffers of an `iovec` array, one after the
/// other from `offset`. `ESPIPE` for what is not a file, as `pread64`.
fn sysPreadv(fd: u64, iov: u64, count: u64, offset: u64, write: bool) u64 {
    if (if (write) lacks(fd, "write") else lacks(fd, "read")) return err(.BADF);
    if (count > abi.IOV_MAX) return err(.INVAL);
    if (offset > std.math.maxInt(i64)) return err(.INVAL);
    var total: u64 = 0;
    for (0..count) |i| {
        const v = readIoVec(iov, i) orelse return err(.FAULT);
        total = std.math.add(u64, total, v.len) catch return err(.INVAL);
        if (total > abi.MAX_RW_COUNT) return err(.INVAL);
    }
    var done: u64 = 0;
    for (0..count) |i| {
        const v = readIoVec(iov, i) orelse break;
        if (v.len == 0) continue;
        if (write and done != 0 and atSizeLimit(fd, offset + done)) break; // as in `writev`
        const n = if (write) sysPwrite(fd, v.base, v.len, offset + done) else sysPread(fd, v.base, v.len, offset + done);
        if (abi.isError(n)) return if (done == 0) n else done;
        done += n;
        if (n < v.len) break;
    }
    return done;
}

/// `fcntl`: duplicating (`F_DUPFD`, `F_DUPFD_CLOEXEC`), the descriptor
/// flag `FD_CLOEXEC`, the status flags (of which only `O_NONBLOCK` can be
/// changed), record locks (the POSIX and the open-file-description
/// kinds) and `memfd` seals.
fn sysFcntl(fd: u64, command: u64, arg: u64) u64 {
    const of = getFileAny(fd) orelse return err(.BADF);
    defer putFile(of);
    const p = thread.current().process.?;
    // A descriptor of a name only: its own flags and copies of it, and
    // what it was made with (Linux's `check_fcntl_cmd`: `EBADF` for the
    // rest).
    if (of.path_flags != 0 and command > 3 and command != 1030) return err(.BADF);
    switch (command) {
        0, 1030 => return sysDup(fd, arg, command == 1030), // F_DUPFD, F_DUPFD_CLOEXEC
        1, 2 => { // F_GETFD, F_SETFD: FD_CLOEXEC, the only descriptor flag
            if (command == 2) return setCloexec(fd, arg & 1 != 0);
            const held = p.files_lock.acquire();
            defer p.files_lock.release(held);
            if (fd >= p.files.len or p.files[nospec.index(fd, p.files.len)] != of) return err(.BADF); // closed meanwhile
            return @intFromBool(p.fd_info[nospec.index(fd, p.files.len)].cloexec);
        },
        3 => { // F_GETFL
            if (of.path_flags != 0) return of.path_flags;
            const access: u64 = switch (of.kind) {
                .console, .null_device, .zero_device, .random_device, .full_device, .eventfd, .socket, .pty_master, .pty_slave, .pidfd, .timerfd => abi.O.RDWR,
                .epoll, .signalfd, .inotify, .sync_file, .syncobj => abi.O.RDONLY,
                .drm, .pcidev, .served => if (!of.readable) @as(u64, abi.O.WRONLY) else if (of.writable) @as(u64, abi.O.RDWR) else abi.O.RDONLY,
                .file => (if (!of.readable) @as(u64, abi.O.WRONLY) else if (of.writable) @as(u64, abi.O.RDWR) else abi.O.RDONLY) |
                    (if (of.append) @as(u64, abi.O.APPEND) else 0),
                .pipe_read => abi.O.RDONLY,
                .directory => abi.O.RDONLY | abi.O.DIRECTORY,
                .pipe_write => abi.O.WRONLY,
                .pipe_both => abi.O.RDWR,
                .input => if (!of.readable) abi.O.WRONLY else if (of.writable) abi.O.RDWR else abi.O.RDONLY,
                .path => unreachable, // (made with `O_PATH` always: above)
            };
            return access | if (nonblocking(of)) @as(u64, abi.O.NONBLOCK) else 0;
        },
        4 => { // F_SETFL: only O_NONBLOCK can change
            // `O_NOATIME` asked only by the owner, as `open` asks it
            // (Linux's `setfl`); nothing is kept of it.
            if (arg & abi.O.NOATIME != 0) if (setflNoatimeRefused(of)) |e| return e;
            open_file.setNonblocking(of, arg & abi.O.NONBLOCK != 0);
            return 0;
        },
        5, 6, 7 => return if (lacks(fd, "lock")) err(.PERM) else recordLock(p, of, arg, command == 5, command == 7, false), // F_GETLK, F_SETLK, F_SETLKW
        36, 37, 38 => return if (lacks(fd, "lock")) err(.PERM) else recordLock(p, of, arg, command == 36, command == 38, true), // the F_OFD_ forms
        abi.F_ADD_SEALS, abi.F_GET_SEALS => {
            // Only a memory object has seals (Linux: EINVAL for others).
            const o = (if (of.kind == .file) memfd.fromNode(&of.node) else null) orelse return err(.INVAL);
            if (command == abi.F_GET_SEALS) return memfd.getSeals(o);
            if (!of.writable) return err(.PERM);
            memfd.addSeals(o, @truncate(arg)) catch |e| return switch (e) {
                error.NotPermitted => err(.PERM),
                error.Busy => err(.BUSY),
                error.Invalid => err(.INVAL),
            };
            return 0;
        },
        else => return err(.INVAL),
    }
}

/// The descriptor `fd`'s close-on-exec flag set or cleared (`fcntl`'s
/// `F_SETFD`, `ioctl`'s `FIOCLEX` and `FIONCLEX`): `EBADF` if it was
/// closed meanwhile.
fn setCloexec(fd: u64, on: bool) u64 {
    const p = thread.current().process.?;
    const held = p.files_lock.acquire();
    defer p.files_lock.release(held);
    if (fd >= p.files.len or p.files[nospec.index(fd, p.files.len)] == null) return err(.BADF);
    p.fd_info[nospec.index(fd, p.files.len)].cloexec = on;
    return 0;
}

/// `fcntl`'s `F_SETFL` with `O_NOATIME` of the open file `of`: only by
/// the owner of what it is open on, or with `CAP_FOWNER` (`EPERM`); what
/// has no owner of a filesystem's (a pipe, a socket) asks nothing. Null
/// to go on.
fn setflNoatimeRefused(of: *OpenFile) ?u64 {
    if (perm.ownerAnyway()) return null;
    const owner: u32 = if (of.device.rdev != 0) of.device.uid else switch (of.kind) {
        .file => if (of.generated == null) vfs.attrsOfNode(&of.node).uid else return null,
        .directory => (heldDirAttrs(of.dir.?) orelse return null).uid,
        else => return null,
    };
    return if (perm.mayNoatime(owner)) null else err(.PERM);
}

/// `struct flock`, of the record-lock commands of `fcntl`.
const Flock = extern struct {
    type: i16,
    whence: i16,
    _pad: u32 = 0,
    start: i64,
    len: i64,
    pid: i32,
    _pad2: u32 = 0,
};

/// The record-lock commands of `fcntl` (`reclock.zig`): `F_GETLK` says
/// what is in the way of a lock (`l_type` `F_UNLCK` if nothing), `F_SETLK`
/// sets or removes one without waiting (`EAGAIN`), `F_SETLKW` waits
/// (`EINTR`). POSIX locks are the process's; the `F_OFD_` forms' are the
/// open file's (`l_pid` must be 0, and `F_GETLK` reports -1 for them).
/// The range is `l_start` from `l_whence` for `l_len` bytes (0: to the
/// end, however it grows; negative: before `l_start`). A read lock needs
/// the file open for reading and a write lock for writing (`EBADF`).
/// `EINVAL` for a range before 0, a bad type or whence, or a file that is
/// not one (a pipe).
fn recordLock(p: *proc.Process, of: *OpenFile, arg: u64, get: bool, wait: bool, ofd: bool) u64 {
    var fl = fromUser(Flock, arg) orelse return err(.FAULT);
    if (of.kind != .file) return err(.INVAL);
    if (ofd and fl.pid != 0) return err(.INVAL);
    const base: i64 = switch (fl.whence) {
        0 => 0, // SEEK_SET
        1 => std.math.cast(i64, open_file.getOffset(of)) orelse return err(.OVERFLOW),
        2 => std.math.cast(i64, vfs.sizeOf(&of.node)) orelse return err(.OVERFLOW),
        else => return err(.INVAL),
    };
    // In signed arithmetic, every bound checked before it becomes an offset.
    var start = std.math.add(i64, base, fl.start) catch return err(.OVERFLOW);
    var end_signed: ?i64 = null; // null: to the end
    if (fl.len > 0) {
        end_signed = std.math.add(i64, start, fl.len) catch return err(.OVERFLOW);
    } else if (fl.len < 0) {
        end_signed = start;
        start = std.math.add(i64, start, fl.len) catch return err(.INVAL);
    }
    if (start < 0) return err(.INVAL);
    const s: u64 = @intCast(start);
    const end: u64 = if (end_signed) |e| @intCast(e) else reclock.TO_END; // e > start >= 0
    const owner: reclock.Owner = if (ofd) .{ .open_file = open_file.id(of) } else .{ .process = p.pid };
    const key: reclock.Key = open_file.lockKey(of);
    const F_RDLCK = 0;
    const F_WRLCK = 1;
    const F_UNLCK = 2;
    if (fl.type != F_RDLCK and fl.type != F_WRLCK and fl.type != F_UNLCK) return err(.INVAL);
    if (get) {
        if (fl.type == F_UNLCK) return err(.INVAL);
        if (reclock.test_(key, owner, s, end, fl.type == F_WRLCK)) |c| {
            fl.type = if (c.write) F_WRLCK else F_RDLCK;
            fl.whence = 0;
            fl.start = @intCast(c.start);
            fl.len = if (c.end == reclock.TO_END) 0 else @intCast(c.end - c.start);
            fl.pid = switch (c.owner) {
                .process => |pid| @intCast(pid),
                .open_file => -1,
            };
        } else fl.type = F_UNLCK;
        return if (toUser(arg, fl)) 0 else err(.FAULT);
    }
    if (fl.type == F_RDLCK and !of.readable) return err(.BADF);
    if (fl.type == F_WRLCK and !of.writable) return err(.BADF);
    if (ofd) @atomicStore(bool, &of.locked, true, .release) else p.record_locks.store(true, .release);
    reclock.set(key, owner, s, end, switch (fl.type) {
        F_RDLCK => .read,
        F_WRLCK => .write,
        else => .unlock,
    }, !wait) catch |e| return switch (e) {
        error.WouldBlock => err(.AGAIN),
        error.Interrupted => err(.INTR),
        error.NoLocks => err(.NOLCK),
        error.Deadlock => err(.DEADLK),
    };
    return 0;
}

/// `close`: make descriptor `fd` free again. What it referred to goes
/// when its last descriptor does. Returns 0, or `EBADF` if `fd` is not open.
fn sysClose(fd: u64) u64 {
    const p = thread.current().process orelse return err(.BADF);
    const of = blk: {
        const held = p.files_lock.acquire();
        defer p.files_lock.release(held);
        if (fd >= p.files.len) return err(.BADF);
        const slot = &p.files[nospec.index(fd, p.files.len)];
        const of = slot.* orelse return err(.BADF);
        slot.* = null;
        break :blk of;
    };
    proc.descriptorClosed(p, of);
    // The last of a socket with `SO_LINGER`: the close may wait first.
    // (Nobody else can take this file any more; one in a call on it now
    // lets it go without waiting.)
    if (of.kind == .socket and @atomicLoad(u32, &of.refs, .acquire) == 1 and !thread.dying()) ksocket.lingerBeforeClose(of.socket);
    // A file written: an error its write-back met since this open file
    // last told one (`vfs.flush`). The descriptor is closed all the same,
    // as on Linux.
    const told: u64 = if (of.kind == .file and of.writable) (if (vfs.flush(&of.node)) |_| 0 else |e| vfsError(e)) else 0;
    putFile(of); // the descriptor's reference; a call in flight keeps its own
    return told;
}

/// `close_range(first, last, flags)`: close every descriptor from `first`
/// to `last` (both `unsigned int`; `~0` for all from `first` on), as
/// `close` would, the ones not open skipped; with `CLOSE_RANGE_CLOEXEC`
/// mark them close-on-exec instead. glibc's `closefrom` is this, and
/// tmux closes what it inherited with it when it becomes a server.
/// `CLOSE_RANGE_UNSHARE` asks for the table to be the caller's own
/// first, which it is unless the process has other threads: then
/// `EINVAL`, as the threads of a MyOS process share one table. `EINVAL`
/// for `first` after `last` or other flags.
fn sysCloseRange(first_arg: u64, last_arg: u64, flags: u64) u64 {
    const first: u32 = @truncate(first_arg);
    const last: u32 = @truncate(last_arg);
    if (flags & ~@as(u64, abi.CLOSE_RANGE.UNSHARE | abi.CLOSE_RANGE.CLOEXEC) != 0 or first > last) return err(.INVAL);
    const p = thread.current().process orelse return err(.BADF);
    if (flags & abi.CLOSE_RANGE.UNSHARE != 0 and @atomicLoad(u32, &p.thread_count, .acquire) > 1) return err(.INVAL);
    const end: u64 = @min(@as(u64, last) + 1, p.files.len);
    if (flags & abi.CLOSE_RANGE.CLOEXEC != 0) {
        const held = p.files_lock.acquire();
        defer p.files_lock.release(held);
        var fd: u64 = first;
        while (fd < end) : (fd += 1) {
            if (p.files[fd] != null) p.fd_info[fd].cloexec = true;
        }
        return 0;
    }
    // One at a time, as `close` does each: closing may wait (a socket
    // that lingers), which it must not with the table's lock held.
    var fd: u64 = first;
    while (fd < end) : (fd += 1) _ = sysClose(fd);
    return 0;
}

/// Copy a value of type `T` from the user address `ptr`, or null if it
/// cannot be read.
fn fromUser(comptime T: type, ptr: u64) ?T {
    var value: T = undefined;
    uaccess.copyFromUser(std.mem.asBytes(&value), ptr) catch return null;
    return value;
}

/// Copy `value` to the user address `ptr`. False if it cannot be written.
fn toUser(ptr: u64, value: anytype) bool {
    uaccess.copyToUser(ptr, std.mem.asBytes(&value)) catch return false;
    return true;
}

/// `toUser` of what `value` points to: no copy of it in the caller's
/// frame (one that is on the stack under deep calls before it).
fn toUserFrom(ptr: u64, value: anytype) bool {
    uaccess.copyToUser(ptr, std.mem.asBytes(value)) catch return false;
    return true;
}

/// Bits of the signals that cannot be blocked, caught or ignored.
const UNBLOCKABLE: u64 = (1 << (abi.SIGKILL - 1)) | (1 << (abi.SIGSTOP - 1));

/// `rt_sigaction`: set what signal `sig` does and return what it did
/// before; either pointer may be null (`signal.zig` delivers them). `EINVAL` for a signal that does not exist, for changing
/// `SIGKILL` or `SIGSTOP`, and for a mask of the wrong size; `EFAULT`.
fn sysSigAction(sig: u64, act: u64, old: u64, set_size: u64) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    if (set_size != abi.SIGSET_SIZE or sig < 1 or sig > abi.NSIG) return err(.INVAL);
    // Copied in and out without the lock: the program's memory may fault.
    var new: ?abi.SigAction = null;
    if (act != 0) {
        if (sig == abi.SIGKILL or sig == abi.SIGSTOP) return err(.INVAL);
        var a = fromUser(abi.SigAction, act) orelse return err(.FAULT);
        a.mask &= ~UNBLOCKABLE;
        new = a;
    }
    const before = blk: {
        const held = p.signal_lock.acquire();
        defer p.signal_lock.release(held);
        const slot = &p.signal_actions[nospec.index(sig - 1, abi.NSIG)];
        const b = slot.*;
        if (new) |a| slot.* = a;
        break :blk b;
    };
    // Set to ignored: what is pending of it goes (POSIX).
    if (new) |a| if (a.handler == 1) {
        _ = p.signal_pending.fetchAnd(~signal.bit(@intCast(sig)), .acq_rel);
    };
    if (old != 0 and !toUser(old, before)) return err(.FAULT);
    return 0;
}

/// `rt_sigprocmask`: change the calling thread's set of blocked signals
/// (`how` says whether `set` is added, removed or replaces it) and return
/// the previous set; either pointer may be null.
fn sysSigProcMask(how: u64, set: u64, old: u64, set_size: u64) u64 {
    if (set_size != abi.SIGSET_SIZE) return err(.INVAL);
    const me = thread.current();
    const before = me.signal_mask;
    if (set != 0) {
        const bits = fromUser(u64, set) orelse return err(.FAULT);
        const new = switch (how) {
            abi.SIG.BLOCK => before | bits,
            abi.SIG.UNBLOCK => before & ~bits,
            abi.SIG.SETMASK => bits,
            else => return err(.INVAL),
        };
        if (old != 0 and !toUser(old, before)) return err(.FAULT);
        me.signal_mask = new & ~UNBLOCKABLE;
        return 0;
    }
    if (old != 0 and !toUser(old, before)) return err(.FAULT);
    return 0;
}

/// `sigaltstack`: set the stack the calling thread's signal handlers may
/// run on and return the previous one; either pointer may be null.
/// `ENOMEM` for a stack smaller than `MINSIGSTKSZ`, `EINVAL` for unknown flags.
fn sysSigAltStack(new_ptr: u64, old_ptr: u64) u64 {
    const me = thread.current();
    const before = me.signal_stack;
    if (new_ptr != 0) {
        var new = fromUser(abi.SigStack, new_ptr) orelse return err(.FAULT);
        if (new.flags & ~@as(i32, abi.SS.DISABLE) != 0) return err(.INVAL);
        if (new.flags & abi.SS.DISABLE != 0) {
            new = .{}; // disabled: the rest is not looked at
        } else if (new.size < abi.SS.MIN_SIZE) return err(.NOMEM);
        if (old_ptr != 0 and !toUser(old_ptr, before)) return err(.FAULT);
        me.signal_stack = new;
        return 0;
    }
    if (old_ptr != 0 and !toUser(old_ptr, before)) return err(.FAULT);
    return 0;
}

/// `poll`: say which of the `count` descriptors at the user address `fds`
/// have the events asked for. Console output is always writable, an open
/// file always readable, the keyboard not readable through a descriptor
/// yet; a descriptor that is not open gets `POLLNVAL`. If none has an
/// event the call waits out `timeout_ms` (forever if negative) and returns
/// 0: nothing here becomes ready later. `EINVAL` for more descriptors than
/// a process can have open, `EFAULT`.
fn sysPoll(fds: u64, count: u64, timeout_ms: u64) u64 {
    const timeout: i32 = @truncate(@as(i64, @bitCast(timeout_ms)));
    return pollUntil(fds, count, if (timeout < 0) null else timer.userDeadline(@as(u64, @intCast(timeout)) * std.time.ns_per_ms));
}

/// The deadline of a wait given as a `timespec` or a `timeval` (`sec`
/// and `frac`, with `unit` fractions in a second; `timer.userDeadline`);
/// null for a time that is none (negative, or a fraction of a second or
/// more: `EINVAL`).
fn deadlineIn(sec: i64, frac: i64, unit: i64) ?u64 {
    if (sec < 0 or frac < 0 or frac >= unit) return null;
    const per: u64 = @intCast(@divExact(1_000_000_000, unit));
    const ns: u64 = @as(u64, @intCast(@min(sec, 1 << 33))) * NS_PER_SEC + @as(u64, @intCast(frac)) * per;
    return timer.userDeadline(ns);
}

/// What is left until `deadline` (`deadlineIn`'s, the slack after the
/// time asked for not counted), as a `timespec` or a `timeval` (`unit`
/// fractions in a second): what `select`, `pselect6` and `ppoll` write
/// back over the time they were given, as Linux does.
fn leftUntil(deadline: u64, unit: i64) abi.TimeSpec {
    const ns = (deadline -| kclock.nanos()) -| timer.slackNs();
    const per: u64 = @intCast(@divExact(1_000_000_000, unit));
    return .{ .sec = @intCast(ns / NS_PER_SEC), .nsec = @intCast(ns % NS_PER_SEC / per) };
}

/// The signals `ppoll` and `pselect6` have blocked while they wait,
/// instead of the thread's own (`epoll_pwait`'s way): `begin` puts the
/// mask at `ptr` in place (nothing for a null one), `end` the thread's
/// own back, unless a handler is about to run, whose frame takes it
/// (`signal.zig`).
const WaitMask = struct {
    set: bool = false,

    fn begin(ptr: u64, size: u64) error{ Invalid, Fault }!WaitMask {
        if (ptr == 0) return .{};
        if (size != abi.SIGSET_SIZE) return error.Invalid;
        const mask = fromUser(u64, ptr) orelse return error.Fault;
        const t = thread.current();
        t.signal_saved_mask = t.signal_mask;
        t.signal_mask = mask & ~signal.UNBLOCKABLE;
        return .{ .set = true };
    }

    fn end(self: WaitMask) void {
        if (!self.set) return;
        const t = thread.current();
        if (!signal.pending(t)) {
            if (t.signal_saved_mask) |m| t.signal_mask = m;
            t.signal_saved_mask = null;
        }
    }
};

/// `ppoll`: `poll` with its wait as a `timespec` (null: for ever), which
/// is written back as what was left of it, and with the signals of
/// `sigmask` blocked while it waits instead of the thread's own.
/// `EINVAL` for a time that is none or a mask of another size, `EFAULT`.
fn sysPpoll(f: *const arch.Frame) u64 {
    var deadline: ?u64 = null;
    if (f.rdx != 0) {
        const ts = fromUser(abi.TimeSpec, f.rdx) orelse return err(.FAULT);
        deadline = deadlineIn(ts.sec, ts.nsec, 1_000_000_000) orelse return err(.INVAL);
    }
    const mask = WaitMask.begin(f.r10, f.r8) catch |e| return err(if (e == error.Fault) .FAULT else .INVAL);
    defer mask.end();
    const result = pollUntil(f.rdi, f.rsi, deadline);
    // What was left of the wait (a time that cannot be written is left
    // as it was, as on Linux).
    if (deadline) |d| _ = toUser(f.rdx, leftUntil(d, 1_000_000_000));
    return result;
}

/// `select`: its wait is a `timeval` (null: for ever), written back as
/// what was left of it.
fn sysSelect(f: *const arch.Frame) u64 {
    var deadline: ?u64 = null;
    if (f.r8 != 0) {
        const tv = fromUser(abi.TimeVal, f.r8) orelse return err(.FAULT);
        deadline = deadlineIn(tv.sec, tv.usec, 1_000_000) orelse return err(.INVAL);
    }
    const result = selectUntil(f.rdi, .{ f.rsi, f.rdx, f.r10 }, deadline);
    if (deadline) |d| {
        const left = leftUntil(d, 1_000_000);
        _ = toUser(f.r8, abi.TimeVal{ .sec = left.sec, .usec = left.nsec });
    }
    return result;
}

/// `pselect6`: `select` with its wait as a `timespec`, and with the
/// signals of a mask blocked while it waits instead of the thread's
/// own; the sixth argument points at the mask's address and its size
/// (null: no mask).
fn sysPselect6(f: *const arch.Frame) u64 {
    var deadline: ?u64 = null;
    if (f.r8 != 0) {
        const ts = fromUser(abi.TimeSpec, f.r8) orelse return err(.FAULT);
        deadline = deadlineIn(ts.sec, ts.nsec, 1_000_000_000) orelse return err(.INVAL);
    }
    var sig: [2]u64 = .{ 0, 0 };
    if (f.r9 != 0) sig = fromUser([2]u64, f.r9) orelse return err(.FAULT);
    const mask = WaitMask.begin(sig[0], sig[1]) catch |e| return err(if (e == error.Fault) .FAULT else .INVAL);
    defer mask.end();
    const result = selectUntil(f.rdi, .{ f.rsi, f.rdx, f.r10 }, deadline);
    if (deadline) |d| _ = toUser(f.r8, leftUntil(d, 1_000_000_000));
    return result;
}

/// `select` and `pselect6` until `deadline` (`clock.nanos`; null: for ever):
/// which of the descriptors below `nfds` named in the three sets at
/// `sets` (to read, to write, with something exceptional; each a null
/// address or a bitmap of `nfds` bits in 64-bit words) are ready, as
/// `poll` has it: readable with data, an end of file, a hang-up or an
/// error; writable with room or an error; nothing here is exceptional.
/// The sets are written back with only the ready ones, and their number
/// (a descriptor counted in each set it is ready in) returned; 0, and
/// empty sets, when the time ran out. A wait that a signal ends leaves
/// the sets as they were. `EBADF` for a descriptor in a set that is not
/// open, `EINVAL` for a negative `nfds` (more than a process can have
/// open is as many as it can), `ENOMEM`, `EFAULT`.
fn selectUntil(nfds: u64, sets: [3]u64, deadline: ?u64) u64 {
    const asked: i32 = @truncate(@as(i64, @bitCast(nfds)));
    if (asked < 0) return err(.INVAL);
    const n: usize = @min(@as(usize, @intCast(asked)), proc.MAX_FILES);
    const words = (n + 63) / 64;
    // What was asked and what is ready, three sets each: in place for a
    // word (the first 64 descriptors: nearly every caller), else from
    // the heap.
    var small: [6]u64 = undefined;
    const bits: []u64 = if (words <= 1) &small else heap.allocator.alloc(u64, 6 * words) catch return err(.NOMEM);
    defer if (words > 1) heap.allocator.free(bits);
    const want = bits[0 .. 3 * words];
    const got = bits[3 * words ..][0 .. 3 * words];
    var watched: usize = 0;
    for (sets, 0..) |at, s| {
        const set = want[s * words ..][0..words];
        @memset(set, 0);
        if (at == 0 or words == 0) continue;
        uaccess.copyFromUser(std.mem.sliceAsBytes(set), at) catch return err(.FAULT);
        // (Bits from `nfds` up in the last word are not looked at.)
        if (n % 64 != 0) set[words - 1] &= (@as(u64, 1) << @intCast(n % 64)) - 1;
        for (set) |w| watched += @popCount(w);
    }
    // What makes a descriptor ready in each set (Linux's POLLIN_SET,
    // POLLOUT_SET and POLLEX_SET).
    const in_bits: i16 = abi.POLL.IN | abi.POLL.RDNORM;
    const out_bits: i16 = abi.POLL.OUT | abi.POLL.WRNORM;
    const ready_for = [3]i16{ in_bits | abi.POLL.HUP | abi.POLL.ERR, out_bits | abi.POLL.ERR, abi.POLL.PRI };
    var waiter = readiness.Waiter.init();
    var hooks: Hooks = .{};
    defer hooks.release();
    hooks.reserve(watched) catch return err(.NOMEM);
    var first = true;
    while (true) {
        waiter.arm(); // before looking: a change after it ends the wait
        @memset(got, 0);
        var ready: u64 = 0;
        for (0..n) |fd| {
            const word = fd / 64;
            const bit = @as(u64, 1) << @intCast(fd % 64);
            var events: i16 = 0;
            if (want[word] & bit != 0) events |= in_bits;
            if (want[words + word] & bit != 0) events |= out_bits;
            if (want[2 * words + word] & bit != 0) events |= abi.POLL.PRI;
            if (events == 0) continue;
            const of = getFileRevoked(fd) orelse return err(.BADF);
            defer putFile(of);
            if (lacks(fd, "poll")) return err(.BADF); // as if not open: nothing to wait for through it
            if (first) hooks.add(of, &waiter); // before its state is looked at
            const state = pollState(of, events);
            for (ready_for, 0..) |mask, s| {
                if (want[s * words + word] & bit != 0 and state & mask != 0) {
                    got[s * words + word] |= bit;
                    ready += 1;
                }
            }
        }
        first = false;
        const outcome: readiness.Outcome = if (ready != 0) .changed else readiness.wait(&waiter, deadline);
        if (ready == 0 and outcome == .changed) continue;
        if (outcome == .interrupted) return err(.INTR);
        // Ready, or out of time: the sets with the ready ones only.
        for (sets, 0..) |at, s| {
            if (at == 0 or words == 0) continue;
            uaccess.copyToUser(at, std.mem.sliceAsBytes(got[s * words ..][0..words])) catch return err(.FAULT);
        }
        return ready;
    }
}

/// `poll` and `ppoll` until `deadline` (`clock.nanos`; null: for ever).
fn pollUntil(fds: u64, count: u64, deadline: ?u64) u64 {
    if (count > proc.MAX_FILES) return err(.INVAL);
    // Hooked to each object it watches (`readiness.zig`), on the first
    // look, as Linux's poll: only their changes wake it.
    var waiter = readiness.Waiter.init();
    var hooks: Hooks = .{};
    defer hooks.release();
    hooks.reserve(count) catch return err(.NOMEM);
    var first = true;
    while (true) {
        waiter.arm(); // before looking: a change after it ends the wait
        var ready: u64 = 0;
        for (0..count) |i| {
            const at = fds + i * @sizeOf(abi.PollFd);
            var entry = fromUser(abi.PollFd, at) orelse return err(.FAULT);
            entry.revents = 0;
            if (entry.fd >= 0) {
                if (getFileRevoked(@intCast(entry.fd))) |of| {
                    if (lacks(@intCast(entry.fd), "poll")) {
                        entry.revents = abi.POLL.NVAL; // as if not open: nothing to wait for through it
                    } else {
                        if (first) hooks.add(of, &waiter); // before its state is looked at
                        entry.revents = pollState(of, entry.events);
                    }
                    putFile(of);
                } else entry.revents = abi.POLL.NVAL;
            }
            if (entry.revents != 0) ready += 1;
            if (!toUser(at, entry)) return err(.FAULT);
        }
        first = false;
        if (ready != 0) return ready;
        // Nothing yet: until one of the objects reports a change.
        switch (readiness.wait(&waiter, deadline)) {
            .changed => {},
            .timed_out => return 0,
            .interrupted => return err(.INTR),
        }
    }
}

/// What a waiter in `poll` or `epoll_wait` hooks to for the object behind
/// `of`; null for what is always ready or never changes (files, devices,
/// directories). The hook keeps the object alive, not the open file.
fn sourceOf(of: *OpenFile) ?*readiness.Source {
    return switch (of.kind) {
        .pipe_read, .pipe_write, .pipe_both => kpipe.sourceOf(of.pipe),
        .console => &tty.source,
        .pty_master, .pty_slave => &of.pty.source,
        .input => &of.input.source,
        .eventfd => &of.eventfd.source,
        .inotify => kinotify.sourceOf(of.inotify),
        .timerfd => &of.timerfd.source,
        .sync_file => &ksync_file.source,
        .socket => ksocket.sourceOf(of.socket),
        .epoll => &of.epoll.source,
        // A signalfd reports its reader's signals: the caller's process.
        .signalfd => if (thread.current().process) |p| &p.signal_source else null,
        .pidfd => kpidfd.sourceOf(of.pidfd),
        .drm => kdrm.sourceOf(of.drm),
        .pcidev => kpcidev.sourceOf(of.pcidev),
        else => null,
    };
}

/// The hooks of one waiter, one for each object it watches: a few in
/// place, more from the heap.
const Hooks = struct {
    small: [8]readiness.Hook = undefined,
    big: []readiness.Hook = &.{},
    n: usize = 0,

    fn reserve(self: *Hooks, count: usize) error{OutOfMemory}!void {
        if (count > self.small.len and count > self.big.len) {
            heap.allocator.free(self.big);
            self.big = &.{};
            self.big = try heap.allocator.alloc(readiness.Hook, count);
        }
    }

    fn slots(self: *Hooks) []readiness.Hook {
        return if (self.big.len != 0) self.big else &self.small;
    }

    /// Hook `w` to the object of `of`, if it has one (and room is left).
    fn add(self: *Hooks, of: *OpenFile, w: *readiness.Waiter) void {
        const s = sourceOf(of) orelse return;
        const all = self.slots();
        if (self.n == all.len) return;
        readiness.watch(&all[self.n], s, w);
        self.n += 1;
    }

    /// Take every hook off again (and keep the room).
    fn clear(self: *Hooks) void {
        for (self.slots()[0..self.n]) |*h| readiness.unwatch(h);
        self.n = 0;
    }

    fn release(self: *Hooks) void {
        self.clear();
        heap.allocator.free(self.big);
        self.big = &.{};
    }
};

/// What `poll` reports for an open file, of the events asked for; hang-up
/// and error are reported whether asked for or not. Pipes and sockets say
/// `POLLRDNORM` and `POLLWRNORM` with `POLLIN` and `POLLOUT`, as on Linux.
fn pollState(of: *OpenFile, events: i16) i16 {
    const in_bits: i16 = abi.POLL.IN | abi.POLL.RDNORM;
    const out_bits: i16 = abi.POLL.OUT | abi.POLL.WRNORM;
    // Taken back (`revoke.zig`): hung up and in error, as Linux's evdev
    // says of a revoked client. An input device says so itself, readable
    // still while events are left in its ring, as there.
    if (of.kind != .input and open_file.isRevoked(of)) return abi.POLL.HUP | abi.POLL.ERR;
    switch (of.kind) {
        // The console can be written to, and read once a line is typed.
        .console => return events & (abi.POLL.OUT | if (tty.readable()) @as(i16, abi.POLL.IN) else 0),
        // A pseudo-terminal's end: hung up once the other end is gone.
        .pty_master, .pty_slave => {
            const st = kpty.state(of.pty, of.kind == .pty_master);
            var r: i16 = 0;
            if (st.readable) r |= events & in_bits;
            if (st.writable) r |= events & out_bits;
            if (st.hung_up) r |= abi.POLL.HUP;
            return r;
        },
        // An input device: writable until revoked, then hung up and in
        // error; readable with a whole packet waiting.
        .input => {
            const st = kevdev.pollState(of.input);
            var r: i16 = if (st.revoked) abi.POLL.HUP | abi.POLL.ERR else events & out_bits;
            if (st.readable) r |= events & in_bits;
            return r;
        },
        .null_device, .zero_device, .random_device, .full_device => return events & (abi.POLL.IN | abi.POLL.OUT),
        .directory => return events & abi.POLL.IN,
        // A file can always be read.
        .file => return events & (abi.POLL.IN | abi.POLL.OUT),
        .pipe_read => {
            const st = kpipe.state(of.pipe);
            var r: i16 = 0;
            if (st.readable) r |= events & in_bits;
            if (st.hung_up) r |= abi.POLL.HUP;
            return r;
        },
        .pipe_both => {
            // Its own reader and writer: never hung up, never broken.
            const st = kpipe.state(of.pipe);
            var r: i16 = 0;
            if (st.readable) r |= events & in_bits;
            if (st.writable) r |= events & out_bits;
            return r;
        },
        .pipe_write => {
            // With no reader left: an error, and still writable while there
            // is room (the write fails at once), as on Linux.
            const st = kpipe.state(of.pipe);
            var r: i16 = 0;
            if (st.writable) r |= events & out_bits;
            if (st.broken) r |= abi.POLL.ERR;
            return r;
        },
        .eventfd => {
            const st = kepoll.eventState(of.eventfd);
            var r: i16 = 0;
            if (st.readable) r |= events & abi.POLL.IN;
            if (st.writable) r |= events & abi.POLL.OUT;
            return r;
        },
        .inotify => return if (kinotify.state(of.inotify).readable) events & abi.POLL.IN else 0,
        .timerfd => return if (ktimerfd.readable(of.timerfd)) events & abi.POLL.IN else 0,
        .sync_file => return if (ksync_file.readable(of.sync_file)) events & abi.POLL.IN else 0,
        // A sync object's descriptor has no `poll`: Linux's default mask.
        .syncobj => return events & (abi.POLL.IN | abi.POLL.OUT | abi.POLL.RDNORM | abi.POLL.WRNORM),
        .socket => {
            const st = ksocket.ready(of.socket);
            var r: i16 = 0;
            if (st.in) r |= events & in_bits;
            if (st.out) r |= events & out_bits;
            if (st.rdhup) r |= events & abi.POLL.RDHUP;
            if (st.hup) r |= abi.POLL.HUP;
            if (st.err) r |= abi.POLL.ERR;
            return r;
        },
        // Readable while a watch on its ready list is ready (`epoll.zig`).
        .epoll => {
            if (events & in_bits == 0) return 0;
            return if (kepoll.anyReady(of.epoll, watchLook)) events & in_bits else 0;
        },
        // Readable while a signal of its set is pending for the caller.
        .signalfd => {
            const t = thread.current();
            const pending = signal.pendingSet(t) & @atomicLoad(u64, &of.signal_mask, .acquire);
            return if (pending != 0) events & abi.POLL.IN else 0;
        },
        // Readable once its process has ended, as Linux 6.1's.
        .pidfd => return if (kpidfd.hasExited(of.pidfd)) events & in_bits else 0,
        // Readable while an event waits to be read.
        .drm => return if (kdrm.readable(of.drm)) events & in_bits else 0,
        // Readable while an interrupt waits to be read.
        .pcidev => return if (kpcidev.readable(of.pcidev)) events & in_bits else 0,
        // Never readable nor writable: it has no `read` or `write`.
        .served => return 0,
        // (Never asked: `poll` does not find a descriptor of a name only.)
        .path => return abi.POLL.NVAL,
    }
}

/// `flock`: an advisory lock on the whole file `fd` is open on, held by
/// its open file (`flock.zig`). `LOCK_SH`, `LOCK_EX`, `LOCK_UN`, with
/// `LOCK_NB` not to wait: then `EWOULDBLOCK` for a lock in the way.
/// What is not a file of a filesystem (a pipe, the terminal) is locked
/// by its open file alone. `EINVAL` for another operation, `EBADF`,
/// `EINTR`, `ENOLCK`.
fn sysFlock(fd: u64, op: u64) u64 {
    if (lacks(fd, "lock")) return err(.PERM);
    const what = op & ~@as(u64, abi.LOCK.NB);
    if (what != abi.LOCK.SH and what != abi.LOCK.EX and what != abi.LOCK.UN) return err(.INVAL);
    const of = getFile(fd) orelse return badFd(fd);
    defer putFile(of);
    const owner = open_file.id(of);
    const key: kflock.Key = if (of.kind == .file)
        open_file.lockKey(of)
    else
        .{ .a = 0, .b = owner };
    if (what == abi.LOCK.UN) {
        kflock.release(key, owner);
        return 0;
    }
    @atomicStore(bool, &of.locked, true, .release);
    kflock.acquire(key, owner, what == abi.LOCK.EX, op & abi.LOCK.NB != 0) catch |e| return switch (e) {
        error.WouldBlock => err(.AGAIN),
        error.Interrupted => err(.INTR),
        error.NoLocks => err(.NOLCK),
    };
    return 0;
}

// Signals taken without a handler, and with a value.

/// `rt_sigqueueinfo` (`tid` null) and `rt_tgsigqueueinfo`: send `sig` to
/// the process `tgid` (or its thread `tid`) with the caller's `siginfo`,
/// whose value the receiver gets (`sigqueue`). A program may not claim
/// the kernel or `tgkill` sent it (`si_code` 0 or above, or `SI_TKILL`)
/// except to itself: `EPERM`, as on Linux; nor send to one it may not
/// signal (`EPERM`, as `kill`). `EAGAIN` when the receiver has
/// as many signals queued as it may; `EINVAL`, `ESRCH`, `EFAULT`.
fn sysSigQueueInfo(tgid: u64, tid: ?u64, sig_arg: u64, info_ptr: u64) u64 {
    const me = thread.current().process orelse return err(.NOSYS);
    if (sig_arg > abi.NSIG) return err(.INVAL);
    const sig: u32 = @intCast(sig_arg);
    var info = fromUser(signal.SigInfo, info_ptr) orelse return err(.FAULT);
    if ((info.code >= 0 or info.code == signal.SI.TKILL) and tgid != me.pid) return err(.PERM);
    if (sig != 0) info.signo = @intCast(sig);
    if (tid) |one| {
        if (tgid != me.pid) return err(.SRCH); // other processes' threads: not reached, as with tgkill (a task in docs/todo.md)
        return switch (proc.signalThreadInfo(me, one, sig, info)) {
            .sent => 0,
            .no_such, .zombie => err(.SRCH),
            .full => err(.AGAIN),
            .not_permitted => err(.PERM),
        };
    }
    return switch (proc.signalPidInfo(tgid, sig, info)) {
        .sent, .zombie => 0,
        .no_such => err(.SRCH),
        .full => err(.AGAIN),
        .not_permitted => err(.PERM),
    };
}

/// `rt_sigtimedwait`: take a pending signal of the set at `set_ptr`, the
/// calling thread's or its process's, without running a handler; wait
/// for one until the time at `ts_ptr` has passed (`EAGAIN`; for ever
/// without one). Returns the signal and writes its `siginfo`. The set is
/// usually blocked, so that nothing else takes them; while the thread
/// waits it takes them out of its mask, as Linux does, so that a signal of
/// the set sent to the process comes to it. `EINTR` for a signal outside
/// the set that a handler took; `EINVAL`, `EFAULT`.
fn sysSigTimedWait(set_ptr: u64, info_ptr: u64, ts_ptr: u64, size: u64) u64 {
    if (size != abi.SIGSET_SIZE) return err(.INVAL);
    const t = thread.current();
    const p = t.process orelse return err(.NOSYS);
    const set = (fromUser(u64, set_ptr) orelse return err(.FAULT)) & ~signal.UNBLOCKABLE;
    var deadline: ?u64 = null;
    if (ts_ptr != 0) {
        const ts = fromUser(abi.TimeSpec, ts_ptr) orelse return err(.FAULT);
        if (ts.sec < 0 or ts.nsec < 0 or ts.nsec >= NS_PER_SEC) return err(.INVAL);
        deadline = timer.userDeadline(@as(u64, @intCast(ts.sec)) *| NS_PER_SEC +| @as(u64, @intCast(ts.nsec)));
    }
    const saved = t.signal_mask;
    defer t.signal_mask = saved;
    while (true) {
        t.signal_mask = saved;
        if (signal.take(t, p, set)) |got| {
            if (info_ptr != 0) {
                var info = got.info orelse signal.SigInfo.fromProcess(got.sig, signal.SI.KERNEL, 0, 0);
                info.signo = @intCast(got.sig);
                if (!toUser(info_ptr, info)) return err(.FAULT);
            }
            return got.sig;
        }
        if (thread.interrupted()) return err(.INTR); // a signal outside the set, or the end
        if (deadline) |d| if (kclock.nanos() >= d) return err(.AGAIN);
        t.signal_mask = saved & ~set;
        // One may have come before the mask let it wake this thread.
        if ((t.signal_pending.load(.acquire) | p.signal_pending.load(.acquire)) & set != 0) continue;
        _ = timer.sleepUntilKillable(deadline orelse kclock.nanos() + NS_PER_SEC);
    }
}

/// `signalfd` and `signalfd4`: a descriptor for the signals of the set at
/// `mask_ptr` (`fd` -1), or a new set for the signalfd `fd`. Reading it
/// takes the reader's pending signals of the set, as `rt_sigtimedwait`
/// does, one `signalfd_siginfo` record each; `poll` and `epoll` see it
/// readable while one is pending. `SFD_NONBLOCK`, `SFD_CLOEXEC`. `EINVAL`
/// for a size other than 8, other flags, or an `fd` that is no signalfd;
/// `EBADF`, `EFAULT`.
fn sysSignalfd(fd: u64, mask_ptr: u64, size: u64, flags: u64) u64 {
    if (size != abi.SIGSET_SIZE) return err(.INVAL);
    if (flags & ~@as(u64, abi.SFD.NONBLOCK | abi.SFD.CLOEXEC) != 0) return err(.INVAL);
    const p = thread.current().process orelse return err(.BADF);
    const mask = (fromUser(u64, mask_ptr) orelse return err(.FAULT)) & ~signal.UNBLOCKABLE;
    if (@as(i32, @truncate(@as(i64, @bitCast(fd)))) != -1) {
        const of = getFile(fd) orelse return badFd(fd);
        defer putFile(of);
        if (of.kind != .signalfd) return err(.INVAL);
        @atomicStore(u64, &of.signal_mask, mask, .release);
        return fd;
    }
    const of = heap.allocator.create(OpenFile) catch return err(.NOMEM);
    of.* = .{ .kind = .signalfd, .signal_mask = mask, .readable = true, .nonblock = flags & abi.SFD.NONBLOCK != 0 };
    return installFileFlags(p, of, 0, flags & abi.SFD.CLOEXEC != 0) orelse {
        open_file.destroy(of);
        return err(.MFILE);
    };
}

/// The record `read` of a signalfd gives for one taken signal: a child's
/// end (`SIGCHLD` from the kernel) has its own layout: who, and its
/// status where the others have a value; so has a POSIX timer's (its
/// ID and overruns where the others have who). Its own function, not inlined:
/// the layouts' temporaries stay out of the frame that waits for the next
/// signal.
noinline fn signalfdRecord(sig: u32, info: signal.SigInfo) abi.SignalfdSiginfo {
    return if (sig == abi.SIGCHLD and info.code > 0) .{
        .signo = sig,
        .errno = info.errno,
        .code = info.code,
        .pid = std.mem.readInt(u32, info.fields[0..4], .little),
        .uid = std.mem.readInt(u32, info.fields[4..8], .little),
        .status = std.mem.readInt(i32, info.fields[8..12], .little),
        .utime = std.mem.readInt(u64, info.fields[16..24], .little),
        .stime = std.mem.readInt(u64, info.fields[24..32], .little),
    } else if (info.code == kposix_timer.SI_TIMER) .{
        // A POSIX timer's: which timer, its overruns and its value.
        .signo = sig,
        .errno = info.errno,
        .code = info.code,
        .tid = std.mem.readInt(u32, info.fields[0..4], .little),
        .overrun = std.mem.readInt(u32, info.fields[4..8], .little),
        .int = std.mem.readInt(i32, info.fields[8..12], .little),
        .ptr = std.mem.readInt(u64, info.fields[8..16], .little),
    } else .{
        .signo = sig,
        .errno = info.errno,
        .code = info.code,
        .pid = std.mem.readInt(u32, info.fields[0..4], .little),
        .uid = std.mem.readInt(u32, info.fields[4..8], .little),
        .int = std.mem.readInt(i32, info.fields[8..12], .little),
        .ptr = std.mem.readInt(u64, info.fields[8..16], .little),
        .addr = std.mem.readInt(u64, info.fields[0..8], .little),
    };
}

/// `read` of a signalfd: a record for each pending signal of its set, as
/// many as fit; waits for one unless the file is non-blocking.
fn signalfdRead(of: *OpenFile, ptr: u64, len: u64) u64 {
    const RECORD = @sizeOf(abi.SignalfdSiginfo);
    if (len < RECORD) return err(.INVAL);
    const t = thread.current();
    const p = t.process orelse return err(.BADF);
    var done: u64 = 0;
    var waiter = readiness.Waiter.init();
    var hook: readiness.Hook = .{};
    readiness.watch(&hook, &p.signal_source, &waiter);
    defer readiness.unwatch(&hook);
    while (true) {
        waiter.arm(); // before looking: a signal after it ends the wait
        const mask = @atomicLoad(u64, &of.signal_mask, .acquire);
        while (done + RECORD <= len) {
            const got = signal.take(t, p, mask) orelse break;
            const info = got.info orelse signal.SigInfo.fromProcess(got.sig, signal.SI.KERNEL, 0, 0);
            const rec = signalfdRecord(got.sig, info);
            if (!toUser(ptr + done, rec)) return if (done == 0) err(.FAULT) else done;
            done += RECORD;
        }
        if (done != 0) return done;
        if (nonblocking(of)) return err(.AGAIN);
        switch (readiness.wait(&waiter, null)) {
            .changed, .timed_out => {},
            .interrupted => return err(.INTR),
        }
    }
}

/// `eventfd` and `eventfd2`: a new counter, starting at `initial`.
/// `EFD_SEMAPHORE`, `EFD_NONBLOCK`, `EFD_CLOEXEC`.
/// `memfd_create`: a file in memory only (`memfd.zig`), open for reading
/// and writing, which can be mapped shared. `EINVAL` for unknown flags,
/// `MFD_HUGETLB` (no large pages for it) or a name longer than 249 bytes;
/// `EFAULT` for a name that cannot be read.
fn sysMemfdCreate(name_ptr: u64, flags: u64) u64 {
    const known = abi.MFD.CLOEXEC | abi.MFD.ALLOW_SEALING | abi.MFD.HUGETLB | abi.MFD.NOEXEC_SEAL | abi.MFD.EXEC;
    if (flags & ~known != 0 or flags & abi.MFD.HUGETLB != 0) return err(.INVAL);
    const p = thread.current().process orelse return err(.BADF);
    var name_buf: [250]u8 = undefined;
    const len = uaccess.copyStringFromUser(&name_buf, name_ptr) catch |e| return switch (e) {
        error.Fault => err(.FAULT),
        error.TooLong => err(.INVAL),
    };
    // `MFD_NOEXEC_SEAL` seals the file (and allows sealing) as Linux does
    // (there are no execute permissions to take away).
    const sealable = flags & (abi.MFD.ALLOW_SEALING | abi.MFD.NOEXEC_SEAL) != 0;
    const o = memfd.create(name_buf[0..len], sealable) catch return err(.NOMEM);
    const of = heap.allocator.create(OpenFile) catch {
        memfd.release(o);
        return err(.NOMEM);
    };
    of.* = .{ .kind = .file, .node = memfd.node(o), .readable = true, .writable = true };
    return installFileFlags(p, of, 0, flags & abi.MFD.CLOEXEC != 0) orelse {
        open_file.destroy(of);
        return err(.MFILE);
    };
}

/// `inotify_init1` (and `inotify_init`, with no flags): a new instance
/// (`inotify.zig`). `IN_NONBLOCK`, `IN_CLOEXEC`; `EINVAL` for others.
fn sysInotifyInit(flags: u64) u64 {
    const IN_NONBLOCK = 0o4000;
    const IN_CLOEXEC = 0o2000000;
    if (flags & ~@as(u64, IN_NONBLOCK | IN_CLOEXEC) != 0) return err(.INVAL);
    const p = thread.current().process orelse return err(.BADF);
    const inst = kinotify.create() catch return err(.NOMEM);
    const of = heap.allocator.create(OpenFile) catch {
        kinotify.destroy(inst);
        return err(.NOMEM);
    };
    of.* = .{ .kind = .inotify, .inotify = inst, .readable = true, .nonblock = flags & IN_NONBLOCK != 0 };
    return installFileFlags(p, of, 0, flags & IN_CLOEXEC != 0) orelse {
        open_file.destroy(of);
        return err(.MFILE);
    };
}

/// `inotify_add_watch`: watch what `path` names (following a link unless
/// `IN_DONT_FOLLOW`; a directory only, with `IN_ONLYDIR`) for the events
/// of `mask`. Returns the watch descriptor. `ENOENT`, `ENOTDIR`,
/// `EEXIST` (`IN_MASK_CREATE` on a path watched already), `EINVAL` for a
/// mask with no event or a descriptor that is not an instance, `ENOSPC`
/// past the watches an instance may have.
fn sysInotifyAddWatch(fd: u64, path_ptr: u64, mask_arg: u64) u64 {
    const mask: u32 = @truncate(mask_arg);
    const of = getFile(fd) orelse return badFd(fd);
    defer putFile(of);
    if (of.kind != .inotify) return err(.INVAL);
    var given = switch (Path.fromFollowing(CWD, path_ptr, mask & kinotify.IN.DONT_FOLLOW == 0)) {
        .path => |p| p,
        .fail => |e| return e,
    };
    defer given.deinit();
    const what = namedWalked(&given);
    if (what == .none) return missing(given.text, &given.walked);
    if (mask & kinotify.IN.ONLYDIR != 0 and what != .directory) return err(.NOTDIR);
    const wd = kinotify.addWatch(of.inotify, given.text, mask) catch |e| return switch (e) {
        error.OutOfMemory => err(.NOMEM),
        error.TooMany => err(.NOSPC),
        error.Exists => err(.EXIST),
        error.Invalid => err(.INVAL),
    };
    return @intCast(wd);
}

/// `inotify_rm_watch`. `EINVAL` for a watch the instance does not have.
fn sysInotifyRmWatch(fd: u64, wd: u64) u64 {
    const of = getFile(fd) orelse return badFd(fd);
    defer putFile(of);
    if (of.kind != .inotify) return err(.INVAL);
    return if (kinotify.removeWatch(of.inotify, @truncate(@as(i64, @bitCast(wd))))) 0 else err(.INVAL);
}

/// `read` of an inotify instance: whole `struct inotify_event` records,
/// waiting for one unless non-blocking (`EAGAIN`). `EINVAL` if the first
/// does not fit, `EINTR`.
fn inotifyRead(of: *OpenFile, ptr: u64, count: u64) u64 {
    var buf: [512]u8 = undefined; // records are copied out through it
    const want: usize = @intCast(@min(count, buf.len));
    return switch (kinotify.read(of.inotify, buf[0..want], nonblocking(of))) {
        .bytes => |n| if (uaccess.copyToUser(ptr, buf[0..n])) |_| n else |_| err(.FAULT),
        .again => err(.AGAIN),
        .too_small => err(.INVAL),
        .interrupted => err(.INTR),
    };
}

// Sockets (`socket.zig`): the calls, with what they copy to and from the
// program.

/// The open file `fd` is on, if it is a socket (`ENOTSOCK` otherwise,
/// `EBADF` for no descriptor). The caller gives it back with `putFile`.
fn socketFile(fd: u64) union(enum) { of: *OpenFile, err: u64 } {
    const of = getFile(fd) orelse return .{ .err = badFd(fd) };
    if (of.kind != .socket) {
        putFile(of);
        return .{ .err = err(.NOTSOCK) };
    }
    return .{ .of = of };
}

/// A socket's descriptor for the calling process.
fn installSocket(sock: *ksocket.Socket, nonblock: bool, cloexec: bool) u64 {
    const p = thread.current().process orelse {
        ksocket.destroy(sock);
        return err(.BADF);
    };
    const of = heap.allocator.create(OpenFile) catch {
        ksocket.destroy(sock);
        return err(.NOMEM);
    };
    of.* = .{ .kind = .socket, .socket = sock, .readable = true, .writable = true, .nonblock = nonblock };
    return installFileFlags(p, of, 0, cloexec) orelse {
        open_file.destroy(of);
        return err(.MFILE);
    };
}

/// `socket(domain, type, protocol)`: IPv4 (TCP, UDP, ICMP echo, raw of
/// protocol 255 or ICMP), the Unix domain, netlink, packet sockets.
/// `EAFNOSUPPORT` for other families (IPv6 is to come),
/// `EPROTONOSUPPORT` for other types and protocols, `EINVAL` for unknown
/// flags; `EPERM` for a raw or packet socket without `CAP_NET_RAW`.
fn sysSocket(domain: u64, kind: u64, protocol: u64) u64 {
    if (kind & ~@as(u64, abi.SOCK.TYPE_MASK | abi.SOCK.NONBLOCK | abi.SOCK.CLOEXEC) != 0) return err(.INVAL);
    // A raw or packet socket without `CAP_NET_RAW` is told what Linux
    // tells it first (`packet_create`, `inet_create`: `EPERM`). Of raw
    // IPv4 sockets only those of protocol 255 and of ICMP are there
    // (`createRaw`).
    const raw_ask = domain == abi.AF.PACKET or (domain == abi.AF.INET and kind & abi.SOCK.TYPE_MASK == abi.SOCK.RAW and protocol < 263); // IPPROTO_MAX
    if (raw_ask and !kcred.capable(&thread.current().cred, .net_raw)) return err(.PERM);
    if (domain != abi.AF.INET and domain != abi.AF.UNIX and domain != abi.AF.NETLINK and domain != abi.AF.PACKET) return err(.AFNOSUPPORT);
    if (domain == abi.AF.NETLINK) return netlinkSocket(kind, protocol);
    if (domain == abi.AF.PACKET) return packetSocket(kind, protocol);
    if (domain == abi.AF.UNIX) {
        if (protocol != 0) return err(.PROTONOSUPPORT);
        const u = kunix.create(unixKind(kind) orelse return err(.PROTONOSUPPORT)) catch return err(.NOMEM);
        const sock = ksocket.wrapUnix(u) catch return err(.NOMEM);
        return installSocket(sock, kind & abi.SOCK.NONBLOCK != 0, kind & abi.SOCK.CLOEXEC != 0);
    }
    const sock = switch (kind & abi.SOCK.TYPE_MASK) {
        abi.SOCK.STREAM => blk: {
            if (protocol != 0 and protocol != abi.IPPROTO.TCP) return err(.PROTONOSUPPORT);
            break :blk ksocket.create() catch return err(.NOMEM);
        },
        abi.SOCK.RAW => blk: {
            if (protocol != abi.IPPROTO.RAW and protocol != abi.IPPROTO.ICMP) return err(.PROTONOSUPPORT);
            // What it sends reaches any address: only within a grant
            // that reaches every one, as a packet socket.
            if (!proc.netAllowsLink()) return err(.ACCES);
            break :blk ksocket.createRaw(@intCast(protocol)) catch return err(.NOMEM);
        },
        abi.SOCK.DGRAM => blk: {
            // ICMP echo for any program, as Linux has it for `ping`.
            if (protocol == abi.IPPROTO.ICMP) break :blk ksocket.createEcho() catch return err(.NOMEM);
            if (protocol != 0 and protocol != abi.IPPROTO.UDP) return err(.PROTONOSUPPORT);
            break :blk ksocket.createDatagram() catch return err(.NOMEM);
        },
        else => return err(.PROTONOSUPPORT),
    };
    return installSocket(sock, kind & abi.SOCK.NONBLOCK != 0, kind & abi.SOCK.CLOEXEC != 0);
}

/// The IPv4 address at `ptr`, `len` bytes long. `EINVAL` if it is too
/// short, `EAFNOSUPPORT` if it is of another family, `EFAULT`.
fn sockaddrFromUser(ptr: u64, len: u64) union(enum) { name: ksocket.Name, err: u64 } {
    if (len < @sizeOf(abi.SockaddrIn)) return .{ .err = err(.INVAL) };
    const a = fromUser(abi.SockaddrIn, ptr) orelse return .{ .err = err(.FAULT) };
    if (a.family != abi.AF.INET) return .{ .err = err(.AFNOSUPPORT) };
    return .{ .name = .{ .addr = std.mem.readInt(u32, &a.addr, .big), .port = std.mem.readInt(u16, &a.port, .big) } };
}

/// Store `name` at `ptr` as far as the `*len_ptr` bytes there go, and
/// its real length in `*len_ptr`, as Linux does. Nothing if `ptr` is 0.
fn sockaddrToUser(name: ksocket.Name, ptr: u64, len_ptr: u64) bool {
    if (ptr == 0) return true;
    const room = fromUser(u32, len_ptr) orelse return false;
    var a: abi.SockaddrIn = .{};
    std.mem.writeInt(u32, &a.addr, name.addr, .big);
    std.mem.writeInt(u16, &a.port, name.port, .big);
    const bytes = std.mem.asBytes(&a);
    uaccess.copyToUser(ptr, bytes[0..@min(room, bytes.len)]) catch return false;
    return toUser(len_ptr, @as(u32, @sizeOf(abi.SockaddrIn)));
}

// The Unix domain: its addresses are paths and names, not numbers.

fn unixKind(kind: u64) ?kunix.Type {
    return switch (kind & abi.SOCK.TYPE_MASK) {
        abi.SOCK.STREAM => .stream,
        abi.SOCK.DGRAM => .dgram,
        abi.SOCK.SEQPACKET => .seqpacket,
        else => null,
    };
}

/// `struct sockaddr_un` at `addr`, `len` bytes of it: no name at all, an
/// abstract name (its first byte is 0; every byte of it counts), or a
/// path (up to its NUL, or the end of the length where it has none, as
/// Linux's `unix_mkname_bsd` reads it: D-Bus binds and connects so).
/// `EINVAL` for a length that is none; `EAFNOSUPPORT`; `EFAULT`.
const UnixAddress = union(enum) { unnamed, abstract: kunix.Name, path: kunix.Name, err: u64 };

fn unixAddress(addr: u64, len: u64) UnixAddress {
    if (len < 2 or len > 2 + kunix.NAME_MAX) return .{ .err = err(.INVAL) };
    var raw: [2 + kunix.NAME_MAX]u8 = undefined;
    uaccess.copyFromUser(raw[0..@intCast(len)], addr) catch return .{ .err = err(.FAULT) };
    if (std.mem.readInt(u16, raw[0..2], .little) != abi.AF.UNIX) return .{ .err = err(.AFNOSUPPORT) };
    const name = raw[2..@intCast(len)];
    if (name.len == 0) return .unnamed;
    if (name[0] == 0) return .{ .abstract = kunix.Name.of(name) };
    const end = std.mem.indexOfScalar(u8, name, 0) orelse name.len;
    return .{ .path = kunix.Name.of(name[0..end]) };
}

/// `name` stored at `ptr` as a `sockaddr_un`, as far as the `*len_ptr`
/// bytes there go, and its real length in `*len_ptr` (a path's with its
/// NUL, as Linux counts it). Nothing if `ptr` is 0.
fn unixNameToUser(name: kunix.Name, ptr: u64, len_ptr: u64) bool {
    if (ptr == 0) return true;
    const room = fromUser(u32, len_ptr) orelse return false;
    var raw: [2 + kunix.NAME_MAX + 1]u8 = @splat(0);
    std.mem.writeInt(u16, raw[0..2], abi.AF.UNIX, .little);
    @memcpy(raw[2..][0..name.len], name.slice());
    const real: usize = 2 + @as(usize, name.len) + @intFromBool(name.len != 0 and !name.abstract());
    uaccess.copyToUser(ptr, raw[0..@min(room, real)]) catch return false;
    return toUser(len_ptr, @as(u32, @intCast(real)));
}

/// The calling process's view (`view.zig`); null for none, or for a
/// kernel thread. Safe to look at for the rest of the call: a narrower
/// view keeps it.
fn viewNow() ?*kview.View {
    const p = thread.current().process orelse return null;
    return proc.viewOf(p);
}

/// `bind` of a Unix-domain socket. An abstract name is taken if nobody
/// has it, in the process's view: the processes of that view, and of
/// those narrowed from it, reach it (`unix.zig`). (The names are still
/// one space: one bound out of the caller's reach is `EADDRINUSE` too.)
/// A path gets an entry in its filesystem (where the process may make
/// one: its view, a filesystem that can be written), owned and with the
/// mode of anything the process makes; `EADDRINUSE` if there is anything
/// of that name already.
fn unixBind(u: *kunix.Unix, addr: u64, len: u64) u64 {
    if (kunix.isBound(u)) return err(.INVAL);
    switch (unixAddress(addr, len)) {
        .err => |e| return e,
        .unnamed => return err(.INVAL), // (Linux gives it a name of its own choosing, autobind: a task in docs/todo.md)
        .abstract => |name| {
            kunix.bind(u, name, 0, viewNow()) catch |e| return switch (e) {
                error.InUse => err(.ADDRINUSE),
                error.AlreadyBound => err(.INVAL),
                error.NotAllowed => err(.ACCES), // not one of its view's names (`myos_names`)
            };
            return 0;
        },
        .path => |name| return madeTries(bindPathTry, .{ u, &name }),
    }
}

/// `unixBind` of a path: its entry made, as `madeTries` makes it.
fn bindPathTry(u: *kunix.Unix, name: *const kunix.Name) u64 {
    var given = switch (Path.fromGiven(CWD, name.slice(), false)) {
        .path => |p| p,
        .fail => |e| return e,
    };
    defer given.deinit();
    if (namedWalked(&given) != .none) return err(.ADDRINUSE);
    // The directory it is to be in has to be there, whatever kind
    // of filesystem that would be.
    const slash = std.mem.lastIndexOfScalar(u8, given.text, '/') orelse 0;
    const parent = if (slash == 0) "/" else given.text[0..slash];
    if (named(parent) != .directory) return err(.NOENT);
    if (!vfs.isWritableWalked(given.text, &given.walked)) return err(.ROFS);
    // Made as any name is: its directory written and searched (Linux's
    // `unix_bind_bsd` makes it with `vfs_mknod`).
    if (makeRefused(given.text, &given.walked)) |e| return e;
    const id = Special.socket(kunix.newId()).word;
    const made = madeBy(given.text, &given.walked, 0o777, false, 0o777);
    vfs.makeFifoWalked(given.text, &given.walked, id, made.mode, made.uid, made.gid) catch |e| return changeError(e);
    kinotify.notify(given.text, kinotify.IN.CREATE, 0, false);
    kunix.bind(u, name.*, id, null) catch {
        vfs.unlink(given.text) catch {};
        return err(.INVAL);
    };
    return 0;
}

/// Where a `connect` or a `sendto` of the Unix domain is to go, into
/// `out`: the socket bound to the abstract name if the process's view
/// reaches it (`ECONNREFUSED` otherwise, as for a name nobody has:
/// `unix.zig`), or to the path (looked up as any path is: `ENOENT` for
/// none, `ECONNREFUSED` for what is no socket). 0, or the call's error.
///
/// (Through a pointer, and the path's walk from a function of its own
/// with the path alone in its frame: a name is over a hundred bytes, and
/// a walk goes deep.)
fn unixTarget(addr: u64, len: u64, out: *kunix.Target) u64 {
    const a = unixAddress(addr, len);
    switch (a) {
        .err => |e| return e,
        .unnamed => return err(.INVAL),
        .abstract => return unixAbstractTarget(&a.abstract, out),
        .path => return unixPathTarget(&a.path, out),
    }
}

fn unixAbstractTarget(name: *const kunix.Name, out: *kunix.Target) u64 {
    out.* = .{ .abstract = .{ .name = name.*, .from = viewNow() } };
    return 0;
}

/// `unixTarget` of a path.
fn unixPathTarget(name: *const kunix.Name, out: *kunix.Target) u64 {
    var given: Path = undefined;
    const failed = Path.fromWalkInto(&given, CWD, 0, true, false, name.slice());
    if (failed != 0) return failed;
    defer given.deinit();
    return unixWalkedTarget(&given, out);
}

/// `unixPathTarget` of the path once walked.
fn unixWalkedTarget(given: *const Path, out: *kunix.Target) u64 {
    const what = namedWalked(given);
    if (what != .none) if (unixPathRefused(given.text, &given.walked, what)) |e| return e;
    switch (what) {
        .socket => |id| {
            out.* = .{ .fs_id = id };
            return 0;
        },
        .none => return err(.NOENT),
        else => return err(.CONNREFUSED),
    }
}

/// For `connect` and `sendto` to a Unix-domain socket's path: what it
/// names written by the caller (Linux's `unix_find_bsd`, which asks it
/// before whether that is a socket at all: `EACCES`). Null to go on.
fn unixPathRefused(path: []const u8, walked: *const vfs.Walked, what: Named) ?u64 {
    const dir = what == .directory;
    if (perm.mayAnyway(perm.MAY_WRITE, dir)) return null;
    const allowed = switch (what) {
        .file => fileMay(path, walked, perm.MAY_WRITE),
        .directory, .socket, .fifo, .node => perm.may(vfs.attrsWalked(path, walked, dir) orelse return null, perm.MAY_WRITE, dir),
        else => true,
    };
    return if (allowed) null else err(.ACCES);
}

/// `sendto` with an address on a datagram socket of the Unix domain.
fn unixSendTo(of: *OpenFile, u: *kunix.Unix, ptr: u64, count: u64, flags: u64, addr: u64, addr_len: u64) u64 {
    if (count > kunix.DGRAM_MAX) return err(.MSGSIZE);
    // No address: to its peer.
    var to: kunix.Target = undefined;
    if (addr != 0) {
        const failed = unixTarget(addr, addr_len, &to);
        if (failed != 0) return failed;
    }
    const target: ?kunix.Target = if (addr == 0) null else to;
    const data = heap.allocator.alloc(u8, @intCast(@max(count, 1))) catch return err(.NOMEM);
    defer heap.allocator.free(data);
    uaccess.copyFromUser(data[0..@intCast(count)], ptr) catch return err(.FAULT);
    const nonblock = nonblocking(of) or flags & abi.MSG.DONTWAIT != 0;
    const n = kunix.sendTo(u, target, data[0..@intCast(count)], nonblock) catch |e| return err(ksocket.unixError(e));
    return n;
}

/// `recvfrom` on a datagram socket of the Unix domain: the datagram, and
/// the name of the socket that sent it (`addr` 0: not asked for). With
/// `MSG_TRUNC` the datagram's whole length is the answer, as on Linux.
fn unixRecvFrom(of: *OpenFile, u: *kunix.Unix, ptr: u64, count: u64, flags: u64, addr: u64, len_ptr: u64) u64 {
    const len = @min(count, kunix.DGRAM_MAX);
    if (!user_range.valid(ptr, len)) return err(.FAULT);
    const data = heap.allocator.alloc(u8, @intCast(@max(len, 1))) catch return err(.NOMEM);
    defer heap.allocator.free(data);
    var from: kunix.Name = .{};
    var full: usize = 0;
    const nonblock = nonblocking(of) or flags & abi.MSG.DONTWAIT != 0;
    const n = kunix.recvFrom(u, data[0..@intCast(len)], &from, nonblock, flags & abi.MSG.PEEK != 0, &full) catch |e| return err(ksocket.unixError(e));
    uaccess.copyToUser(ptr, data[0..n]) catch return err(.FAULT);
    if (!unixNameToUser(from, addr, len_ptr)) return err(.FAULT);
    return if (flags & abi.MSG.TRUNC != 0) full else n;
}

// Netlink (`netlink.zig`): route netlink, whose peer is the kernel, and
// device events, between the kernel and programs and among programs.
// Its addresses are `struct sockaddr_nl` (a port and groups); every
// message is a datagram.

/// Whether the calling process may change the network as far as Linux's
/// rule goes: the calling thread has `CAP_NET_ADMIN`. A kernel thread
/// may.
fn netAdmin() bool {
    const me = thread.current();
    if (me.process == null) return true;
    return kcred.capable(&me.cred, .net_admin);
}

fn netlinkWho() knetlink.Who {
    const p = thread.current().process orelse return .{ .admin = true, .grant = null, .pid = 0 };
    return .{ .admin = netAdmin(), .grant = @atomicLoad(?*knetgrant.Grant, &p.net, .acquire), .pid = @intCast(p.pid) };
}

/// `socket(AF_NETLINK, SOCK_RAW or SOCK_DGRAM, NETLINK_ROUTE,
/// NETLINK_KOBJECT_UEVENT or NETLINK_GENERIC)`; the socket remembers
/// whether its opener could change the network, and the opener's view.
fn netlinkSocket(kind: u64, protocol: u64) u64 {
    const t = kind & abi.SOCK.TYPE_MASK;
    if (t != abi.SOCK.RAW and t != abi.SOCK.DGRAM) return err(.SOCKTNOSUPPORT);
    if (protocol != abi.NETLINK.ROUTE and protocol != abi.NETLINK.KOBJECT_UEVENT and protocol != abi.NETLINK.GENERIC) return err(.PROTONOSUPPORT);
    const n = knetlink.create(netAdmin(), @intCast(protocol), viewNow()) catch return err(.NOMEM);
    n.raw = t == abi.SOCK.RAW;
    const sock = ksocket.wrapNetlink(n) catch return err(.NOMEM);
    return installSocket(sock, kind & abi.SOCK.NONBLOCK != 0, kind & abi.SOCK.CLOEXEC != 0);
}

/// The `struct sockaddr_nl` at `ptr`: `EINVAL` if it is short or of
/// another family (as Linux's `netlink_bind`), `EFAULT`.
fn netlinkAddress(ptr: u64, len: u64) union(enum) { name: abi.SockaddrNl, err: u64 } {
    if (len < @sizeOf(abi.SockaddrNl)) return .{ .err = err(.INVAL) };
    const a = fromUser(abi.SockaddrNl, ptr) orelse return .{ .err = err(.FAULT) };
    if (a.family != abi.AF.NETLINK) return .{ .err = err(.INVAL) };
    return .{ .name = a };
}

/// A `struct sockaddr_nl` of `port` and `groups` stored at `ptr`, as far
/// as `*len_ptr` bytes go, and its length in `*len_ptr`.
fn netlinkNameToUser(port: u32, groups: u32, ptr: u64, len_ptr: u64) bool {
    if (ptr == 0) return true;
    const room = fromUser(u32, len_ptr) orelse return false;
    const a: abi.SockaddrNl = .{ .pid = port, .groups = groups };
    const bytes = std.mem.asBytes(&a);
    uaccess.copyToUser(ptr, bytes[0..@min(room, bytes.len)]) catch return false;
    return toUser(len_ptr, @as(u32, @sizeOf(abi.SockaddrNl)));
}

fn netlinkError(e: knetlink.Error) u64 {
    return err(switch (e) {
        error.Again => .AGAIN,
        error.Interrupted => .INTR,
        error.OutOfMemory => .NOMEM,
        error.NoBuffers => .NOBUFS,
        error.InUse => .ADDRINUSE,
        error.Invalid => .INVAL,
        error.Refused => .CONNREFUSED,
        error.NotPermitted => .PERM,
    });
}

fn netlinkBind(n: *knetlink.Netlink, addr: u64, len: u64) u64 {
    const a = switch (netlinkAddress(addr, len)) {
        .name => |x| x,
        .err => |e| return e,
    };
    knetlink.bind(n, a.pid, a.groups, netlinkWho().pid) catch |e| return netlinkError(e);
    return 0;
}

/// `connect`: where a `send` without an address goes; `AF_UNSPEC` takes
/// that back (the kernel again).
fn netlinkConnect(n: *knetlink.Netlink, addr: u64, len: u64) u64 {
    if (len >= 2) {
        const family = fromUser(u16, addr) orelse return err(.FAULT);
        if (family == abi.AF.UNSPEC) {
            knetlink.connect(n, 0, 0, netlinkWho().pid);
            return 0;
        }
    }
    const a = switch (netlinkAddress(addr, len)) {
        .name => |x| x,
        .err => |e| return e,
    };
    knetlink.connect(n, a.pid, a.groups, netlinkWho().pid);
    return 0;
}

/// One datagram of requests, `count` bytes gathered from the pieces
/// `pieces` (null: the one at `ptr`), to the address at `addr` (0: the
/// socket's peer). Only the kernel answers: to another port or a group
/// it is `EPERM` without the right to change the network (as on Linux,
/// for route netlink), and `ECONNREFUSED` with it (nothing is passed
/// between programs). `EMSGSIZE` above 64 KiB. The length sent.
fn netlinkSend(n: *knetlink.Netlink, ptr: u64, count: u64, iov: ?abi.MsgHdr, addr: u64, addr_len: u64) u64 {
    var to_port: u32 = 0;
    var to_groups: u32 = 0;
    if (addr != 0 and addr_len != 0) {
        const a = switch (netlinkAddress(addr, addr_len)) {
            .name => |x| x,
            .err => |e| return e,
        };
        to_port = a.pid;
        to_groups = a.groups;
    } else {
        const names = knetlink.names(n);
        to_port = names.peer_port;
        to_groups = names.peer_groups;
    }
    const uevent = n.protocol == knetlink.KOBJECT_UEVENT;
    if (!uevent and (to_port != 0 or to_groups != 0)) return if (netAdmin()) err(.CONNREFUSED) else err(.PERM);
    var total: u64 = count;
    if (iov) |msg| {
        total = 0;
        for (0..@intCast(msg.iov_len)) |i| {
            const v = readIoVec(msg.iov, i) orelse return err(.FAULT);
            total = std.math.add(u64, total, v.len) catch return err(.MSGSIZE);
        }
    }
    if (total > knetlink.SEND_MAX) return err(.MSGSIZE);
    const data = heap.allocator.alloc(u8, @intCast(@max(total, 1))) catch return err(.NOMEM);
    defer heap.allocator.free(data);
    if (iov) |msg| {
        var at: usize = 0;
        for (0..@intCast(msg.iov_len)) |i| {
            const v = readIoVec(msg.iov, i) orelse return err(.FAULT);
            if (v.len > total - at) return err(.FAULT); // (changed since they were added up)
            uaccess.copyFromUser(data[at..][0..@intCast(v.len)], v.base) catch return err(.FAULT);
            at += @intCast(v.len);
        }
        total = at;
    } else {
        uaccess.copyFromUser(data[0..@intCast(total)], ptr) catch return err(.FAULT);
    }
    if (uevent) {
        const who = netlinkWho();
        const c = kunix.Creds.now();
        knetlink.sendUevent(n, data[0..@intCast(total)], to_port, to_groups, .{ .pid = c.pid, .uid = c.uid, .gid = c.gid }, who.admin, who.pid) catch |e| return netlinkError(e);
        return total;
    }
    knetlink.send(n, data[0..@intCast(total)], netlinkWho()) catch |e| return netlinkError(e);
    return total;
}

/// The next answer into the program's memory: `room` bytes (into the
/// pieces of `iov`, or at `ptr`); as Linux's `netlink_recvmsg`, the rest
/// of a datagram that does not fit is lost (`MSG_TRUNC` in `msg_flags`;
/// with the flag `MSG_TRUNC` the datagram's whole length is the answer).
/// The sender's address (its port and the group it went to) stored at
/// `addr`; who sent it in `creds`, if asked.
fn netlinkRecv(of: *OpenFile, n: *knetlink.Netlink, ptr: u64, count: u64, iov: ?abi.MsgHdr, flags: u64, addr: u64, len_ptr: u64, msg_flags: ?*i32, creds: ?*knetlink.Creds) u64 {
    var room: u64 = count;
    if (iov) |msg| {
        room = 0;
        for (0..@intCast(msg.iov_len)) |i| {
            const v = readIoVec(msg.iov, i) orelse return err(.FAULT);
            if (!user_range.valid(v.base, v.len)) return err(.FAULT);
            room +|= v.len;
        }
    } else if (!user_range.valid(ptr, room)) return err(.FAULT);
    // (No answer is longer than a request repeated in an error.)
    room = @min(room, knetlink.SEND_MAX + 64);
    const data = heap.allocator.alloc(u8, @intCast(@max(room, 1))) catch return err(.NOMEM);
    defer heap.allocator.free(data);
    const nonblock = nonblocking(of) or flags & abi.MSG.DONTWAIT != 0;
    const got = knetlink.recv(n, data[0..@intCast(room)], nonblock, flags & abi.MSG.PEEK != 0) catch |e| return netlinkError(e);
    if (iov) |msg| {
        var at: usize = 0;
        for (0..@intCast(msg.iov_len)) |i| {
            if (at == got.n) break;
            const v = readIoVec(msg.iov, i) orelse return err(.FAULT);
            const part: usize = @intCast(@min(v.len, got.n - at));
            uaccess.copyToUser(v.base, data[at..][0..part]) catch return err(.FAULT);
            at += part;
        }
    } else uaccess.copyToUser(ptr, data[0..got.n]) catch return err(.FAULT);
    if (!netlinkNameToUser(got.from, got.group, addr, len_ptr)) return err(.FAULT);
    if (creds) |c| c.* = got.creds;
    if (msg_flags) |f| {
        if (got.full > got.n) f.* |= abi.MSG.TRUNC;
    }
    return if (flags & abi.MSG.TRUNC != 0) got.full else got.n;
}

/// `recvmsg` on a netlink socket: the message into the message's pieces,
/// the sender's address, who sent it (`SCM_CREDENTIALS`) with
/// `SO_PASSCRED`, the flags.
fn netlinkRecvMsg(of: *OpenFile, n: *knetlink.Netlink, msg_ptr: u64, msg: abi.MsgHdr, flags: u64) u64 {
    if (msg.iov_len > abi.IOV_MAX) return err(.MSGSIZE);
    var msg_flags: i32 = 0;
    var creds: knetlink.Creds = .{};
    const got = netlinkRecv(of, n, 0, 0, msg, flags, msg.name, msg_ptr + @offsetOf(abi.MsgHdr, "name_len"), &msg_flags, &creds);
    if (got > abi.MAX_RW_COUNT) return got; // an error
    var control_len: u64 = 0;
    if (n.passcred) {
        const told: abi.Ucred = .{ .pid = @intCast(creds.pid), .uid = creds.uid, .gid = creds.gid };
        const put = putCmsg(msg.control, msg.control_len, abi.SOL.SOCKET, abi.SCM.CREDENTIALS, std.mem.asBytes(&told)) orelse return err(.FAULT);
        control_len = put.len;
        if (put.truncated) msg_flags |= abi.MSG.CTRUNC;
    }
    if (!toUser(msg_ptr + @offsetOf(abi.MsgHdr, "control_len"), control_len)) return err(.FAULT);
    if (!toUser(msg_ptr + @offsetOf(abi.MsgHdr, "flags"), msg_flags)) return err(.FAULT);
    return got;
}

/// `setsockopt` of `SOL_NETLINK`, and the socket level's buffer sizes
/// (kept by nobody: the queue has one size).
fn netlinkSetOpt(n: *knetlink.Netlink, level: u64, name: u64, value: u32) u64 {
    if (level == abi.SOL.SOCKET) return switch (name) {
        abi.SO.SNDBUF, abi.SO.RCVBUF => 0,
        // Past the limits: for `CAP_NET_ADMIN` only, as on Linux.
        abi.SO.SNDBUFFORCE, abi.SO.RCVBUFFORCE => if (netAdmin()) 0 else err(.PERM),
        abi.SO.PASSCRED => blk: {
            n.passcred = value != 0;
            break :blk 0;
        },
        abi.SO.LOCK_FILTER => blk: {
            if (value != 0) n.filter_locked = true else if (n.filter_locked) break :blk err(.PERM);
            break :blk 0;
        },
        abi.SO.DETACH_FILTER => blk: {
            knetlink.detachFilter(n) catch |e| break :blk if (e == error.Invalid) err(.NOENT) else netlinkError(e);
            break :blk 0;
        },
        else => err(.NOPROTOOPT),
    };
    if (level != abi.SOL.NETLINK) return err(.NOPROTOOPT);
    switch (name) {
        abi.NETLINK.ADD_MEMBERSHIP, abi.NETLINK.DROP_MEMBERSHIP => {
            if (!knetlink.membership(n, value, name == abi.NETLINK.ADD_MEMBERSHIP)) return err(.INVAL);
        },
        abi.NETLINK.CAP_ACK => n.cap_ack = value != 0,
        abi.NETLINK.EXT_ACK => n.ext_ack = value != 0,
        abi.NETLINK.GET_STRICT_CHK => n.strict = value != 0,
        abi.NETLINK.NO_ENOBUFS => n.no_enobufs = value != 0,
        else => return err(.NOPROTOOPT),
    }
    return 0;
}

fn netlinkGetOpt(n: *knetlink.Netlink, level: u64, name: u64) ?u32 {
    if (level == abi.SOL.SOCKET) return switch (name) {
        abi.SO.TYPE => if (n.raw) abi.SOCK.RAW else abi.SOCK.DGRAM,
        abi.SO.DOMAIN => abi.AF.NETLINK,
        abi.SO.PROTOCOL => n.protocol,
        abi.SO.PASSCRED => @intFromBool(n.passcred),
        abi.SO.LOCK_FILTER => @intFromBool(n.filter_locked),
        abi.SO.ERROR, abi.SO.ACCEPTCONN => 0,
        abi.SO.SNDBUF, abi.SO.RCVBUF => knetlink.QUEUE_MAX,
        else => null,
    };
    if (level != abi.SOL.NETLINK) return null;
    return switch (name) {
        abi.NETLINK.CAP_ACK => @intFromBool(n.cap_ack),
        abi.NETLINK.EXT_ACK => @intFromBool(n.ext_ack),
        abi.NETLINK.GET_STRICT_CHK => @intFromBool(n.strict),
        abi.NETLINK.NO_ENOBUFS => @intFromBool(n.no_enobufs),
        else => null,
    };
}

// Packet sockets (`packet_socket.zig`): Ethernet frames on the
// interfaces of `net/links.zig`. Their address is a `struct sockaddr_ll`.

/// `socket(AF_PACKET, SOCK_RAW or SOCK_DGRAM, htons(protocol))` (the
/// caller has `CAP_NET_RAW`).
fn packetSocket(kind: u64, protocol: u64) u64 {
    const t = kind & abi.SOCK.TYPE_MASK;
    if (t != abi.SOCK.RAW and t != abi.SOCK.DGRAM) return err(.SOCKTNOSUPPORT);
    // Frames as they are reach any address: only within a grant that
    // reaches every one (`EACCES`, as the grant's other refusals).
    if (!proc.netAllowsLink()) return err(.ACCES);
    const p = kpacket.create(t == abi.SOCK.DGRAM, @byteSwap(@as(u16, @truncate(protocol)))) catch return err(.NOMEM);
    const sock = ksocket.wrapPacket(p) catch return err(.NOMEM);
    return installSocket(sock, kind & abi.SOCK.NONBLOCK != 0, kind & abi.SOCK.CLOEXEC != 0);
}

fn packetError(e: kpacket.Error) u64 {
    return err(switch (e) {
        error.Again => .AGAIN,
        error.Interrupted => .INTR,
        error.OutOfMemory => .NOMEM,
        error.NoDevice => .NODEV,
        error.NotSupported => .OPNOTSUPP,
        error.Invalid => .INVAL,
        error.NoAddress => .NXIO,
        error.TooLong => .MSGSIZE,
        error.Down, error.NotReady => .NETDOWN,
    });
}

/// The `struct sockaddr_ll` at `ptr`: `EINVAL` if short or of another
/// family (as Linux's `packet_bind`), `EFAULT`.
fn packetAddress(ptr: u64, len: u64) union(enum) { name: abi.SockaddrLl, err: u64 } {
    if (len < @sizeOf(abi.SockaddrLl)) return .{ .err = err(.INVAL) };
    const a = fromUser(abi.SockaddrLl, ptr) orelse return .{ .err = err(.FAULT) };
    if (a.family != abi.AF.PACKET) return .{ .err = err(.INVAL) };
    return .{ .name = a };
}

/// A `struct sockaddr_ll` stored at `ptr`, as far as `*len_ptr` bytes go;
/// its length (up to the hardware address's end) in `*len_ptr`.
fn packetNameToUser(a: abi.SockaddrLl, ptr: u64, len_ptr: u64) bool {
    if (ptr == 0) return true;
    const room = fromUser(u32, len_ptr) orelse return false;
    const bytes = std.mem.asBytes(&a);
    uaccess.copyToUser(ptr, bytes[0..@min(room, bytes.len)]) catch return false;
    return toUser(len_ptr, @as(u32, @offsetOf(abi.SockaddrLl, "addr") + a.halen));
}

fn packetBind(p: *kpacket.Packet, addr: u64, len: u64) u64 {
    const a = switch (packetAddress(addr, len)) {
        .name => |x| x,
        .err => |e| return e,
    };
    kpacket.bind(p, std.mem.bigToNative(u16, a.protocol), @bitCast(a.ifindex)) catch |e| return packetError(e);
    return 0;
}

/// One frame, `count` bytes at `ptr` or gathered from `iov`'s pieces,
/// through the interface `addr` names (0: the one the socket is bound
/// to). The length sent.
fn packetSend(p: *kpacket.Packet, ptr: u64, count: u64, iov: ?abi.MsgHdr, addr: u64, addr_len: u64) u64 {
    var to: kpacket.Dest = .{};
    if (addr != 0) {
        const a = switch (packetAddress(addr, addr_len)) {
            .name => |x| x,
            .err => |e| return e,
        };
        if (addr_len < @offsetOf(abi.SockaddrLl, "addr") + @as(u64, a.halen)) return err(.INVAL);
        to.ifindex = @bitCast(a.ifindex);
        to.protocol = std.mem.bigToNative(u16, a.protocol);
        if (a.halen >= 6) to.addr = a.addr[0..6].*;
    }
    var total: u64 = count;
    if (iov) |msg| {
        total = 0;
        for (0..@intCast(msg.iov_len)) |i| {
            const v = readIoVec(msg.iov, i) orelse return err(.FAULT);
            total = std.math.add(u64, total, v.len) catch return err(.MSGSIZE);
        }
    }
    if (total > 65536) return err(.MSGSIZE);
    const data = heap.allocator.alloc(u8, @intCast(@max(total, 1))) catch return err(.NOMEM);
    defer heap.allocator.free(data);
    if (iov) |msg| {
        var at: usize = 0;
        for (0..@intCast(msg.iov_len)) |i| {
            const v = readIoVec(msg.iov, i) orelse return err(.FAULT);
            if (v.len > total - at) return err(.FAULT);
            uaccess.copyFromUser(data[at..][0..@intCast(v.len)], v.base) catch return err(.FAULT);
            at += @intCast(v.len);
        }
        total = at;
    } else {
        uaccess.copyFromUser(data[0..@intCast(total)], ptr) catch return err(.FAULT);
    }
    kpacket.send(p, data[0..@intCast(total)], to) catch |e| return packetError(e);
    return total;
}

/// The next frame into the program's memory (`room` bytes at `ptr` or in
/// `iov`'s pieces); the rest of one that does not fit is lost
/// (`MSG_TRUNC` in `msg_flags`; the flag `MSG_TRUNC` answers its whole
/// length). Where it came from stored at `addr`.
fn packetRecv(of: *OpenFile, p: *kpacket.Packet, ptr: u64, count: u64, iov: ?abi.MsgHdr, flags: u64, addr: u64, len_ptr: u64, msg_flags: ?*i32) u64 {
    var room: u64 = count;
    if (iov) |msg| {
        room = 0;
        for (0..@intCast(msg.iov_len)) |i| {
            const v = readIoVec(msg.iov, i) orelse return err(.FAULT);
            if (!user_range.valid(v.base, v.len)) return err(.FAULT);
            room +|= v.len;
        }
    } else if (!user_range.valid(ptr, room)) return err(.FAULT);
    room = @min(room, 65536);
    const data = heap.allocator.alloc(u8, @intCast(@max(room, 1))) catch return err(.NOMEM);
    defer heap.allocator.free(data);
    const nonblock = nonblocking(of) or flags & abi.MSG.DONTWAIT != 0;
    const got = kpacket.recv(p, data[0..@intCast(room)], nonblock, flags & abi.MSG.PEEK != 0) catch |e| return packetError(e);
    if (iov) |msg| {
        var at: usize = 0;
        for (0..@intCast(msg.iov_len)) |i| {
            if (at == got.n) break;
            const v = readIoVec(msg.iov, i) orelse return err(.FAULT);
            const part: usize = @intCast(@min(v.len, got.n - at));
            uaccess.copyToUser(v.base, data[at..][0..part]) catch return err(.FAULT);
            at += part;
        }
    } else uaccess.copyToUser(ptr, data[0..got.n]) catch return err(.FAULT);
    if (!packetNameToUser(got.from, addr, len_ptr)) return err(.FAULT);
    if (msg_flags) |f| {
        if (got.full > got.n) f.* |= abi.MSG.TRUNC;
    }
    return if (flags & abi.MSG.TRUNC != 0) got.full else got.n;
}

fn packetRecvMsg(of: *OpenFile, p: *kpacket.Packet, msg_ptr: u64, msg: abi.MsgHdr, flags: u64) u64 {
    var msg_flags: i32 = 0;
    const got = packetRecv(of, p, 0, 0, msg, flags, msg.name, msg_ptr + @offsetOf(abi.MsgHdr, "name_len"), &msg_flags);
    if (got > abi.MAX_RW_COUNT) return got; // an error
    if (!toUser(msg_ptr + @offsetOf(abi.MsgHdr, "control_len"), @as(u64, 0))) return err(.FAULT);
    if (!toUser(msg_ptr + @offsetOf(abi.MsgHdr, "flags"), msg_flags)) return err(.FAULT);
    return got;
}

fn packetGetOpt(p: *kpacket.Packet, level: u64, name: u64) ?u32 {
    if (level != abi.SOL.SOCKET) return null;
    return switch (name) {
        abi.SO.TYPE => if (p.dgram) abi.SOCK.DGRAM else abi.SOCK.RAW,
        abi.SO.DOMAIN => abi.AF.PACKET,
        abi.SO.PROTOCOL => @byteSwap(p.protocol),
        abi.SO.ERROR, abi.SO.ACCEPTCONN => 0,
        abi.SO.SNDBUF, abi.SO.RCVBUF => kpacket.QUEUE_MAX,
        else => null,
    };
}

/// `SO_ATTACH_FILTER` on a netlink socket: the classic BPF program of the
/// `struct sock_fprog` at `ptr` (`len` its size), checked as Linux checks
/// it (`bpf.check`: `EINVAL`), chooses what the socket gets from now on.
/// `EPERM` while a filter is locked (`SO_LOCK_FILTER`).
fn netlinkAttachFilter(n: *knetlink.Netlink, ptr: u64, len: u64) u64 {
    if (len < @sizeOf(abi.SockFprog)) return err(.INVAL);
    const f = fromUser(abi.SockFprog, ptr) orelse return err(.FAULT);
    if (f.len == 0 or f.len > knetlink.FILTER_MAX) return err(.INVAL);
    const prog = heap.allocator.alloc(kbpf.Insn, f.len) catch return err(.NOMEM);
    var kept = false;
    defer if (!kept) heap.allocator.free(prog);
    uaccess.copyFromUser(std.mem.sliceAsBytes(prog), f.filter) catch return err(.FAULT);
    const masks = heap.allocator.alloc(u16, f.len) catch return err(.NOMEM);
    defer heap.allocator.free(masks);
    kbpf.check(prog, masks) catch return err(.INVAL);
    knetlink.attachFilter(n, prog) catch |e| return netlinkError(e);
    kept = true;
    return 0;
}

/// `socketpair(domain, type, protocol, fds)`: two sockets of the Unix
/// domain connected to each other, their descriptors stored at `fds`.
/// `EOPNOTSUPP` for another domain, `EMFILE`, `EFAULT` (then neither
/// stays open).
fn sysSocketPair(domain: u64, kind: u64, protocol: u64, fds_ptr: u64) u64 {
    if (domain != abi.AF.UNIX) return err(.OPNOTSUPP);
    if (kind & ~@as(u64, abi.SOCK.TYPE_MASK | abi.SOCK.NONBLOCK | abi.SOCK.CLOEXEC) != 0) return err(.INVAL);
    if (protocol != 0) return err(.PROTONOSUPPORT);
    const ends = kunix.pair(unixKind(kind) orelse return err(.PROTONOSUPPORT)) catch return err(.NOMEM);
    const a = ksocket.wrapUnix(ends[0]) catch {
        kunix.destroy(ends[1]);
        return err(.NOMEM);
    };
    const b = ksocket.wrapUnix(ends[1]) catch {
        ksocket.destroy(a);
        return err(.NOMEM);
    };
    const nonblock = kind & abi.SOCK.NONBLOCK != 0;
    const cloexec = kind & abi.SOCK.CLOEXEC != 0;
    const first = installSocket(a, nonblock, cloexec);
    if (first > abi.MAX_RW_COUNT) { // an error: `a` is gone already
        ksocket.destroy(b);
        return first;
    }
    const second = installSocket(b, nonblock, cloexec);
    if (second > abi.MAX_RW_COUNT) {
        _ = sysClose(first);
        return second;
    }
    const fds = [2]i32{ @intCast(first), @intCast(second) };
    if (!toUser(fds_ptr, fds)) {
        _ = sysClose(first);
        _ = sysClose(second);
        return err(.FAULT);
    }
    return 0;
}

fn sysBind(fd: u64, addr: u64, len: u64) u64 {
    const of = switch (socketFile(fd)) {
        .of => |o| o,
        .err => |e| return e,
    };
    defer putFile(of);
    if (of.socket.unix) |u| return unixBind(u, addr, len);
    if (of.socket.netlink) |n| return netlinkBind(n, addr, len);
    if (of.socket.packet) |p| return packetBind(p, addr, len);
    const name = switch (sockaddrFromUser(addr, len)) {
        .name => |n| n,
        .err => |e| return e,
    };
    // Only what the process's network grant allows (`EACCES`).
    if (!socketNetAllows(of, knetgrant.BIND, name.addr, name.port)) return err(.ACCES);
    // A port below 1024 with `CAP_NET_BIND_SERVICE` only, as Linux's
    // `ip_unprivileged_port_start` has it by default (`EACCES`).
    if (name.port != 0 and name.port < 1024 and !kcred.capable(&thread.current().cred, .net_bind_service)) return err(.ACCES);
    return if (ksocket.bind(of.socket, name.addr, name.port)) |e| err(e) else 0;
}

fn sysListen(fd: u64, backlog: u64) u64 {
    const of = switch (socketFile(fd)) {
        .of => |o| o,
        .err => |e| return e,
    };
    defer putFile(of);
    if (of.socket.netlink != null or of.socket.packet != null) return err(.OPNOTSUPP);
    if (of.socket.unix != null) return if (ksocket.listen(of.socket, backlog)) |e| err(e) else 0;
    // A socket that was bound is a capability (its `bind` was checked, or
    // it was handed over bound); one that was not gets its address here.
    if (!of.socket.bound) {
        if (!socketNetAllows(of, knetgrant.BIND, 0, 0)) return err(.ACCES);
    }
    return if (ksocket.listen(of.socket, backlog)) |e| err(e) else 0;
}

/// `accept` and `accept4`: the next connection as a new descriptor, the
/// peer's address stored if asked for. `EAGAIN` on a descriptor that
/// does not wait and has none; `EINTR`.
fn sysAccept(fd: u64, addr: u64, len_ptr: u64, flags: u64) u64 {
    if (flags & ~@as(u64, abi.SOCK.NONBLOCK | abi.SOCK.CLOEXEC) != 0) return err(.INVAL);
    const of = switch (socketFile(fd)) {
        .of => |o| o,
        .err => |e| return e,
    };
    defer putFile(of);
    if (of.socket.netlink != null or of.socket.packet != null) return err(.OPNOTSUPP);
    // (`SO_RCVTIMEO` is how long it waits for a connection, too.)
    const deadline = socketDeadline(of, 0, of.socket.recv_timeout_ms);
    const sock = while (true) {
        switch (ksocket.accept(of.socket, nonblocking(of) or deadline != null)) {
            .socket => |s| break s,
            .err => |e| {
                if (e != .AGAIN or deadline == null) return err(e);
                if (socketWaitUntil(of, abi.POLL.IN, deadline.?)) |failed| return failed;
            },
        }
    };
    if (sock.unix) |u| {
        if (!unixNameToUser(kunix.peerName(u) orelse kunix.Name{}, addr, len_ptr)) {
            ksocket.destroy(sock);
            return err(.FAULT);
        }
    } else if (ksocket.peerName(sock)) |name| {
        if (!sockaddrToUser(name, addr, len_ptr)) {
            ksocket.destroy(sock);
            return err(.FAULT);
        }
    }
    return installSocket(sock, flags & abi.SOCK.NONBLOCK != 0, flags & abi.SOCK.CLOEXEC != 0);
}

fn sysConnect(fd: u64, addr: u64, len: u64) u64 {
    const of = switch (socketFile(fd)) {
        .of => |o| o,
        .err => |e| return e,
    };
    defer putFile(of);
    if (of.socket.netlink) |n| return netlinkConnect(n, addr, len);
    if (of.socket.packet != null) return err(.OPNOTSUPP);
    if (of.socket.unix) |u| {
        var target: kunix.Target = undefined;
        const failed = unixTarget(addr, len, &target);
        if (failed != 0) return failed;
        // (Waiting for room in the listener's queue: `SO_SNDTIMEO`, then
        // `EAGAIN`, as on Linux.)
        kunix.connect(u, target, nonblocking(of), socketDeadline(of, 0, of.socket.send_timeout_ms)) catch |e| return err(ksocket.unixError(e));
        return 0;
    }
    const name = switch (sockaddrFromUser(addr, len)) {
        .name => |n| n,
        .err => |e| return e,
    };
    // (No address is this machine: the loopback one, as `connect` takes it.)
    if (!socketNetAllows(of, knetgrant.CONNECT, if (name.addr == 0) 0x7F00_0001 else name.addr, name.port)) return err(.ACCES);
    return if (ksocket.connect(of.socket, name.addr, name.port, nonblocking(of), of.socket.send_timeout_ms)) |e| err(e) else 0;
}

/// The most of a program's buffer that is copied through the kernel's
/// heap in one piece, for a socket (a pipe's 256 bytes on the stack would
/// make a segment of every piece).
const SOCKET_PIECE = 16 * 1024;

// `SO_RCVTIMEO` and `SO_SNDTIMEO`.
//
// A call on a socket that waits (a blocking descriptor, without
// `MSG_DONTWAIT`) and has a timeout is made of what there is already: the
// call without waiting, and, when that says `EAGAIN`, a wait for the
// socket to be ready, as `poll` waits, until the time is up. Then the
// call fails with `EAGAIN`, as on Linux. The calls below are those
// wrappers; the calls themselves are the ones named `...Now`.

/// When a call on `of` that may wait `ms` milliseconds (0: for ever)
/// gives up; null if no timeout applies to it.
fn socketDeadline(of: *OpenFile, flags: u64, ms: u32) ?u64 {
    if (ms == 0 or nonblocking(of) or flags & abi.MSG.DONTWAIT != 0) return null;
    return timer.userDeadline(@as(u64, ms) * std.time.ns_per_ms);
}

/// Wait until the socket `of` is ready for `events` (or has an error or
/// its end to tell), at the latest until `deadline`. Null when it is,
/// and the call is to be tried again; otherwise what the call returns:
/// `EAGAIN` when the time is up, `EINTR`, `ENOMEM`.
fn socketWaitUntil(of: *OpenFile, events: i16, deadline: u64) ?u64 {
    var waiter = readiness.Waiter.init();
    var hooks: Hooks = .{};
    defer hooks.release();
    hooks.reserve(1) catch return err(.NOMEM);
    hooks.add(of, &waiter);
    var looked = false;
    while (true) : (looked = true) {
        // (Asked again and again without ever waiting, it still ends:
        // a socket that says it is ready and then is not, for this call.)
        if (kclock.nanos() >= deadline) return err(.AGAIN);
        waiter.arm(); // before looking: a change after it ends the wait
        if (pollState(of, events) != 0) {
            if (!looked) thread.yield(); // said ready at once: let who may change that run
            return null;
        }
        switch (readiness.wait(&waiter, deadline)) {
            .changed => {},
            .timed_out => return err(.AGAIN),
            .interrupted => return err(.INTR),
        }
    }
}

fn socketRecv(of: *OpenFile, ptr: u64, count: u64, flags: u64) u64 {
    const deadline = socketDeadline(of, flags, of.socket.recv_timeout_ms) orelse return socketRecvNow(of, ptr, count, flags);
    while (true) {
        const r = socketRecvNow(of, ptr, count, flags | abi.MSG.DONTWAIT);
        if (r != err(.AGAIN)) return r;
        if (socketWaitUntil(of, abi.POLL.IN, deadline)) |e| return e;
    }
}

fn recvOn(of: *OpenFile, ptr: u64, count: u64, flags: u64, addr: u64, len_ptr: u64) u64 {
    const deadline = socketDeadline(of, flags, of.socket.recv_timeout_ms) orelse return recvOnNow(of, ptr, count, flags, addr, len_ptr);
    while (true) {
        const r = recvOnNow(of, ptr, count, flags | abi.MSG.DONTWAIT, addr, len_ptr);
        if (r != err(.AGAIN)) return r;
        if (socketWaitUntil(of, abi.POLL.IN, deadline)) |e| return e;
    }
}

fn recvMsgOn(of: *OpenFile, msg_ptr: u64, msg: abi.MsgHdr, flags: u64) u64 {
    return recvMsgOnUntil(of, msg_ptr, msg, flags, null);
}

/// `recvMsgOn`, waiting until `limit` at the latest (`clock.nanos`;
/// `recvmmsg`'s timeout) as well as for the socket's own timeout.
fn recvMsgOnUntil(of: *OpenFile, msg_ptr: u64, msg: abi.MsgHdr, flags: u64, limit: ?u64) u64 {
    const own = socketDeadline(of, flags, of.socket.recv_timeout_ms);
    const waits = !nonblocking(of) and flags & abi.MSG.DONTWAIT == 0;
    const deadline = (if (own) |o| (if (limit) |l| @min(o, l) else o) else if (waits) limit else null) orelse return recvMsgOnNow(of, msg_ptr, msg, flags);
    while (true) {
        const r = recvMsgOnNow(of, msg_ptr, msg, flags | abi.MSG.DONTWAIT);
        if (r != err(.AGAIN)) return r;
        if (socketWaitUntil(of, abi.POLL.IN, deadline)) |e| return e;
    }
}

/// A send with a timeout goes on until all of it is sent (a stream), as
/// one that waits for ever does; when the time is up, what was sent so
/// far is the answer, or `EAGAIN` if nothing was.
fn socketSend(of: *OpenFile, ptr: u64, count: u64, flags: u64) u64 {
    const deadline = socketDeadline(of, flags, of.socket.send_timeout_ms) orelse return socketSendNow(of, ptr, count, flags);
    var done: u64 = 0;
    while (true) {
        const r = socketSendNow(of, ptr + done, count - done, flags | abi.MSG.DONTWAIT);
        if (r <= abi.MAX_RW_COUNT) {
            done += r;
            if (done >= count or sendsDatagrams(of)) return done;
        } else if (r != err(.AGAIN)) return if (done != 0) done else r;
        if (socketWaitUntil(of, abi.POLL.OUT, deadline)) |e| return if (done != 0) done else e;
    }
}

fn sendOn(of: *OpenFile, ptr: u64, count: u64, flags: u64, addr: u64, addr_len: u64) u64 {
    const deadline = socketDeadline(of, flags, of.socket.send_timeout_ms) orelse return sendOnNow(of, ptr, count, flags, addr, addr_len);
    var done: u64 = 0;
    while (true) {
        const r = sendOnNow(of, ptr + done, count - done, flags | abi.MSG.DONTWAIT, addr, addr_len);
        if (r <= abi.MAX_RW_COUNT) {
            done += r;
            if (done >= count or sendsDatagrams(of)) return done;
        } else if (r != err(.AGAIN)) return if (done != 0) done else r;
        if (socketWaitUntil(of, abi.POLL.OUT, deadline)) |e| return if (done != 0) done else e;
    }
}

/// (A message in pieces is not gone on with after a part of it: what
/// went is the answer, as a send that does not wait gives it.)
fn sendMsgOn(of: *OpenFile, msg: abi.MsgHdr, flags: u64) u64 {
    const deadline = socketDeadline(of, flags, of.socket.send_timeout_ms) orelse return sendMsgOnNow(of, msg, flags);
    while (true) {
        const r = sendMsgOnNow(of, msg, flags | abi.MSG.DONTWAIT);
        if (r != err(.AGAIN)) return r;
        if (socketWaitUntil(of, abi.POLL.OUT, deadline)) |e| return e;
    }
}

/// `write` and `send` on a socket. `EPIPE` (and `SIGPIPE`, unless
/// `MSG_NOSIGNAL`) once nothing more can be sent.
/// A write to a `SOCK_SEQPACKET` socket: one message, whole (of no bytes
/// too), or `EMSGSIZE` past what its peer can hold.
fn seqpacketSend(of: *OpenFile, u: *kunix.Unix, ptr: u64, count: u64, flags: u64) u64 {
    if (count > kunix.STREAM_BUFFER) return err(.MSGSIZE);
    const data = heap.allocator.alloc(u8, @intCast(@max(count, 1))) catch return err(.NOMEM);
    defer heap.allocator.free(data);
    const whole = data[0..@intCast(count)];
    uaccess.copyFromUser(whole, ptr) catch return err(.FAULT);
    const nonblock = nonblocking(of) or flags & abi.MSG.DONTWAIT != 0;
    return kunix.send(u, whole, nonblock) catch |e| {
        if (e == error.Broken and flags & abi.MSG.NOSIGNAL == 0) {
            const me = thread.current();
            _ = proc.withThread(me.process.?, me.id, signal.sendThreadLocked, 13);
        }
        return err(ksocket.unixError(e));
    };
}

fn socketSendNow(of: *OpenFile, ptr: u64, count: u64, flags: u64) u64 {
    if (of.socket.netlink) |n| return netlinkSend(n, ptr, count, null, 0, 0);
    if (of.socket.packet) |p| return packetSend(p, ptr, count, null, 0, 0);
    if (ksocket.isDatagram(of.socket)) return datagramSend(of, ptr, count, null);
    // A datagram of the Unix domain goes whole, or not at all.
    if (of.socket.unix) |u| {
        if (u.kind == .dgram and count > kunix.DGRAM_MAX) return err(.MSGSIZE);
        if (u.seqpacket) return seqpacketSend(of, u, ptr, count, flags);
    }
    const len = @min(count, abi.MAX_RW_COUNT);
    if (!user_range.valid(ptr, len)) return err(.FAULT);
    const nonblock = nonblocking(of) or flags & abi.MSG.DONTWAIT != 0;
    if (len == 0) return 0;
    const piece = heap.allocator.alloc(u8, @intCast(@min(len, SOCKET_PIECE))) catch return err(.NOMEM);
    defer heap.allocator.free(piece);
    var done: u64 = 0;
    while (done < len) {
        const part = piece[0..@intCast(@min(piece.len, len - done))];
        uaccess.copyFromUser(part, ptr + done) catch return if (done == 0) err(.FAULT) else done;
        switch (ksocket.send(of.socket, part, nonblock)) {
            .n => |n| {
                done += n;
                if (n < part.len) break; // no more room, and not waiting
            },
            .err => |e| {
                if (done != 0) break;
                if (e == .PIPE and flags & abi.MSG.NOSIGNAL == 0) {
                    const me = thread.current();
                    _ = proc.withThread(me.process.?, me.id, signal.sendThreadLocked, 13);
                }
                return err(e);
            },
        }
    }
    return done;
}

/// `read` and `recv` on a `SOCK_SEQPACKET` socket: the next message, up
/// to `len` bytes of it, the rest lost; with `MSG_TRUNC` its whole length
/// is the answer, as on Linux.
fn seqpacketRecv(of: *OpenFile, u: *kunix.Unix, ptr: u64, len: u64, flags: u64) u64 {
    if (!user_range.valid(ptr, len)) return err(.FAULT);
    const nonblock = nonblocking(of) or flags & abi.MSG.DONTWAIT != 0;
    const peek = flags & abi.MSG.PEEK != 0;
    const data = heap.allocator.alloc(u8, @intCast(@max(@min(len, kunix.STREAM_BUFFER), 1))) catch return err(.NOMEM);
    defer heap.allocator.free(data);
    var full: usize = 0;
    const n = kunix.recvMessage(u, data[0..@intCast(@min(len, data.len))], nonblock, peek, &full) catch |e| return err(ksocket.unixError(e));
    uaccess.copyToUser(ptr, data[0..n]) catch return err(.FAULT);
    return if (flags & abi.MSG.TRUNC != 0) full else n;
}

/// `read` and `recv` on a socket: what has come, up to `count` bytes.
/// `MSG_TRUNC`: of a datagram, its whole length is the answer; of a TCP
/// stream, the bytes are taken and not stored (the buffer is not looked
/// at), as on Linux. A stream of the Unix domain reads them, as Linux's.
fn socketRecvNow(of: *OpenFile, ptr: u64, count: u64, flags: u64) u64 {
    const len = @min(count, abi.MAX_RW_COUNT);
    if (of.socket.netlink) |n| return netlinkRecv(of, n, ptr, len, null, flags, 0, 0, null, null);
    if (of.socket.packet) |p| return packetRecv(of, p, ptr, len, null, flags, 0, 0, null);
    if (of.socket.unix) |u| {
        if (u.kind == .dgram) return unixRecvFrom(of, u, ptr, count, flags, 0, 0);
        if (u.seqpacket) return seqpacketRecv(of, u, ptr, len, flags);
    }
    const nonblock = nonblocking(of) or flags & abi.MSG.DONTWAIT != 0;
    const peek = flags & abi.MSG.PEEK != 0;
    if (flags & abi.MSG.TRUNC != 0 and of.socket.unix == null and !ksocket.isDatagram(of.socket)) return streamDiscard(of, len, nonblock, peek);
    if (!user_range.valid(ptr, len)) return err(.FAULT);
    if (ksocket.isDatagram(of.socket)) return datagramRecv(of, ptr, len, flags, null, null);
    const piece = heap.allocator.alloc(u8, @intCast(@min(@max(len, 1), SOCKET_PIECE))) catch return err(.NOMEM);
    defer heap.allocator.free(piece);
    switch (ksocket.recv(of.socket, piece[0..@intCast(@min(len, piece.len))], nonblock, peek)) {
        .n => |n| {
            // (What was taken and cannot be stored is lost, as with a pipe.)
            uaccess.copyToUser(ptr, piece[0..n]) catch return err(.FAULT);
            return n;
        },
        .err => |e| return err(e),
    }
}

/// `recv` with `MSG_TRUNC` on a TCP socket: up to `len` bytes of what has
/// come taken (with `peek` only counted) and not stored; how many.
fn streamDiscard(of: *OpenFile, len: u64, nonblock: bool, peek: bool) u64 {
    const piece = heap.allocator.alloc(u8, @intCast(@min(@max(len, 1), SOCKET_PIECE))) catch return err(.NOMEM);
    defer heap.allocator.free(piece);
    var done: u64 = 0;
    while (true) {
        // The first piece may wait; after it, what is there now. (A look
        // sees one piece's worth at the most.)
        switch (ksocket.recv(of.socket, piece[0..@intCast(@min(len - done, piece.len))], nonblock or done != 0, peek)) {
            .n => |n| {
                done += n;
                if (n == 0 or peek or done == len) return done;
            },
            .err => |e| return if (done != 0) done else err(e),
        }
    }
}

/// One datagram from the program's `count` bytes at `ptr`, to `to` or
/// the socket's peer. `EMSGSIZE` if it does not fit one.
fn datagramSend(of: *OpenFile, ptr: u64, count: u64, to: ?ksocket.Name) u64 {
    if (of.socket.raw and !rawSendAllowed(of)) return err(.ACCES);
    if (count > knet.UDP_MAX) return err(.MSGSIZE);
    const len: usize = @intCast(count);
    // (Up to 64 KiB: on the heap, not the kernel stack.)
    const data = heap.allocator.alloc(u8, @max(len, 1)) catch return err(.NOMEM);
    defer heap.allocator.free(data);
    uaccess.copyFromUser(data[0..len], ptr) catch return err(.FAULT);
    return switch (ksocket.sendTo(of.socket, data[0..len], to, 0)) {
        .n => |n| n,
        .err => |e| err(e),
    };
}

/// The next datagram of a network socket into the program's buffer, with
/// `flags` (`MSG_DONTWAIT`, `MSG_PEEK`, `MSG_TRUNC`); its sender in
/// `from`, the rest of what is known of it in `arrival`.
fn datagramRecv(of: *OpenFile, ptr: u64, len: u64, flags: u64, from: ?*ksocket.Name, arrival: ?*ksocket.Arrival) u64 {
    const nonblock = nonblocking(of) or flags & abi.MSG.DONTWAIT != 0;
    const data = heap.allocator.alloc(u8, @intCast(@max(@min(len, knet.UDP_MAX), 1))) catch return err(.NOMEM);
    defer heap.allocator.free(data);
    var got: ksocket.Arrival = .{};
    switch (ksocket.recvFrom(of.socket, data[0..@intCast(@min(len, data.len))], nonblock, flags & abi.MSG.PEEK != 0, from, &got)) {
        .n => |n| {
            uaccess.copyToUser(ptr, data[0..n]) catch return err(.FAULT);
            if (arrival) |a| a.* = got;
            return truncAnswer(of, n, got.full_len, flags);
        },
        .err => |e| return err(e),
    }
}

/// What a receive of a network datagram answers: what was stored (`n`),
/// or with `MSG_TRUNC` the datagram's whole length (`full`), as Linux's
/// UDP does (its ICMP echo sockets do not).
fn truncAnswer(of: *OpenFile, n: usize, full: usize, flags: u64) u64 {
    return if (flags & abi.MSG.TRUNC != 0 and !of.socket.echo) full else n;
}

/// `sendto`: on a stream socket, `send` (the address is not looked at);
/// on a datagram socket, a datagram to the address given, or to its peer.
fn sysSendTo(fd: u64, ptr: u64, count: u64, flags: u64, addr: u64, addr_len: u64) u64 {
    if (lacks(fd, "write")) return err(.BADF);
    const of = switch (socketFile(fd)) {
        .of => |o| o,
        .err => |e| return e,
    };
    defer putFile(of);
    return sendOn(of, ptr, count, flags, addr, addr_len);
}

/// `sendto` on the socket `of`.
fn sendOnNow(of: *OpenFile, ptr: u64, count: u64, flags: u64, addr: u64, addr_len: u64) u64 {
    if (of.socket.netlink) |n| return netlinkSend(n, ptr, count, null, addr, addr_len);
    if (of.socket.packet) |p| return packetSend(p, ptr, count, null, addr, addr_len);
    if (of.socket.unix) |u| {
        // (Every datagram here, also one to the peer: an empty one is a
        // datagram too, which the stream's way would not send.)
        if (u.kind == .dgram) return unixSendTo(of, u, ptr, count, flags, addr, addr_len);
        return socketSend(of, ptr, count, flags);
    }
    if (ksocket.isDatagram(of.socket)) {
        const to: ?ksocket.Name = if (addr == 0) null else switch (sockaddrFromUser(addr, addr_len)) {
            .name => |n| n,
            .err => |e| return e,
        };
        if (to) |t| {
            if (!socketNetAllows(of, knetgrant.CONNECT, if (t.addr == 0) 0x7F00_0001 else t.addr, t.port)) return err(.ACCES);
        }
        return datagramSend(of, ptr, count, to);
    }
    return socketSend(of, ptr, count, flags);
}

/// `recvfrom`: `recv`, and the peer's address if asked for.
fn sysRecvFrom(fd: u64, ptr: u64, count: u64, flags: u64, addr: u64, len_ptr: u64) u64 {
    if (lacks(fd, "read")) return err(.BADF);
    const of = switch (socketFile(fd)) {
        .of => |o| o,
        .err => |e| return e,
    };
    defer putFile(of);
    return recvOn(of, ptr, count, flags, addr, len_ptr);
}

/// `recvfrom` on the socket `of`.
fn recvOnNow(of: *OpenFile, ptr: u64, count: u64, flags: u64, addr: u64, len_ptr: u64) u64 {
    if (of.socket.netlink) |n| return netlinkRecv(of, n, ptr, @min(count, abi.MAX_RW_COUNT), null, flags, addr, len_ptr, null, null);
    if (of.socket.packet) |p| return packetRecv(of, p, ptr, @min(count, abi.MAX_RW_COUNT), null, flags, addr, len_ptr, null);
    if (of.socket.unix) |u| {
        if (u.kind == .dgram) return unixRecvFrom(of, u, ptr, count, flags, addr, len_ptr);
        return socketRecv(of, ptr, count, flags);
    }
    if (ksocket.isDatagram(of.socket)) {
        const len = @min(count, abi.MAX_RW_COUNT);
        if (!user_range.valid(ptr, len)) return err(.FAULT);
        var from: ksocket.Name = .{ .addr = 0, .port = 0 };
        const got = datagramRecv(of, ptr, len, flags, &from, null);
        if (got <= abi.MAX_RW_COUNT and !sockaddrToUser(from, addr, len_ptr)) return err(.FAULT);
        return got;
    }
    const n = socketRecv(of, ptr, count, flags);
    if (n <= abi.MAX_RW_COUNT and addr != 0) { // not an error
        if (ksocket.peerName(of.socket)) |name| {
            if (!sockaddrToUser(name, addr, len_ptr)) return err(.FAULT);
        }
    }
    return n;
}

/// Whether `of` is a socket of datagrams (of the network or of the Unix
/// domain): a message is one datagram, whole.
fn sendsDatagrams(of: *OpenFile) bool {
    if (of.socket.netlink != null or of.socket.packet != null) return true;
    if (of.socket.unix) |u| return u.kind == .dgram or u.seqpacket;
    return ksocket.isDatagram(of.socket);
}

/// The most bytes a message in several pieces is gathered into: the
/// longest datagram there can be, and enough of a stream for one call.
const MESSAGE_MAX = 64 * 1024;

/// `sendmsg` on the socket `of`: the message `msg` describes, from its
/// pieces of memory in order, to the address it names (a datagram
/// socket) or the peer. Control messages: descriptors passed along over
/// the Unix domain (`SCM_RIGHTS`), the source of a datagram of the
/// network (`IP_PKTINFO`; `netControl`).
fn sendMsgOnNow(of: *OpenFile, msg: abi.MsgHdr, flags: u64) u64 {
    if (msg.iov_len > abi.IOV_MAX) return err(.MSGSIZE);
    // (Control messages are not looked at: none means anything here.)
    if (of.socket.netlink) |n| return netlinkSend(n, 0, 0, msg, msg.name, msg.name_len);
    if (of.socket.packet) |p| return packetSend(p, 0, 0, msg, msg.name, msg.name_len);
    // (Each way of sending in a function of its own: what one needs is
    // not in the frame under the others, which go deep into the network
    // stack.)
    var src: knet.Ip = 0;
    if (msg.control != 0 and msg.control_len != 0) {
        var sent: u64 = 0;
        if (sendMsgControl(of, &msg, flags, &src, &sent)) return sent;
    }
    // One piece, as nearly always: `sendto`. (Not with a source chosen.)
    if (msg.iov_len <= 1 and src == 0) return sendMsgOne(of, &msg, flags);
    if (!sendsDatagrams(of)) return sendMsgStream(of, &msg, flags);
    return sendMsgDatagram(of, &msg, flags, src);
}

/// `sendMsgOnNow`'s control messages: true if they ended the call (with
/// `sent`, an error or what a parcel of descriptors sent); otherwise the
/// source address they chose, if any, is in `src`.
fn sendMsgControl(of: *OpenFile, msg: *const abi.MsgHdr, flags: u64, src: *knet.Ip, sent: *u64) bool {
    if (of.socket.unix) |u| {
        // Descriptors passed along, and who sends, over a socket of the
        // Unix domain.
        const got = switch (unixControlFromUser(msg.control, msg.control_len)) {
            .got => |g| g,
            .err => |e| {
                sent.* = e;
                return true;
            },
        };
        if (got.parcel != null or got.creds != null) {
            sent.* = sendWithParcel(of, u, msg.*, flags, got.parcel, got.creds);
            return true;
        }
    } else switch (netControl(of, msg.control, msg.control_len)) {
        .src => |s| src.* = s,
        .err => |e| {
            sent.* = e;
            return true;
        },
    }
    return false;
}

/// `sendMsgOnNow` of one piece, or none.
fn sendMsgOne(of: *OpenFile, msg: *const abi.MsgHdr, flags: u64) u64 {
    const v: abi.IoVec = if (msg.iov_len == 0) .{ .base = 0, .len = 0 } else readIoVec(msg.iov, 0) orelse return err(.FAULT);
    return sendOn(of, v.base, v.len, flags, msg.name, msg.name_len);
}

/// `sendMsgOnNow` on a stream: piece after piece, as `writev`.
fn sendMsgStream(of: *OpenFile, msg: *const abi.MsgHdr, flags: u64) u64 {
    const pieces: usize = @intCast(msg.iov_len);
    var done: u64 = 0;
    for (0..pieces) |i| {
        const v = readIoVec(msg.iov, i) orelse return if (done == 0) err(.FAULT) else done;
        if (v.len == 0) continue;
        const n = socketSend(of, v.base, v.len, flags);
        if (n > abi.MAX_RW_COUNT) return if (done == 0) n else done; // an error
        done += n;
        if (n < v.len) break;
    }
    return done;
}

/// `sendMsgOnNow` of a datagram: its pieces gathered, and sent as one.
noinline fn sendMsgDatagram(of: *OpenFile, msg: *const abi.MsgHdr, flags: u64, src: knet.Ip) u64 {
    const pieces: usize = @intCast(msg.iov_len);
    var total: u64 = 0;
    for (0..pieces) |i| {
        const v = readIoVec(msg.iov, i) orelse return err(.FAULT);
        total = std.math.add(u64, total, v.len) catch return err(.MSGSIZE);
        if (total > MESSAGE_MAX) return err(.MSGSIZE);
    }
    const data = heap.allocator.alloc(u8, @intCast(@max(total, 1))) catch return err(.NOMEM);
    defer heap.allocator.free(data);
    var at: usize = 0;
    for (0..pieces) |i| {
        const v = readIoVec(msg.iov, i) orelse return err(.FAULT);
        // (The pieces may have changed since they were added up.)
        if (v.len > total - at) return err(.FAULT);
        uaccess.copyFromUser(data[at..][0..@intCast(v.len)], v.base) catch return err(.FAULT);
        at += @intCast(v.len);
    }
    const whole = data[0..at];
    if (of.socket.unix) |u| {
        if (whole.len > kunix.DGRAM_MAX) return err(.MSGSIZE);
        var to_unix: kunix.Target = undefined;
        if (msg.name != 0) {
            const failed = unixTarget(msg.name, msg.name_len, &to_unix);
            if (failed != 0) return failed;
        }
        const target: ?kunix.Target = if (msg.name == 0) null else to_unix;
        const nonblock = nonblocking(of) or flags & abi.MSG.DONTWAIT != 0;
        return kunix.sendTo(u, target, whole, nonblock) catch |e| return err(ksocket.unixError(e));
    }
    if (whole.len > knet.UDP_MAX) return err(.MSGSIZE);
    const to: ?ksocket.Name = if (msg.name == 0) null else switch (sockaddrFromUser(msg.name, msg.name_len)) {
        .name => |n| n,
        .err => |e| return e,
    };
    if (to) |t| {
        if (!socketNetAllows(of, knetgrant.CONNECT, if (t.addr == 0) 0x7F00_0001 else t.addr, t.port)) return err(.ACCES);
    }
    if (of.socket.raw and !rawSendAllowed(of)) return err(.ACCES);
    return switch (ksocket.sendTo(of.socket, whole, to, src)) {
        .n => |n| n,
        .err => |e| err(e),
    };
}

/// Write one control message (`level`, `type`, `data`) into the `room`
/// bytes at `control` of a `recvmsg`, as Linux's `put_cmsg` does: none
/// if there is no room for its header, cut to the room there is if
/// there is not enough for all of it (its length then says what was
/// written), and either way marked cut. The control bytes used (with
/// the padding after it, if there is room for that); null if the
/// program's memory could not be written.
fn putCmsg(control: u64, room: u64, level: i32, kind: i32, data: []const u8) ?struct { len: u64, truncated: bool } {
    const head = @sizeOf(abi.CmsgHdr);
    if (control == 0 or room < head) return .{ .len = 0, .truncated = true };
    const full = head + data.len;
    const len = @min(full, room);
    if (!toUser(control, abi.CmsgHdr{ .len = len, .level = level, .type = kind })) return null;
    uaccess.copyToUser(control + head, data[0..@intCast(len - head)]) catch return null;
    return .{ .len = @min(std.mem.alignForward(u64, full, 8), room), .truncated = len < full };
}

/// The most control bytes `sendmsg` reads on a socket of the network
/// (Linux's `optmem_max`): `ENOBUFS` above it.
const CONTROL_MAX = 20480;

/// The user and group an ID that cannot be told is told as (Linux's
/// `overflowuid` and `overflowgid`).
const OVERFLOW_ID: u32 = 65534;

/// The control messages of a `sendmsg` on a socket of the network, at
/// `control` (`len` bytes), walked as Linux walks them (`CMSG_NXTHDR`;
/// fewer bytes than a header are none at all; `EINVAL` for a header
/// whose length is wrong). A datagram socket takes `IP_PKTINFO` (exactly
/// one `struct in_pktinfo`): its `ipi_spec_dst`, if not 0, is the address
/// the datagram goes from, one of ours (`EINVAL` otherwise), and its
/// `ipi_ifindex` an interface there is (`ENODEV`); the route is still
/// the destination's. Other messages of the IP level and of the socket
/// level are not known here (`EINVAL`: Linux takes some, such as
/// `IP_TTL`); those of other levels are passed over, as on Linux. A TCP
/// socket looks at the socket level's only, as Linux's does. The
/// source, or 0.
fn netControl(of: *OpenFile, control: u64, len: u64) union(enum) { src: knet.Ip, err: u64 } {
    if (len > CONTROL_MAX) return .{ .err = err(.NOBUFS) };
    const head = @sizeOf(abi.CmsgHdr);
    const datagrams = ksocket.isDatagram(of.socket);
    var src: knet.Ip = 0;
    var at: u64 = 0;
    while (len - at >= head) {
        const h = fromUser(abi.CmsgHdr, control + at) orelse return .{ .err = err(.FAULT) };
        if (h.len < head or h.len > len - at) return .{ .err = err(.INVAL) };
        if (h.level == abi.SOL.SOCKET) return .{ .err = err(.INVAL) };
        if (datagrams and h.level == abi.IPPROTO.IP) {
            if (h.type != abi.IP.PKTINFO or h.len != head + @sizeOf(abi.InPktinfo)) return .{ .err = err(.INVAL) };
            const info = fromUser(abi.InPktinfo, control + at + head) orelse return .{ .err = err(.FAULT) };
            if (info.ifindex < 0 or (info.ifindex != 0 and !knet.hasInterface(@intCast(info.ifindex)))) return .{ .err = err(.NODEV) };
            const want = std.mem.readInt(u32, &info.spec_dst, .big);
            if (want != 0 and !knet.isOurs(want)) return .{ .err = err(.INVAL) };
            src = want;
        }
        const next = std.mem.alignForward(u64, h.len, 8);
        if (next > len - at) break;
        at += next;
    }
    return .{ .src = src };
}

/// `recvmsg` on the socket `of`: a message into the pieces of memory the
/// header at `msg_ptr` (read into `msg`) names, in order, and its
/// sender's address if asked for. The header gets back the address's
/// length, the control messages (descriptors passed along, `IP_PKTINFO`)
/// and the flags: `MSG_TRUNC` for a datagram that did not fit,
/// `MSG_CTRUNC` for control messages that did not.
fn recvMsgOnNow(of: *OpenFile, msg_ptr: u64, msg: abi.MsgHdr, flags: u64) u64 {
    if (msg.iov_len > abi.IOV_MAX) return err(.MSGSIZE);
    if (of.socket.netlink) |n| return netlinkRecvMsg(of, n, msg_ptr, msg, flags);
    if (of.socket.packet) |p| return packetRecvMsg(of, p, msg_ptr, msg, flags);
    const name_len_ptr = msg_ptr + @offsetOf(abi.MsgHdr, "name_len");
    var n: u64 = 0;
    var control_len: u64 = 0;
    var msg_flags: i32 = 0;
    if (msg.iov_len <= 1 and of.socket.unix == null and !ksocket.isDatagram(of.socket)) {
        // One piece of a TCP stream, as nearly always: `recvfrom`. (Not
        // for datagrams, which may not fit, nor for the Unix domain:
        // descriptors may come with its messages.)
        const v: abi.IoVec = if (msg.iov_len == 0) .{ .base = 0, .len = 0 } else readIoVec(msg.iov, 0) orelse return err(.FAULT);
        n = recvOn(of, v.base, v.len, flags, msg.name, name_len_ptr);
        if (n > abi.MAX_RW_COUNT) return n; // an error
    } else {
        // Several: read once into one piece of the kernel's, and dealt
        // out. (A stream gives what fits it now, as any read may.)
        const pieces: usize = @intCast(msg.iov_len);
        var room: u64 = 0;
        for (0..pieces) |i| {
            const v = readIoVec(msg.iov, i) orelse return err(.FAULT);
            if (!user_range.valid(v.base, v.len)) return err(.FAULT);
            room = @min(MESSAGE_MAX, room +| v.len);
        }
        const data = heap.allocator.alloc(u8, @intCast(@max(room, 1))) catch return err(.NOMEM);
        defer heap.allocator.free(data);
        const into = data[0..@intCast(room)];
        const nonblock = nonblocking(of) or flags & abi.MSG.DONTWAIT != 0;
        const peek = flags & abi.MSG.PEEK != 0;
        var got: usize = 0;
        // A datagram's whole length; a stream's bytes are not stored with
        // `MSG_TRUNC` (TCP).
        var full: usize = 0;
        var store = true;
        if (of.socket.unix) |u| {
            var parcel: ?*kunix.Parcel = null;
            var from: kunix.Name = .{};
            var creds: ?kunix.Creds = null;
            got = (if (u.kind == .dgram)
                kunix.recvFromWith(u, into, &from, nonblock, peek, &parcel, &full, &creds)
            else
                kunix.recvWith(u, into, nonblock, peek, &parcel, &creds, &full)) catch |e| return err(ksocket.unixError(e));
            // Who sent it (`SO_PASSCRED`), first, as Linux puts it; a
            // message without is told as process 0 of user and group
            // 65534 (Linux's `overflowuid`).
            if (creds) |c| {
                const told: abi.Ucred = .{
                    .pid = @intCast(c.pid),
                    .uid = if (c.uid == kcred.NONE) OVERFLOW_ID else c.uid,
                    .gid = if (c.gid == kcred.NONE) OVERFLOW_ID else c.gid,
                };
                const put = putCmsg(msg.control, msg.control_len, abi.SOL.SOCKET, abi.SCM.CREDENTIALS, std.mem.asBytes(&told)) orelse {
                    if (parcel) |pc| dropParcel(pc);
                    return err(.FAULT);
                };
                control_len = put.len;
                if (put.truncated) msg_flags |= abi.MSG.CTRUNC;
            }
            // The descriptors that came with it: they are this process's
            // now, whatever else of the call fails.
            if (parcel) |pc| {
                const given = deliverParcel(pc, msg.control + control_len, msg.control_len - control_len, flags & abi.MSG.CMSG_CLOEXEC != 0);
                control_len += given.len;
                if (given.truncated) msg_flags |= abi.MSG.CTRUNC;
            }
            if (u.kind == .dgram) {
                if (!unixNameToUser(from, msg.name, name_len_ptr)) return err(.FAULT);
                if (full > got) msg_flags |= abi.MSG.TRUNC;
                n = if (flags & abi.MSG.TRUNC != 0) full else got;
            } else {
                if (msg.name != 0 and !toUser(name_len_ptr, @as(u32, 0))) return err(.FAULT);
                // (A `SOCK_SEQPACKET` message that did not fit, as a
                // datagram's.)
                if (u.seqpacket and full > got) msg_flags |= abi.MSG.TRUNC;
                n = if (u.seqpacket and flags & abi.MSG.TRUNC != 0) full else got;
            }
        } else if (ksocket.isDatagram(of.socket)) {
            var from: ksocket.Name = .{ .addr = 0, .port = 0 };
            var arrival: ksocket.Arrival = .{};
            switch (ksocket.recvFrom(of.socket, into[0..@min(into.len, knet.UDP_MAX)], nonblock, peek, &from, &arrival)) {
                .n => |k| got = k,
                .err => |e| return err(e),
            }
            if (!sockaddrToUser(from, msg.name, name_len_ptr)) return err(.FAULT);
            if (arrival.full_len > got) msg_flags |= abi.MSG.TRUNC;
            if (of.socket.pktinfo) {
                const where = knet.arrivalInfo(arrival.dst);
                var info: abi.InPktinfo = .{ .ifindex = @intCast(where.ifindex) };
                std.mem.writeInt(u32, &info.spec_dst, where.spec_dst, .big);
                std.mem.writeInt(u32, &info.addr, arrival.dst, .big);
                const put = putCmsg(msg.control, msg.control_len, abi.IPPROTO.IP, abi.IP.PKTINFO, std.mem.asBytes(&info)) orelse return err(.FAULT);
                control_len = put.len;
                if (put.truncated) msg_flags |= abi.MSG.CTRUNC;
            }
            n = truncAnswer(of, got, arrival.full_len, flags);
        } else {
            switch (ksocket.recv(of.socket, into, nonblock, peek)) {
                .n => |k| got = k,
                .err => |e| return err(e),
            }
            if (msg.name != 0 and !toUser(name_len_ptr, @as(u32, 0))) return err(.FAULT);
            store = flags & abi.MSG.TRUNC == 0;
            n = got;
        }
        var at: usize = 0;
        for (0..pieces) |i| {
            if (at == got or !store) break;
            const v = readIoVec(msg.iov, i) orelse return err(.FAULT);
            const part: usize = @intCast(@min(v.len, got - at));
            uaccess.copyToUser(v.base, data[at..][0..part]) catch return err(.FAULT);
            at += part;
        }
    }
    if (!toUser(msg_ptr + @offsetOf(abi.MsgHdr, "control_len"), control_len)) return err(.FAULT);
    if (!toUser(msg_ptr + @offsetOf(abi.MsgHdr, "flags"), msg_flags)) return err(.FAULT);
    return n;
}

/// What the control messages of a `sendmsg` on a socket of the Unix
/// domain say: descriptors passed along (a parcel, see `parcelFromUser`)
/// and who sends (`SCM_CREDENTIALS`, checked: `saidCreds`).
const UnixControl = struct { parcel: ?*kunix.Parcel = null, creds: ?kunix.Creds = null };

/// The control messages at `control` (`control_len` bytes) of a
/// `sendmsg` on a socket of the Unix domain, walked as Linux walks them
/// (`CMSG_NXTHDR`): at most one `SCM_RIGHTS`, and `SCM_CREDENTIALS`
/// (exactly one `struct ucred`; the last one counts, as on Linux).
/// `EINVAL` for fewer bytes than a header, a header whose length is
/// wrong, a second `SCM_RIGHTS`, and any other message (Linux passes
/// over those of other levels: here they are not passed over in
/// silence). The parcel is the caller's to send or let go of.
noinline fn unixControlFromUser(control: u64, control_len: u64) union(enum) { got: UnixControl, err: u64 } {
    const head = @sizeOf(abi.CmsgHdr);
    if (control_len < head) return .{ .err = err(.INVAL) };
    var rights_at: ?u64 = null;
    var rights_len: u64 = 0;
    var got: UnixControl = .{};
    var at: u64 = 0;
    while (control_len - at >= head) {
        const h = fromUser(abi.CmsgHdr, control + at) orelse return .{ .err = err(.FAULT) };
        if (h.len < head or h.len > control_len - at) return .{ .err = err(.INVAL) };
        if (h.level != abi.SOL.SOCKET) return .{ .err = err(.INVAL) };
        switch (h.type) {
            abi.SCM.RIGHTS => {
                if (rights_at != null) return .{ .err = err(.INVAL) };
                rights_at = at;
                rights_len = control_len - at;
            },
            abi.SCM.CREDENTIALS => {
                if (h.len != head + @sizeOf(abi.Ucred)) return .{ .err = err(.INVAL) };
                const said = fromUser(abi.Ucred, control + at + head) orelse return .{ .err = err(.FAULT) };
                got.creds = switch (saidCreds(said)) {
                    .creds => |c| c,
                    .err => |e| return .{ .err = e },
                };
            },
            else => return .{ .err = err(.INVAL) },
        }
        const next = std.mem.alignForward(u64, h.len, 8);
        if (next > control_len - at) break;
        at += next;
    }
    if (rights_at) |r| switch (parcelFromUser(control + r, rights_len)) {
        .parcel => |p| got.parcel = p,
        .err => |e| return .{ .err = e },
    };
    return .{ .got = got };
}

/// Whether the caller may say it is `c` in `SCM_CREDENTIALS`, by Linux's
/// rule (`scm_creds.zig`): `EINVAL`, `EPERM`, or `ESRCH` for a process
/// that is not there.
fn saidCreds(c: abi.Ucred) union(enum) { creds: kunix.Creds, err: u64 } {
    const me = thread.current();
    const sender: scm_creds.Sender = .{
        .pid = me.process.?.pid,
        .uid = me.cred.uid,
        .gid = me.cred.gid,
        .sys_admin = kcred.capable(&me.cred, .sys_admin),
        .setuid = kcred.capable(&me.cred, .setuid),
        .setgid = kcred.capable(&me.cred, .setgid),
    };
    const other = scm_creds.check(&sender, .{ .pid = c.pid, .uid = c.uid, .gid = c.gid }) catch |e| return .{ .err = switch (e) {
        error.Invalid => err(.INVAL),
        error.NotPermitted => err(.PERM),
    } };
    if (other) {
        if (c.pid <= 0) return .{ .err = err(.SRCH) };
        const p = proc.findRetained(@intCast(c.pid)) orelse return .{ .err = err(.SRCH) };
        proc.release(p);
    }
    return .{ .creds = .{ .pid = @intCast(c.pid), .uid = c.uid, .gid = c.gid } };
}

/// The descriptors a `sendmsg` passes along (an `SCM_RIGHTS` control
/// message, at `control`, with `control_len` bytes from there to the
/// end of the control messages), as a parcel holding a reference to
/// each open file and the sender's rights on it: the caller's to send or
/// to let go of (`dropParcel`). Null if the message names none. `EINVAL`
/// for too many descriptors; `EBADF` for one that is not open.
fn parcelFromUser(control: u64, control_len: u64) union(enum) { parcel: ?*kunix.Parcel, err: u64 } {
    const head = @sizeOf(abi.CmsgHdr);
    if (control_len < head) return .{ .err = err(.INVAL) };
    const h = fromUser(abi.CmsgHdr, control) orelse return .{ .err = err(.FAULT) };
    if (h.len < head or h.len > control_len or h.len > head + 4 * kunix.MAX_PASSED) return .{ .err = err(.INVAL) };
    // (Read again: it may have changed since it was walked.)
    if (h.level != abi.SOL.SOCKET or h.type != abi.SCM.RIGHTS) return .{ .err = err(.INVAL) };
    const bytes = h.len - head;
    if (bytes % 4 != 0 or bytes / 4 > kunix.MAX_PASSED) return .{ .err = err(.INVAL) };
    const count: usize = @intCast(bytes / 4);
    if (count == 0) return .{ .parcel = null };
    var items: [kunix.MAX_PASSED]kunix.Passed = undefined;
    var have: usize = 0;
    var failed: ?u64 = null;
    while (have < count) : (have += 1) {
        const fd = fromUser(i32, control + head + 4 * have) orelse {
            failed = err(.FAULT);
            break;
        };
        const file = (if (fd < 0) null else getFileAny(@intCast(fd))) orelse {
            failed = err(.BADF);
            break;
        };
        items[have] = .{ .file = file, .rights = @bitCast(rightsOf(@intCast(fd))) };
    }
    if (failed == null) {
        if (kunix.newParcel(items[0..count])) |p| return .{ .parcel = p } else |_| failed = err(.NOMEM);
    }
    for (items[0..have]) |one| putFile(one.file);
    return .{ .err = failed.? };
}

/// Let go of a parcel that was not sent: its files, and itself.
fn dropParcel(pc: *kunix.Parcel) void {
    for (pc.items[0..pc.count]) |one| putFile(one.file);
    kunix.freeParcel(pc);
}

/// `sendmsg` on the Unix-domain socket `u` with descriptors passed along
/// (`pc`, which is the receiver's socket's when this succeeds and let go
/// of when it fails). The message's pieces are gathered first: at most
/// `MESSAGE_MAX` bytes go with descriptors (`EMSGSIZE`), and a stream
/// needs at least one byte to carry them (`EINVAL`), as on Linux. The
/// message says it is from `creds` (`SCM_CREDENTIALS`, checked), if
/// given.
fn sendWithParcel(of: *OpenFile, u: *kunix.Unix, msg: abi.MsgHdr, flags: u64, pc: ?*kunix.Parcel, creds: ?kunix.Creds) u64 {
    var owned = true;
    defer if (owned) if (pc) |p| dropParcel(p);
    const pieces: usize = @intCast(msg.iov_len);
    var total: u64 = 0;
    for (0..pieces) |i| {
        const v = readIoVec(msg.iov, i) orelse return err(.FAULT);
        total = std.math.add(u64, total, v.len) catch return err(.MSGSIZE);
        if (total > MESSAGE_MAX) return err(.MSGSIZE);
    }
    const data = heap.allocator.alloc(u8, @intCast(@max(total, 1))) catch return err(.NOMEM);
    defer heap.allocator.free(data);
    var at: usize = 0;
    for (0..pieces) |i| {
        const v = readIoVec(msg.iov, i) orelse return err(.FAULT);
        if (v.len > total - at) return err(.FAULT); // (changed since they were added up)
        uaccess.copyFromUser(data[at..][0..@intCast(v.len)], v.base) catch return err(.FAULT);
        at += @intCast(v.len);
    }
    const whole = data[0..at];
    const nonblock = nonblocking(of) or flags & abi.MSG.DONTWAIT != 0;
    if (u.kind == .dgram) {
        if (whole.len > kunix.DGRAM_MAX) return err(.MSGSIZE);
        var to_unix: kunix.Target = undefined;
        if (msg.name != 0) {
            const failed = unixTarget(msg.name, msg.name_len, &to_unix);
            if (failed != 0) return failed;
        }
        const target: ?kunix.Target = if (msg.name == 0) null else to_unix;
        const n = kunix.sendToWith(u, target, whole, nonblock, pc, creds) catch |e| return err(ksocket.unixError(e));
        owned = false;
        return n;
    }
    const n = kunix.sendWith(u, whole, nonblock, pc, creds) catch |e| {
        if (e == error.Broken and flags & abi.MSG.NOSIGNAL == 0) {
            const me = thread.current();
            _ = proc.withThread(me.process.?, me.id, signal.sendThreadLocked, 13);
        }
        return err(ksocket.unixError(e));
    };
    owned = false;
    return n;
}

/// Give the calling process the files of `pc`, which came with the
/// message it is receiving: a descriptor for each (closed on `execve`
/// with `cloexec`), with the rights the sender had on its own, written
/// as one `SCM_RIGHTS` control message into the `room` bytes at
/// `control`. Those there is no room for (in the buffer, or in the
/// descriptor table) are let go of, and the message is marked cut
/// (`MSG_CTRUNC`). Returns the control bytes written. Frees `pc`.
fn deliverParcel(pc: *kunix.Parcel, control: u64, room: u64, cloexec: bool) struct { len: u64, truncated: bool } {
    defer kunix.freeParcel(pc);
    const head = @sizeOf(abi.CmsgHdr);
    const p = thread.current().process.?;
    const fit: usize = if (control == 0 or room < head + 4) 0 else @intCast(@min(pc.count, (room - head) / 4));
    var installed: usize = 0;
    while (installed < fit) : (installed += 1) {
        const one = pc.items[installed];
        const fd = installFileWith(p, one.file, 0, .{ .cloexec = cloexec, .rights = @bitCast(one.rights) }) orelse break;
        // (Stored one by one: what cannot be stored is still the
        // process's, as on Linux.)
        _ = toUser(control + head + 4 * installed, @as(i32, @intCast(fd)));
    }
    for (pc.items[installed..pc.count]) |one| putFile(one.file);
    if (installed == 0) return .{ .len = 0, .truncated = true };
    const len = head + 4 * installed;
    _ = toUser(control, abi.CmsgHdr{ .len = len, .level = abi.SOL.SOCKET, .type = abi.SCM.RIGHTS });
    return .{ .len = @min(room, std.mem.alignForward(u64, len, 8)), .truncated = installed < pc.count };
}

/// `sendmsg(fd, msg, flags)`. See `sendMsgOn`.
fn sysSendMsg(fd: u64, msg_ptr: u64, flags: u64) u64 {
    if (lacks(fd, "write")) return err(.BADF);
    const of = switch (socketFile(fd)) {
        .of => |o| o,
        .err => |e| return e,
    };
    defer putFile(of);
    const msg = fromUser(abi.MsgHdr, msg_ptr) orelse return err(.FAULT);
    return sendMsgOn(of, msg, flags);
}

/// `recvmsg(fd, msg, flags)`. See `recvMsgOn`.
fn sysRecvMsg(fd: u64, msg_ptr: u64, flags: u64) u64 {
    if (lacks(fd, "read")) return err(.BADF);
    const of = switch (socketFile(fd)) {
        .of => |o| o,
        .err => |e| return e,
    };
    defer putFile(of);
    const msg = fromUser(abi.MsgHdr, msg_ptr) orelse return err(.FAULT);
    return recvMsgOn(of, msg_ptr, msg, flags);
}

/// `sendmmsg(fd, vec, count, flags)`: several messages in one call (the
/// two questions of a name lookup, by glibc). Each gets its length;
/// returns how many went, or the first one's error.
fn sysSendMMsg(fd: u64, vec: u64, count: u64, flags: u64) u64 {
    if (lacks(fd, "write")) return err(.BADF);
    const of = switch (socketFile(fd)) {
        .of => |o| o,
        .err => |e| return e,
    };
    defer putFile(of);
    var sent: u64 = 0;
    while (sent < @min(count, abi.IOV_MAX)) : (sent += 1) {
        const at = std.math.add(u64, vec, sent * @sizeOf(abi.MMsgHdr)) catch return if (sent == 0) err(.FAULT) else sent;
        const one = fromUser(abi.MMsgHdr, at) orelse return if (sent == 0) err(.FAULT) else sent;
        const n = sendMsgOn(of, one.hdr, flags);
        if (n > abi.MAX_RW_COUNT) return if (sent == 0) n else sent;
        if (!toUser(at + @offsetOf(abi.MMsgHdr, "len"), @as(u32, @intCast(n)))) return if (sent == 0) err(.FAULT) else sent;
    }
    return sent;
}

/// `recvmmsg(fd, vec, count, flags, timeout)`: several messages in one
/// call; with `MSG_WAITFORONE` it waits for the first only. Each gets its
/// length; returns how many came, or the first one's error.
///
/// The timeout (a `timespec`; `EINVAL` for what is no time) is looked at
/// after each message, as on Linux: once it has run out, no more are
/// taken, and what was left of it is written back when any came (zero:
/// it ran out). Unlike Linux (where, as its manual says under BUGS, it
/// is only looked at then, so that a call waiting for a message that
/// never comes waits for ever), a wait ends at it too: when it is up the
/// messages that came are the answer, or `EAGAIN` if none did, as a
/// receive's own timeout (`SO_RCVTIMEO`) ends.
fn sysRecvMMsg(fd: u64, vec: u64, count: u64, flags: u64, timeout: u64) u64 {
    if (lacks(fd, "read")) return err(.BADF);
    // When the time is up: in nanoseconds of the clock, and for the
    // waits with the thread's timer slack after it (`timer.userDeadline`).
    var end_ns: ?u64 = null;
    var until: ?u64 = null;
    if (timeout != 0) {
        const ns = switch (userNanos(timeout)) {
            .ns => |v| v,
            .fail => |e| return e,
        };
        end_ns = futex.monotonicNanos() +| ns;
        until = timer.userDeadline(ns);
    }
    const of = switch (socketFile(fd)) {
        .of => |o| o,
        .err => |e| return e,
    };
    defer putFile(of);
    const each = flags & ~@as(u64, abi.MSG.WAITFORONE);
    var got: u64 = 0;
    const failed: ?u64 = while (got < @min(count, abi.IOV_MAX)) {
        const at = std.math.add(u64, vec, got * @sizeOf(abi.MMsgHdr)) catch break err(.FAULT);
        const one = fromUser(abi.MMsgHdr, at) orelse break err(.FAULT);
        const waiting = got == 0 or flags & abi.MSG.WAITFORONE == 0;
        const n = recvMsgOnUntil(of, at, one.hdr, if (waiting) each else each | abi.MSG.DONTWAIT, until);
        if (n > abi.MAX_RW_COUNT) break n;
        if (!toUser(at + @offsetOf(abi.MMsgHdr, "len"), @as(u32, @intCast(n)))) break err(.FAULT);
        got += 1;
        if (end_ns) |e| {
            if (futex.monotonicNanos() >= e) break null;
        }
    } else null;
    if (got == 0) return failed orelse 0;
    if (end_ns) |e| {
        if (!toUser(timeout, timeSpec(e -| futex.monotonicNanos()))) return err(.FAULT);
    }
    return got;
}

fn sysShutdown(fd: u64, how: u64) u64 {
    const of = switch (socketFile(fd)) {
        .of => |o| o,
        .err => |e| return e,
    };
    defer putFile(of);
    if (of.socket.netlink != null or of.socket.packet != null) return err(.OPNOTSUPP); // (as Linux's `sock_no_shutdown`)
    return if (ksocket.shutdown(of.socket, how)) |e| err(e) else 0;
}

/// `getsockname` and `getpeername` (`ENOTCONN` without a peer).
fn sysSockName(fd: u64, addr: u64, len_ptr: u64, peer: bool) u64 {
    const of = switch (socketFile(fd)) {
        .of => |o| o,
        .err => |e| return e,
    };
    defer putFile(of);
    if (of.socket.packet) |p| {
        if (peer) return err(.NOTCONN);
        if (addr == 0) return err(.FAULT);
        return if (packetNameToUser(kpacket.name(p), addr, len_ptr)) 0 else err(.FAULT);
    }
    if (of.socket.netlink) |n| {
        // (The peer of one never connected is the kernel, as on Linux.)
        const names = knetlink.names(n);
        if (addr == 0) return err(.FAULT);
        const ok = if (peer) netlinkNameToUser(names.peer_port, names.peer_groups, addr, len_ptr) else netlinkNameToUser(names.port, names.groups, addr, len_ptr);
        return if (ok) 0 else err(.FAULT);
    }
    if (of.socket.unix) |u| {
        const name = if (peer) kunix.peerName(u) orelse return err(.NOTCONN) else kunix.localName(u);
        if (addr == 0) return err(.FAULT);
        return if (unixNameToUser(name, addr, len_ptr)) 0 else err(.FAULT);
    }
    const name = if (peer) ksocket.peerName(of.socket) orelse return err(.NOTCONN) else ksocket.localName(of.socket);
    if (addr == 0) return err(.FAULT);
    return if (sockaddrToUser(name, addr, len_ptr)) 0 else err(.FAULT);
}

/// `setsockopt`: the options servers set. Those that change nothing here
/// yet (address reuse) are kept and told back; unknown ones are
/// `ENOPROTOOPT`.
fn sysSetSockOpt(fd: u64, level: u64, name: u64, value_ptr: u64, len: u64) u64 {
    const of = switch (socketFile(fd)) {
        .of => |o| o,
        .err => |e| return e,
    };
    defer putFile(of);
    if (level == abi.SOL.SOCKET) switch (name) {
        // For every kind of socket, and a `struct timeval`, not a number.
        abi.SO.RCVTIMEO, abi.SO.RCVTIMEO_NEW, abi.SO.SNDTIMEO, abi.SO.SNDTIMEO_NEW => {
            if (len < @sizeOf(abi.TimeVal)) return err(.INVAL);
            const tv = fromUser(abi.TimeVal, value_ptr) orelse return err(.FAULT);
            if (tv.sec < 0 or tv.usec < 0 or tv.usec >= std.time.us_per_s) return err(.DOM); // as Linux
            // Rounded up to a millisecond: a short timeout is not none.
            const ms: u64 = @as(u64, @intCast(tv.sec)) *| 1000 +| (@as(u64, @intCast(tv.usec)) + 999) / 1000;
            const kept: u32 = @intCast(@min(ms, std.math.maxInt(u32)));
            if (name == abi.SO.RCVTIMEO or name == abi.SO.RCVTIMEO_NEW) of.socket.recv_timeout_ms = kept else of.socket.send_timeout_ms = kept;
            return 0;
        },
        // A `struct linger`: kept for every kind of socket, as on Linux;
        // what it does is `close`'s (TCP).
        abi.SO.LINGER => {
            if (len < @sizeOf(abi.Linger)) return err(.INVAL);
            const l = fromUser(abi.Linger, value_ptr) orelse return err(.FAULT);
            of.socket.linger_on = l.onoff != 0;
            if (l.onoff != 0) of.socket.linger_s = l.linger;
            return 0;
        },
        else => {},
    };
    if (of.socket.netlink) |n| {
        if (level == abi.SOL.SOCKET and name == abi.SO.ATTACH_FILTER) return netlinkAttachFilter(n, value_ptr, len);
    }
    if (len < 4) return err(.INVAL);
    const value = fromUser(u32, value_ptr) orelse return err(.FAULT);
    if (of.socket.netlink) |n| return netlinkSetOpt(n, level, name, value);
    if (of.socket.packet != null) {
        if (level == abi.SOL.SOCKET and (name == abi.SO.SNDBUF or name == abi.SO.RCVBUF)) return 0;
        return err(.NOPROTOOPT);
    }

    if (of.socket.unix) |u| {
        // Who sent what is read comes with it.
        if (level == abi.SOL.SOCKET and name == abi.SO.PASSCRED) {
            kunix.setPassCred(u, value != 0);
            return 0;
        }
        // The rest that programs set on local sockets changes nothing
        // here: buffer sizes, address reuse.
        return switch (level) {
            abi.SOL.SOCKET => switch (name) {
                abi.SO.SNDBUF, abi.SO.RCVBUF, abi.SO.REUSEADDR, abi.SO.KEEPALIVE => 0,
                else => err(.NOPROTOOPT),
            },
            else => err(.NOPROTOOPT),
        };
    }
    const sock = of.socket;
    switch (level) {
        abi.SOL.SOCKET => switch (name) {
            abi.SO.REUSEADDR => sock.reuse_addr = value != 0,
            abi.SO.REUSEPORT => sock.reuse_port = value != 0,
            abi.SO.KEEPALIVE => ksocket.setKeepalive(sock, value != 0),
            // The buffers have one size; a wish for another is heard.
            abi.SO.SNDBUF, abi.SO.RCVBUF, abi.SO.BROADCAST => {},
            else => return err(.NOPROTOOPT),
        },
        abi.IPPROTO.IP => switch (name) {
            // Taken: a connected datagram socket is told of an ICMP error
            // for what it sent in any case (`ECONNREFUSED` from its next
            // call), which is what glibc's resolver sets this for, and
            // gives up without. The queue of errors the option also means
            // on Linux (`MSG_ERRQUEUE`) is not there.
            abi.IP.RECVERR => {},
            // Each datagram received says where it came to (`recvmsg`);
            // taken on any socket of the network, as on Linux.
            abi.IP.PKTINFO => sock.pktinfo = value != 0,
            // Who writes a raw socket's IP header; a socket of
            // another type has no such option (`ENOPROTOOPT`).
            abi.IP.HDRINCL => if (sock.raw) {
                sock.hdrincl = value != 0;
            } else return err(.NOPROTOOPT),
            else => return err(.NOPROTOOPT),
        },
        abi.IPPROTO.TCP => switch (name) {
            abi.TCP.NODELAY => ksocket.setNodelay(sock, value != 0),
            abi.TCP.QUICKACK => ksocket.setQuickack(sock, value != 0),
            abi.TCP.KEEPIDLE => if (!ksocket.setKeepTime(sock, .idle, value)) return err(.INVAL),
            abi.TCP.KEEPINTVL => if (!ksocket.setKeepTime(sock, .interval, value)) return err(.INVAL),
            abi.TCP.KEEPCNT => if (!ksocket.setKeepTime(sock, .count, value)) return err(.INVAL),
            else => return err(.NOPROTOOPT),
        },
        else => return err(.NOPROTOOPT),
    }
    return 0;
}

/// `getsockopt` of who is at the other end, as Linux's `sock_getsockopt`
/// answers. `SO_PEERCRED`: a `struct ucred` (its process, effective user
/// and group; process 0, user and group -1 for nobody: a socket not
/// connected, a datagram socket's `connect`, a socket of the network),
/// as much of it as there is room for. `SO_PEERGROUPS`: its
/// supplementary groups, an array of `gid_t`; `ENODATA` for nobody,
/// `ERANGE` with the length needed when there is not room for all.
fn peerOption(of: *OpenFile, name: u64, room: u32, value_ptr: u64, len_ptr: u64) u64 {
    const peer: ?kunix.Peer = if (of.socket.unix) |u| kunix.peerCred(u) else null;
    defer if (peer) |p| p.release();
    if (name == abi.SO.PEERCRED) {
        const told: abi.Ucred = if (peer) |p|
            .{ .pid = @intCast(p.pid), .uid = p.uid, .gid = p.gid }
        else
            .{ .pid = 0, .uid = kcred.NONE, .gid = kcred.NONE };
        const n: u32 = @min(room, @sizeOf(abi.Ucred));
        uaccess.copyToUser(value_ptr, std.mem.asBytes(&told)[0..n]) catch return err(.FAULT);
        return if (toUser(len_ptr, n)) 0 else err(.FAULT);
    }
    const p = peer orelse return err(.NODATA);
    const groups: []const u32 = if (p.groups) |g| g.ids else &.{};
    const need: u32 = @intCast(groups.len * 4);
    if (room < need) return if (toUser(len_ptr, need)) err(.RANGE) else err(.FAULT);
    uaccess.copyToUser(value_ptr, std.mem.sliceAsBytes(groups)) catch return err(.FAULT);
    return if (toUser(len_ptr, need)) 0 else err(.FAULT);
}

/// `getsockopt`: an `int` for every option known here.
fn sysGetSockOpt(fd: u64, level: u64, name: u64, value_ptr: u64, len_ptr: u64) u64 {
    const of = switch (socketFile(fd)) {
        .of => |o| o,
        .err => |e| return e,
    };
    defer putFile(of);
    const room = fromUser(u32, len_ptr) orelse return err(.FAULT);
    if (level == abi.SOL.SOCKET) switch (name) {
        abi.SO.RCVTIMEO, abi.SO.RCVTIMEO_NEW, abi.SO.SNDTIMEO, abi.SO.SNDTIMEO_NEW => {
            if (room < @sizeOf(abi.TimeVal)) return err(.INVAL);
            const ms: u64 = if (name == abi.SO.RCVTIMEO or name == abi.SO.RCVTIMEO_NEW) of.socket.recv_timeout_ms else of.socket.send_timeout_ms;
            const tv: abi.TimeVal = .{ .sec = @intCast(ms / 1000), .usec = @intCast(ms % 1000 * 1000) };
            if (!toUser(value_ptr, tv)) return err(.FAULT);
            return if (toUser(len_ptr, @as(u32, @sizeOf(abi.TimeVal)))) 0 else err(.FAULT);
        },
        // What was set; as much of it as there is room for, as Linux
        // gives it (a length of 4 is `l_onoff` alone).
        abi.SO.LINGER => {
            if (@as(i32, @bitCast(room)) < 0) return err(.INVAL);
            const l: abi.Linger = .{ .onoff = @intFromBool(of.socket.linger_on), .linger = of.socket.linger_s };
            const n: u32 = @min(room, @sizeOf(abi.Linger));
            uaccess.copyToUser(value_ptr, std.mem.asBytes(&l)[0..n]) catch return err(.FAULT);
            return if (toUser(len_ptr, n)) 0 else err(.FAULT);
        },
        abi.SO.PEERCRED, abi.SO.PEERGROUPS => {
            if (@as(i32, @bitCast(room)) < 0) return err(.INVAL);
            return peerOption(of, name, room, value_ptr, len_ptr);
        },
        else => {},
    };
    if (room < 4) return err(.INVAL);
    if (of.socket.packet) |p| {
        const answer = packetGetOpt(p, level, name) orelse return err(.NOPROTOOPT);
        if (!toUser(value_ptr, answer)) return err(.FAULT);
        return if (toUser(len_ptr, @as(u32, 4))) 0 else err(.FAULT);
    }
    if (of.socket.netlink) |n| {
        const answer = netlinkGetOpt(n, level, name) orelse return err(.NOPROTOOPT);
        if (!toUser(value_ptr, answer)) return err(.FAULT);
        return if (toUser(len_ptr, @as(u32, 4))) 0 else err(.FAULT);
    }
    if (of.socket.unix) |u| {
        if (level != abi.SOL.SOCKET) return err(.NOPROTOOPT);
        const answer: u32 = switch (name) {
            abi.SO.PASSCRED => @intFromBool(kunix.passCred(u)),
            abi.SO.ERROR => ksocket.takeError(of.socket), // the peer closed with bytes unread: ECONNRESET, once
            abi.SO.TYPE => if (u.seqpacket) abi.SOCK.SEQPACKET else if (u.kind == .stream) abi.SOCK.STREAM else abi.SOCK.DGRAM,
            abi.SO.DOMAIN => abi.AF.UNIX,
            abi.SO.PROTOCOL => 0,
            abi.SO.ACCEPTCONN => @intFromBool(kunix.isListening(u)),
            abi.SO.SNDBUF, abi.SO.RCVBUF => kunix.STREAM_BUFFER,
            else => return err(.NOPROTOOPT),
        };
        if (!toUser(value_ptr, answer)) return err(.FAULT);
        return if (toUser(len_ptr, @as(u32, 4))) 0 else err(.FAULT);
    }
    const sock = of.socket;
    const value: u32 = switch (level) {
        abi.SOL.SOCKET => switch (name) {
            abi.SO.ERROR => ksocket.takeError(sock),
            abi.SO.TYPE => if (sock.raw) abi.SOCK.RAW else if (ksocket.isDatagram(sock)) abi.SOCK.DGRAM else abi.SOCK.STREAM,
            abi.SO.DOMAIN => abi.AF.INET,
            abi.SO.PROTOCOL => if (sock.raw) sock.raw_proto else if (sock.echo) abi.IPPROTO.ICMP else if (ksocket.isDatagram(sock)) abi.IPPROTO.UDP else abi.IPPROTO.TCP,
            abi.SO.ACCEPTCONN => @intFromBool(sock.state.load(.acquire) == .listening),
            abi.SO.REUSEADDR => @intFromBool(sock.reuse_addr),
            abi.SO.REUSEPORT => @intFromBool(sock.reuse_port),
            abi.SO.KEEPALIVE => @intFromBool(sock.keepalive),
            abi.SO.SNDBUF, abi.SO.RCVBUF => 64 * 1024,
            else => return err(.NOPROTOOPT),
        },
        abi.IPPROTO.IP => switch (name) {
            abi.IP.PKTINFO => @intFromBool(sock.pktinfo),
            abi.IP.HDRINCL => if (sock.raw) @intFromBool(sock.hdrincl) else return err(.NOPROTOOPT),
            else => return err(.NOPROTOOPT),
        },
        abi.IPPROTO.TCP => switch (name) {
            abi.TCP.NODELAY => @intFromBool(sock.nodelay),
            abi.TCP.QUICKACK => @intFromBool(ksocket.quickack(sock)),
            abi.TCP.KEEPIDLE => ksocket.keepTime(sock, .idle),
            abi.TCP.KEEPINTVL => ksocket.keepTime(sock, .interval),
            abi.TCP.KEEPCNT => ksocket.keepTime(sock, .count),
            else => return err(.NOPROTOOPT),
        },
        else => return err(.NOPROTOOPT),
    };
    if (!toUser(value_ptr, value)) return err(.FAULT);
    return if (toUser(len_ptr, @as(u32, 4))) 0 else err(.FAULT);
}

fn sysEventFd(initial: u64, flags: u64) u64 {
    if (flags & ~@as(u64, abi.EFD.SEMAPHORE | abi.EFD.NONBLOCK | abi.EFD.CLOEXEC) != 0) return err(.INVAL);
    const p = thread.current().process orelse return err(.BADF);
    const e = kepoll.createEventFd(@truncate(initial), flags & abi.EFD.SEMAPHORE != 0) catch return err(.NOMEM);
    const of = heap.allocator.create(OpenFile) catch {
        kepoll.destroyEventFd(e);
        return err(.NOMEM);
    };
    of.* = .{ .kind = .eventfd, .eventfd = e, .readable = true, .writable = true, .nonblock = flags & abi.EFD.NONBLOCK != 0 };
    return installFileFlags(p, of, 0, flags & abi.EFD.CLOEXEC != 0) orelse {
        open_file.destroy(of);
        return err(.MFILE);
    };
}

/// `read` of an eventfd: its 8-byte counter, taken. `EINVAL` for a
/// buffer shorter than 8 bytes.
fn eventFdRead(of: *OpenFile, ptr: u64, len: u64) u64 {
    if (len < 8) return err(.INVAL);
    return switch (kepoll.eventRead(of.eventfd, nonblocking(of))) {
        .value => |v| if (toUser(ptr, v)) 8 else err(.FAULT),
        .again => err(.AGAIN),
        .killed => err(.INTR),
    };
}

/// `write` to an eventfd: 8 bytes, added to its counter. `EINVAL` for a
/// shorter buffer or the value 2^64-1.
fn eventFdWrite(of: *OpenFile, ptr: u64, len: u64) u64 {
    if (len < 8) return err(.INVAL);
    const n = fromUser(u64, ptr) orelse return err(.FAULT);
    if (n == std.math.maxInt(u64)) return err(.INVAL);
    return switch (kepoll.eventWrite(of.eventfd, n, nonblocking(of))) {
        .value => 8,
        .again => err(.AGAIN),
        .killed => err(.INTR),
    };
}

/// `timerfd_create(clockid, flags)`: a timer that is not set
/// (`timerfd.zig`). `EINVAL` for another clock or flag, `EPERM` for an
/// alarm clock without `CAP_WAKE_ALARM`.
fn sysTimerfdCreate(clock_id: u64, flags: u64) u64 {
    if (flags & ~@as(u64, abi.TFD.NONBLOCK | abi.TFD.CLOEXEC) != 0) return err(.INVAL);
    const c = ktimerfd.Clock.of(clock_id) orelse return err(.INVAL);
    if (c.isAlarm() and !kcred.capable(&thread.current().cred, .wake_alarm)) return err(.PERM);
    const p = thread.current().process orelse return err(.BADF);
    const t = ktimerfd.create(c) catch return err(.NOMEM);
    const of = heap.allocator.create(OpenFile) catch {
        ktimerfd.destroy(t);
        return err(.NOMEM);
    };
    of.* = .{ .kind = .timerfd, .timerfd = t, .readable = true, .writable = true, .nonblock = flags & abi.TFD.NONBLOCK != 0 };
    return installFileFlags(p, of, 0, flags & abi.TFD.CLOEXEC != 0) orelse {
        open_file.destroy(of);
        return err(.MFILE);
    };
}

/// The timer of the timerfd `fd`: `EBADF`, or `EINVAL` for another kind
/// of descriptor. Held: `putFile` it.
fn timerfdOf(fd: u64) union(enum) { of: *OpenFile, fail: u64 } {
    const of = getFile(fd) orelse return .{ .fail = badFd(fd) };
    if (of.kind != .timerfd) {
        putFile(of);
        return .{ .fail = err(.INVAL) };
    }
    return .{ .of = of };
}

fn itimerSpecOf(s: ktimerfd.Setting) abi.ITimerSpec {
    return .{ .interval = timeSpec(s.interval), .value = timeSpec(s.value) };
}

/// `timerfd_settime(fd, flags, new, old)`: the timer set to `new`, and
/// what it was before at `old` (if not null; `EFAULT` there leaves the
/// new setting made). `EINVAL` for another flag or a time that is not
/// valid, before the descriptor is looked at, as on Linux.
fn sysTimerfdSettime(fd: u64, flags: u64, new_ptr: u64, old_ptr: u64) u64 {
    const nv = fromUser(abi.ITimerSpec, new_ptr) orelse return err(.FAULT);
    if (flags & ~@as(u64, abi.TFD.TIMER_ABSTIME | abi.TFD.TIMER_CANCEL_ON_SET) != 0) return err(.INVAL);
    const value = ktimerfd.nanosOf(nv.value.sec, nv.value.nsec) orelse return err(.INVAL);
    const interval = ktimerfd.nanosOf(nv.interval.sec, nv.interval.nsec) orelse return err(.INVAL);
    const of = switch (timerfdOf(fd)) {
        .of => |o| o,
        .fail => |e| return e,
    };
    defer putFile(of);
    const before = ktimerfd.set(of.timerfd, value, interval, flags & abi.TFD.TIMER_ABSTIME != 0);
    if (old_ptr != 0 and !toUser(old_ptr, itimerSpecOf(before))) return err(.FAULT);
    return 0;
}

/// `timerfd_gettime(fd, curr)`: the time to the next expiration and the
/// interval.
fn sysTimerfdGettime(fd: u64, ptr: u64) u64 {
    const of = switch (timerfdOf(fd)) {
        .of => |o| o,
        .fail => |e| return e,
    };
    defer putFile(of);
    return if (toUser(ptr, itimerSpecOf(ktimerfd.get(of.timerfd)))) 0 else err(.FAULT);
}

/// `timer_create(clock, sevp, timerid)`: a POSIX timer of the calling
/// process on `clock`, not set (`posix_timer.zig`); its ID at `timerid`.
/// No `sevp`: `SIGALRM` to the process, with the ID as its value.
/// `EINVAL` for a clock there is not, a CPU-time clock of another
/// process, a `sigevent` Linux would not take (a signal out of 1 to 64, a
/// thread not of the process, another kind); `EOPNOTSUPP` for a clock
/// without timers (the raw and coarse ones), `EPERM` for an alarm clock
/// without `CAP_WAKE_ALARM`; `EAGAIN` at `RLIMIT_SIGPENDING`; `EFAULT`.
/// In Linux's order.
fn sysTimerCreate(clock_arg: u64, sevp: u64, id_ptr: u64) u64 {
    const me = thread.current();
    const p = me.process orelse return err(.NOSYS);
    const clock_id: i32 = @bitCast(@as(u32, @truncate(clock_arg)));
    var event: kposix_timer.Event = .{ .notify = .process, .sigev_notify = kposix_timer.SIGEV_SIGNAL, .signo = signal.SIG.ALRM, .value_is_id = true };
    var given: ?abi.SigEvent = null;
    if (sevp != 0) given = fromUser(abi.SigEvent, sevp) orelse return err(.FAULT);
    const which = kposix_timer.clockOf(clock_id, p.pid, me.id) catch |e| return switch (e) {
        error.Invalid => err(.INVAL),
        error.NotSupported => err(.OPNOTSUPP),
    };
    if (given) |sev| {
        event = .{ .notify = .process, .sigev_notify = sev.notify, .signo = 0, .value = sev.value };
        switch (sev.notify) {
            kposix_timer.SIGEV_NONE => event.notify = .none,
            kposix_timer.SIGEV_SIGNAL, kposix_timer.SIGEV_THREAD, kposix_timer.SIGEV_SIGNAL | kposix_timer.SIGEV_THREAD_ID => {
                if (!kposix_timer.validSignal(sev.signo)) return err(.INVAL);
                if (sev.notify == kposix_timer.SIGEV_THREAD_ID) {
                    if (sev.tid <= 0) return err(.INVAL);
                    event.notify = .thread;
                    event.tid = @intCast(sev.tid);
                }
            },
            else => return err(.INVAL),
        }
        // (Kept with `SIGEV_NONE` too, as Linux shows it.)
        if (sev.signo > 0) event.signo = @intCast(sev.signo);
    }
    if (which.alarm and !kcred.capable(&me.cred, .wake_alarm)) return err(.PERM);
    const id = kposix_timer.create(p, clock_id, which.clock, event) catch |e| return switch (e) {
        error.Again => err(.AGAIN),
        error.Invalid => err(.INVAL),
    };
    if (!toUser(id_ptr, id)) {
        _ = kposix_timer.delete(p, id);
        return err(.FAULT);
    }
    return 0;
}

/// The ID of a POSIX timer, as the system calls take it (`timer_t`, an
/// `int` to the kernel).
fn timerIdOf(arg: u64) i32 {
    return @bitCast(@as(u32, @truncate(arg)));
}

fn posixSpecOf(s: kposix_timer.Setting) abi.ITimerSpec {
    return .{ .interval = timeSpec(s.interval), .value = timeSpec(s.value) };
}

/// `timer_settime(timerid, flags, new, old)`: the timer set to `new`
/// (with `TIMER_ABSTIME` at that time of its clock), and what it was at
/// `old` if that is not null (`EFAULT` there leaves the new setting
/// made). `EINVAL` for a timer there is not, a null `new` or a time that
/// is not valid; other flags are not looked at, as on Linux.
fn sysTimerSettime(id_arg: u64, flags: u64, new_ptr: u64, old_ptr: u64) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    if (new_ptr == 0) return err(.INVAL);
    const nv = fromUser(abi.ITimerSpec, new_ptr) orelse return err(.FAULT);
    const value = ktimerfd.nanosOf(nv.value.sec, nv.value.nsec) orelse return err(.INVAL);
    const interval = ktimerfd.nanosOf(nv.interval.sec, nv.interval.nsec) orelse return err(.INVAL);
    const before = kposix_timer.set(p, timerIdOf(id_arg), value, interval, flags & abi.SIGEV.TIMER_ABSTIME != 0) orelse return err(.INVAL);
    if (old_ptr != 0 and !toUser(old_ptr, posixSpecOf(before))) return err(.FAULT);
    return 0;
}

/// `timer_gettime(timerid, curr)`: the time to the timer's next
/// expiration (0: not set) and its interval.
fn sysTimerGettime(id_arg: u64, ptr: u64) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    const s = kposix_timer.get(p, timerIdOf(id_arg)) orelse return err(.INVAL);
    return if (toUser(ptr, posixSpecOf(s))) 0 else err(.FAULT);
}

/// `timer_getoverrun(timerid)`: the expirations the timer's last signal
/// came too late for.
fn sysTimerGetoverrun(id_arg: u64) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    const n = kposix_timer.getOverrun(p, timerIdOf(id_arg)) orelse return err(.INVAL);
    return @intCast(n);
}

/// `timer_delete(timerid)`: the timer stopped and gone, its signal with
/// it if still pending.
fn sysTimerDelete(id_arg: u64) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    return if (kposix_timer.delete(p, timerIdOf(id_arg))) 0 else err(.INVAL);
}

/// `read` of a timerfd: its expirations since the last read, 8 bytes.
/// `EINVAL` for a buffer shorter than that.
fn timerfdRead(of: *OpenFile, ptr: u64, len: u64) u64 {
    if (len < 8) return err(.INVAL);
    return switch (ktimerfd.read(of.timerfd, nonblocking(of))) {
        .value => |v| if (toUser(ptr, v)) 8 else err(.FAULT),
        .again => err(.AGAIN),
        .interrupted => err(.INTR),
    };
}

/// `epoll_create` and `epoll_create1`: a new, empty instance.
fn sysEpollCreate(flags: u64) u64 {
    if (flags & ~@as(u64, abi.EPOLL.CLOEXEC) != 0) return err(.INVAL);
    const p = thread.current().process orelse return err(.BADF);
    const ep = kepoll.createEpoll() catch return err(.NOMEM);
    const of = heap.allocator.create(OpenFile) catch {
        kepoll.destroyEpoll(ep);
        return err(.NOMEM);
    };
    of.* = .{ .kind = .epoll, .epoll = ep };
    return installFileFlags(p, of, 0, flags & abi.EPOLL.CLOEXEC != 0) orelse {
        open_file.destroy(of);
        return err(.MFILE);
    };
}

/// What `EPOLLEXCLUSIVE` may come with (Linux's `EPOLLEXCLUSIVE_OK_BITS`).
const EPOLL_EXCLUSIVE_OK: u32 = abi.EPOLL.IN | abi.EPOLL.OUT | abi.EPOLL.ERR | abi.EPOLL.HUP | abi.EPOLL.WAKEUP | abi.EPOLL.ET | abi.EPOLL.EXCLUSIVE;

/// `epoll_ctl`: watch `fd`, change how, or stop. In Linux's order: `EFAULT`
/// for the event, `EBADF`, `EPERM` for what cannot be waited on (files
/// and directories, which are always ready, as on Linux), `EINVAL` for an
/// instance that is not one or watching itself and for `EPOLLEXCLUSIVE`
/// where it may not be (with `EPOLL_CTL_MOD`, on a watch that has it, on
/// an epoll instance, with other events than `EPOLL_EXCLUSIVE_OK`),
/// `ELOOP` for instances that would watch each other round or too deep,
/// `EEXIST`, `ENOENT`, `ENOSPC`, `ENOMEM`.
fn sysEpollCtl(epfd: u64, op_code: u64, fd: u64, event_ptr: u64) u64 {
    var event: abi.EpollEvent = .{ .events = 0, .data = 0 };
    if (op_code != abi.EPOLL.CTL_DEL) event = fromUser(abi.EpollEvent, event_ptr) orelse return err(.FAULT);
    if (op_code != abi.EPOLL.CTL_DEL and lacks(fd, "poll")) return err(.PERM);
    const ep_file = getFile(epfd) orelse return badFd(epfd);
    defer putFile(ep_file);
    // The open file the descriptor is on now is what is watched.
    const watched = getFileRevoked(fd) orelse return err(.BADF);
    defer putFile(watched);
    switch (watched.kind) {
        .file, .directory => return err(.PERM),
        else => {},
    }
    if (ep_file.kind != .epoll) return err(.INVAL);
    const ep = ep_file.epoll;
    const target: ?*kepoll.Epoll = if (watched.kind == .epoll) watched.epoll else null;
    if (target == ep) return err(.INVAL); // itself, under any number
    const op: kepoll.Op = switch (op_code) {
        abi.EPOLL.CTL_ADD => .add,
        abi.EPOLL.CTL_DEL => .del,
        abi.EPOLL.CTL_MOD => .mod,
        else => return err(.INVAL),
    };
    if (op != .del and event.events & abi.EPOLL.EXCLUSIVE != 0) {
        if (op == .mod or target != null or event.events & ~EPOLL_EXCLUSIVE_OK != 0) return err(.INVAL);
    }
    const result = switch (op) {
        .add => kepoll.add(ep, @intCast(fd), open_file.id(watched), &watched.epoll_watches, sourceOf(watched), target, event.events, event.data),
        .mod => kepoll.modify(ep, @intCast(fd), event.events, event.data),
        .del => kepoll.delete(ep, @intCast(fd)),
    };
    result catch |e| return switch (e) {
        error.Exists => err(.EXIST),
        error.NotFound => err(.NOENT),
        error.TooMany => err(.NOSPC),
        error.OutOfMemory => err(.NOMEM),
        error.Invalid => err(.INVAL),
        error.Loop => err(.LOOP),
    };
    return 0;
}

/// `epoll_wait` and the `epoll_pwait` calls: the watched descriptors that
/// are ready, at most `max` of them, waiting up to `timeout_ms` (for ever
/// if negative) for one to be. With `sigmask`, those signals are blocked
/// instead while it waits. Interrupted by a signal: `EINTR`, never made
/// again. `EBADF`, `EINVAL`, `EFAULT`.
fn sysEpollWait(epfd: u64, events_ptr: u64, max: u64, timeout_ns: i64, sigmask_ptr: u64, sigsetsize: u64) u64 {
    const max_events: i32 = @truncate(@as(i64, @bitCast(max)));
    if (max_events <= 0 or max_events > 1 << 20) return err(.INVAL);
    if (!user_range.valid(events_ptr, @as(u64, @intCast(max_events)) * @sizeOf(abi.EpollEvent))) return err(.FAULT);
    const ep_file = getFile(epfd) orelse return badFd(epfd);
    defer putFile(ep_file);
    if (ep_file.kind != .epoll) return err(.INVAL);
    const t = thread.current();
    if (sigmask_ptr != 0) {
        if (sigsetsize != abi.SIGSET_SIZE) return err(.INVAL);
        const mask = fromUser(u64, sigmask_ptr) orelse return err(.FAULT);
        t.signal_saved_mask = t.signal_mask;
        t.signal_mask = mask & ~signal.UNBLOCKABLE;
    }
    defer if (sigmask_ptr != 0) {
        // With a handler about to run, its frame takes the saved mask
        // (`signal.zig`); otherwise it is put back here.
        if (!signal.pending(t)) {
            if (t.signal_saved_mask) |m| t.signal_mask = m;
            t.signal_saved_mask = null;
        }
    };
    const deadline: ?u64 = if (timeout_ns < 0) null else timer.userDeadline(@intCast(timeout_ns));
    const ep = ep_file.epoll;
    const want: usize = @intCast(@min(max_events, 64)); // looked at per round
    var taken_buf: [64]*kepoll.Watch = undefined;
    var n: u64 = 0;
    while (true) {
        // Only what is on the ready list: watches whose object changed
        // (or that are ready, level-triggered, from before).
        const taken = kepoll.takeReady(ep, taken_buf[0..@min(want, @as(usize, @intCast(max_events)) - n)]);
        for (taken, 0..) |w, k| {
            if (n == @as(u64, @intCast(max_events))) {
                for (taken[k..]) |rest| kepoll.putBack(rest);
                break;
            }
            const of = getFileRevoked(w.fd) orelse {
                kepoll.drop(w); // closed: the watch ends
                continue;
            };
            defer putFile(of);
            if (open_file.id(of) != w.file) {
                kepoll.drop(w); // another open file under the number now
                continue;
            }
            const a = kepoll.asked(w);
            // Not ready (any more), edge-triggered and nothing new since it
            // was reported, or one-shot and reported: until EPOLL_CTL_MOD.
            const seen = watchEvents(of, a) orelse {
                kepoll.done(w);
                continue;
            };
            const version = seen.version;
            const ev: abi.EpollEvent = .{ .events = seen.events, .data = a.data };
            if (!toUser(events_ptr + n * @sizeOf(abi.EpollEvent), ev)) {
                kepoll.putBack(w);
                for (taken[k + 1 ..]) |rest| kepoll.putBack(rest);
                return if (n != 0) n else err(.FAULT);
            }
            kepoll.reported(w, version);
            n += 1;
            // Level-triggered: back on the list, looked at next time, as on
            // Linux. Edge-triggered and one-shot: until the next change.
            if (a.events & (abi.EPOLL.ET | abi.EPOLL.ONESHOT) == 0) kepoll.putBack(w) else kepoll.done(w);
        }
        if (n != 0) return n;
        if (taken.len != 0) continue; // all looked at were not ready: there may be more
        switch (kepoll.waitReady(ep, deadline)) {
            .ready => {},
            .timed_out => return 0,
            .interrupted => return err(.INTR),
        }
    }
}

/// What a watch taken off the ready list is to report: the events of the
/// open file `of` it asks for (with hang-up and error), and the edge count
/// they are of; null if there is nothing (not ready, edge-triggered with
/// no new edge since it was reported, one-shot and reported).
fn watchEvents(of: *OpenFile, a: kepoll.Asked) ?struct { events: u32, version: u64 } {
    if (a.disabled) return null;
    const asked_events: i16 = @truncate(@as(i32, @bitCast(a.events & (abi.EPOLL.IN | abi.EPOLL.OUT | abi.EPOLL.PRI | abi.EPOLL.RDHUP | abi.POLL.RDNORM | abi.POLL.WRNORM))));
    // Read before the state: an edge after it is seen by the next look.
    const version = objectVersion(of, a.events);
    const ready = pollState(of, asked_events);
    if (ready == 0 or (a.events & abi.EPOLL.ET != 0 and version == a.seen)) return null;
    return .{ .events = @as(u32, @bitCast(@as(i32, ready))) & 0xFFFF, .version = version };
}

/// Whether a watch on an epoll instance's ready list is ready now, for
/// `poll` on the instance or a watch on it (`kepoll.anyReady`); `gone` for
/// one whose descriptor is closed or on another open file now.
fn watchLook(w: *kepoll.Watch) kepoll.Look {
    const of = getFileRevoked(w.fd) orelse return .gone;
    defer putFile(of);
    if (open_file.id(of) != w.file) return .gone;
    return if (watchEvents(of, kepoll.asked(w)) != null) .ready else .not_ready;
}

/// How many edges the object behind `of` has had (new data, room, a
/// hang-up), of those `events` asks for, for edge-triggered `epoll`; 0
/// for what never changes. Reading and writing have each their own count
/// where Linux wakes each apart, so that reading what is there is no new
/// edge for a reader, nor writing for a writer that has room.
fn objectVersion(of: *OpenFile, events: u32) u64 {
    const in = events & (abi.EPOLL.IN | abi.EPOLL.PRI | abi.EPOLL.RDHUP | abi.POLL.RDNORM) != 0;
    const out = events & (abi.EPOLL.OUT | abi.POLL.WRNORM) != 0;
    // Taken back: one more edge, the hang-up's.
    return @intFromBool(open_file.isRevoked(of)) +% switch (of.kind) {
        .pipe_read => kpipe.versions(of.pipe).in,
        .pipe_write => kpipe.versions(of.pipe).out,
        .pipe_both => pickVersion(kpipe.versions(of.pipe), in, out),
        .console => tty.changeCount(),
        .pty_master, .pty_slave => blk: {
            const v = kpty.versions(of.pty, of.kind == .pty_master);
            break :blk pickVersion(.{ .in = v.in, .out = v.out }, in, out);
        },
        .eventfd => pickVersion(kepoll.eventVersion(of.eventfd), in, out),
        .inotify => kinotify.state(of.inotify).version,
        .timerfd => ktimerfd.versionOf(of.timerfd),
        .socket => pickVersion(ksocket.versionOf(of.socket), in, out),
        .signalfd => if (thread.current().process) |p| p.signal_version.load(.monotonic) else 0,
        .epoll => kepoll.versionOf(of.epoll),
        .pidfd => @intFromBool(kpidfd.hasExited(of.pidfd)), // its one edge
        .input => kevdev.versionOf(of.input),
        .drm => kdrm.versionOf(of.drm),
        .pcidev => kpcidev.versionOf(of.pcidev),
        .sync_file => ksync_file.version.load(.monotonic),
        else => 0,
    };
}

/// The edges for reading, for writing, or both (asking neither: hang-up
/// and error only, which move both).
fn pickVersion(v: anytype, in: bool, out: bool) u64 {
    if (in == out) return v.in +% v.out;
    return if (in) v.in else v.out;
}

const NS_PER_SEC: u64 = 1_000_000_000;

/// Nanoseconds on `clock`, or null if there is no such clock.
fn clockNanos(clock: u64) ?u64 {
    return switch (clock) {
        abi.CLOCK.MONOTONIC, abi.CLOCK.MONOTONIC_RAW, abi.CLOCK.MONOTONIC_COARSE, abi.CLOCK.BOOTTIME => futex.monotonicNanos(),
        // `CLOCK_TAI`: the real-time clock and Linux's offset until one is
        // set (`adjtimex`), 0.
        abi.CLOCK.REALTIME, abi.CLOCK.REALTIME_COARSE, abi.CLOCK.TAI => kclock.wallNanos(),
        else => null,
    };
}

fn timeSpec(ns: u64) abi.TimeSpec {
    return .{ .sec = @intCast(ns / NS_PER_SEC), .nsec = @intCast(ns % NS_PER_SEC) };
}

/// The nanoseconds in the `timespec` at the user address `ptr`, or an
/// error value: `EFAULT`, or `EINVAL` if it is not a valid time.
fn userNanos(ptr: u64) union(enum) { ns: u64, fail: u64 } {
    const ts = fromUser(abi.TimeSpec, ptr) orelse return .{ .fail = err(.FAULT) };
    if (ts.sec < 0 or ts.nsec < 0 or ts.nsec >= NS_PER_SEC) return .{ .fail = err(.INVAL) };
    const sec: u64 = @intCast(ts.sec);
    if (sec > std.math.maxInt(u64) / NS_PER_SEC / 2) return .{ .ns = std.math.maxInt(u64) / 2 }; // as good as forever
    return .{ .ns = sec * NS_PER_SEC + @as(u64, @intCast(ts.nsec)) };
}

/// The CPU-time clock `clock` names, if it names one (`cputime.decode`).
fn cpuClockOf(clock: u64) ?cputime.CpuClock {
    return cputime.decode(@bitCast(@as(u32, @truncate(clock))));
}

/// What the CPU-time clock `c` tells, in nanoseconds; null if it names no
/// process or thread there is. A thread's clock is of a thread of the
/// caller's own process only, as on Linux; a process's of any.
fn cpuClockNanos(c: cputime.CpuClock) ?u64 {
    const me = thread.current();
    const p = me.process orelse return null;
    if (c.thread) {
        // Its own, the most read: without the tree lock.
        if ((c.pid == 0 or c.pid == me.id) and c.which == .sched) return proc.cpuNs(thread.runTime(me));
        return proc.cpuNs(proc.cpuClock(p, if (c.pid == 0) me.id else c.pid, c.which) orelse return null);
    }
    if (c.pid == 0 or c.pid == p.pid) return proc.cpuNs(proc.cpuClock(p, null, c.which).?);
    const other = proc.findRetained(c.pid) orelse return null;
    defer proc.release(other);
    return proc.cpuNs(proc.cpuClock(other, null, c.which).?);
}

/// `clock_gettime`: also the CPU-time clocks, of the caller, of another
/// process (`clock_getcpuclockid`) and of another of its threads
/// (`pthread_getcpuclockid`); `EINVAL` for one of a process or thread
/// there is not.
fn sysClockGetTime(clock: u64, ptr: u64) u64 {
    const ns = if (cpuClockOf(clock)) |c| cpuClockNanos(c) orelse return err(.INVAL) else clockNanos(clock) orelse return err(.INVAL);
    return if (toUser(ptr, timeSpec(ns))) 0 else err(.FAULT);
}

/// `clock_getres`: how fine a clock is, into the `timespec` at `ptr`
/// (null: only whether there is such a clock). 1 ns, as Linux says of its
/// high-resolution clocks and of the CPU-time clocks that tell the run
/// time itself; for the coarse ones, and the CPU-time clocks of user (and
/// system) time, which are sampled, the length of a timer tick, as Linux
/// says of them (they are read from the one source here too, finer than
/// that: what is said is what a program may count on).
fn sysClockGetRes(clock: u64, ptr: u64) u64 {
    var coarse = clock == abi.CLOCK.REALTIME_COARSE or clock == abi.CLOCK.MONOTONIC_COARSE;
    if (cpuClockOf(clock)) |c| {
        _ = cpuClockNanos(c) orelse return err(.INVAL);
        coarse = c.which != .sched;
    } else _ = clockNanos(clock) orelse return err(.INVAL);
    if (ptr == 0) return 0;
    const res: abi.TimeSpec = .{ .sec = 0, .nsec = if (coarse) @intCast(timer.NS_PER_TICK) else 1 };
    return if (toUser(ptr, res)) 0 else err(.FAULT);
}

/// `clock_nanosleep` on a CPU-time clock: until the process (or another
/// thread of the caller's) has had the time at `request` (or with
/// `absolute` until its clock reads that), by looking at every tick. The
/// caller's own thread clock: `EINVAL`, as Linux has it (it would never
/// move); a thread that ends meanwhile ends the sleep.
fn sleepOnCpuClock(c: cputime.CpuClock, absolute: bool, request: u64, remaining: u64) u64 {
    if (c.thread and (c.pid == 0 or c.pid == thread.current().id)) return err(.INVAL);
    const start = cpuClockNanos(c) orelse return err(.INVAL);
    const ns = switch (userNanos(request)) {
        .ns => |n| n,
        .fail => |e| return e,
    };
    const target = if (absolute) ns else start +| ns;
    while (true) {
        // A process that is gone has no more time to have: done.
        const now = cpuClockNanos(c) orelse return 0;
        if (now >= target) return 0;
        if (!timer.sleepTicksKillable(0)) {
            if (!absolute and remaining != 0 and !toUser(remaining, timeSpec(target -| now))) return err(.FAULT);
            return err(.INTR);
        }
    }
}

/// `time`: seconds of the real-time clock, also stored at `tloc` if that
/// is not null.
fn sysTime(tloc: u64) u64 {
    const seconds: i64 = @intCast(clockNanos(abi.CLOCK.REALTIME).? / NS_PER_SEC);
    if (tloc != 0 and !toUser(tloc, seconds)) return err(.FAULT);
    return @intCast(seconds);
}

/// `gettimeofday`: seconds and microseconds; the time zone is not filled in.
fn sysGetTimeOfDay(tv: u64) u64 {
    if (tv == 0) return 0;
    const ns = clockNanos(abi.CLOCK.REALTIME).?;
    const value = [2]i64{ @intCast(ns / NS_PER_SEC), @intCast(ns % NS_PER_SEC / 1000) };
    return if (toUser(tv, value)) 0 else err(.FAULT);
}

/// The time of an `itimerval` in nanoseconds, or `EINVAL` for a negative
/// one; a time too far off is clamped, as good as forever.
fn itimerNanosOf(tv: abi.TimeVal) union(enum) { ns: u64, fail: u64 } {
    if (tv.sec < 0 or tv.usec < 0 or tv.usec >= 1_000_000) return .{ .fail = err(.INVAL) }; // as Linux
    const sec: u64 = @intCast(tv.sec);
    if (sec > std.math.maxInt(u64) / NS_PER_SEC / 2) return .{ .ns = std.math.maxInt(u64) / 2 };
    return .{ .ns = sec * NS_PER_SEC + @as(u64, @intCast(tv.usec)) * 1000 };
}

/// Nanoseconds as the time of an `itimerval`, a part of a microsecond
/// counted as one (what is set is not told as nothing).
fn itimerTimeValOfNs(ns: u64) abi.TimeVal {
    const us = ns / 1000 + @intFromBool(ns % 1000 != 0);
    return .{ .sec = @intCast(us / 1_000_000), .usec = @intCast(us % 1_000_000) };
}

/// The CPU-time interval timer `which` names, null for `ITIMER_REAL`.
fn cpuTimerKind(which: u64) ?proc.CpuTimerKind {
    return switch (which) {
        abi.ITIMER.VIRTUAL => .virt,
        abi.ITIMER.PROF => .prof,
        else => null,
    };
}

fn cpuTimerValOf(state: proc.CpuTimerState) abi.ITimerVal {
    return .{ .interval = itimerTimeValOfNs(state.interval), .value = itimerTimeValOfNs(state.left) };
}

/// The state of an alarm as an `itimerval`.
fn itimerValOf(state: proc.AlarmState) abi.ITimerVal {
    return .{ .interval = itimerTimeValOfNs(state.interval), .value = itimerTimeValOfNs(state.left) };
}

/// `getitimer(which, curr_value)`: an interval timer of the calling
/// process as it stands: the real-time alarm, or one that counts its
/// user time (`ITIMER_VIRTUAL`) or its user and system time
/// (`ITIMER_PROF`). `EINVAL` for another `which`.
fn sysGetitimer(which: u64, ptr: u64) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    if (cpuTimerKind(which)) |kind| return if (toUser(ptr, cpuTimerValOf(proc.setCpuTimer(p, kind, null)))) 0 else err(.FAULT);
    if (which != abi.ITIMER.REAL) return err(.INVAL);
    return if (toUser(ptr, itimerValOf(proc.setAlarm(p, null)))) 0 else err(.FAULT);
}

/// `alarm(seconds)`: the real-time alarm of the calling process, one
/// shot, in place of what was set; sends `SIGALRM` when it goes off
/// (`seconds` 0 takes it away). Returns the seconds that were left,
/// rounded to the nearest, and 1 rather than 0 for an alarm still set
/// (Linux's `alarm_setitimer`).
fn sysAlarm(seconds: u64) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    const most = std.math.maxInt(u64) / 2 / NS_PER_SEC;
    const new: proc.AlarmState = .{ .left = @min(seconds, most) * NS_PER_SEC, .interval = 0 };
    const left = proc.setAlarm(p, new).left;
    const rounded = (left + NS_PER_SEC / 2) / NS_PER_SEC;
    return if (rounded == 0 and left != 0) 1 else rounded;
}

/// `setitimer(which, new_value, old_value)`: the real-time alarm of the
/// calling process set to `new_value` (a `SIGALRM` at `it_value`, and
/// one every `it_interval` after it), and the alarm it replaces at
/// `old_value`, if given, before anything is set. No time left cancels
/// the alarm, whatever the interval; no interval after the first makes
/// it one shot. `ITIMER_VIRTUAL` and `ITIMER_PROF` are the same, counting
/// the process's user time (`SIGVTALRM`) or its user and system time
/// (`SIGPROF`), to the nanosecond, looked at in each timer tick, as on
/// Linux. `EINVAL` for another `which`.
fn sysSetitimer(which: u64, new_ptr: u64, old_ptr: u64) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    const nv = fromUser(abi.ITimerVal, new_ptr) orelse return err(.FAULT);
    if (cpuTimerKind(which)) |kind| {
        const interval = switch (itimerNanosOf(nv.interval)) {
            .ns => |n| n,
            .fail => |e| return e,
        };
        const value = switch (itimerNanosOf(nv.value)) {
            .ns => |n| n,
            .fail => |e| return e,
        };
        if (old_ptr != 0 and !toUser(old_ptr, cpuTimerValOf(proc.setCpuTimer(p, kind, null)))) return err(.FAULT);
        _ = proc.setCpuTimer(p, kind, .{ .left = value, .interval = interval });
        return 0;
    }
    if (which != abi.ITIMER.REAL) return err(.INVAL);
    const interval = switch (itimerNanosOf(nv.interval)) {
        .ns => |n| n,
        .fail => |e| return e,
    };
    const value = switch (itimerNanosOf(nv.value)) {
        .ns => |n| n,
        .fail => |e| return e,
    };
    const before = proc.setAlarm(p, null);
    if (old_ptr != 0 and !toUser(old_ptr, itimerValOf(before))) return err(.FAULT);
    _ = proc.setAlarm(p, if (value == 0)
        .{ .left = 0, .interval = 0 }
    else
        .{ .left = value, .interval = if (interval == 0) 0 else interval });
    return 0;
}

/// Sleep until `deadline` (nanoseconds since boot), and the calling
/// thread's timer slack after it, as Linux's sleeps end
/// (`timer.userDeadline`). Returns 0, or `EINTR` if a signal or the
/// process's end comes first.
fn sleepUntil(deadline: u64) u64 {
    if (futex.monotonicNanos() >= deadline) return 0;
    return if (timer.sleepUntilKillable(deadline +| timer.slackNs())) 0 else err(.INTR);
}

/// `nanosleep` and `clock_nanosleep`: sleep for the time at `request`, or
/// with `absolute` until that time on `clock`. A signal ends it with
/// `EINTR`, and a relative sleep then writes what was left at `remaining`
/// (if not null), as Linux does.
fn sysSleep(clock: u64, absolute: bool, request: u64, remaining: u64) u64 {
    if (cpuClockOf(clock)) |c| return sleepOnCpuClock(c, absolute, request, remaining);
    const now = clockNanos(clock) orelse return err(.INVAL);
    const ns = switch (userNanos(request)) {
        .ns => |n| n,
        .fail => |e| return e,
    };
    const wait_ns = if (absolute) ns -| now else ns;
    const deadline = futex.monotonicNanos() +| wait_ns;
    const rc = sleepUntil(deadline);
    if (rc == err(.INTR) and !absolute and remaining != 0) {
        if (!toUser(remaining, timeSpec(deadline -| futex.monotonicNanos()))) return err(.FAULT);
    }
    return rc;
}

/// `futex`: wait on, wake, or move the waiters of the 32-bit word at
/// `addr` (`futex.zig`). `EINVAL` for an operation that does not exist
/// here, and for an empty bit set.
fn sysFutex(f: *const arch.Frame) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    const addr = f.rdi;
    const op = f.rsi;
    const value: u32 = @truncate(f.rdx);
    if (addr % 4 != 0) return err(.INVAL);
    if (!user_range.valid(addr, 4)) return err(.FAULT);
    const command = op & abi.FUTEX.CMD_MASK;
    // A futex without the private flag in shared memory is the memory
    // object's, so that processes that share it meet on it.
    const private = op & 128 != 0; // FUTEX_PRIVATE_FLAG
    const key = user_memory.futexKey(p, addr, private);
    switch (command) {
        abi.FUTEX.WAIT, abi.FUTEX.WAIT_BITSET => {
            const bitset: u32 = if (command == abi.FUTEX.WAIT) kfutex.ANY else @truncate(f.r9);
            if (bitset == 0) return err(.INVAL);
            var deadline: ?u64 = null;
            if (f.r10 != 0) {
                const ns = switch (userNanos(f.r10)) {
                    .ns => |n| n,
                    .fail => |e| return e,
                };
                // WAIT takes how long; WAIT_BITSET takes until when.
                const left = if (command == abi.FUTEX.WAIT) ns else blk: {
                    const clock: u64 = if (op & abi.FUTEX.CLOCK_REALTIME != 0) abi.CLOCK.REALTIME else abi.CLOCK.MONOTONIC;
                    break :blk ns -| clockNanos(clock).?;
                };
                if (left == 0) {
                    // No time to wait: only the comparison is left to do.
                    const now = fromUser(u32, addr) orelse return err(.FAULT);
                    return if (now != value) err(.AGAIN) else err(.TIMEDOUT);
                }
                deadline = timer.userDeadline(left);
            }
            kfutex.wait(key, addr, value, bitset, deadline) catch |e| return futexError(e);
            return 0;
        },
        abi.FUTEX.WAKE, abi.FUTEX.WAKE_BITSET => {
            const bitset: u32 = if (command == abi.FUTEX.WAKE) kfutex.ANY else @truncate(f.r9);
            if (bitset == 0) return err(.INVAL);
            return kfutex.wake(key, value, bitset);
        },
        abi.FUTEX.REQUEUE, abi.FUTEX.CMP_REQUEUE => {
            if (f.r8 % 4 != 0) return err(.INVAL);
            if (!user_range.valid(f.r8, 4)) return err(.FAULT);
            const expected: ?u32 = if (command == abi.FUTEX.CMP_REQUEUE) @as(u32, @truncate(f.r9)) else null;
            return kfutex.requeue(key, addr, value, @truncate(f.r10), user_memory.futexKey(p, f.r8, private), expected) catch |e| futexError(e);
        },
        else => return err(.NOSYS),
    }
}

fn futexError(e: kfutex.WaitError) u64 {
    return switch (e) {
        error.Again => err(.AGAIN),
        error.TimedOut => err(.TIMEDOUT),
        error.Fault => err(.FAULT),
        error.Interrupted => err(.INTR),
    };
}

/// `clone`: a new thread of the calling process, or without `CLONE_THREAD`
/// a new process (`newProcess`). A thread must share the address space
/// and the signal handlers (`EINVAL` otherwise). Returns the new thread's
/// or process's ID in the caller, 0 in the new one. `CLONE_PIDFD` puts
/// the pidfd's number where `CLONE_PARENT_SETTID` would put the ID, so
/// the two together are `EINVAL`, as is a pidfd for a thread (Linux 6.1).
fn sysClone(f: *const arch.Frame) u64 {
    const flags = f.rdi;
    if (thread.current().process == null) return err(.NOSYS);
    if (flags & proc.CLONE.PIDFD != 0 and flags & proc.CLONE.PARENT_SETTID != 0) return err(.INVAL);
    // The order of the last arguments is x86-64's: child_tid, then tls.
    const args: proc.CloneArgs = .{ .flags = flags & ~@as(u64, 0xFF), .stack = f.rsi, .parent_tid = f.rdx, .child_tid = f.r10, .tls = f.r8 };
    if (flags & proc.CLONE.THREAD == 0) return newProcess(f, args, @intCast(flags & 0xFF), f.rdx);
    if (flags & proc.CLONE.THREAD_FLAGS != proc.CLONE.THREAD_FLAGS) return err(.INVAL);
    if (flags & proc.CLONE.PIDFD != 0) return err(.INVAL);
    return newThread(f, args);
}

/// `clone` and `clone3` with `CLONE_THREAD`: a new thread of the calling
/// process (`proc.cloneThread`). With `CLONE_FS` it shares its creator's
/// root, working directory and creation mask, as every thread a C
/// library makes does; without, it starts with a copy of them that is
/// its own. `CLONE_NEWNS`: a mount table of its own too, as `unshare`
/// gives one (`EPERM` without `CAP_SYS_ADMIN`; `EINVAL` with `CLONE_FS`,
/// as on Linux).
fn newThread(f: *const arch.Frame, args: proc.CloneArgs) u64 {
    const C = proc.CLONE;
    if (args.flags & C.NEWNS != 0) {
        if (args.flags & C.FS != 0) return err(.INVAL);
        if (mayMount()) |e| return e;
    }
    while (true) {
        var with = args;
        if (args.flags & C.NEWNS != 0) with.view = kview.unshared(viewNow()) catch return err(.NOMEM);
        // (The new thread holds it for itself.)
        defer if (with.view) |v| kview.release(v);
        return proc.cloneThread(f, with) catch |e| switch (e) {
            error.OutOfMemory => err(.NOMEM),
            error.Fault => err(.FAULT),
            error.BadAddress => err(.PERM),
            error.ProcessEnding => err(.INTR),
            // Another thread changed the view meanwhile: made again from it.
            error.ViewChanged => continue,
        };
    }
}

/// `clone3`: `clone` with its arguments in a structure of `size` bytes,
/// which newer C libraries try first. The same rules: a new thread of the
/// calling process and nothing else. The stack is given by its lowest
/// address and its size. `EINVAL` for a size below the first version of
/// the structure or above a page, for nonzero fields this kernel does
/// not know (as Linux does for fields it does not know), for a signal on
/// exit, and for a stack with a size and no address or the reverse.
/// `CLONE_PIDFD`'s number goes to `pidfd`; `EINVAL` with
/// `CLONE_PARENT_SETTID` at the same address, and for a thread.
fn sysClone3(f: *const arch.Frame) u64 {
    const size = f.rsi;
    if (size < @sizeOf(abi.CloneArgs) or size > pmm.PAGE_SIZE) return err(.INVAL);
    const args = fromUser(abi.CloneArgs, f.rdi) orelse return err(.FAULT);
    var extra: u64 = @sizeOf(abi.CloneArgs);
    while (extra < size) : (extra += 1) {
        const byte = fromUser(u8, f.rdi + extra) orelse return err(.FAULT);
        if (byte != 0) return err(.INVAL); // set_tid, cgroup: not offered
    }
    if ((args.stack == 0) != (args.stack_size == 0)) return err(.INVAL);
    const top = std.math.add(u64, args.stack, args.stack_size) catch return err(.INVAL);
    if (thread.current().process == null) return err(.NOSYS);
    const both = proc.CLONE.PIDFD | proc.CLONE.PARENT_SETTID;
    if (args.flags & both == both and args.pidfd == args.parent_tid) return err(.INVAL);
    if (args.flags & proc.CLONE.THREAD == 0) {
        if (args.exit_signal > abi.NSIG) return err(.INVAL);
        return newProcess(f, .{ .flags = args.flags, .stack = top, .parent_tid = args.parent_tid, .child_tid = args.child_tid, .tls = args.tls }, @intCast(args.exit_signal), args.pidfd);
    }
    if (args.flags & proc.CLONE.THREAD_FLAGS != proc.CLONE.THREAD_FLAGS) return err(.INVAL);
    if (args.exit_signal != 0 or args.flags & proc.CLONE.PIDFD != 0) return err(.INVAL);
    return newThread(f, .{ .flags = args.flags, .stack = top, .parent_tid = args.parent_tid, .child_tid = args.child_tid, .tls = args.tls });
}

/// `clone` and `clone3` without `CLONE_THREAD`, `fork` and `vfork`: a new
/// process, a copy of this one (`proc.forkProcess`). `EINVAL` for what
/// only threads may ask (`CLONE_SIGHAND` without `CLONE_VM`, sharing the
/// descriptor table or the signal actions with another process),
/// `EAGAIN` past the descendant limit, `ENOMEM`. With `CLONE_PIDFD`, a
/// pidfd for the child in the caller (close-on-exec), its number written
/// at `pidfd_at` before the child runs: `EFAULT` and no child if it
/// cannot be, `EMFILE` with no descriptor free, `EINVAL` with
/// `CLONE_DETACHED`. The child's copy of the table does not have it.
fn newProcess(f: *const arch.Frame, args: proc.CloneArgs, exit_signal: u32, pidfd_at: u64) u64 {
    const C = proc.CLONE;
    const known = C.VM | C.FS | C.VFORK | C.SETTLS | C.PARENT_SETTID | C.CHILD_SETTID | C.CHILD_CLEARTID | C.SYSVSEM | C.DETACHED | C.PIDFD | C.NEWNS;
    if (args.flags & ~@as(u64, known) != 0) return err(.INVAL);
    // `CLONE_NEWNS`: a mount table of its own for the new process, as
    // `unshare` gives the caller (`EPERM` without `CAP_SYS_ADMIN`; not
    // with `CLONE_FS`, as on Linux).
    if (args.flags & C.NEWNS != 0) {
        if (args.flags & C.FS != 0) return err(.INVAL);
        if (mayMount()) |e| return e;
    }
    if (exit_signal > abi.NSIG) return err(.INVAL);
    if (args.flags & C.PIDFD != 0 and args.flags & C.DETACHED != 0) return err(.INVAL);
    var with = args;
    var fd: usize = 0;
    if (args.flags & C.NEWNS != 0) with.view = kview.unshared(viewNow()) catch return err(.NOMEM);
    // (The new process holds it for itself.)
    defer if (with.view) |v| kview.release(v);
    if (args.flags & C.PIDFD != 0) {
        const p = thread.current().process.?;
        const h = kpidfd.create() catch return err(.NOMEM);
        const of = heap.allocator.create(OpenFile) catch {
            kpidfd.put(h);
            return err(.NOMEM);
        };
        of.* = .{ .kind = .pidfd, .pidfd = h, .readable = true, .writable = true };
        fd = installFileFlags(p, of, 0, true) orelse {
            open_file.destroy(of);
            return err(.MFILE);
        };
        if (!toUser(pidfd_at, @as(i32, @intCast(fd)))) {
            dropInstalled(p, fd, of);
            return err(.FAULT);
        }
        with.pidfd = h;
        with.pidfd_file = of;
    }
    while (true) {
        return proc.forkProcess(f, with, exit_signal) catch |e| {
            if (e == error.ViewChanged) {
                // The caller's view changed since the table was copied
                // for the child (`pivot_root`): copied again from it.
                if (kview.unshared(viewNow())) |again| {
                    kview.release(with.view.?);
                    with.view = again;
                    continue;
                } else |_| {}
            }
            if (with.pidfd_file) |of| dropInstalled(thread.current().process.?, fd, of);
            return switch (e) {
                error.OutOfMemory, error.ViewChanged => err(.NOMEM),
                error.Fault => err(.FAULT),
                error.BadAddress => err(.PERM),
                error.TooManyProcesses => err(.AGAIN),
                error.Interrupted => err(.INTR),
            };
        };
    }
}

/// Take `of` out of descriptor `fd` again, where a call that put it there
/// failed after all, unless another thread closed it meanwhile.
fn dropInstalled(p: *proc.Process, fd: usize, of: *OpenFile) void {
    const mine = blk: {
        const held = p.files_lock.acquire();
        defer p.files_lock.release(held);
        if (fd >= p.files.len or p.files[fd] != of) break :blk false;
        p.files[fd] = null;
        break :blk true;
    };
    if (mine) putFile(of);
}

/// `pidfd_open(pid, flags)`: a descriptor that refers to the process
/// `pid` (`pidfd.zig`), close-on-exec always, open for reading and
/// writing, nonblocking with `PIDFD_NONBLOCK`. As Linux 6.1: `EINVAL`
/// for other flags, a `pid` of 0 or below, or a thread that is not a
/// process's first; `ESRCH` for no such process, or one collected
/// already (a zombie is still there); `EMFILE`, `ENOMEM`.
fn sysPidfdOpen(pid_arg: u64, flags_arg: u64) u64 {
    const flags: u32 = @truncate(flags_arg);
    if (flags & ~@as(u32, abi.PIDFD_NONBLOCK) != 0) return err(.INVAL);
    const pid: i32 = @bitCast(@as(u32, @truncate(pid_arg)));
    if (pid <= 0) return err(.INVAL);
    const p = thread.current().process orelse return err(.NOSYS);
    const h = kpidfd.open(@intCast(pid)) catch |e| return switch (e) {
        error.NoSuchProcess => err(.SRCH),
        error.NotWholeProcess => err(.INVAL),
        error.OutOfMemory => err(.NOMEM),
    };
    const of = heap.allocator.create(OpenFile) catch {
        kpidfd.put(h);
        return err(.NOMEM);
    };
    of.* = .{ .kind = .pidfd, .pidfd = h, .readable = true, .writable = true, .nonblock = flags & abi.PIDFD_NONBLOCK != 0 };
    return installFileFlags(p, of, 0, true) orelse {
        open_file.destroy(of);
        return err(.MFILE);
    };
}

/// `pidfd_send_signal(pidfd, sig, info, flags)`: `kill` of the process
/// the pidfd refers to, and of no other (`pidfd.send`). Without `info`,
/// `kill`'s `siginfo` (`SI_USER`, the caller); with it, that one, as
/// `rt_sigqueueinfo` takes it: `EINVAL` if its `si_signo` is not `sig`,
/// `EPERM` for an `si_code` that claims the kernel or `tgkill` sent it
/// unless the calling thread is the process's first itself. In Linux
/// 6.1's order: `EINVAL` for any flag, `EBADF` for a descriptor that is
/// not open or no pidfd, `EFAULT`, then `ESRCH` once the process was
/// collected, `EINVAL` for a signal out of range, `EPERM` by `kill`'s
/// rule, `EAGAIN` with the real-time queue full.
fn sysPidfdSendSignal(fd: u64, sig_arg: u64, info_ptr: u64, flags: u64) u64 {
    if (@as(u32, @truncate(flags)) != 0) return err(.INVAL);
    const of = getFile(fd) orelse return badFd(fd);
    defer putFile(of);
    if (of.kind != .pidfd) return err(.BADF);
    const sig: i32 = @bitCast(@as(u32, @truncate(sig_arg)));
    var info: ?signal.SigInfo = null;
    if (info_ptr != 0) {
        const given = fromUser(signal.SigInfo, info_ptr) orelse return err(.FAULT);
        if (given.signo != sig) return err(.INVAL);
        const own = thread.current().id == kpidfd.pidOf(of.pidfd);
        if (!own and (given.code >= 0 or given.code == signal.SI.TKILL)) return err(.PERM);
        info = given;
    }
    return switch (kpidfd.send(of.pidfd, sig, info)) {
        .sent => 0,
        .no_such => err(.SRCH),
        .invalid => err(.INVAL),
        .not_permitted => err(.PERM),
        .full => err(.AGAIN),
    };
}

/// `wait4`: collect a child that has ended (`proc.waitChild`), writing its
/// status at `status_ptr` and nothing (zeroes) at `rusage_ptr`. `WNOHANG`
/// returns 0 if none has ended yet; `WUNTRACED` and `WCONTINUED` report a
/// child that stopped or went on as well. `ECHILD` if no child
/// matches, `EINTR`, `EINVAL`, `EFAULT`.
fn sysWait4(pid_arg: u64, status_ptr: u64, options: u64, rusage_ptr: u64) u64 {
    // (`__WALL` asks for children of every kind: there is one kind here.)
    if (options & ~@as(u64, abi.WNOHANG | abi.WUNTRACED | abi.WCONTINUED | abi.WALL) != 0) return err(.INVAL);
    if (thread.current().process == null) return err(.CHILD);
    const pid: i64 = @as(i32, @truncate(@as(i64, @bitCast(pid_arg))));
    return switch (proc.waitChild(pid, .{
        .nohang = options & abi.WNOHANG != 0,
        .stopped = options & abi.WUNTRACED != 0,
        .continued = options & abi.WCONTINUED != 0,
    })) {
        .exited => |x| blk: {
            if (status_ptr != 0 and !toUser(status_ptr, @as(i32, @bitCast(x.status)))) break :blk err(.FAULT);
            if (rusage_ptr != 0 and !toUser(rusage_ptr, rusageOf(x.cpu, 0, x.max_pages))) break :blk err(.FAULT);
            break :blk x.pid;
        },
        .none_yet => 0,
        .no_child => err(.CHILD),
        .interrupted => err(.INTR),
    };
}

/// `struct rusage` for `times`, user and system time in cycles, `slices`
/// time slices and at most `pages` pages of memory.
fn rusageOf(times: cputime.Split, slices: u64, pages: u64) abi.RUsage {
    return .{
        .utime = timeValOfNs(proc.cpuNs(times.user)),
        .stime = timeValOfNs(proc.cpuNs(times.sys)),
        .maxrss = @intCast(pages * 4), // in KiB
        .nvcsw = @intCast(slices),
    };
}

/// `waitid`: `wait4`, with what happened told in a `siginfo` (`SIGCHLD`,
/// `si_code` `CLD_EXITED`, `KILLED`, `STOPPED` or `CONTINUED`, the child's
/// ID and status). `P_ALL`, `P_PID`, `P_PGID` (0: the caller's group),
/// `P_PIDFD` (the child a pidfd refers to: `EBADF` for a descriptor that
/// is none, `ECHILD` once it was collected or if it is no child of the
/// caller; with `PIDFD_NONBLOCK` as if `WNOHANG` were given, and
/// `EAGAIN` where that would find nothing ready, as on Linux);
/// `WEXITED`, `WSTOPPED`, `WCONTINUED` (at least one), `WNOHANG` (then
/// `si_pid` 0 if nothing is ready), `WNOWAIT` (the child can be waited
/// for again). `EINVAL` for other flags.
fn sysWaitid(idtype: u64, id: u64, info_ptr: u64, options: u64, rusage_ptr: u64) u64 {
    const known = abi.WNOHANG | abi.WSTOPPED | abi.WEXITED | abi.WCONTINUED | abi.WNOWAIT | abi.WALL;
    if (options & ~@as(u64, known) != 0) return err(.INVAL);
    if (options & (abi.WEXITED | abi.WSTOPPED | abi.WCONTINUED) == 0) return err(.INVAL);
    if (thread.current().process == null) return err(.CHILD);
    var nohang = options & abi.WNOHANG != 0;
    const pid: i64 = switch (idtype) {
        abi.P.ALL => -1,
        abi.P.PID => if (id == 0 or id > std.math.maxInt(i32)) return err(.INVAL) else @intCast(id),
        abi.P.PGID => if (id == 0) 0 else if (id > std.math.maxInt(i32)) return err(.INVAL) else -@as(i64, @intCast(id)),
        abi.P.PIDFD => blk: {
            const fd: i32 = @bitCast(@as(u32, @truncate(id)));
            if (fd < 0) return err(.INVAL);
            const of = getFile(@intCast(fd)) orelse return badFd(@intCast(fd));
            defer putFile(of);
            if (of.kind != .pidfd) return err(.BADF);
            if (nonblocking(of)) nohang = true;
            // (0: one `clone` has not given its process yet, no child.)
            const target = kpidfd.pidOf(of.pidfd);
            if (target == 0) return err(.CHILD);
            break :blk @intCast(target);
        },
        else => return err(.INVAL),
    };
    const result = proc.waitChild(pid, .{
        .nohang = nohang,
        .exited = options & abi.WEXITED != 0,
        .stopped = options & abi.WSTOPPED != 0,
        .continued = options & abi.WCONTINUED != 0,
        .nowait = options & abi.WNOWAIT != 0,
    });
    var info = std.mem.zeroes([128]u8);
    switch (result) {
        .exited => |x| {
            const code: i32, const status: i32 = switch (x.how) {
                .exited => .{ abi.CLD.EXITED, @intCast((x.status >> 8) & 0xFF) },
                .killed => .{ abi.CLD.KILLED, @intCast(x.status & 0x7F) },
                .stopped => .{ abi.CLD.STOPPED, @intCast((x.status >> 8) & 0xFF) },
                .continued => .{ abi.CLD.CONTINUED, 18 }, // SIGCONT
            };
            std.mem.writeInt(i32, info[0..4], 17, .little); // SIGCHLD
            std.mem.writeInt(i32, info[8..12], code, .little);
            std.mem.writeInt(i32, info[16..20], @intCast(x.pid), .little);
            std.mem.writeInt(i32, info[24..28], status, .little);
            if (rusage_ptr != 0 and !toUser(rusage_ptr, rusageOf(x.cpu, 0, x.max_pages))) return err(.FAULT);
        },
        // All zero: si_pid 0 says nothing was ready. A nonblocking pidfd
        // asked without `WNOHANG`: `EAGAIN`.
        .none_yet => if (options & abi.WNOHANG == 0) return err(.AGAIN),
        .no_child => return err(.CHILD),
        .interrupted => return err(.INTR),
    }
    if (info_ptr != 0) uaccess.copyToUser(info_ptr, &info) catch return err(.FAULT);
    return 0;
}

/// `getrusage`: user and system time and the most memory used, of the
/// calling process (`RUSAGE_SELF`), of the calling thread
/// (`RUSAGE_THREAD`: its time and slices, the process's memory) or of
/// its children that were waited for (`RUSAGE_CHILDREN`). `EINVAL` for
/// another `who`.
fn sysGetrusage(who: u64, ptr: u64) u64 {
    const me = thread.current();
    const p = me.process orelse return err(.NOSYS);
    const w: i64 = @bitCast(who);
    var u = switch (w) {
        abi.RUSAGE.SELF, abi.RUSAGE.THREAD => proc.usage(p, false),
        abi.RUSAGE.CHILDREN => proc.usage(p, true),
        else => return err(.INVAL),
    };
    if (w == abi.RUSAGE.THREAD) {
        u.cpu = proc.threadCpuTimes(p, me.id).?;
        u.slices = @atomicLoad(u64, &me.slices, .monotonic);
    }
    return if (toUser(ptr, rusageOf(u.cpu, u.slices, u.max_pages))) 0 else err(.FAULT);
}

/// Nanoseconds as a `timeval`, rounded down.
fn timeValOfNs(ns: u64) abi.TimeVal {
    return .{ .sec = @intCast(ns / NS_PER_SEC), .usec = @intCast(ns % NS_PER_SEC / 1000) };
}

/// `times`: the user and system time of the calling process and of its
/// children that were waited for, in clock ticks (`USER_HZ`, 100 a
/// second), at `ptr` if it is not null; returns the clock ticks since
/// boot.
fn sysTimes(ptr: u64) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    if (ptr != 0) {
        const own = proc.usage(p, false).cpu;
        const children = proc.usage(p, true).cpu;
        const ticks = struct {
            fn f(cycles: u64) i64 {
                return @intCast(cputime.nsToClockTicks(proc.cpuNs(cycles)));
            }
        }.f;
        const tms = [4]i64{ ticks(own.user), ticks(own.sys), ticks(children.user), ticks(children.sys) };
        if (!toUser(ptr, tms)) return err(.FAULT);
    }
    return cputime.nsToClockTicks(futex.monotonicNanos());
}

/// `getpriority` and `setpriority` for a process (`PRIO_PROCESS`; `who`
/// 0 is the caller): its nice value, which is kept and reported (as
/// `20 - nice`, the system call's form) but does not change how the
/// scheduler treats it. Set as Linux allows (`proc.setNice`): `EPERM`
/// for another user's process, `EACCES` for a lower value than
/// `RLIMIT_NICE` allows, both without `CAP_SYS_NICE`. `ESRCH` for no such
/// process; `EINVAL` for process groups and users, which are not offered.
fn sysGetpriority(which: u64, who: u64) u64 {
    if (which != abi.PRIO.PROCESS) return err(.INVAL);
    const nice = proc.getNice(who) orelse return err(.SRCH);
    return @intCast(20 - @as(i64, nice));
}

fn sysSetpriority(which: u64, who: u64, prio: u64) u64 {
    if (which != abi.PRIO.PROCESS) return err(.INVAL);
    return switch (proc.setNice(who, @as(i32, @truncate(@as(i64, @bitCast(prio)))))) {
        .ok => 0,
        .no_such => err(.SRCH),
        .not_owner => err(.PERM),
        .not_allowed => err(.ACCES),
    };
}

/// The thread a scheduling call is about: `tid` 0 is the caller, anything
/// else must be a thread of the calling process (`ESRCH`; Linux also
/// reaches other processes' threads: a task in `docs/todo.md`. The one
/// done is `sched_getaffinity`, which reads another process's task too,
/// as `taskset -p` of another shell needs).
fn schedTarget(tid: u64) ?u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    if (tid != 0 and !proc.hasThread(p, tid)) return err(.SRCH);
    return null;
}

/// The CPUs that are up, as an affinity mask.
fn cpusUp() u64 {
    const n = percpu.count();
    return if (n >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(n)) - 1;
}

/// `sched_setaffinity`: which CPUs a thread may run on, kept and obeyed
/// (`thread.setAffinity`): it waits in the queue of one of them and is
/// taken over only by them. The mask's first 64 CPUs are looked at; a
/// mask with all CPUs that are up is "anywhere". `EINVAL` for a mask with
/// none of them, `EFAULT`, `ESRCH`.
fn sysSchedSetAffinity(tid: u64, size: u64, ptr: u64) u64 {
    if (schedTarget(tid)) |e| return e;
    var mask: u64 = 0;
    const take = @min(size, @sizeOf(u64));
    uaccess.copyFromUser(std.mem.asBytes(&mask)[0..take], ptr) catch return err(.FAULT);
    const up = cpusUp();
    if (mask & up == 0) return err(.INVAL);
    const keep: u64 = if (mask & up == up) thread.ALL_CPUS else mask & up;
    return if (proc.threadAffinity(thread.current().process.?, tid, keep) != null) 0 else err(.SRCH);
}

/// `sched_getscheduler`, `sched_getparam`, `sched_setscheduler`,
/// `sched_setparam`: every thread has the policy `SCHED_OTHER` and the
/// priority 0, and may be given just that. `EINVAL` for another policy or
/// priority, `ESRCH`, `EFAULT`. A real-time policy (`SCHED_FIFO`,
/// `SCHED_RR`, priority 1 to 99) is asked as Linux asks it first: `EPERM`
/// without `CAP_SYS_NICE` beyond `RLIMIT_RTPRIO` (`cred.mayRealtime`);
/// there is no real-time scheduler to give it to otherwise (`EINVAL`).
fn sysSchedPolicy(comptime call: enum { get_policy, get_param, set_policy, set_param }, f: *const arch.Frame) u64 {
    if (schedTarget(f.rdi)) |e| return e;
    switch (call) {
        .get_policy => return abi.SCHED.OTHER,
        .get_param => return if (toUser(f.rsi, @as(i32, 0))) 0 else err(.FAULT),
        .set_policy, .set_param => {
            const param_ptr = if (call == .set_policy) f.rdx else f.rsi;
            const priority = fromUser(i32, param_ptr) orelse return err(.FAULT);
            if (call == .set_policy and (f.rsi == abi.SCHED.FIFO or f.rsi == abi.SCHED.RR)) {
                if (priority < 1 or priority > 99) return err(.INVAL);
                const p = thread.current().process.?;
                const limit = @atomicLoad(u64, &p.other_limits[abi.RLIMIT.RTPRIO].cur, .monotonic);
                if (!kcred.mayRealtime(&thread.current().cred, limit, false, 0, @intCast(priority))) return err(.PERM);
                return err(.INVAL);
            }
            if (call == .set_policy and f.rsi != abi.SCHED.OTHER) return err(.INVAL);
            return if (priority == 0) 0 else err(.INVAL);
        },
    }
}

/// `sched_get_priority_max` and `_min`: 0 for the one policy there is;
/// the real-time policies, which Linux knows and this kernel does not,
/// are `EINVAL` like any unknown one.
fn sysSchedPriorityRange(policy: u64) u64 {
    return if (policy == abi.SCHED.OTHER) 0 else err(.INVAL);
}

/// `getsid`: the session of a process (0: the caller's), as `setsid` and
/// `fork` left it. `ESRCH` for a process there is not.
fn sysGetsid(pid: u64) u64 {
    if (thread.current().process == null) return err(.NOSYS);
    return proc.groupOf(pid, .session) orelse err(.SRCH);
}

/// `setpgid`, `getpgid`, `getpgrp`, `setsid` (`proc.setGroup` and the
/// rest say how).
fn sysSetpgid(pid: u64, pgid: u64) u64 {
    if (@as(i64, @bitCast(pgid)) < 0) return err(.INVAL);
    proc.setGroup(pid, pgid) catch |e| return switch (e) {
        error.NoSuchProcess => err(.SRCH),
        error.NotPermitted => err(.PERM),
        error.Invalid => err(.INVAL),
    };
    return 0;
}

/// `sched_getaffinity`: the CPUs the thread `tid` of `p` may run on, of
/// those that are up. Runtimes count the bits to learn how many CPUs they
/// may use. Returns the bytes written (8); `EINVAL` if the buffer is
/// smaller.
fn sysSchedGetAffinity(p: *proc.Process, tid: u64, size: u64, ptr: u64) u64 {
    if (size < 8) return err(.INVAL);
    const kept = proc.threadAffinity(p, tid, null) orelse return err(.SRCH);
    return if (toUser(ptr, kept & cpusUp())) 8 else err(.FAULT);
}

/// `getrandom`: fill the user buffer with random bytes. Never blocks: the
/// generator is seeded at boot.
fn sysGetRandom(ptr: u64, count: u64) u64 {
    const len = @min(count, abi.MAX_RW_COUNT);
    if (!user_range.valid(ptr, len)) return err(.FAULT);
    var chunk: [CHUNK]u8 = undefined;
    var done: u64 = 0;
    while (done < len) {
        const part = chunk[0..@intCast(@min(CHUNK, len - done))];
        random.bytes(part);
        uaccess.copyToUser(ptr + done, part) catch return if (done == 0) err(.FAULT) else done;
        done += part.len;
    }
    return done;
}

/// A read of `/dev/zero`: `count` zero bytes (at most `MAX_RW_COUNT`), or
/// as many as went in before a fault; `EFAULT` if none did.
fn zeroRead(ptr: u64, count: u64) u64 {
    const len = @min(count, abi.MAX_RW_COUNT);
    if (!user_range.valid(ptr, len)) return err(.FAULT);
    const zeros: [CHUNK]u8 = @splat(0);
    var done: u64 = 0;
    while (done < len) {
        const part = zeros[0..@intCast(@min(CHUNK, len - done))];
        uaccess.copyToUser(ptr + done, part) catch return if (done == 0) err(.FAULT) else done;
        done += part.len;
    }
    return done;
}

/// `uname`: programs written for Linux ask, and some refuse a kernel that
/// does not say Linux or that claims a version older than they need. The
/// host and domain names are the machine's (`uts.zig`).
fn sysUname(ptr: u64) u64 {
    var u: abi.UtsName = .{};
    const fields = .{ .{ &u.sysname, "Linux" }, .{ &u.release, "6.1.0-myos" }, .{ &u.version, "MyOS" }, .{ &u.machine, "x86_64" } };
    inline for (fields) |field| @memcpy(field[0][0..field[1].len], field[1]);
    _ = uts.get(.host, u.nodename[0..uts.MAX]);
    _ = uts.get(.domain, u.domainname[0..uts.MAX]);
    return if (toUser(ptr, u)) 0 else err(.FAULT);
}

/// `prlimit64`, `getrlimit` and `setrlimit`: the caller's limits
/// (`proc.Limits`). The memory limit is `RLIMIT_DATA` (in bytes, whole
/// pages), the descriptor limit `RLIMIT_NOFILE`, the descendant limit
/// `RLIMIT_NPROC`, and `RLIMIT_MEMLOCK`, `RLIMIT_NICE` and
/// `RLIMIT_RTPRIO` are asked by `mlock`, `setpriority` and
/// `sched_setscheduler`; `RLIMIT_CPU` sends `SIGXCPU` and `SIGKILL` as on
/// Linux (`proc.cpuTimersDue`); the others are kept and reported as they
/// are set, and not enforced. A limit may be set up to its ceiling, and the
/// ceiling lowered, and raised only with `CAP_SYS_RESOURCE` (`EPERM`;
/// `cred.mayRaiseLimit`), as on Linux; the descriptors' never past
/// `MAX_FILES`. `EINVAL` for an unknown resource, or a value above its
/// ceiling; `ESRCH` for another process; `EFAULT`.
fn sysPrlimit(pid: u64, resource_arg: u64, new: u64, old: u64) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    if (pid != 0 and pid != p.pid) return err(.SRCH);
    if (resource_arg >= abi.RLIMIT.COUNT) return err(.INVAL);
    const resource: u32 = @intCast(resource_arg);
    const enforced = p.limits.get(resource);
    const now = enforced orelse p.other_limits[resource];
    if (new != 0) {
        const want = fromUser(abi.RLimit, new) orelse return err(.FAULT);
        if (want.cur > want.max) return err(.INVAL);
        // The descriptor table holds no more than `MAX_FILES` (Linux's
        // `nr_open`, for anyone).
        if (resource == abi.RLIMIT.NOFILE and want.max > proc.MAX_FILES) return err(.PERM);
        if (!kcred.mayRaiseLimit(&thread.current().cred, now.max, want.max)) return err(.PERM);
        if (enforced != null) p.limits.set(resource, want) else p.other_limits[resource] = want;
        // Looked at in each tick from now on (`proc.cpuTimersDue`).
        if (resource == abi.RLIMIT.CPU) proc.cpuLimitChanged(p);
    }
    if (old != 0 and !toUser(old, now)) return err(.FAULT);
    return 0;
}

/// `kill`: send `sig` to the process `pid`; to a process group for 0 (the
/// caller's) or a negative `pid`; to every process but init and the
/// caller for -1 (`ESRCH` if there is none). Only to a process the
/// calling thread may signal
/// (`proc.maySignalLocked`: Linux's rule of users, `SIGCONT` within the
/// session): `EPERM` for one it may not, and for a group of which it may
/// signal none; for -1 those are left out. Signal 0 only checks that it
/// exists and may be signalled. `EINVAL` for a number above 64, `ESRCH`,
/// `EAGAIN` when a real-time signal cannot be queued.
fn sysKill(pid_arg: u64, sig: u64) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    if (sig > abi.NSIG) return err(.INVAL);
    const pid: i64 = @as(i32, @truncate(@as(i64, @bitCast(pid_arg))));
    if (pid == -1) {
        // Everyone but init and the caller, as Linux's
        // `kill_something_info`: `ESRCH` if there was nobody to try, else 0
        // (one that may not be signalled is left out, not an error).
        return if (proc.signalAll(@intCast(sig), p) == 0) err(.SRCH) else 0;
    }
    // A process group: the caller's for 0.
    if (pid <= 0) {
        const g: u64 = if (pid == 0) proc.groupOf(0, .group).? else @intCast(-pid);
        const r = proc.killGroup(g, @intCast(sig));
        return if (r.sent != 0) 0 else if (r.refused != 0) err(.PERM) else err(.SRCH);
    }
    return switch (proc.signalPid(@intCast(pid), @intCast(sig))) {
        .sent, .zombie => 0,
        .no_such => err(.SRCH),
        .full => err(.AGAIN),
        .not_permitted => err(.PERM),
    };
}

/// `tgkill` and `tkill`: send `sig` to the thread `tid` of the process
/// `tgid`, which must be the caller's own (Linux reaches any: a task in
/// `docs/todo.md`), if the calling thread may signal that one (its
/// users, `proc.maySignalLocked`; `EPERM`). `ESRCH` for a thread that is
/// not one of it; `EAGAIN` when a real-time signal cannot be queued.
fn sysTgkill(tgid: u64, tid: u64, sig: u64) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    if (sig > abi.NSIG) return err(.INVAL);
    if (tgid != p.pid) return err(.SRCH);
    if (sig == 0 and !proc.hasThread(p, tid)) return err(.SRCH);
    const s: u32 = @intCast(sig);
    return switch (proc.signalThreadInfo(p, tid, s, signal.fromCaller(s, signal.SI.TKILL))) {
        .sent => 0,
        .no_such, .zombie => err(.SRCH),
        .full => err(.AGAIN),
        .not_permitted => err(.PERM),
    };
}

/// `rt_sigpending`: the signals waiting for the calling thread that it
/// blocks.
fn sysSigPending(set: u64, size: u64) u64 {
    if (size != abi.SIGSET_SIZE) return err(.INVAL);
    const t = thread.current();
    const bits = signal.pendingSet(t) & t.signal_mask;
    return if (toUser(set, bits)) 0 else err(.FAULT);
}

/// `rt_sigsuspend` (and `pause`, with no `mask`): wait, with `mask`
/// blocked instead of the thread's own, until a signal is handled; the
/// own mask is back when the handler returns. Always `EINTR`.
fn sysSigSuspend(mask_ptr: u64, size: u64) u64 {
    if (size != abi.SIGSET_SIZE) return err(.INVAL);
    const t = thread.current();
    if (mask_ptr != 0) {
        const mask = fromUser(u64, mask_ptr) orelse return err(.FAULT);
        t.signal_saved_mask = t.signal_mask;
        t.signal_mask = mask & ~signal.UNBLOCKABLE;
    }
    while (!thread.interrupted()) _ = timer.sleepTicksKillable(timer.HZ);
    return err(.INTR);
}

/// `membarrier`: have every CPU that runs a thread of this process pass a
/// memory barrier before the call returns, so that such a thread has seen
/// what the caller wrote before it. Runtimes with a garbage collector use
/// it instead of making every thread pay for a barrier of its own (.NET's
/// collector on every collection). Only the CPUs that have the process's
/// address space loaded and are not idle are interrupted, as on Linux: a
/// CPU that loads it later passes a barrier on the way (CR3 is
/// serializing). `EINVAL` for a command that is not offered.
fn sysMembarrier(command: u64, flags: u64) u64 {
    if (flags != 0) return err(.INVAL);
    return switch (command) {
        abi.MEMBARRIER.QUERY => abi.MEMBARRIER.PRIVATE_EXPEDITED | abi.MEMBARRIER.REGISTER_PRIVATE_EXPEDITED,
        abi.MEMBARRIER.REGISTER_PRIVATE_EXPEDITED => 0,
        abi.MEMBARRIER.PRIVATE_EXPEDITED => blk: {
            const p = thread.current().process orelse break :blk err(.NOSYS);
            ipi.broadcastTo(.barrier, p.root);
            break :blk 0;
        },
        else => err(.INVAL),
    };
}

/// `sysinfo`: how much memory the machine has and how much is free, and
/// how long it has been up. Runtimes size their heaps by it.
fn sysSysinfo(ptr: u64) u64 {
    const info: abi.SysInfo = .{
        .uptime = @intCast(kfutex.monotonicNanos() / NS_PER_SEC),
        .totalram = pmm.totalPages() * pmm.PAGE_SIZE,
        .freeram = pmm.free_pages * pmm.PAGE_SIZE,
        .procs = @truncate(proc.liveCount()),
        .mem_unit = 1,
    };
    return if (toUser(ptr, info)) 0 else err(.FAULT);
}

/// `statfs`: a filesystem on a disk says how large and full it is
/// (`statFsOf`); the rest are in memory; `/proc`, `/sys` and
/// `/sys/fs/cgroup` say they are what Linux's are (`fs/proc.zig`,
/// `fs/sysfs.zig`), which is how a runtime finds control groups (v2) to
/// read its limits from. `ENOENT` for a path that does not exist.
/// `fstatfs`: `statfs` of the filesystem the descriptor's file is on: a
/// directory or a file opened for writing by its path, a file of `/proc`
/// or `/sys` by its device, anything else as in memory.
fn sysFstatfs(fd: u64, ptr: u64) u64 {
    const of = getFileAny(fd) orelse return err(.BADF);
    defer putFile(of);
    const generated_magic: ?i64 = if (of.generated != null) proc_fs.magicOfDev(of.node.dev) else null;
    const dir: ?DirText = if (of.dir) |d| (DirText.of(d) orelse return err(.NOMEM)) else null;
    defer if (dir) |t| t.deinit();
    const path = if (dir) |t| t.text else if (of.path.len != 0) of.path else "/";
    const st: abi.StatFs = if (generated_magic) |m| .{ .type = m, .bsize = 4096, .frsize = 4096 } else statFsOf(path, null);
    return if (toUser(ptr, st)) 0 else err(.FAULT);
}

/// The calling thread's users and groups (user 0's for a kernel thread):
/// its own, read without a lock, as only it changes them.
fn credNow() proc.Cred {
    return thread.current().cred;
}

/// One of the calling thread's IDs. Not inlined: a `Cred` copied into
/// `dispatchCall` for each of the calls that ask would be in every system
/// call's frame.
noinline fn idNow(which: enum { uid, gid }, index: usize) u64 {
    const cred = credNow();
    return if (which == .uid) cred.uid[index] else cred.gid[index];
}

/// `getresuid`, `getresgid`: real, effective and saved.
fn sysGetres(a: u64, b: u64, c: u64, which: enum { uid, gid }) u64 {
    const cred = credNow();
    const ids = if (which == .uid) cred.uid else cred.gid;
    for ([_]u64{ a, b, c }, ids[0..3]) |ptr, id| {
        if (!toUser(ptr, id)) return err(.FAULT);
    }
    return 0;
}

/// `getgroups(size, list)`: the calling thread's supplementary groups,
/// sorted; with `size` 0 only how many. `EINVAL` if `size` (an `int`) is
/// negative or less than that; `EFAULT`.
fn sysGetgroups(size: u64, list: u64) u64 {
    const want: i32 = @bitCast(@as(u32, @truncate(size)));
    if (want < 0) return err(.INVAL);
    // Its own list, which only it replaces: no lock.
    const me = thread.current();
    const ids: []const u32 = if (me.groups) |g| g.ids else &.{};
    if (want == 0) return ids.len;
    if (want < ids.len) return err(.INVAL);
    if (ids.len != 0) uaccess.copyToUser(list, std.mem.sliceAsBytes(ids)) catch return err(.FAULT);
    return ids.len;
}

/// -1 as an ID: unchanged.
const NONE: u64 = kcred.NONE;

/// `setuid`, `setreuid`, `setresuid` and their group forms, as Linux has
/// them (`cred.zig`: `set`, `setRe`, `setRes`), for the calling thread
/// alone (glibc and musl make the call on each thread of a process),
/// with Linux's `CAP_SETUID` (`CAP_SETGID`) for the privilege
/// (`cred.capable`). `EINVAL` for `setuid(-1)`; `EPERM` for a change the
/// privilege does not allow, or that the view does not (`viewids.zig`).
/// A change of the effective or filesystem ID makes the process not
/// dumpable (`proc.changeOwnCred`).
fn sysSetid(which: enum { uid, gid }, form: enum { set, re, res }, a: u64, b: u64, c: u64) u64 {
    const me = thread.current();
    if (me.process == null) return err(.NOSYS);
    var new = me.cred;
    const ids = if (which == .uid) &new.uid else &new.gid;
    const privileged = kcred.capable(&me.cred, if (which == .uid) .setuid else .setgid);
    const x: u32 = @truncate(a);
    const y: u32 = @truncate(b);
    const z: u32 = @truncate(c);
    ids.* = (switch (form) {
        .set => kcred.set(ids.*, privileged, x),
        .re => kcred.setRe(ids.*, privileged, x, y),
        .res => kcred.setRes(ids.*, privileged, x, y, z),
    }) catch |e| return switch (e) {
        error.Invalid => err(.INVAL),
        error.NotPermitted => err(.PERM),
    };
    // The capabilities follow the users (`cred.withUids`).
    if (which == .uid) new = kcred.withUids(&me.cred, new.uid);
    if (std.meta.eql(new, me.cred)) return 0; // nothing changes
    proc.changeOwnCred(new, null) catch return err(.PERM);
    return 0;
}

/// `setfsuid(id)` and `setfsgid`: the calling thread's filesystem user
/// (group), what its files are made with and checked by, to `id` if it
/// is its real, effective, saved or filesystem one, or with the
/// privilege (`cred.setFs`); else, and for -1, unchanged. Returns the old
/// one either way, as Linux does: never an error.
fn sysSetfs(which: enum { uid, gid }, id: u64) u64 {
    const me = thread.current();
    var new = me.cred;
    const ids = if (which == .uid) &new.uid else &new.gid;
    const old = ids[proc.Cred.FS];
    if (me.process == null) return old;
    const privileged = kcred.capable(&me.cred, if (which == .uid) .setuid else .setgid);
    ids.* = kcred.setFs(ids.*, privileged, @truncate(id));
    if (ids[proc.Cred.FS] == old) return old;
    // The files' capabilities follow the filesystem user (`cred.withFsuid`).
    if (which == .uid) new = kcred.withFsuid(&me.cred, new.uid[proc.Cred.FS]);
    proc.changeOwnCred(new, null) catch {};
    return old;
}

/// How many `CapData` parts the header at `header` asks for (1 for
/// version 1, 2 for versions 2 and 3); an unknown version is answered
/// with version 3 written into the header and `EINVAL`, as Linux's
/// `cap_validate_magic` does (libcap asks so which version to use).
fn capParts(header: u64) union(enum) { parts: usize, err: u64 } {
    const h = fromUser(abi.CapHeader, header) orelse return .{ .err = err(.FAULT) };
    return switch (h.version) {
        abi.CAP_VERSION.V1 => .{ .parts = 1 },
        abi.CAP_VERSION.V2, abi.CAP_VERSION.V3 => .{ .parts = 2 },
        else => {
            if (!toUser(header, abi.CAP_VERSION.V3)) return .{ .err = err(.FAULT) };
            return .{ .err = err(.INVAL) };
        },
    };
}

/// `capget(header, data)`: the effective, permitted and inheritable sets
/// of the thread whose ID is the header's (0: the caller), in the
/// header's version (version 1 the first 32 capabilities only). A null
/// `data` asks only for the version: 0 even when it is unknown (the
/// header then says version 3). `EINVAL` for a negative ID, `ESRCH` for
/// one no thread has (`kernel/capability.c`).
fn sysCapget(header: u64, data: u64) u64 {
    const parts = switch (capParts(header)) {
        .parts => |n| n,
        .err => |e| return if (data == 0 and e == err(.INVAL)) 0 else e,
    };
    if (data == 0) return 0;
    const h = fromUser(abi.CapHeader, header) orelse return err(.FAULT);
    if (h.pid < 0) return err(.INVAL);
    const me = thread.current();
    const c = if (h.pid == 0 or h.pid == me.id) me.cred else proc.threadCredById(@intCast(h.pid)) orelse return err(.SRCH);
    var out: [2]abi.CapData = undefined;
    for (&out, 0..) |*d, i| {
        const shift: u6 = @intCast(i * 32);
        d.* = .{
            .effective = @truncate(c.effective >> shift),
            .permitted = @truncate(c.permitted >> shift),
            .inheritable = @truncate(c.inheritable >> shift),
        };
    }
    uaccess.copyToUser(data, std.mem.sliceAsBytes(out[0..parts])) catch return err(.FAULT);
    return 0;
}

/// `capset(header, data)`: the calling thread's effective, permitted and
/// inheritable sets, by the rules of `cred.capset`; only its own (`EPERM`
/// for another thread's ID). Version 1 sets capabilities above 31 to
/// none.
fn sysCapset(header: u64, data: u64) u64 {
    const parts = switch (capParts(header)) {
        .parts => |n| n,
        .err => |e| return e,
    };
    const h = fromUser(abi.CapHeader, header) orelse return err(.FAULT);
    const me = thread.current();
    if (me.process == null) return err(.PERM);
    if (h.pid != 0 and h.pid != me.id) return err(.PERM);
    var in: [2]abi.CapData = .{ .{}, .{} };
    uaccess.copyFromUser(std.mem.sliceAsBytes(in[0..parts]), data) catch return err(.FAULT);
    const e = @as(u64, in[1].effective) << 32 | in[0].effective;
    const p = @as(u64, in[1].permitted) << 32 | in[0].permitted;
    const i = @as(u64, in[1].inheritable) << 32 | in[0].inheritable;
    return newOwnCred(kcred.capset(&me.cred, e, p, i));
}

/// `setgroups(size, list)`: the calling thread's supplementary groups
/// (glibc and musl make the call on each thread), `size` (an `int`) of
/// them at `list`, with `CAP_SETGID`. `EINVAL` for more than
/// `NGROUPS_MAX` (65536) or a -1 among them; `EPERM` without the
/// privilege, or for a group the view does not allow; `EFAULT`,
/// `ENOMEM`. The list is kept sorted and shared with the children and
/// threads it makes, so a process costs no more than on Linux.
fn sysSetgroups(size_arg: u64, list: u64) u64 {
    const me = thread.current();
    if (me.process == null) return err(.NOSYS);
    const size: u32 = @truncate(size_arg);
    // The privilege first, then the size, as Linux asks them.
    if (!kcred.capable(&me.cred, .setgid)) return err(.PERM);
    if (size > kcred.NGROUPS_MAX) return err(.INVAL);
    const ids = heap.allocator.alloc(u32, size) catch return err(.NOMEM);
    var owned = true;
    defer if (owned) heap.allocator.free(ids);
    if (size != 0) uaccess.copyFromUser(std.mem.sliceAsBytes(ids), list) catch return err(.FAULT);
    const groups = kcred.Groups.make(heap.allocator, ids) catch |e| return switch (e) {
        error.OutOfMemory => err(.NOMEM),
        error.Invalid, error.NotPermitted => err(.INVAL),
    };
    owned = false; // the list's now
    proc.changeOwnCred(me.cred, groups) catch {
        groups.release(heap.allocator);
        return err(.PERM);
    };
    return 0;
}

/// `mount(source, target, type, flags, data)`: mount the EROFS ("erofs",
/// `fs/erofsfs.zig`) volume on the block device `source` at the directory
/// `target`, read-only, or the myfs ("myfs", `fs/myfsfs.zig`) or FAT32
/// ("vfat", `fs/fatfs.zig`) one, read-write unless `MS_RDONLY` asks for
/// read-only (`EROFS` for read-write on a device that cannot be written).
/// The source is a path to a block device's node (`/dev/nvme0n1p2`, or
/// one `mknod` made anywhere), as on Linux: the device of its number.
/// "devtmpfs", "devpts", "proc", "sysfs" and "cgroup2" mount the kernel's
/// `/dev` (`fs/devtmpfs.zig`), `/dev/pts` (`fs/devpts.zig`), `/proc`
/// (`fs/proc.zig`), `/sys` and `/sys/fs/cgroup` (`fs/sysfs.zig`) there
/// too, their source not looked at. Another type is `ENODEV`;
/// `MS_RDONLY` is needed for EROFS (`EROFS` without it: it cannot be
/// written); `MS_RDONLY`, `MS_NOSUID`, `MS_NODEV` and `MS_NOEXEC` are
/// kept with the mount, each mount its own (`vfs.MountFlags`: nothing
/// changed through a read-only one, `EROFS`; the set-user-ID and
/// set-group-ID bits of its files count for nothing at `execve`; its
/// device nodes do not open, `EACCES`; its programs do not run, `EACCES`,
/// nor are its files mapped to be run, `EPERM`; `/proc/mounts` and
/// `statfs` say them), and a flag beyond those that ask for no more than that is
/// `EINVAL` (no remount, bind or move); `data` (the options) is looked
/// at for "vfat", whose owner, group and masks it gives (`vfatOwners`),
/// and for "tmpfs", and not for the others. "tmpfs" mounts a filesystem
/// in memory of its own there, empty, its source not looked at
/// (`mountTmpfs`). Only with `CAP_SYS_ADMIN` (as Linux; `EPERM`). The mount is
/// in the caller's table (`vfs.mountOwned`): a process in a view mounts
/// into a table of the view's own, made a copy of the one it saw at its
/// first mount or unmount (`view.ownTable`), so what it mounts is seen in
/// that view alone; one with no view, into the machine's. In a view, a
/// block device is one the view shows (its node is walked as any path),
/// and `devtmpfs` and `devpts` only if the view shows all of `/dev` or
/// `/dev/pts` (`EPERM` else: each would show the nodes the view hides,
/// at another place). `ENOTBLK` for a source
/// that is no block device's node, `ENOENT` for none there, `ENXIO` for
/// a node of a number no device has, `EBUSY` for a device or
/// directory that has a filesystem mounted, `EINVAL` for a device that
/// holds no volume of that type (the log says why), `EIO`, `ENOMEM`,
/// `ENOSPC` when the mount table is full; `ENOTDIR` and the path errors
/// for `target`.
fn sysMount(source_ptr: u64, target_ptr: u64, type_ptr: u64, flags: u64, data: u64) u64 {
    var ask: MountAsk = undefined;
    if (mountAsked(source_ptr, type_ptr, flags, data, &ask)) |e| return e;
    var target = switch (Path.from(CWD, target_ptr)) {
        .path => |p| p,
        .fail => |e| return e,
    };
    defer target.deinit();
    switch (namedWalked(&target)) {
        .directory => {},
        .none => return missing(target.text, &target.walked),
        else => return err(.NOTDIR),
    }
    ownCallerTable();
    if (ask.device) |d| return mountAs(ask.kind, d.name, target.text, ask.flags.read_only, ask.flags, ask.owners);
    if (ask.kind == .tmpfs) return mountTmpfs(target.text, data, ask.flags);
    return mountKernelFs(target.text, ask.kind, ask.flags);
}

/// `mount` of one of the kernel's own filesystems at `target`. In a frame
/// of its own: the filesystem's table, a value, is not in `sysMount`'s,
/// which is on the stack while a volume is opened.
noinline fn mountKernelFs(target: []const u8, kind: MountType, flags: vfs.MountFlags) u64 {
    devtmpfs.mountAt(target, kernelFs(kind), flags) catch |e| return switch (e) {
        error.OutOfMemory => err(.NOMEM),
        error.TooManyMounts => err(.NOSPC),
        error.Busy => err(.BUSY),
    };
    return 0;
}

const MountType = enum { vfat, erofs, myfs, devtmpfs, devpts, proc, sysfs, cgroup2, tmpfs };

/// What a `mount` asks for, beside where.
const MountAsk = struct {
    kind: MountType,
    flags: vfs.MountFlags,
    /// A FAT volume's owner, group and masks, from its options.
    owners: fat32.Owners,
    /// The device, by the block device node the source names (the
    /// kernel's own filesystems have none: their source is not looked at).
    device: ?*const blk_device.Device,
};

/// `sysMount`'s arguments but the target, checked and read into `out`: an
/// error number, or null. In a frame of its own, which has returned when
/// the target is walked and the volume opened: the type's text and the
/// options are not on the stack under those.
noinline fn mountAsked(source_ptr: u64, type_ptr: u64, flags: u64, data: u64, out: *MountAsk) ?u64 {
    if (mayMount()) |e| return e;
    var text: [64]u8 = undefined;
    const type_len = uaccess.copyStringFromUser(&text, type_ptr) catch |e| return switch (e) {
        error.Fault => err(.FAULT),
        error.TooLong => err(.NODEV),
    };
    const kind = std.meta.stringToEnum(MountType, text[0..type_len]) orelse return err(.NODEV);
    if (mayMountKind(kind)) |e| return e;
    // The magic number old programs put in the high half is ignored.
    const bits = if (flags & abi.MS.MGC_MASK == abi.MS.MGC_VAL) flags & ~@as(u64, abi.MS.MGC_MASK) else flags;
    if (bits & ~@as(u64, abi.MS.ACCEPTED) != 0) return err(.INVAL);
    const read_only = bits & abi.MS.RDONLY != 0;
    if (!read_only and kind == .erofs) return err(.ROFS);
    // `MS_RDONLY`, `MS_NOSUID`, `MS_NODEV` and `MS_NOEXEC` are kept with
    // the mount (`vfs.MountFlags`); the other flags taken change nothing.
    out.* = .{
        .kind = kind,
        .flags = .{ .read_only = read_only, .nosuid = bits & abi.MS.NOSUID != 0, .nodev = bits & abi.MS.NODEV != 0, .noexec = bits & abi.MS.NOEXEC != 0 },
        .owners = .{},
        .device = null,
    };
    if (kind == .vfat) if (vfatOwners(data, &out.owners)) |e| return e;
    switch (kind) {
        .devtmpfs, .devpts, .proc, .sysfs, .cgroup2, .tmpfs => {},
        .vfat, .erofs, .myfs => if (mountSource(source_ptr, &out.device)) |e| return e,
    }
    return null;
}

/// `mount -t tmpfs` at `target`: a filesystem in memory of its own
/// (`tmpfs.mountAt`), with the options at `data` (a string, at most a
/// page as Linux copies; 0: none) read as Linux's tmpfs reads them
/// (`tmpfs.options`: `size=`, `nr_blocks=`, `nr_inodes=`, `mode=`,
/// `uid=`, `gid=`), its own directory the caller's (its filesystem user
/// and group) unless they say otherwise. `EINVAL` for an option tmpfs
/// does not know or a value it does not take, and in a view for an owner
/// the view does not let the caller give (`EPERM`); `EBUSY` for a
/// `target` that is a mount point; `EFAULT`, `ENOMEM`, `ENOSPC` when the
/// mount table is full. In a frame of its own: the options' text is not
/// in `sysMount`'s beside the target's path.
noinline fn mountTmpfs(target: []const u8, data: u64, flags: vfs.MountFlags) u64 {
    var opts: tmpfs.options.Options = .{};
    if (data != 0) {
        const text = heap.allocator.alloc(u8, 4096) catch return err(.NOMEM);
        defer heap.allocator.free(text);
        const len = uaccess.copyStringFromUser(text, data) catch |e| return switch (e) {
            error.Fault => err(.FAULT),
            error.TooLong => err(.INVAL),
        };
        opts = tmpfs.options.parse(text[0..len], pmm.totalPages()) catch return err(.INVAL);
    }
    if (!kview.allowsOwner(viewNow(), opts.uid, opts.gid)) return err(.PERM);
    const c = &thread.current().cred;
    tmpfs.mountAt(target, opts, c.uid[kcred.FS], c.gid[kcred.FS], flags) catch |e| return switch (e) {
        error.OutOfMemory => err(.NOMEM),
        error.TooManyMounts => err(.NOSPC),
        error.Busy => err(.BUSY),
    };
    return 0;
}

/// A FAT volume's owner, group and masks, from `mount`'s options at
/// `data` (a string, at most a page as Linux copies; 0: none), over what
/// a mount without them has (the caller's real user and group, its umask
/// for both masks), into `out` (`fat32.Owners.parse`, Linux's `vfat`): an
/// error number, or null. `EINVAL` for an option `vfat` does not know or
/// a value it does not take, `EFAULT`.
noinline fn vfatOwners(data: u64, out: *fat32.Owners) ?u64 {
    const c = &thread.current().cred;
    const umask: u16 = if (thread.current().process) |p| @truncate(proc.umaskOf(p).load(.monotonic)) else 0o022;
    const defaults = fat32.Owners.defaultsFor(c.uid[kcred.REAL], c.gid[kcred.REAL], umask);
    if (data == 0) {
        out.* = defaults;
        return null;
    }
    const text = heap.allocator.alloc(u8, 4096) catch return err(.NOMEM);
    defer heap.allocator.free(text);
    const len = uaccess.copyStringFromUser(text, data) catch |e| return switch (e) {
        error.Fault => err(.FAULT),
        error.TooLong => err(.INVAL),
    };
    out.* = fat32.Owners.parse(text[0..len], defaults) catch return err(.INVAL);
    return null;
}

/// `mount`: of a new filesystem (`sysMount`), or, with `MS_REMOUNT`,
/// `MS_BIND`, `MS_MOVE` or a propagation flag, of a mount there is or of
/// the caller's table (`mountChange`), which reads no type.
fn mountCall(source_ptr: u64, target_ptr: u64, type_ptr: u64, flags: u64, data: u64) u64 {
    const first = mountOnce(source_ptr, target_ptr, type_ptr, flags, data);
    // Slots that only wait to be emptied count as free: emptied, and the
    // mount tried once more, when it found no room.
    if (first != err(.NOSPC) or !blockfs.roomForMount()) return first;
    return mountOnce(source_ptr, target_ptr, type_ptr, flags, data);
}

fn mountOnce(source_ptr: u64, target_ptr: u64, type_ptr: u64, flags: u64, data: u64) u64 {
    const asked = if (flags & abi.MS.MGC_MASK == abi.MS.MGC_VAL) flags & ~@as(u64, abi.MS.MGC_MASK) else flags;
    if (asked & abi.MS.CHANGES != 0) return mountChange(source_ptr, target_ptr, asked);
    return sysMount(source_ptr, target_ptr, type_ptr, flags, data);
}

/// `mount` with `MS_REMOUNT`, `MS_BIND`, `MS_MOVE` or a propagation flag
/// (`bits`, the magic number taken out): what is asked of a mount there
/// is or of the caller's table, in the order Linux's `path_mount` looks:
/// `MS_REMOUNT | MS_BIND`, `MS_REMOUNT`, `MS_BIND`, the propagation
/// flags, `MS_MOVE`. The type and the data are not looked at.
///
/// `MS_REMOUNT | MS_BIND`: the mount at `target` has the call's
/// `MS_RDONLY`, `MS_NOSUID`, `MS_NODEV` and `MS_NOEXEC` from now on and
/// no others (`vfs.remountFlags`: in the caller's table alone, read at
/// once, by files open through it too); `EINVAL` for a `target` that is
/// no mount point (Linux's `do_reconfigure_mnt`; its `EPERM` for a flag
/// locked in a user namespace has nothing to refuse here).
///
/// `MS_REMOUNT` alone: the same flags for the mount, and the filesystem
/// read-only or not as `MS_RDONLY` says (Linux's `do_remount`). No
/// filesystem here can be made read-only while it is mounted (nothing
/// stops its writers and writes out what it holds): `EBUSY`, as Linux
/// says when a filesystem cannot be made read-only now. One that cannot
/// be written stays so and the call succeeds, as EROFS's does on Linux.
///
/// `MS_BIND`: the directory `source` is at `target` too (`vfs.bind`),
/// with `MS_REC` the mounts below it as well. The new mount has the
/// flags of the one `source` is in: the call's are not looked at, as on
/// Linux (`do_loopback`), where a second call with `MS_REMOUNT` sets
/// them. `ENOTDIR` for a directory onto what is none; `EINVAL` for a
/// source that is no directory (a file is not mounted on a file here)
/// and for no source; `EBUSY` for a `target` that is a mount point
/// already (mounts are not laid over each other here); `EPERM` in a view
/// for a source the view does not show all of.
///
/// The propagation flags (`MS_SHARED`, `MS_PRIVATE`, `MS_SLAVE`,
/// `MS_UNBINDABLE`, with or without `MS_REC`): every table is private
/// and stays so. Each succeeds and changes nothing, `MS_SHARED` too: no
/// mount made in one table ever shows in another, which is what a
/// caller that makes its mounts private asks for, and one that asks
/// for shared ones (an init system, at boot) is not turned away for
/// what it does not get. `EINVAL` for more than one of them, for any
/// other flag beside, and for no mount point (`do_change_type`).
///
/// `MS_MOVE`: the mount at `source` is at `target` from now on, with
/// the mounts below it and the directories held in them
/// (`vfs.moveMount`); `EINVAL` for a `source` that is no mount point or
/// the root, or a `target` that is no directory; `ELOOP` for a `target`
/// at or below `source` (`do_move_mount`); `EBUSY` for a `target` that
/// is a mount point already.
///
/// `ENOMEM`, `ENOSPC` when the mount table is full, and the path errors.
noinline fn mountChange(source_ptr: u64, target_ptr: u64, bits: u64) u64 {
    const M = abi.MS;
    if (mayMount()) |e| return e;
    var target: Path = undefined;
    var target_dir = false;
    if (mountTarget(target_ptr, &target, &target_dir)) |e| return e;
    defer target.deinit();
    if (bits & M.REMOUNT != 0) return remount(&target, target_dir, bits);
    if (bits & M.BIND != 0) return bindMount(source_ptr, &target, target_dir, bits & M.REC != 0);
    if (bits & M.SPREAD != 0) {
        if (!target_dir or !vfs.isMountPoint(target.text)) return err(.INVAL);
        const kind = bits & ~@as(u64, M.REC | M.SILENT);
        if (kind & ~@as(u64, M.SPREAD) != 0 or !std.math.isPowerOfTwo(kind)) return err(.INVAL);
        return 0;
    }
    return moveMount(source_ptr, &target, target_dir);
}

/// The target of `mountChange`, walked (links followed), into `out`, and
/// whether it is a directory: an error number, or null. In a frame of
/// its own, as `mountFrom`.
noinline fn mountTarget(target_ptr: u64, out: *Path, is_dir: *bool) ?u64 {
    out.* = switch (Path.from(CWD, target_ptr)) {
        .path => |p| p,
        .fail => |e| return e,
    };
    is_dir.* = switch (namedWalked(out)) {
        .directory => true,
        .none => {
            const e = missing(out.text, &out.walked);
            out.deinit();
            return e;
        },
        else => false,
    };
    return null;
}

/// `mount` with `MS_REMOUNT`, with `MS_BIND` or without (`mountChange`).
noinline fn remount(target: *const Path, target_dir: bool, bits: u64) u64 {
    const M = abi.MS;
    if (!target_dir or !vfs.isMountPoint(target.text)) return err(.INVAL);
    const read_only = bits & M.RDONLY != 0;
    if (bits & M.BIND == 0 and read_only) {
        if (vfs.takesChangesAt(target.text) orelse return err(.INVAL)) return err(.BUSY);
    }
    ownCallerTable();
    blockfs.startReleaser();
    vfs.remountFlags(heap.allocator, target.text, .{ .read_only = read_only, .nosuid = bits & M.NOSUID != 0, .nodev = bits & M.NODEV != 0, .noexec = bits & M.NOEXEC != 0 }) catch |e| return switch (e) {
        error.NotMounted => err(.INVAL),
        error.OutOfMemory => err(.NOMEM),
        error.TooManyMounts => err(.NOSPC),
    };
    return 0;
}

/// The source of a bind or a move, walked (links followed), into `out`:
/// an error number, or null. `EINVAL` for none given. In a frame of its
/// own: what the walk needs is gone before the mount is made.
noinline fn mountFrom(source_ptr: u64, out: *Path) ?u64 {
    if (source_ptr == 0) return err(.INVAL);
    out.* = switch (Path.from(CWD, source_ptr)) {
        .path => |p| p,
        .fail => |e| return e,
    };
    return null;
}

/// `mount` with `MS_BIND` (`mountChange`). In a frame of its own: the
/// source's path is not in `mountChange`'s beside the target's.
noinline fn bindMount(source_ptr: u64, target: *const Path, target_dir: bool, recursive: bool) u64 {
    var source: Path = undefined;
    if (mountFrom(source_ptr, &source)) |e| return e;
    defer source.deinit();
    switch (namedWalked(&source)) {
        .directory => {},
        .none => return missing(source.text, &source.walked),
        // (A file on a file: not built. A file on a directory is
        // `ENOTDIR` on Linux too.)
        else => return if (target_dir) err(.NOTDIR) else err(.INVAL),
    }
    if (!target_dir) return err(.NOTDIR);
    if (!kview.covers(viewNow(), source.text)) return err(.PERM);
    ownCallerTable();
    blockfs.startReleaser();
    vfs.bind(heap.allocator, source.text, target.text, recursive) catch |e| return switch (e) {
        error.NotFound => err(.NOENT),
        error.Busy => err(.BUSY),
        error.OutOfMemory => err(.NOMEM),
        error.TooManyMounts => err(.NOSPC),
    };
    return 0;
}

/// `mount` with `MS_MOVE` (`mountChange`).
noinline fn moveMount(source_ptr: u64, target: *const Path, target_dir: bool) u64 {
    var source: Path = undefined;
    if (mountFrom(source_ptr, &source)) |e| return e;
    defer source.deinit();
    switch (namedWalked(&source)) {
        .directory => {},
        .none => return missing(source.text, &source.walked),
        else => return err(.INVAL),
    }
    if (!target_dir) return err(.INVAL);
    if (!kview.covers(viewNow(), source.text)) return err(.PERM);
    ownCallerTable();
    blockfs.startReleaser();
    vfs.moveMount(heap.allocator, source.text, target.text) catch |e| return switch (e) {
        error.NotMounted => err(.INVAL),
        error.Loop => err(.LOOP),
        error.Busy => err(.BUSY),
        error.OutOfMemory => err(.NOMEM),
        error.TooManyMounts => err(.NOSPC),
    };
    return 0;
}

/// `unshare(flags)`: with `CLONE_NEWNS`, the calling thread has a mount
/// table of its own from now on, a copy of the one it saw
/// (`view.unshared`: a view made for it that differs from its old one
/// by the table alone), and so have the threads and the children it
/// makes after; what it mounts, binds, moves and unmounts then is seen
/// by them and by no one else. `EPERM` without `CAP_SYS_ADMIN`. With
/// `CLONE_FS`, which `CLONE_NEWNS` implies as on Linux, its root,
/// working directory and creation mask are its own: what it or another
/// thread of its process changes of them after is not the other's. In a
/// process with one thread that is the process, as before; beside other
/// threads the caller alone gets its own (`proc.unshareFs`) and the
/// others keep what they had, as on Linux (a Go program does it on a
/// thread it keeps: `runtime.LockOSThread`, then `unshare`).
/// `CLONE_SYSVSEM` asks for what is there (no semaphore undo is kept)
/// and so does `CLONE_FILES` in a process with one thread; beside other
/// threads `CLONE_FILES` is `EINVAL`: the descriptors are the process's
/// here, where Linux gives the caller a copy of the table. The other
/// namespaces are not there: `EINVAL`, as on a Linux built without
/// them. `ENOMEM`.
fn sysUnshare(flags: u64) u64 {
    const C = proc.CLONE;
    const p = thread.current().process orelse return err(.NOSYS);
    if (flags & ~@as(u64, C.NEWNS | C.FS | C.FILES | C.SYSVSEM) != 0) return err(.INVAL);
    if (flags & C.FILES != 0 and @atomicLoad(u32, &p.thread_count, .acquire) > 1) return err(.INVAL);
    if (flags & (C.NEWNS | C.FS) == 0) return 0;
    if (flags & C.NEWNS != 0) if (mayMount()) |e| return e;
    proc.unshareFs(p, flags & C.NEWNS != 0) catch return err(.NOMEM);
    return 0;
}

/// The kernel's own filesystem of type `kind`, which has no device.
fn kernelFs(kind: MountType) vfs.Fs {
    return switch (kind) {
        .devpts => devpts.get(),
        .proc => proc_fs.get(),
        .sysfs => sysfs.get(),
        .cgroup2 => sysfs.getCgroup(),
        else => devtmpfs.get(),
    };
}

/// The block device whose node `mount`'s source names, into `out`: an
/// error number, or null. In a frame of its own: its path is not in
/// `sysMount`'s beside the target's.
noinline fn mountSource(source_ptr: u64, out: *?*const blk_device.Device) ?u64 {
    var source = switch (Path.from(CWD, source_ptr)) {
        .path => |p| p,
        .fail => |e| return e,
    };
    defer source.deinit();
    switch (namedWalked(&source)) {
        .none => return missing(source.text, &source.walked),
        .node => |n| {
            if (n.type != .block) return err(.NOTBLK);
            out.* = devnode.byNumber(n.rdev) orelse return err(.NXIO);
            return null;
        },
        else => return err(.NOTBLK),
    }
}

/// The rest of `mount`: the filesystem's own. Not inlined: the volume is
/// read below it, deep on the kernel stack, and `sysMount`'s frame holds
/// the path and the names.
noinline fn mountAs(kind: MountType, device: []const u8, target: []const u8, read_only: bool, flags: vfs.MountFlags, owners: fat32.Owners) u64 {
    const mounted = switch (kind) {
        .vfat => fatfs.mountWith(device, target, read_only, flags, owners),
        .erofs => erofsfs.mountWith(device, target, flags),
        .myfs => myfsfs.mountWith(device, target, read_only, flags),
        .devtmpfs, .devpts, .proc, .sysfs, .cgroup2, .tmpfs => unreachable, // (`devtmpfs.mountAt`, `mountTmpfs`)
    };
    mounted catch |e| return switch (e) {
        error.NoDevice => err(.NOENT),
        error.Busy => err(.BUSY),
        error.Unrecognized => err(.INVAL),
        error.Io => err(.IO),
        error.OutOfMemory => err(.NOMEM),
        error.TooManyMounts => err(.NOSPC),
        error.ReadOnly => err(.ROFS),
    };
    return 0;
}

/// `umount2(target, flags)`: unmount what `mount` put at `target` (a myfs
/// volume is committed first).
/// `EBUSY` while a file of it is open; `EINVAL` for a directory nothing
/// was mounted at by `mount` (the kernel's own mounts, the root and
/// `/tmp`, stay) and for flags other than `UMOUNT_NOFOLLOW` (no forcing,
/// detaching or expiring); `EPERM` as for `mount`. Out of the caller's
/// table (`mount`): in a view, a mount it saw in the table of the view
/// it was made from (or the machine's) goes from a copy of the view's
/// own, and stays where else it is, the kernel's own too
/// (`unmountInView`); `EBUSY` for one with a directory of
/// it held or a file of it open by any process (which table's process
/// holds it is not known), or with another mounted below it in the
/// caller's table.
fn sysUmount2(target_ptr: u64, flags: u64) u64 {
    // The root of the caller's view (`chroot`, `pivot_root`), and the old
    // root a `pivot_root` left on top of it.
    if (thread.current().process) |p| if (unmountStacked(p, target_ptr, flags)) |r| return r;
    if (mayMount()) |e| return e;
    if (flags & ~@as(u64, abi.UMOUNT.NOFOLLOW | abi.UMOUNT.DETACH) != 0) return err(.INVAL);
    var target = switch (Path.fromFollowing(CWD, target_ptr, flags & abi.UMOUNT.NOFOLLOW == 0)) {
        .path => |p| p,
        .fail => |e| return e,
    };
    defer target.deinit();
    ownCallerTable();
    // A bind, or a mount that was moved (`vfs.unbind`); only such a one
    // is detached.
    const detach = flags & abi.UMOUNT.DETACH != 0;
    if (vfs.unbind(target.text, detach)) |_| return 0 else |e| switch (e) {
        error.Busy => return err(.BUSY),
        error.NotMounted => if (detach) return err(.INVAL),
    }
    // A filesystem in memory of its own (`mount -t tmpfs`).
    if (tmpfs.unmountAt(target.text)) |_| return 0 else |e| switch (e) {
        error.Busy => return err(.BUSY),
        error.NotMounted => {},
    }
    fatfs.unmount(target.text) catch |e| switch (e) {
        error.Busy => return err(.BUSY),
        // Not a volume's: the kernel's own filesystem mounted there?
        error.NotMounted => devtmpfs.unmountAt(target.text) catch |e2| return switch (e2) {
            error.Busy => err(.BUSY),
            error.NotMounted => if (unmountInView(target.text)) |r| r else if (named(target.text) == .none) missing(target.text, &target.walked) else err(.INVAL),
        },
    };
    return 0;
}

/// In a view, a mount of the kernel's own (`/proc`, `/sys`, `/dev`,
/// `/tmp`), which the machine's table keeps, out of the view's table
/// alone (`vfs.unmountShared`), as Linux's `umount` in a mount namespace
/// of its own; null for none such there.
fn unmountInView(target: []const u8) ?u64 {
    const p = thread.current().process orelse return null;
    if (proc.viewOf(p) == null) return null;
    vfs.unmountShared(target) catch |e| return switch (e) {
        error.Busy => err(.BUSY),
        error.NotMounted => null,
    };
    return 0;
}

/// `EPERM` unless the calling thread may mount and unmount in its
/// table: with `CAP_SYS_ADMIN`, in a view or not (`sysMount`).
noinline fn mayMount() ?u64 {
    const me = thread.current();
    if (me.process == null) return err(.NOSYS);
    if (!kcred.capable(&me.cred, .sys_admin)) return err(.PERM);
    return null;
}

/// `EPERM` for a mount of `kind` that would show, in the caller's view,
/// nodes the view hides: `devtmpfs` and `devpts` in a view that does not
/// show all of `/dev` or `/dev/pts`.
fn mayMountKind(kind: MountType) ?u64 {
    const home = switch (kind) {
        .devtmpfs => "/dev",
        .devpts => "/dev/pts",
        else => return null,
    };
    const p = thread.current().process orelse return null;
    const v = proc.viewOf(p);
    return if (kview.covers(v, home)) null else err(.PERM);
}

/// The caller's view given a mount table of its own (`view.ownTable`)
/// before it mounts or unmounts: what it changes is seen in it alone.
fn ownCallerTable() void {
    const p = thread.current().process orelse return;
    if (proc.viewOf(p)) |v| kview.ownTable(v);
}

/// `EPERM` unless the calling process may do a privileged machine or
/// filesystem operation: the calling thread has `cap` (`cred.capable`),
/// and its process has no view.
noinline fn mayNotPrivileged(cap: kcred.Cap) ?u64 {
    const me = thread.current();
    const p = me.process orelse return err(.NOSYS);
    // (A view that is only a mount table of its own confines nothing.)
    if (kview.limitOf(proc.viewOf(p)) != null) return err(.PERM);
    if (!kcred.capable(&me.cred, cap)) return err(.PERM);
    return null;
}

/// What `statfs` says of the filesystem `path` is on: a filesystem on a
/// disk says how large and how full it is, and the kernel's own (`/proc`,
/// `/sys`, `/dev/pts`) their magic numbers (`vfs.spaceAt`); the rest are
/// in memory (`TMPFS_MAGIC`).
fn statFsOf(path: []const u8, walked: ?*const vfs.Walked) abi.StatFs {
    var sp: vfs.Space = undefined;
    // The mount's flags, as Linux's `calculate_f_flags` (every mount
    // says `relatime`, as `/proc/mounts` does).
    const mf = vfs.mountFlagsWalked(path, walked);
    var flags: i64 = abi.ST.VALID | abi.ST.RELATIME;
    if (mf.read_only) flags |= abi.ST.RDONLY;
    if (mf.nosuid) flags |= abi.ST.NOSUID;
    if (mf.nodev) flags |= abi.ST.NODEV;
    if (mf.noexec) flags |= abi.ST.NOEXEC;
    if (!vfs.spaceWalked(path, walked, &sp)) return .{ .type = 0x01021994, .flags = flags | abi.ST.RDONLY }; // TMPFS_MAGIC
    return .{
        .type = sp.magic,
        .bsize = sp.block_size,
        .blocks = sp.blocks,
        .bfree = sp.free,
        .bavail = sp.available,
        .files = sp.files,
        .ffree = sp.free_files,
        .frsize = sp.block_size,
        .flags = if (sp.read_only) flags | abi.ST.RDONLY else flags,
    };
}

fn sysStatfs(path_ptr: u64, ptr: u64) u64 {
    var given = switch (Path.from(CWD, path_ptr)) {
        .path => |p| p,
        .fail => |e| return e,
    };
    defer given.deinit();
    return statFsGiven(&given, ptr);
}

/// The rest of `sysStatfs` once the path is walked, in a frame of its
/// own: the `StatFs` is not in the frame that is on the stack under the
/// walk.
noinline fn statFsGiven(given: *const Path, ptr: u64) u64 {
    const path = given.text;
    if (namedWalked(given) == .none) return missing(path, &given.walked);
    const st = statFsOf(path, &given.walked);
    return if (toUser(ptr, st)) 0 else err(.FAULT);
}

/// `get_mempolicy`: which memory nodes a thread allocates from. There is
/// one node and no policy: mode 0 (`MPOL_DEFAULT`) and an empty node
/// mask of `maxnode` bits. `EINVAL` for flags (none is supported) and for
/// a mask of more than a page of bits; `EFAULT`.
fn sysGetMempolicy(mode_ptr: u64, mask_ptr: u64, maxnode: u64, flags: u64) u64 {
    if (flags != 0) return err(.INVAL);
    if (mode_ptr != 0 and !toUser(mode_ptr, @as(i32, 0))) return err(.FAULT);
    if (mask_ptr != 0) {
        if (maxnode > 8 * pmm.PAGE_SIZE) return err(.INVAL);
        const zero: u64 = 0;
        var at: u64 = 0;
        while (at < (maxnode + 63) / 64) : (at += 1) {
            if (!toUser(mask_ptr + at * 8, zero)) return err(.FAULT);
        }
    }
    return 0;
}

/// `mlock`, `mlock2` (its one flag `MLOCK_ONFAULT`; `EINVAL` for others)
/// and `munlock`: the range marked locked and counted against
/// `RLIMIT_MEMLOCK` unless the thread has `CAP_IPC_LOCK`
/// (`user_memory.lockRange`).
fn sysMlock(addr: u64, len: u64, flags: u64, on: bool) u64 {
    if (flags & ~@as(u64, 1) != 0) return err(.INVAL);
    const p = thread.current().process orelse return err(.NOSYS);
    return user_memory.lockRange(p, addr, len, on);
}

/// `sethostname` and `setdomainname`: the machine's name `which`
/// (`uts.zig`), for a thread with `CAP_SYS_ADMIN` and no view
/// (`EPERM`: the name is the machine's); `EINVAL` for a length above 64; `EFAULT`.
fn sysSetUtsName(which: uts.Which, ptr: u64, len: u64) u64 {
    if (mayNotPrivileged(.sys_admin)) |e| return e;
    if (len > uts.MAX) return err(.INVAL);
    var buf: [uts.MAX]u8 = undefined;
    const name = buf[0..@intCast(len)];
    uaccess.copyFromUser(name, ptr) catch return err(.FAULT);
    uts.set(which, name);
    return 0;
}

/// The memory calls (`user_memory.zig`), for the calling thread's process.
fn memory(comptime call: enum { mmap, mprotect, munmap, mremap, brk, madvise }, f: *const arch.Frame) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    return switch (call) {
        .mmap => blk: {
            if (f.r9 % 4096 != 0) break :blk err(.INVAL); // checked for every mapping, as on Linux
            // The descriptor and the offset only mean something for a file.
            if (f.r10 & abi.MAP.ANONYMOUS != 0) break :blk user_memory.mmap(p, f.rdi, f.rsi, f.rdx, f.r10, null);
            const of = getFile(f.r8) orelse break :blk badFd(f.r8);
            defer putFile(of); // the mapping keeps the file, not the descriptor
            if (lacks(f.r8, "map")) break :blk err(.ACCES); // as for a mode that does not allow it
            // The DRM device: a dumb buffer, by the offset `MAP_DUMB` gave.
            if (of.kind == .drm) break :blk kdrm.mmap(p, of.drm, f.rdi, f.rsi, f.rdx, f.r10, f.r9, of.writable);
            // A PCI device handed to the process: its registers or its
            // DMA memory, by the offset.
            if (of.kind == .pcidev) break :blk kpcidev.mmap(p, of.pcidev, f.rdi, f.rsi, f.rdx, f.r10, f.r9, of.writable);
            // A `dma-buf` of a buffer in a device's memory: its pages
            // there, taken back with the buffer's other mappings.
            if (of.kind == .file) if (kdrm.bar_mem.ofDmabuf(&of.node)) |m| break :blk kdrm.bar_mem.mapDmabuf(p, m, f.rdi, f.rsi, f.rdx, f.r10, f.r9, of.writable);
            // A file that can change or go away cannot be mapped: a page
            // fault is handled where its filesystem's lock cannot be taken.
            // A memory object can (`memfd.zig`): it has a lock of its own.
            if (of.kind != .file or of.generated != null) break :blk err(.NODEV);
            // A file of a `noexec` mount is not mapped to be run: after
            // the descriptor's own checks, before whether the file can be
            // mapped at all, as Linux's `do_mmap`.
            if (f.rdx & abi.PROT.EXEC != 0 and of.readable and vfs.mountFlagsOf(of.mount).noexec) break :blk err(.PERM);
            // (Counted files can be mapped where their filesystem holds
            // them for a mapping: memory files, `/tmp`'s, and files on a
            // disk, whose faults read without the address-space lock,
            // `vfs.Ops.on_disk`.)
            if (vfs.isCounted(&of.node) and of.node.ops.hold_map == null and !of.node.ops.on_disk) break :blk err(.NODEV);
            if (!of.readable) break :blk err(.ACCES);
            // The file the node stands for now (one of the image that
            // follows its copy: `vfs.Ops.now`), which the mapping stays on.
            const node = vfs.nodeNow(&of.node);
            defer vfs.release(&node);
            break :blk user_memory.mmap(p, f.rdi, f.rsi, f.rdx, f.r10, .{ .node = node, .offset = f.r9, .writable = of.writable });
        },
        .mprotect => user_memory.mprotect(p, f.rdi, f.rsi, f.rdx),
        .munmap => user_memory.munmap(p, f.rdi, f.rsi),
        .mremap => user_memory.mremap(p, f.rdi, f.rsi, f.rdx, f.r10, f.r8),
        .brk => user_memory.brk(p, f.rdi),
        .madvise => user_memory.madvise(p, f.rdi, f.rsi, f.rdx),
    };
}

/// Syscall handler, called by the arch layer's entry code: call the implementation
/// selected by `f.rax` with the arguments from the frame and store its
/// result in `f.rax`. Unknown numbers return `ENOSYS`.
pub fn dispatch(f: *arch.Frame) void {
    if (trace_all) return dispatchTracedAll(f);
    const number = f.rax;
    if (trace_errors) return dispatchTraced(f, number);
    // Which call the thread is in, and how many it has made, for a report
    // of where everything was when something hangs (`Thread.syscall_now`).
    stack_probe.newPath(null);
    const me = thread.current();
    me.syscall_now = number;
    me.syscalls +%= 1;
    const start = kstats.syscallStart(number);
    dispatchCall(f);
    if (start) |t| kstats.syscallEnd(number, t); // a call that waits counts its wait
    me.syscall_now = thread.NO_SYSCALL;
}

/// `dispatch` with `trace_all`. Not inlined: its temporaries would be in
/// the frame of every system call.
noinline fn dispatchTracedAll(f: *arch.Frame) void {
    const number = f.rax;
    const args = [3]u64{ f.rdi, f.rsi, f.rdx };
    root.print("syscall: thread {d} call {d}(0x{x}, 0x{x}, 0x{x}) ...\n", .{ thread.id(), number, args[0], args[1], args[2] });
    dispatchCall(f);
    root.print("syscall: thread {d} call {d} = 0x{x}\n", .{ thread.id(), number, f.rax });
}

/// `dispatch` with `trace_errors`. Not inlined: its buffer would be in
/// the frame of every system call.
noinline fn dispatchTraced(f: *arch.Frame, number: u64) void {
    {
        const args = [4]u64{ f.rdi, f.rsi, f.rdx, f.r10 };
        dispatchCall(f);
        if (abi.isError(f.rax)) {
            // The path, for the calls that take one first or second.
            var path_buf: [96]u8 = undefined;
            const path_arg: ?u64 = switch (number) {
                Sys.open, Sys.stat, Sys.lstat, Sys.mkdir, Sys.rmdir, Sys.unlink, Sys.chdir, Sys.readlink => args[0],
                Sys.openat, Sys.newfstatat, Sys.mkdirat, Sys.unlinkat, Sys.readlinkat, Sys.statx => args[1],
                else => null,
            };
            const shown = if (path_arg) |a| path_buf[0 .. uaccess.copyStringFromUser(&path_buf, a) catch 0] else "";
            root.print("syscall: thread {d} call {d}(0x{x}, 0x{x}, 0x{x}, 0x{x}) failed: {d} {s}\n", .{ thread.id(), number, args[0], args[1], args[2], args[3], -%f.rax, shown });
        }
    }
}

/// Log every system call that fails, with its first four arguments and
/// the error number: what a program that gives up on something tried.
/// Off by default.
pub var trace_errors: bool = false;

/// Log every system call of every program, with its first three arguments
/// when it starts and its result when it returns (calls that wait show
/// where a program is stuck). For finding out what a program does; off
/// by default.
pub var trace_all: bool = false;

fn dispatchCall(f: *arch.Frame) void {
    dispatchOne(f);
    // A wait ended by the open file being taken back fails as Linux
    // fails a call on a device that went away (`revoke.zig`).
    f.rax = krevoke.callEnded(f.rax);
    // What it sent to ourselves was taken in by another CPU (TCP's
    // thread): it is in by the time the call returns, as when this one
    // takes it in (`stack.settleLoopback`).
    if (thread.current().loopback_handed) knet.settleLoopback();
}

fn dispatchOne(f: *arch.Frame) void {
    // It replaces every register, RAX included, with what the frame of
    // the signal handler that is returning says.
    if (f.rax == Sys.rt_sigreturn) {
        if (thread.current().process == null) {
            f.rax = err(.NOSYS);
            return;
        }
        return signal.sigreturn(f);
    }
    f.rax = switch (f.rax) {
        Sys.read => sysRead(f.rdi, f.rsi, f.rdx),
        Sys.write => sysWrite(f.rdi, f.rsi, f.rdx),
        Sys.open => sysOpenAt(CWD, f.rdi, f.rsi, f.rdx),
        // As Linux, `open` with these flags; glibc calls it for `creat` on
        // x86_64 (GNU tar for the archive it makes).
        Sys.creat => sysOpenAt(CWD, f.rdi, abi.O.CREAT | abi.O.WRONLY | abi.O.TRUNC, f.rsi),
        Sys.close => sysClose(f.rdi),
        Sys.sched_yield => sysSchedYield(),
        Sys.fstat => sysFstat(f.rdi, f.rsi),
        Sys.lseek => sysLseek(f.rdi, f.rsi, f.rdx),
        Sys.pread64 => sysPread(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.openat => sysOpenAt(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.fcntl => sysFcntl(f.rdi, f.rsi, f.rdx),
        Sys.newfstatat => sysNewfstatat(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.stat => sysNewfstatat(CWD, f.rdi, f.rsi, 0),
        Sys.lstat => sysNewfstatat(CWD, f.rdi, f.rsi, abi.AT_SYMLINK_NOFOLLOW),
        Sys.unlink => sysUnlink(CWD, f.rdi, 0),
        Sys.rmdir => sysUnlink(CWD, f.rdi, abi.AT_REMOVEDIR),
        Sys.unlinkat => sysUnlink(f.rdi, f.rsi, f.rdx),
        Sys.mkdir => sysMkdir(CWD, f.rdi, f.rsi),
        Sys.mkdirat => sysMkdir(f.rdi, f.rsi, f.rdx),
        Sys.rename => sysRename(CWD, f.rdi, CWD, f.rsi, 0),
        Sys.renameat => sysRename(f.rdi, f.rsi, f.rdx, f.r10, 0),
        Sys.renameat2 => sysRename(f.rdi, f.rsi, f.rdx, f.r10, f.r8),
        Sys.mknod => sysMknod(CWD, f.rdi, f.rsi, f.rdx),
        Sys.mknodat => sysMknod(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.fchmod => sysFchmod(f.rdi, f.rsi, false),
        Sys.chmod => sysChmod(CWD, f.rdi, f.rsi, 0),
        Sys.fchmodat => sysChmod(f.rdi, f.rsi, f.rdx, 0),
        Sys.fchmodat2 => sysChmod(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.umask => sysUmask(f.rdi),
        Sys.chown => sysChown(CWD, f.rdi, f.rsi, f.rdx, 0, true),
        Sys.lchown => sysChown(CWD, f.rdi, f.rsi, f.rdx, 0, false),
        Sys.fchownat => sysChown(f.rdi, f.rsi, f.rdx, f.r10, f.r8, true),
        Sys.fchown => sysFchown(f.rdi, f.rsi, f.rdx, false),
        Sys.pwrite64 => sysPwrite(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.readv => sysReadv(f.rdi, f.rsi, f.rdx),
        Sys.preadv => sysPreadv(f.rdi, f.rsi, f.rdx, f.r10, false),
        Sys.pwritev => sysPreadv(f.rdi, f.rsi, f.rdx, f.r10, true),
        Sys.preadv2 => sysPreadv2(f, false),
        Sys.pwritev2 => sysPreadv2(f, true),
        Sys.statx => sysStatx(f.rdi, f.rsi, f.rdx, f.r10, f.r8),
        Sys.truncate => sysTruncate(f.rdi, f.rsi),
        Sys.fsync => sysFsync(f.rdi, false),
        Sys.fdatasync => sysFsync(f.rdi, true),
        Sys.sync => sysSync(),
        Sys.syncfs => sysSyncfs(f.rdi),
        Sys.msync => sysMsync(f.rdi, f.rsi, f.rdx),
        Sys.ftruncate => sysFtruncate(f.rdi, f.rsi),
        // Sockets: `socket.zig` (IPv4, UDP, TCP, ICMP), `unix.zig`, `netlink.zig`.
        Sys.socket => sysSocket(f.rdi, f.rsi, f.rdx),
        Sys.bind => sysBind(f.rdi, f.rsi, f.rdx),
        Sys.socketpair => sysSocketPair(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.listen => sysListen(f.rdi, f.rsi),
        Sys.accept => sysAccept(f.rdi, f.rsi, f.rdx, 0),
        Sys.accept4 => sysAccept(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.connect => sysConnect(f.rdi, f.rsi, f.rdx),
        Sys.sendto => sysSendTo(f.rdi, f.rsi, f.rdx, f.r10, f.r8, f.r9),
        Sys.recvfrom => sysRecvFrom(f.rdi, f.rsi, f.rdx, f.r10, f.r8, f.r9),
        Sys.sendmsg => sysSendMsg(f.rdi, f.rsi, f.rdx),
        Sys.recvmsg => sysRecvMsg(f.rdi, f.rsi, f.rdx),
        Sys.sendmmsg => sysSendMMsg(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.recvmmsg => sysRecvMMsg(f.rdi, f.rsi, f.rdx, f.r10, f.r8),
        Sys.shutdown => sysShutdown(f.rdi, f.rsi),
        Sys.getsockname => sysSockName(f.rdi, f.rsi, f.rdx, false),
        Sys.getpeername => sysSockName(f.rdi, f.rsi, f.rdx, true),
        Sys.setsockopt => sysSetSockOpt(f.rdi, f.rsi, f.rdx, f.r10, f.r8),
        Sys.getsockopt => sysGetSockOpt(f.rdi, f.rsi, f.rdx, f.r10, f.r8),
        // Not offered yet; a runtime that wants one for mapping its
        // compiled code twice (writable here, executable there) maps it
        // once instead.
        Sys.memfd_create => sysMemfdCreate(f.rdi, f.rsi),
        Sys.access => sysAccess(CWD, f.rdi, f.rsi, 0),
        Sys.faccessat => sysAccess(f.rdi, f.rsi, f.rdx, 0),
        // Its flags: AT_EACCESS, AT_SYMLINK_NOFOLLOW, AT_EMPTY_PATH.
        Sys.faccessat2 => sysFaccessat2(f),
        Sys.readlink => sysReadlink(CWD, f.rdi, f.rsi, f.rdx),
        Sys.readlinkat => sysReadlink(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.getcwd => sysGetcwd(f.rdi, f.rsi),
        Sys.chdir => sysChdir(f.rdi),
        Sys.fchdir => sysFchdir(f.rdi),
        Sys.getdents64 => sysGetdents64(f.rdi, f.rsi, f.rdx),
        Sys.set_robust_list => sysSetRobustList(f.rdi, f.rsi),
        Sys.get_robust_list => sysGetRobustList(f.rdi, f.rsi, f.rdx),
        Sys.rseq => sysRseq(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.getcpu => sysGetcpu(f.rdi, f.rsi),
        Sys.eventfd => sysEventFd(f.rdi, 0),
        Sys.flock => sysFlock(f.rdi, f.rsi),
        Sys.rt_sigqueueinfo => sysSigQueueInfo(f.rdi, null, f.rsi, f.rdx),
        Sys.rt_tgsigqueueinfo => sysSigQueueInfo(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.rt_sigtimedwait => sysSigTimedWait(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.signalfd => sysSignalfd(f.rdi, f.rsi, f.rdx, 0),
        Sys.signalfd4 => sysSignalfd(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.eventfd2 => sysEventFd(f.rdi, f.rsi),
        Sys.timerfd_create => sysTimerfdCreate(f.rdi, f.rsi),
        Sys.timerfd_settime => sysTimerfdSettime(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.timerfd_gettime => sysTimerfdGettime(f.rdi, f.rsi),
        Sys.timer_create => sysTimerCreate(f.rdi, f.rsi, f.rdx),
        Sys.timer_settime => sysTimerSettime(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.timer_gettime => sysTimerGettime(f.rdi, f.rsi),
        Sys.timer_getoverrun => sysTimerGetoverrun(f.rdi),
        Sys.timer_delete => sysTimerDelete(f.rdi),
        Sys.shmget => kshm.sysGet(f.rdi, f.rsi, f.rdx),
        Sys.shmat => kshm.sysAttach(f.rdi, f.rsi, f.rdx),
        Sys.shmdt => kshm.sysDetach(f.rdi),
        Sys.shmctl => kshm.sysCtl(f.rdi, f.rsi, f.rdx),
        Sys.epoll_create => sysEpollCreateSized(f.rdi),
        Sys.epoll_create1 => sysEpollCreate(f.rdi),
        Sys.epoll_ctl => sysEpollCtl(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.epoll_wait => sysEpollPwait(f, false),
        Sys.epoll_pwait => sysEpollPwait(f, true),
        Sys.epoll_pwait2 => sysEpollPwait2(f),
        Sys.pipe => sysPipe(f.rdi, 0),
        Sys.pipe2 => sysPipe(f.rdi, f.rsi),
        Sys.dup => sysDup(f.rdi, 0, false),
        Sys.dup2 => sysDup2(f.rdi, f.rsi, false, false),
        Sys.dup3 => sysDup3(f.rdi, f.rsi, f.rdx),
        Sys.nanosleep => sysSleep(abi.CLOCK.MONOTONIC, false, f.rdi, f.rsi),
        Sys.getitimer => sysGetitimer(f.rdi, f.rsi),
        Sys.alarm => sysAlarm(f.rdi),
        Sys.setitimer => sysSetitimer(f.rdi, f.rsi, f.rdx),
        Sys.clock_nanosleep => sysClockNanosleep(f),
        Sys.clock_gettime => sysClockGetTime(f.rdi, f.rsi),
        Sys.clock_getres => sysClockGetRes(f.rdi, f.rsi),
        Sys.gettimeofday => sysGetTimeOfDay(f.rdi),
        Sys.getpid => sysGetpid(),
        Sys.clone => sysClone(f),
        Sys.fork => sysFork(f, false),
        Sys.vfork => sysFork(f, true),
        Sys.wait4 => sysWait4(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.waitid => sysWaitid(f.rdi, f.rsi, f.rdx, f.r10, f.r8),
        Sys.inotify_init => sysInotifyInit(0),
        Sys.inotify_init1 => sysInotifyInit(f.rdi),
        Sys.inotify_add_watch => sysInotifyAddWatch(f.rdi, f.rsi, f.rdx),
        Sys.inotify_rm_watch => sysInotifyRmWatch(f.rdi, f.rsi),
        Sys.symlink => sysSymlink(f.rdi, CWD, f.rsi),
        Sys.symlinkat => sysSymlink(f.rdi, f.rsi, f.rdx),
        Sys.link => sysLink(CWD, f.rdi, CWD, f.rsi, 0),
        Sys.linkat => sysLink(f.rdi, f.rsi, f.rdx, f.r10, f.r8),
        Sys.utimensat => sysUtimensat(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.fallocate => sysFallocate(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.fadvise64 => sysFadvise(f.rdi, f.r10),
        Sys.sync_file_range => sysSyncFileRange(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.setxattr, Sys.lsetxattr, Sys.fsetxattr, Sys.getxattr, Sys.lgetxattr, Sys.fgetxattr, Sys.listxattr, Sys.llistxattr, Sys.flistxattr, Sys.removexattr, Sys.lremovexattr, Sys.fremovexattr => sysXattr(f.rax, f),
        Sys.sendfile => sysSendfile(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.copy_file_range => sysCopyFileRange(f.rdi, f.rsi, f.rdx, f.r10, f.r8, f.r9),
        Sys.getrusage => sysGetrusage(f.rdi, f.rsi),
        Sys.times => sysTimes(f.rdi),
        Sys.getpriority => sysGetpriority(f.rdi, f.rsi),
        Sys.setpriority => sysSetpriority(f.rdi, f.rsi, f.rdx),
        Sys.execve => sysExecve(f, CWD, f.rdi, f.rsi, f.rdx),
        Sys.execveat => sysExecveat(f),
        Sys.getppid => sysGetppid(),
        Sys.myos_rights => sysRights(f.rdi, f.rsi),
        Sys.myos_net => sysNet(f.rdi, f.rsi),
        Sys.myos_ids => sysViewIds(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.myos_names => sysViewNames(f.rdi, f.rsi),
        Sys.myos_socket_net => sysSocketNet(f.rdi, f.rsi, f.rdx),
        Sys.myos_view => sysView(f.rdi, f.rsi),
        Sys.myos_view_move => sysViewMove(f.rdi, f.rsi),
        Sys.myos_profiles => sysProfiles(f.rdi, f.rsi),
        Sys.myos_revoke => sysRevoke(f.rdi),
        Sys.myos_end_session => sysEndSession(f.rdi),
        Sys.chroot => sysChroot(f.rdi),
        Sys.pivot_root => sysPivotRoot(f.rdi, f.rsi),
        Sys.clone3 => sysClone3(f),
        Sys.close_range => sysCloseRange(f.rdi, f.rsi, f.rdx),
        Sys.pidfd_open => sysPidfdOpen(f.rdi, f.rsi),
        Sys.pidfd_send_signal => sysPidfdSendSignal(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.sched_setaffinity => sysSchedSetAffinity(f.rdi, f.rsi, f.rdx),
        Sys.sched_getscheduler => sysSchedPolicy(.get_policy, f),
        Sys.sched_getparam => sysSchedPolicy(.get_param, f),
        Sys.sched_setscheduler => sysSchedPolicy(.set_policy, f),
        Sys.sched_setparam => sysSchedPolicy(.set_param, f),
        Sys.sched_get_priority_max, Sys.sched_get_priority_min => sysSchedPriorityRange(f.rdi),
        Sys.getsid => sysGetsid(f.rdi),
        Sys.setpgid, Sys.getpgid, Sys.getpgrp, Sys.setsid => sysGroups(f.rax, f.rdi, f.rsi),
        Sys.time => sysTime(f.rdi),
        Sys.futex => sysFutex(f),
        Sys.sched_getaffinity => sysSchedGetAffinityChecked(f.rdi, f.rsi, f.rdx),
        Sys.getrandom => sysGetRandomFlags(f.rdi, f.rsi, f.rdx),
        Sys.uname => sysUname(f.rdi),
        Sys.prlimit64 => sysPrlimit(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.getrlimit => sysPrlimit(0, f.rdi, 0, f.rsi),
        Sys.setrlimit => sysPrlimit(0, f.rdi, f.rsi, 0),
        Sys.prctl => sysPrctl(f.rdi, f.rsi, f.rdx, f.r10, f.r8),
        Sys.membarrier => sysMembarrier(f.rdi, f.rsi),
        Sys.sysinfo => sysSysinfo(f.rdi),
        Sys.get_mempolicy => sysGetMempolicy(f.rdi, f.rsi, f.rdx, f.r8),
        Sys.mremap => memory(.mremap, f),
        Sys.statfs => sysStatfs(f.rdi, f.rsi),
        Sys.fstatfs => sysFstatfs(f.rdi, f.rsi),
        Sys.mount => mountCall(f.rdi, f.rsi, f.rdx, f.r10, f.r8),
        Sys.umount2 => sysUmount2(f.rdi, f.rsi),
        Sys.unshare => sysUnshare(f.rdi),
        Sys.reboot => sysReboot(f.rdi, f.rsi, f.rdx, f.r10),
        // Who the calling thread is (`cred.zig`): Linux's credentials,
        // each thread's own, changed by Linux's rules and enforced; and
        // within what the view allows besides (`viewids.zig`).
        Sys.getuid => idNow(.uid, proc.Cred.REAL),
        Sys.geteuid => idNow(.uid, proc.Cred.EFFECTIVE),
        Sys.getgid => idNow(.gid, proc.Cred.REAL),
        Sys.getegid => idNow(.gid, proc.Cred.EFFECTIVE),
        Sys.getgroups => sysGetgroups(f.rdi, f.rsi),
        Sys.getresuid => sysGetres(f.rdi, f.rsi, f.rdx, .uid),
        Sys.getresgid => sysGetres(f.rdi, f.rsi, f.rdx, .gid),
        Sys.setuid => sysSetid(.uid, .set, f.rdi, NONE, NONE),
        Sys.setgid => sysSetid(.gid, .set, f.rdi, NONE, NONE),
        Sys.setreuid => sysSetid(.uid, .re, f.rdi, f.rsi, NONE),
        Sys.setregid => sysSetid(.gid, .re, f.rdi, f.rsi, NONE),
        Sys.setresuid => sysSetid(.uid, .res, f.rdi, f.rsi, f.rdx),
        Sys.setresgid => sysSetid(.gid, .res, f.rdi, f.rsi, f.rdx),
        Sys.setgroups => sysSetgroups(f.rdi, f.rsi),
        Sys.setfsuid => sysSetfs(.uid, f.rdi),
        Sys.setfsgid => sysSetfs(.gid, f.rdi),
        Sys.capget => sysCapget(f.rdi, f.rsi),
        Sys.capset => sysCapset(f.rdi, f.rsi),
        Sys.mlock => sysMlock(f.rdi, f.rsi, 0, true),
        Sys.mlock2 => sysMlock(f.rdi, f.rsi, f.rdx, true),
        Sys.munlock => sysMlock(f.rdi, f.rsi, 0, false),
        Sys.sethostname => sysSetUtsName(.host, f.rdi, f.rsi),
        Sys.setdomainname => sysSetUtsName(.domain, f.rdi, f.rsi),
        Sys.kill => sysKill(f.rdi, f.rsi),
        Sys.tgkill => sysTgkill(f.rdi, f.rsi, f.rdx),
        Sys.tkill => sysTkill(f.rdi, f.rsi),
        Sys.rt_sigpending => sysSigPending(f.rdi, f.rsi),
        Sys.rt_sigsuspend => sysSigSuspend(f.rdi, f.rsi),
        Sys.pause => sysSigSuspend(0, abi.SIGSET_SIZE),
        Sys.poll => sysPoll(f.rdi, f.rsi, f.rdx),
        Sys.ppoll => sysPpoll(f),
        Sys.select => sysSelect(f),
        Sys.pselect6 => sysPselect6(f),
        Sys.rt_sigaction => sysSigAction(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.rt_sigprocmask => sysSigProcMask(f.rdi, f.rsi, f.rdx, f.r10),
        Sys.sigaltstack => sysSigAltStack(f.rdi, f.rsi),
        Sys.mmap => memory(.mmap, f),
        Sys.mprotect => memory(.mprotect, f),
        Sys.munmap => memory(.munmap, f),
        Sys.brk => memory(.brk, f),
        Sys.madvise => memory(.madvise, f),
        Sys.ioctl => sysIoctl(f.rdi, f.rsi, f.rdx),
        Sys.writev => sysWritev(f.rdi, f.rsi, f.rdx),
        Sys.arch_prctl => sysArchPrctl(f.rdi, f.rsi),
        Sys.set_tid_address => sysSetTidAddress(f.rdi),
        Sys.exit => proc.exitThread(abi.exitStatus(f.rdi)),
        Sys.exit_group => proc.exit(abi.exitStatus(f.rdi)),
        Sys.gettid => thread.id(),
        else => unknown(f.rax),
    };
}

// The calls of `dispatchCall` that are more than a call with the frame's
// registers: each a function of its own, so that its temporaries are in
// its own frame, not in `dispatchCall`'s, which is on the stack of every
// system call (in a Debug build each arm of the switch keeps its own).

fn sysSchedYield() u64 {
    thread.yieldIfWaiting();
    return 0;
}

/// `preadv2` and `pwritev2`: no flags (`EOPNOTSUPP`); an offset of -1 is
/// the file's position.
fn sysPreadv2(f: *const arch.Frame, write: bool) u64 {
    if (f.r9 != 0) return err(.OPNOTSUPP);
    if (f.r10 == std.math.maxInt(u64)) return if (write) sysWritev(f.rdi, f.rsi, f.rdx) else sysReadv(f.rdi, f.rsi, f.rdx);
    return sysPreadv(f.rdi, f.rsi, f.rdx, f.r10, write);
}

fn sysSyncfs(fd: u64) u64 {
    return if (isOpen(fd)) sysSync() else err(.BADF);
}

fn sysFaccessat2(f: *const arch.Frame) u64 {
    if (f.r10 & ~@as(u64, AT_EACCESS | abi.AT_SYMLINK_NOFOLLOW | abi.AT_EMPTY_PATH) != 0) return err(.INVAL);
    return sysAccess(f.rdi, f.rsi, f.rdx, f.r10);
}

/// `epoll_create`: its size must be positive, and means nothing else.
fn sysEpollCreateSized(size: u64) u64 {
    if (@as(i32, @truncate(@as(i64, @bitCast(size)))) <= 0) return err(.INVAL);
    return sysEpollCreate(0);
}

/// `epoll_wait`, and `epoll_pwait` with its mask.
fn sysEpollPwait(f: *const arch.Frame, with_mask: bool) u64 {
    const ms: i32 = @truncate(@as(i64, @bitCast(f.r10)));
    return sysEpollWait(f.rdi, f.rsi, f.rdx, if (ms < 0) -1 else @as(i64, ms) * std.time.ns_per_ms, if (with_mask) f.r8 else 0, if (with_mask) f.r9 else 0);
}

/// `epoll_pwait2`: the timeout as a timespec, or null for ever.
fn sysEpollPwait2(f: *const arch.Frame) u64 {
    var ns: i64 = -1;
    if (f.r10 != 0) {
        const ts = fromUser(abi.TimeSpec, f.r10) orelse return err(.FAULT);
        if (ts.sec < 0 or ts.nsec < 0 or ts.nsec >= 1_000_000_000) return err(.INVAL);
        ns = @min(ts.sec, 1 << 33) * 1_000_000_000 + ts.nsec;
    }
    return sysEpollWait(f.rdi, f.rsi, f.rdx, ns, f.r8, f.r9);
}

fn sysDup3(old: u64, new: u64, flags: u64) u64 {
    if (flags & ~@as(u64, abi.O.CLOEXEC) != 0) return err(.INVAL);
    return sysDup2(old, new, true, flags & abi.O.CLOEXEC != 0);
}

fn sysClockNanosleep(f: *const arch.Frame) u64 {
    return sysSleep(f.rdi, f.rsi & 1 != 0, f.rdx, f.r10);
}

fn sysGetpid() u64 {
    return if (thread.current().process) |p| p.pid else err(.NOSYS);
}

fn sysGetppid() u64 {
    return if (thread.current().process) |me| proc.parentPid(me) else err(.NOSYS);
}

/// `fork`, and `vfork`: a copy of the process (sharing its memory, the
/// caller waiting until the child execs or exits, for `vfork`).
fn sysFork(f: *arch.Frame, shared: bool) u64 {
    const flags: u64 = if (shared) proc.CLONE.VM | proc.CLONE.VFORK else 0;
    return newProcess(f, .{ .flags = flags, .stack = 0, .parent_tid = 0, .child_tid = 0, .tls = 0 }, abi.SIGCHLD, 0);
}

fn sysExecveat(f: *arch.Frame) u64 {
    if (f.r8 != 0) return err(.INVAL);
    return sysExecve(f, f.rdi, f.rsi, f.rdx, f.r10);
}

/// `setpgid`, `getpgid`, `getpgrp` and `setsid`.
fn sysGroups(number: u64, a: u64, b: u64) u64 {
    if (thread.current().process == null) return err(.NOSYS);
    return switch (number) {
        Sys.setpgid => sysSetpgid(a, b),
        Sys.getpgid => proc.groupOf(a, .group) orelse err(.SRCH),
        Sys.getpgrp => proc.groupOf(0, .group).?,
        Sys.setsid => proc.newSession() catch err(.PERM),
        else => unreachable,
    };
}

fn sysSchedGetAffinityChecked(pid: u64, len: u64, mask: u64) u64 {
    const me = thread.current().process orelse return err(.NOSYS);
    if (pid == 0 or proc.hasThread(me, pid)) return sysSchedGetAffinity(me, pid, len, mask);
    // As Linux allows, and another process's `taskset -p` needs: a task
    // of another process, found by its ID (a process by its ID, its
    // first thread's). Setting stays the caller's own.
    const target = proc.findRetained(pid) orelse return err(.SRCH);
    defer proc.release(target);
    return sysSchedGetAffinity(target, pid, len, mask);
}

/// `getrandom`: GRND_NONBLOCK, GRND_RANDOM, GRND_INSECURE: the generator
/// never blocks, so they change nothing.
fn sysGetRandomFlags(buf: u64, len: u64, flags: u64) u64 {
    if (flags & ~@as(u64, 7) != 0) return err(.INVAL);
    return sysGetRandom(buf, len);
}

fn sysTkill(tid: u64, sig: u64) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    return sysTgkill(p.pid, tid, sig);
}

/// Set to have every call the kernel does not know logged, with the
/// program that made it: how to find out what a new program still needs.
/// Off by default: a program probing for what exists makes many.
pub var trace_unknown: bool = false;

fn unknown(number: u64) u64 {
    if (trace_unknown) {
        const name = if (thread.current().process) |p| p.name else "kernel";
        root.print("syscall trace: {s} (thread {d}) made unknown call {d}\n", .{ name, thread.id(), number });
    }
    return err(.NOSYS);
}

/// A syscall is about to return to a state the CPU cannot return to (a
/// return address outside user space, say): report it and kill the process,
/// as a fault at that address would.
pub fn badReturn(f: *const arch.Frame) noreturn {
    const p = thread.current().process.?;
    root.print("\n*** thread {d} ({s}): invalid return state after syscall, killed\n", .{ thread.id(), p.name });
    root.print("RIP=0x{x} RSP=0x{x} RFLAGS=0x{x} CS=0x{x} SS=0x{x}\n", .{ f.rip, f.rsp, f.rflags, f.cs, f.ss });
    proc.exitForFault(abi.SIGSEGV);
}

/// Enable the `syscall` instruction, which the arch layer routes to
/// `dispatch`. Called once during boot.
pub fn init() void {
    vfs.last_stat = lastStat;
    arch.init();
}
