//! `/test/profiles`: profiles applied by the kernel at `execve`
//! (`profiles.zig`, `profile_apply.zig`), from ring 3, the parent user 0.
//! It mounts memory filesystems at `/home` (with homes for users 1000
//! and 1001), at `/usr/lib/myos/boot` (a directory of the system's tree
//! that anyone may write, mode 0777) and at `/etc/myos/profiles`, loads
//! tables of its own (`myos_profiles`), and runs copies of itself in
//! `/tmp/prof` under them, each told by its first argument what to look
//! at:
//!
//! - A person's program with no profile (user 1000, the default): it
//!   cannot make a file in the directory under `/usr` that anyone may
//!   write (`EROFS`) nor see the world-readable file in another's home
//!   (`ENOENT`), and changes its own home and `/tmp`. With an empty table
//!   (profiles off) it can do both, as Linux's permissions let it. User
//!   0's program is not narrowed.
//! - A program with a profile of files and one port: it reaches them and
//!   is refused the rest (another port `EACCES`, other files `ENOENT`,
//!   files it may only read `EROFS`), run by user 0 and by user 1000.
//!   With a profile that takes the network away it cannot connect.
//! - A program that reads a person's keys and sends them out: with
//!   profiles off it does, as on Linux; with its profile both steps are
//!   refused.
//! - A script with a profile of its own gets it; one with none gets its
//!   interpreter's.
//! - A profile changed and loaded again: a program running keeps the old
//!   one, one started after gets the new.
//! - A profile's `limit gpu`: its program is refused a dumb buffer past
//!   it (`ENOMEM`) and given one within it, and the test itself, with no
//!   profile, is given the larger buffer after. Skipped without a card.
//! - Only user 0 loads a table (`EPERM`); a table that is not one is
//!   refused whole (`EINVAL`) and the one loaded stays; the loader
//!   (`/usr/lib/myos/profiles`) leaves out a wrong file, says so (status
//!   2), and loads the rest.
//!
//! With `ready-setup`, `exec PATH ARGS...` and `ready-done` the kernel's
//! test runs the fixtures' .NET, Go and C programs under the ready
//! profiles: profile files that use them, loaded by the loader; each
//! program started through `execve`; all taken away after.
//!
//! Exits with 0, or with the number of the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;
const table = @import("profile_table");
const drm_uapi = @import("drm_uapi");

const SYS_PROFILES: u64 = 1031;
const LOOPBACK = [4]u8{ 127, 0, 0, 1 };
const NONE: u64 = 0xFFFF_FFFF;
const LOADER = "/usr/lib/myos/profiles";
/// A file of the system's tree that exists in every image: the loader.
const IN_USR = "/usr/lib/myos/profiles";

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn openFlags(path: [*:0]const u8, flags: u64) u64 {
    return lib.syscall6(Sys.openat, @bitCast(@as(i64, abi.AT_FDCWD)), @intFromPtr(path), flags | abi.O.CLOEXEC, 0o644, 0, 0);
}

/// 0 if `path` opens for reading, else the error.
fn opens(path: [*:0]const u8) u64 {
    const fd = lib.open(path);
    if (lib.isError(fd)) return fd;
    _ = lib.close(fd);
    return 0;
}

/// 0 if a file can be made at `path` (it is removed again), else the error.
fn makes(path: [*:0]const u8) u64 {
    const fd = openFlags(path, abi.O.WRONLY | abi.O.CREAT | abi.O.TRUNC);
    if (lib.isError(fd)) return fd;
    _ = lib.close(fd);
    _ = lib.syscall(Sys.unlink, @intFromPtr(path), 0, 0);
    return 0;
}

fn writeFile(path: [*:0]const u8, data: []const u8, mode: u64, check: u64) void {
    const fd = openFlags(path, abi.O.WRONLY | abi.O.CREAT | abi.O.TRUNC);
    expect(!lib.isError(fd), check);
    defer _ = lib.close(fd);
    expect(lib.syscall(Sys.write, fd, @intFromPtr(data.ptr), data.len) == data.len, check);
    expect(lib.syscall(Sys.chmod, @intFromPtr(path), mode, 0) == 0, check);
}

