//! `/test/abstract`: views and Unix-domain sockets with abstract names
//! (`unix.zig`, `view.reaches`). A process with a view reaches only the
//! abstract names bound in that view or in one narrowed from it; any
//! other is not there for it (`ECONNREFUSED`, as for a name nobody has),
//! by `connect` of either kind of socket and by `sendto`. Checked in a
//! child whose view a second thread narrowed (so every thread has it), in
//! another thread of it, in its child, after `execve` (this program run
//! again), and against two grandchildren that narrowed their views apart:
//! the wider view reaches what the narrower bound, never the other way,
//! and a sibling's equal view is not the same view. The parent, with no
//! view, reaches all. Exits with 0, or with the number of the first
//! failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;

const CLONE_VM = 0x100;
const CLONE_FS = 0x200;
const CLONE_FILES = 0x400;
const CLONE_SIGHAND = 0x800;
const CLONE_THREAD = 0x10000;
const CLONE_CHILD_CLEARTID = 0x200000;

// clone_raw(flags: rdi, stack: rsi, ptid: rdx, ctid: rcx, tls: r8) -> tid.
// The new thread finds its argument and its function at the top of its
// stack, calls the function, and exits (itself only) with what it returns.
comptime {
    asm (
        \\.section .text
        \\.global abstract_clone_raw
        \\.type abstract_clone_raw, @function
        \\abstract_clone_raw:
        \\  mov %rcx, %r10
        \\  mov $56, %eax
        \\  syscall
        \\  test %rax, %rax
        \\  jnz 1f
        \\  pop %rdi
        \\  pop %rax
        \\  call *%rax
        \\  mov %eax, %edi
        \\  mov $60, %eax
        \\  syscall
        \\  ud2
        \\1:
        \\  ret
    );
}
extern fn abstract_clone_raw(flags: u64, stack: u64, ptid: u64, ctid: u64, tls: u64) callconv(.c) u64;

const STACK_SIZE = 64 * 1024;

/// Run `func(arg)` on a thread of this process and wait for it; what it
/// left in `thread_result`.
fn onThread(func: *const fn (usize) callconv(.c) u32, arg: usize) u32 {
    const stack = lib.mmap(0, STACK_SIZE, abi.PROT.READ | abi.PROT.WRITE, abi.MAP.STACK);
    expect(!lib.isError(stack), 90);
    const top: [*]u64 = @ptrFromInt(stack + STACK_SIZE);
    (top - 1)[0] = @intFromPtr(func);
    (top - 2)[0] = arg;
    var tid: std.atomic.Value(u32) = .init(1);
    thread_result.store(0xFFFF, .release);
    const flags = CLONE_VM | CLONE_FS | CLONE_FILES | CLONE_SIGHAND | CLONE_THREAD | CLONE_CHILD_CLEARTID;
    const rc = abstract_clone_raw(flags, @intFromPtr(top - 2), 0, @intFromPtr(&tid), 0);
    expect(!lib.isError(rc), 91);
    // Until the kernel clears `tid` as the thread exits.
    while (tid.load(.acquire) != 0) {
        _ = lib.syscall6(Sys.futex, @intFromPtr(&tid), abi.FUTEX.WAIT, 1, 0, 0, 0);
    }
    _ = lib.munmap(stack, STACK_SIZE);
    return thread_result.load(.acquire);
}

var thread_result: std.atomic.Value(u32) = .init(0);

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn wait(pid: u64) i32 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
    return status;
}

/// The exit status of a child as a check number: its own, or `signal`
/// for one a signal ended.
fn statusOf(status: i32, signal: u64) u64 {
    return if (status & 0x7F == 0) @intCast((status >> 8) & 0xFF) else signal;
}

/// `myos_view` with these paths.
fn view(paths: []const [*:0]const u8) u64 {
    return lib.syscall(Sys.myos_view, @intFromPtr(paths.ptr), paths.len, 0);
}

/// An abstract name: a NUL, then `text` (no NUL after it: every byte
/// counts), as a `sockaddr_un` and its length.
const Name = struct {
    addr: abi.SockaddrUn = .{},
    len: u64 = 0,

    fn of(bytes: []const u8) Name {
        var n: Name = .{};
        n.addr.path[0] = 0;
        @memcpy(n.addr.path[1..][0..bytes.len], bytes);
        n.len = 2 + 1 + bytes.len;
        return n;
    }
};

