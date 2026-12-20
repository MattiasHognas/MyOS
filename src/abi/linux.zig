//! The user/kernel ABI: syscall numbers, error numbers and flags.
//!
//! MyOS's native syscall ABI is Linux's x86-64 ABI, so everything here has
//! Linux's values, except MyOS's own calls, numbered from 1024. The kernel
//! and the user-space runtime (`tests/user/lib.zig`, as the module `abi`) both
//! import this file, so the two cannot drift apart. It has no dependencies
//! and is tested on the host. `docs/syscalls.md` describes the calls.

/// Syscall numbers, passed in RAX.
pub const Sys = struct {
    /// `read(fd, buf, count) -> bytes read`; 0 at end of file.
    pub const read = 0;
    /// `write(fd, buf, count) -> bytes written`. Descriptors 1 and 2 are the console.
    pub const write = 1;
    /// `open(path, flags, mode) -> fd`. `path` is NUL-terminated; read-only.
    pub const open = 2;
    /// `creat(path, mode) -> fd`: `open(path, O_CREAT | O_WRONLY | O_TRUNC, mode)`.
    pub const creat = 85;
    /// `close(fd) -> 0`.
    pub const close = 3;
    /// `fstat(fd, statbuf) -> 0`.
    pub const fstat = 5;
    /// `poll(fds, nfds, timeout_ms) -> number of descriptors with events`.
    pub const poll = 7;
    /// `select(nfds, readfds, writefds, exceptfds, timeout) -> number of ready descriptors`.
    pub const select = 23;
    /// `pselect6(nfds, readfds, writefds, exceptfds, timeout, sigmask) -> number of ready descriptors`.
    pub const pselect6 = 270;
    /// `ppoll(fds, nfds, timeout, sigmask, sigsetsize) -> number of descriptors with events`.
    pub const ppoll = 271;
    /// `lseek(fd, offset, whence) -> new offset`.
    pub const lseek = 8;
    /// `mmap(addr, length, prot, flags, fd, offset) -> address`: anonymous
    /// memory, given page by page as it is touched.
    pub const mmap = 9;
    /// `mprotect(addr, length, prot) -> 0`.
    pub const mprotect = 10;
    /// `munmap(addr, length) -> 0`.
    pub const munmap = 11;
    /// `brk(addr) -> end of the heap`: move it, or with 0 just ask.
    pub const brk = 12;
    /// `rt_sigaction(signal, act, oldact, sigsetsize) -> 0`: what a signal does.
    pub const rt_sigaction = 13;
    /// `rt_sigprocmask(how, set, oldset, sigsetsize) -> 0`: the thread's blocked signals.
    pub const rt_sigprocmask = 14;
    /// `rt_sigreturn()`: back from a signal handler, to what its frame says.
    pub const rt_sigreturn = 15;
    /// `pause()`: wait for a signal; returns `EINTR` once it has been handled.
    pub const pause = 34;
    /// `rt_sigpending(set, size)`: the signals pending and blocked.
    pub const rt_sigpending = 127;
    /// `rt_sigsuspend(mask, size)`: wait for a signal with `mask` blocked
    /// meanwhile; returns `EINTR` once it has been handled.
    pub const rt_sigsuspend = 130;
    /// `rt_sigtimedwait(set, info, timeout, size) -> signal`: take a
    /// pending signal of `set` without a handler, waiting for one.
    pub const rt_sigtimedwait = 128;
    /// `rt_sigqueueinfo(tgid, sig, info)` and `rt_tgsigqueueinfo(tgid,
    /// tid, sig, info)`: send a signal with a `siginfo` of the caller's,
    /// its value with it (`sigqueue`).
    pub const rt_sigqueueinfo = 129;
    pub const rt_tgsigqueueinfo = 297;
    /// `signalfd(fd, mask, size)` and `signalfd4(..., flags) -> fd`: a
    /// descriptor that signals of `mask` are read from.
    pub const signalfd = 282;
    pub const signalfd4 = 289;
    /// `pread64(fd, buf, count, offset) -> bytes read`, leaving the file's offset.
    pub const pread64 = 17;
    /// `ioctl(fd, request, arg)`: the terminal's, a socket's and a block
    /// device's requests (`syscall.zig`); others `ENOTTY`.
    pub const ioctl = 16;
    /// `writev(fd, iov, iovcnt) -> bytes written`: `write` from several buffers.
    pub const writev = 20;
    /// `sched_yield() -> 0`: give the CPU to another ready thread.
    pub const sched_yield = 24;
    /// `madvise(addr, length, advice) -> 0`.
    pub const madvise = 28;
    /// `shmget(key, size, flags) -> id`, `shmat(id, addr, flags) ->
    /// address`, `shmctl(id, cmd, buf)`, `shmdt(addr)`: System V shared
    /// memory.
    pub const shmget = 29;
    pub const shmat = 30;
    pub const shmctl = 31;
    pub const shmdt = 67;
    /// `dup(fd) -> new fd`, and `dup2(old, new)`.
    pub const dup = 32;
    pub const dup2 = 33;
    /// `stat(path, statbuf)` and `lstat`, which does not follow a link at
    /// the end of the path.
    pub const stat = 4;
    pub const lstat = 6;
    /// `access(path, mode) -> 0`: whether the file is there and may be
    /// used that way.
    pub const access = 21;
    /// `pipe(fds) -> 0`: a pipe's reading and writing descriptors.
    pub const pipe = 22;
    /// `nanosleep(request, remaining) -> 0`.
    pub const nanosleep = 35;
    /// `getitimer(which, value)`, `alarm(seconds) -> seconds left`,
    /// `setitimer(which, new, old)`: the interval timers.
    pub const getitimer = 36;
    pub const alarm = 37;
    pub const setitimer = 38;
    /// `getpid() -> id` of the calling process.
    pub const getpid = 39;
    /// `clone(flags, stack, parent_tid, child_tid, tls) -> thread id`: a new thread.
    pub const clone = 56;
    /// `exit(status)`: terminate the calling thread; the process with it
    /// if it was the last. Does not return.
    pub const exit = 60;
    /// `fork() -> pid`, `vfork() -> pid`: a new process, a copy of this one.
    pub const fork = 57;
    pub const vfork = 58;
    /// `execve(path, argv, envp)`: run another program in this process.
    pub const execve = 59;
    /// `wait4(pid, status, options, rusage) -> pid`: collect a child that ended.
    pub const wait4 = 61;
    /// `waitid(idtype, id, info, options, rusage)`: `wait4` with a `siginfo`.
    pub const waitid = 247;
    /// `inotify_init()`, `inotify_init1(flags)`, `inotify_add_watch(fd,
    /// path, mask)`, `inotify_rm_watch(fd, wd)`: being told of changes.
    pub const inotify_init = 253;
    pub const inotify_add_watch = 254;
    pub const inotify_rm_watch = 255;
    pub const inotify_init1 = 294;
    /// `link(old, new)`, `linkat(olddirfd, old, newdirfd, new, flags)`:
    /// a second name for a file; `symlink(target, path)`,
    /// `symlinkat(target, dirfd, path)`: a symbolic link.
    pub const link = 86;
    pub const symlink = 88;
    pub const linkat = 265;
    pub const symlinkat = 266;
    /// `utimensat(dirfd, path, times, flags)`: a file's access and
    /// modification times (`futimens` with a null path).
    pub const utimensat = 280;
    /// `fallocate(fd, mode, offset, len)`, `fadvise64(fd, offset, len,
    /// advice)` (`posix_fadvise`), `sendfile(out, in, offset, count)`,
    /// `copy_file_range(in, off_in, out, off_out, len, flags)`.
    pub const fallocate = 285;
    pub const fadvise64 = 221;
    /// `sync_file_range(fd, offset, nbytes, flags) -> 0`.
    pub const sync_file_range = 277;
    /// The extended-attribute calls: `setxattr(path, name, value, size,
    /// flags)`, `getxattr(path, name, value, size)`, `listxattr(path, list,
    /// size)`, `removexattr(path, name)`; `l`: a link itself; `f`: a
    /// descriptor.
    pub const setxattr = 188;
    pub const lsetxattr = 189;
    pub const fsetxattr = 190;
    pub const getxattr = 191;
    pub const lgetxattr = 192;
    pub const fgetxattr = 193;
    pub const listxattr = 194;
    pub const llistxattr = 195;
    pub const flistxattr = 196;
    pub const removexattr = 197;
    pub const lremovexattr = 198;
    pub const fremovexattr = 199;
    pub const sendfile = 40;
    pub const copy_file_range = 326;
    /// `getrusage(who, usage)`: CPU time and memory used.
    pub const getrusage = 98;
    /// `times(buf) -> clock ticks since boot`: CPU time used, in clock ticks.
    pub const times = 100;
    /// `getpriority(which, who)` and `setpriority(which, who, prio)`: nice values.
    pub const getpriority = 140;
    pub const setpriority = 141;
    /// `getppid() -> pid` of the parent.
    pub const getppid = 110;
    /// Process groups and sessions.
    pub const setpgid = 109;
    pub const getpgrp = 111;
    pub const setsid = 112;
    pub const getpgid = 121;
    /// `preadv(fd, iov, count, offset)`, `pwritev`, and their `2` forms
    /// with flags; `statx(dirfd, path, flags, mask, buf)`.
    pub const preadv = 295;
    pub const pwritev = 296;
    pub const preadv2 = 327;
    pub const pwritev2 = 328;
    pub const statx = 332;
    /// `execveat(dirfd, path, argv, envp, flags)`.
    pub const execveat = 322;
    /// `kill(pid, signal)`.
    pub const kill = 62;
    /// `uname(buf) -> 0`.
    pub const uname = 63;
    /// `fcntl(fd, command, arg)`.
    pub const fcntl = 72;
    /// `sched_setaffinity(pid, size, mask) -> 0`: accepted if the mask
    /// has a CPU that is up; threads run on any CPU all the same.
    pub const sched_setaffinity = 203;
    /// `time(tloc) -> seconds`.
    pub const time = 201;
    /// `socket(domain, type, protocol) -> fd`: `AF_INET` with
    /// `SOCK_STREAM` (TCP); other families are `EAFNOSUPPORT`.
    pub const socket = 41;
    /// `connect(fd, addr, len)`.
    pub const connect = 42;
    /// `accept(fd, addr, len) -> fd`; `accept4` with flags for the new one.
    pub const accept = 43;
    pub const accept4 = 288;
    /// `sendto(fd, buf, len, flags, addr, addrlen)` and `recvfrom`: on a
    /// connected socket the address is not looked at.
    pub const sendto = 44;
    pub const recvfrom = 45;
    pub const sendmsg = 46;
    pub const recvmsg = 47;
    pub const recvmmsg = 299;
    pub const sendmmsg = 307;
    /// `shutdown(fd, how)`.
    pub const shutdown = 48;
    /// `socketpair(domain, type, protocol, fds)`: two connected sockets
    /// of the Unix domain.
    pub const socketpair = 53;
    /// `bind(fd, addr, len)` and `listen(fd, backlog)`.
    pub const bind = 49;
    pub const listen = 50;
    /// `getsockname(fd, addr, len)` and `getpeername`.
    pub const getsockname = 51;
    pub const getpeername = 52;
    /// `setsockopt(fd, level, name, value, len)` and `getsockopt`.
    pub const setsockopt = 54;
    pub const getsockopt = 55;
    /// `readv(fd, iov, iovcnt) -> bytes read`: `read` into several buffers.
    pub const readv = 19;
    /// `pwrite64(fd, buf, count, offset)`: `write` at an offset.
    pub const pwrite64 = 18;
    /// `fsync(fd)` and `fdatasync(fd)`: what was written to the file is
    /// on the medium when they return 0 (`docs/persistence.md`).
    pub const fsync = 74;
    pub const fdatasync = 75;
    /// `sync()`: everything cached written back and flushed; `syncfs(fd)`:
    /// the same for the filesystem `fd` is on.
    pub const sync = 162;
    pub const syncfs = 306;
    /// `msync(addr, length, flags)`: a shared file mapping's changes to the file.
    pub const msync = 26;
    /// `truncate(path, length)` and `ftruncate(fd, length)`.
    pub const truncate = 76;
    pub const ftruncate = 77;
    /// `rename(old, new)`, `mkdir(path, mode)`, `rmdir(path)`,
    /// `unlink(path)`, and the same relative to directory descriptors.
    pub const rename = 82;
    pub const mkdir = 83;
    /// `umask(mask)`, `chmod(path, mode)`, `fchmodat(dirfd, path, mode)`.
    pub const umask = 95;
    pub const chmod = 90;
    pub const fchmodat = 268;
    /// `fchmodat2(dirfd, path, mode, flags)`: `fchmodat` with flags.
    pub const fchmodat2 = 452;
    /// `chown(path, uid, gid)` and the others of its family.
    pub const chown = 92;
    pub const fchown = 93;
    pub const lchown = 94;
    pub const fchownat = 260;
    pub const rmdir = 84;
    pub const unlink = 87;
    pub const mkdirat = 258;
    pub const unlinkat = 263;
    pub const renameat = 264;
    pub const renameat2 = 316;
    /// `fchmod(fd, mode)`: by the owner or with `CAP_FOWNER` (`EPERM`);
    /// `EROFS` where the bits are not kept.
    pub const fchmod = 91;
    /// `mknod(path, mode, dev)` and `mknodat(dirfd, path, mode, dev)`:
    /// device nodes, FIFOs, files, sockets' names.
    pub const mknod = 133;
    pub const mknodat = 259;
    /// `memfd_create(name, flags)`: a file that exists only in memory.
    pub const memfd_create = 319;
    /// `chdir(path)` and `fchdir(fd)`: the working directory.
    pub const chdir = 80;
    pub const fchdir = 81;
    /// `getdents64(fd, buf, count) -> bytes`: the next entries of a directory.
    pub const getdents64 = 217;
    /// `getcwd(buf, size) -> length with the NUL`.
    pub const getcwd = 79;
    /// `readlink(path, buf, size)`: there are no symbolic links (`EINVAL`).
    pub const readlink = 89;
    /// `gettimeofday(tv, tz) -> 0`.
    pub const gettimeofday = 96;
    /// `getsid(pid) -> session ID`: every process is its own session.
    pub const getsid = 124;
    /// The scheduling policy calls. There is one policy, `SCHED_OTHER`,
    /// with priority 0: `sched_setparam(pid, param)`,
    /// `sched_getparam(pid, param)`, `sched_setscheduler(pid, policy,
    /// param)`, `sched_getscheduler(pid) -> policy`,
    /// `sched_get_priority_max(policy)` and `_min`.
    pub const sched_setparam = 142;
    pub const sched_getparam = 143;
    pub const sched_setscheduler = 144;
    pub const sched_getscheduler = 145;
    pub const sched_get_priority_max = 146;
    pub const sched_get_priority_min = 147;
    /// `sysinfo(info) -> 0`: memory and uptime.
    pub const sysinfo = 99;
    /// `mremap(old, old_size, new_size, flags, new) -> address`: grow or
    /// shrink a mapping where it is.
    pub const mremap = 25;
    /// `sigaltstack(ss, old_ss) -> 0`: the stack signal handlers may run on.
    pub const sigaltstack = 131;
    /// `statfs(path, buf) -> 0`: what kind of filesystem a path is on.
    pub const statfs = 137;
    /// `fstatfs(fd, buf)`: `statfs` of what a descriptor is on.
    pub const fstatfs = 138;
    /// `mount(source, target, type, flags, data) -> 0`: a FAT32 volume
    /// (`"vfat"`) on a block device, read-only (`MS`); `umount2(target,
    /// flags) -> 0` takes it away again. With `MS_BIND`, `MS_REMOUNT`,
    /// `MS_MOVE` or a propagation flag: of a mount there is.
    pub const mount = 165;
    pub const umount2 = 166;
    /// `unshare(flags) -> 0`: with `CLONE_NEWNS`, the calling thread's
    /// mount table is its own from now on, a copy (`view.unshared`);
    /// with `CLONE_FS`, its root, working directory and creation mask.
    pub const unshare = 272;
    /// `chroot(path) -> 0`: the directory is the caller's `/` (its view's
    /// root, `view.rooted`). `pivot_root(new_root, put_old) -> 0`: the
    /// mount at `new_root` is, and the old root's mounts are at `put_old`
    /// (`vfs.pivot`), for every process of the caller's mount table that
    /// had its root (`process.pivotBegin`).
    pub const chroot = 161;
    pub const pivot_root = 155;
    /// `reboot(magic1, magic2, cmd, arg)`: restart, halt or power off the
    /// machine. The magic numbers and the commands are Linux's, and only
    /// a thread with `CAP_SYS_BOOT` may call it, as on Linux. The filesystems are synced and unmounted and the
    /// network's lease given back before the firmware ends the machine;
    /// Linux leaves that to the caller, MyOS does it here.
    pub const reboot = 169;
    /// The identity calls: each thread has a real, effective, saved and
    /// filesystem user and group, and supplementary groups (`cred.zig`),
    /// Linux's credentials.
    pub const getuid = 102;
    pub const getgid = 104;
    pub const geteuid = 107;
    pub const getegid = 108;
    pub const getgroups = 115;
    pub const getresuid = 118;
    pub const getresgid = 120;
    /// The `set*id` calls and `setgroups`.
    pub const setuid = 105;
    pub const setgid = 106;
    pub const setreuid = 113;
    pub const setregid = 114;
    pub const setgroups = 116;
    pub const setresuid = 117;
    pub const setresgid = 119;
    pub const setfsuid = 122;
    pub const setfsgid = 123;
    /// `capget(header, data)` and `capset`: a thread's capability sets
    /// (`CapHeader`, `CapData`).
    pub const capget = 125;
    pub const capset = 126;
    /// `mlock(addr, length) -> 0` and `munlock`: the pages marked locked
    /// and counted against `RLIMIT_MEMLOCK` (memory is never paged out);
    /// `mlock2` with its one flag, `MLOCK_ONFAULT`.
    pub const mlock = 149;
    pub const munlock = 150;
    pub const mlock2 = 325;
    /// `sethostname(name, len)` and `setdomainname`: the machine's names
    /// that `uname` says (`CAP_SYS_ADMIN`).
    pub const sethostname = 170;
    pub const setdomainname = 171;
    /// `prctl(option, ...)`: the options of `PR`; others `EINVAL`.
    pub const prctl = 157;
    /// `arch_prctl(code, addr)`: get or set the thread's FS or GS base (`ARCH`).
    pub const arch_prctl = 158;
    /// `gettid() -> id` of the calling thread.
    pub const gettid = 186;
    /// `tkill(tid, signal)`.
    pub const tkill = 200;
    /// `futex(addr, op, value, timeout, addr2, value3)`.
    pub const futex = 202;
    /// `sched_getaffinity(pid, size, mask) -> bytes written`.
    pub const sched_getaffinity = 204;
    /// `set_tid_address(ptr) -> id` of the calling thread; `ptr` is where
    /// the thread's exit is to be announced.
    pub const set_tid_address = 218;
    /// `timer_create(clock, sevp, timerid) -> 0`, `timer_settime(timerid,
    /// flags, new, old)`, `timer_gettime(timerid, curr)`,
    /// `timer_getoverrun(timerid) -> overruns`, `timer_delete(timerid)`.
    pub const timer_create = 222;
    pub const timer_settime = 223;
    pub const timer_gettime = 224;
    pub const timer_getoverrun = 225;
    pub const timer_delete = 226;
    /// `clock_gettime(clock, timespec) -> 0`.
    pub const clock_gettime = 228;
    /// `clock_getres(clock, timespec) -> 0`.
    pub const clock_getres = 229;
    /// `clock_nanosleep(clock, flags, request, remaining) -> 0`.
    pub const clock_nanosleep = 230;
    /// `exit_group(status)`: terminate the calling process, all threads.
    pub const exit_group = 231;
    /// `tgkill(pid, tid, signal)`.
    pub const tgkill = 234;
    /// `openat(dirfd, path, flags, mode) -> fd`.
    pub const openat = 257;
    /// `newfstatat(dirfd, path, statbuf, flags) -> 0`: `stat` by path, or
    /// of `dirfd` itself with `AT_EMPTY_PATH`.
    pub const newfstatat = 262;
    /// `readlinkat(dirfd, path, buf, size)`.
    pub const readlinkat = 267;
    /// `eventfd(initval)`, `eventfd2(initval, flags)`: a counter to wait on.
    pub const eventfd = 284;
    pub const eventfd2 = 290;
    /// `timerfd_create(clockid, flags) -> fd`, `timerfd_settime(fd, flags,
    /// new, old)`, `timerfd_gettime(fd, curr)`: a timer read as a
    /// descriptor.
    pub const timerfd_create = 283;
    pub const timerfd_settime = 286;
    pub const timerfd_gettime = 287;
    /// `epoll_create(size)`, `epoll_create1(flags)`, `epoll_ctl(epfd, op,
    /// fd, event)`, `epoll_wait(epfd, events, max, timeout_ms)`,
    /// `epoll_pwait(..., sigmask, sigsetsize)`, `epoll_pwait2(..., timeout
    /// as timespec, sigmask, sigsetsize)`.
    pub const epoll_create = 213;
    pub const epoll_wait = 232;
    pub const epoll_ctl = 233;
    pub const epoll_pwait = 281;
    pub const epoll_create1 = 291;
    pub const epoll_pwait2 = 441;
    /// `clone3(args, size) -> thread ID`: `clone` with its arguments in a
    /// structure.
    pub const clone3 = 435;
    /// `close_range(first, last, flags) -> 0`: close (or mark
    /// close-on-exec) the descriptors from `first` to `last`.
    pub const close_range = 436;
    /// `pidfd_open(pid, flags) -> fd`: a descriptor for the process `pid`;
    /// `pidfd_send_signal(pidfd, sig, info, flags) -> 0`: a signal sent
    /// through one.
    pub const pidfd_open = 434;
    pub const pidfd_send_signal = 424;
    /// MyOS's own, above every Linux number (Linux will not come near
    /// it): `myos_view(paths, count)` narrows the caller's view of the
    /// filesystem to `count` absolute paths (`view.zig`).
    pub const myos_view = 1024;
    /// `myos_rights(fd, mask)`: keep only the rights of `mask` on the
    /// descriptor `fd` (`process.Rights`), and return those it has.
    pub const myos_rights = 1025;
    /// `myos_net(rules, count)`: narrow what of the network the caller
    /// may use to the `count` rules (`NetRule`) at `rules`; none: no
    /// network (`netgrant.zig`).
    pub const myos_net = 1026;
    /// `myos_ids(users, nusers, groups, ngroups)`: narrow the users and
    /// groups the caller's view lets it take to the `u32` lists at
    /// `users` and `groups` (`viewids.zig`).
    pub const myos_ids = 1027;
    /// `myos_names(names, count)`: narrow the abstract Unix-domain names
    /// the caller may bind to those that begin with one of the `count`
    /// prefixes at `names` (`struct iovec` each); none: no abstract name
    /// (`view.zig`).
    pub const myos_names = 1028;
    /// `myos_socket_net(fd, rules, count)`: narrow what may still be
    /// done with the socket `fd` to the `count` rules (`NetRule`) at
    /// `rules`; the socket carries that to whoever holds it
    /// (`netgrant.zig`).
    pub const myos_socket_net = 1029;
    /// `myos_view_move(moves, count)`: the caller's view shows directories
    /// at other places: `count` pairs (`ViewMove`) of a path shown and
    /// the directory it is, one of them shown at `/` (the view's root,
    /// `view.rooted`), the others mounted below it (`vfs.bind`).
    pub const myos_view_move = 1030;
    /// `myos_profiles(table, len)`: the table of profiles the kernel applies
    /// at `execve` replaced whole by the `len` bytes at `table`; with both 0,
    /// the number of programs of the table loaded (`profiles.zig`).
    pub const myos_profiles = 1031;
    /// `myos_revoke(fd)`: take back the open file of `fd` from every
    /// descriptor on it, in every process (`revoke.zig`); needs the
    /// descriptor's `revoke` right.
    pub const myos_revoke = 1032;
    /// `myos_end_session(session)`: `SIGKILL` to every process of the
    /// login session `session` (`/proc/<pid>/sessionid`), in one step;
    /// how many had not ended yet. Needs `CAP_KILL`.
    pub const myos_end_session = 1033;
    /// `faccessat(dirfd, path, mode)` and `faccessat2(..., flags)`.
    pub const faccessat = 269;
    pub const faccessat2 = 439;
    /// `set_robust_list(head, size) -> 0`: the list of locks to release
    /// if the thread dies holding them (`robust.zig`).
    pub const set_robust_list = 273;
    /// `get_robust_list(tid, head, len)`: what `set_robust_list` registered.
    pub const get_robust_list = 274;
    /// `rseq(area, len, flags, sig)`: register the thread's restartable-sequence area.
    pub const rseq = 334;
    /// `getcpu(cpu, node, cache)`: the CPU and NUMA node the caller runs on.
    pub const getcpu = 309;
    /// `pipe2(fds, flags) -> 0`: `pipe` with `O_NONBLOCK` and `O_CLOEXEC`.
    pub const pipe2 = 293;
    /// `dup3(old, new, flags) -> new`.
    pub const dup3 = 292;
    /// `flock(fd, operation) -> 0`: an advisory lock on the whole file.
    pub const flock = 73;
    /// `prlimit64(pid, resource, new, old) -> 0`.
    pub const prlimit64 = 302;
    /// `getrlimit(resource, old)` and `setrlimit(resource, new)`: `prlimit64`
    /// for the caller.
    pub const getrlimit = 97;
    pub const setrlimit = 160;
    /// `getrandom(buf, length, flags) -> bytes written`.
    pub const getrandom = 318;
    /// `get_mempolicy(mode, nodemask, maxnode, addr, flags) -> 0`: there
    /// is one memory node and the default policy.
    pub const get_mempolicy = 239;
    /// `membarrier(command, flags, cpu)`: make every CPU running the
    /// process pass a memory barrier.
    pub const membarrier = 324;

    /// A base far above Linux's range (under 500) and below the x32 bit
    /// (0x4000_0000). No call of the kernel's is numbered from it: MyOS's
    /// own calls are the ones above from 1024 (`myos_view` and the rest).
    /// The test kernel answers a few of its own from + 0x100.
    pub const PRIVATE_BASE = 0x4D59_00; // "MY"
};