fn copy(from: [*:0]const u8, to: [*:0]const u8, check: u64) void {
    const in = lib.open(from);
    expect(!lib.isError(in), check);
    defer _ = lib.close(in);
    const out = openFlags(to, abi.O.WRONLY | abi.O.CREAT | abi.O.TRUNC);
    expect(!lib.isError(out), check);
    defer _ = lib.close(out);
    while (true) {
        const n = lib.syscall6(Sys.copy_file_range, in, 0, out, 0, 1 << 20, 0);
        expect(!lib.isError(n), check);
        if (n == 0) break;
    }
    expect(lib.syscall(Sys.chmod, @intFromPtr(to), 0o755, 0) == 0, check);
}

fn mkdir(path: [*:0]const u8, mode: u64, uid: u64) u64 {
    const rc = lib.syscall(Sys.mkdir, @intFromPtr(path), mode, 0);
    if (lib.isError(rc) and rc != lib.err(.EXIST)) return rc;
    _ = lib.syscall(Sys.chmod, @intFromPtr(path), mode, 0);
    return lib.syscall(Sys.chown, @intFromPtr(path), uid, uid);
}

fn mountTmpfs(at: [*:0]const u8) u64 {
    return lib.syscall6(Sys.mount, @intFromPtr("tmpfs"), @intFromPtr(at), @intFromPtr("tmpfs"), 0, 0, 0);
}

fn umount(at: [*:0]const u8) void {
    _ = lib.syscall(Sys.umount2, @intFromPtr(at), 0, 0);
}

fn load(bytes: []const u8) u64 {
    return lib.syscall(SYS_PROFILES, @intFromPtr(bytes.ptr), bytes.len, 0);
}

fn loadEmpty() void {
    var buf: [8]u8 = undefined;
    const w = table.Writer.init(&buf);
    expect(load(w.bytes()) == 0, 199);
}

fn sockaddr(addr: [4]u8, port: u16) abi.SockaddrIn {
    var a: abi.SockaddrIn = .{ .addr = addr };
    std.mem.writeInt(u16, &a.port, port, .big);
    return a;
}

/// 0 if a TCP connection to the loopback address at `port` is made, else
/// the error; the socket in `fd`.
fn connect(port: u16, fd: *u64) u64 {
    fd.* = lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.STREAM, 0);
    if (lib.isError(fd.*)) return fd.*;
    const a = sockaddr(LOOPBACK, port);
    return lib.syscall(Sys.connect, fd.*, @intFromPtr(&a), @sizeOf(abi.SockaddrIn));
}

fn listener() struct { fd: u64, port: u16 } {
    const fd = lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.STREAM, 0);
    const a = sockaddr(LOOPBACK, 0);
    expect(lib.syscall(Sys.bind, fd, @intFromPtr(&a), @sizeOf(abi.SockaddrIn)) == 0 and lib.syscall(Sys.listen, fd, 8, 0) == 0, 198);
    var got: abi.SockaddrIn = .{};
    var len: u32 = @sizeOf(abi.SockaddrIn);
    _ = lib.syscall(Sys.getsockname, fd, @intFromPtr(&got), @intFromPtr(&len));
    return .{ .fd = fd, .port = std.mem.readInt(u16, &got.port, .big) };
}

fn wait(pid: u64) u64 {
    var status: u32 = 0;
    while (true) {
        const rc = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
        if (!lib.isError(rc) or rc != lib.err(.INTR)) break;
    }
    if (status & 0x7F != 0) return 255;
    return (status >> 8) & 0xFF;
}

/// Become user `uid` (and group), every ID of it, no groups.
fn become(uid: u64) void {
    if (uid == 0) return;
    expect(lib.syscall(Sys.setgroups, 0, 0, 0) == 0, 197);
    expect(lib.syscall(Sys.setresgid, uid, uid, uid) == 0 and lib.syscall(Sys.setresuid, uid, uid, uid) == 0, 197);
}