fn socket(kind: u64) u64 {
    const fd = lib.syscall(Sys.socket, abi.AF.UNIX, kind, 0);
    expect(!lib.isError(fd), 92);
    return fd;
}

fn bind(fd: u64, n: *const Name) u64 {
    return lib.syscall(Sys.bind, fd, @intFromPtr(&n.addr), n.len);
}

/// A stream socket listening on `n` (whose `accept` does not wait); or
/// the error.
fn listener(n: *const Name) u64 {
    const fd = socket(abi.SOCK.STREAM | abi.SOCK.NONBLOCK);
    const rc = bind(fd, n);
    if (lib.isError(rc)) {
        _ = lib.close(fd);
        return rc;
    }
    expect(lib.syscall(Sys.listen, fd, 8, 0) == 0, 93);
    return fd;
}

/// `connect` of a new stream socket to `n`: 0 or the error.
fn connectStream(n: *const Name) u64 {
    const fd = socket(abi.SOCK.STREAM);
    defer _ = lib.close(fd);
    return lib.syscall(Sys.connect, fd, @intFromPtr(&n.addr), n.len);
}

/// `connect` of a new datagram socket to `n`: 0 or the error.
fn connectDgram(n: *const Name) u64 {
    const fd = socket(abi.SOCK.DGRAM);
    defer _ = lib.close(fd);
    return lib.syscall(Sys.connect, fd, @intFromPtr(&n.addr), n.len);
}

/// `sendto` of one byte from a new datagram socket to `n`.
fn sendTo(n: *const Name) u64 {
    const fd = socket(abi.SOCK.DGRAM);
    defer _ = lib.close(fd);
    const byte: u8 = 'x';
    return lib.syscall6(Sys.sendto, fd, @intFromPtr(&byte), 1, abi.MSG.DONTWAIT, @intFromPtr(&n.addr), n.len);
}

/// Accept what came to `fd` (a connection made by a check), so that its
/// queue does not fill.
fn drain(fd: u64) void {
    while (true) {
        const c = lib.syscall6(Sys.accept4, fd, 0, 0, 0, 0, 0);
        if (lib.isError(c)) return;
        _ = lib.close(c);
    }
}

var names_buf: [10][48]u8 = undefined;

/// The text of name `i`, with a NUL after it (for `execve`'s arguments;
/// the name itself has none).
fn text(i: usize, comptime fmt: []const u8, args: anytype) []const u8 {
    const t = std.fmt.bufPrint(names_buf[i][0 .. names_buf[i].len - 1], fmt, args) catch unreachable;
    names_buf[i][t.len] = 0;
    return t;
}

var outer: Name = .{};
var outer_dg: Name = .{};
var inner: Name = .{};
var deep: Name = .{};

fn narrowOnThread(_: usize) callconv(.c) u32 {
    const rc = view(&.{ "/test", "/tmp" });
    thread_result.store(@truncate(rc), .release);
    return 0;
}

fn reachOnThread(_: usize) callconv(.c) u32 {
    const r: u32 = if (connectStream(&inner) != 0) 1 else if (connectStream(&outer) != lib.err(.CONNREFUSED)) 2 else 0;
    thread_result.store(r, .release);
    return 0;
}

pub fn main() noreturn {
    const args = lib.argv();
    if (args.len == 4 and std.mem.eql(u8, std.mem.span(args[1]), "exec-check")) execCheck(std.mem.span(args[2]), std.mem.span(args[3]));
    const pid = lib.syscall(Sys.getpid, 0, 0, 0);
    outer = .of(text(0, "myos-abstract-outer-{d}", .{pid}));
    outer_dg = .of(text(1, "myos-abstract-outer-dg-{d}", .{pid}));
    inner = .of(text(2, "myos-abstract-inner-{d}", .{pid}));
    deep = .of(text(3, "myos-abstract-deep-{d}", .{pid}));

    // Bound with no view: every process without one reaches them.
    const outer_fd = listener(&outer);
    expect(!lib.isError(outer_fd), 1);
    const outer_dg_fd = socket(abi.SOCK.DGRAM);
    expect(bind(outer_dg_fd, &outer_dg) == 0, 2);
    expect(connectStream(&outer) == 0 and sendTo(&outer_dg) == 1, 3);

    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) narrowed();
    const status = wait(child);
    expect(status == 0, statusOf(status, 30));

    // A child whose view lists the names it may bind.
    const named = lib.syscall(Sys.fork, 0, 0, 0);
    if (named == 0) namesListed(pid);
    const named_status = wait(named);
    expect(named_status == 0, statusOf(named_status, 31));

    // The parent, with no view, still reaches its own.
    expect(connectStream(&outer) == 0 and sendTo(&outer_dg) == 1, 4);
    _ = lib.close(outer_fd);
    _ = lib.close(outer_dg_fd);
    // Gone with their sockets.
    expect(connectStream(&outer) == lib.err(.CONNREFUSED), 5);
    lib.exit(0);
}