/// Error numbers. A failing syscall returns the negated value in RAX.
pub const E = enum(u16) {
    /// Operation not permitted.
    PERM = 1,
    /// No such file or directory.
    NOENT = 2,
    /// No such process.
    SRCH = 3,
    /// Interrupted: the call was cut short.
    INTR = 4,
    /// Input/output error (a read of the terminal from the background
    /// that cannot be stopped for it).
    IO = 5,
    /// No such device or address: a FIFO opened for writing, without
    /// waiting, that nobody reads.
    NXIO = 6,
    /// Argument list too long.
    @"2BIG" = 7,
    /// Exec format error: not a program MyOS can load.
    NOEXEC = 8,
    /// Bad file descriptor.
    BADF = 9,
    /// No child processes (`wait4`).
    CHILD = 10,
    /// Resource temporarily unavailable: a limit on processes was reached.
    AGAIN = 11,
    /// Permission denied.
    ACCES = 13,
    /// Out of memory.
    NOMEM = 12,
    /// Bad address: a pointer argument is outside user space or not mapped.
    FAULT = 14,
    /// Already exists.
    EXIST = 17,
    /// `mount`'s source is not a block device.
    NOTBLK = 15,
    /// No such device: the object cannot be mapped.
    /// Device or resource busy: a mount point cannot be removed.
    BUSY = 16,
    /// A rename from one filesystem to another.
    XDEV = 18,
    NODEV = 19,
    /// Not a directory.
    NOTDIR = 20,
    /// Is a directory.
    ISDIR = 21,
    /// The result does not fit the buffer.
    RANGE = 34,
    /// Directory not empty.
    NOTEMPTY = 39,
    /// No data available: nobody at the other end (`SO_PEERGROUPS`).
    NODATA = 61,
    /// Timer expired: a GPU's work given up on as hung (a fence's error).
    TIME = 62,
    /// Too many symbolic links.
    LOOP = 40,
    /// Address family not supported.
    AFNOSUPPORT = 97,
    /// Invalid argument.
    INVAL = 22,
    /// Not a terminal: the descriptor has no such `ioctl`.
    NOTTY = 25,
    /// Too many open files in this process.
    MFILE = 24,
    /// Read-only file system.
    ROFS = 30,
    /// File name too long.
    NAMETOOLONG = 36,
    /// Resource deadlock would occur (a record lock's wait).
    DEADLK = 35,
    /// No locks available (`flock`).
    NOLCK = 37,
    /// Function not implemented: unknown syscall number.
    NOSYS = 38,
    /// Text file busy: a program runs from the file, which is to be
    /// written, or the file is open for writing, and is to be run.
    TXTBSY = 26,
    /// File too large.
    FBIG = 27,
    /// No space left on the device.
    NOSPC = 28,
    /// Illegal seek: the descriptor has no position.
    SPIPE = 29,
    /// Broken pipe: nobody is left to read what is written.
    PIPE = 32,
    /// A number out of the range a call takes.
    DOM = 33,
    /// A value too large for its type (a lock range past the largest offset).
    OVERFLOW = 75,
    /// Operation not supported (`EOPNOTSUPP`).
    OPNOTSUPP = 95,
    /// Too many links (`EMLINK`): a file with the most names a filesystem allows.
    MLINK = 31,
    /// The time ran out.
    TIMEDOUT = 110,
    /// Not a socket.
    NOTSOCK = 88,
    /// A destination is needed and none was given.
    DESTADDRREQ = 89,
    /// The message is longer than can be sent in one piece.
    MSGSIZE = 90,
    /// The protocol is the wrong one for the socket's type.
    PROTOTYPE = 91,
    /// No such option at that level.
    NOPROTOOPT = 92,
    /// The protocol is not there.
    PROTONOSUPPORT = 93,
    /// The family has no sockets of that type.
    SOCKTNOSUPPORT = 94,
    /// The address is in use.
    ADDRINUSE = 98,
    /// The address is not one of this machine's.
    ADDRNOTAVAIL = 99,
    /// The interface is down.
    NETDOWN = 100,
    /// No way to that network.
    NETUNREACH = 101,

    /// The peer reset the connection.
    CONNRESET = 104,
    /// No buffer room for it (a control message longer than one may be).
    NOBUFS = 105,
    /// The socket is connected already.
    ISCONN = 106,
    /// The socket is not connected.
    NOTCONN = 107,
    /// Nobody listens there.
    CONNREFUSED = 111,
    /// No way to that host.
    HOSTUNREACH = 113,
    /// A connection is being made already.
    ALREADY = 114,
    /// The connection is being made (`connect` without waiting).
    INPROGRESS = 115,
    /// What the call worked on is gone (a GPU context its device lost).
    CANCELED = 125,
};

