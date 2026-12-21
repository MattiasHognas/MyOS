# The MyOS syscall ABI

MyOS's native syscall ABI is **Linux's x86-64 ABI**: the same instruction,
registers, numbers, error values and struct layouts. MyOS's own programs and
programs built for Linux make the same calls; there is no translation layer.
Only the 64-bit `syscall` interface exists: no `int 0x80`, no x32 numbers.

MyOS implements a part of it. This page lists what exists and
where it differs from Linux; for everything else the Linux manual pages
(`man 2 syscall`, `man 2 read`, ...) describe the behaviour to expect.

The numbers, error values and flags live in one file,
[`src/abi/linux.zig`](../src/abi/linux.zig), which both the kernel and the
user runtime (`tests/user/lib.zig`, as the module `abi`) import.

## Calling convention

| | Register |
| --- | --- |
| Syscall number | `rax` |
| Arguments 1-6 | `rdi`, `rsi`, `rdx`, `r10`, `r8`, `r9` |
| Result | `rax` |
| Clobbered | `rcx` (holds the return address), `r11` (holds RFLAGS) |
| Preserved | everything else: `rbx`, `rbp`, `rsp`, `r12`-`r15`, and the argument registers `rdi`, `rsi`, `rdx`, `r10`, `r8`, `r9` |

The call is made with the `syscall` instruction. The fourth argument is in
`r10`, not `rcx` as in the function-call ABI, because `syscall` itself
overwrites `rcx`.

- **Flags.** RFLAGS is preserved, except that NT and IOPL, which a program
  has no use for, are cleared. During the call the kernel runs with TF, IF,
  DF, IOPL, NT and AC cleared. A program that single-steps (TF set) gets its
  trap after the instruction that follows the `syscall`, as on Linux.
- **Stack.** The kernel never reads or writes the user stack and does not
  care how `rsp` is aligned; there is no red-zone problem.
- **Extended registers.** x87, SSE and AVX registers are preserved across
  syscalls, interrupts and thread switches.
- **Segment bases.** FS and GS are the program's own: 0 at its start,
  set with `arch_prctl`, `clone`'s `CLONE_SETTLS`, or `wrfsbase` and
  `wrgsbase` where FSGSBASE is on. The kernel's GS base is never visible.

A program must not rely on `rcx` and `r11` holding the values named above;
that is what Linux does too, and what `tests/user/checked.zig` checks, so
no kernel value can reach a program through them.

## Results and errors

A call returns a value, or a negated error number: results from `-4095` to
`-1` (as a signed number) are errors, everything else is a value. There is
no `errno` variable in the kernel ABI; a libc builds one from this.

The ones most calls give; each call's own are in its row below, with
Linux's meanings.

| Error | Number | When |
| --- | --- | --- |
| `ENOENT` | 2 | No file at the path; empty path |
| `ENOEXEC` | 8 | `execve`: the file is not a program MyOS can load |
| `EBADF` | 9 | Descriptor not open, or not open for this use |
| `EAGAIN` | 11 | `fork`: the caller, or a process above it, has as many descendants as it may |
| `ENOMEM` | 12 | Out of memory; `execve`: the program is larger than the memory limit |
| `ENODEV` | 19 | A descriptor whose open file was taken back (`myos_revoke`, `EVIOCREVOKE`): every call through it but those that only describe it and `close` |
| `EFAULT` | 14 | A pointer is outside user space, not mapped, or (for output) not writable |
| `EINVAL` | 22 | An argument the call does not take (a flag, a size, a value out of range) |
| `EMFILE` | 24 | The process has as many descriptors as its limit allows |
| `EROFS` | 30 | A change to a filesystem that cannot be written: the image, an EROFS volume, a volume mounted read-only, a path outside what a profile lets the program change |
| `ENAMETOOLONG` | 36 | A path longer than 4095 bytes, or a name in it longer than 255 |
| `ENOSYS` | 38 | Unknown syscall number |

A bad pointer never kills the process: the call fails with `EFAULT`. If a
`read` or `write` buffer is usable at the start and bad further on, the call
transfers what it can and returns the short count, as Linux does.

## Syscalls

Linux calls, with Linux's numbers:

