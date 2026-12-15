//! `/test/exec`: `execve` as Linux programs use it. A child made with
//! `fork` or `vfork` runs this program again in another mode, which
//! checks what it got: its arguments and environment, its process ID,
//! descriptors marked close-on-exec closed and the others open, signal
//! handlers back to the default and ignored signals still ignored. A
//! failed `execve` leaves the program running; a `#!` script runs its
//! interpreter; a process with several threads keeps only the one that
//! calls it. Exits with 0, or with the number of the first failing check
//! (the modes the children run in exit with their own codes).

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn eql(s: [*:0]const u8, want: []const u8) bool {
    return std.mem.eql(u8, std.mem.span(s), want);
}

fn wait4(pid: u64, status: *i32) u64 {
    return lib.syscall6(Sys.wait4, pid, @intFromPtr(status), 0, 0, 0, 0);
}

fn exitCode(status: i32) i32 {
    return if (status & 0x7F == 0) (status >> 8) & 0xFF else -1;
}

fn execve(path: [*:0]const u8, argv: []const ?[*:0]const u8, envp: []const ?[*:0]const u8) u64 {
    return lib.syscall(Sys.execve, @intFromPtr(path), @intFromPtr(argv.ptr), @intFromPtr(envp.ptr));
}

/// Decimal text of `n` in `buf`, NUL-terminated.
fn decimal(buf: []u8, n: u64) [*:0]const u8 {
    var tmp: [20]u8 = undefined;
    var i: usize = tmp.len;
    var v = n;
    while (true) {
        i -= 1;
        tmp[i] = @intCast('0' + v % 10);
        v /= 10;
        if (v == 0) break;
    }
    const len = tmp.len - i;
    @memcpy(buf[0..len], tmp[i..]);
    buf[len] = 0;
    return @ptrCast(buf.ptr);
}

fn parse(s: [*:0]const u8) u64 {
    var n: u64 = 0;
    var i: usize = 0;
    while (s[i] != 0) : (i += 1) n = n * 10 + (s[i] - '0');
    return n;
}

fn restorer() callconv(.naked) void {
    asm volatile ("mov $15, %eax\nsyscall");
}
fn onUsr1(_: i32) callconv(.c) void {}

fn sigaction(sig: u64, handler: u64) void {
    const act = abi.SigAction{ .handler = handler, .flags = 0x0400_0000, .restorer = @intFromPtr(&restorer) };
    _ = lib.syscall6(Sys.rt_sigaction, sig, @intFromPtr(&act), 0, abi.SIGSET_SIZE, 0, 0);
}

fn handlerOf(sig: u64) u64 {
    var old: abi.SigAction = .{};
    _ = lib.syscall6(Sys.rt_sigaction, sig, 0, @intFromPtr(&old), abi.SIGSET_SIZE, 0, 0);
    return old.handler;
}