/// Largest error number a syscall result can encode, as on Linux: results
/// from -4095 to -1 are errors, everything else is a value.
pub const MAX_ERRNO = 4095;

/// The syscall result for error `e`: `-errno` as an unsigned register value.
pub fn err(e: E) u64 {
    return @bitCast(-@as(i64, @backingInt(e)));
}

/// True if the syscall result `ret` is an error (`-4095...-1`).
pub fn isError(ret: u64) bool {
    return ret > ~@as(u64, MAX_ERRNO);
}

/// The error number in the syscall result `ret`, or 0 if it is not an error.
pub fn errno(ret: u64) u16 {
    return if (isError(ret)) @intCast(0 -% ret) else 0;
}

/// Most bytes one `read` or `write` transfers; longer counts are shortened
/// to this (Linux's `MAX_RW_COUNT`: 2 GiB minus one page).
pub const MAX_RW_COUNT: u64 = 0x7FFF_F000;

/// Longest path, including the terminating NUL: Linux's `PATH_MAX`.
pub const PATH_MAX = 4096;

/// `getdents64`: bytes of a `struct linux_dirent64` before the name
/// (inode number, offset of the next entry, record length, type), and the
/// types.
pub const DIRENT_HEADER = 19;
/// Directory entry types (`d_type`).
pub const DT = struct {
    pub const UNKNOWN = 0;
    pub const FIFO = 1;
    pub const CHR = 2;
    pub const BLK = 6;
    pub const DIR = 4;
    pub const REG = 8;
    pub const LNK = 10;
    pub const SOCK = 12;
};

