# TODO

The roadmap: open work only. What is built, and how, is in the
[architecture](architecture.md) and the documents it links; why, in
[decisions](decisions.md). Milestones 1 to 9, 11 and 12 are finished
(version 0.1, 2026-12-01); the roadmap as it stood then, with every
finished task and its notes, is this file at the tag `v0.1.0`
(`git show v0.1.0:docs/todo.md`).

## Direction

- Security by design
- Easy to extend
- Minimal core
- Fast

## Order of work from here

1. The I/O core as completions, whole (10, first; decided 2026-11-30 as
   the first work after 0.1.0), and the page cache's writing side with it.
2. Before graphics: profiles applied by the launcher, Landlock and
   seccomp onto views and rights (11.0, decision 1).
3. A second long research session before any work on graphics (11):
   whose programs run there (unmodified Linux programs through Wayland,
   MyOS's own, or both), what a terminal is, and what drives the screen.

## 10. Long-term / optional

### First: the I/O core as completions
Decided 2026-11-30: done whole, in one go (sockets, pipes, files, the disk, `epoll` and `poll` on top), as the first work after 0.1.0, not in parts before it. 0.1.0 is released on the waits there are now (a thread sleeps for its operation; the disk has its pool of I/O threads). Sized then: about 15 000 lines in 15 files and some 60 to 70 places that wait, against about 3 500 lines and 14 places for the disk alone; timeouts, signals and cancelling a request that is ending are the hard part, and `epoll`'s exact edges are built on it again.

- [ ] The I/O core as completions: an operation on a socket, pipe or file is a request that ends in a callback, and a readiness change is one such event; `epoll` and `poll` are built on it.
  - Decided 2026-11-29: done with the first sockets (12.3) rather than before, so that TCP, `accept` and a non-blocking `connect` shape it; pipes, the terminal and eventfds have what they need already.
- [ ] End NVMe requests through the completion core of 12.0 (a request that ends in a callback), as the network's do, once that core exists: today the thread that submits a command sleeps until it ends.

### After 0.1.0: decided 2026-11-30
- [ ] A and B partitions for the system image: boot from the one marked active, an update writes the other with `tools/mkerofs`'s image (checked: the superblock checksum and a digest of the whole image) and switches only when it is whole; the previous one kept to go back to.
- [ ] The state over the image, as far as overlayfs goes: a file of the image opened to be written copied to the state volume first (copy-up), and a name of the image taken away with a mark on the volume (a whiteout), so `unlink`, `rmdir` and `rename` of the image's names under `/etc` work (`fs/subtree.zig` refuses them with `EROFS` today; replacing a file by rename works). And the image and the state named by UUID as well as by label (`root=UUID=`).
  - Decided 2026-11-30: after 0.1.0. The root on the disk and the writable state (11.6) come first; how the active one is marked, when a boot counts as good and who may update are decided here. Moved here from 11.6.
- [ ] Page faults, `mmap` and `munmap` of one process under locks finer than one per address space (a lock per region, or per page table as CortenMM has, `docs/research.md`), once a benchmark shows the address-space lock again: after 2026-11-30 its waits at 8 CPUs are 1.8 s in a whole run, most of them in `mmap_churn`, where every call of every thread takes it. `mprotect`, `mremap`, `MAP_FIXED` over a mapping and a shrinking `brk` still flush under it.
  - Decided 2026-11-30: after 0.1.0. The lock is no longer what the benchmarks show (1.7 s waited at 8 CPUs, from 15; `mmap_churn` 0.45 and `page_fault` 0.47 of Linux's time). Moved here from 9.2.
- [ ] The write side of the page cache of files (11.4): `write` into a file's pages only, the filesystem told at write-back or `fsync` (Linux's delayed allocation), on myfs and FAT32.
  - Decided 2026-11-30: after 0.1.0, with the completions above (both change how data reaches the disk). Sized then: some 5000 to 7000 lines in 12 files; room kept at `write` so that a full volume is still reported to the call that filled it; myfs's commit order and FAT32's six rules stated again and the crash replay's promises with them; an error found after `write` returned kept for the next `fsync` or `close` of that descriptor. Until then `write` puts the bytes in the file's page and in the filesystem at once, as a mapped file's does.

### Hardware and platform
- [ ] USB xHCI and USB HID devices.
- [ ] Additional storage/network devices.
- [ ] ACPI power management, shutdown, and reboot.
- [ ] Run the QEMU test scenarios under UEFI (OVMF) as well; CI currently boots them with legacy BIOS only.
- [ ] CPU feature discovery and more QEMU/real-hardware testing.

### Advanced processes and memory
- [ ] 2 MiB pages shared copy-on-write by `fork` too (copied as 512 small pages now), and pages of files nobody wrote shared between processes (a page cache).
- [ ] A static busybox as a broad compatibility test and the standard utilities (`fork` and `execve` are there since 6 and 9.2).
- [ ] Enforce permissions between processes, once there is a reason (several people or services on one machine): on top of the identities of 12.0, never in place of views and rights (decision 1).
- [ ] Divide memory between unrelated programs: accounting per view or profile (there are no users in the kernel, decision 1) or per group of processes, with a share each cannot exceed. The limits of 2.6 bound one program and what it starts; they do not stop it from using up memory other programs need.
- [ ] Build the kernel with stack protectors and test that a smashed kernel stack is detected (moved from 2.9).
  - What it is: the compiler puts a secret value (a canary) between each function's local variables and its return address, and checks it before the function returns. A buffer overflow that reaches the return address has overwritten the canary first, so the kernel panics instead of jumping where the overflow says.
  - Waiting for Zig: version 0.17 refuses the option (`stack_protector` in `build.zig`, `-fstack-protector`) for a target without a C library, with "enabling stack protection requires libc", and it has no C library for a freestanding target such as the kernel. Zig has to allow stack protection without libc, or we need another way to pass the option to its LLVM backend. Try again whenever the Zig version is raised.
  - What is ready: the canary would come from `src/kernel/random.zig`, and the compiler's runtime already provides `__stack_chk_guard` and `__stack_chk_fail`, so it should be the build option, setting the canary early in boot, and one crash scenario in `scripts/test-qemu.sh`.
  - Until then: the guard page below each kernel stack (2.3) catches a stack that grows too far, but not an overflow that overwrites a return address inside the stack.
- [ ] Fuzz the syscall interface with a fuzzer steered by kernel coverage (the fixed-sequence fuzzer of 2.5 stays in CI). Needs coverage instrumentation in the kernel and a way to get it out to the fuzzer.
- [ ] Mitigate the Spectre variants beyond bounds-check bypass (2.9): branch target injection (retpolines or IBRS, IBPB on process switch, STIBP), return stack underflow, and the newer ones, decided per CPU from its capability bits as for Meltdown.
  - First step, cheap: turn on enhanced IBRS (Intel) or AutoIBRS (AMD) at boot where the CPU has it. Check the details first; the note in `docs/research.md` was written from memory.
- [ ] Enable LASS (linear address space separation) where the CPU has it: one CR4 bit that makes ring 3 accesses to kernel addresses fault before the page walk, which closes timing probes of the kernel's layout that KASLR alone does not. It reuses the `stac`/`clac` section of `user_copy` (`docs/research.md`). Needs a CPU model in QEMU that has it to test.
- [ ] Add a FRED entry path next to the IDT and `syscall` one, once QEMU can emulate FRED in CI: it replaces `swapgs`, the emergency stacks and `sysretq` with entry and return that cannot be caught half-done (`docs/research.md`).
- [ ] Randomize the kernel's fixed regions as well as its image (2.9): the direct map of physical memory, the heap, the kernel stacks and the device window. They are at fixed addresses today, so a leaked pointer into one of them is as good as before KASLR.
- [ ] Decide whether to implement kernel page-table isolation after all, so that CPUs affected by Meltdown can run untrusted programs (2.9 refuses to boot on them).
- [ ] Charge a process for the kernel memory it causes beyond its pages: its process and thread structures, saved x87/SSE/AVX state, open-file records, and later pipe buffers and socket buffers.

### Other ABIs
The native ABI is Linux's and there is one of it (see the primary goal). These are things to look into, not plans.
- [ ] A second syscall ABI in the kernel: each process carries an ABI tag and the dispatcher (`src/kernel/syscall.zig`) picks the table from it, with the numbers in a sibling of `src/abi/linux.zig`. The entry path (`src/arch/x86_64/syscall.zig`) is already independent of the ABI. FreeBSD's Linux emulation and WSL1 work this way.
- [ ] Windows programs: Windows's stable interface is its DLLs (`ntdll`, `kernel32`), not its syscall numbers, which change between builds. So this is a PE loader plus user-space implementations of those DLLs on top of the native ABI (what Wine does), not a syscall table. Not needed for .NET, which runs as a linux-musl build.

### Moved here from 9, 11 and 12: not needed for 0.1.0
Sorted out on 2026-11-30: exactness with Linux in corners no program has met, features nothing uses yet, speed that is within about twice Linux's, and tasks that have no end. Each is as it was written where it came from; one that a program turns out to need moves back.

#### From 9 (.NET, fast and multicore)
- [ ] Profile and remove the hot spots the benchmarks show (the profiling items in 10 move up when this starts); a sampling profiler is in kernels built with `-Dbench` (`profile.zig`, `/proc/profile`; `tools/bench/run.sh --only NAME --myos-only` profiles one benchmark alone).
- [ ] Known slow paths from the code review before 2.2, to measure first and fix where the benchmarks say so:
  - `read`/`write` bounce every 256 bytes through a kernel stack buffer, and `write` goes through the formatter as well.
  - Spawning a program copies the whole file to the heap and then into pages, although the initrd is already in memory (Debug builds: about 1.1 MiB per spawn, debug info included).
  - `print` keeps interrupts off while it writes to the polled serial port: about 22 ms for 256 bytes at 115200 baud, more than two timer ticks.
  - The kernel heap's blocks over 2 KiB, and its slabs, still come from a first-fit list, linear in the number of free chunks (3.4 put size classes in front for small blocks).
  - A heap block freed on another CPU goes to that CPU's cache, not back to the one it came from (snmalloc returns them to their owner in batches).
  - The page allocator scans its bitmap for a free page when a CPU's cache needs filling (a word at a time; 3.4 put per-CPU caches in front).
  - The kernel heap never gives pages back to the page allocator: memory it grew by for one large allocation stays with it.
  - `vmm.unmap` scans whole page tables (512 entries a level) to see whether they became empty; a count per table would avoid it.
  - Every switch between two processes reloads CR3 without PCID and flushes the user TLB entries (kernel entries are global and kernel threads do not reload it since 2.10). Measured 2026-11-28 and left: threads of one process do not reload it, and with MyOS refusing CPUs that Meltdown affects there is no page-table isolation whose every system call would; a pipe round trip between two processes on one CPU is 0.91 µs, Linux's 1.36. PCID needs a flush generation per address space and a tag cache per CPU, for a gain that has to show in a workload of many processes on few CPUs first.
- [ ] `madv_dontneed` with 8 threads at 1.3–1.6 of Linux's time (measured 2026-11-30, the address-space lock no longer in it: 0.1 s waited in its run), and `mmap_churn` with 2 threads at 4 CPUs (the 2026-11-30 item above): each call interrupts the other CPUs that run the process to flush, and a range of 2 MiB pages is flushed whole (more than 32 pages: CR3 reloaded) where an `invlpg` per 2 MiB page would do. Candidates: flushes by 2 MiB stride, AMD's INVLPGB where the CPU has it (`docs/research.md`).
- [ ] Install the C library on a running MyOS: a command that fetches Debian's packages over the network to the disk (both are there since 0.1).

#### From 11 (persistent storage)
- [ ] Private mappings of a file on a disk that share the cache's pages until written (copy-on-write from the cache, as Linux): one copy of a library's pages for every process mapping it, and a page past a cut taken away as on Linux (`SIGBUS`; today each touched page is read into a page of the process's own, which stays readable after the file is cut short).
- [ ] A finer way to find a page's entries for write-back than visiting every region of every mapper of the object under one mutex (`filemap.zig`'s `mappers_lock`): a reverse map or an interval tree per object, once a benchmark of many mappers or large mappings shows it.
- [ ] `ENOSPC` from `msync` and `fsync` when a mapped page could not be written back for want of room (`EIO` today), and a file's modification time set at the first write through a mapping (Linux's `page_mkwrite`; set when the page is written back today).
- [ ] Read myfs's free-space bitmaps as they are needed (through the page cache), not whole into memory when it is opened (two bitmaps of a bit per block today: 2 × 3.2 MiB for 100 GiB).
- [ ] Merge a block written into a myfs file with the extent after it too, not only the one before it (a file written backwards today gets an extent per block).
- [ ] `fallocate` on myfs that reserves the blocks (today it makes the file longer, sparse), and `FALLOC_FL_PUNCH_HOLE`.
- [ ] `syncfs` that commits only the descriptor's filesystem and returns its error (it is `sync` today, and returns 0).
- [ ] Access times on myfs (`relatime`): reads do not change them today.
- [ ] Later, once it is right: snapshots (nearly free with copy-on-write, through an interface of MyOS's own), clones (`FICLONE`, which .NET's `File.Copy` tries first), compression.
- [ ] myfs's `fsync`: `native_fsync_append` (512 bytes appended and `fsync`ed) 1.9–2.0 ms against ext4's 0.90–0.93 ms (2.0–2.2×), and 4.6 ms against 1.7–1.9 ms with 4 threads (2.4–2.8×), measured 2026-11-30 (`tools/bench/results/storage-338eac8-*.csv`). The profile is idle (the time is the disk's): a commit writes the data and the changed tree one page at a time (`Cache.sync`, the 11.4 task), flushes, writes the superblock and flushes again, and the commits of several threads are made one after another, each with its two flushes. ext4 (`data=ordered`) writes the data and its journal blocks together and ends with the commit block. To do: the commit's writes in flight together, the superblock with FUA instead of a second flush where the device has it, and commits of several threads joined into one (group commit), as journalling filesystems do. (Not a fair comparison in every way: myfs's commit is of the whole volume and copies data on write; ext4 journals metadata only.)
- [ ] Decompress EROFS files (LZ4 first, the layouts `compressed_full` and `compressed_compact`, and the compressed tails and fragments), tested against `mkfs.erofs -z` images; today a compressed inode is refused (`error.Compressed`, `ENOENT` through the VFS).
- [ ] Show an EROFS image's devices, FIFOs and sockets through the VFS (the reader reads them; the VFS has no nodes for them outside `/dev`), and give `EIO` rather than `ENOENT` for a file of a damaged or compressed image.
- [ ] List mounted FAT32 volumes in `/proc/mounts` and `/proc/self/mountinfo` (`statfs` reports them since 11.8: `MSDOS_SUPER_MAGIC`, in clusters).
- [ ] `umount2`: `EBUSY` for a working directory or an open directory on the volume (only open files make it busy today), and `MNT_DETACH`.
- [ ] `EIO` for a FAT32 file's read errors through `sendfile`, `copy_file_range` and `execve`, and for a damaged directory (a lookup says `ENOENT`, a listing ends).
- [ ] `MAP_SHARED` of a FAT32 file that may write (`EACCES` today), with the page cache as myfs's are (`filemap.zig`: an object per file in `fatfs.zig`'s `File`, which is already one per file; `read`, `write` and `truncate` through it while it exists, and its dirty pages written back before a FAT commit); directory times in `stat`.
- [ ] A FAT32 directory's change time kept when entries in it are made, removed or renamed, and access dates on reads (today neither: as with `noatime`, and a directory keeps the time it was made).
- [ ] Names ending in a dot or a space on FAT32 taken as Linux's `vfat` takes them (the dots and spaces dropped): refused with `EINVAL` today.
- [ ] `fsync` on FAT32: `vfat_fsync_append` 1.4 ms against Linux's 0.85–0.92 ms (1.5–1.6×), measured 2026-11-30 (`tools/bench/results/storage-338eac8-*.csv`); the time is the disk's (write-back a page at a time, the 11.4 task).

#### From 12 (networking)
- [ ] `chown`, `fchown` and `lchown` to a user or group a view does not list: allowed today (giving a file away is no identity taken, and permissions are not enforced). Decide with the enforcement of permissions (10): recommended to refuse with `EPERM` then, so that a bound server cannot make files that look like another user's.
- [ ] Threads of one epoll instance: a change wakes every thread waiting in `epoll_wait` on it; Linux wakes one (its waits are exclusive), and the next only if events are left after it took its own.
- [ ] Pipes: writable to `poll` while one byte is free, but a write of up to a page (`PIPE_BUF`) needs room for all of it, so it can fail with `EAGAIN` while `poll` says writable (Linux's pipe has room in pages, and a write that fits a page never does). For that, every read is an edge for an edge-triggered writer; Linux has one only for a read from a full pipe.
- [ ] Edges MyOS reports that Linux does not (harmless, but not exact): an edge-triggered watch on an epoll instance for a change below a level-triggered watch that is on the ready list already; an `EPOLLOUT`-only edge-triggered watch on a UDP socket for each datagram that comes (the stack's callback does not say what changed).
- [ ] TCP: `bind` to port 0 chooses no port until `listen` or `connect` (`getsockname` says 0; Linux chooses at `bind`).
- [ ] The DHCP renewal when the link comes back goes to the server that gave the lease; on another network nobody answers and the old address stays until T1. Detect the network as RFC 4436 does (an ARP probe of the old gateway) or ask with an INIT-REBOOT broadcast, so a new network's server can say no at once.
- [ ] virtio's `VIRTIO_F_EVENT_IDX` for the receive queue: the no-interrupt flag is a hint a device may ignore, and an event index says exactly from which buffer on it wants to be told (what Linux's driver negotiates).
- [ ] Nothing calls `stack.release()` at shutdown yet: there is no shutdown path for the network (10: ACPI shutdown).
- [ ] When a datagram whose first fragment came is given up, send ICMP "time exceeded" (fragment reassembly, RFC 1122 3.3.2), as Linux does; and answer an echo request longer than a frame (the reply would be fragmented; it is dropped now).
- [ ] TCP: play Linux's own packetdrill scripts (`tools/testing/selftests/net/packetdrill`, and packetdrill's `gtests`; GPLv2, fetched by hand and kept outside the repository) through `tests/host/tcp_script.zig` once, and list which pass, which need the runner extended (blocking calls on threads, Python in `%{ }%`, sysctls, more than one connection), and where MyOS differs from Linux; what is worth keeping becomes scripts of MyOS's own.
- [ ] Per-core connection tables: a connection's work on the CPU its program runs on, from the card's interrupt to the woken thread. Needs a virtio-net queue pair per CPU (`VIRTIO_NET_F_MQ`, the device's hash steering, an MSI-X vector and a receive thread per queue) and per-CPU run queues (9.2); then the listener of a group chosen by the CPU a connection comes in on (Linux's `SO_INCOMING_CPU`), and the table split by CPU. Over loopback a connection's segments are already taken in on the CPU that sent them.
- [ ] TCP: limit challenge acknowledgments in rate (RFC 5961, section 7; Linux's `tcp_challenge_ack_limit`). Now every unacceptable segment, reset or SYN on an open connection is answered.
- [ ] TCP: a segment with a malformed option (a length of nothing, an MSS of three bytes) is dropped whole; Linux stops reading the options there, or passes over the one option, and takes the segment. RFC 9293 (3.1) asks only that an illegal length be handled. Decide which, with what peers send.
- [ ] Names: `/etc/resolv.conf` is not in a listing of `/etc` (it is made when opened); a name looked up through QEMU's own name server and the host's (not tested: it needs the network outside); Go's own resolver and .NET's `Dns` class tried; `search` and `domain` lines from DHCP's options.
- [ ] UDP: multicast and `SO_BROADCAST` that is checked; `connect(AF_UNSPEC)` to give a datagram socket's peer up. (`IP_PKTINFO`: done 2026-11-30, below.)
- [ ] `IP_PKTINFO`'s `ipi_ifindex` on a `sendmsg` is checked, not followed: the route is the destination's (one card, one route). Other control messages Linux takes on a datagram socket (`IP_TTL`, `IP_TOS`, `SO_MARK`, `SCM_TXTIME`) are `EINVAL`.
- [ ] `SO_LINGER` with a time waits in `close` only: not in `dup2`/`dup3` over the last descriptor, nor in `execve` closing it (`O_CLOEXEC`), where Linux waits too; and not in a thread whose call on the socket ends after the `close` (Linux: whoever lets go of it last).
- [ ] Sockets, what is left of the calls: the backlog of a Unix-domain listener (a fixed 16).
- [ ] Unix domain sockets, what is left: credentials passed along (`SCM_CREDENTIALS` and `SO_PASSCRED`), `SOCK_SEQPACKET`, the queue `listen` asks for (16 now), what a directory listing says a socket's name is (`d_type`: checked for `stat` only); more than 32 descriptors with one message (Linux: 253), descriptors with more than 64 KiB of a stream in one call, and given to a read that only looks (`MSG_PEEK`); a socket passed into its own queue and then closed is never freed (Linux collects such rings: `unix_gc`).
- [ ] `/etc/gai.conf` in the image.
- [ ] Interfaces through `ioctl`, what is left: `SIOCGIFCONF`, `SIOCETHTOOL` (.NET asks the speed; `ENOTTY` now), and the setting ones (`SIOCSIFADDR`, `SIOCSIFNETMASK`, `SIOCSIFFLAGS`, `SIOCADDRT`, `SIOCDELRT`) with the same rule as route netlink's.
- [ ] Route netlink, what the stack cannot hold yet: a second address on the card (`EBUSY` now), routes to other networks and a table of them (`EOPNOTSUPP`), a route's metric (`RTA_PRIORITY` is taken and not kept), changing a link (`RTM_NEWLINK`/`RTM_SETLINK`: `ip link set up`, the MTU), neighbours (`RTM_GETNEIGH`), IPv6; counters per interface (`IFLA_STATS64`: glibc's `ifa_data` is null).
- [ ] Netlink between programs (a message to another socket's port, to a group) and other netlink families (`NETLINK_KOBJECT_UEVENT`, `NETLINK_AUDIT`, ...): `ECONNREFUSED`, `EPERM` and `EPROTONOSUPPORT` now.
- [ ] A gateway a program set by hand on an address from DHCP is set back to the server's router at the next renewal (the lease is kept when only the gateway changes): decide whether a route set by hand outlives renewals, as on Linux (where the DHCP client's routes are its own).
- [ ] `tcp_connect` still waits for the stack's lock (5 million times in a run, 6.8 s): every segment finds its connection under it. Locks per bucket of the hash (as Linux's `ehash_locks`), or lookups without a lock (RCU), and the slots and TIME-WAIT list per CPU.
- [ ] A lock per UDP socket and per listener, as per TCP connection: both are still the stack's lock's (a datagram is put in its socket's queue, and a listener's queue changed, under it).
- [ ] The ASP.NET Core case is run once and its memory is not compared (the other server cases run twice and compare): do so once the .NET runtime's start is faster under emulation or the watchdog is per case.
- [ ] `ping`: goes on until interrupted when no count is given, as the real one (now four); errors that come back for a request (ICMP unreachable, time exceeded) shown; `connect` and `bind` on the echo socket.
- [ ] `nc -u` for UDP.