/// Start `path` with `args` as user `uid` in a child, through `execve`,
/// and wait: its exit status, 127 if it could not be started.
fn runAs(uid: u64, path: [*:0]const u8, args: []const [*:0]const u8) u64 {
    const pid = lib.syscall(Sys.fork, 0, 0, 0);
    if (pid == 0) {
        become(uid);
        var argv: [8:null]?[*:0]const u8 = @splat(null);
        argv[0] = path;
        for (args, 1..) |a, i| argv[i] = a;
        _ = lib.syscall(Sys.execve, @intFromPtr(path), @intFromPtr(&argv), @intFromPtr(lib.environPointers()));
        lib.exit(127);
    }
    return wait(pid);
}

fn portText(port: u16, buf: *[8]u8) [*:0]const u8 {
    const s = std.fmt.bufPrintSentinel(buf, "{d}", .{port}, 0) catch unreachable;
    return s.ptr;
}

fn argPort(i: usize) u16 {
    return std.fmt.parseInt(u16, std.mem.span(lib.argv()[i]), 10) catch lib.exit(196);
}

fn argFd(i: usize) u64 {
    return std.fmt.parseInt(u64, std.mem.span(lib.argv()[i]), 10) catch lib.exit(196);
}

// What the copies look at, by their first argument.

/// A person's program with the default.
fn asPerson() noreturn {
    expect(opens("/home/bob/keys") == lib.err(.NOENT), 11);
    expect(makes("/usr/lib/myos/boot/alice") == lib.err(.ROFS), 12);
    expect(lib.syscall(Sys.mkdir, @intFromPtr("/usr/lib/myos/boot/dir"), 0o755, 0) == lib.err(.ROFS), 13);
    expect(makes("/home/alice/note") == 0, 14);
    expect(makes("/tmp/prof-alice") == 0, 15);
    expect(opens("/etc/motd") == 0, 16);
    // Its own home is to be changed, not taken away.
    expect(lib.syscall(Sys.rmdir, @intFromPtr("/home/alice"), 0, 0) == lib.err(.ROFS), 17);
    lib.exit(0);
}

/// The same with profiles off, or user 0's: what Linux's permissions let.
fn unconfined() noreturn {
    expect(opens("/home/bob/keys") == 0, 21);
    expect(makes("/usr/lib/myos/boot/free") == 0, 22);
    lib.exit(0);
}

/// A program held to `/etc` to read, `/tmp/prof-out` to change and one port.
fn netFiles() noreturn {
    const allowed = argPort(2);
    const other = argPort(3);
    expect(opens("/etc/motd") == 0, 31);
    expect(opens(IN_USR) == lib.err(.NOENT), 32);
    expect(makes("/tmp/prof-out/made") == 0, 33);
    expect(makes("/tmp/prof-elsewhere") == lib.err(.NOENT), 34);
    expect(makes("/etc/made") == lib.err(.ROFS), 35);
    var fd: u64 = 0;
    expect(connect(allowed, &fd) == 0, 36);
    expect(connect(other, &fd) == lib.err(.ACCES), 37);
    lib.exit(0);
}

/// The same program with its network taken away.
fn noNet() noreturn {
    var fd: u64 = 0;
    expect(connect(argPort(2), &fd) == lib.err(.ACCES), 41);
    expect(opens("/etc/motd") == 0, 42);
    lib.exit(0);
}

/// Read a person's keys and send them out, each step's result its exit:
/// 0 both done, 51 the keys not read, 52 not sent.
fn keys(refused: bool) noreturn {
    const fd = lib.open("/home/alice/keys");
    var buf: [64]u8 = undefined;
    var n: u64 = 0;
    if (refused) {
        expect(fd == lib.err(.NOENT), 51);
    } else {
        expect(!lib.isError(fd), 53);
        n = lib.read(fd, &buf);
        expect(!lib.isError(n) and n > 0, 53);
    }
    var sock: u64 = 0;
    const rc = connect(argPort(2), &sock);
    if (refused) {
        expect(rc == lib.err(.ACCES), 52);
    } else {
        expect(rc == 0, 54);
        expect(lib.syscall(Sys.write, sock, @intFromPtr(&buf), n) == n, 54);
    }
    lib.exit(0);
}

/// A script's interpreter: by the script it was given, which profile it
/// runs under.
fn interpreter(script: []const u8) noreturn {
    if (std.mem.endsWith(u8, script, "script-own")) {
        expect(opens("/etc/motd") == 0, 61);
        expect(opens(IN_USR) == lib.err(.NOENT), 62);
    } else {
        expect(opens("/etc/motd") == lib.err(.NOENT), 63);
        expect(opens(IN_USR) == 0, 64);
    }
    lib.exit(0);
}