/// `open` flags (Linux's values). Only read-only opens are supported.
pub const O = struct {
    pub const RDONLY = 0;
    pub const WRONLY = 1;
    pub const RDWR = 2;
    /// Mask of the access mode bits.
    pub const ACCMODE = 3;
    pub const CREAT = 0o100;
    pub const EXCL = 0o200;
    pub const NOCTTY = 0o400;
    pub const TRUNC = 0o1000;
    pub const APPEND = 0o2000;
    pub const NONBLOCK = 0o4000;
    pub const DIRECTORY = 0o200000;
    pub const NOFOLLOW = 0o400000;
    /// No access time kept: only for the file's owner or `CAP_FOWNER`.
    pub const NOATIME = 0o1000000;
    pub const CLOEXEC = 0o2000000;
    /// A descriptor of the name only: nothing is opened (`open_file.zig`).
    pub const PATH = 0o10000000;
};

/// The low 8 bits of an exit status are what the parent sees, as on Linux.
pub fn exitStatus(code: u64) u64 {
    return code & 0xFF;
}

/// Descriptors every process starts with: 0 (input), 1 and 2 (the console).
pub const STDIN = 0;
pub const STDOUT = 1;
pub const STDERR = 2;

/// `prctl` options MyOS offers.
pub const PR = struct {
    pub const SET_PDEATHSIG = 1;
    pub const GET_PDEATHSIG = 2;
    pub const GET_DUMPABLE = 3;
    pub const SET_DUMPABLE = 4;
    pub const GET_KEEPCAPS = 7;
    pub const SET_KEEPCAPS = 8;
    pub const SET_NAME = 15;
    pub const GET_NAME = 16;
    pub const CAPBSET_READ = 23;
    pub const CAPBSET_DROP = 24;
    pub const GET_SECUREBITS = 27;
    pub const SET_SECUREBITS = 28;
    pub const SET_TIMERSLACK = 29;
    pub const GET_TIMERSLACK = 30;
    pub const SET_CHILD_SUBREAPER = 36;
    pub const GET_CHILD_SUBREAPER = 37;
    pub const SET_NO_NEW_PRIVS = 38;
    pub const GET_NO_NEW_PRIVS = 39;
    pub const CAP_AMBIENT = 47;
    /// `PR_CAP_AMBIENT`'s operations.
    pub const CAP_AMBIENT_IS_SET = 1;
    pub const CAP_AMBIENT_RAISE = 2;
    pub const CAP_AMBIENT_LOWER = 3;
    pub const CAP_AMBIENT_CLEAR_ALL = 4;
};

/// `capget` and `capset`'s header: `struct __user_cap_header_struct`.
pub const CapHeader = extern struct {
    version: u32,
    pid: i32,
};

/// One 32-bit part of each set: `struct __user_cap_data_struct`. Version 1
/// has one (capabilities 0 to 31), versions 2 and 3 two.
pub const CapData = extern struct {
    effective: u32 = 0,
    permitted: u32 = 0,
    inheritable: u32 = 0,
};

/// The header's versions (`_LINUX_CAPABILITY_VERSION_1` to `_3`).
pub const CAP_VERSION = struct {
    pub const V1: u32 = 0x19980330;
    pub const V2: u32 = 0x20071026;
    pub const V3: u32 = 0x20080522;
};

/// `arch_prctl` codes.
pub const ARCH = struct {
    pub const SET_GS = 0x1001;
    pub const SET_FS = 0x1002;
    pub const GET_FS = 0x1003;
    pub const GET_GS = 0x1004;
};

/// One buffer of a `writev`: `struct iovec`.
pub const IoVec = extern struct {
    base: u64,
    len: u64,
};
/// Most buffers one `writev` takes (Linux's `IOV_MAX`).
pub const IOV_MAX = 1024;

/// Keys of the auxiliary vector a program finds on its initial stack, above
/// the environment: pairs of key and value, ended by `NULL`.
pub const AT = struct {
    pub const NULL = 0;
    /// Address of the program headers in memory, their size and number.
    pub const PHDR = 3;
    pub const PHENT = 4;
    pub const PHNUM = 5;
    pub const PAGESZ = 6;
    /// Where the interpreter was loaded; 0 without one.
    pub const BASE = 7;
    pub const FLAGS = 8;
    pub const ENTRY = 9;
    pub const UID = 11;
    pub const EUID = 12;
    pub const GID = 13;
    pub const EGID = 14;
    /// Address of the string "x86_64".
    pub const PLATFORM = 15;
    /// CPUID.1:EDX.
    pub const HWCAP = 16;
    /// More of them; bit 1 says `rdfsbase` and the like may be used.
    pub const HWCAP2 = 26;
    /// Clock ticks per second for `times`.
    pub const CLKTCK = 17;
    pub const SECURE = 23;
    /// Address of 16 random bytes.
    pub const RANDOM = 25;
    /// Address of the path the program was started with.
    pub const EXECFN = 31;
    /// Where the vDSO is: its ELF header.
    pub const SYSINFO_EHDR = 33;
    /// A pair to be passed over.
    pub const IGNORE = 1;
};

/// Most bytes the arguments and the environment of a new program may
/// take together: each string with its NUL, and the pointer to it. Linux
/// allows a quarter of the stack limit, which is this for its default of
/// 8 MiB (`bprm_stack_limits`).
pub const ARG_MAX = 2 * 1024 * 1024;
/// Most bytes of one argument or environment string, its NUL included:
/// Linux's `MAX_ARG_STRLEN`, 32 pages.
pub const ARG_STRLEN_MAX = 131072;