| Number | Call | Notes |
| --- | --- | --- |
| 0 | `read(fd, buf, count)` | Files, block devices (`/dev/nvme0n1p2`), sockets, pipes, the terminal, pseudo-terminals. An input device (`/dev/input/event<n>`) gives whole `struct input_event`s of whole packets, stamped by the descriptor's clock; `EINVAL` for less than one, `EAGAIN` with nothing and `O_NONBLOCK`, `ENODEV` once revoked. A pseudo-terminal's slave reads as the terminal does, and 0 once its master is closed; its master reads what the slave wrote (a newline as carriage return and newline), and `EIO` once every slave is closed and nothing is left. The terminal gives one line once Enter is typed (with line editing on), or each key at once (off); 0 after Ctrl+D on an empty line. A pipe gives what it holds, waiting only while it is empty and has a writer; 0 at its end. `/dev/null` is at its end at once, the random devices give random bytes. |
| 1 | `write(fd, buf, count)` | The console (serial port and screen), which descriptors 0, 1 and 2 start out as; either end of a pseudo-terminal (the master types on the slave, the slave writes for the master to read; each waits for room; `EIO` once the other end is gone); files opened for writing (in `/tmp`, and on myfs and FAT32 volumes mounted read-write), at the descriptor's offset or at the end with `O_APPEND`; sockets; pipes; an input device, whose events are put in as if it had reported them (whole events; `EINVAL` for less than one); `/dev/null` and the random devices, which throw it away. A pipe takes all of it, waiting for room: up to its size (4096 bytes, `PIPE_BUF`) as one piece, never mixed with another writer's bytes; more in pieces of that size. On a non-blocking descriptor up to 256 bytes go in whole or not at all (`EAGAIN`) and more as much as there is room for, `EAGAIN` when there is none (Linux puts up to `PIPE_BUF` in whole or not at all); `EPIPE` and `SIGPIPE` when no reader is left. A file on a disk is written into its pages in the page cache, the volume told at write-back; the room is kept at the call, so `ENOSPC` (or a short count) is told to the write that fills the volume. A write to a file, as its truncation (`truncate`, `ftruncate`, `O_TRUNC`), `fallocate`, `sendfile` and `copy_file_range` into it, first clears its set-user-ID bit and its set-group-ID bit (with the group's execute bit) unless the thread has `CAP_FSETID`, as Linux's `file_remove_privs`. A write to a regular file is held to the caller's `RLIMIT_FSIZE`, as Linux's `generic_write_check_limits`: cut at the limit, or, when it starts there or past it, `EFBIG` with `SIGXFSZ` sent to the thread (which ends the process unless it is caught or ignored); the same for `pwrite64`, `writev`, `pwritev`, `sendfile` and `copy_file_range` (a vector is cut without the signal where a later buffer meets the limit); a write of nothing, and a pipe, socket or device, never meet it. `ENOSPC`, `EFBIG`. |
| 2 | `open(path, flags, mode)` | Where files can be written (`/tmp`, and myfs and FAT32 volumes mounted read-write): `O_CREAT` (with `O_EXCL`: `EEXIST`), `O_TRUNC`, `O_APPEND`, any access mode. Elsewhere (the image, EROFS, a read-only mount) opening for writing or creating is `EROFS`; with the system's state laid over the image, a file of the image opened for writing is copied to the state first (without its data for `O_TRUNC`), and a descriptor open on it before reads the copy from then on ([persistence](persistence.md#files-copied-up)). A block device's node (in `/dev`, or made with `mknod` anywhere) opens for writing for user 0 only (`EACCES` for others), not while the device, its disk or one of its partitions is mounted, the root or a layer of it (`EBUSY`; and while it is open so, none of them is mounted: `mount` says `EBUSY`, as Linux built without `BLK_DEV_WRITE_MOUNTED`), and not when it cannot be written (`EROFS`: the seed, `/dev/boot-*`); `fsync` flushes the device. `/dev/ptmx` opens a new pseudo-terminal's master (`ENOSPC` past 256); `/dev/pts/<n>` its slave, `EIO` until unlocked; `O_NOCTTY` is kept from making it the controlling terminal. `/dev/null`, `/dev/zero`, `/dev/full`, `/dev/urandom` and `/dev/random` may be opened for writing. A device's node opens the device of its number, whatever its name and wherever it is (`ENXIO` for a number no device has). The text files of `/proc` (see below) are made when they are opened. `/etc/resolv.conf`, where the tree has none, is the kernel's stand-in, read only; with `O_CREAT` where `/etc` can be written a real file is made in its place and is what is read from then on (a package that brings its own, a DHCP client). A file on a myfs volume that a process runs (its program, not a library) is not opened for writing (`ETXTBSY`, as on Linux; see `execve`). A directory is opened for reading only (`EISDIR`), to be listed or to start paths from; `O_DIRECTORY` or a slash at the end of the path on anything else is `ENOTDIR`. `O_NONBLOCK` is kept. A new file's mode is `mode` less the `umask`. Opened as its mode and owner allow (`EACCES`: reading, writing, `O_TRUNC` writing; a file `O_CREAT` makes is opened as asked, and is made only where the directory may be written and searched), every directory on the way searched; a device's node by its mode too (a disk's is 0600, user 0's, as Linux's devtmpfs makes it); a file another makes first as `O_CREAT` makes it is opened with the same checks. `O_NOATIME` only by the owner of what is opened or with `CAP_FOWNER` (`EPERM`, after the bits), and taken (no access time is kept from it). A descriptor opened again by its link (`/proc/self/fd/<n>`, `/dev/fd/<n>`) is opened as any open of what it is open on, by who asks now. A link at the end of the path in a sticky directory others may write (`/tmp`) is followed only by its owner, or by anyone if the directory's owner owns it (`EACCES`; Debian's `fs.protected_symlinks`, always on, for user 0 too). The text files of `/proc/<pid>` are opened by their bits and owner (`stat` says them: the process's effective user's, user 0's while it is not dumpable), another process's `maps` and `environ` only by who may trace it (`EACCES`). `O_PATH`: a descriptor of the name only, as Linux's. What the path comes to is found as any `open` finds it (the caller's view, every directory on the way searched) and nothing is opened: nothing is asked of its own bits, a device's node opens no device (the display has no new open file, and nobody becomes its master), a FIFO is not waited for and gets no reader. Every other flag but `O_CLOEXEC`, `O_DIRECTORY` and `O_NOFOLLOW` is ignored, the access mode too; with `O_NOFOLLOW` a symbolic link at the end is what the descriptor is of (with `O_DIRECTORY` too, `ENOTDIR`). On such a descriptor work: `close`, `fstat`, `fstatfs`, `dup`, `dup2` and `dup3`, `fcntl`'s `F_DUPFD`, `F_DUPFD_CLOEXEC`, `F_GETFD`, `F_SETFD` and `F_GETFL` (which says `O_PATH`, and `O_DIRECTORY` and `O_NOFOLLOW` if they were given), `fchdir` for a directory (searched, `EACCES`), a path relative to a directory's (`openat` and the other `*at` calls; the directory searched by the caller as any), the calls that take the descriptor itself by an empty path and `AT_EMPTY_PATH` (`newfstatat`, `statx`, `fchownat`, `fchmodat2`, `utimensat`, `linkat`), `readlinkat` with an empty path for a link, passing it over a Unix socket (`SCM_RIGHTS`), and its link in `/proc/self/fd`: `readlink` says the path it was made by, and an `open` through it opens the thing itself as any `open` of it, by who asks now and by the descriptor's rights (a file one may not read: `EACCES`; a link: `ELOOP`; a device's node: the device; a FIFO: the FIFO), while an `open` with `O_PATH` through it, or through any descriptor's link, makes another descriptor of the name with no more rights than that one has. Everything else says `EBADF`, as Linux's: `read`, `write` and their kin, `lseek`, `ioctl`, `mmap`, `getdents64`, `fchmod`, `fchown`, `ftruncate`, `fallocate`, `fsync`, `fdatasync`, `syncfs`, `flock`, the other `fcntl` commands, `futimens` (`utimensat` with a null path), the `f*xattr` calls, `sendfile`, `copy_file_range`, `epoll_ctl`, `select`; `poll` says `POLLNVAL`. A directory is held as the object and a file of a filesystem by its node, whatever becomes of their names; a link, a device's node, a FIFO, a socket's name and a text the kernel makes are kept as the path they were found by, and are what has that name when they are asked about (`ENOENT` once nothing has). |
| 3 | `close(fd)` | Any open descriptor, the standard ones too. What it referred to goes with its last descriptor. A file of a disk open for writing: `EIO` (or `ENOSPC`) once for an error its write-back met since this open file last told one (the descriptor is closed all the same, as on Linux; `docs/persistence.md`). |
| 4 | `stat(path, statbuf)` | `newfstatat` for a path. |
| 5 | `fstat(fd, statbuf)` | The console is the character device `/dev/console` is (5, 1, with that node's inode number, device and mode, so that glibc's `ttyname` takes it for the name `/proc/self/fd/<n>` gives and `tty` says `/dev/console`), a pseudo-terminal's slave too (major 136, as `stat` of its `/dev/pts/<n>` says, which glibc's `ttyname` compares) and its master (5, 2: `/dev/ptmx`), a pipe a FIFO, an open file a regular file with its size, a disk or partition in `/dev` a block device (major 259, as Linux's NVMe), any device's descriptor what `stat` of the node it was opened by said. Two descriptors or paths are the same file if device and inode number are equal: each mount is a device of its own (anonymous, 0:32 and up), as are `/proc` (0:20), `/sys` (0:21), the control groups (0:22), `/dev` (0:23) and `/dev/pts` (0:24); on the overlay at `/` a file of the image has its inode number with the layer in the top byte, and a directory merged over the layers the image's number and a link count of 1 ([persistence](persistence.md#listings-and-numbers)). |
| 6 | `lstat(path, statbuf)` | `stat` without following a link at the end. |
| 7 | `poll(fds, nfds, timeout)` | The console is writable, a file readable, a pipe when it has bytes or room, a socket as Linux's `tcp_poll`, `datagram_poll` and `unix_poll` say (`POLLRDHUP` when reading is shut down, by this end or the peer; `POLLHUP` when both ways are, or a TCP socket is not connected; `POLLERR` until the error is told), an epoll instance readable while one of its ready watches is ready; `POLLRDNORM` and `POLLWRNORM` with `POLLIN` and `POLLOUT` for pipes and sockets; `POLLHUP` for a pipe whose writer is gone, `POLLERR` (and `POLLOUT`) for one whose reader is; an input device readable with a whole packet waiting, writable until revoked, then `POLLHUP` and `POLLERR`; any other descriptor taken back (`myos_revoke`) `POLLHUP` and `POLLERR` alone; `POLLNVAL` for a descriptor that is not open. Waits until one of the objects reports a change, and looks again then; an object's change wakes only its own waiters. |
| 8 | `lseek(fd, offset, whence)` | Open files; a directory only back to its start (`SEEK_SET`, 0); `ESPIPE` for the console and pipes. |
| 9 | `mmap(addr, length, prot, flags, fd, offset)` | Anonymous memory, files of the image, of `/tmp` and memory files (`memfd_create`): a private mapping gets each page from the file when it is first touched and keeps its changes to itself. A page of a file on a disk is read when it is first touched, the fault waiting for the disk. A private mapping of a myfs file (and of one of an overlay over myfs) maps the page cache's pages, read-only, until the program writes one, which then becomes a copy of its own: every process mapping the file shares them, what `write` puts in the file is seen in pages not written, and a cut takes the pages past it away, copies too, as on Linux; `execve` maps a program and its dynamic loader from such a file the same way. A shared mapping of a memory file or a file of `/tmp` maps its pages themselves: every mapping of it, in this process and in children made by `fork`, and the descriptor see the same memory (writable only from a descriptor open for writing, `EACCES`; not with a seal against writing, `EPERM`); `MAP_SHARED \| MAP_ANONYMOUS` is memory of its own that children share. A shared mapping of a myfs file maps the page cache's pages of it, which `read`, `write` and every mapping see, and written pages are written back to the file (`msync`, `fsync`, the write-back thread). A shared mapping of a file of the image, of EROFS or of FAT32 may only be read (`EACCES`). A page wholly past the end of the file kills the program that touches it. `MAP_FIXED`, `MAP_FIXED_NOREPLACE`, hints, `MAP_NORESERVE`; `MAP_DENYWRITE` is ignored. `MAP_LOCKED` locks the mapping as `mlock` does (`EPERM` with a limit of 0, `EAGAIN` past it, neither with `CAP_IPC_LOCK`). Nothing is mapped below 64 KiB: `MAP_FIXED` there is `EPERM` without `CAP_SYS_RAWIO`, as Linux's `mmap_min_addr` has it, and `ENOMEM` with it (Linux maps it). A PCI device handed to the process maps its BARs and its DMA memory (below, A PCI device handed to a process). `ENODEV` for a descriptor that is not a file. A myfs file cut short under a shared mapping has the pages past its new end taken out of every mapping, as on Linux; a file of `/tmp` or a memory file keeps them mapped (Linux takes them out). |
| 10 | `mprotect(addr, length, prot)` | `ENOMEM` if part of the range is not mapped. Memory may be writable and executable at once. |
| 11 | `munmap(addr, length)` | Any part of any mappings; unmapping what is not mapped succeeds. |
| 12 | `brk(addr)` | Returns the new end of the heap, or the old one if it cannot move. |
| 13 | `rt_sigaction(sig, act, oldact, size)` | What a signal does: default, ignore, or a handler with `SA_SIGINFO`, `SA_ONSTACK`, `SA_RESTART`, `SA_NODEFER`, `SA_RESETHAND` and `sa_mask`. A handler needs `SA_RESTORER` (C libraries always set it); without, delivering to it kills the program, as on Linux. `EINVAL` for `SIGKILL` and `SIGSTOP`. |
| 14 | `rt_sigprocmask(how, set, oldset, size)` | The thread's blocked signals; `SIGKILL` and `SIGSTOP` cannot be blocked. A signal unblocked here is delivered as the call returns. |
| 15 | `rt_sigreturn()` | Back from a handler: registers, signal mask, alternate stack and FP state as the frame says, with what the handler changed in it. Selectors are user mode's whatever it says, flags only user-settable ones, the return address checked like any; an FP image cannot make the kernel fault. A frame that cannot be read kills the program. |
| 16 | `ioctl(fd, request, arg)` | Every descriptor, before its own requests (as Linux's `do_vfs_ioctl`): `FIOCLEX` and `FIONCLEX` set and clear close-on-exec, `FIONBIO` sets or clears `O_NONBLOCK` from the `int` at `arg` (`EFAULT`). The terminal: `TCGETS`, `TCSETS`, `TCSETSW`, `TCSETSF` (line editing, echo, Ctrl+C, CR to newline; other settings are ignored), `TIOCGWINSZ` (80 by 25 until set), `TIOCSWINSZ` (kept and reported; a new size sends `SIGWINCH` to the foreground group, as on Linux), `FIONREAD`, `TCFLSH`, `TIOCSPGRP` and `TIOCGPGRP` (the foreground process group, which Ctrl+C, Ctrl+\ and Ctrl+Z send `SIGINT`, `SIGQUIT` and `SIGTSTP` to; until one is set, the caller's group; it has none again when the group's last process ends; a group is one with a process not yet waited for, so a shell hands the terminal to a pipeline whose first program ended already). A process in the background that reads the terminal gets `SIGTTIN` and `EINTR` (`EIO` if it blocks or ignores `SIGTTIN`), and one that sets the foreground group `SIGTTOU` unless it blocks or ignores that. A pseudo-terminal, either end: the same, with its own settings (output processing, `OPOST` with `ONLCR`, too), window size (0 by 0 until set) and foreground group, which needs it to be the caller's controlling terminal (`ENOTTY`), as do `TIOCGPGRP` and `TIOCGSID` on the slave; `TIOCSCTTY` (a session leader with none takes it; another session's only with 1 and `CAP_SYS_ADMIN`, which takes it from every process of that session; `EPERM`), `TIOCNOTTY` (a session leader gives it up for its session, and the foreground group gets `SIGHUP` and `SIGCONT`), `TIOCOUTQ`, `TCSBRK` and `TCXONC` (nothing is held); on the master `TIOCGPTN`, `TIOCSPTLCK`, `TIOCGPTLCK` and `TIOCGPTPEER` (the slave as a new descriptor, with `O_NOCTTY`, `O_NONBLOCK`, `O_CLOEXEC`); `ENOTTY` for other requests on it. Ctrl+C typed on its master goes to its foreground group. `EINVAL` for other requests. A pipe or FIFO, either end: `FIONREAD`, the bytes a read would find now. A socket: `FIONREAD`, and the interfaces' questions of `struct ifreq` (`SIOCGIFINDEX`, `SIOCGIFNAME`, `SIOCGIFFLAGS`, `SIOCGIFMTU`, `SIOCGIFHWADDR`, `SIOCGIFADDR`, `SIOCGIFNETMASK`, `SIOCGIFBRDADDR`: what `if_nametoindex` and `if_indextoname` ask; `ENODEV`, `EADDRNOTAVAIL`), answered from what route netlink tells, and `SIOCSIFFLAGS`, which brings an interface beside the stack's (a Wi-Fi station's) up or down (`IFF_UP`; the other flags are not looked at), takes the loopback interface and the card only as they are (up; down is `EOPNOTSUPP`), and needs `CAP_NET_ADMIN` (`EPERM`, asked first, as Linux). An input device: the `EVIOC*` requests of Linux's evdev (`EVIOCGVERSION`, `EVIOCGID`, `EVIOCGREP`, `EVIOCSREP`, `EVIOCGNAME`, `EVIOCGPHYS`, `EVIOCGUNIQ` (`ENOENT` for none), `EVIOCGPROP`, `EVIOCGKEY`, `EVIOCGLED`, `EVIOCGSND`, `EVIOCGSW` (which flush what waits of their type), `EVIOCGBIT`, `EVIOCGABS`, `EVIOCSABS`, `EVIOCGRAB`, `EVIOCREVOKE` (of the open file, as `myos_revoke` but without its right: every descriptor of it, a reader waiting too), `EVIOCGMASK`, `EVIOCSMASK`, `EVIOCSCLOCKID`, `EVIOCGEFFECTS`; `EVIOCGKEYCODE`, `EVIOCSKEYCODE` and `EVIOCGMTSLOTS` are `EINVAL`, force feedback `ENOSYS`), `EINVAL` for any other request, `ENODEV` once revoked. `/dev/dri/card0` and `/dev/dri/renderD128`: DRM's requests, as below (The display, through DRM); `EINVAL` for one it does not have. A render node a driver process serves (`/dev/dri/renderD129` on): DRM's requests and its driver's, as below. A sync file: `SYNC_IOC_MERGE` and `SYNC_IOC_FILE_INFO`, as below. A PCI device handed to a process (`/dev/bus/pci/<address>`): MyOS's own requests, as below. A node a driver process serves (`/dev/<name>`, major 241): every request forwarded to the driver, as below. `ENOTTY` for every other request on a descriptor that is not the terminal (how a C library finds out that its output is not one), `EBADF` otherwise. |
| 17 | `pread64(fd, buf, count, offset)` | |
| 18 | `pwrite64(fd, buf, count, offset)` | `write` to a file at an offset; the descriptor's own stays. |
| 19 | `readv(fd, iov, iovcnt)` | `read` into up to 1024 buffers. |
| 20 | `writev(fd, iov, iovcnt)` | `write` from up to 1024 buffers. |
| 21 | `access(path, mode)` | Whether the file's mode and owner allow reading, writing and running it, asked by the real user and group (with user 0's capabilities only for a real user 0, as Linux's `access_override_creds`), the walk of the path too; writing where the filesystem can be written (`EROFS` elsewhere); running (`X_OK`) only with an execute bit, user 0 too. `EACCES`. The image's files have the modes of its tar headers. |
| 22 | `pipe(fds)` | See `pipe2`. |
| 23 | `select(nfds, readfds, writefds, exceptfds, timeout)` | Which of the descriptors below `nfds` in the three sets (bitmaps of 64-bit words; any may be null) are ready, as `poll` has it: to read with data, an end of file, a hang-up or an error; to write with room or an error; nothing here is exceptional. The sets are written back with the ready ones only (whole words: bits from `nfds` up in the last word are cleared, as on Linux), and their number returned, a descriptor counted once for each set it is ready in; 0 and empty sets when the time ran out. The wait is a `timeval` (null: for ever), written back as what was left of it, as Linux does. A wait a signal ends leaves the sets as they were (`EINTR`). `EBADF` for a descriptor in a set that is not open (or that has lost the right to be polled); `EINVAL` for a negative `nfds` or a time that is none; more than a process can have open (1024) is as many as it can. |
| 24 | `sched_yield()` | If another thread waits in this CPU's queue, it runs; otherwise the call returns at once, without the scheduler's lock. It never sleeps, never moves the caller and takes no thread over from another CPU (`docs/decisions.md`, "A ready queue for each CPU under one scheduler lock"). |
| 25 | `mremap(old, old_size, new_size, flags, new)` | Shrinks a mapping, or grows it into free addresses after it (a file's mapping goes on in the file). With `MREMAP_MAYMOVE` it moves where it cannot grow, also from the middle of a mapping, and with `MREMAP_FIXED` to `new` (unmapping what is there): the pages move, not their contents. `EFAULT` if the old range is not one mapping; `EINVAL` for `MREMAP_FIXED` alone or a new range overlapping the old; `ENOMEM` without room or leave to move. Not: `MREMAP_DONTUNMAP`. |
| 26 | `msync(addr, length, flags)` | `EINVAL` for an address not on a page, unknown flags, or `MS_ASYNC` with `MS_SYNC`; `ENOMEM` if the range is not all mapped. With `MS_SYNC` the shared mappings of myfs files in the range are written back and put on the disk (`EIO` if that failed); the files in memory have nothing to write. `MS_ASYNC` returns at once (the write-back thread writes them). |
| 28 | `madvise(addr, length, advice)` | Checked in Linux's order: `EINVAL` for advice Linux does not know or MyOS does not have (`MADV_MERGEABLE` and `MADV_UNMERGEABLE`, as Linux without KSM; `MADV_GUARD_INSTALL` and `MADV_GUARD_REMOVE`, as Linux before guard regions), then for an address not page aligned; a length of 0 does nothing; `ENOMEM` for a range not all mapped. `MADV_DONTNEED`, `MADV_DONTNEED_LOCKED` and `MADV_FREE` give the pages back at once: they read as zeroes afterwards. `MADV_DONTFORK` leaves the range out of a child made by `fork` (the child has nothing there; kept through `mprotect` and `mremap`), `MADV_DOFORK` puts it back. `MADV_WIPEONFORK` keeps the range in such a child but empty, so that it reads zeroes there (and its own children too), the parent's bytes untouched (kept through `mprotect` and `mremap`); `EINVAL` unless all of it is private anonymous memory (the heap and the stack are); `MADV_KEEPONFORK` undoes it. Hints, taken and changing nothing: `MADV_NORMAL`, `MADV_RANDOM`, `MADV_SEQUENTIAL`, `MADV_WILLNEED`, `MADV_COLD`, `MADV_PAGEOUT` (memory is never paged out), `MADV_DONTDUMP`, `MADV_DODUMP` (no core dumps), `MADV_HUGEPAGE`, `MADV_NOHUGEPAGE` and `MADV_COLLAPSE` (anonymous memory gets 2 MiB pages where they fit whatever is asked). `MADV_POPULATE_READ` and `MADV_POPULATE_WRITE`: `EINVAL` where the range may not be read or written, else 0 (pages are made when touched). `MADV_REMOVE`: `EOPNOTSUPP` for a shared mapping, `EINVAL` for any other. `MADV_HWPOISON` and `MADV_SOFT_OFFLINE`: `EPERM` without `CAP_SYS_ADMIN`, `EINVAL` with it (no memory failure is injected). |
| 29 | `shmget(key, size, flags)` | A System V shared memory segment's ID (`shm.zig`): the one with `key`, or a new one with `IPC_CREAT` (`EEXIST` with `IPC_EXCL` if there is one), always a new one for `IPC_PRIVATE`; its owner and creator the caller's effective user and group, its mode the low 9 bits of `flags`. IDs as Linux gives them (the first is 0). `ENOENT`, `EACCES` by the segment's mode (`CAP_IPC_OWNER` passes), `EINVAL` for a size below 1 or above `SHMMAX` or above an existing segment's, `ENOSPC` past 4096 segments (`SHMMNI`), `ENOMEM` for `SHM_HUGETLB` (no large pages set aside, as Linux by default). One table for the machine, no IPC namespaces. |
| 30 | `shmat(id, addr, flags)` | The segment mapped shared, at `addr` (rounded down to a page with `SHM_RND`, else `EINVAL` if not on one; `EINVAL` if something is mapped there, unless `SHM_REMAP`) or where there is room; read-only with `SHM_RDONLY` (and not to be made writable: `mprotect` says `EACCES`), executable with `SHM_EXEC`. `EACCES` by the mode, `EINVAL` for no such ID. A removed segment can still be attached by its ID, as on Linux. Every region of a mapping counts as an attachment, as Linux counts them: one split by `mprotect` twice, a child's from `fork` once more; `munmap`, `execve` and the end of the process detach. |
| 31 | `shmctl(id, cmd, buf)` | `IPC_STAT` (read permission), `SHM_STAT` and `SHM_STAT_ANY` (by the place in the table, giving the ID; the last asks for nothing): a `shmid64_ds`, the mode with `SHM_DEST` once removed and `SHM_LOCKED`. `IPC_SET`: the owner, the group and the mode's 9 bits, by the owner, the creator or `CAP_SYS_ADMIN` (`EPERM`; `EINVAL` for -1 as an ID). `IPC_RMID`: by the same; the key goes at once and the segment, with its memory, with the last attachment. `IPC_INFO` (Linux's limits) and `SHM_INFO` (what is in use), each returning the highest place in use. `SHM_LOCK`, `SHM_UNLOCK`: the mark only, by Linux's rule (`CAP_IPC_LOCK`, or the owner within `RLIMIT_MEMLOCK`); memory is never paged out. `EINVAL` for another command. |
| 32 | `dup(fd)` | The lowest free descriptor, for the same open file: they share its offset. |
| 33 | `dup2(old, new)` | Closes what `new` was. |
| 34 | `pause()` | Waits for a signal to be handled; `EINTR`. |
| 35 | `nanosleep(req, rem)` | Ends at its time and the thread's timer slack after it (50 µs unless `PR_SET_TIMERSLACK` says otherwise), as Linux's: the CPU's timer is set for it, not for the next tick; the CPU goes to others meanwhile. A signal ends it with `EINTR`, and what was left is written at `rem`. |
| 36 | `getitimer(which, curr_value)` | The process's real-time alarm as it stands: an `itimerval` of the time left to a `SIGALRM` and the time between them, to the microsecond; or the process's virtual (`ITIMER_VIRTUAL`, user time) or profiling (`ITIMER_PROF`, user and system time) timer, to the microsecond. `EINVAL` for another `which`. |
| 37 | `alarm(seconds)` | The real-time alarm of the calling process: a `SIGALRM` in `seconds`, one shot, in place of what was set; 0 takes it away. Returns the seconds that were left, rounded to the nearest (1 rather than 0 for one still set), as Linux's. Kept by `execve`, not given to a child. |
| 38 | `setitimer(which, new_value, old_value)` | Sets the real-time alarm: a `SIGALRM` at `new_value.it_value`, and one every `new_value.it_interval` after it; no time left cancels it, whatever the interval, and no interval makes it one shot. The alarm it replaces at `old_value`, if given, before anything is set. `ITIMER_VIRTUAL` and `ITIMER_PROF` the same way, counting the process's CPU time (user time, `SIGVTALRM`; user and system time, `SIGPROF`) and looked at in each timer tick, as on Linux; a child made by `fork` does not have them, `execve` keeps them. `EINVAL` for another `which`. |
| 39 | `getpid()` | The ID of the process's first thread. |
| 40 | `sendfile(out_fd, in_fd, offset, count)` | Copies from a file (from its offset, which moves, or from `*offset`, which moves instead) to a file, socket, pipe or the console, in the kernel. `EINVAL` if `in_fd` is not a file. |
| 41 | `socket(domain, type, protocol)` | IPv4 TCP (`SOCK_STREAM`), UDP (`SOCK_DGRAM`), ICMP echo (`SOCK_DGRAM`, `IPPROTO_ICMP`) and raw of protocol 255 or ICMP (`SOCK_RAW`, `IPPROTO_RAW` or `IPPROTO_ICMP`: what it sends is the payload of a datagram of its protocol under the kernel's header, or with `IP_HDRINCL`, on from the start for 255, a whole datagram, its header the program's but for the total length and checksum and the source and identification it left 0, as Linux's `raw_send_hdrinc`; one frame at most, `EMSGSIZE` beyond, `EINVAL` for a header longer than the datagram; an ICMP one is given a copy of every ICMP datagram that comes, its header first, one of 255 nothing; `getsockname` says the protocol as the port); the Unix domain (`SOCK_STREAM`, `SOCK_DGRAM`, `SOCK_SEQPACKET`: a connection whose writes are messages, each read whole by one read, what does not fit lost with `MSG_TRUNC` in `recvmsg`'s flags, `EMSGSIZE` past 64 KiB); netlink (`AF_NETLINK`, `SOCK_RAW` or `SOCK_DGRAM`): route netlink (`NETLINK_ROUTE`), device events (`NETLINK_KOBJECT_UEVENT`) and generic netlink (`NETLINK_GENERIC`, with Wi-Fi's `nl80211`), below; packet sockets (`AF_PACKET`, `SOCK_RAW` or `SOCK_DGRAM`, below). `SOCK_NONBLOCK`, `SOCK_CLOEXEC`. `EAFNOSUPPORT` for other families (IPv6), `EPROTONOSUPPORT` for other protocols, `ESOCKTNOSUPPORT` for another type of netlink or packet socket. A raw IPv4 socket (`SOCK_RAW`) and a packet socket are `EPERM` without `CAP_NET_RAW`, as on Linux; a packet socket is `EACCES` within a network grant that does not let the process connect and bind at every address and port (its frames would reach any);
 a raw IPv4 socket is `EACCES` within such a grant too; with it, a raw IPv4 socket of another protocol is `EPROTONOSUPPORT`. The ICMP echo socket is anyone's, as Linux's with `ping_group_range` open (as Debian has it). |
| 56 | `clone(flags, stack, ptid, ctid, tls)` | With `CLONE_THREAD` a new thread (it must come with `CLONE_VM` and `CLONE_SIGHAND`): `CLONE_SETTLS`, `CLONE_PARENT_SETTID`, `CLONE_CHILD_SETTID` and `CLONE_CHILD_CLEARTID` are honoured. With `CLONE_FS` it shares its creator's root, working directory and creation mask (and mount table), as every thread a C library makes; without, it starts with a copy of them that is its own, and with `CLONE_NEWNS` beside that (`EPERM` without `CAP_SYS_ADMIN`, `EINVAL` with `CLONE_FS`) with a mount table of its own. It shares the descriptor table whether `CLONE_FILES` is given or not (Linux gives a copy without). Without `CLONE_THREAD`, a new process as `fork` makes, the low byte of `flags` the signal its parent gets when it ends; `CLONE_VFORK` holds the caller until the child calls `execve` or ends. `CLONE_VM` without `CLONE_THREAD` gets a copy of the memory, not the same memory (Linux shares it; `vfork` and `posix_spawn` work either way, but what the child writes before `execve` stays its own); `CLONE_FS` likewise gives a copy of the working directory, root and mask, not the same ones. `EINVAL` for sharing the descriptor table or the signal actions between processes. `CLONE_PIDFD` (a process only): a pidfd for the child (`pidfd_open`), its number written at `ptid` before the child runs (`EFAULT` and no child if it cannot be), which the child's own table does not have; `EINVAL` with `CLONE_PARENT_SETTID` (the same argument), with `CLONE_THREAD` (as Linux 6.1) and with `CLONE_DETACHED`. `CLONE_NEWNS` (a process only): the child has a mount table of its own, as after `unshare`; `EPERM` without `CAP_SYS_ADMIN`, `EINVAL` with `CLONE_FS`. |
| 57 | `fork()` | A new process: a copy of the caller's memory (its pages shared copy-on-write, each copied when either side first writes it; a 2 MiB page is copied as small pages), the same open files (descriptors and their close-on-exec flags copied), working directory, signal actions, mask and alternate stack, and limits; one thread with the caller's registers, returning 0. The parent gets the child's ID, and `SIGCHLD` when it ends. `EAGAIN` past the descendant limit, `ENOMEM`. `EINTR` while the caller's session is being ended (`myos_end_session`). |
| 58 | `vfork()` | `fork` that holds the caller until the child calls `execve` or ends. |
| 59 | `execve(path, argv, envp)` | Replaces the program of the calling process. The new one is loaded first: on an error the old one goes on as it was. Then the process's other threads end; it keeps its ID, parent, children, descriptors (but those marked close-on-exec), working directory, signal mask, pending signals and limits. Signal handlers go back to the default (ignored signals stay ignored); the alternate stack, FS and GS base and extended state are cleared; a parent waiting in `vfork` goes on. A file that starts with `#!` runs its interpreter with the file as an argument (one level, as on Linux): the path as the program named it, made absolute, no link followed (a link to a script is told the link's path, which Debian's `addgroup`, a link to `adduser`, goes by; Linux gives the string as it was passed, relative or not). The program runs under the caller's users and groups with the saved and filesystem ones made the effective ones, and capabilities by capabilities(7): a file with the set-user-ID bit makes its owner the effective user, one with the set-group-ID bit and the group's execute bit its group the effective group, as Linux's `bprm_fill_uid` (a set-user-ID program of user 0 has every capability the bounding set leaves); not under a mount with `MS_NOSUID`, not with `no_new_privs`, not where the process's view does not list the ID (it runs as its caller then), and for a script the interpreter's bits count, never the script's. A program file on a myfs volume is denied writers from before its mode and contents are read until the process ends or runs another program, and in a child of `fork` too: opening it for writing and `truncate` are `ETXTBSY` meanwhile, and `execve` of a file open for writing (the program, a script or the dynamic loader it names) is `ETXTBSY`, as Linux's `deny_write_access`; renaming over it and removing it are not refused. Then, by the program's path (links followed), the kernel applies its profile where a table of them is loaded (`myos_profiles`): for a script with none its interpreter's, and for a person's program with none (an effective user ID of 1000 to 59999) the default; the process's view, network grant and limits become what the profile gives, never more than they were ([decisions](decisions.md#how-a-profile-works)). If that cannot be made, `execve` fails with `ENOMEM` and the old program goes on. `AT_SECURE` is 1 when the IDs changed so or a program of a user other than 0 got capabilities (the C library then ignores `LD_PRELOAD` and its like); the process is not dumpable then, and its `/proc/<pid>` is user 0's. `ENOENT`, `ENOEXEC`, `EACCES` (the file's mode has no execute bit, as on Linux even for root; and for an interpreter, a script's or the program's, that the caller may not run or not reach: one that is not there is `ENOENT`), `ETXTBSY`, `E2BIG`, `EFAULT`, `ENOMEM`, `EINTR` (another thread replaced or ended the process first). |
| 60 | `exit(status)` | Ends the calling thread. The last thread's status is the process's: the parent sees `status & 0xff`. |
| 61 | `wait4(pid, status, options, rusage)` | Collects a child that has ended, any (`pid` -1), the one given, any in the caller's process group (0) or in the group `-pid`, and writes its status as Linux does (`code << 8`, or the signal that ended it; a fault the kernel killed it for counts as that fault's signal). An ended child is a zombie until then, or until its parent ends. `WNOHANG` returns 0 if none has ended; `WUNTRACED` also reports a child that stopped (`(sig << 8) | 0x7f`) and `WCONTINUED` one that was continued (`0xffff`), each once. `rusage` gets the child's CPU time (with its waited-for children's, all as user time) and the most memory it had. `__WALL` is taken (children of every kind: there is one kind here; `sudo` waits so), `__WCLONE` and `__WNOTHREAD` are `EINVAL`. `ECHILD`, `EINTR`, `EINVAL`, `EFAULT`. |
| 62 | `kill(pid, sig)` | Any process by its ID; `-1`: every process but `init` and the caller (`ESRCH` if there is none, else 0, as Linux); `0`: the caller's process group; `-pgid`: that group. Only one the calling thread may signal, by Linux's rule: its real or effective user is the target's real or saved one, or it has `CAP_KILL`, or the signal is `SIGCONT` within its session; `EPERM` else (for a group: when it may signal none of it; for -1 those are left out). The receiver's `si_uid` is the sender's real user. Any of the process's threads that does not block the signal takes it. Signal 0 checks. An ended process not yet collected takes nothing, without an error. `ESRCH`, `EINVAL`. |
| 63 | `uname(buf)` | Says `Linux`, release `6.1.0-myos`, machine `x86_64`: programs built for Linux check. The host name (`myos` from boot) and domain name (none) are the machine's, which `sethostname` and `setdomainname` set and `/proc/sys/kernel/hostname` and `domainname` say. |
| 67 | `shmdt(addr)` | Detaches the segment attached at `addr`: the mapping of it found at or after `addr` that would start there, and the rest of that segment's mapping up to its size, as Linux's. `EINVAL` if none, or `addr` is not on a page. |
| 72 | `fcntl(fd, cmd, arg)` | `F_DUPFD` and `F_DUPFD_CLOEXEC` (the lowest free descriptor from `arg` up), `F_GETFL`, `F_SETFL` (only `O_NONBLOCK` changes; `O_NOATIME` asked as `open` asks it, `EPERM`), `F_GETFD` and `F_SETFD` (`FD_CLOEXEC`, which `execve` honours). Record locks (`reclock.zig`): `F_GETLK`, `F_SETLK` (`EAGAIN` when another owner's lock is in the way), `F_SETLKW` (waits; `EINTR`), on byte ranges (`l_whence`, `l_len` 0 to the end, negative before `l_start`), read locks shared and write locks exclusive; POSIX locks are the process's and go when it closes any descriptor of the file or ends, the `F_OFD_` forms' are the open file's and go with it. A wait that would close a ring of owners waiting for each other is refused with `EDEADLK`, as on Linux. `F_ADD_SEALS` and `F_GET_SEALS` on a memory file: `F_SEAL_SEAL`, `SHRINK`, `GROW`, `WRITE` (`EBUSY` while a shared mapping that may write exists), `FUTURE_WRITE`; `EPERM` once sealed against seals, or for a descriptor not open for writing; `EINVAL` on another file. On a descriptor made with `O_PATH`: the two that copy it, `F_GETFD`, `F_SETFD` and `F_GETFL` only (`EBADF` for the rest). |
| 73 | `flock(fd, operation)` | An advisory lock on the whole file, held by the open file (shared by duplicates and across `fork`): `LOCK_SH`, `LOCK_EX`, `LOCK_UN`; it waits for a lock in the way unless `LOCK_NB` (`EWOULDBLOCK`). Given up when the open file's last descriptor closes; changing its kind gives up the old one first, as on Linux. The file is known by its mount's device number and its inode number (`open_file.lockKey`), for these and for record locks: every open of it is the same file, by any of its names and from inside a `chroot`. |
| 74 | `fsync(fd)` | Returns once what was written to the file is on the medium: the filesystem's `sync`. On myfs, of a file or a directory, a commit of the whole volume (its pages written back from the page cache, the device flushed, the superblock written and flushed). `EIO` if that failed or anything failed on the volume before, then and every time after, through every descriptor, until it is mounted again (`docs/persistence.md`). A file or directory in memory (the image, `/tmp`): 0. A directory is synced in the filesystem it was opened in, wherever it was renamed to, and one removed since too, as Linux's. |
| 75 | `fdatasync(fd)` | The same, for the data and size. |
| 76 | `truncate(path, length)` | `ftruncate` by path. `ETXTBSY` for a program file a process runs (`execve`), as on Linux. `EFBIG` as `ftruncate` for the size limit. |
| 77 | `ftruncate(fd, length)` | A file open for writing: cut short, or grown with zeroes that take no memory. `EINVAL` otherwise; `EFBIG` past 1 GiB, and `EFBIG` with `SIGXFSZ` sent for a file grown past the caller's `RLIMIT_FSIZE` (Linux's `inode_newsize_ok`). |
| 79 | `getcwd(buf, size)` | The working directory where it is now (it is an object: it follows a `rename` of it and of a directory above it), as the process's view shows it (`chroot`), with its NUL; returns the length including it. `ERANGE` if it does not fit; `ENOENT` for one removed since (Linux gives its path with " (deleted)" after it, which C libraries turn into `ENOENT`), . One outside the caller's root (a `chroot` with the working directory left outside, a directory of the old root after `pivot_root`) is said as Linux says it: "(unreachable)" and the path, which C libraries turn into `ENOENT`. |
| 80 | `chdir(path)` | `ENOTDIR` for what is no directory, `EACCES` for one the caller may not search. A child starts in its parent's directory. |
| 81 | `fchdir(fd)` | To the directory a descriptor is open on, wherever it is by now; one removed since too (as on Linux: `getcwd` and every path from it are `ENOENT` then). `EACCES` for a directory the caller may not search. |
| 82 | `rename(old, new)` | A file or a directory with all in it; a file of the new name, or an empty directory, is replaced. Within one filesystem (`EXDEV`); `EINVAL` into itself; `EBUSY` for a mount point. |
| 83 | `mkdir(path, mode)` | The mode asked less the umask, `01777` of it at most (never set-user-ID or set-group-ID of its own asking); in a set-group-ID directory the new one takes its group and its set-group-ID bit, as a file made there (`open`, `mknod`) takes its group (and loses a set-group-ID bit it asks for if its maker is not in that group, without `CAP_FSETID`). `EEXIST`, `ENOENT`, `ENOTDIR`, `EROFS`. |
| 84 | `rmdir(path)` | An empty directory: `ENOTEMPTY`, `ENOTDIR`, `EBUSY` for a mount point. |
| 85 | `creat(path, mode)` | `open(path, O_CREAT \| O_WRONLY \| O_TRUNC, mode)`, as on Linux: glibc calls it for `creat()` on x86_64 (GNU tar for the archive it writes). |
| 86 | `link(old, new)` | A second name for a file of `/tmp` or myfs (a hard link: `stat` says `st_nlink` 2, the same `st_ino`). `EPERM` for a directory, FIFO or symbolic link, and on FAT32; `EXDEV` across filesystems, `EROFS`, `EEXIST`. A link to another's file only with read and write permission on it, and never to a set-user-ID program or a set-group-ID one its group runs, unless with `CAP_FOWNER` (`EPERM`; Debian's `fs.protected_hardlinks`, always on). |
| 87 | `unlink(path)` | Takes the name away; the file lives while it is open. `EISDIR`, `EROFS`, `ENOENT` (also for `/etc/resolv.conf` where it is the kernel's stand-in: there is no file to remove). |
| 88 | `symlink(target, path)` | A symbolic link in `/tmp` or on myfs, stored as given (the target need not exist); followed by every call that follows links, read with `readlink`. Owned by its maker's filesystem user and group. `EPERM` on FAT32, `EROFS` where nothing can be written, `EEXIST` (not for `/etc/resolv.conf` where it is the kernel's stand-in: the link is made in its place). |
| 89 | `readlink(path, buf, size)` | What a symbolic link points to, cut to `size`: the image's (`/bin` and the rest), those made in `/tmp` and on myfs and EROFS volumes, and those of `/proc`: `/proc/self` (the caller's ID), `/proc/self/exe` (the program from the caller's root; `ENOENT` for one outside it) and `/proc/self/fd/<n>` (the path of a directory, where it is now, or of a file open for writing, as the view shows it; else `pipe:[0]`, `socket:[0]` or `anon_inode:[...]`), `/proc/self/cwd` (the working directory; a removed directory's path has ` (deleted)` after it) and `/proc/self/root` (`/`); another process's `exe`, `cwd`, `root` and `fd/<n>` the same way, as the caller's view shows them (`root`: the root of its view), for who may trace it (`EACCES` for anyone else, as Linux's `proc_pid_readlink`). `EINVAL` for anything else that exists, `ENOENT` otherwise. |
| 90 | `chmod(path, mode)` | Permission bits of a file or directory of `/tmp` or myfs, kept and reported by `stat` (`/tmp` itself 1777); on FAT32 the write bits only (its read-only attribute). Only by the owner or a thread with `CAP_FOWNER` (`EPERM`), as on Linux; the set-group-ID bit is dropped for a caller not in the file's group without `CAP_FSETID`. The rule is decided by the object changed: by its handle, and the change refused and walked again if the name names another by then. `EROFS` where nothing can be written. |
| 91 | `fchmod(fd, mode)` | The same through a descriptor (a file, a directory, the slave of a pseudo-terminal as its node in `/dev/pts`); a socket's bits are taken and not kept. A directory removed since it was opened is changed as Linux changes the inode of one (`fstat` of it then tells the new mode, by the same rule); so too `fchown` and `futimens` of it. |
| 92 | `chown(path, owner, group)` | Owner and group of a file or directory of `/tmp` or myfs (`-1` leaves one as it is), which `stat` reports; on FAT32 only user and group 0 (`EPERM`); `EROFS` where nothing can be written (the image's are user 0's). As on Linux: a thread with `CAP_CHOWN` may give any; another may give its own file to one of its groups, nothing else (`EPERM`); and, `CAP_CHOWN` or not, a process whose view lists its users and groups (`myos_ids`) may give a file only those it lists (`EPERM`). Of what is not a directory (a file, a device node, a FIFO, a socket), the set-user-ID bit and the set-group-ID bit (with the group's execute bit) are cleared by every `chown`, as Linux's `chown_common`, in the same change of the filesystem as the new owner (as `notify_change` with `ATTR_UID` and `ATTR_KILL_SUID`): no `execve` finds the new owner with the bits. Also `fchown` (93), `lchown` (94, the link itself), `fchownat` (260; `AT_SYMLINK_NOFOLLOW`, `AT_EMPTY_PATH`). A pseudo-terminal's node in `/dev/pts` takes another owner, group and mode too (`chown`, `chmod`, and `fchown` and `fchmod` of the slave's descriptor), kept with the terminal and told by `fstat` of its slave as well: `sudo` gives the terminal it makes for a command to the group `tty`. Not what keeps processes apart: views and rights do. |
| 95 | `umask(mask)` | The process's creation mask (022 at first; a child has its parent's): what `open` with `O_CREAT`, `mkdir` and `mknod` take from the mode asked for. Returns the old one. |
| 96 | `gettimeofday(tv, tz)` | |
| 98 | `getrusage(who, usage)` | The calling process's user and system time (`RUSAGE_SELF`), its ended threads' included, the calling thread's (`RUSAGE_THREAD`), or that of its children that were waited for, theirs included (`RUSAGE_CHILDREN`); the whole is exact to the moment, how it divides into user and system time sampled by the timer (as Linux's default accounting; [architecture](architecture.md)); the most memory had (`ru_maxrss`, KiB) and the time slices (`ru_nvcsw`); the other fields 0. `EINVAL` for another `who`. |
| 99 | `sysinfo(info)` | Memory in bytes (total and free), uptime, number of processes. No swap, no load averages. |
| 100 | `times(buf)` | The calling process's user and system time and its waited-for children's, in clock ticks (100 a second, `USER_HZ`), at `buf` if it is not null; returns the clock ticks since boot. `EFAULT`. |
| 102 | `getuid()` | The calling thread's real user (`cred.zig`): Linux's credentials, each thread's own (a real, an effective, a saved and a filesystem user and group, and supplementary groups); every process starts as user 0, group 0, and a new thread or child has its creator's. Also `geteuid` (107), `getgid` (104), `getegid` (108). What a process makes is its filesystem user's and group's. |
| 105 | `setuid(uid)` | Linux's rules, for the calling thread alone (glibc and musl make the call on every thread), with `CAP_SETUID` in its effective set for the privilege: privileged, all four become `uid`; else `uid` must be the real or saved user and becomes the effective and filesystem one; `EPERM` else, `EINVAL` for -1. Also `setgid` (106, `CAP_SETGID`), `setreuid` (113), `setregid` (114), `setresuid` (117) and `setresgid` (119) with theirs (the saved one follows `setreuid`'s rule; the filesystem one follows the effective one, except for a `setresuid` that asks for nothing new). A change of the effective or filesystem user or group makes the process not dumpable. The capabilities change with the users by capabilities(7)'s rules: when none of the real, effective and saved users is 0 any more the permitted and effective sets are cleared (not with `PR_SET_KEEPCAPS`) and the ambient one always; an effective user that stops being 0 clears the effective set, one that becomes 0 makes it the permitted one. |
| 109 | `setpgid(pid, pgid)` | Puts the caller or one of its children (`pid` 0: the caller) in the group `pgid` (0: its own ID), which must be its own ID or a group of the same session (one with a process not yet waited for: a group whose leader has ended and is still a zombie counts, as on Linux, so a shell puts the next program of a pipeline in the first one's group after that one ended). A session leader stays in its group. `EPERM`, `ESRCH`, `EINVAL`. |
| 110 | `getppid()` | The parent's process ID; an orphan's new parent's; 0 for none. |
| 111 | `getpgrp()` | The caller's process group. |
| 112 | `setsid()` | A new session and group, led by the caller; `EPERM` for a group leader. It has no controlling pseudo-terminal; the console stays where it is. A session leader that opens a pseudo-terminal's slave without `O_NOCTTY` while it has none takes it as its controlling terminal; when it ends, the foreground group gets `SIGHUP` and the session loses it, and when the master is closed the leader gets `SIGHUP` and `SIGCONT`. |
| 115 | `getgroups(size, list)` | The calling thread's supplementary groups, sorted; with `size` 0 how many; `EINVAL` if `size` is negative or less. |
| 116 | `setgroups(size, list)` | The calling thread's supplementary groups, sorted, at most 65536 (`NGROUPS_MAX`; `EINVAL`, and for -1 among them); with `CAP_SETGID` only (`EPERM`, asked before the size, as Linux). The list is shared with the threads and children made after, as Linux shares it. |
| 118 | `getresuid(ruid, euid, suid)` | The real, effective and saved users. Also `getresgid` (120). |
| 121 | `getpgid(pid)` | A process's group (0: the caller's); `ESRCH`. |
| 122 | `setfsuid(fsuid)` | The calling thread's filesystem user (what its files are made with and `chown` decides by) to `fsuid` if it is its real, effective, saved or filesystem one, or with `CAP_SETUID`; otherwise, and for -1, nothing changes. Returns the old one, never an error. One that stops being 0 takes the files' capabilities (`CAP_CHOWN`, `CAP_DAC_OVERRIDE`, `CAP_DAC_READ_SEARCH`, `CAP_FOWNER`, `CAP_FSETID`, `CAP_LINUX_IMMUTABLE`, `CAP_MAC_OVERRIDE`, `CAP_MKNOD`) out of the effective set, one that becomes 0 puts back those of them that are permitted, as on Linux. Also `setfsgid` (123). |
| 125 | `capget(header, data)` | The effective, permitted and inheritable sets of the thread whose ID the header (`struct __user_cap_header_struct`) names (0: the caller), in the header's version: 1 (`0x19980330`, the first 32 capabilities, one `struct __user_cap_data_struct`), 2 or 3 (`0x20071026`, `0x20080522`, two). An unknown version is answered with version 3 written into the header and `EINVAL`, or 0 when `data` is null (libcap asks so). `EINVAL` for a negative ID, `ESRCH` for one no thread has, `EFAULT`. Every thread starts as user 0 with every capability (0 to 40, `/proc/sys/kernel/cap_last_cap`) permitted, effective and in its bounding set, none inheritable or ambient; `/proc/<pid>/status` shows the five sets (`CapInh` to `CapAmb`) and `NoNewPrivs`. |
| 126 | `capset(header, data)` | The calling thread's own sets (`EPERM` for another's ID), by capset(2)'s rules (`EPERM`): the inheritable set within the old inheritable and permitted ones without `CAP_SETPCAP`, and within the old inheritable and bounding ones; the permitted set within the old one; the effective set within the new permitted one. The ambient set keeps what is still both permitted and inheritable. Capabilities above 40 are dropped; version 1 sets those above 31 to none. A permitted set that grows (`execve`) makes the process not dumpable, as a change of user does. |
| 124 | `getsid(pid)` | A process's session (0: the caller's); `ESRCH`. A process starts in its parent's group and session, or in its own if the kernel started it. |
| 127 | `rt_sigpending(set, size)` | The signals waiting that the thread blocks. |
| 128 | `rt_sigtimedwait(set, info, timeout, size)` | Takes a pending signal of `set` (the thread's or its process's, the lowest first) without running a handler, writes its `siginfo`, and returns it; waits for one until `timeout` (`EAGAIN`; for ever without one, at once for zero). While it waits the set is taken out of the thread's mask, so that a signal of it sent to the process comes to this thread. `EINTR` for a signal outside the set that a handler took. |
| 129 | `rt_sigqueueinfo(tgid, sig, info)` | Sends `sig` to the process with the caller's `siginfo` (`sigqueue`: `SI_QUEUE` and a value). A real-time signal is queued as often as it is sent, up to `RLIMIT_SIGPENDING` (1024) in the receiving process (`EAGAIN`). `EPERM` for an `si_code` of 0 or above, or `SI_TKILL`, to another process, and for one the caller may not signal (as `kill`). |
| 130 | `rt_sigsuspend(mask, size)` | Waits with `mask` blocked instead until a signal is handled; the old mask is back after the handler. `EINTR`. |
| 131 | `sigaltstack(ss, old_ss)` | The thread's alternate signal stack, used by handlers with `SA_ONSTACK`; reported as `SS_ONSTACK` while in use. |
| 137 | `statfs(path, buf)` | A myfs volume says its blocks of 4096 bytes, how many are free, inodes (`f_type` 0x6d796673, "myfs"); the filesystems in memory are reported as `tmpfs` (0x01021994; `/tmp` and each `mount -t tmpfs` with its limits in blocks and files, zeroes for no limit, and what is free of them), and the kernel's own as Linux's (`/proc` 0x9fa0, `/sys` 0x62656572, `/sys/fs/cgroup` 0x63677270, `/dev/pts`), wherever they are mounted; the overlay at `/` as overlayfs (0x794c7630), with the state volume's numbers. `f_flags` says the mount the path is on, as Linux's: `ST_RDONLY` (the mount or its filesystem read-only), `ST_NOSUID`, `ST_NODEV`, `ST_NOEXEC`, and `ST_RELATIME` and `ST_VALID` always. `ENOENT` for a path that does not exist. |
| 138 | `fstatfs(fd, buf)` | `statfs` of what the descriptor's file is on. |
| 140 | `getpriority(which, who)` | A process's nice value (`PRIO_PROCESS`; `who` 0 is the caller) as `20 - nice`. `ESRCH`; `EINVAL` for `PRIO_PGRP` and `PRIO_USER`. |
| 141 | `setpriority(which, who, prio)` | Sets it, clamped to -20..19 as on Linux. Kept and reported, not used: the scheduler gives every thread the same share. Asked as Linux's `set_one_prio`: another process only if the caller's effective user is its real or effective one (`EPERM`), a lower value only down to `20 - RLIMIT_NICE` (`EACCES`; the limit is 0 by default, so only back up), both unless the thread has `CAP_SYS_NICE`. |
| 142 | `sched_setparam(pid, param)` | One policy, `SCHED_OTHER`, with priority 0: that may be set, anything else is `EINVAL`. `pid` is 0 or a thread of the calling process. |
| 143 | `sched_getparam(pid, param)` | Priority 0. |
| 144 | `sched_setscheduler(pid, policy, param)` | As `sched_setparam`. `SCHED_FIFO` and `SCHED_RR` (priority 1 to 99, `EINVAL` otherwise) are asked as Linux asks them first: `EPERM` without `CAP_SYS_NICE` when `RLIMIT_RTPRIO` is 0 (its default) or below the priority; otherwise `EINVAL`, there being no real-time scheduler. |
| 145 | `sched_getscheduler(pid)` | `SCHED_OTHER`. |
| 146 | `sched_get_priority_max(policy)` | 0 for `SCHED_OTHER`; `EINVAL` for the real-time policies, which do not exist here. |
| 147 | `sched_get_priority_min(policy)` | The same. |
| 149 | `mlock(addr, length)` | The pages of the range (a part of a page is the whole page) are marked locked and counted against `RLIMIT_MEMLOCK` (8 MiB by default), as Linux's `do_mlock`: `EPERM` with a limit of 0, `ENOMEM` past it (pages already locked count once), neither with `CAP_IPC_LOCK`; `ENOMEM` for a range not all mapped. `/proc/<pid>/status` says them (`VmLck`). Memory is never paged out, so a lock keeps in nothing that was not; its pages are made when touched, not at once. A child made by `fork` has none locked; a locked mapping that `mremap` grows is counted again (`EAGAIN`). `mlock2` (325) with `MLOCK_ONFAULT` (`EINVAL` for other flags) is the same. |
| 150 | `munlock(addr, length)` | The range is not locked any more; `ENOMEM` for one not all mapped. |
| 155 | `pivot_root(new_root, put_old)` | The mount at `new_root` is `/` from now on for the caller and for every process and thread that sees its mount table and had its root (Linux's `chroot_fs_refs`; one with a root of its own keeps it), and the root they had, with what is mounted in it, is at `put_old` until `umount2(put_old, MNT_DETACH)` takes it away, which leaves the new root and what is mounted in it. Linux's rules and errors, in its order: `EPERM` without `CAP_SYS_ADMIN`; `ENOTDIR` and the path errors for either; `EBUSY` for a `new_root` or `put_old` in the mount the root is in; `EINVAL` for a `new_root` that is no mount point (`mount --bind` of it onto itself makes it one), a root now that is none (after `chroot`), a `put_old` not at or below `new_root`. `pivot_root(".", ".")` then `umount2(".", MNT_DETACH)` works as on Linux, from the new root or from a directory of the old root held open (`fchdir`): the old root is out of reach from the pivot on. A working directory that was the old root is the new one, for each of them; the caller's elsewhere in the old root is below `put_old`. Differences: `EBUSY` for a `put_old` that is a mount point already (mounts are not laid over each other); a table is changed where it is only if it is the caller's view's own (`unshare(CLONE_NEWNS)`, a first mount, an earlier pivot): a caller that sees the machine's table, or whose view was narrowed or given a root (`chroot`) from the table's, pivots a copy, alone (there is no `setns`); another process's working directory or own root elsewhere in the old root is the path it was, which names nothing after; a process whose root is above the old one sees the new root where it was mounted; `EBUSY` if the caller's root changed meanwhile; `ENOMEM`, `ENOSPC` when the table of mounts is full (the old root's mounts are each mounted again at `put_old`). |
| 157 | `prctl(option, ...)` | `PR_SET_NAME` and `PR_GET_NAME`: the calling thread's name (15 bytes; a new thread has its creator's, `execve` gives the program's). `PR_GET_DUMPABLE` and `PR_SET_DUMPABLE` (0 or 1; `EINVAL` else): whether the process is dumpable, which a change of a thread's effective or filesystem user or group sets to 0 and `execve` to 1 if its effective user and group are its real ones; while 0, `/proc/<pid>` is user 0's. The calling thread's capabilities (capabilities(7)): `PR_CAPBSET_READ` (1 or 0) and `PR_CAPBSET_DROP` (with `CAP_SETPCAP`, `EPERM`, then a capability's number, `EINVAL`) of the bounding set; `PR_GET_KEEPCAPS` and `PR_SET_KEEPCAPS` (0 or 1, `EINVAL` else; `EPERM` when locked), which keeps the permitted set when no user is 0 any more and which `execve` clears; `PR_GET_SECUREBITS` and `PR_SET_SECUREBITS` (`SECBIT_NOROOT`, `SECBIT_NO_SETUID_FIXUP`, `SECBIT_KEEP_CAPS`, `SECBIT_NO_CAP_AMBIENT_RAISE` and their locks; `EPERM` without `CAP_SETPCAP`, for a locked bit or a lock taken off, and for bits Linux 6.1 does not know); `PR_CAP_AMBIENT` (`IS_SET`, `RAISE` of one both permitted and inheritable, `LOWER`, `CLEAR_ALL`; the arguments not used must be 0, `EINVAL`); `PR_SET_NO_NEW_PRIVS` (1, the other arguments 0) and `PR_GET_NO_NEW_PRIVS`: once set it stays, in the threads and children made after and across `execve`, which then gives no capability the thread had not. `PR_SET_TIMERSLACK` and `PR_GET_TIMERSLACK`: how much later than asked the calling thread's sleeps and waits with a timeout may end, in nanoseconds (50 µs at first, as Linux's; 0 sets that again; a new thread has its creator's). `PR_SET_PDEATHSIG` (a signal's number, 0 for none; `EINVAL` past 64) and `PR_GET_PDEATHSIG`: the signal the process gets when its parent ends, whoever adopts it then or if nobody does (a process the kernel started has no parent), as Linux sends it for each child in `forget_original_parent`; not inherited by a child, cleared by a change of its effective or filesystem user or group or a permitted set that grows, and by an `execve` that makes such a change, as on Linux. It is the process's, where Linux keeps one for each thread and sends it when the thread that made it ends, so a child of a thread that ends before its process gets none. `PR_SET_CHILD_SUBREAPER` (nonzero or 0) and `PR_GET_CHILD_SUBREAPER` (an `int` written at the address): a subreaper adopts the children its descendants leave when they end, the nearest one that is not ending itself (with none, `init`); not inherited by a child, kept across `execve`, as on Linux. Other options: `EINVAL`. |
| 158 | `arch_prctl(code, addr)` | `ARCH_SET_FS`, `ARCH_SET_GS`, `ARCH_GET_FS`, `ARCH_GET_GS`: the thread's FS and GS base, kept across switches, also when the program sets them itself with `wrfsbase`/`wrgsbase` (FSGSBASE, on where the CPU has it). A base outside user space is `EPERM`. |
| 161 | `chroot(path)` | The directory at `path` is the caller's `/` from now on (its threads' and the children's it makes): the process's root and no mount, as Linux's, so the mount table is the one it was, what is mounted below the directory (before or after) is seen from it, and the rest is out of reach. `..` at the root stays there, links are read from it, and paths shown back (`getcwd`, `/proc/self/exe`, `/proc/self/cwd`) are said from it; `/proc/self/mounts` and `mountinfo` list the mounts at or below it, from it. The working directory stays where it is: outside the root, `getcwd` says it after "(unreachable)", and a relative path from it reaches only what the view does (on Linux it reaches the tree outside). What the caller's view showed below the directory stays, the rest is gone. `EPERM` without `CAP_SYS_CHROOT`; `ENOTDIR`, `ENOMEM`, and the path errors. |
| 162 | `sync()` | Every myfs volume committed, and every object in the page cache written back and its device flushed; always 0 (errors stay for the next `fsync`). |
| 165 | `mount(source, target, type, flags, data)` | A myfs volume (`"myfs"`) or a FAT32 volume (`"vfat"`), read-write unless `MS_RDONLY` (`EROFS` for read-write on a device that cannot be written; at a read-write myfs mount, files a crash left nameless on its orphan list are freed); or an EROFS volume (`"erofs"`; files as they are or compressed with LZ4; any other type is `ENODEV`), read-only: on the block device whose node `source` names (`/dev/nvme0n1p2`, or a node made anywhere; `ENOTBLK` for what is no block device's node, `ENOENT` for nothing there, `ENXIO` for a number no device has), or the kernel's `/dev` (`"devtmpfs"`), `/dev/pts` (`"devpts"`), `/proc` (`"proc"`), `/sys` (`"sysfs"`) or `/sys/fs/cgroup` (`"cgroup2"`) again, or a new filesystem in memory (`"tmpfs"`: empty, its own each time, gone with its mount), their source not looked at, mounted at the directory `target`: for EROFS `MS_RDONLY` is needed (`EROFS` without it); `MS_RDONLY`, `MS_NOSUID`, `MS_NODEV` and `MS_NOEXEC` are kept with the mount, each mount of a table its own (one filesystem can be read-only at one mount and written through another): under `MS_RDONLY` every call that changes is `EROFS` (`open` for writing, with `O_TRUNC`, or making a file, `truncate`, `mkdir`, `mknod`, `symlink`, `link`, `unlink`, `rmdir`, `rename`, `chmod`, `chown`, `utimensat`, `setxattr` and `removexattr`, by a path or a descriptor, and `access` with `W_OK`), in Linux's order: after `EEXIST` for a name there and `EXDEV` between mounts, before `EACCES` but for an existing file opened for writing, where the permission is asked first (`do_dentry_open`); a device's node, FIFO or socket under it still opens for writing; under `MS_NOSUID` `execve` ignores the set-user-ID and set-group-ID bits of its files; under `MS_NODEV` a device's node does not open (`EACCES`, before the node's permission); under `MS_NOEXEC` `execve` of a file there, or of the script's interpreter or dynamic loader a program names, is `EACCES`, and an `mmap` of a file there with `PROT_EXEC` `EPERM`; `/proc/mounts` and `mountinfo` say `ro`, `nosuid`, `nodev` and `noexec` of the mount, `mountinfo`'s last field `ro` or `rw` of the filesystem; `MS_NOATIME`, `MS_NODIRATIME`, `MS_RELATIME` and `MS_SILENT` are taken and change nothing, any other flag is `EINVAL` (no remount, bind or move); `data` is looked at for `tmpfs`, as Linux reads it: `size=` (bytes, with `k`, `m`, `g` or `%` of memory; rounded up to pages) or `nr_blocks=`, `nr_inodes=` (a hard link counts as one), `mode=`, `uid=`, `gid=` (its own directory's; 1777 and the caller's else), `huge=`, `inode32`, `inode64` and `noswap` taken and changing nothing, any other `EINVAL`; without `size=` half of the machine's memory and as many files as half its pages, with 0 no limit; past either `ENOSPC`; and for `vfat`: `uid=`, `gid=`, `umask=`, `fmask=` and `dmask=` (decimal IDs, octal masks; the mounter's real user and group and its umask for what is not given), Linux's other `vfat` options taken and acting on nothing, any other `EINVAL`. `EINVAL` for a device without a volume of that type (FAT12, FAT16 and exFAT are not read; nor are EROFS images with unknown incompatible features, extra devices or the 48-bit layout; the log says why), `EBUSY` for a device or directory something is mounted on already, and for a device that it, its disk or one of its partitions is open for writing as a whole, `ENOTDIR`, `EIO`, `ENOMEM`, `ENOSPC` when the table of mounts is full (32 slots, every view's together). Only with `CAP_SYS_ADMIN` (`EPERM`). The mount is in the caller's mount table: a process with no view has the machine's; a view sees the table of the view it was made from (or the machine's) until a process in it first mounts or unmounts, and from then on a copy of its own, so what is mounted in a view is seen in it (and in views made from it after) and nowhere else, and is unmounted when the view ends (its last process gone): taken apart then by a thread of the kernel's, a volume closed and its device free to open for writing, with no call made after; one whose directory another process still holds, or whose file is still open, is out of every walk and taken apart when the last of those is let go of. In a view the source is walked as any path (a device the view hides is `ENOENT`), and `devtmpfs` and `devpts` are `EPERM` unless the view shows all of `/dev` or `/dev/pts`. `/proc/self/mounts` and `mountinfo` say the caller's table, `/proc/<pid>/mounts` that process's. Every change to an EROFS volume, or to a volume mounted read-only, is `EROFS`; a private `mmap` of a myfs or FAT32 file reads the pages it maps when it is made. A FAT32 volume has no links, FIFOs or sockets (`EPERM`); its files and directories are the mount's owner's and group's (a `chown` to anyone else is `EPERM`), rwx for all under the file mask or the directory mask, a read-only file without its write bits; `chmod` sets and clears the read-only attribute (a mode with other bits changed is `EPERM`); its times are to two seconds (the last access to the day); its names are found without regard to the case of ASCII letters; its `rename` is not atomic, and what a crash can do to it is in [persistence](persistence.md#fat32); `statfs` says `MSDOS_SUPER_MAGIC`, in clusters. An EROFS volume shows the image's modes, owners, groups, link counts and times in `stat` (of directories and links too), its symbolic links, and runs its programs (`execve` reads them whole); a damaged file is not found (`ENOENT`), a damaged compressed block or one compressed in a form not read (fragments, another algorithm) is `EIO` to a read, and its devices, FIFOs and sockets are not shown. With `MS_BIND`, `MS_REMOUNT`, `MS_MOVE` or a propagation flag the call makes no new filesystem's mount and reads no type, and acts on the caller's mount table alone, in the order Linux looks at the flags. `MS_BIND`: the directory `source` is at `target` too, as a mount of its own (all of a mount where `source` is its mount point, else that directory, wherever it is renamed to; with `MS_REC` the mounts below it too), with the flags of the mount `source` is in, not the call's, as Linux; `EINVAL` for a source that is no directory (a file is not mounted on a file) and for none, `ENOTDIR` for a directory onto what is none, `EBUSY` for a `target` that is a mount point already (a mount is not laid over another), `EPERM` in a view for a source it does not show all of. `MS_REMOUNT \| MS_BIND`: the mount at `target` has the call's `MS_RDONLY`, `MS_NOSUID`, `MS_NODEV` and `MS_NOEXEC` and no others from now on, for the next call and for the files already open through it; `EINVAL` for what is no mount point. `MS_REMOUNT` alone: those flags too, and `EBUSY` for `MS_RDONLY` on a filesystem that takes changes (it is not made read-only while mounted); one that is read-only stays so. `MS_SHARED`, `MS_PRIVATE`, `MS_SLAVE`, `MS_UNBINDABLE` (with or without `MS_REC`): every table is private, so each succeeds and changes nothing; `EINVAL` for two of them, another flag beside, or no mount point. `MS_MOVE`: the mount at `source` is at `target`, with the mounts below it, and a directory held in it (a working directory) is at its new path; `EINVAL` for a `source` that is no mount point or is `/`, `ELOOP` for a `target` at or below it, `EBUSY` for a `target` that is a mount point. `ENOSPC` when the 32 mounts are taken. |
| 166 | `umount2(target, flags)` | Takes away what `mount` put at `target`; a myfs volume is committed first. `EBUSY` while a file or a directory of it is open or a process works in it (a call that is only passing through it, a walk or another process reading `/proc/mounts`, is waited for a moment instead, as Linux waits for those readers); `EINVAL` for a directory nothing was mounted on by `mount` (the root and `/tmp` stay) and for flags but `UMOUNT_NOFOLLOW`; `EPERM` as for `mount`. Out of the caller's table only (`mount`): in a view, a mount it saw in the table it was made from goes from its own copy and stays where else it is, the kernel's own (`/proc`, `/sys`, `/dev`, `/tmp`) too; `EBUSY` also while a directory of it is held or a file of it open by any process, and while another is mounted below it in the caller's table. A filesystem in memory of `mount -t tmpfs` goes with its mount, what is in it too (`EBUSY` while a file of it is open or mapped). The caller's root (`chroot`, `pivot_root`) is never taken away (`EBUSY`), but once after `pivot_root(".", ".")`, with `MNT_DETACH`: the old root, named as `.` at the new root or from a directory of the old root. A mount made by `MS_BIND` or `MS_MOVE` (or by `MS_REMOUNT` of one two tables held) is taken out of the caller's table; `EBUSY` while a directory of it is held or another is mounted below it (a file open through it does not keep it). With `MNT_DETACH` such a mount is out of the table at once, with the mounts below it, and goes when nothing holds it: a bind, and a mount the kernel can take apart by itself (a `tmpfs`, `proc`, `sysfs`, `devtmpfs` or `devpts` mounted by `mount`, a volume); `EINVAL` with `MNT_DETACH` for the boot's own mounts. |
| 169 | `reboot(magic1, magic2, cmd, arg)` | Restart, halt or power off the machine. The magic numbers and the commands as Linux's: `MAGIC1` 0xfee1dead and `MAGIC2` 672274793 (or `MAGIC2A`, `MAGIC2B`, `MAGIC2C`), `RESTART` 0x01234567, `HALT` 0xCDEF0123, `POWER_OFF` 0x4321FEDC; `arg` is ignored, as with Linux's `RESTART`. With `CAP_SYS_BOOT` in a process without a view only (`EPERM`); a wrong magic or a command MyOS does not take (kexec, CAD, suspend and the rest are `EINVAL`). Before the firmware ends the machine every filesystem is synced and unmounted and the network's lease given back; Linux leaves the syncing to the caller, MyOS does it here. A restart goes through the FADT's reset register, then the keyboard controller's reset line, then a triple fault; a power off writes the SLP_TYP values of the DSDT's `_S5` package (or the spec's 5 where there is none) with SLP_EN to the PM1a and PM1b control blocks, and halts where there is no S5 to write, as Linux's does. |
| 170 | `sethostname(name, len)` | The machine's host name, which `uname` says (one for the machine: there are no UTS namespaces). With `CAP_SYS_ADMIN` in a process without a view only (`EPERM`); `EINVAL` for more than 64 bytes; `EFAULT`. |
| 171 | `setdomainname(name, len)` | The same for the domain name. |
| 186 | `gettid()` | |
| 188-199 | `setxattr`, `lsetxattr`, `fsetxattr`, `getxattr`, `lgetxattr`, `fgetxattr`, `listxattr`, `llistxattr`, `flistxattr`, `removexattr`, `lremovexattr`, `fremovexattr` | Extended attributes: no filesystem here keeps them, and each call answers as Linux does on a filesystem without them (FAT, say): a list is empty (0), and an attribute is neither read, set nor removed (`EOPNOTSUPP`), which `ls -l`, `cp -a`, `tar` and `dpkg` take as "none here". What is named is looked up first (`ENOENT`, `ENOTDIR`, `EBADF`); an attribute's name is 1 to 255 bytes (`ERANGE`); `EINVAL` for flags of `setxattr` but `XATTR_CREATE` and `XATTR_REPLACE`. |
| 200 | `tkill(tid, sig)` | As `tgkill` with the calling process. |
| 201 | `time(tloc)` | Seconds of the real-time clock. |
| 202 | `futex(addr, op, val, timeout, addr2, val3)` | `FUTEX_WAIT`, `FUTEX_WAKE`, `FUTEX_WAIT_BITSET`, `FUTEX_WAKE_BITSET`, `FUTEX_REQUEUE`, `FUTEX_CMP_REQUEUE`, with or without `FUTEX_PRIVATE_FLAG` and `FUTEX_CLOCK_REALTIME`. A futex in memory several processes share (a shared mapping) is known by the object and offset, so processes wait and wake on it together. Timeouts end at their time and the thread's timer slack after it, never early. |
| 203 | `sched_setaffinity(pid, size, mask)` | Kept and obeyed: the thread waits and runs only on the CPUs of the mask (the first 64 are looked at), and the caller is moved before the call returns, as on Linux. A new thread has its creator's. `EINVAL` for a mask with no CPU that is up, `EFAULT`, `ESRCH`. |
| 204 | `sched_getaffinity(pid, size, mask)` | The thread's mask, of the CPUs that are up; 8 bytes. `EINVAL` for a size below 8, `ESRCH` for a thread not of the caller's process. |
| 217 | `getdents64(fd, buf, count)` | The next entries of a directory as `struct linux_dirent64`, "." and ".." first; 0 at the end. `d_ino` is the inode number `lstat` gives (a mount point's is the directory's under it, as on Linux); on myfs the offsets stay valid while other entries come and go. The directory is the one opened, wherever a `rename` put it since; `ENOENT` for one removed since (as on Linux). `EINVAL` if not one entry fits. |
| 218 | `set_tid_address(ptr)` | Returns the thread ID. When the thread exits, zero is written to `ptr` and one futex waiter on it is woken. |
| 221 | `fadvise64(fd, offset, len, advice)` | `posix_fadvise`: advice checked (`EINVAL` beyond `POSIX_FADV_NOREUSE`) and taken, but nothing is done with it: the page cache reads ahead by what it sees. `ESPIPE` for a pipe. |
| 222 | `timer_create(clock, sevp, timerid)` | A POSIX timer of the process, not set (`posix_timer.zig`); its ID at `timerid`: given on from the last one, from 0, the next free one (as Linux since 6.4, not the lowest free). Clocks: `CLOCK_REALTIME`, `CLOCK_MONOTONIC`, `CLOCK_BOOTTIME`, `CLOCK_TAI`, the two alarm clocks as their base clocks (`EPERM` without `CAP_WAKE_ALARM`), `CLOCK_PROCESS_CPUTIME_ID`, `CLOCK_THREAD_CPUTIME_ID` and the encoded CPU-time clocks of the caller's process and its threads; `EOPNOTSUPP` for the raw and coarse clocks and a descriptor's, `EINVAL` for another clock and for another process's CPU-time clock (Linux has timers on those). `sevp`: `SIGEV_SIGNAL` (and `SIGEV_THREAD`, which the kernel sees as that) to the process, `SIGEV_THREAD_ID` to one of its threads, `SIGEV_NONE`; none: `SIGALRM` with the ID as its value. The signal comes with `si_code` `SI_TIMER`, the ID, the value and `si_overrun`; it is queued once at a time, and the timer counts against `RLIMIT_SIGPENDING` as a queued signal while it exists (`EAGAIN` beyond it). `EINVAL` for a signal out of 1 to 64, a thread not of the process, another kind; `EFAULT`. Not given to a child; `execve` and the process's end delete them. |
| 223 | `timer_settime(timerid, flags, new, old)` | Set to expire after `new`'s value (`TIMER_ABSTIME`: at that time of its clock) and every interval after; value 0 stops it. The old setting at `old` (`EFAULT` there leaves the new one made). A repeating timer is set for its next expiration when its signal is taken, and the expirations missed until then are the overrun; one whose signal is ignored goes on, no sooner than a tick on. A pending signal of the timer is taken back, as Linux since 6.13. On a CPU-time clock it is looked at in the tick, against the clock. `EINVAL` for a timer there is not, a null `new`, a time that is not valid. |
| 224 | `timer_gettime(timerid, curr)` | The time to the next expiration (0: not set, or expired once) and the interval; a repeating timer whose signal waits, or that tells nobody, moved past now first (counting overruns), as Linux. `EINVAL`, `EFAULT`. |
| 225 | `timer_getoverrun(timerid)` | The overruns the timer's last signal told, up to `DELAYTIMER_MAX`. `EINVAL`. |
| 226 | `timer_delete(timerid)` | The timer stopped and gone, its pending signal with it. A callback under way on another CPU is waited for. `EINVAL`. |
| 228 | `clock_gettime(clock, ts)` | `CLOCK_MONOTONIC` (and `_RAW`, `_COARSE`, `CLOCK_BOOTTIME`): time since boot, from the TSC where Linux would read it (invariant, or not taken to be out of step between packages; watched against the HPET), kvmclock under KVM where it is not, and the HPET otherwise. `CLOCK_REALTIME` (and `_COARSE`): the RTC's date at boot plus that; `CLOCK_TAI` the same (Linux's offset until `adjtimex` sets one, 0). The CPU-time clocks: `CLOCK_PROCESS_CPUTIME_ID` the process's run time (its threads', the ended ones' too, each to the moment), `CLOCK_THREAD_CPUTIME_ID` the calling thread's; and those `clock_getcpuclockid` and `pthread_getcpuclockid` make (Linux's encoding: a process's by its ID, any process's; a thread's, of the caller's own process only), counting the run time, user time or user and system time (`CPUCLOCK_SCHED`, `VIRT`, `PROF`). `EINVAL` for other clocks and for a process or thread there is not. The vDSO answers none of the CPU-time clocks itself: it makes the system call. |
| 229 | `clock_getres(clock, res)` | How fine a clock is: 1 ns for every clock `clock_gettime` has but the coarse ones and the CPU-time clocks of user (and system) time, a timer tick (10 ms) for those, as Linux says (here they are read from the one source too, finer than that). A null `res` only asks whether the clock is. `EINVAL`, `EFAULT`. (`wget` asks at its start.) |
| 230 | `clock_nanosleep(clock, flags, req, rem)` | With `TIMER_ABSTIME` too. On a CPU-time clock of the process or of another of the caller's threads: until it has had that much CPU time (or its clock reads that), looked at every tick (a thread that ends ends the sleep); on the caller's own thread clock `EINVAL`, as Linux. |
| 231 | `exit_group(status)` | Ends the process: every thread, wherever it is. Its files, its working directory and its view of the filesystem, and with the last view of a mount table the table, are given up before its parent is told: once `wait4` returns for it, no mount only it saw is in the way of an `rmdir` or `umount2`. |
| 232 | `epoll_wait(epfd, events, max, timeout)` | The watched descriptors that are ready, waiting up to `timeout` ms (for ever if negative). Only what is on the instance's ready list is looked at: a watched object's change puts its watch there (Linux's `ep_poll_callback`), and a level-triggered watch that is still ready goes back on it after it is reported, at its end (fewer asked for than are ready: the rest are taken in turn by the next calls). `EPOLLET` reports a ready file once, and again only on a new edge of what it asks for (new data, where there was some already too; room; a hang-up or an error), not for a read of its own; `EPOLLONESHOT` reports once until `EPOLL_CTL_MOD`. Of instances watching one object with `EPOLLEXCLUSIVE`, a change wakes one with a thread waiting (in turn), and is left on the ready lists of those before it whose threads were busy; one that is closed passes its wake on (`readiness.zig`). A watch is on the open file: closing the descriptor, or reusing its number for another file, ends it. A signal ends the wait with `EINTR`. |
| 233 | `epoll_ctl(epfd, op, fd, event)` | `EPOLL_CTL_ADD`, `MOD`, `DEL`. The open file the descriptor is on is watched: closing the descriptor, or the number coming to stand for another file, ends the watch (Linux keeps it while another descriptor still has the file, after a `dup`). `EPERM` for files and directories (always ready). Linux's errors, in its order. An epoll instance may watch another: `ELOOP` for a loop, or for a chain of more than five instances (Linux's `EP_MAX_NESTS`); `EINVAL` for the instance itself, under any number. `EPOLLEXCLUSIVE` only with `EPOLL_CTL_ADD`, with `EPOLLIN`, `EPOLLOUT`, `EPOLLWAKEUP`, `EPOLLET` (and `EPOLLHUP`, `EPOLLERR`), not on an epoll instance; `EPOLL_CTL_MOD` of such a watch: `EINVAL`. |
| 234 | `tgkill(tgid, tid, sig)` | A thread of the calling process (`ESRCH` otherwise), if the calling thread may signal that thread (its users, as `kill`; `EPERM`). `EAGAIN` when a real-time signal cannot be queued. |
| 239 | `get_mempolicy(mode, nodemask, maxnode, addr, flags)` | One memory node, the default policy: mode 0 and an empty mask. No flags. |
| 247 | `waitid(idtype, id, info, options, rusage)` | `wait4` told in a `siginfo` (`SIGCHLD`; `CLD_EXITED`, `CLD_KILLED`, `CLD_STOPPED`, `CLD_CONTINUED`; the child's ID and status). `P_ALL`, `P_PID`, `P_PGID` (0: the caller's group), `P_PIDFD` (the child a pidfd refers to: `EBADF` for a descriptor that is none, `ECHILD` once it was collected or for one that is no child; with `PIDFD_NONBLOCK` as with `WNOHANG`, and `EAGAIN` where that finds nothing); `WEXITED`, `WSTOPPED`, `WCONTINUED` (at least one), `WNOHANG` (`si_pid` 0 if nothing is ready), `WNOWAIT` (the child stays to be waited for), `__WALL`. `EINVAL` for other flags. |
| 253 | `inotify_init()` | `inotify_init1` with no flags. |
| 254 | `inotify_add_watch(fd, path, mask)` | Watches a path for the events of `mask` (`inotify.zig`): a directory's watch hears its entries made, written, closed after writing, given new times, moved (`IN_MOVED_FROM`/`IN_MOVED_TO` with one cookie) and removed, with their names; a watch on a file or directory hears its own, `IN_MOVE_SELF` when it is renamed (the watch follows it, and the watches on what is under a renamed directory), `IN_DELETE_SELF` and then `IN_IGNORED` when it goes (removed, or replaced by a rename). The same path again gives the same watch (`IN_MASK_ADD`, `IN_MASK_CREATE` as on Linux); `IN_ONLYDIR`, `IN_DONT_FOLLOW`, `IN_ONESHOT`. A file with two names is watched by the name the watch was given. Changes made through system calls are heard on every filesystem; what a filesystem changes by itself (none does yet) would not be. `ENOENT`, `ENOTDIR`, `EINVAL` for no event. |
| 255 | `inotify_rm_watch(fd, wd)` | The watch goes, with `IN_IGNORED`. `EINVAL` for one the instance does not have. |
| 257 | `openat(dirfd, path, flags, mode)` | `open` with a relative path starting at the directory `dirfd` is open on, or at the working directory for `AT_FDCWD`. `ENOTDIR` if `dirfd` is open on something else, `EBADF` if it is not open; neither matters for an absolute path. The directory is the object the descriptor is open on: it is the same after a `rename` of it or of a directory above it, and `ENOENT` for every name in it once it is removed, while `.` there is the removed directory itself (`openat(fd, ".")`, `stat(".")`: what it was, with a link count of 0, as `fstat` of it says). A path that ends at `/proc/self/fd/<n>` or `/proc/self/cwd` (`/dev/fd/<n>`, `/dev/stdin`) opens the object itself, as Linux's: a new end of a pipe (bash's `<(...)`), a file with an offset of its own, whatever its name is now and whether it has one, a new listing of a directory, a device or the terminal again; no more than the descriptor's rights allow (`EPERM`); `ENXIO` for a socket, an eventfd and their like; `stat` and `access` of such a path say what `fstat` does. Other calls follow the link by its text. |
| 258 | `mkdirat(dirfd, path, mode)` | As `mkdir`. |
| 259 | `mknodat(dirfd, path, mode, dev)` | `S_IFIFO` makes a FIFO (named pipe, `fifo.zig`) in `/tmp`: opening it for reading waits for a writer and for writing waits for a reader, as on Linux (with `O_NONBLOCK` a reader opens alone and a writer nobody reads gets `ENXIO`), a signal ends the wait (`EINTR`), and the ends are a pipe's; `O_RDWR` opens both ends at once and never waits, as on Linux (it is its own reader and writer). `stat` says `S_IFIFO`, listings `DT_FIFO`; `unlink` and `rename` work on it. `S_IFREG` (or no type) makes an empty file, `S_IFSOCK` a socket's name nobody listens on. `S_IFCHR` and `S_IFBLK` make a device's node of number `dev` (Linux's encoding), which opens that device wherever it is (`ENXIO` for a number no device has), with `CAP_MKNOD` and no view only (`EPERM`). FIFOs, sockets' names and nodes can be made in `/tmp`, `/dev` and on myfs; FAT32 and `/dev/pts` answer `EPERM`, as Linux's; `EROFS` where nothing can be made. `mknod(path, mode, dev)` (133) is the same from the working directory. |
| 262 | `newfstatat(dirfd, path, statbuf, flags)` | `stat` by path, relative as for `openat`; of the descriptor itself with an empty path and `AT_EMPTY_PATH`. Files, directories, the `/proc` and `/dev` entries; `AT_SYMLINK_NOFOLLOW` shows `/proc/self` and `/proc/self/exe` as the links they are. |
| 263 | `unlinkat(dirfd, path, flags)` | `unlink`, or `rmdir` with `AT_REMOVEDIR`. |
| 264 | `renameat(olddirfd, old, newdirfd, new)` | As `rename`. |
| 265 | `linkat(olddirfd, old, newdirfd, new, flags)` | `link` relative to descriptors; `AT_SYMLINK_FOLLOW` links what a link points to (without it a link to a link is refused, `EPERM`). `AT_EMPTY_PATH` (the file `olddirfd` is open on) needs `CAP_DAC_READ_SEARCH` (`ENOENT`), as in Linux 6.1, and links a file whose open file keeps the path it was opened by (one made with `O_PATH`, or open for writing) while that path still names it; `ENOENT` for a file open for reading only, where Linux links it ([roadmap](todo.md#programs-and-compatibility)), `EPERM` for what `link` refuses. |
| 266 | `symlinkat(target, dirfd, path)` | `symlink` relative to a descriptor. |
| 267 | `readlinkat(dirfd, path, buf, size)` | As `readlink`. An empty `path`: the link `dirfd` is of, a descriptor made with `O_PATH` and `O_NOFOLLOW` (`ENOENT` for a descriptor of anything else, as Linux's). |
| 268 | `fchmodat(dirfd, path, mode)` | `chmod` relative to a descriptor. |
| 269 | `faccessat(dirfd, path, mode)` | As `access`. |
| 270 | `pselect6(nfds, readfds, writefds, exceptfds, timeout, sigmask)` | `select` with its wait as a `timespec` (written back as what was left, as Linux does; glibc's `select` and `pselect` are both this call), and with a signal mask in place while it waits: the sixth argument points at the mask's address and its size (a null argument or a null address: no mask). A signal the mask lets in ends the wait (`EINTR`), its handler runs, and the thread's own mask is back after it. `EINVAL` for a mask of another size. |
| 271 | `ppoll(fds, nfds, timeout, sigmask, sigsetsize)` | `poll` with its wait as a `timespec` (null: for ever; written back as what was left) and a signal mask in place while it waits, as `pselect6`. `EINVAL` for a time that is none or a mask of another size. |
| 272 | `unshare(flags)` | `CLONE_NEWNS`: the calling thread has a mount table of its own from now on, a copy of the one it saw, and so have the threads and the children it makes after: what it mounts, binds, moves and unmounts is seen by them and by no one else. `EPERM` without `CAP_SYS_ADMIN`. `CLONE_FS`, which `CLONE_NEWNS` implies: its root, working directory and creation mask are its own. As on Linux, beside other threads the caller alone gets its own and the others keep what they had (a Go program does it on a thread it keeps: `runtime.LockOSThread`, then `unshare`); a thread it makes with `CLONE_FS` shares them, a child made by `fork` starts from them, and `execve` makes them the process's. `/proc/self` goes on saying the process's, its main thread's. `CLONE_SYSVSEM` asks for what is there; so does `CLONE_FILES` in a process with one thread, and beside other threads it is `EINVAL` (Linux gives the caller a copy of the descriptor table; the descriptors are the process's here). `EINVAL` for any other flag (the other namespaces are not there). |
| 273 | `set_robust_list(head, size)` | The thread's list of robust mutexes: when it ends (on its own, with its process, or for `execve`), each futex word on the list (and the one `list_op_pending` names) that still has its thread ID gets `FUTEX_OWNER_DIED`, keeping `FUTEX_WAITERS`, by an atomic compare-and-swap, and one waiter is woken (`robust.zig`); at most 2048 entries. New threads and `fork` children start without one, as on Linux. |
| 274 | `get_robust_list(tid, head, len)` | What a thread of the caller's process registered. `ESRCH`. |
| 277 | `sync_file_range(fd, offset, nbytes, flags)` | What `dpkg` calls on every file it unpacks, before the `fsync` that makes it safe. `SYNC_FILE_RANGE_WRITE` with `SYNC_FILE_RANGE_WAIT_AFTER` writes what the file has in the page cache and waits for it (the whole file, not the range alone); `SYNC_FILE_RANGE_WRITE` alone starts nothing here (compared to Linux, which starts the write-back): the cache writes back by its own clock and thresholds ([persistence](persistence.md)), and the call promises nothing a program could see. Like Linux's it says nothing of the file's length or where its blocks are: only `fsync` does. `EINVAL` for other flags, a negative offset or length, a range past what an offset can be; `ESPIPE` for what is no file or directory; `EBADF`. |
| 280 | `utimensat(dirfd, path, times, flags)` | A file's access and modification times: now (null `times`), as given, `UTIME_NOW`, `UTIME_OMIT`; a null path, or an empty one with `AT_EMPTY_PATH`, is the descriptor (`futimens`: a file, or a directory, one removed since it was opened too). Files of `/tmp` and myfs keep their times (set by writing too; the change time follows; myfs's in nanoseconds), FAT32's in its units; those of the image report when the system started and cannot be changed (`EROFS`). On myfs, in `/tmp`, and on the state laid over the image (which copies the image's file, directory or link up first), a directory's times are set by path too, and with `AT_SYMLINK_NOFOLLOW` a link's own; elsewhere they are `EROFS`. A directory of `/tmp` has the time it was made at, and its modification time follows the names made, removed and renamed in it (until 2026-12-09 it had none: `rsync -a` and `touch -d` on a directory there failed). |
| 281 | `epoll_pwait(epfd, events, max, timeout, sigmask, size)` | `epoll_wait` with `sigmask` blocked meanwhile. |
| 282 | `signalfd(fd, mask, size)` | See `signalfd4`. |
| 283 | `timerfd_create(clockid, flags)` | A timer read as a descriptor (`timerfd.zig`), on `CLOCK_REALTIME`, `CLOCK_MONOTONIC`, `CLOCK_BOOTTIME` or an alarm clock (`EPERM` without `CAP_WAKE_ALARM`; the real-time and boot clocks here); `TFD_NONBLOCK`, `TFD_CLOEXEC`; `EINVAL` for others. A read gives the expirations since the last read or setting as 8 bytes and waits for one (`EAGAIN` with `TFD_NONBLOCK`; `EINVAL` for under 8 bytes); `poll`, `select` and `epoll` see it readable while there are some, each expiration an edge. A repeating timer counts what it missed when it is read, as Linux's. Due at its time, to the nanosecond, with no slack (as Linux's). A write is `EINVAL`. |
| 284 | `eventfd(initval)` | See `eventfd2`. |
| 285 | `fallocate(fd, mode, offset, len)` | Makes the file at least `offset + len` long (mode 0), or nothing (`FALLOC_FL_KEEP_SIZE`); files take memory (or, on myfs, blocks) as written: no room is reserved. `EOPNOTSUPP` for punching holes and other modes. Mode 0 past the caller's `RLIMIT_FSIZE` is `EFBIG` with `SIGXFSZ` sent, as Linux's filesystems answer it (`inode_newsize_ok`); `FALLOC_FL_KEEP_SIZE` grows nothing and is not held to it. |
| 286 | `timerfd_settime(fd, flags, new, old)` | Sets the timer to `new`: its first expiration after `it_value` (on the clock at it with `TFD_TIMER_ABSTIME`; one already past is due at once, with every interval since counted), then every `it_interval`; `it_value` 0 stops it. The count not yet read goes. The setting it had at `old`, if not null. `TFD_TIMER_CANCEL_ON_SET` is taken, and never cancels: the real-time clock is not set. `EINVAL` for other flags, a time that is not valid and a descriptor that is no timer; `EBADF`; `EFAULT` (for `old`, after the setting is made). |
| 287 | `timerfd_gettime(fd, curr)` | The time to the next expiration (0 when not set, or a one-shot timer that has expired) and the interval. |
| 289 | `signalfd4(fd, mask, size, flags)` | A descriptor for the signals of `mask` (`fd` -1), or a new mask for the signalfd `fd`. A read takes the reader's pending signals of the mask as `rt_sigtimedwait` does, a `signalfd_siginfo` record (128 bytes) for each, as many as fit (`EINVAL` for less than one); it waits unless `SFD_NONBLOCK`. A POSIX timer's signal has the timer's ID, overruns and value in `ssi_tid`, `ssi_overrun`, `ssi_int` and `ssi_ptr`, as Linux. Readable to `poll` and `epoll` while one is pending. `SFD_CLOEXEC`. |
| 290 | `eventfd2(initval, flags)` | A 64-bit counter: a write adds, a read takes all (one with `EFD_SEMAPHORE`) and waits while it is zero unless `EFD_NONBLOCK`. |
| 291 | `epoll_create1(flags)` | A new instance; `epoll_create(size)` (213) the same. |
| 292 | `dup3(old, new, flags)` | `dup2`, with `EINVAL` if `old` is `new`. |
| 293 | `pipe2(fds, flags)` | A pipe of 4096 bytes (Linux: 65536); a write of up to that is not mixed with another. `O_NONBLOCK`; `O_CLOEXEC` is accepted. |
| 294 | `inotify_init1(flags)` | An inotify instance: `read` gives whole `struct inotify_event` records (names padded with NULs to 16 bytes), waits for the first unless `IN_NONBLOCK` (`EAGAIN`), `EINVAL` if the first does not fit; `poll` and `epoll` see it readable; 16384 events queued at most, then one `IN_Q_OVERFLOW`. `IN_NONBLOCK`, `IN_CLOEXEC`. |
| 295 | `preadv(fd, iov, count, offset)` | `pread64` into each buffer in turn, from `offset`; the file offset stays. `ESPIPE` for what is not a file. |
| 296 | `pwritev(fd, iov, count, offset)` | The same for `pwrite64`. |
| 297 | `rt_tgsigqueueinfo(tgid, tid, sig, info)` | `rt_sigqueueinfo` to a thread of the caller's process. |
| 302 | `prlimit64(pid, resource, new, old)` | The calling process's limits: `RLIMIT_DATA` is its memory limit (in bytes, whole pages), `RLIMIT_NOFILE` its descriptors, `RLIMIT_NPROC` the processes alive below it (Linux counts per user); `RLIMIT_FSIZE` the largest a regular file may be made by a write or a truncation (`write`, `truncate`, `fallocate`); `RLIMIT_CPU` the process's CPU time in seconds: past the soft limit `SIGXCPU`, and the soft limit a second higher, each time, `SIGKILL` at the hard limit, as Linux (looked at in each timer tick); the others are kept and reported as set (`RLIMIT_STACK` 8 MiB, the rest unlimited), not enforced, but for `RLIMIT_STACK`'s quarter that `execve`'s arguments may take (below). `RLIMIT_MEMLOCK` (8 MiB), `RLIMIT_NICE` and `RLIMIT_RTPRIO` (0) start as Linux's and are asked by `mlock`, `setpriority` and `sched_setscheduler`. A limit may be set up to its ceiling, and the ceiling lowered, and raised only with `CAP_SYS_RESOURCE` (`EPERM`), as on Linux; `RLIMIT_NOFILE`'s never above 1024, the table's size, by anyone (`EPERM`, as Linux's `nr_open`). `EINVAL` for a resource above 15 or `cur` above `max`, `ESRCH` for another process. `getrlimit` (97) and `setrlimit` (160) are the same for the caller. |
| 306 | `syncfs(fd)` | `sync` (every filesystem, not only the descriptor's); `EBADF` for a bad descriptor. |
| 309 | `getcpu(cpu, node, cache)` | The CPU the caller runs on, node 0; either pointer may be null. Also in the vDSO. |
| 316 | `renameat2(olddirfd, old, newdirfd, new, flags)` | As `rename`; no flags (`EINVAL`). |
| 318 | `getrandom(buf, len, flags)` | Never blocks, so `GRND_NONBLOCK`, `GRND_RANDOM` and `GRND_INSECURE` change nothing; `EINVAL` for other flags. |
| 319 | `memfd_create(name, flags)` | A file in memory only (`memfd.zig`), open for reading and writing, of size 0: written, read, sized with `ftruncate`, mapped (shared or private); it goes when its last descriptor and mapping do. `MFD_CLOEXEC`, `MFD_ALLOW_SEALING` (without it the file comes sealed against seals), `MFD_NOEXEC_SEAL` and `MFD_EXEC` are accepted; `EINVAL` for `MFD_HUGETLB`, other flags, or a name over 249 bytes. `/proc/self/maps` shows its mappings as `/memfd:NAME (deleted)`. Shrinking a file leaves pages already mapped past the new end in their mappings (Linux takes them out). |
| 322 | `execveat(dirfd, path, argv, envp, flags)` | `execve` with `path` relative to `dirfd`; `flags` must be 0 (`EINVAL`: no `AT_EMPTY_PATH`, so no `fexecve`). |
| 324 | `membarrier(cmd, flags, cpu)` | `MEMBARRIER_CMD_QUERY`, `REGISTER_PRIVATE_EXPEDITED` and `PRIVATE_EXPEDITED`, which interrupts the CPUs that run the caller's address space. What a garbage collector uses to stop paying for barriers in every thread. |
| 325 | `mlock2(addr, length, flags)` | `mlock`, with `MLOCK_ONFAULT` (the pages are made when touched in any case); `EINVAL` for other flags. |
| 326 | `copy_file_range(fd_in, off_in, fd_out, off_out, len, flags)` | Copies between two files in the kernel, each from its offset or the one given. `flags` must be 0; `EINVAL` for pipes and overlapping ranges of one file. |
| 327 | `preadv2(fd, iov, count, offset, flags)` | `preadv`, or `readv` with offset -1; `flags` must be 0 (`EOPNOTSUPP`). |
| 328 | `pwritev2(fd, iov, count, offset, flags)` | The same for writing. |
| 332 | `statx(dirfd, path, flags, mask, buf)` | What `newfstatat` says, in `struct statx`, every basic field filled whatever `mask` asks (no birth time). The Zig standard library uses it. |
| 334 | `rseq(area, len, flags, sig)` | Registers the calling thread's 32-byte area (aligned to 32): the kernel writes the CPU's number into `cpu_id_start` and `cpu_id` whenever the thread is switched onto a CPU, and a thread switched out or given a signal inside the critical section named by `rseq_cs` goes on at the section's abort address (whose 4 bytes before must be `sig`), as on Linux; a bad area or section ends the process (`SIGSEGV`). `RSEQ_FLAG_UNREGISTER` takes it back (`EPERM` for another signature). Same registration twice `EBUSY`, another one `EINVAL`. Kept by a forked child, not by a thread or a child sharing the memory; cleared by `execve`. |
| 424 | `pidfd_send_signal(pidfd, sig, info, flags)` | `kill` of the process the pidfd refers to, and never of another: a process ID is never given twice, and the descriptor follows the process, not the number (`pidfd.zig`). Without `info` what `kill` sends (`SI_USER`); with it, that `siginfo`, under `rt_sigqueueinfo`'s rule (`EPERM` for an `si_code` of 0 or above, or `SI_TKILL`, unless the calling thread is the process's first; `EINVAL` if `si_signo` is not `sig`). Who may signal whom is `kill`'s rule (`EPERM`). A zombie takes it without error; `ESRCH` once the process was collected. `EINVAL` for any flag (Linux 6.1 has none) and a signal out of range, `EBADF` for a descriptor that is no pidfd (Linux also takes a `/proc/<pid>` directory's), `EFAULT`, `EAGAIN`. |
| 434 | `pidfd_open(pid, flags)` | A descriptor for the process `pid`: close-on-exec always, open for reading and writing (neither of which it can do: `EINVAL`), `PIDFD_NONBLOCK`. Readable to `poll` and `epoll` (`POLLIN`) once every thread of the process has ended, from then on; waited for with `waitid(P_PIDFD)`, signalled with `pidfd_send_signal`; `/proc/self/fd` shows `anon_inode:[pidfd]`. `EINVAL` for other flags, a `pid` of 0 or below, or a thread that is not a process's first; `ESRCH` for no such process or one collected already. As Linux 6.1: no `PIDFD_THREAD`, no `POLLHUP` once collected. |
| 435 | `clone3(args, size)` | `clone` with its arguments in a structure, under the same rules (threads, and processes with `exit_signal`). Fields past the first version of the structure must be zero. `CLONE_PIDFD` writes the pidfd's number at `pidfd` (`EINVAL` with `CLONE_PARENT_SETTID` at the same address). |
| 439 | `faccessat2(dirfd, path, mode, flags)` | As `access`; with `AT_EACCESS` asked by the effective user and group instead; `AT_SYMLINK_NOFOLLOW`, `AT_EMPTY_PATH` accepted, `EINVAL` for other flags. |
| 441 | `epoll_pwait2(epfd, events, max, timeout_ts, sigmask, size)` | `epoll_pwait` with the timeout as a `timespec`. |
| 452 | `fchmodat2(dirfd, path, mode, flags)` | `fchmodat` with flags, which is how the C library's `fchmodat` gets its own: `AT_SYMLINK_NOFOLLOW` (what is named is not followed if it is a link; a link itself is refused, `EOPNOTSUPP`, as on Linux) and `AT_EMPTY_PATH` (an empty path: the descriptor itself, as `fchmod`). `EINVAL` for other flags. |
| 1024 | `myos_view(paths, count)` | MyOS's own, above every Linux number. Narrows the caller's view of the filesystem (`view.zig`) to the `count` absolute paths at `paths` (at most 64) and what is under them; the directories on the way stay, to walk through and list (showing only what leads into the view). Every path the process gives is checked after `..`, at each symbolic link and at its end, so neither leads out; in a view with a root of its own (`chroot`, `pivot_root`, `myos_view_move`) the paths are given from that root; a directory it has open is a capability (paths beneath it open relative to it). A child inherits the view, `execve` keeps it; it can only narrow (`EPERM` for anything it does not see now). Narrowed without `CAP_SYS_ADMIN`, set-user-ID and set-group-ID programs run in it as their caller (as under `nosuid`), and in every view made from it. Each narrowing (this call or `myos_ids`) makes a view of its own: a Unix-domain socket's abstract name, which no path can hide, is reached (`connect`, `sendto`) from a process with a view only if it was bound in that same view or in one narrowed from it, never in a wider one, a sibling (even with the same paths), or with no view; for any other `ECONNREFUSED`, as for a name nobody has (Landlock's scope for abstract sockets). The names are still one space: `bind` to one bound out of reach is `EADDRINUSE`. `EINVAL` for none, more than 64, or a relative path; `EFAULT`, `ENOMEM`. |
| 1025 | `myos_rights(fd, mask)` | MyOS's own. Keeps only the rights of `mask` on descriptor `fd` (bit 0 read, 1 write, 2 seek, 3 map, 4 stat, 5 lookup, 6 ioctl, 7 attributes, 8 lock, 9 poll, 10 revoke: `myos_revoke`) and returns those it has, so a mask of all ones only asks. Rights are never widened; `dup`, `dup2`, `dup3`, `F_DUPFD`, `fork` and `execve` keep them. A call needing one the descriptor lacks fails cleanly: `EBADF` for reading and writing (as a descriptor not open for it), `EACCES` from `mmap`, `ENOTTY` from `ioctl`, `POLLNVAL` from `poll`, `EPERM` for the rest (`lseek`, `fstat`, `getdents64` and paths relative to it, `ftruncate`, `fchmod` and the like, `flock` and record locks, `epoll_ctl`). `EBADF` for a descriptor not open. |
| 1026 | `myos_net(rules, count)` | MyOS's own. Narrows what of the network the calling process may use to `count` rules of 16 bytes each (`NetRule`: actions, bit 0 connecting or sending to an address, bit 1 binding and listening, bit 2 setting the machine's addresses and routes through route netlink within the rule's addresses, whatever its ports; an IPv4 address and how many of its first bits count; a range of ports); with none, to nothing. Inherited by children, kept by `execve`, never widened. A call outside it (`bind`, `listen`, `connect`, `sendto` with an address) fails with `EACCES`; sockets the process has already stay as they are. `EPERM` for a rule that allows what it may not do now, `EINVAL` for more than 16 rules or one that is none, `EFAULT`, `ENOMEM`. |
| 1027 | `myos_ids(users, nusers, groups, ngroups)` | MyOS's own. Narrows the users and groups the caller's view lets it take to the `nusers` user IDs at `users` and the `ngroups` group IDs at `groups` (`u32` each, 1 to 16 of each; `viewids.zig`), keeping the view's paths. From then on no thread of it, no child and no program it runs can take another, with any privilege: `setuid`, `setreuid`, `setresuid`, their group forms and `setgroups` fail with `EPERM` for an ID not listed, even for an effective user 0 (which may still take the listed ones). Never widened: `EPERM` for an ID it may not take now; `EINVAL` for an empty list, more than 16, or lists that leave out an ID it holds now (real, effective or saved user or group, or a supplementary group: a launcher drops to the user first, then binds it). Without `CAP_SYS_ADMIN`, set-ID programs run in it as their caller, as `myos_view` says. A view of its own, as `myos_view` makes (for abstract socket names). `EFAULT`, `ENOMEM`. |
| 1028 | `myos_names(names, count)` | MyOS's own. Narrows the abstract Unix-domain names the calling process may bind to those that begin with one of the `count` prefixes at `names` (an array of `struct iovec`, at most 16, each at most 107 bytes: the bytes after the NUL an abstract name begins with; `view.zig`); with none, it may bind no abstract name. Its threads and the children it makes from then on may bind that much: `bind` of any other name is `EACCES`, said before the name is looked for, so what is bound outside its names is not told. Names it has bound stay. The list can be made shorter, never longer. A view of its own, narrowed from the one it had (as `myos_ids`). Without `CAP_SYS_ADMIN`, set-ID programs run in it as their caller, as `myos_view` says. `EPERM` for a prefix it may not bind all of now; `EINVAL`, `EFAULT`, `ENOMEM`. |
| 1029 | `myos_socket_net(fd, rules, count)` | MyOS's own. Narrows what may still be done with the socket `fd` (where it may connect, send and bind) to `count` rules of 16 bytes each (`NetRule`, as `myos_net`'s; at most 16; none: nothing, the socket can only go on as what it is). The socket carries that from then on, whoever holds it: a process it is handed to (`SCM_RIGHTS`, `fork`, `execve`) may do with it what the rules allow, also when its own grant allows less, and no more than that when its own allows more (`netgrant.zig`). Made from what may be done with the socket now: its own grant if it carries one, else the caller's. `EPERM` for a rule that allows more; `EINVAL`, `ENOTSOCK`, `EBADF`, `EFAULT`, `ENOMEM`. |
| 1030 | `myos_view_move(moves, count)` | MyOS's own. The caller's view shows directories at other places from now on: `count` pairs (`ViewMove`: two pointers, a path shown, absolute, and the directory it is, named as the caller names it now, links followed), one of them shown at `/`, at most 16. The pair at `/` is the view's root, as `chroot`'s: `..` at it stays there, links are read from it, and paths shown back (`getcwd`, `/proc/self/exe`, `AT_EXECFN`, a script's argument) are said from it. Every other pair is a mount: the directory is mounted at its shown place below that root (as `mount` with `MS_BIND`, in a mount table of the caller's own), which must be a directory there. What the process reaches stays what it reached of those directories: a launcher's way to compose a root (a tree as `/`, `/proc` and the program's directory beside it), never widening. The root alone is for anyone; the other pairs need `CAP_SYS_ADMIN`, as `mount` does. Its threads and the children it makes from then on have it; `execve` keeps it. A view of its own, narrowed from the one it had (as `myos_ids`). Made without `CAP_SYS_ADMIN`, set-ID programs run in it as their caller, as `myos_view` says (on Linux only a user namespace lets a user arrange what it sees, and a set-user-ID program gives nothing there). `EPERM` for a directory it does not see all of now, and for a pair not at `/` without `CAP_SYS_ADMIN`; `EINVAL` for none, more than 16, a shown path not absolute, or none at `/`; `ENOENT` and `ENOTDIR` for a shown place that is no directory below the root, `EBUSY` for one that is a mount point; `ENOSPC` when the table of mounts is full; `ENOTDIR`, `EFAULT`, `ENOMEM`, and the path errors. |
| 1031 | `myos_profiles(table, len)` | MyOS's own. Replaces, whole and at once, the table of profiles the kernel applies at `execve` with the `len` bytes at `table` (`profile_table.zig`: a header, then records of a program's profile by its path, a user's home, and a path of the system's tree for a person's default; the loader `profiles` makes it from the profile files, [decisions](decisions.md#how-a-profile-works)). The table is checked all through first: on any error the one loaded stays. A program started from then on gets what the new table says; a running one keeps what it got. Only with `CAP_MAC_ADMIN` (user 0's), and not from a process a profile holds (one whose view has a write limit). With `table` and `len` 0 anyone asks how many programs the loaded table has (`ENOENT` while none is loaded; profiles are off until one is). `EPERM`, `EINVAL` (not a table, under 8 bytes, over 1 MiB, a path twice), `EFAULT`, `ENOMEM`. |
| 1032 | `myos_revoke(fd)` | MyOS's own. Takes back the open file of descriptor `fd` from every descriptor on it, in this process and every other: those `dup`, `fork`, `execve` and `SCM_RIGHTS` made ([decisions](decisions.md#rights-are-taken-back-through-the-open-file)). From then on every call that goes through one of them to its object (`read`, `write`, `ioctl`, `mmap`, `lseek`, the socket calls, paths relative to it and the rest) fails with `ENODEV`, and a call waiting in one when it happens ends with `ENODEV` (what it moved already stays moved); `poll` and `select` say `POLLHUP \| POLLERR`, `epoll` `EPOLLHUP \| EPOLLERR`; `fstat`, `fcntl`'s flags, `dup`, passing it on and `close` still work. Mappings made through it before stay; a device handed to a process is stopped at once (below, A PCI device handed to a process); a DRM file is master no more. Never undone. Needs the descriptor's `revoke` right (`myos_rights` bit 10, `EPERM`), which every descriptor starts with: a giver keeps it and hands on a copy without. `ENODEV` if taken back already, `EBADF` for a descriptor not open or made with `O_PATH`. |
| 1033 | `myos_end_session(session)` | MyOS's own. Ends a session: `SIGKILL` to every process whose `sessionid` is `session` (above, `/proc`), but the caller, in one step under the process tree's lock, those that left their process group or session for one of their own too; from then until they are gone a `fork`, `vfork` or `clone` by one of them makes nothing (`EINTR`), so a process forking as fast as it can leaves no child behind. Returns how many processes of the session are not yet gone (0: none); `login` calls it until it says 0. Needs `CAP_KILL` (`EPERM`); `EINVAL` for 4294967295 (no session). |