/// `myos_names` with these beginnings of names.
fn names(list: []const abi.IoVec) u64 {
    return lib.syscall(Sys.myos_names, @intFromPtr(list.ptr), list.len, 0);
}

fn iov(bytes: []const u8) abi.IoVec {
    return .{ .base = @intFromPtr(bytes.ptr), .len = bytes.len };
}

/// A child told which abstract names it may bind (`myos_names`): those
/// that begin with one of two prefixes. It binds such names; any other
/// is `EACCES`, also one that is taken outside (it is not told that);
/// one taken among its own is `EADDRINUSE` as ever. The list can be made
/// shorter, never longer; with none, no abstract name can be bound.
fn namesListed(pid: u64) noreturn {
    const mine = text(4, "myos-abstract-mine-{d}-", .{pid});
    const other = text(5, "myos-abstract-other-{d}", .{pid});
    expect(names(&.{ iov(mine), iov(other) }) == 0, 70);
    var a: Name = .of(text(6, "myos-abstract-mine-{d}-a", .{pid}));
    const a_fd = listener(&a);
    expect(!lib.isError(a_fd), 71);
    var whole: Name = .of(other); // the prefix itself is a name
    const whole_fd = socket(abi.SOCK.DGRAM);
    expect(bind(whole_fd, &whole) == 0, 72);
    const fd = socket(abi.SOCK.STREAM);
    var free: Name = .of(text(7, "myos-abstract-free-{d}", .{pid}));
    expect(bind(fd, &free) == lib.err(.ACCES), 73);
    expect(bind(fd, &outer) == lib.err(.ACCES), 74); // bound by the parent: not said
    expect(bind(fd, &a) == lib.err(.ADDRINUSE), 75);
    // A child has the list too.
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        const s = socket(abi.SOCK.STREAM);
        expect(bind(s, &free) == lib.err(.ACCES), 76);
        var b: Name = .of(text(8, "myos-abstract-mine-{d}-b", .{pid}));
        expect(bind(s, &b) == 0, 77);
        lib.exit(0);
    }
    const status = wait(child);
    expect(status == 0, statusOf(status, 78));
    // Never longer: a shorter prefix, another name, more than 16, one
    // longer than a name can be.
    expect(names(&.{iov("myos-abstract-")}) == lib.err(.PERM), 79);
    expect(names(&.{ iov(mine), iov(free.addr.path[1..20]) }) == lib.err(.PERM), 80);
    const many: [17]abi.IoVec = @splat(iov(mine));
    expect(names(&many) == lib.err(.INVAL), 81);
    const long: [108]u8 = @splat('x');
    expect(names(&.{iov(&long)}) == lib.err(.INVAL), 82);
    // Shorter: one name under the first prefix only.
    expect(names(&.{iov(a.addr.path[1 .. a.len - 2])}) == 0, 83);
    var b: Name = .of(text(8, "myos-abstract-mine-{d}-b2", .{pid}));
    expect(bind(fd, &b) == lib.err(.ACCES), 84);
    var a2: Name = .of(text(9, "myos-abstract-mine-{d}-a2", .{pid}));
    expect(bind(fd, &a2) == 0, 85);
    // None: no abstract name at all.
    expect(names(&.{}) == 0, 86);
    const last = socket(abi.SOCK.STREAM);
    var a3: Name = .of(text(8, "myos-abstract-mine-{d}-a3", .{pid}));
    expect(bind(last, &a3) == lib.err(.ACCES), 87);
    expect(names(&.{iov(mine)}) == lib.err(.PERM), 88); // and never any again
    lib.exit(0);
}