/// `mmap` and `mprotect` permissions.
pub const PROT = struct {
    pub const NONE = 0;
    pub const READ = 1;
    pub const WRITE = 2;
    pub const EXEC = 4;
};

/// `mremap` flags.
pub const MREMAP = struct {
    pub const MAYMOVE = 1;
    pub const FIXED = 2;
};

/// `mount` flags: those it takes (the rest are `EINVAL`).
pub const MS = struct {
    pub const RDONLY = 1;
    pub const NOSUID = 2;
    pub const NODEV = 4;
    pub const NOEXEC = 8;
    pub const SILENT = 0x8000;
    pub const NOATIME = 0x400;
    pub const NODIRATIME = 0x800;
    pub const RELATIME = 0x200000;
    /// What is asked of a mount there is, or of the caller's table: its
    /// flags or its filesystem's changed, a directory mounted at another
    /// place too, a mount moved, and how mounts spread to other tables
    /// (none do: every table is private).
    pub const REMOUNT = 0x20;
    pub const BIND = 0x1000;
    pub const MOVE = 0x2000;
    pub const REC = 0x4000;
    pub const UNBINDABLE = 0x20000;
    pub const PRIVATE = 0x40000;
    pub const SLAVE = 0x80000;
    pub const SHARED = 0x100000;
    pub const SPREAD = UNBINDABLE | PRIVATE | SLAVE | SHARED;
    /// With one of these, `mount` makes no new filesystem's mount.
    pub const CHANGES = REMOUNT | BIND | MOVE | SPREAD;
    /// The bits that ask for nothing a read-only volume does not do already.
    pub const ACCEPTED = RDONLY | NOSUID | NODEV | NOEXEC | SILENT | NOATIME | NODIRATIME | RELATIME;
    /// The magic number old programs put in the high half (ignored, as on Linux).
    pub const MGC_MASK = 0xFFFF_0000;
    pub const MGC_VAL = 0xC0ED_0000;
};

/// `umount2` flags: `UMOUNT_NOFOLLOW` is taken, and `MNT_DETACH` for a
/// mount made by a bind or a move; forcing and expiring are not
/// (`EINVAL`), nor detaching any other mount.
pub const UMOUNT = struct {
    pub const FORCE = 1;
    pub const DETACH = 2;
    pub const EXPIRE = 4;
    pub const NOFOLLOW = 8;
};

/// `msync` flags.
pub const MSYNC = struct {
    pub const ASYNC = 1;
    pub const INVALIDATE = 2;
    pub const SYNC = 4;
};

/// `mmap` flags.
pub const MAP = struct {
    pub const SHARED = 0x01;
    pub const PRIVATE = 0x02;
    pub const FIXED = 0x10;
    pub const ANONYMOUS = 0x20;
    /// Ignored, as on Linux.
    pub const DENYWRITE = 0x0800;
    /// Locked from the start (`mlock`'s limit and capability).
    pub const LOCKED = 0x2000;
    pub const NORESERVE = 0x4000;
    pub const STACK = 0x20000;
    pub const FIXED_NOREPLACE = 0x100000;
};

/// `madvise` advice.
pub const MADV = struct {
    pub const NORMAL = 0;
    pub const RANDOM = 1;
    pub const SEQUENTIAL = 2;
    pub const WILLNEED = 3;
    pub const DONTNEED = 4;
    pub const FREE = 8;
    pub const REMOVE = 9;
    pub const DONTFORK = 10;
    pub const DOFORK = 11;
    pub const MERGEABLE = 12;
    pub const UNMERGEABLE = 13;
    pub const HUGEPAGE = 14;
    pub const NOHUGEPAGE = 15;
    pub const DONTDUMP = 16;
    pub const DODUMP = 17;
    pub const WIPEONFORK = 18;
    pub const KEEPONFORK = 19;
    pub const COLD = 20;
    pub const PAGEOUT = 21;
    pub const POPULATE_READ = 22;
    pub const POPULATE_WRITE = 23;
    pub const DONTNEED_LOCKED = 24;
    pub const COLLAPSE = 25;
    pub const HWPOISON = 100;
    pub const SOFT_OFFLINE = 101;
    pub const GUARD_INSTALL = 102;
    pub const GUARD_REMOVE = 103;
};

/// Signal numbers go from 1 to this.
pub const NSIG = 64;
pub const SIGKILL = 9;
pub const SIGSEGV = 11;
pub const SIGCHLD = 17;
pub const SIGSTOP = 19;
pub const SIGCONT = 18;
/// A signal mask is this many bytes: one bit per signal.
pub const SIGSET_SIZE = 8;

/// `struct sigaction` as the kernel takes it from `rt_sigaction`.
pub const SigAction = extern struct {
    /// The handler's address, or `SIG_DFL` (0) or `SIG_IGN` (1).
    handler: u64 = 0,
    flags: u64 = 0,
    restorer: u64 = 0,
    mask: u64 = 0,
};

/// `rt_sigprocmask`'s `how`.
pub const SIG = struct {
    pub const BLOCK = 0;
    pub const UNBLOCK = 1;
    pub const SETMASK = 2;
};

/// `stack_t` of `sigaltstack`.
pub const SigStack = extern struct {
    sp: u64 = 0,
    flags: i32 = SS.DISABLE,
    size: u64 = 0,
};

/// `sigaltstack` flags and sizes.
pub const SS = struct {
    pub const ONSTACK = 1;
    pub const DISABLE = 2;
    /// Smallest alternate stack (`MINSIGSTKSZ`).
    pub const MIN_SIZE = 2048;
};

/// `struct pollfd`.
pub const PollFd = extern struct {
    fd: i32,
    events: i16,
    revents: i16,
};

/// `poll` events.
pub const POLL = struct {
    pub const IN = 0x001;
    /// Something exceptional to read (`POLLPRI`): what `select`'s third
    /// set asks for. Nothing here reports it.
    pub const PRI = 0x002;
    pub const OUT = 0x004;
    pub const ERR = 0x008;
    pub const HUP = 0x010;
    /// The peer has closed its side of a connection (`POLLRDHUP`).
    pub const RDHUP = 0x2000;
    pub const NVAL = 0x020;
    /// Reported with `IN` and `OUT` when asked for (as Linux's pipes and
    /// sockets do).
    pub const RDNORM = 0x040;
    pub const WRNORM = 0x100;
};

/// `struct timespec`.
pub const TimeSpec = extern struct {
    sec: i64,
    nsec: i64,
};

/// Clock IDs (`clock_gettime` and the rest).
pub const CLOCK = struct {
    pub const REALTIME = 0;
    pub const MONOTONIC = 1;
    pub const PROCESS_CPUTIME_ID = 2;
    pub const THREAD_CPUTIME_ID = 3;
    pub const MONOTONIC_RAW = 4;
    pub const REALTIME_COARSE = 5;
    pub const MONOTONIC_COARSE = 6;
    pub const BOOTTIME = 7;
    pub const REALTIME_ALARM = 8;
    pub const BOOTTIME_ALARM = 9;
    pub const TAI = 11;
};

/// `futex` operations: the low bits of `op`, and its flags.
pub const FUTEX = struct {
    pub const WAIT = 0;
    pub const WAKE = 1;
    pub const REQUEUE = 3;
    pub const CMP_REQUEUE = 4;
    pub const WAIT_BITSET = 9;
    pub const WAKE_BITSET = 10;
    pub const CMD_MASK = 0x7F;
    pub const PRIVATE = 0x80;
    pub const CLOCK_REALTIME = 0x100;
};

/// `openat`'s "relative to the current directory".
pub const AT_FDCWD: i32 = -100;

/// `struct stat`.
pub const Stat = extern struct {
    dev: u64 = 0,
    ino: u64 = 0,
    nlink: u64 = 1,
    mode: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    _pad0: u32 = 0,
    rdev: u64 = 0,
    size: i64 = 0,
    blksize: i64 = 4096,
    blocks: i64 = 0,
    atime: TimeSpec = .{ .sec = 0, .nsec = 0 },
    mtime: TimeSpec = .{ .sec = 0, .nsec = 0 },
    ctime: TimeSpec = .{ .sec = 0, .nsec = 0 },
    _unused: [3]i64 = .{ 0, 0, 0 },
};

/// `utimensat`'s special nanosecond values.
pub const UTIME_NOW = (1 << 30) - 1;
pub const UTIME_OMIT = (1 << 30) - 2;

/// File types in `Stat.mode`.
pub const S = struct {
    /// Mask of the file type bits.
    pub const IFMT = 0o170000;
    pub const IFCHR = 0o020000;
    pub const IFBLK = 0o060000;
    pub const IFIFO = 0o010000;
    pub const IFREG = 0o100000;
    pub const IFDIR = 0o040000;
    pub const IFLNK = 0o120000;
    pub const IFSOCK = 0o140000;
};

/// `lseek`'s `whence`.
pub const SEEK = struct {
    pub const SET = 0;
    pub const CUR = 1;
    pub const END = 2;
};

/// `struct utsname`: six strings of 65 bytes.
pub const UtsName = extern struct {
    sysname: [65]u8 = @splat(0),
    nodename: [65]u8 = @splat(0),
    release: [65]u8 = @splat(0),
    version: [65]u8 = @splat(0),
    machine: [65]u8 = @splat(0),
    domainname: [65]u8 = @splat(0),
};