### Programs from a distribution
- [ ] The real `curl` in place of the system's own (`app/bin/curl.zig`, which does HTTP/1.0 GETs and no TLS): installed as the C library is (`tools/add-glibc/fetch.sh`: Debian's packages, pinned by checksum, not part of the repository), with the libraries it names (libcurl, OpenSSL, zlib, nghttp2 and the rest) and the CA certificates. Decided 2026-11-30: a program the system needs that a distribution has is taken from the distribution, not written again; MyOS's own `curl` is not extended meanwhile (its HTTP/1.1, redirects and other methods were a task of 12.3, taken away). Tested against the host's server, over TLS too; what the kernel lacks for it is fixed; then `app/bin/curl.zig` goes. To decide then: `ping` and `nc` the same way (`iputils-ping`, `netcat-openbsd`), or kept as tools an image without a C library still has.

### Performance and observability
- [ ] Find why the kernel case "a thread woken after a third took the CPU for a moment does not wait a slice" failed its check 7 in about half of CI's four-CPU suites (2026-12-01) and never on the development machine: CPU 1's ticks are counted from when a thread on CPU 0 says so, so a stopped virtual CPU may be counted, or the scheduler may really let the woken thread wait. The case now tries five times and prints the ticks it saw (`helpers.wokenAfterThird`); read CI's logs for them, and take the retries out once it is understood.
- [ ] The storage set of `tools/bench` run again against Linux, after the files' pages, the caches of paths and FAT32's runs of 2026-12-01 (11.4 to 11.8): the numbers each of those tasks was opened with (`native_*`, `vfat_*` and `erofs_*`, cached and cold, with 1, 2 and 4 threads) set beside the new ones in `docs/development.md`, and a task for every gap that is still above 1.5 times. Not done with the changes: a run takes two guests and a disk each.
- [ ] Where the tail of myfs's `create` comes from: 97 µs on average with a 99th percentile of 22 µs, so a few take milliseconds (a commit every 8 MiB, or write-back, under the volume's lock; measured 2026-11-30, `tools/bench/results/storage-338eac8-*.csv`). Moved here from 11.5's metadata task, whose two named causes are done.
- [ ] A cache of names in the VFS itself (Linux's dentry cache), with the VFS walking directories component by component and filesystems asked for one name in one directory: today the VFS asks a filesystem by whole paths, and each filesystem on a disk keeps the paths it has looked up (`blockfs.Names`, 256 a volume, forgotten at any change). With it a change forgets one name, not all of them, and a path walk is shared by every filesystem. Not needed for 0.1.0.
- [ ] A lock for each inode of a myfs volume, and readers of its tree in parallel: one mutex for the whole volume today. Readers of cached file data no longer take it (11.5, 2026-12-01); lookups, `stat`, listings, the filling of pages not yet cached and every change still take turns. It needs the tree's nodes in memory to be shared by readers (they are loaded, stamped and let go of under the mutex), the volume's buffers to be each caller's, and an order of inode locks for `rename`. Measure first, with the storage set's run above: what of `native_*` with 4 threads is still the mutex. Moved here from 11.5.
- [ ] CPU and memory usage statistics.
- [ ] Scheduler tracing and kernel profiling.
- [ ] If a ring interface for I/O is ever offered (the completion core of 12.0 is underneath already): a few operations, no hidden worker threads, the same checks as the ordinary calls (section 3 of `docs/design-beyond-linux.md`: io_uring's record). And a smarter page cache than 11.4's.
- [ ] Cover what `check-frames` (2.3) cannot see: a function reached only through a pointer stored in a data table, and assembly that moves RSP by a computed amount. Or build with stack probes (`stack_check`), the fallback if a function ever needs a larger frame.

---

## 11. Graphical environment

**Goal:** Display multiple interactive windows and run a graphical terminal.

### 11.0 Before graphics
- [ ] Profiles applied from outside (decision 1 of `docs/design-beyond-linux.md`): a short declaration of a view, rights, limits, the network grant (`myos_net`: set by the process itself until then) and the abstract names it may bind (`myos_names`) that the launcher applies at `execve` (pledge's vocabulary), with ready ones for ".NET app", "Go server" and "command". A graphical program is started through one.
- [ ] Linux's self-sandboxing calls mapped onto views and rights, for programs that confine themselves: Landlock (`landlock_create_ruleset` and the rest) onto views, seccomp filters onto rights. Denials are clean errors, never `SIGSYS` unless the filter asks for it. (After storage, before graphics, as decided.)
- [ ] Views that move as well as hide: a directory shown at another path, or as `/` (`chroot`, `pivot_root`, a container's root), and a filesystem mounted into one view only (the disk of 11, `/etc/resolv.conf` of 12); paths shown back to the process (`getcwd`, `/proc/self/exe`, `/proc/self/maps`) in its view's terms. With them `chroot` itself.
  - Decided 2026-11-30: all of it (a directory as `/`, a directory at another path, a mount into one view), decided and built together with the profiles above, which are what will use it; not before 0.1.0. Moved here from 12.0.
  - Looked at 2026-11-30, not built: what Linux programs call (`chroot`, `pivot_root`, `mount` with `MS_BIND`) and what they then see (`..` at the root stays there, symbolic links read from the new root, `getcwd` and `/proc` links of what lies outside said as Linux says them) are Linux's ABI and settled. Left for the owner, since programs and launchers see it: (1) how a launcher composes a view that moves: a MyOS call taking pairs (path shown, path it is), Linux's calls acting on the caller's view only (as an unshared mount namespace), or both; recommended both, each only narrowing, the MyOS call for launchers and profiles (11.0); (2) who may move: Linux asks for an effective user 0 (`CAP_SYS_CHROOT`, `CAP_SYS_ADMIN`) because of setuid programs, which MyOS does not have; recommended to keep Linux's `EPERM` for the Linux calls (programs check it) and let the MyOS call narrow for anyone; (3) whether a process in a view may mount a filesystem into it (today `mount` is for user 0 with no view): recommended only devices the view was given, once devices are in `/dev`. Every place that shows a path back (`getcwd`, `/proc/<pid>/{cwd,exe,root,fd,maps,mountinfo}`, `readlink`, inotify, a socket's name) changes with it; one translation in `view.zig` both ways, host-tested, is the way to keep them agreeing.
- [ ] Mounts into per-process views (decision 1): mounts are global today, so `mount` is only for processes without a view.
  - Decided 2026-11-30: with the views that move, above. Moved here from 11.7.
- [ ] Decide who may change the machine's network (design question; now: Linux's effective user 0 on both the socket's opener and the sender, and the network grant's `CONFIGURE` rules when the process has a grant). Options: keep both (Linux's rule for programs that check for root, the grant to confine); the grant alone (no users in the kernel, `design-beyond-linux.md`: the identity is the profile; a process with no grant could then change everything); or a right of a profile apart from the network grant (11.0). And whether a process with a grant or a view should see every interface and address in the dumps, or only those its grant reaches.
  - Decided 2026-11-30: the rule there is stays (Linux's effective user 0, and the grant's `CONFIGURE` for a process that has a grant); the final rule, and what a confined process sees in the dumps, with the profiles above. Moved here from 12.3.

### 11.1 Graphics
- [ ] Map the framebuffer write-combining (through the PAT), not with ordinary caching: the usual setting, and much faster for drawing (`docs/research.md`, design notes).
- [ ] Expose framebuffer information through a safe userspace API.
- [ ] Implement pixel, rectangle, image, and text rendering.
- [ ] Add back-buffering and a display update mechanism.
- [ ] Implement a basic software renderer.
- [ ] Test rendering on the host against reference images.

### 11.2 Input
- [ ] Expose generic keyboard and pointer events to userspace.
- [ ] Add mouse support (PS/2 or USB).
- [ ] Track pointer coordinates and button states.
- [ ] Implement focus and event routing.
- [ ] Test event delivery and focus with injected input events.

### 11.3 Window system
- [ ] Implement a basic userspace compositor/window manager.
- [ ] Create/destroy windows and draw decorations.
- [ ] Support movement, resizing, overlap, and focus.
- [ ] Window buffers in shared memory: `memfd_create` and `MAP_SHARED` are there (9.3), passed to the compositor as descriptors.
- [ ] IPC for graphical clients over Unix sockets (12.3), descriptors passed with `SCM_RIGHTS` (and narrowed by the rights of 12.0), the compositor waiting on input and clients through the per-object wait lists and `epoll` of 12.0.
- [ ] Build a graphical terminal and minimal desktop/launcher.
- [ ] Add a simple editor or file viewer.
- [ ] Test window management and graphical IPC with scripted clients, checking framebuffer output.

**Milestone 11 done when:** Multiple user applications can display and interact through windows.

---


## Development rules

- Establish **milestone 1 (tests and CI)** first; after that, every section carries its own test items and is not done until they are.
- Deliver small, independently testable changes.
- Add regression tests alongside every subsystem or critical fix.
- Keep x86-64-specific implementation separate from architecture-neutral interfaces.
- Prefer explicit errors over panics for recoverable failures.
- Never trust pointers, addresses, lengths, or executable contents from userspace.
- Use disposable QEMU disk images for storage development.
- Update documentation when APIs or invariants change.
- Check off a milestone only when its **Done when** condition is demonstrated.