MyOS's own calls are the `myos_*` ones above (1024 and up), which confine a
process; there are no others (the numbers `0x4D5900` and `0x4D5901`
are never used). The test kernel answers a few numbers above `0x4D5A00` of its own.

Every other number returns `ENOSYS`.

### Differences from Linux to know about

- **Threads** share their process's address space, descriptors and signal
  handlers, and each has its own registers, FS and GS base and signal
  mask. `getpid` is the same in all of them, `gettid` different.
- **Descriptors.** A process may have 1024, Linux's default; its table
  starts with 32 slots and doubles as higher ones are used. It starts
  with 0, 1 and 2 open on the
  console; they can be closed, duplicated and replaced like any other.
  `open`, `dup` and `pipe2` return the lowest free one. A child made by
  `fork` gets copies of them, on the same open files (and their offsets);
  `execve` closes those marked close-on-exec and keeps the others.
- **The terminal.** Descriptors 0, 1 and 2 start out on it. Keys come
  from the keyboard and the serial line. With line editing on (the
  default) a line is shown as it is typed and handed over on Enter;
  backspace, Ctrl+U and Ctrl+D work as on Linux. Ctrl+C throws the line
  away and sends `SIGINT` to the program the shell is running: it ends
  with exit status 130, unless it handles or ignores the signal.
  When the shell gets the terminal back, the settings are put back.