/// `struct rlimit`.
pub const RLimit = extern struct {
    cur: u64,
    max: u64,
};
pub const RLIM_INFINITY: u64 = ~@as(u64, 0);
/// Resource-limit numbers (`getrlimit`, `prlimit64`).
pub const RLIMIT = struct {
    pub const CPU = 0;
    pub const FSIZE = 1;
    pub const DATA = 2;
    pub const STACK = 3;
    pub const NPROC = 6;
    pub const NOFILE = 7;
    pub const MEMLOCK = 8;
    pub const AS = 9;
    pub const SIGPENDING = 11;
    pub const NICE = 13;
    pub const RTPRIO = 14;
    /// The number of resources (`RLIM_NLIMITS`).
    pub const COUNT = 16;
};

/// `sync_file_range` flags.
pub const SYNC_FILE_RANGE = struct {
    pub const WAIT_BEFORE = 1;
    pub const WRITE = 2;
    pub const WAIT_AFTER = 4;
};

/// Extended attributes: `setxattr` flags, and the longest name.
pub const XATTR = struct {
    pub const CREATE = 1;
    pub const REPLACE = 2;
    pub const NAME_MAX = 255;
};

/// `membarrier` commands.
pub const MEMBARRIER = struct {
    pub const QUERY = 0;
    pub const PRIVATE_EXPEDITED = 1 << 3;
    pub const REGISTER_PRIVATE_EXPEDITED = 1 << 4;
};

/// `struct sysinfo`.
pub const SysInfo = extern struct {
    uptime: i64 = 0,
    loads: [3]u64 = .{ 0, 0, 0 },
    totalram: u64 = 0,
    freeram: u64 = 0,
    sharedram: u64 = 0,
    bufferram: u64 = 0,
    totalswap: u64 = 0,
    freeswap: u64 = 0,
    procs: u16 = 0,
    _pad: u16 = 0,
    _pad2: u32 = 0,
    totalhigh: u64 = 0,
    freehigh: u64 = 0,
    /// Size of the unit the memory fields are in, in bytes.
    mem_unit: u32 = 1,
    _reserved: u32 = 0,
};

/// `struct statfs`.
pub const StatFs = extern struct {
    type: i64 = 0,
    bsize: i64 = 4096,
    blocks: u64 = 0,
    bfree: u64 = 0,
    bavail: u64 = 0,
    files: u64 = 0,
    ffree: u64 = 0,
    fsid: [2]i32 = .{ 0, 0 },
    namelen: i64 = 255,
    frsize: i64 = 4096,
    flags: i64 = 1, // read-only
    spare: [4]i64 = .{ 0, 0, 0, 0 },
};
/// `statfs`'s `f_flags`: the mount's flags (Linux's `ST_*`), and that
/// they are given at all (`ST_VALID`, which glibc's `statvfs` takes them
/// by, instead of reading `/proc/mounts`).
pub const ST = struct {
    pub const RDONLY = 0x1;
    pub const NOSUID = 0x2;
    pub const NODEV = 0x4;
    pub const NOEXEC = 0x8;
    pub const VALID = 0x20;
    pub const RELATIME = 0x1000;
};

/// The magic number of a RAM-backed filesystem (`TMPFS_MAGIC`), which is
/// the nearest thing to the initrd.
pub const TMPFS_MAGIC = 0x01021994;

/// `access` modes and `AT_*` flags of the path calls.
pub const ACCESS = struct {
    pub const F_OK = 0;
    pub const X_OK = 1;
    pub const W_OK = 2;
    pub const R_OK = 4;
};
pub const AT_EMPTY_PATH = 0x1000;
/// `linkat`: link what a symbolic link points to.
pub const AT_SYMLINK_FOLLOW = 0x400;
pub const AT_SYMLINK_NOFOLLOW = 0x100;
/// Size of the structure `set_robust_list` registers.
pub const ROBUST_LIST_HEAD_SIZE = 24;

/// `struct clone_args` of `clone3`, as far as its first version goes
/// (64 bytes); later versions add fields at the end.
pub const CloneArgs = extern struct {
    flags: u64,
    pidfd: u64,
    child_tid: u64,
    parent_tid: u64,
    exit_signal: u64,
    /// Lowest address of the new thread's stack, and its size.
    stack: u64,
    stack_size: u64,
    tls: u64,
};

/// Scheduling policies. Only `OTHER` exists; `BATCH` and `IDLE` are the
/// same thing to this scheduler and are refused rather than ignored.
pub const SCHED = struct {
    pub const OTHER = 0;
    pub const FIFO = 1;
    pub const RR = 2;
};

/// `unlinkat`: remove a directory, as `rmdir` does.
pub const AT_REMOVEDIR = 0x200;

/// `struct termios` as the kernel has it (`TCGETS`, `TCSETS`).
pub const Termios = extern struct {
    iflag: u32 = 0,
    oflag: u32 = 0,
    cflag: u32 = 0,
    lflag: u32 = 0,
    line: u8 = 0,
    cc: [19]u8 = @splat(0),
};

/// The terminal's `termios` flags and control characters.
pub const TERMIOS = struct {
    // iflag
    pub const ICRNL = 0o400;
    // oflag
    pub const OPOST = 0o1;
    pub const ONLCR = 0o4;
    // cflag
    pub const B38400 = 0o17;
    pub const CS8 = 0o60;
    pub const CREAD = 0o200;
    // lflag
    pub const ISIG = 0o1;
    pub const ICANON = 0o2;
    pub const ECHO = 0o10;
    pub const ECHOE = 0o20;
    pub const ECHOK = 0o40;
    // cc
    pub const VINTR = 0;
    pub const VERASE = 2;
    pub const VKILL = 3;
    pub const VEOF = 4;
    pub const VTIME = 5;
    pub const VMIN = 6;
};

/// `struct winsize` (`TIOCGWINSZ`).
pub const WinSize = extern struct {
    rows: u16,
    cols: u16,
    xpixel: u16 = 0,
    ypixel: u16 = 0,
};

/// The terminal's `ioctl` requests.
pub const TIOC = struct {
    pub const TCGETS = 0x5401;
    pub const TCSETS = 0x5402;
    pub const TCSETSW = 0x5403;
    pub const TCSETSF = 0x5404;
    pub const TCSBRK = 0x5409;
    pub const TCXONC = 0x540A;
    pub const TCFLSH = 0x540B;
    pub const TIOCSCTTY = 0x540E;
    pub const TIOCGPGRP = 0x540F;
    pub const TIOCSPGRP = 0x5410;
    pub const TIOCOUTQ = 0x5411;
    pub const TIOCGWINSZ = 0x5413;
    pub const TIOCSWINSZ = 0x5414;
    pub const FIONREAD = 0x541B;
    pub const FIONBIO = 0x5421;
    pub const FIONCLEX = 0x5450;
    pub const FIOCLEX = 0x5451;
    pub const TIOCNOTTY = 0x5422;
    pub const TIOCGSID = 0x5429;
    pub const TIOCGPTN = 0x8004_5430;
    pub const TIOCSPTLCK = 0x4004_5431;
    pub const TIOCGPTLCK = 0x8004_5439;
    pub const TIOCGPTPEER = 0x5441;
};

/// `struct epoll_event`: packed on x86-64, 12 bytes.
pub const EpollEvent = extern struct {
    events: u32 align(1),
    data: u64 align(1),
};

/// `epoll` events, flags and `epoll_ctl` operations.
pub const EPOLL = struct {
    pub const IN = 0x001;
    pub const PRI = 0x002;
    pub const OUT = 0x004;
    pub const ERR = 0x008;
    pub const HUP = 0x010;
    pub const RDHUP = 0x2000;
    pub const EXCLUSIVE = 1 << 28;
    pub const WAKEUP = 1 << 29;
    pub const ONESHOT = 1 << 30;
    pub const ET = 1 << 31;
    pub const CTL_ADD = 1;
    pub const CTL_DEL = 2;
    pub const CTL_MOD = 3;
    pub const CLOEXEC = 0o2000000;
};

/// `flock` operations.
pub const LOCK = struct {
    pub const SH = 1;
    pub const EX = 2;
    pub const NB = 4;
    pub const UN = 8;
};

/// `signalfd4` flags.
/// `close_range` flags.
pub const CLOSE_RANGE = struct {
    pub const UNSHARE = 1 << 1;
    pub const CLOEXEC = 1 << 2;
};

pub const SFD = struct {
    pub const NONBLOCK = 0o4000;
    pub const CLOEXEC = 0o2000000;
};

/// `struct signalfd_siginfo`: what a read of a signalfd gives for each
/// signal.
pub const SignalfdSiginfo = extern struct {
    signo: u32 = 0,
    errno: i32 = 0,
    code: i32 = 0,
    pid: u32 = 0,
    uid: u32 = 0,
    fd: i32 = 0,
    tid: u32 = 0,
    band: u32 = 0,
    overrun: u32 = 0,
    trapno: u32 = 0,
    status: i32 = 0,
    int: i32 = 0,
    ptr: u64 = 0,
    utime: u64 = 0,
    stime: u64 = 0,
    addr: u64 = 0,
    addr_lsb: u16 = 0,
    _pad2: u16 = 0,
    syscall: i32 = 0,
    call_addr: u64 = 0,
    arch: u32 = 0,
    _pad: [28]u8 = @splat(0),
};

/// `eventfd2` flags.
pub const EFD = struct {
    pub const SEMAPHORE = 1;
    pub const NONBLOCK = 0o4000;
    pub const CLOEXEC = 0o2000000;
};

/// `AT_HWCAP2` bits.
pub const HWCAP2 = struct {
    pub const RING3MWAIT = 1 << 0;
    pub const FSGSBASE = 1 << 1;
};