/// Started under the first profile: says it runs, waits for the second
/// to be loaded, and still has the first.
fn holdOld() noreturn {
    const ready = argFd(2);
    const go = argFd(3);
    expect(lib.syscall(Sys.write, ready, @intFromPtr("r"), 1) == 1, 70);
    var b: [1]u8 = undefined;
    expect(lib.read(go, &b) == 1, 70);
    expect(opens("/etc/motd") == 0, 71);
    expect(opens(IN_USR) == lib.err(.NOENT), 72);
    lib.exit(0);
}

fn holdNew() noreturn {
    expect(opens("/etc/motd") == lib.err(.NOENT), 73);
    expect(opens(IN_USR) == 0, 74);
    lib.exit(0);
}

/// Held to `/etc` by the loader's profile.
fn good() noreturn {
    expect(opens("/etc/motd") == 0, 85);
    expect(opens(IN_USR) == lib.err(.NOENT), 85);
    lib.exit(0);
}

fn free() noreturn {
    expect(opens(IN_USR) == 0, 86);
    lib.exit(0);
}

/// `exec PATH ARGS...`: run it, as itself, through `execve`.
fn execRest() noreturn {
    const av = lib.argv();
    if (av.len < 3) lib.exit(196);
    var argv: [16:null]?[*:0]const u8 = @splat(null);
    for (av[2..], 0..) |a, i| {
        if (i == 15) break;
        argv[i] = a;
    }
    _ = lib.syscall(Sys.execve, @intFromPtr(av[2]), @intFromPtr(&argv), @intFromPtr(lib.environPointers()));
    lib.exit(127);
}

const READY = [_]struct { [*:0]const u8, [*:0]const u8, []const u8 }{
    .{ "/fixtures/dotnet-hello-app/hello", "/etc/myos/profiles/fixtures/dotnet-hello-app/hello", "use dotnet-app\nread /fixtures/dotnet-hello-app\n" },
    .{ "/fixtures/go-hello-static", "/etc/myos/profiles/fixtures/go-hello-static", "use go-server\n" },
    .{ "/fixtures/musl-hello-static", "/etc/myos/profiles/fixtures/musl-hello-static", "use command\n" },
};

/// The fixtures' profiles, on the ready ones, loaded by the loader.
fn readySetup() noreturn {
    expect(mountTmpfs("/etc/myos/profiles") == 0, 90);
    expect(mkdir("/etc/myos/profiles/fixtures", 0o755, 0) == 0, 91);
    expect(mkdir("/etc/myos/profiles/fixtures/dotnet-hello-app", 0o755, 0) == 0, 91);
    for (READY) |r| writeFile(r[1], r[2], 0o644, 92);
    expect(lib.run(LOADER) == 0, 93); // every file, the ready ones too, well made
    expect(lib.syscall(SYS_PROFILES, 0, 0, 0) == READY.len, 94);
    lib.exit(0);
}

fn readyDone() noreturn {
    loadEmpty();
    umount("/etc/myos/profiles");
    lib.exit(0);
}

pub fn main() noreturn {
    const av = lib.argv();
    if (av.len > 1) {
        const mode = std.mem.span(av[1]);
        if (std.mem.startsWith(u8, mode, "/tmp/prof/script-")) interpreter(mode);
        const modes = .{
            .{ "person", asPerson },        .{ "unconfined", unconfined }, .{ "net-files", netFiles },
            .{ "no-net", noNet },           .{ "hold-old", holdOld },      .{ "hold-new", holdNew },
            .{ "good", good },              .{ "free", free },             .{ "exec", execRest },
            .{ "ready-setup", readySetup }, .{ "ready-done", readyDone },  .{ "gpu-limited", gpuLimited },
        };
        inline for (modes) |m| if (std.mem.eql(u8, mode, m[0])) m[1]();
        if (std.mem.eql(u8, mode, "keys-refused")) keys(true);
        if (std.mem.eql(u8, mode, "keys-sent")) keys(false);
        lib.exit(195);
    }
    setUp();
    defer tearDown();
    personDefault();
    filesAndNetwork();
    keysSentOut();
    scripts();
    reloaded();
    gpuLimit();
    whoLoads();
    tearDown();
    lib.exit(0);
}