/// The child: its view narrowed by another of its threads.
fn narrowed() noreturn {
    const r10 = onThread(narrowOnThread, 0);
    if (r10 != 0) lib.print("abstract: thread said {d}\n", .{r10});
    expect(r10 == 0, 10);
    // What the parent bound with no view: not there, for every kind of
    // reach, from this thread too.
    expect(connectStream(&outer) == lib.err(.CONNREFUSED), 11);
    expect(connectDgram(&outer_dg) == lib.err(.CONNREFUSED), 12);
    expect(sendTo(&outer_dg) == lib.err(.CONNREFUSED), 13);
    // The names are one space still: the parent's is taken.
    const taken = socket(abi.SOCK.STREAM);
    expect(bind(taken, &outer) == lib.err(.ADDRINUSE), 14);
    _ = lib.close(taken);
    // A name bound in this view: reached from here, from another thread,
    // from a child, and from the program run again by `execve`.
    const inner_fd = listener(&inner);
    expect(!lib.isError(inner_fd), 15);
    expect(connectStream(&inner) == 0, 16);
    expect(onThread(reachOnThread, 0) == 0, 17);
    drain(inner_fd);
    const same = lib.syscall(Sys.fork, 0, 0, 0);
    if (same == 0) {
        expect(connectStream(&inner) == 0, 18);
        expect(connectStream(&outer) == lib.err(.CONNREFUSED), 19);
        lib.exit(0);
    }
    var status = wait(same);
    expect(status == 0, statusOf(status, 20));
    drain(inner_fd);
    const argv = [_:null]?[*:0]const u8{ "abstract", "exec-check", @ptrCast(&names_buf[0]), @ptrCast(&names_buf[2]) };
    expect(lib.runArgs("/test/abstract", &argv, null) == 0, 21);
    drain(inner_fd);

    // Two grandchildren narrow their views apart, to the same paths. The
    // first binds `deep`; this wider view reaches it, the second's
    // (an equal view, not the same one) does not, and neither reaches
    // what this view bound.
    var ready: [2]i32 = undefined;
    var done: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&ready), 0, 0) == 0 and lib.syscall(Sys.pipe2, @intFromPtr(&done), 0, 0) == 0, 22);
    var byte: [1]u8 = undefined;
    const first = lib.syscall(Sys.fork, 0, 0, 0);
    if (first == 0) {
        expect(view(&.{"/test"}) == 0, 40);
        const deep_fd = listener(&deep);
        expect(!lib.isError(deep_fd), 41);
        expect(connectStream(&deep) == 0, 42);
        expect(connectStream(&inner) == lib.err(.CONNREFUSED), 43);
        _ = lib.syscall(Sys.write, @intCast(ready[1]), @intFromPtr("r"), 1);
        _ = lib.read(@intCast(done[0]), &byte); // until the checks are made
        lib.exit(0);
    }
    expect(lib.read(@intCast(ready[0]), &byte) == 1, 23);
    expect(connectStream(&deep) == 0, 24);
    const second = lib.syscall(Sys.fork, 0, 0, 0);
    if (second == 0) {
        expect(view(&.{"/test"}) == 0, 50);
        expect(connectStream(&deep) == lib.err(.CONNREFUSED), 51);
        expect(connectStream(&inner) == lib.err(.CONNREFUSED), 52);
        expect(connectStream(&outer) == lib.err(.CONNREFUSED), 53);
        lib.exit(0);
    }
    status = wait(second);
    expect(status == 0, statusOf(status, 25));
    _ = lib.syscall(Sys.write, @intCast(done[1]), @intFromPtr("d"), 1);
    status = wait(first);
    expect(status == 0, statusOf(status, 26));
    _ = lib.close(inner_fd);
    lib.exit(0);
}

/// `/test/abstract exec-check <outer> <inner>`: run through `execve` by
/// the narrowed child; the view is kept.
fn execCheck(outer_text: []const u8, inner_text: []const u8) noreturn {
    const o: Name = .of(outer_text);
    const i: Name = .of(inner_text);
    expect(connectStream(&o) == lib.err(.CONNREFUSED), 60);
    expect(connectStream(&i) == 0, 61);
    lib.exit(0);
}