/// `wait4` options.
pub const WNOHANG = 1;
pub const WUNTRACED = 2;
pub const WCONTINUED = 8;
/// `__WALL`: children of every kind, those made by `clone` with another
/// signal than `SIGCHLD` too (`sudo` and `strace` wait so).
pub const WALL = 0x4000_0000;
/// `waitid`'s options: what to report (`WSTOPPED` is `WUNTRACED`), and
/// to leave the child to be waited for again.
pub const WSTOPPED = 2;
pub const WEXITED = 4;
pub const WNOWAIT = 0x0100_0000;
/// `waitid`'s `idtype`.
pub const P = struct {
    pub const ALL = 0;
    pub const PID = 1;
    pub const PGID = 2;
    pub const PIDFD = 3;
};
/// `pidfd_open`'s flag: the descriptor's `O_NONBLOCK`.
pub const PIDFD_NONBLOCK = 0o4000;
/// `si_code` of a `SIGCHLD` report (`waitid`).
pub const CLD = struct {
    pub const EXITED = 1;
    pub const KILLED = 2;
    pub const DUMPED = 3;
    pub const STOPPED = 5;
    pub const CONTINUED = 6;
};
/// `getpriority`/`setpriority`: what `who` is.
pub const PRIO = struct {
    pub const PROCESS = 0;
    pub const PGRP = 1;
    pub const USER = 2;
};
/// `getrusage`'s `who`.
pub const RUSAGE = struct {
    pub const SELF: i64 = 0;
    pub const CHILDREN: i64 = -1;
    pub const THREAD: i64 = 1;
};
/// `struct timeval`.
pub const TimeVal = extern struct { sec: i64 = 0, usec: i64 = 0 };

/// `struct itimerval` (`setitimer`): the interval after the first expiry, and the time to it.
pub const ITimerVal = extern struct { interval: TimeVal = .{}, value: TimeVal = .{} };

/// `struct itimerspec` (`timerfd_settime`): the interval after the first
/// expiry, and the time of it.
pub const ITimerSpec = extern struct { interval: TimeSpec = .{ .sec = 0, .nsec = 0 }, value: TimeSpec = .{ .sec = 0, .nsec = 0 } };

/// `struct sigevent` (`timer_create`): how a timer tells of its
/// expirations (`SIGEV`), with which signal and value, to which thread
/// (`SIGEV_THREAD_ID`). 64 bytes.
pub const SigEvent = extern struct {
    value: u64 = 0,
    signo: i32 = 0,
    notify: i32 = 0,
    tid: i32 = 0,
    _pad: [44]u8 = @splat(0),
};

/// `sigev_notify`, and `timer_settime`'s flag.
pub const SIGEV = struct {
    pub const SIGNAL = 0;
    pub const NONE = 1;
    pub const THREAD = 2;
    pub const THREAD_ID = 4;
    pub const TIMER_ABSTIME = 1;
};

/// `timerfd_create`'s flags and clocks besides `CLOCK`'s, and
/// `timerfd_settime`'s flags.
pub const TFD = struct {
    pub const NONBLOCK = 0o4000;
    pub const CLOEXEC = 0o2000000;
    pub const TIMER_ABSTIME = 1;
    pub const TIMER_CANCEL_ON_SET = 2;
    pub const CLOCK_REALTIME_ALARM = 8;
    pub const CLOCK_BOOTTIME_ALARM = 9;
};

/// System V IPC: `shmget`'s and `shmat`'s flags, `shmctl`'s commands and
/// what `IPC_STAT` says of a segment's mode.
pub const IPC = struct {
    pub const PRIVATE = 0;
    pub const CREAT = 0o1000;
    pub const EXCL = 0o2000;
    pub const NOWAIT = 0o4000;
    pub const RMID = 0;
    pub const SET = 1;
    pub const STAT = 2;
    pub const INFO = 3;
};
pub const SHM = struct {
    pub const RDONLY = 0o10000;
    pub const RND = 0o20000;
    pub const REMAP = 0o40000;
    pub const EXEC = 0o100000;
    pub const HUGETLB = 0o4000;
    pub const NORESERVE = 0o10000;
    pub const LOCK = 11;
    pub const UNLOCK = 12;
    pub const STAT = 13;
    pub const INFO = 14;
    pub const STAT_ANY = 15;
    /// In `IPC_STAT`'s mode: removed, and there while attached.
    pub const DEST = 0o1000;
    /// In `IPC_STAT`'s mode: `SHM_LOCK`ed.
    pub const LOCKED = 0o2000;
};

/// `struct ipc64_perm` (x86-64): who owns a System V object and may use it.
pub const Ipc64Perm = extern struct {
    key: i32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    cuid: u32 = 0,
    cgid: u32 = 0,
    mode: u32 = 0,
    seq: u16 = 0,
    pad2: u16 = 0,
    unused1: u64 = 0,
    unused2: u64 = 0,
};

/// `struct shmid64_ds` (x86-64): `shmctl`'s `IPC_STAT` and `IPC_SET`.
pub const ShmidDs = extern struct {
    perm: Ipc64Perm = .{},
    segsz: u64 = 0,
    atime: i64 = 0,
    dtime: i64 = 0,
    ctime: i64 = 0,
    cpid: i32 = 0,
    lpid: i32 = 0,
    nattch: u64 = 0,
    unused4: u64 = 0,
    unused5: u64 = 0,
};

/// `struct shminfo64`: `shmctl`'s `IPC_INFO`, the limits.
pub const ShmInfo64 = extern struct {
    shmmax: u64 = 0,
    shmmin: u64 = 0,
    shmmni: u64 = 0,
    shmseg: u64 = 0,
    shmall: u64 = 0,
    unused: [4]u64 = @splat(0),
};

/// `struct shm_info`: `shmctl`'s `SHM_INFO`, what is in use.
pub const ShmUsage = extern struct {
    used_ids: i32 = 0,
    shm_tot: u64 = 0,
    shm_rss: u64 = 0,
    shm_swp: u64 = 0,
    swap_attempts: u64 = 0,
    swap_successes: u64 = 0,
};

/// `setitimer`'s timers.
pub const ITIMER = struct {
    pub const REAL = 0;
    pub const VIRTUAL = 1;
    pub const PROF = 2;
};

/// The magic numbers and the commands of `reboot`, as Linux's are.
pub const REBOOT = struct {
    pub const MAGIC1: u32 = 0xfee1dead;
    pub const MAGIC2: u32 = 672274793;
    pub const MAGIC2A: u32 = 85072278;
    pub const MAGIC2B: u32 = 369367448;
    pub const MAGIC2C: u32 = 537993216;
    /// Restart the machine. (Linux also takes a command line in `arg`;
    /// MyOS has none to set, so `arg` is ignored.)
    pub const CMD_RESTART: u32 = 0x01234567;
    /// Stop the CPU for good.
    pub const CMD_HALT: u32 = 0xCDEF0123;
    /// Power off through ACPI's S5.
    pub const CMD_POWER_OFF: u32 = 0x4321FEDC;
};

/// `struct rusage`.
pub const RUsage = extern struct {
    utime: TimeVal = .{},
    stime: TimeVal = .{},
    maxrss: i64 = 0,
    ixrss: i64 = 0,
    idrss: i64 = 0,
    isrss: i64 = 0,
    minflt: i64 = 0,
    majflt: i64 = 0,
    nswap: i64 = 0,
    inblock: i64 = 0,
    oublock: i64 = 0,
    msgsnd: i64 = 0,
    msgrcv: i64 = 0,
    nsignals: i64 = 0,
    nvcsw: i64 = 0,
    nivcsw: i64 = 0,
};

/// `struct statx_timestamp`.
pub const StatxTimestamp = extern struct {
    sec: i64 = 0,
    nsec: u32 = 0,
    _reserved: i32 = 0,
};

/// `struct statx`: 256 bytes.
pub const Statx = extern struct {
    mask: u32 = 0,
    blksize: u32 = 0,
    attributes: u64 = 0,
    nlink: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    mode: u16 = 0,
    _spare0: u16 = 0,
    ino: u64 = 0,
    size: u64 = 0,
    blocks: u64 = 0,
    attributes_mask: u64 = 0,
    atime: StatxTimestamp = .{},
    btime: StatxTimestamp = .{},
    ctime: StatxTimestamp = .{},
    mtime: StatxTimestamp = .{},
    rdev_major: u32 = 0,
    rdev_minor: u32 = 0,
    dev_major: u32 = 0,
    dev_minor: u32 = 0,
    _spare: [14]u64 = @splat(0),
};

comptime {
    if (@sizeOf(Statx) != 256) @compileError("struct statx is 256 bytes");
}

/// `memfd_create` flags.
pub const MFD = struct {
    pub const CLOEXEC: u64 = 0x1;
    pub const ALLOW_SEALING: u64 = 0x2;
    pub const HUGETLB: u64 = 0x4;
    pub const NOEXEC_SEAL: u64 = 0x8;
    pub const EXEC: u64 = 0x10;
};

/// `fcntl` commands for seals, and the seals.
pub const F_ADD_SEALS: u64 = 1033;
pub const F_GET_SEALS: u64 = 1034;
/// `memfd` seals.
pub const F_SEAL = struct {
    pub const SEAL: u64 = 0x1;
    pub const SHRINK: u64 = 0x2;
    pub const GROW: u64 = 0x4;
    pub const WRITE: u64 = 0x8;
    pub const FUTURE_WRITE: u64 = 0x10;
};

/// Address families (`socket`'s first argument, and the first two bytes
/// of every socket address).
pub const AF = struct {
    pub const UNSPEC = 0;
    pub const UNIX = 1;
    pub const INET = 2;
    pub const INET6 = 10;
    pub const NETLINK = 16;
    pub const PACKET = 17;
};