/// The child's side: argv[1] says what to check.
fn child(args: []const [*:0]const u8) noreturn {
    const mode = args[1];
    if (eql(mode, "checks")) {
        // argv: exec checks <pid> <kept fd> <closed fd> "two words"
        if (args.len != 6 or !eql(args[5], "two words")) lib.exit(60);
        if (lib.syscall(Sys.getpid, 0, 0, 0) != parse(args[2])) lib.exit(61);
        const env = lib.environ();
        if (env.len != 2 or !eql(env[0], "A=1") or !eql(env[1], "B=two")) lib.exit(62);
        if (lib.syscall(Sys.fcntl, parse(args[3]), 1, 0) != 0) lib.exit(63); // kept, flag off
        if (lib.syscall(Sys.fcntl, parse(args[4]), 1, 0) != lib.err(.BADF)) lib.exit(64); // closed
        if (handlerOf(10) != 0) lib.exit(65); // SIGUSR1: the handler is gone
        if (handlerOf(12) != 1) lib.exit(66); // SIGUSR2: still ignored
        // A fresh program: FS base 0, the memory of the old one gone.
        var fs: u64 = 1;
        _ = lib.syscall(Sys.arch_prctl, abi.ARCH.GET_FS, @intFromPtr(&fs), 0);
        if (fs != 0) lib.exit(67);
        lib.exit(42);
    }
    if (eql(mode, "plain")) lib.exit(43);
    if (eql(mode, "scriptarg")) {
        // From `#!/test/exec scriptarg`: the interpreter, its argument,
        // the script, then the caller's arguments from the second.
        // The script is named as it was run: through a link to it, by
        // the link's path, not the file's ("linked").
        if (args.len != 4 or !eql(args[0], "/test/exec")) lib.exit(70);
        const by_link = eql(args[3], "linked");
        if (!by_link and !eql(args[3], "more")) lib.exit(71);
        if (!std.mem.startsWith(u8, std.mem.span(args[2]), if (by_link) "/tmp/exec-link-" else "/tmp/exec-script-")) lib.exit(72);
        lib.exit(44);
    }
    if (eql(mode, "threads")) lib.exit(45);
    if (eql(mode, "big")) {
        // argv: exec big <BIG_STRING bytes of the alphabet> and "arg"
        // BIG_ARGS times; the environment "E=v" BIG_ENV times.
        if (args.len != 3 + BIG_ARGS) lib.exit(90);
        const s = std.mem.span(args[2]);
        if (s.len != BIG_STRING) lib.exit(91);
        for (s, 0..) |c, i| if (c != 'a' + @as(u8, @intCast(i % 26))) lib.exit(92);
        for (args[3..]) |a| if (!eql(a, "arg")) lib.exit(93);
        const env = lib.environ();
        if (env.len != BIG_ENV) lib.exit(94);
        for (env) |e| if (!eql(e, "E=v")) lib.exit(95);
        // Its own arguments as /proc gives them: all of them, as on Linux.
        const want = "exec\x00big\x00".len + BIG_STRING + 1 + BIG_ARGS * "arg\x00".len;
        const got = readCmdline();
        if (got.len != want or !std.mem.startsWith(u8, got, "exec\x00big\x00abcdef")) lib.exit(97);
        if (!std.mem.eql(u8, got[want - 8 ..], "arg\x00arg\x00")) lib.exit(96);
        // Read from its memory: a change made there is seen (what
        // `setproctitle` does).
        const first: [*]u8 = @constCast(args[0]);
        first[0] = 'E';
        if (!std.mem.startsWith(u8, readCmdline(), "Exec\x00big\x00")) lib.exit(89);
        lib.exit(46);
    }
    if (eql(mode, "long")) {
        // argv: exec long, then strings of the longest one string may be.
        if (args.len < 3) lib.exit(98);
        for (args[2..]) |a| if (std.mem.span(a).len != abi.ARG_STRLEN_MAX - 1) lib.exit(99);
        lib.exit(@intCast(args.len - 2));
    }
    // For the kernel's tests of how deep a call into a filesystem goes:
    // `exec run <path>` runs the program at `path` with no other
    // arguments (its exit status, or 80 if it could not be run); `exec
    // statx <path>`, `exec statfs <path>` and `exec open <path>` ask that
    // of `path` (0, or 82 if it failed). `exec unlink <path>` removes the
    // name, `exec replace <path>` renames `<path>.new` over it, `exec
    // utimens <path>` sets its times to now. `exec mapped <path>` maps
    // the file and asks `faccessat` of the path its last block holds, from the mapping (0, or 82 and on if it failed).
    if (args.len == 3) {
        const path = args[2];
        const cwd: u64 = @bitCast(@as(i64, abi.AT_FDCWD));
        if (eql(mode, "run")) {
            _ = execve(path, &.{ path, null }, &.{null});
            lib.exit(80);
        }
        if (eql(mode, "statx")) {
            var sx: abi.Statx = .{};
            lib.exit(if (lib.syscall6(Sys.statx, cwd, @intFromPtr(path), 0, 0x7FF, @intFromPtr(&sx), 0) == 0) 0 else 82);
        }
        if (eql(mode, "statfs")) {
            var sf: abi.StatFs = undefined;
            lib.exit(if (lib.syscall(Sys.statfs, @intFromPtr(path), @intFromPtr(&sf), 0) == 0) 0 else 82);
        }
        if (eql(mode, "create")) {
            const fd = lib.syscall6(Sys.openat, cwd, @intFromPtr(path), abi.O.WRONLY | abi.O.CREAT | abi.O.EXCL, 0o644, 0, 0);
            if (fd > std.math.maxInt(i64)) lib.exit(82);
            _ = lib.close(fd);
            lib.exit(0);
        }
        if (eql(mode, "unlink")) {
            lib.exit(if (lib.syscall(Sys.unlinkat, cwd, @intFromPtr(path), 0) == 0) 0 else 82);
        }
        if (eql(mode, "replace")) {
            // `<path>.new` renamed over `path`.
            var from: [128]u8 = undefined;
            const p = std.mem.span(path);
            if (p.len + 5 > from.len) lib.exit(83);
            @memcpy(from[0..p.len], p);
            @memcpy(from[p.len..][0..5], ".new\x00");
            lib.exit(if (lib.syscall(Sys.rename, @intFromPtr(&from), @intFromPtr(path), 0) == 0) 0 else 82);
        }
        if (eql(mode, "utimens")) {
            lib.exit(if (lib.syscall6(Sys.utimensat, cwd, @intFromPtr(path), 0, 0, 0, 0) == 0) 0 else 82);
        }
        if (eql(mode, "open")) {
            const fd = lib.syscall6(Sys.openat, cwd, @intFromPtr(path), abi.O.RDONLY, 0, 0, 0);
            if (fd > std.math.maxInt(i64)) lib.exit(82);
            _ = lib.close(fd);
            lib.exit(0);
        }
        if (eql(mode, "mapped")) {
            // `path` mapped private, and `faccessat` of the path its last
            // block starts with, read from the mapping: the page is
            // faulted in while the call copies the string in (a dynamic
            // loader's `access` of a name in a library's read-only data).
            const fd = lib.open(path);
            if (lib.isError(fd)) lib.exit(82);
            const size = lib.syscall(Sys.lseek, fd, 0, abi.SEEK.END);
            if (lib.isError(size) or size == 0) lib.exit(83);
            const map = lib.syscall6(Sys.mmap, 0, size, abi.PROT.READ, abi.MAP.PRIVATE, fd, 0);
            if (lib.isError(map)) lib.exit(84);
            _ = lib.close(fd);
            const name = map + ((size - 1) & ~@as(u64, 4095));
            lib.exit(if (lib.syscall6(Sys.faccessat, cwd, name, 0, 0, 0, 0) == 0) 0 else 85);
        }
    }
    lib.exit(99);
}