var table_buf: [8192]u8 = undefined;

/// The person's default as the loader gives it: the system's tree (here
/// what the test needs of it) and the homes.
fn defaults(w: *table.Writer) void {
    for ([_][]const u8{ "/usr", "/etc", "/tmp", "/dev", "/proc", "/test" }) |s| w.system(s) catch lib.exit(190);
    w.home(1000, "/home/alice") catch lib.exit(190);
    w.home(1001, "/home/bob") catch lib.exit(190);
}

fn setUp() void {
    expect(mountTmpfs("/home") == 0, 1);
    expect(mkdir("/home/alice", 0o755, 1000) == 0 and mkdir("/home/bob", 0o755, 1001) == 0, 2);
    writeFile("/home/bob/keys", "bob-secret", 0o644, 3);
    writeFile("/home/alice/keys", "alice-secret", 0o600, 3);
    expect(lib.syscall(Sys.chown, @intFromPtr("/home/alice/keys"), 1000, 1000) == 0, 3);
    expect(mountTmpfs("/usr/lib/myos/boot") == 0, 4);
    expect(lib.syscall(Sys.chmod, @intFromPtr("/usr/lib/myos/boot"), 0o777, 0) == 0, 4);
    expect(mkdir("/tmp/prof", 0o755, 0) == 0 and mkdir("/tmp/prof-out", 0o777, 0) == 0, 5);
    const self = lib.argv()[0];
    for ([_][*:0]const u8{ "/tmp/prof/net", "/tmp/prof/keys", "/tmp/prof/interp", "/tmp/prof/hold", "/tmp/prof/good", "/tmp/prof/bad", "/tmp/prof/gpu" }) |to| copy(self, to, 6);
    writeFile("/tmp/prof/script-own", "#!/tmp/prof/interp\n", 0o755, 7);
    writeFile("/tmp/prof/script-other", "#!/tmp/prof/interp\n", 0o755, 7);
}

var torn = false;

fn tearDown() void {
    if (torn) return;
    torn = true;
    loadEmpty();
    for ([_][*:0]const u8{ "/tmp/prof/net", "/tmp/prof/keys", "/tmp/prof/interp", "/tmp/prof/hold", "/tmp/prof/good", "/tmp/prof/bad", "/tmp/prof/gpu", "/tmp/prof/script-own", "/tmp/prof/script-other", "/tmp/prof-out/made", "/tmp/prof-alice" }) |p| _ = lib.syscall(Sys.unlink, @intFromPtr(p), 0, 0);
    _ = lib.syscall(Sys.rmdir, @intFromPtr("/tmp/prof"), 0, 0);
    _ = lib.syscall(Sys.rmdir, @intFromPtr("/tmp/prof-out"), 0, 0);
    umount("/home");
    umount("/usr/lib/myos/boot");
    umount("/etc/myos/profiles");
}

fn personDefault() void {
    var w = table.Writer.init(&table_buf);
    defaults(&w);
    expect(load(w.bytes()) == 0, 10);
    expect(runAs(1000, "/test/profiles", &.{"person"}) == 0, 18);
    expect(runAs(0, "/test/profiles", &.{"unconfined"}) == 0, 19);
    // Profiles off: what the permissions let it.
    loadEmpty();
    expect(runAs(1000, "/test/profiles", &.{"unconfined"}) == 0, 20);
}

fn filesAndNetwork() void {
    const open = listener();
    const shut = listener();
    var a: [8]u8 = undefined;
    var b: [8]u8 = undefined;
    const pa = portText(open.port, &a);
    const pb = portText(shut.port, &b);
    var w = table.Writer.init(&table_buf);
    w.program("/tmp/prof/net", &.{"/etc"}, &.{"/tmp/prof-out"}, &.{}, &.{table.rule(1, LOOPBACK, 32, open.port, open.port)}, .{}) catch lib.exit(190);
    defaults(&w);
    expect(load(w.bytes()) == 1, 30);
    // Whoever starts it: user 0 and a person.
    expect(runAs(0, "/tmp/prof/net", &.{ "net-files", pa, pb }) == 0, 38);
    expect(runAs(1000, "/tmp/prof/net", &.{ "net-files", pa, pb }) == 0, 39);
    // The network taken away.
    w = table.Writer.init(&table_buf);
    w.program("/tmp/prof/net", &.{"/etc"}, &.{}, &.{}, &.{}, .{}) catch lib.exit(190);
    expect(load(w.bytes()) == 1, 40);
    expect(runAs(0, "/tmp/prof/net", &.{ "no-net", pa }) == 0, 43);
    _ = lib.close(open.fd);
    _ = lib.close(shut.fd);
}