- **Symbolic links** are followed in every part of a path, at most 40
  of them (`ELOOP`); not in the last part for `lstat`, `readlink`,
  `unlink`, `rename` and `open` with `O_NOFOLLOW` (`ELOOP`); before a
  "." or a slash at the end they are (`lstat("link/.")` is the
  directory). A link's target is walked from the directory the link is
  in, and ".." after a link goes up from where it points, as on Linux.
  (Not in a view with a root of its own, `chroot`, `pivot_root` or
  `myos_view_move`: there paths are made plain before links are
  followed, and ".." after a link goes back to where the link is.)
  The image has the links of a merged `/usr`; `symlink` makes them in `/tmp` and on myfs.
- **Paths** are at most 4095 bytes, each name in them at most 255
  (`ENAMETOOLONG`). A relative path starts at the working directory, or
  at a directory descriptor for the `...at` calls. "." and ".." are
  walked as names are: each needs a directory before it (`ENOTDIR`
  after a file, `ENOENT` after a missing name, so `missing/../file` is
  `ENOENT`) that the caller may search (`EACCES`), ".." at the root
  stays there, and doubled slashes count as one; a slash at the end
  asks for a directory. What the kernel says back (`getcwd`,
  `/proc/self/cwd`, `/proc/self/fd/<n>`) has none of them.