/// Socket types, and the flags `socket` and `accept4` take with them.
pub const SOCK = struct {
    pub const STREAM = 1;
    pub const DGRAM = 2;
    pub const RAW = 3;
    pub const SEQPACKET = 5;
    pub const TYPE_MASK = 0xF;
    pub const NONBLOCK = 0o4000;
    pub const CLOEXEC = 0o2000000;
};

/// IP protocol numbers, and the levels of their socket options.
pub const IPPROTO = struct {
    pub const IP = 0;
    pub const ICMP = 1;
    pub const TCP = 6;
    pub const UDP = 17;
    /// A raw socket's: what it sends carries its own IP header.
    pub const RAW = 255;
};

/// Options of the IP level (`IPPROTO.IP`).
pub const IP = struct {
    /// Errors that come back for what a socket sent (ICMP) are to be
    /// reported to it.
    pub const RECVERR = 11;
    /// Each datagram received says where it came to: a control message
    /// of this type (`struct in_pktinfo`); one sent picks its source.
    pub const PKTINFO = 8;
    /// The program writes the IP header of what a raw socket sends (on
    /// from the start for protocol 255).
    pub const HDRINCL = 3;
};

/// Option levels and options (`setsockopt`, `getsockopt`).
pub const SOL = struct {
    pub const SOCKET = 1;
    pub const NETLINK = 270;
};

/// Netlink: its protocols (`socket`'s third argument), and the options
/// of `SOL.NETLINK`.
pub const NETLINK = struct {
    pub const ROUTE = 0;
    /// Devices coming and going (`uevent`s), and udev's own messages.
    pub const KOBJECT_UEVENT = 15;
    /// Generic netlink: families found by name (`nl80211`).
    pub const GENERIC = 16;
    pub const ADD_MEMBERSHIP = 1;
    pub const DROP_MEMBERSHIP = 2;
    pub const NO_ENOBUFS = 5;
    pub const CAP_ACK = 10;
    pub const EXT_ACK = 11;
    pub const GET_STRICT_CHK = 12;
};

/// A netlink socket's address (`struct sockaddr_nl`): a port (0: the
/// kernel) and multicast groups.
pub const SockaddrNl = extern struct {
    family: u16 = AF.NETLINK,
    pad: u16 = 0,
    pid: u32 = 0,
    groups: u32 = 0,
};

/// `struct sockaddr_ll`: a packet socket's address (`AF_PACKET`): the
/// protocol (an EtherType, big-endian), the interface's number, its
/// hardware type, what kind of packet it was, and the hardware address.
pub const SockaddrLl = extern struct {
    family: u16 = AF.PACKET,
    protocol: u16 = 0,
    ifindex: i32 = 0,
    hatype: u16 = 0,
    pkttype: u8 = 0,
    halen: u8 = 0,
    addr: [8]u8 = @splat(0),
};

/// Packet sockets: the protocols that are not one EtherType, and the
/// kinds of packet `sll_pkttype` tells.
pub const ETH_P_ALL = 0x0003;
pub const PACKET = struct {
    pub const HOST = 0;
    pub const BROADCAST = 1;
    pub const MULTICAST = 2;
    pub const OTHERHOST = 3;
    pub const OUTGOING = 4;
};
/// `ARPHRD_ETHER`: an Ethernet interface's hardware type.
pub const ARPHRD_ETHER = 1;

/// Socket options of `SOL_SOCKET`.
pub const SO = struct {
    pub const REUSEADDR = 2;
    pub const TYPE = 3;
    pub const ERROR = 4;
    pub const SNDBUF = 7;
    pub const RCVBUF = 8;
    pub const BROADCAST = 6;
    pub const KEEPALIVE = 9;
    pub const LINGER = 13;
    /// How long a receive, or a send, waits at the most (`struct timeval`;
    /// zero: for ever). The second pair are the numbers newer C libraries
    /// use for the same on 64-bit machines.
    pub const RCVTIMEO = 20;
    pub const SNDTIMEO = 21;
    pub const RCVTIMEO_NEW = 66;
    pub const SNDTIMEO_NEW = 67;
    pub const PASSCRED = 16;
    pub const PEERCRED = 17;
    /// A classic BPF program (`struct sock_fprog`) that chooses what the
    /// socket receives, and taking it off; `SO_LOCK_FILTER` keeps it on.
    pub const ATTACH_FILTER = 26;
    pub const DETACH_FILTER = 27;
    pub const LOCK_FILTER = 44;
    /// Buffer sizes past the limits, for `CAP_NET_ADMIN`.
    pub const SNDBUFFORCE = 32;
    pub const RCVBUFFORCE = 33;
    /// The supplementary groups of who is at the other end: an array of
    /// `gid_t`.
    pub const PEERGROUPS = 59;
    pub const REUSEPORT = 15;
    pub const ACCEPTCONN = 30;
    pub const PROTOCOL = 38;
    pub const DOMAIN = 39;
};

/// `struct sock_fprog`: a classic BPF program's length and where its
/// instructions are.
pub const SockFprog = extern struct {
    len: u16,
    pad: [6]u8 = @splat(0),
    filter: u64,
};

/// Socket options of `IPPROTO_TCP`.
pub const TCP = struct {
    pub const NODELAY = 1;
    pub const KEEPIDLE = 4;
    pub const KEEPINTVL = 5;
    pub const KEEPCNT = 6;
    pub const QUICKACK = 12;
};

/// Flags of `send` and `recv`.
pub const MSG = struct {
    pub const PEEK = 2;
    pub const DONTWAIT = 0x40;
    pub const NOSIGNAL = 0x4000;
    /// `recvmmsg`: wait for the first message only.
    pub const WAITFORONE = 0x10000;
    /// In a received message's flags: control messages did not fit.
    /// `recv`: a datagram's whole length is the answer, also when it did
    /// not fit; a stream's bytes are taken and not stored. In a received
    /// message's flags: the datagram did not fit.
    pub const TRUNC = 0x20;
    pub const CTRUNC = 8;
    /// `recvmsg`: descriptors received are closed on `execve`.
    pub const CMSG_CLOEXEC = 0x4000_0000;
};

/// `struct cmsghdr`: the head of a control message; its data follows.
pub const CmsgHdr = extern struct {
    /// Its length with this head, without padding after the data.
    len: u64 = 0,
    level: i32 = 0,
    type: i32 = 0,
};

/// Control messages of the socket level (`SOL.SOCKET`).
pub const SCM = struct {
    /// Descriptors passed along (Unix-domain sockets): an array of `int`.
    pub const RIGHTS = 1;
    /// Who sent a message (Unix-domain sockets): a `struct ucred`.
    pub const CREDENTIALS = 2;
};

/// `struct msghdr`: what `sendmsg` and `recvmsg` take: an address, the
/// pieces of memory the message is in or goes to, and control messages.
pub const MsgHdr = extern struct {
    name: u64 = 0,
    name_len: u32 = 0,
    _pad0: u32 = 0,
    iov: u64 = 0,
    iov_len: u64 = 0,
    control: u64 = 0,
    control_len: u64 = 0,
    flags: i32 = 0,
    _pad1: u32 = 0,
};

/// `struct mmsghdr`: one message of `sendmmsg` and `recvmmsg`, and how
/// many bytes of it went or came.
pub const MMsgHdr = extern struct {
    hdr: MsgHdr = .{},
    len: u32 = 0,
    _pad: u32 = 0,
};

/// `shutdown`'s second argument.
pub const SHUT = struct {
    pub const RD = 0;
    pub const WR = 1;
    pub const RDWR = 2;
};

/// An IPv4 socket address (`struct sockaddr_in`): the port and the
/// address in network byte order.
pub const SockaddrIn = extern struct {
    family: u16 = AF.INET,
    port: [2]u8 = .{ 0, 0 },
    addr: [4]u8 = .{ 0, 0, 0, 0 },
    zero: [8]u8 = @splat(0),
};

/// A rule of `myos_net` (`netgrant.zig`): actions (`CONNECT` and `BIND`
/// bits), an IPv4 address and how many of its first bits count (0: any
/// address), and a range of ports.
pub const NetRule = extern struct {
    pub const CONNECT = 1;
    pub const BIND = 2;
    /// Setting the machine's addresses and routes (route netlink).
    pub const CONFIGURE = 4;

    actions: u32,
    addr: [4]u8,
    prefix: u8,
    _pad: [3]u8 = .{ 0, 0, 0 },
    port_min: u16,
    port_max: u16,
};

/// A pair of `myos_view_move`: the path shown, and the directory it is
/// (as the caller names it now), each a NUL-terminated string.
pub const ViewMove = extern struct {
    shown: u64,
    path: u64,
};

/// Who is at the other end of a Unix-domain socket (`SO_PEERCRED`,
/// `struct ucred`).
pub const Ucred = extern struct { pid: i32, uid: u32, gid: u32 };

/// `struct in_pktinfo` (`IP_PKTINFO`): the interface, the local address an
/// answer goes from, and the address the datagram was sent to (both in
/// network order).
pub const InPktinfo = extern struct { ifindex: i32 = 0, spec_dst: [4]u8 = @splat(0), addr: [4]u8 = @splat(0) };

/// `SO_LINGER`'s value (`struct linger`): on or off, and seconds.
pub const Linger = extern struct { onoff: i32 = 0, linger: i32 = 0 };

/// A Unix-domain socket address (`struct sockaddr_un`): a path ending in
/// a NUL, or an abstract name (the first byte of `path` is 0).
pub const SockaddrUn = extern struct {
    family: u16 = AF.UNIX,
    path: [108]u8 = @splat(0),
};