fn keysSentOut() void {
    const out = listener();
    var a: [8]u8 = undefined;
    const pa = portText(out.port, &a);
    // Profiles off: read and sent, as Linux lets the person.
    loadEmpty();
    expect(runAs(1000, "/tmp/prof/keys", &.{ "keys-sent", pa }) == 0, 55);
    const peer = lib.syscall6(Sys.accept4, out.fd, 0, 0, 0, 0, 0);
    var buf: [64]u8 = undefined;
    expect(!lib.isError(peer) and lib.read(peer, &buf) == "alice-secret".len, 56);
    _ = lib.close(peer);
    // Its profile: neither.
    var w = table.Writer.init(&table_buf);
    w.program("/tmp/prof/keys", &.{ "/etc", "/usr" }, &.{}, &.{}, &.{}, .{}) catch lib.exit(190);
    defaults(&w);
    expect(load(w.bytes()) == 1, 50);
    expect(runAs(1000, "/tmp/prof/keys", &.{ "keys-refused", pa }) == 0, 57);
    _ = lib.close(out.fd);
}

fn scripts() void {
    var w = table.Writer.init(&table_buf);
    w.program("/tmp/prof/interp", &.{"/usr"}, &.{}, &.{}, &.{}, .{}) catch lib.exit(190);
    w.program("/tmp/prof/script-own", &.{"/etc"}, &.{}, &.{}, &.{}, .{}) catch lib.exit(190);
    expect(load(w.bytes()) == 2, 60);
    expect(runAs(0, "/tmp/prof/script-own", &.{}) == 0, 65);
    expect(runAs(0, "/tmp/prof/script-other", &.{}) == 0, 66);
}

fn reloaded() void {
    var w = table.Writer.init(&table_buf);
    w.program("/tmp/prof/hold", &.{"/etc"}, &.{}, &.{}, &.{}, .{}) catch lib.exit(190);
    expect(load(w.bytes()) == 1, 75);
    var ready: [2]i32 = undefined;
    var go: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&ready), 0, 0) == 0 and lib.syscall(Sys.pipe2, @intFromPtr(&go), 0, 0) == 0, 75);
    var rb: [8]u8 = undefined;
    var gb: [8]u8 = undefined;
    const rt = std.fmt.bufPrintSentinel(&rb, "{d}", .{ready[1]}, 0) catch unreachable;
    const gt = std.fmt.bufPrintSentinel(&gb, "{d}", .{go[0]}, 0) catch unreachable;
    const pid = lib.syscall(Sys.fork, 0, 0, 0);
    if (pid == 0) {
        const argv = [_:null]?[*:0]const u8{ "/tmp/prof/hold", "hold-old", rt.ptr, gt.ptr };
        _ = lib.syscall(Sys.execve, @intFromPtr("/tmp/prof/hold"), @intFromPtr(&argv), @intFromPtr(lib.environPointers()));
        lib.exit(127);
    }
    var b: [1]u8 = undefined;
    expect(lib.read(@intCast(ready[0]), &b) == 1, 76);
    // Changed while it runs.
    w = table.Writer.init(&table_buf);
    w.program("/tmp/prof/hold", &.{"/usr"}, &.{}, &.{}, &.{}, .{}) catch lib.exit(190);
    expect(load(w.bytes()) == 1, 77);
    expect(lib.syscall(Sys.write, @intCast(go[1]), @intFromPtr("g"), 1) == 1, 77);
    expect(wait(pid) == 0, 78);
    for ([_]i32{ ready[0], ready[1], go[0], go[1] }) |fd| _ = lib.close(@intCast(fd));
    expect(runAs(0, "/tmp/prof/hold", &.{"hold-new"}) == 0, 79);
}