- **Unix-domain addresses** (`bind`, `connect`, `sendto`): a path ends at
  its NUL, or where the address's length ends if it has none before, as
  Linux's `unix_mkname_bsd` reads it (D-Bus gives its paths so); a name
  that starts with a NUL is abstract, every byte of the length counted.
  `bind` to a path makes its name as `mknod` would (`EADDRINUSE` for a
  name there, `EROFS`, then `EACCES` where its directory may not be
  written and searched); `connect` and `sendto` to a path write what it
  names, asked before whether it is a socket at all (`EACCES`, unix(7)).
- **Filesystems** are mounted at paths (`vfs.mount`). The root is the
  image: the archive in memory the kernel was started with, or, when its
  command line names one, the EROFS image on the disk, with the state
  volume's directories at `/var`, `/home`, `/root` and over `/etc`
  ([architecture](architecture.md)). Neither can be changed: with the
  state laid over the image, what is written to a file of the image goes
  to a copy of it on the state, made when it is first changed. In the
  archive a path is a directory if a file is somewhere below it. `/tmp`
  is a filesystem in memory that can be written, holds at most half the
  machine's memory, and is empty again after a restart; a file there is
  at most 1 GiB. Files have owners and modes, kept, reported and
  enforced as on Linux ([decisions](decisions.md#permissions-are-checked-in-one-place-for-each-kind-of-call)). A FAT32 volume on a disk can be mounted with `mount`,
  read-write or read-only (for exchanging files: a USB stick, the EFI
  system partition) and taken away with `umount2`; so can an EROFS
  image, with its owners, permissions and symbolic links. A myfs volume (MyOS's own
  format) is mounted read-write: files, directories, links of both kinds,
  modes, owners and nanosecond times that stay across a restart, committed
  whole by `fsync`, `sync`, unmounting and every 5 seconds
  (`persistence.md`).
- **`/proc`, `/sys` and `/dev`.** A process finds a few things about
  itself and the machine as files, in Linux's format: `/proc/self/exe` (a
  link to its program), `/proc/self/maps` (its mappings; a C library finds
  the main thread's stack there), `/proc/self/stat` (its `tty_nr` the
  controlling pseudo-terminal's device number and `tpgid` its foreground
  group, 0 and -1 without one: the console is nobody's controlling
  terminal, as `/dev/console` never is on Linux; its user and system
  time and its children's in clock ticks, as `/proc/self/task/<tid>/stat`
  has the thread's), `/proc/meminfo`,
  `/proc/cpuinfo`, `/proc/self/mountinfo` and `/proc/mounts` (made from the mount table: each mount's type, device and the mount it is in), `/proc/self/cgroup`,
  `/sys/devices/system/cpu/online` (`possible`, `present`: "0-3"), and
  the caches in `/sys/devices/system/cpu/cpu0/cache/index*` (`level`,
  `size`, `type`, ...: what the .NET collector sizes itself by),
  one NUMA node in `/sys/devices/system/node` (`online`, `possible`,
  `has_cpu`, `has_memory`: "0"; `node0/cpulist` and `node0/cpumap`,
  every CPU), and each disk in `/sys/block` (`size` in blocks of 512
  bytes, `device/model`; listed, without partitions), and every PCI
  device in `/sys/devices/pci0000:00/<address>` (`vendor`, `device`,
  `class`, `revision`, `subsystem_vendor`, `subsystem_device`, `uevent`,
  the link `subsystem`, and `driver` where a driver program runs for
  it), linked from `/sys/bus/pci/devices` and
  `/sys/bus/pci/drivers/<program>`; `/proc/self` is a
  link to the caller's directory, and
  every process has a directory by its ID
  (`stat`, `cmdline`, `environ`, `comm`, `status`, `statm`, `mounts`,
  `maps`, and `task` with a directory for each thread: its `comm`,
  which the thread's own process may write to name it, as
  `pthread_setname_np` does, and its `stat`; the links `exe`, `cwd` and
  `root`, and `fd` with a link for each open descriptor), owned by the
  process's effective user and group (user 0's while it is not
  dumpable) with Linux's bits. Also, as
  Linux's audit has them, `loginuid` and `sessionid`: the user the
  process's login was for and its session, inherited at `fork`, unset
  (4294967295) until set. Writing a user's number to `loginuid` (0644)
  is for the process itself only (`EPERM` for another's), is free while
  it is unset and needs `CAP_AUDIT_CONTROL` once it is set (Linux's rule
  with `audit_loginuid_immutable` off), and gives the process a new
  session, a number counted up and never chosen; 4294967295 unsets it.
  `EINVAL` for a write at an offset or of no number, `E2BIG` for a page
  or more. Another process's `maps` and `environ` (0400) are read, and
  its links read and followed, only by who may trace it (ptrace(2)'s
  rule: the same real, effective and saved users and groups, and
  dumpable, or `CAP_SYS_PTRACE`); anyone else is refused (`EACCES`),
  as Linux's `proc_fd_access_allowed` and `mm_access`, while the names
  are listed all the same. Its `fd` (0500) is listed and searched by its
  owner. Its links lead to the text they give (the caller's own `fd`
  and `cwd` to the object itself). `/proc/mounts`
  as well; `/proc/uptime` (the seconds
  since boot; the idle time beside it is 0, not kept), `/proc/loadavg`
  (no average is kept: `0.00` three times, then `1/<processes>` and the
  newest process ID) and `/proc/version`, which `uptime`, `top` and
  `pstree` read; `/proc/cmdline` (the kernel's command line as the boot
  loader gave it, and a newline: the machine's, the same in every view);
  `/proc/sys/kernel/pid_max` (4194304, Linux's `PID_MAX_LIMIT`: the
  ceiling of the IDs `/proc` shows; read only) and
  `/proc/sys/kernel/tainted` (`0`); `/proc/interrupts` (one line, Linux's `LOC`: the timer
  interrupts each CPU has taken; the others are not counted);
  `/proc/sys/net/ipv4/ip_local_port_range` (below, Local ports). `/proc`, `/sys` and
  `/sys/fs/cgroup` are filesystems mounted at boot, listed in
  `/proc/mounts` as `proc`, `sysfs` and `cgroup2`, and can be mounted
  again anywhere (`mount -t proc`), as a tree entered with `chroot`
  needs. There are no control groups, but
  `/sys/fs/cgroup` is laid out as the root of a cgroup v2 hierarchy whose
  `memory.max` is the reader's memory limit and `memory.current` its use,
  for runtimes that size themselves by them.
  `/dev` is a filesystem of device nodes, as Linux's devtmpfs
  ([architecture](architecture.md#subsystems)): `null`, `zero`, `full`,
  `random`, `urandom`, `tty`, `console` and `ptmx` with Linux's numbers
  and modes, and each disk and partition the block layer found as a
  block device (`/dev/nvme0n1`, `/dev/nvme0n1p1`, ..., major 259), to be
  read and mounted. A node opens the device of its number, wherever it
  is and whatever its name. `/dev/ptmx` makes a pseudo-terminal and
  opens its master end; its slave is `/dev/pts/<n>` (major 136, listed
  while the master is open), and `/dev/tty` is the caller's controlling
  pseudo-terminal, or the console for a process that has none
  (`pty.zig`). `/dev/full` reads zeros and refuses writes (`ENOSPC`).
  `/dev/shm` is a filesystem in memory of its own (`tmpfs`, mode 1777,
  `nosuid`, `nodev`, at most half of memory as Linux's), mounted at boot
  in every boot and seen in every view as its other mounts: where
  `shm_open` makes, `mmap` shares and `shm_unlink` removes its files.
- **A PCI device handed to a process** (`/dev/bus/pci/<address>`,
  major 240, minor the bus, device and function, mode 0600;
  `pcidev.zig`, `drivers/pcidev_uapi.zig`). MyOS's own: there is a node
  only for a device no driver in the kernel took, that is no bridge or
  display, and that an IOMMU covers (`ENXIO` for any other number).
  Opening needs `CAP_SYS_RAWIO` (`EPERM`) and claims the device for the
  open file (`EBUSY` while one has it, and while programs' mappings of
  buffers in its BARs a DRM node's driver that ended gave them are
  taken back). `mmap` (shared only, never
  executable) at `barOffset(i)` maps BAR `i`, uncached (`EPERM` over
  the MSI-X table's pages; `mremap` of it is `EINVAL`, making it
  writable again with `mprotect` `EACCES`; a child of `fork` does not
  get it). `ioctl`: `INFO` (ids, where it is, BAR sizes and kinds, MSI
  or MSI-X), `DMA_ALLOC` (charged to the caller's `RLIMIT_MEMLOCK` with what it has
  locked, `ENOMEM` past it, no limit with `CAP_IPC_LOCK`, as Linux's VFIO;
  the first 8 MiB at low bus addresses, the rest from `DMA_HIGH_BASE`;
  zeroed, mapped in its
  IOMMU domain at a bus address the kernel gives, with a page left
  unmapped after each; `mmap` at the offset it says maps it),
  `IRQ_ENABLE` (MSI, or MSI-X entry 0, with bus mastering; with its
  argument `IRQ_MSIX`, MSI-X entry 0 where the device has MSI-X, and
  `IRQ_MSIX | n << 8` entry `n`, below `IRQ_ENTRIES` (2), each on a
  vector of its own; `EINVAL` for an entry beyond;
  `ENODEV` for a device with neither), `BUS_MASTER`, `CONFIG_READ` (1, 2 or 4 bytes
  below 256), `FAULTS` (the IOMMU's for this claim: how many, the last's
  address, reason and kind), `PORT` (a read or write of an I/O BAR),
  and for a network card the kernel made a card of its own for
  (`pcinet.zig`): `NET_ATTACH` (the card's address and link given; the
  memory shared with the kernel made, `mmap` at `NET_OFFSET`; `ENODEV`
  for a device with no such card, `EBUSY` when it has a driver),
  `NET_KICK` (the frames received put in taken in; `EINVAL` for
  counters that cannot be) and `NET_LINK` (1 up, 0 down); and for a
  device an input driver program was started for (`pcinput.zig`):
  `INPUT_ATTACH` (what one of its input devices is given,
  `driver.InputDescription`; the device's event device with that
  description and no driver taken, or a new one made, up to 8; a shared
  page made, `mmap` at the offset it says, `INPUT_OFFSET` and a page
  further for each attach of the claim after the first; `ENODEV` for a
  device with no input devices, `ENOSPC` past 8), `INPUT_KICK` (the
  events put in each of the claim's rings taken in; `EINVAL` for
  counters that cannot be) and `INPUT_READY` (the driver attached all
  it found: the boot waits for it); and for a device the kernel made a
  disk for (`pcblock.zig`): `BLOCK_ATTACH` (what the disk is,
  `BlockAttach`: a block size from 512 to 4096, a count, a largest
  transfer of a page at least, a model; `EINVAL` for one that cannot
  be, or one that is not the disk the first attach said; the shared
  memory made, `mmap` at `BLOCK_OFFSET`; `ENODEV` for a device with no
  disk, `EBUSY` when it has a driver), `BLOCK_KICK` (the ends put in
  taken in and their requests ended; `EINVAL` when one has a tag of no
  request the driver has, or a status that cannot be, or the counter
  cannot be) and `BLOCK_READY` (the driver serves requests); and for a
  display the kernel made for its device (`pcgpu.zig`): `GPU_ATTACH`
  (what the display is, `GpuAttach`: its outputs, up to 16, what it
  does and its capability sets, up to 8 of up to 4 KiB; `EINVAL` for
  one that cannot be, or one that is not the display the first attach
  said; the shared memory made, `mmap` at `GPU_OFFSET`; `ENODEV` for a
  device with no display, `EBUSY` when it has a driver), `GPU_KICK`
  (the ends put in taken in and their requests ended; `EINVAL` when one
  has a tag of no request the driver has, or a status that cannot be,
  or the counter cannot be) and `GPU_OUTPUTS` (what the outputs are,
  `driver.GpuOutputs`, each with its size and EDID; `EINVAL` for
  another number of outputs than the attach said); and for a driver that
  serves a node of its own (`pcnode.zig`): `NODE_ATTACH` (its name, one
  name in `/dev` of `a-z`, `0-9`, `_` and `-`, up to 31; `EINVAL` for
  one that is none, or not the name of the node the device has; the
  node made at the first, the shared memory made, `mmap` at
  `NODE_OFFSET`; `EBUSY` when the node has a driver) and `NODE_KICK`
  (the answers put in taken in and their callers woken; `EINVAL` when
  one has a tag of no request out, or the counter cannot be); for a
  driver that serves a DRM render node (`drm/served.zig`): `DRM_ATTACH`
  (its name as a node's, its description and date printable, its
  version, as `DRM_IOCTL_VERSION` gives them, and the bits of bus
  address the device's DMA reaches, 25 to 64, `EINVAL` otherwise; the
  node made at the first, the shared memory made as `NODE_ATTACH`'s,
  the node's minor and the size of its window of bus addresses out:
  from 16 MiB, 16 MiB below a 32-bit reach, else half of the machine's
  memory below 2^39; `EBUSY` when the node or the claim has a
  driver), `DRM_BUFFER_NEW` (a buffer of up to the window's size of the
  kernel's memory, all of it made, mapped in the device's domain at a
  bus address of the window and by the driver at its `mmap` offset,
  under the driver's id; `EINVAL` for a size or id that cannot be,
  `EEXIST` for an id it has, `ENOMEM` past 1024 buffers or the window),
  `DRM_BUFFER_BAR` (a buffer of whole pages of one of the device's
  memory BARs, under the driver's id; `EINVAL` for pages outside a
  memory BAR, of its MSI-X table, or an id that cannot be, `EEXIST`
  for an id it has, `ENOMEM` past 1024 buffers),
  `DRM_BUFFER_FREE` (the buffer's bus addresses unmapped, its memory
  left to whoever holds it; for one in a BAR, every program's mapping
  of it taken back before it returns; `ENOENT` for none) and `DRM_EVENT` (a DRM
  event of up to 32 bytes, of a type from `0x80000000` on, put in an
  open file's queue; `EINVAL` for one that is none, `ENOENT` for no
  such file of the driver's, `ENOMEM` when its queue is full),
  `DRM_FENCE_SIGNAL` (the driver's fence of that id, made when an
  answer named it, signalled, with its error if it gives one, and gone;
  `EINVAL` for an id of 0, padding or an error not 0 nor -1 to -4095,
  `ENOENT` for no such fence of the driver's);
  `ENOTTY` for any other. `read` of 8 bytes: how many interrupts came
  since the last read (of 16 or more, each entry's count apart), waiting while none has and, for a card's
  driver, no frame to send was put in an emptied ring (for a disk's or a display's, no request) (`EAGAIN` with
  `O_NONBLOCK`; `EINVAL` for less than 8 bytes or before `IRQ_ENABLE`);
  `poll` and `epoll` say readable while one waits; `write` is
  `EINVAL`. When the descriptor and every mapping of the registers are
  gone, the device is taken back: MSI, bus mastering and decoding off,
  its IOMMU domain and DMA memory freed, its configuration header as it
  was before the claim. Revoked (`myos_revoke`), the device is stopped
  at once; mapped registers then reach nothing (a page not yet touched
  faults), and it is taken back when the last of them is unmapped,
  closed or not.
- **A device node served by a driver process** (`/dev/<name>`, major
  241, minor the device's number among those that can be handed out,
  mode 0600; `pcnode.zig`, `drivers/pcidev_uapi.zig`). Made by its
  device's first driver (`NODE_ATTACH`, above), kept after it. `open`
  is told to the driver, which may refuse it with an error of its own;
  it waits up to 5 s for a driver (`ENODEV` after; `ENXIO` for a minor
  no driver made a node of). `ioctl`, any request, is forwarded as
  Linux's CUSE does: the argument as `_IOC_SIZE` and `_IOC_DIR` say,
  read from the caller (`_IOC_WRITE`) and given back (`_IOC_READ`), and
  any ranges of the caller's memory the driver asks to read or write,
  up to 16 and 64 KiB with the argument (`EFAULT` for one that is no
  memory); what it returns is the driver's (`EIO` for a result no `int`
  holds or an error number that is none, or an answer that cannot be).
  A call ends with `ENODEV` when the driver ends while it waits, and so
  does every call of a file opened under a driver that has ended; a
  driver that holds a call more than 10 s is killed. The last `close`
  is told to the driver. `read` and `write` are `EINVAL`; `poll` says
  nothing ever.
- **A DRM render node served by a driver process**
  (`/dev/dri/renderD<n>`, 226:`n`, `n` 129 and the device's number
  among those that can be handed out, mode 0600; `drm/served.zig`).
  Made by its device's first driver (`DRM_ATTACH`, above), kept after
  it; in `/sys` its PCI device (`/sys/devices/pci0000:00/<address>`,
  with `vendor`, `device`, `subsystem_vendor`, `subsystem_device`,
  `class`, `revision`, `uevent` and `subsystem`) and the node in its
  `drm`, linked from `/sys/class/drm`, `/sys/dev/char` and
  `/sys/bus/pci/devices`. `open` as a node's a driver serves (above).
  DRM's own requests are the kernel's, as a render node has them:
  `VERSION` (the driver's names and version), `GET_CAP`
  (`TIMESTAMP_MONOTONIC` 1, `PRIME` import and export, `SYNCOBJ` and
  `SYNCOBJ_TIMELINE` 1; `EINVAL` for any other), `GEM_CLOSE`,
  `PRIME_HANDLE_TO_FD` and `PRIME_FD_TO_HANDLE` on the kernel's GEM
  handles, the sync objects' requests (as below, DRM's sync objects);
  the rest as a render node refuses them. The driver's range (`DRM_COMMAND_BASE` to
  `DRM_COMMAND_END`) is forwarded as a node's `ioctl`, and the
  driver's answers may name the caller's handles (up to 8 a round),
  points of its sync objects to wait for (up to 8 a round, waited for
  before the request is asked again with each one's status) and to put
  the driver's fences in (up to 8, `ENOENT` for a handle it has not),
  and give it buffers (up to 4 a call), whose handle and `mmap` offset
  the kernel writes into the argument. A buffer given the first time is
  charged to the caller, as a dumb buffer is to its maker: past half of
  the machine's memory or the profile's `limit gpu` the call is
  `ENOMEM`, and the driver told the buffer is gone. An answer
  one of whose buffers cannot be given gives none: the handles its
  earlier gives made are taken back. `mmap` of a buffer by that offset,
  shared, as a dumb buffer's; its memory stays the mapping's and its
  `dma-buf`s' after the last handle and after the driver. A buffer in
  the device's BAR maps its pages, write-combining; when the driver
  frees it or ends, every mapping of it is taken back, a touch after is
  `SIGBUS` and a new `mmap` `ENODEV`. `PRIME_HANDLE_TO_FD` of it gives
  a `dma-buf` that is a file of its own: `lseek` to its end gives its
  size, `read` nothing, `mmap` (shared and inside it, else `EINVAL`)
  its pages, taken back with its other mappings; `PRIME_FD_TO_HANDLE`
  of it is the same buffer on its own node and `EINVAL` on any other
  device. Its GEM objects, `dma-buf`s and mappings hold it: the driver
  is told it is gone when the last of them goes. `read` and
  `poll`: the driver's events, as DRM's. Every request of a file
  opened under a driver that has ended is `ENODEV`.
- **The display, through DRM** (`/dev/dri/card0`, 226:0, mode 0600;
  `drm/drm.zig`). The firmware's framebuffer as Linux's `simpledrm`
  presents it, a driver with atomic commits: one CRTC, one encoder,
  one connector (always connected, with one mode, the screen's) and
  one primary plane (XRGB8888, linear). The calls libdrm's `modetest`
  and a compositor's DRM backend make, with Linux 6.1's structures,
  numbers and errors: `VERSION`, `GET_UNIQUE`, `GET_CAP`,
  `SET_CLIENT_CAP` (`UNIVERSAL_PLANES`, `STEREO_3D`, `ASPECT_RATIO`;
  `ATOMIC`, which brings the first and the last with it, and
  `WRITEBACK_CONNECTORS` after it), `SET_VERSION`, `GET_MAGIC` and
  `AUTH_MAGIC`, `SET_MASTER` and `DROP_MASTER`, `GETRESOURCES`,
  `GETCONNECTOR`, `GETENCODER`, `GETCRTC` and `SETCRTC`,
  `GETPLANERESOURCES`, `GETPLANE` and `SETPLANE`, `GETPROPERTY`,
  `GETPROPBLOB`, `CREATEPROPBLOB` and `DESTROYPROPBLOB`,
  `OBJ_GETPROPERTIES`, `SETPROPERTY` and
  `OBJ_SETPROPERTY` (a commit of the one property), `GETGAMMA` and `SETGAMMA`
  (no gamma table: `gamma_size` 0, `SETGAMMA` `ENOSYS`), `CURSOR` and
  `CURSOR2` (no cursor plane:
  `ENXIO`), dumb buffers (`CREATE_DUMB`, `MAP_DUMB`, `DESTROY_DUMB`,
  `GEM_CLOSE`), framebuffers (`ADDFB`, `ADDFB2`, `GETFB`, `GETFB2`, `RMFB`,
  `DIRTYFB`) and `PAGE_FLIP`, whose event is read from the
  descriptor (`read`, `poll`, `epoll`: Linux's `struct
  drm_event_vblank`, whole events only, at once, as simpledrm sends it
  having no vertical blank). A dumb buffer is ordinary memory, mapped
  shared by its offset (`mmap`, `EINVAL` for a private mapping or an
  offset no buffer has, `EACCES` for a buffer the file has no handle
  on); the mapping keeps it after its handle is gone. What is shown is
  copied from the framebuffer's buffer into the screen when it is set,
  flipped to or said to have changed (`DIRTYFB`), so no program maps
  the screen itself. The first file opened is master; only the master
  sets modes and flips (`EACCES`), and `SET_MASTER` is for a file that
  was master in the caller's own process or a caller with
  `CAP_SYS_ADMIN` (`EACCES`), while no other file is (`EBUSY`).
  `DROP_MASTER` is for the master (`EINVAL` otherwise) by the same
  rule; the file stays open and its other calls go on, as Linux's. A
  file taken back (`myos_revoke`) is master no more, as at its close.
  While a master shows a framebuffer the console draws nothing on the
  screen (it keeps its text, and draws it all again when no master
  shows anything: master dropped or closed, the framebuffer removed);
  a panic is drawn over the picture. PRIME, as Linux's GEM
  helpers have it (`GET_CAP` says import and export):
  `PRIME_HANDLE_TO_FD` gives a dumb buffer out as a `dma-buf`
  descriptor (`DRM_CLOEXEC` and `DRM_RDWR` the only flags, `EINVAL`
  otherwise; `ENOENT` for a handle the file does not have; without
  `DRM_RDWR` it maps for reading only, `EACCES`), always the same
  memory, mapped shared as the buffer is, its size its `lseek` end;
  `PRIME_FD_TO_HANDLE` takes such a descriptor back as a handle in any
  file of the card: the handle the file has for that buffer already,
  or a new one (`EBADF` for a descriptor not open, `EINVAL` for one
  that is not a `dma-buf`), in this process or another the descriptor
  was passed to. The buffer's memory is held by each handle,
  descriptor and mapping of it and goes with the last of them. GEM's
  `FLINK` and `OPEN`, names any file of the card could open a buffer
  by, are not there (`EINVAL`), as render nodes refuse them on Linux:
  a buffer goes from one file to another as a descriptor only. A
  `dma-buf`'s own `DMA_BUF_IOCTL_SYNC`
  takes `DMA_BUF_SYNC_READ`, `_WRITE` and `_END` and has nothing to
  wait for (`EINVAL` for other bits or neither direction; `ENOTTY` for
  other requests). `WAIT_VBLANK` is not there (`EOPNOTSUPP`, as a
  Linux driver without it). `GET_UNIQUE` gives the device's name,
  `simple-framebuffer.0`, only after the master (Linux's `drm_master`,
  which a file shares with the files opened while it is master) has
  asked `SET_VERSION` for interface 1.1 or later, and an empty one
  before, as Linux: libdrm's `drmOpenByName` (`modetest -M simpledrm`)
  takes a device whose name is set as one that is not free. In `/sys`
  the card is laid out as Linux lays out simpledrm's on a PC, which is
  what libdrm's `drmGetDevices2` and udev go by: the platform device
  `/sys/devices/platform/simple-framebuffer.0` (`uevent` with its
  driver and `MODALIAS=platform:simple-framebuffer`, `modalias`,
  `subsystem` -> `bus/platform`, `driver` ->
  `bus/platform/drivers/simple-framebuffer`), in it `drm/card0`
  (`dev`, `uevent`, `device`, `subsystem` -> `class/drm`) and in that
  the connector's `card0-Unknown-1`, named by its type and number as
  Linux names it (`status`, `enabled`, `dpms`, `modes`, `uevent`,
  `device`, `subsystem`); links to them in `/sys/class/drm` (beside
  `version`), `/sys/dev/char/226:0` and `/sys/bus/platform`
  (`devices`, `drivers/simple-framebuffer`). Unlike Linux's simpledrm,
  whose framebuffer console is a DRM client that has set the mode by
  the time a program asks, no mode is set until a program sets one:
  the console is the kernel's own, so `modetest` lists the CRTC with
  no framebuffer and no mode, and the encoder and the plane on no
  CRTC, until then.
  Mode setting is atomic underneath: the plane, the CRTC and the
  connector have one state, `DRM_IOCTL_MODE_ATOMIC` changes it by a
  commit that is checked whole and applied whole or not at all, and
  the legacy calls above are commits too, so both see the same. A
  file that asked for `DRM_CLIENT_CAP_ATOMIC` is listed the atomic
  properties, under Linux 6.1's numbers: the plane's `FB_ID`,
  `CRTC_ID`, `SRC_X/Y/W/H` (16.16), `CRTC_X/Y/W/H`, `IN_FENCE_FD`
  (-1 alone) and `FB_DAMAGE_CLIPS` beside its `type` and
  `IN_FORMATS`; the CRTC's `ACTIVE`, `MODE_ID` (a blob of one
  `struct drm_mode_modeinfo`) and `VRR_ENABLED`; the connector's
  `CRTC_ID` beside `EDID`, `DPMS` (not an atomic commit's to set),
  `link-status`, `non-desktop` and `TILE`. The flags are
  `TEST_ONLY` (checked, nothing changed), `ALLOW_MODESET` (without
  it a commit that enables, disables, activates or sets another mode
  is `EINVAL`), `NONBLOCK` and `PAGE_FLIP_EVENT` (the event is there
  to read when the call returns, so no commit is ever pending and
  none gets `EBUSY`). The errors are Linux's in Linux's order:
  `EACCES` for a file that is not master; `EINVAL` for one that has
  not asked, an unknown flag, an event of a test or of no CRTC;
  `ENOENT` for an object or a property that is not there; `EINVAL`
  for a value the property cannot have, a blob that is no mode, a
  plane with a framebuffer and no CRTC or the other way, a mode that
  is not the screen's, a CRTC enabled without the connector or
  without its plane, a plane that covers a part of the screen;
  `ERANGE` for a plane that is scaled or whose place overflows;
  `ENOSPC` for a source not within the framebuffer; `ENOMEM` for an
  event there is no room for. The plane may show any screen-sized
  part of a larger framebuffer. A blob is its maker's to destroy
  (`EPERM`), lives while a mode that came from it is set, and goes
  with its file.
  On a virtio-gpu with a 3D side, the card answers Linux's `virtgpu`
  ioctls (`virtgpu_drm.h`, any file, no master): `GETPARAM`
  (`3D_FEATURES` 1, `CAPSET_QUERY_FIX` 1, `CONTEXT_INIT` as the device
  has it, `SUPPORTED_CAPSET_IDs` the device's sets, `RESOURCE_BLOB` and
  `HOST_VISIBLE` as the device has blobs and a host-visible region,
  `CROSS_DEVICE` 0; `EINVAL` for another),
  `GET_CAPS` (as much of the set as `size` asks; `EINVAL` for a size
  of 0, a set not there or a version past its newest),
  `CONTEXT_INIT` (`CAPSET_ID`, `NUM_RINGS` up to 64,
  `POLL_RINGS_MASK` within them, `DEBUG_NAME`; `EINVAL` for none, one
  unknown, a set given twice or not there; `EEXIST` once the file has
  a context), `RESOURCE_CREATE` (a 3D resource, its memory `size`
  bytes, a page for 0, mapped through `MAP`'s offset; `EINVAL` for one
  the host refuses), `RESOURCE_INFO`, `MAP`, `TRANSFER_TO_HOST` and
  `TRANSFER_FROM_HOST`, `EXECBUFFER` (the stream sent to the file's
  context with a fence of its own and not waited for: the host runs a
  context's commands in order; each buffer it names holds that fence;
  `FENCE_FD_OUT` gives the fence out as a sync file in `fence_fd`,
  which holds it even if it was signalled before the call returned,
  `FENCE_FD_IN` waits for the sync file's fences first, but those of
  the timeline the stream goes on, which the host keeps in order;
  `ENOENT` for a buffer handle the file has not, `EINVAL` for an
  unknown flag, a ring not there, a `fence_fd` that is no sync file,
  or a stream past what the device's queue takes at once, about 500
  KiB; sync objects in, `in_syncobjs`, each point's fence waited for
  first but one of the stream's own timeline, and reset after with
  `VIRTGPU_EXECBUF_SYNCOBJ_RESET`, `ENOENT` for a handle the file has
  not, `EINVAL` for a flag unknown or no fence at the point; sync
  objects out, `out_syncobjs`, the stream's fence put in each at its
  point or in place of its fence, `EINVAL` for a flag or a handle the
  file has not; entries of `syncobj_stride` bytes; `EINTR` for a signal
  while it waits) and `WAIT` (for the fence of the last stream that
  named the buffer, up to 15 seconds, `EBUSY` then or at once with
  `VIRTGPU_WAIT_NOWAIT`) and `RESOURCE_CREATE_BLOB` (a blob of the
  guest's memory, `BLOB_MEM_GUEST`, its pages all made and given to the
  host, mapped as a dumb buffer's; or of the host's, `HOST3D`, the
  object the file's context made under `blob_id` by the commands in
  `cmd`, sent first; or both, `HOST3D_GUEST`. A `MAPPABLE` blob of the
  host's alone is shown in a place of the device's host-visible region
  of its own, and `mmap` of `MAP`'s offset maps that place, as device
  memory of the type the host asks for (cached, write-combining or
  uncached), never executable, not kept by `fork`'s child; the place
  is unmapped and given back once the last handle and the last mapping
  are gone. `EINVAL` without the device's blobs, for an unknown kind
  or flag, `CROSS_DEVICE`, a size of 0, a `blob_id` or commands for a
  blob of the guest's alone, commands not in whole words, or a
  mappable blob of the host's without a host-visible region; `ENOSPC`
  when the region has no room; `mmap` of a blob of the host's that is
  not mappable is `EINVAL`). Each file has a context of its own on the
  host, which can name only the buffers the file has handles on; a
  buffer of another file is not mapped (`EACCES`). The device's driver is a
  process: when it ends and the next starts, what the host's renderer
  held is lost, and a file whose context was made before gets
  `ECANCELED` from every `virtgpu` call that needs it until it is
  closed (Linux has no such case: its driver is in the kernel). A
  context whose stream goes 10 s unanswered is reset alone: the fences
  of its streams are signalled with `ETIME` (as `SYNC_IOC_FILE_INFO`
  shows), and its file gets `ECANCELED` the same way. Every buffer
  (`CREATE_DUMB`, `RESOURCE_CREATE`, `RESOURCE_CREATE_BLOB`) is charged
  to the process that made it until it goes: past half of the
  machine's memory, or the profile's `limit gpu`, or for mapped blobs
  of the host's past half of the host-visible region, the call is
  `ENOMEM` ([decisions](decisions.md#the-gpus-memory-charged-to-its-maker-and-a-hung-context-reset-alone)).
  Without a 3D side `GETPARAM` says
  so and the rest is `ENOSYS`; on the firmware's screen they are
  `EINVAL`.
  The card's render node (`/dev/dri/renderD128`, 226:128, mode 0600,
  root's, as Linux's devtmpfs makes it), there where the virtio-gpu has
  a 3D side: a file of it is never master and needs no
  authentication, and makes the render calls alone (Linux's
  `DRM_RENDER_ALLOW`: `VERSION`, `GET_CAP`, `GEM_CLOSE`, PRIME, the sync
  objects' and the `virtgpu` calls); every other DRM call is `EACCES`. In `/sys` it is
  `renderD128` beside `card0` in the virtio device's `drm`, with
  `/sys/class/drm/renderD128` and `/sys/dev/char/226:128` leading to it.
  A sync file (`sync_file.zig`, Linux's `sync_file.h`): readable
  (`POLLIN`) once every fence of it is signalled; `SYNC_IOC_MERGE` (a
  new sync file, closed by `execve`, of its fences and those of
  `fd2`, signalled ones left out, named as asked; `EINVAL` for flags,
  `ENOENT` for an `fd2` that is no sync file) and `SYNC_IOC_FILE_INFO`
  (its name, state, number of fences and, given room for all, each
  one's driver, timeline, state and time signalled; `EINVAL` for flags
  or too little room); `read` is `EINVAL`, `write` `EBADF`, other
  requests `ENOTTY`.
  DRM's sync objects (`drm/syncobj.zig`, Linux's `drm_syncobj.c`), on a
  virtio-gpu's card and render node and on a node a driver process
  serves (`DRM_CAP_SYNCOBJ` and `DRM_CAP_SYNCOBJ_TIMELINE` 1; on the
  firmware's framebuffer 0 and every call `EOPNOTSUPP`), any file's,
  no authentication: `SYNCOBJ_CREATE` (`CREATE_SIGNALED`; `EINVAL` for
  another flag), `SYNCOBJ_DESTROY` (`EINVAL` for a handle it has not or
  padding), `SYNCOBJ_HANDLE_TO_FD` (the object as a descriptor, or with
  `EXPORT_SYNC_FILE` its fence, at `point` with `TIMELINE`, as a sync
  file; both closed by `execve`; `EINVAL` for a point without a sync
  file, a flag unknown, padding or no fence at the point, `ENOENT` for
  no such handle), `SYNCOBJ_FD_TO_HANDLE` (a sync object's descriptor
  as a new handle on it, or with `IMPORT_SYNC_FILE` a sync file's
  fences put in the object, at `point` with `TIMELINE`; `EINVAL` for a
  descriptor of anything else), `SYNCOBJ_WAIT` and
  `SYNCOBJ_TIMELINE_WAIT` (for all with `WAIT_ALL` or any, the first
  signalled in `first_signaled`, until the absolute `timeout_nsec` of
  `CLOCK_MONOTONIC`, a look for one past; `WAIT_FOR_SUBMIT` waits for
  a fence to be put in, `WAIT_AVAILABLE` of the timeline wait only for
  it to be there, `WAIT_DEADLINE` taken; `EINVAL` for a flag unknown, a
  handle with no fence without `WAIT_FOR_SUBMIT`, `ENOENT` for a handle
  it has not, `ETIME` when the time comes, `EINTR` for a signal; none
  named is 0), `SYNCOBJ_RESET`, `SYNCOBJ_SIGNAL` and
  `SYNCOBJ_TIMELINE_SIGNAL` (each object's fence taken out, replaced by
  one signalled, or a point added signalled), `SYNCOBJ_QUERY` (each
  timeline's last point signalled, or with `QUERY_LAST_SUBMITTED` the
  last added; 0 for a binary object), `SYNCOBJ_TRANSFER` (a point's
  fence put at a point of another, or in place of its fence for point
  0) and `SYNCOBJ_EVENTFD` (the eventfd written 1 once the point is
  signalled, or there with `WAIT_AVAILABLE`; `EBADF` or `EINVAL` for a
  descriptor that is none or no eventfd); `EINVAL` for none named or
  more than 1 << 20 handles, padding or a flag unknown, `EFAULT` for
  memory that is not there. A sync object's descriptor: `read`
  `EINVAL`, `write` `EBADF` (it is opened read-only, as Linux's), `poll`
  readable and writable, other requests `ENOTTY`.
- **Route netlink** (`socket(AF_NETLINK, SOCK_RAW or SOCK_DGRAM,
  NETLINK_ROUTE)`, `netlink.zig`, `net/rtnetlink.zig`) tells what
  `getifaddrs`, `if_nameindex`, Go's `net.Interfaces`, .NET's
  `NetworkInterface` and `ip` ask: dumps of the links (`RTM_GETLINK`:
  `lo`, number 1, and the card, `eth0`, number 2), the IPv4 addresses
  (`RTM_GETADDR`: 127.0.0.1/8, the card's and those of the interfaces
  beside it; none for IPv6) and the routes (`RTM_GETROUTE`: the
  default ones, the card's first and the others' with their metric in
  `RTA_PRIORITY`; the subnets'; the local ones), one link by number or
  name and the route to one address (the longest prefix that holds it,
  else the default route of the lowest metric). Its
  messages are Linux's to the byte; a dump comes in datagrams of at most
  3776 bytes, `NLMSG_DONE` at its end; answers are made when the request
  is sent and wait in the socket's queue (32 KiB); those that do not fit
  wait their turn and go into it as receives make room, so a dump of any
  size is read whole (Linux goes on with a dump at each receive). One
  request's rest waits at a time: while it does, another request's
  answers that do not fit are lost and the next receive says `ENOBUFS`. `RTM_NEWADDR`,
  `RTM_DELADDR`, `RTM_NEWROUTE` and `RTM_DELROUTE` set and take away an
  interface's one address (the card's, or one beside it: `ENODEV` for
  none) and its default route (through a gateway on its subnet, with a
  metric, `RTA_PRIORITY`, on an interface beside the card; chosen by
  `RTA_OIF` or by the subnet that holds the gateway), with Linux's
  errors (`EEXIST`, `EADDRNOTAVAIL`, `ESRCH`, `ENETUNREACH`, `ENOENT`
  without `NLM_F_CREATE`); what the stack cannot hold is `EOPNOTSUPP`
  (another route, IPv6, the loopback interface's address, changing a
  link) or `EBUSY` (a second address on an interface without
  `NLM_F_REPLACE`). Only
  with `CAP_NET_ADMIN`, on a socket a process with it opened
  (`EPERM`, as Linux), and within what the process's
  network grant allows (`myos_net`'s `CONFIGURE` rules; `EACCES`).
  Reading needs nothing. A socket's port is the process's ID at its
  first `send` or `bind` (another one's from -4096 down); only the kernel
  answers (`EPERM` to send to another port or a group without the right,
  `ECONNREFUSED` with it). A socket that joins a group (`bind`'s
  `nl_groups`, `NETLINK_ADD_MEMBERSHIP`: `RTMGRP_LINK`,
  `RTMGRP_IPV4_IFADDR`, `RTMGRP_IPV4_ROUTE`) is told of each change in it
  (`RTM_NEWLINK`, `RTM_NEWADDR`, `RTM_DELADDR`, `RTM_NEWROUTE`,
  `RTM_DELROUTE`), made by a program, by DHCP or by the card's link; one
  with no room misses them and its next receive says `ENOBUFS`. `SO_RCVTIMEO`, `MSG_PEEK`, `MSG_TRUNC`, `MSG_DONTWAIT`,
  `poll` and `epoll` as for any datagram socket; `NETLINK_CAP_ACK`,
  `NETLINK_GET_STRICT_CHK` (a dump's filters looked at), `NETLINK_EXT_ACK`
  and `NETLINK_NO_ENOBUFS` are taken; `listen`, `accept` and `shutdown`
  are `EOPNOTSUPP`. `SO_PASSCRED` gives each message's sender in
  `SCM_CREDENTIALS` (the kernel's: process 0, user 0).
  The interfaces beside the card (`net/links.zig`: a Wi-Fi
  station's) come after it, with no address until one is set or the
  kernel's DHCP gives one once their link is up (then its default route
  says `RTPROT_DHCP`, metric 600, and the address's `IFA_CACHEINFO`
  what is left of the lease; one set by hand takes the interface from
  DHCP until it is taken away): `ARPHRD_ETHER`,
  `IFF_UP` once brought up, `IFF_RUNNING` and `IFF_LOWER_UP` while
  their link is there; a change of either is an `RTM_NEWLINK` to
  `RTMGRP_LINK`. `RTM_NEWLINK` and `RTM_SETLINK` with only `IFF_UP` in
  `ifi_change` (`ip link set ... up`) bring one up or down (down, a
  lease the kernel holds for it given back first; the
  loopback interface and the card only as they are); any other change
  of a link is `EOPNOTSUPP`.
- **Packet sockets** (`socket(AF_PACKET, SOCK_RAW or SOCK_DGRAM,
  htons(protocol))`, `packet_socket.zig`, `net/links.zig`): Ethernet
  frames on the interfaces beside the stack's (a Wi-Fi station's).
  `bind` with a `struct sockaddr_ll` chooses the protocol (an
  EtherType; `ETH_P_ALL`, all; 0 keeps the socket's) and the interface
  (0: all; `ENODEV` for none; the loopback interface and the card are
  `EOPNOTSUPP`: they are not interfaces of packet sockets here). A socket
  gets a copy of each frame an interface takes in of its protocol (one
  of protocol 0 gets none), `SOCK_RAW` whole, `SOCK_DGRAM` without its
  Ethernet header; `recvfrom` and `recvmsg` say where from
  (`sll_protocol`, `sll_ifindex`, `ARPHRD_ETHER`, `sll_pkttype`
  `PACKET_HOST`, `_BROADCAST`, `_MULTICAST` or `_OTHERHOST`, the
  sender's address; 18 bytes). It sends one frame per call: `SOCK_RAW`
  the whole frame (at least its 14-byte header, `EINVAL`; at most the
  MTU's worth after it, `EMSGSIZE`), `SOCK_DGRAM` the payload, the
  header made from `sll_addr` and `sll_protocol`; through the interface
  the address names or the one bound to (`ENXIO` for none, `ENETDOWN`
  while it is down). Frames sent are not given back to the sockets that
  listen (Linux gives `ETH_P_ALL` sockets a copy, `PACKET_OUTGOING`).
  The queue holds 32 KiB; a frame that does not fit is dropped.
  `MSG_PEEK`, `MSG_TRUNC`, `MSG_DONTWAIT`, `SO_RCVTIMEO`, `poll` and
  `epoll` as for any datagram socket; `getsockname` (the protocol, the
  interface and its address), `SO_TYPE`, `SO_DOMAIN`, `SO_PROTOCOL`;
  `connect`, `listen`, `accept` and `shutdown` are `EOPNOTSUPP`.
  Ring buffers (`PACKET_RX_RING`, `PACKET_MMAP`), `PACKET_ADD_MEMBERSHIP`
  and socket filters are not here.
- **Device events** (`socket(AF_NETLINK, SOCK_RAW or SOCK_DGRAM,

  NETLINK_KOBJECT_UEVENT)`, `netlink.zig`, `uevent.zig`): what udev and
  libudev use. Group 1 has the kernel's events, in Linux's form
  (`ACTION@DEVPATH`, then `ACTION`, `DEVPATH`, `SUBSYSTEM`, the
  device's `uevent` lines, `SEQNUM` last, each ended by a NUL): `add`
  for each input device and its event device as it is registered, and
  whatever a write to a device's `uevent` file asks for. Programs send
  to one another: to a group (the lowest of `nl_groups`; udevd's group
  2) and to a port (udevd to its workers), each listener but the sender
  getting a copy, the address saying the sender's port and the group
  (0: to the port), `SCM_CREDENTIALS` the sender's process and real
  user and group with `SO_PASSCRED`. Anyone may listen; sending to a
  group or a port needs `CAP_NET_ADMIN` (`EPERM`), as on Linux. A send
  to the kernel's port is `ECONNREFUSED`, also after the group named
  with it got the message (the kernel takes none, which udev expects);
  so is one to a port nobody has. A message that names a device
  (`DEVPATH=`) goes only to a socket whose opener's view shows that
  device's directory under `/sys` ([decisions](decisions.md#device-events-and-udev)).
  `SO_ATTACH_FILTER` takes a classic BPF program (`struct sock_fprog`,
  `bpf.zig`), checked as Linux checks it (1 to 4096 instructions,
  jumps forward only and inside it, no division by a constant 0, the
  scratch memory written before it is read on every path, a return at
  the end; `EINVAL`), which chooses what the socket gets (its answer:
  how many of the message's bytes); `SO_DETACH_FILTER` (`ENOENT` with
  none), `SO_LOCK_FILTER` (then neither, `EPERM`). Only netlink sockets
  take a filter here. `SO_RCVBUFFORCE` and `SO_SNDBUFFORCE` are taken
  with `CAP_NET_ADMIN` (`EPERM`) and change nothing: the queue holds 32
  KiB. A message to a port that finds its queue full is lost and that
  socket's next receive says `ENOBUFS` (Linux would have the sender
  wait).
- **Generic netlink** (`socket(AF_NETLINK, SOCK_RAW or SOCK_DGRAM,
  NETLINK_GENERIC)`, `netlink.zig`, `wireless.zig`,
  `net/genetlink.zig`, `net/nl80211.zig`): what `wpa_supplicant`, `iw`
  and libnl's `genl_ctrl_resolve` use. The controller (`nlctrl`, 0x10)
  answers `CTRL_CMD_GETFAMILY` by name or number (`ENOENT` for none,
  `EINVAL` for neither) and as a dump, each family as Linux's
  `ctrl_fill_info` lays it out: name, number, version, header size,
  largest attribute, the commands with their flags (`GENL_CMD_CAP_DO`,
  `_DUMP`, `_HASPOL`, `GENL_UNS_ADMIN_PERM`) and the multicast groups
  with their numbers. There are two families: the controller and
  `nl80211` (number 19, version 1, groups `config` 2, `scan` 3,
  `regulatory` 4, `mlme` 5, `vendor` 6, `nan` 7, as Linux numbers them
  first). Before a family sees a request: an unknown family is
  `ENOENT`, a message without the generic header `EINVAL`, a command it
  does not have (or not as a dump, or not as a single request)
  `EOPNOTSUPP`, a change by a sender or on a socket without
  `CAP_NET_ADMIN` `EPERM`. Attributes are checked against `nl80211`'s
  policy as Linux's lenient parse checks them (an integer short or out
  of range `ERANGE`, a string without its NUL `EINVAL`, elements that
  are not whole `EINVAL`, ...); with `NETLINK_EXT_ACK` the
  acknowledgement carries Linux's message and the attribute's offset,
  and with `NETLINK_CAP_ACK` it does not repeat the request. Dumps end
  with `NLMSG_DONE` carrying their error and get no acknowledgement.
  `nl80211` answers `GET_PROTOCOL_FEATURES` (the split dump);
  `GET_WIPHY` as a single answer and as a dump, split into Linux's parts
  with `NL80211_ATTR_SPLIT_WIPHY_DUMP` (a band's rates and each of its
  channels a message of their own) and whole without; `GET_INTERFACE`,
  `NEW_INTERFACE` (a name of its own, `EEXIST`; a type the radio has,
  `EOPNOTSUPP`; `SOCKET_OWNER`: gone with the socket), `SET_INTERFACE`
  and `DEL_INTERFACE`, each told on `config`; `TRIGGER_SCAN` (the
  interface up, else `ENETDOWN`; `EBUSY` while one runs; frequencies,
  SSIDs, elements and flags checked as Linux checks them) with
  `TRIGGER_SCAN`, `NEW_SCAN_RESULTS` and `SCAN_ABORTED` told on `scan`,
  `ABORT_SCAN`, and `GET_SCAN`'s dump of what was heard in the last 30
  s; `GET_REG` (the regulatory domain: its country, "00" for the
  world's as Linux builds it in, "98" for an intersection; its DFS
  region; its rules); `REQ_SET_REG` (`CAP_NET_ADMIN`; two letters or
  "00" in `REG_ALPHA2`, else `EINVAL`, more than two `ERANGE`; a hint
  type other than the user's `EOPNOTSUPP`): a country of the database
  compiled in holds from then on, one it does not hold changes nothing,
  as on Linux; each change of the domain, and an access point's Country
  element narrowing it while connected, told as `REG_CHANGE` on
  `regulatory`; the channels `GET_WIPHY` tells held to it (disabled,
  `NO_IR`, radar, the power); and
  `REGISTER_FRAME` with Linux's errors, frames then sent to the socket
  that registered (`NL80211_CMD_FRAME`), the registrations gone with
  it. The joining commands go to the radio's station layer, after the
  checks Linux makes (the interface, up where Linux asks; the
  attributes it requires; the BSS among the scan's results, `ENOENT`):
  `AUTHENTICATE` (open, or SAE with the supplicant's commit and confirm
  in `NL80211_ATTR_AUTH_DATA`, which needs `FEATURE_SAE`), `ASSOCIATE`
  (the supplicant's elements, protected management frames required or
  not, the ciphers and AKMs offered checked against the radio's, the
  control port and its EtherType, `CONTROL_PORT_OVER_NL80211`, and
  `SOCKET_OWNER`: the connection is the socket's, `EPERM` for another
  one's `ASSOCIATE` or `DISCONNECT`, and ended when it closes; ended
  too when the interface is brought down, with a deauthentication
  sent, reason 3, as `cfg80211_leave` does),
  `DEAUTHENTICATE`, `DISASSOCIATE` and `DISCONNECT` (`ENOTCONN` when
  not connected), `NEW_KEY` (pairwise, group or integrity group, in
  `NL80211_ATTR_KEY` or the old attributes, checked as
  `cfg80211_validate_key_settings` does; `ENOLINK` when not
  connected), `SET_KEY` (the default key), `DEL_KEY`, `SET_STATION`
  (only the AP's authorized flag, which opens the port),
  `GET_STATION` (and its dump: the AP, with its counters, signal and
  flags), `FRAME` (a management frame sent as it is, its cookie back
  and `FRAME_TX_STATUS` on `mlme`, taken as acknowledged) and
  `CONTROL_PORT_FRAME` (EAPOL sent, encrypted or not as asked). What
  follows is told on `mlme` as Linux tells it: the AP's
  authentication and association frames (`AUTHENTICATE`, `ASSOCIATE`,
  with the request's elements), no answer after the tries
  (`TIMED_OUT`), `CONNECT` with the status and both sides' elements,
  `DEAUTHENTICATE` or `DISASSOCIATE` and `DISCONNECT` (with
  `DISCONNECTED_BY_AP` when the AP sent it), and, with management
  frames protected, one that is not believed (unprotected, or to all
  without a good BIP MIC: dropped) as `UNPROT_DEAUTHENTICATE` or
  `UNPROT_DISASSOCIATE`; the AP's action frames other than its SA Query
  request, which the station layer answers itself, to the socket that
  registered for them (`FRAME`), and those `FRAME` sends protected when
  they are robust; the control port's frames
  go to the socket that owns the connection (`CONTROL_PORT_FRAME`).
  `GET_SURVEY`, the PMKSA commands, `SET_REKEY_OFFLOAD` and
  `GET_WOWLAN` are there as `wpa_supplicant` sends them and are
  `EOPNOTSUPP` after Linux's checks (no radio here keeps PMKSAs,
  rekeys or wakes on wireless). A wiphy lists in its
  `SUPPORTED_COMMANDS` the commands its station layer does. A Wi-Fi
  station's interface is a network device beside the stack's card,
  `wlan0` (above, route netlink and packet sockets). No radio is there
  until a driver registers one (the test kernel registers the virtual
  pair, and a radio of its own).

- **`uevent` files.** A device's `uevent` file in `/sys` (an input
  device's and its event device's, the display card's, its connector's,
  its platform device's) is root's, 0644. Writing `add`, `remove`,
  `change`, `move`, `online`, `offline`, `bind` or `unbind` to it sends
  that event for the device, as Linux's `uevent_store` (`udevadm
  trigger`): alone with `SYNTH_UUID=0`, or followed by a UUID
  (`SYNTH_UUID`) and `KEY=VALUE` pairs of letters and digits
  (`SYNTH_ARG_KEY`); `EINVAL` for anything else. Nothing of the device
  changes.
- **Local ports.** A socket nobody gave a port gets one of 32768-60999
  (`/proc/sys/net/ipv4/ip_local_port_range`, read only), chosen as Linux
  chooses: `connect` walks on from where the last connection to the same
  peer (our address, its address and port) stopped, by 2 to 16, even
  ports first, from a start and a counter a secret key picks for that
  peer, so a port comes round to the same peer again only after the
  whole range, ports to one peer tell nothing of those to another, and
  four ends that still have a connection (TIME-WAIT too) are passed over;
  `bind` or `listen` to port 0 takes an odd port at random first; a UDP
  socket any port at random. A port below 1024 is bound with
  `CAP_NET_BIND_SERVICE` only (`EACCES`), as on Linux. `EADDRNOTAVAIL` from `connect` when no port
  is left for that peer, or when the port the socket was bound to already
  has a connection to it, as on Linux. Compared to Linux, a connection to
  one of our own ports is never given that same port (Linux can, once the
  even ports are gone: the SYN meets its own end and the connection opens
  onto itself); a socket bound to it by hand still can, as on Linux.
- **Counts** above `0x7ffff000` are shortened to that, as on Linux.
- **Limits.** Every process has limits, inherited from the process that
  started it: memory (its program, stack, page tables and kernel stack;
  three quarters of the machine's for a process nothing else started),
  1024 descriptors, and 1024 processes alive below it. A process reads and
  lowers them with `prlimit64`, `getrlimit` and `setrlimit`, and raises
  them with `CAP_SYS_RESOURCE`.
- **Arguments and environment** of a new program may take a quarter of
  the caller's `RLIMIT_STACK` together, but no less than 128 KiB and no
  more than 2 MiB (the quarter of the default 8 MiB), each string
  counted with its NUL and the pointer to it, and one string 128 KiB
  (32 pages) with its NUL; more is `E2BIG`. These are Linux's rules
  (`bprm_stack_limits` and `MAX_ARG_STRLEN`), but for the ceiling:
  Linux allows up to 6 MiB under a stack limit of 24 MiB or more.
  There is no limit on how many strings. The pages they
  take on the new stack are the process's, counted against its memory
  limit. `/proc/<pid>/cmdline` reads all of the arguments from the
  process's memory, as Linux does: what the program wrote over them is
  what it gives (and past their end, up to a NUL in the first page, if
  it wrote over the last NUL: `setproctitle`).
- **Memory is given on first touch.** `mmap` and `brk` reserve address
  space; a page exists once it is read or written. A reservation of any
  size succeeds and costs nothing (there is no overcommit limit), and a
  process pays, against its limit, for the pages it has touched and the
  page tables for them.
- **Running out of memory** fails the system call that needed it with
  `ENOMEM`. A program that touches a page it cannot be given (it is at
  its limit, or the machine has none left) is killed, like any fault it
  cannot continue from; nothing else is killed to make room.
- **Signals** are delivered as on Linux, on the way back to user mode
  after a system call or an interrupt: the handler gets Linux's frame
  (`rt_sigframe`: return address, `ucontext` with the registers and the
  mask, `siginfo`, the XSAVE state with Linux's markers), on the
  alternate stack if it asks for it. A fault in ring 3 becomes `SIGSEGV`
  (`SEGV_MAPERR` or `SEGV_ACCERR`, the address in `si_addr`), `SIGFPE`,
  `SIGILL`, `SIGBUS` or `SIGTRAP` for a program that handles it, and
  `int3` is a breakpoint from user mode. A blocking call a signal ends
  returns `EINTR`, or with `SA_RESTART` (for `read`, `write`, `futex`,
  `ioctl`, `open` and the like) is made again; if no handler ran it is
  always made again. A signal no handler catches ends the process with
  status 128 + its number; one that ignores by default (`SIGCHLD`,
  `SIGURG`, `SIGWINCH`) does nothing.
  `SIGSTOP`, and `SIGTSTP`, `SIGTTIN` and `SIGTTOU` that no handler
  takes, stop the whole process until `SIGCONT` comes, which continues it
  as it is sent; signals sent meanwhile wait, `SIGKILL` excepted. Sending
  a stop signal throws away a pending `SIGCONT`, and `SIGCONT` the
  pending stop signals. The parent hears of both through `wait4` and
  `SIGCHLD` (unless `SA_NOCLDSTOP`). The terminal's stop signals are
  thrown away for an orphaned process group. Real-time signals (32 to 64)
  are queued, each one sent delivered with its `siginfo`; a standard
  signal sent while pending is one, with the details of the first
  sender. Signals that waited for a handler to return are delivered as
  `rt_sigreturn` returns.
- **A process the kernel kills** for a fault it does not handle ends
  with status 255.

## Program start

A program is entered at its ELF entry point in ring 3 the way Linux enters
one, with:

- all general-purpose registers zero, RFLAGS `0x202` (interrupts on);
- a stack whose top is at a random page in a 16 GiB range below
  `0x7fffffff0000`, different for every process. It may grow to 8 MiB,
  and gets its pages as it is used;
- `rsp` on a 16-byte boundary, pointing at the initial stack described
  below, which ends a random distance below the top of the stack;
- FS and GS base zero, until the program sets them with `arch_prctl` (or
  `wrfsbase`/`wrgsbase`, where `AT_HWCAP2` says it may);
- memory that holds nothing from before: `.bss` and the rest of the stack
  are zero;
- clean extended state: x87 control word `0x37f`, MXCSR `0x1f80`, all x87,
  SSE and AVX registers zero.

SSE and SSE2 are always available. AVX is available when CPUID reports
`OSXSAVE` and AVX and `xgetbv` shows bits 1 and 2 of XCR0 set: the usual
check, which `tests/user/fpu_regs.zig` shows. AVX-512 is enabled where
the CPU has it (programs built for x86-64-v4 require it).

### The initial stack

From `rsp` upwards, in 8-byte words, as on Linux:

| What | |
| --- | --- |
| `argc` | number of arguments |
| `argv[0]` ... `argv[argc-1]`, `NULL` | pointers to the argument strings |
| `envp[0]` ..., `NULL` | pointers to the environment strings (`NAME=value`) |
| auxiliary vector | pairs of key and value, ended by `AT_NULL` (0) |
| ... | the strings and data the above point to |

A program started without arguments gets the path it was started under as
`argv[0]`. The auxiliary vector has:

| Key | Value |
| --- | --- |
| `AT_PHDR` (3), `AT_PHENT` (4), `AT_PHNUM` (5) | address, entry size and number of the program headers in memory. `AT_PHDR` is 0 if the program was linked so that its headers are not part of a loaded segment. A C library finds its thread-local data through these; the kernel does not set that up |
| `AT_PAGESZ` (6) | 4096 |
| `AT_BASE` (7) | where the ELF interpreter (`PT_INTERP`) was loaded; 0 for a program without one |
| `AT_FLAGS` (8) | 0 |
| `AT_ENTRY` (9) | the entry point |
| `AT_UID` (11), `AT_EUID` (12), `AT_GID` (13), `AT_EGID` (14) | the process's real and effective user and group IDs (`execve` keeps them, and makes the saved and filesystem ones the effective ones; a new process starts as 0) |
| `AT_PLATFORM` (15) | address of the string `x86_64` |
| `AT_HWCAP` (16) | CPUID leaf 1, EDX |
| `AT_HWCAP2` (26) | `HWCAP2_FSGSBASE` (bit 1) where the CPU has FSGSBASE: the program may use `rdfsbase`, `wrfsbase`, `rdgsbase` and `wrgsbase` |
| `AT_CLKTCK` (17) | 100 |
| `AT_SECURE` (23) | 1 when the program's effective user is not its real one, or its effective group not its real one (Linux's `bprm->secureexec` for a file without capabilities), or when user 0's capabilities were made effective for a real user that is not 0; 0 otherwise |
| `AT_RANDOM` (25) | address of 16 random bytes, new for every process |
| `AT_EXECFN` (31) | address of the path the program was started under |
| `AT_SYSINFO_EHDR` (33) | address of the vDSO |

The vDSO is an ELF image (`linux-vdso.so.1`, symbols of version
`LINUX_2.6`) with `__vdso_clock_gettime`, `__vdso_gettimeofday` and
`__vdso_time` (and the names without the prefix): they read the clock from
the page below the image (`[vvar]` in `/proc/self/maps`) without a system
call, for the realtime, monotonic and boot-time clocks and their coarse
forms, and make the system call for the others or where the TSC is not
the clock. Both pages are shared by every process and cannot be made
writable (`mprotect`: `EACCES`). `__vdso_getcpu` (and `getcpu`) reads
the CPU's number with `RDPID`, or `RDTSCP` where there is no `RDPID`, from
`TSC_AUX`, which each CPU sets to its number as Linux does; without either
it makes the system call.

A program that sets up thread-local storage does so itself, from its
`PT_TLS` program header, and tells the kernel where with
`arch_prctl(ARCH_SET_FS)`. That is what a statically linked C library
does first.

## How the kernel implements it

- `src/arch/x86_64/syscall.zig`: the entry and exit assembly, with a
  step-by-step account of the stack, GS base and interrupt state.
- `src/arch/x86_64/sysret.zig`: whether a return can use `sysretq`, needs
  `iretq`, or is impossible (the process is killed).
- `src/arch/x86_64/percpu.zig`: the per-CPU area behind the kernel's GS base.
- `src/arch/x86_64/fpu.zig`: saving and restoring x87/SSE/AVX state.
- `src/kernel/syscall.zig`: the calls themselves.

To add a call, see [development](development.md#adding-a-syscall).