var spin_stack: [8192]u8 align(16) = undefined;

/// `RLIMIT_STACK` set to `bytes` (its ceiling as it is).
fn stackLimit(bytes: u64) void {
    const small: abi.RLimit = .{ .cur = bytes, .max = abi.RLIM_INFINITY };
    if (lib.syscall6(Sys.prlimit64, 0, abi.RLIMIT.STACK, @intFromPtr(&small), 0, 0, 0) != 0) lib.exit(107);
}

var cmdline_buf: [256 * 1024]u8 = undefined;

/// `/proc/self/cmdline`, read to its end.
fn readCmdline() []const u8 {
    const fd = lib.open("/proc/self/cmdline");
    if (lib.isError(fd)) lib.exit(88);
    defer _ = lib.close(fd);
    var len: usize = 0;
    while (true) {
        const n = lib.syscall(Sys.read, fd, @intFromPtr(&cmdline_buf) + len, cmdline_buf.len - len);
        if (lib.isError(n)) lib.exit(87);
        if (n == 0) break;
        len += n;
    }
    return cmdline_buf[0..len];
}

pub fn main() noreturn {
    const args = lib.argv();
    if (args.len > 1) child(args);

    var status: i32 = 0;
    // A failed execve leaves this program running.
    expect(execve("/does/not/exist", &.{ "x", null }, &.{null}) == lib.err(.NOENT), 1);
    expect(execve("/etc/motd", &.{ "x", null }, &.{null}) == lib.err(.ACCES), 2); // 0644, as on Linux
    expect(lib.syscall(Sys.execve, @intFromPtr("/test/exec"), 8, 0) == lib.err(.FAULT), 3);

    // fork, then execve with arguments, environment, descriptors,
    // signal actions.
    var pfd: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&pfd), 0, 0) == 0, 4);
    expect(lib.syscall(Sys.fcntl, @intCast(pfd[1]), 2, 1) == 0, 5); // FD_CLOEXEC on the write end
    sigaction(10, @intFromPtr(&onUsr1));
    sigaction(12, 1); // SIG_IGN
    const pid = lib.syscall(Sys.fork, 0, 0, 0);
    if (pid == 0) {
        var pid_buf: [24]u8 = undefined;
        var kept_buf: [24]u8 = undefined;
        var closed_buf: [24]u8 = undefined;
        const me = lib.syscall(Sys.getpid, 0, 0, 0);
        const r = execve("/test/exec", &.{ "exec", "checks", decimal(&pid_buf, me), decimal(&kept_buf, @intCast(pfd[0])), decimal(&closed_buf, @intCast(pfd[1])), "two words", null }, &.{ "A=1", "B=two", null });
        lib.exit(@intCast(100 + (~r +% 1) % 100)); // execve failed
    }
    expect(wait4(pid, &status) == pid, 6);
    expect(exitCode(status) == 42, 7);

    // vfork and execve: the parent goes on once the child runs its
    // new program.
    const vpid = lib.syscall(Sys.vfork, 0, 0, 0);
    if (vpid == 0) {
        _ = execve("/test/exec", &.{ "exec", "plain", null }, &.{null});
        _ = lib.syscall(Sys.exit, 101, 0, 0);
    }
    expect(wait4(vpid, &status) == vpid and exitCode(status) == 43, 8);

    // A script: `#!` names the interpreter. (A name of its own: two of
    // these programs may run at once.)
    var script_name: [48]u8 = undefined;
    const prefix = "/tmp/exec-script-";
    @memcpy(script_name[0..prefix.len], prefix);
    _ = decimal(script_name[prefix.len..], lib.syscall(Sys.getpid, 0, 0, 0));
    const script_path: [*:0]const u8 = @ptrCast(&script_name);
    const script = lib.syscall6(Sys.openat, @bitCast(@as(i64, abi.AT_FDCWD)), @intFromPtr(script_path), abi.O.WRONLY | abi.O.CREAT | abi.O.TRUNC, 0o755, 0, 0);
    expect(!lib.isError(script), 9);
    const text = "#!/test/exec scriptarg\nanything\n";
    expect(lib.syscall(Sys.write, script, @intFromPtr(text), text.len) == text.len, 10);
    _ = lib.close(script);
    const spid = lib.syscall(Sys.fork, 0, 0, 0);
    if (spid == 0) {
        _ = execve(script_path, &.{ "exec-script", "more", null }, &.{null});
        lib.exit(102);
    }
    expect(wait4(spid, &status) == spid and exitCode(status) == 44, 11);
    // Run through a symbolic link, it is told the link's path (a program
    // that is several by its name: Debian's `addgroup`, a link to
    // `adduser`), also when named from the working directory.
    var link_name: [48]u8 = undefined;
    const link_prefix = "/tmp/exec-link-";
    @memcpy(link_name[0..link_prefix.len], link_prefix);
    _ = decimal(link_name[link_prefix.len..], lib.syscall(Sys.getpid, 0, 0, 0));
    const link_path: [*:0]const u8 = @ptrCast(&link_name);
    expect(lib.syscall(Sys.symlink, @intFromPtr(script_path), @intFromPtr(link_path), 0) == 0, 120);
    for ([_]bool{ false, true }) |relative| {
        const lpid = lib.syscall(Sys.fork, 0, 0, 0);
        if (lpid == 0) {
            if (relative and lib.syscall(Sys.chdir, @intFromPtr("/tmp"), 0, 0) != 0) lib.exit(103);
            _ = execve(if (relative) @ptrCast(link_name[5..]) else link_path, &.{ "exec-script", "linked", null }, &.{null});
            lib.exit(102);
        }
        expect(wait4(lpid, &status) == lpid and exitCode(status) == 44, 121);
    }
    _ = lib.syscall(Sys.unlink, @intFromPtr(link_path), 0, 0);
    _ = lib.syscall(Sys.unlink, @intFromPtr(script_path), 0, 0);

    // execve from a process with another thread: that one ends.
    const tpid = lib.syscall(Sys.fork, 0, 0, 0);
    if (tpid == 0) {
        const flags = 0x100 | 0x200 | 0x400 | 0x800 | 0x10000; // a thread
        const top = @intFromPtr(&spin_stack) + spin_stack.len;
        const t = asm volatile (
            \\ mov $56, %%eax
            \\ syscall
            \\ test %%rax, %%rax
            \\ jnz 1f
            \\2:
            \\ pause
            \\ jmp 2b
            \\1:
            : [ret] "={rax}" (-> u64),
            : [flags] "{rdi}" (@as(u64, flags)),
              [stack] "{rsi}" (top),
              [ptid] "{rdx}" (@as(u64, 0)),
              [ctid] "{r10}" (@as(u64, 0)),
              [tls] "{r8}" (@as(u64, 0)),
            : .{ .rcx = true, .r11 = true, .memory = true });
        if (lib.isError(t)) lib.exit(103);
        _ = execve("/test/exec", &.{ "exec", "threads", null }, &.{null});
        lib.exit(104);
    }
    expect(wait4(tpid, &status) == tpid and exitCode(status) == 45, 12);

    // execve while the other thread is ending by itself: `execve` waits
    // for it whichever way it goes, at every distance between the two.
    var round: u64 = 0;
    while (round < 400) : (round += 1) {
        const rpid = lib.syscall(Sys.fork, 0, 0, 0);
        if (rpid == 0) {
            const flags = 0x100 | 0x200 | 0x400 | 0x800 | 0x10000; // a thread
            const top = @intFromPtr(&spin_stack) + spin_stack.len;
            const t = asm volatile (
                \\ mov $56, %%eax
                \\ syscall
                \\ test %%rax, %%rax
                \\ jnz 1f
                \\2:
                \\ pause
                \\ dec %%r9
                \\ jns 2b
                \\ mov $60, %%eax
                \\ xor %%edi, %%edi
                \\ syscall
                \\1:
                : [ret] "={rax}" (-> u64),
                : [flags] "{rdi}" (@as(u64, flags)),
                  [stack] "{rsi}" (top),
                  [ptid] "{rdx}" (@as(u64, 0)),
                  [ctid] "{r10}" (@as(u64, 0)),
                  [tls] "{r8}" (@as(u64, 0)),
                  [spins] "{r9}" (round * 16),
                : .{ .rcx = true, .r11 = true, .memory = true });
            if (lib.isError(t)) lib.exit(103);
            _ = execve("/test/exec", &.{ "exec", "threads", null }, &.{null});
            lib.exit(104);
        }
        expect(wait4(rpid, &status) == rpid and exitCode(status) == 45, 13);
    }

    // A memory limit raised to "unlimited" (as `sudo` raises it before
    // it runs a command): the next program is loaded all the same.
    const upid = lib.syscall(Sys.fork, 0, 0, 0);
    if (upid == 0) {
        const unlimited: abi.RLimit = .{ .cur = abi.RLIM_INFINITY, .max = abi.RLIM_INFINITY };
        if (lib.syscall6(Sys.prlimit64, 0, abi.RLIMIT.DATA, @intFromPtr(&unlimited), 0, 0, 0) != 0) lib.exit(105);
        _ = execve("/test/exec", &.{ "exec", "plain", null }, &.{null});
        lib.exit(106);
    }
    expect(wait4(upid, &status) == upid and exitCode(status) == 43, 13);

    // Arguments and an environment of Linux's sizes: thousands of
    // strings, and one of 100 KiB (a package's script that gives a
    // program every file of a directory; `xargs`).
    for (&big_string, 0..) |*c, i| c.* = 'a' + @as(u8, @intCast(i % 26));
    big_string[BIG_STRING] = 0;
    big_argv[0] = "exec";
    big_argv[1] = "big";
    big_argv[2] = @ptrCast(&big_string);
    for (big_argv[3..][0..BIG_ARGS]) |*a| a.* = "arg";
    big_argv[3 + BIG_ARGS] = null;
    for (big_envp[0..BIG_ENV]) |*e| e.* = "E=v";
    big_envp[BIG_ENV] = null;
    const bpid = lib.syscall(Sys.fork, 0, 0, 0);
    if (bpid == 0) {
        const r = execve("/test/exec", &big_argv, &big_envp);
        lib.exit(@intCast(100 + (~r +% 1) % 100));
    }
    expect(wait4(bpid, &status) == bpid, 14);
    expect(exitCode(status) == 46, 15);

    // One string may be 32 pages with its NUL (`MAX_ARG_STRLEN`), and
    // all of them with their pointers 2 MiB: 15 of the longest are under
    // that, 16 are over, and one byte more in a string is too long.
    @memset(big_string[0 .. abi.ARG_STRLEN_MAX - 1], 'z');
    big_string[abi.ARG_STRLEN_MAX - 1] = 0;
    big_argv[1] = "long";
    for (big_argv[2..][0..16]) |*a| a.* = @ptrCast(&big_string);
    big_argv[2 + 15] = null;
    const lpid15 = lib.syscall(Sys.fork, 0, 0, 0);
    if (lpid15 == 0) {
        const r = execve("/test/exec", &big_argv, &.{null});
        lib.exit(@intCast(100 + (~r +% 1) % 100));
    }
    expect(wait4(lpid15, &status) == lpid15, 16);
    expect(exitCode(status) == 15, 17);
    big_argv[2 + 15] = @ptrCast(&big_string);
    big_argv[2 + 16] = null;
    expect(execve("/test/exec", &big_argv, &.{null}) == lib.err(.@"2BIG"), 18);
    // (The same strings as the environment: counted together.)
    big_argv[2 + 8] = null;
    expect(execve("/test/exec", &big_argv, big_argv[2..]) == lib.err(.@"2BIG"), 19);
    big_string[abi.ARG_STRLEN_MAX - 1] = 'z';
    big_string[abi.ARG_STRLEN_MAX] = 0;
    big_argv[3] = null;
    expect(execve("/test/exec", &big_argv, &.{null}) == lib.err(.@"2BIG"), 20);
    expect(execve("/test/exec", &.{ "exec", "plain", null }, big_argv[2..]) == lib.err(.@"2BIG"), 21);

    // Under a smaller stack limit, a quarter of it (as Linux's
    // `bprm_stack_limits`): with 1 MiB, one of the longest strings is
    // allowed and two are not; with 64 KiB, still the 128 KiB Linux
    // always allows (a string of 64 KiB and more).
    big_string[abi.ARG_STRLEN_MAX - 1] = 0;
    big_argv[1] = "long";
    big_argv[2] = @ptrCast(&big_string);
    big_argv[3] = @ptrCast(&big_string);
    big_argv[4] = null;
    const spid1 = lib.syscall(Sys.fork, 0, 0, 0);
    if (spid1 == 0) {
        stackLimit(1 << 20);
        if (execve("/test/exec", &big_argv, &.{null}) != lib.err(.@"2BIG")) lib.exit(108);
        big_argv[3] = null;
        const r = execve("/test/exec", &big_argv, &.{null});
        lib.exit(@intCast(100 + (~r +% 1) % 100));
    }
    expect(wait4(spid1, &status) == spid1 and exitCode(status) == 1, 22);
    const spid2 = lib.syscall(Sys.fork, 0, 0, 0);
    if (spid2 == 0) {
        stackLimit(64 << 10);
        big_string[70_000] = 0;
        const r = execve("/test/exec", &.{ "exec", "plain", @ptrCast(&big_string), null }, &.{null});
        lib.exit(@intCast(100 + (~r +% 1) % 100));
    }
    expect(wait4(spid2, &status) == spid2 and exitCode(status) == 43, 23);

    _ = lib.close(@intCast(pfd[0]));
    _ = lib.close(@intCast(pfd[1]));
    lib.exit(0);
}

const BIG_STRING = 100_000;
const BIG_ARGS = 3000;
const BIG_ENV = 500;
var big_string: [abi.ARG_STRLEN_MAX + 1]u8 = undefined;
var big_argv: [3 + BIG_ARGS + 1]?[*:0]const u8 = undefined;
var big_envp: [BIG_ENV + 1]?[*:0]const u8 = undefined;