/// A dumb buffer of `width` by `height` pixels on the card `fd`: 0, or
/// the error.
fn dumb(fd: u64, width: u32, height: u32) u64 {
    var c: drm_uapi.CreateDumb = .{ .width = width, .height = height, .bpp = 32 };
    const r = lib.syscall(Sys.ioctl, fd, drm_uapi.IOCTL.MODE_CREATE_DUMB, @intFromPtr(&c));
    return if (lib.isError(r)) r else 0;
}

fn openCard() u64 {
    return openFlags("/dev/dri/card0", abi.O.RDWR);
}

fn gpuLimit() void {
    const fd = openCard();
    if (lib.isError(fd)) {
        lib.print("  skipped: no card for the GPU's limit\n", .{});
        return;
    }
    _ = lib.close(fd);
    var w = table.Writer.init(&table_buf);
    w.program("/tmp/prof/gpu", &.{"/dev"}, &.{}, &.{}, &.{}, .{ .gpu = 1 << 20 }) catch lib.exit(190);
    expect(load(w.bytes()) == 1, 85);
    expect(runAs(0, "/tmp/prof/gpu", &.{"gpu-limited"}) == 0, 86);
    // Its limit is its own: the test, with no profile, is given the
    // buffer it was refused.
    const mine = openCard();
    expect(!lib.isError(mine), 87);
    expect(dumb(mine, 512, 1024) == 0, 88);
    _ = lib.close(mine);
    loadEmpty();
}

/// Under a profile of `limit gpu 1M`.
fn gpuLimited() noreturn {
    const fd = openCard();
    expect(!lib.isError(fd), 1);
    // 2 MiB: past it, refused; 256 KiB twice: within it.
    expect(dumb(fd, 512, 1024) == lib.err(.NOMEM), 2);
    expect(dumb(fd, 256, 256) == 0, 3);
    expect(dumb(fd, 256, 256) == 0, 4);
    // 512 KiB held: another 768 KiB is past it.
    expect(dumb(fd, 256, 768) == lib.err(.NOMEM), 5);
    lib.exit(0);
}

fn whoLoads() void {
    var w = table.Writer.init(&table_buf);
    w.program("/tmp/prof/hold", &.{"/usr"}, &.{}, &.{}, &.{}, .{}) catch lib.exit(190);
    expect(load(w.bytes()) == 1, 80);
    // Not user 1000.
    const pid = lib.syscall(Sys.fork, 0, 0, 0);
    if (pid == 0) {
        become(1000);
        expect(load(w.bytes()) == lib.err(.PERM), 1);
        expect(lib.syscall(SYS_PROFILES, 0, 0, 0) == 1, 2); // asking is anyone's
        lib.exit(0);
    }
    expect(wait(pid) == 0, 81);
    // A table that is not one: refused whole, the one there stays.
    var bad = table_buf;
    bad[0] ^= 0xff;
    expect(load(bad[0..w.len]) == lib.err(.INVAL), 82);
    expect(load(table_buf[0 .. w.len - 1]) == lib.err(.INVAL), 82);
    expect(lib.syscall(SYS_PROFILES, 0, 0, 0) == 1, 82);
    // The loader: a wrong file said and left out, the rest loaded.
    expect(mountTmpfs("/etc/myos/profiles") == 0, 83);
    expect(mkdir("/etc/myos/profiles/tmp", 0o755, 0) == 0 and mkdir("/etc/myos/profiles/tmp/prof", 0o755, 0) == 0, 83);
    writeFile("/etc/myos/profiles/tmp/prof/good", "# held to /etc\nread /etc\n", 0o644, 83);
    writeFile("/etc/myos/profiles/tmp/prof/bad", "read etc\n", 0o644, 83);
    expect(lib.run(LOADER) == 2, 84);
    expect(lib.syscall(SYS_PROFILES, 0, 0, 0) == 1, 84);
    expect(runAs(0, "/tmp/prof/good", &.{"good"}) == 0, 87);
    expect(runAs(0, "/tmp/prof/bad", &.{"free"}) == 0, 88);
    umount("/etc/myos/profiles");
}
