# Roadmap

Open work only. What is built, and how, is in the
[architecture](architecture.md) and the documents it links; why it is as
it is, in [decisions](decisions.md). Version 0.1 (2026-12-01) finished the
milestones up to then; the roadmap as it stood, with every finished task
and its notes, is this file at the tag `v0.1.0`
(`git show v0.1.0:docs/todo.md`), which is where the old milestone numbers
(2.9, 11.4, 12.0, ...) in commits and code comments point.

## Next

The order of the work that has one, first at the top. A line names a
step and, in parentheses, the tasks it is made of by their ids; the tasks
themselves are in their areas. Every planned task is named here: one
with no place in the order is not planned, and stands under *When
needed*.

- A path walked once a system call (FS-6)
- The state over the whole tree (FS-5)
- `dpkg` and `apt` on a running MyOS, to the minimal ISO (PROG-1)
- Views that move, and mounts into them (VIEW-4, VIEW-5)
- Profiles, and the rules they settle (VIEW-1, VIEW-8, VIEW-6, VIEW-7)
- Rights taken back from a running process (VIEW-2)
- Linux's self-sandboxing calls (VIEW-3)
- The desktop's groundwork (DESK-1, DESK-2, DESK-3)
- **Stop: the owner is asked before the first desktop is begun.**
- A first desktop, without a GPU (DESK-4, DESK-5, DESK-6, DESK-7, DESK-8)
- The session and sound (DESK-9, DESK-10, DESK-11, DESK-12, DESK-13)
- The desktop ISO (PROG-1's second seed, FS-4)
- Wi-Fi (HW-3)
- The GPU (DESK-14, DESK-15, DESK-16, DESK-17, DESK-18, DESK-19)
- MyOS's own compositor (DESK-20, DESK-21, DESK-22)
- A and B partitions for the system image (FS-3)
- Hardening (HARD-1, HARD-2, HARD-3)
- myfs and the page cache as fast as ext4 at writing (FS-2, FS-1)
- Per-core connection tables (NET-1)

Beside these, whenever the owner is at the test machine: the test
machine's network card, then the first boot on it (HW-1, HW-2).

## How this file is kept

- **By area, not by milestone.** A task sits under the part of the system
  it changes. The order of the work is [Next](#next) and nowhere else: a
  list of steps naming tasks by id, so a task is written in one place
  only. A finished item is taken out of its area and out of Next.
- **Every task has an id**: its area's letters and a number (`FS-6`),
  at the head of its title. An id is a name and says nothing of order or
  weight. It is never changed and never given again: a new task takes
  its area's *Next free id*, written under the area's heading, and that
  line goes up by one. A task that moves between Planned and When needed
  keeps its id; one that moves to another area keeps it too. Commits,
  pull requests and comments may name a task by its id.
- **Two kinds of task in each area.** *Planned*: decided, to be done,
  and placed in Next.
  *When needed*: known and written down, but done only
  when a program, a benchmark or a bug asks for it (corners of exactness
  with Linux that no program has met, features nothing uses yet, speed
  already within about twice Linux's). One that turns out to be needed
  moves to Planned.
- **One task, one entry**: a bold title, then what and why, and where in
  the code. Sub-points only for what was decided or measured, with its
  date. A long design discussion goes into a document and is linked.
- **Done means removed.** The commit that finishes a task takes it out and
  says what was done; what is worth keeping goes into the documents (a
  decision into [decisions](decisions.md), a measurement into
  [development](development.md#measured-against-linux), how a part works
  into the comment at the top of its file).
- **Found on the way**: a new task in its area, under When needed unless
  it was decided otherwise.

## Direction

- Security by design
- Easy to extend
- Minimal core
- Fast

---

## I/O core and the page cache

Next free id: IO-18

*When needed*

- [ ] **IO-1 A file's pages physically contiguous, as Linux's large folios**:
  a cached sequential read is 1.3–1.6 times Linux with one copy (2.2–2.4
  µs a 64 KiB call against 1.4–1.7, 2026-12-02), and 85% of it is the
  copy instruction itself; the same 64 KiB read over and over is as
  fast as Linux's (0.76 µs against 0.82), so what is left is where the
  pages lie ([development](development.md#storage-against-linux), "After
  the cached reads"). Linux keeps a file's pages in folios of 64 KiB and
  more. Measure first whether pages from one run of the page allocator
  for a read-ahead window (and one cache entry for them) make the copy
  faster here; then an entry for a run of pages, which would also make
  the index and the pins one a run. A random 4 KiB read (1.2–1.5 times)
  spends 28% finding its page (the chain's entry not in the CPU's
  cache), which an entry a run would make rarer.

- [ ] **IO-2 Reads from the disk by several threads, and FAT32's in
  sequence.** Measured 2026-12-01, not looked at yet: two threads reading
  in sequence are slower than four (`native_seq_read_cold` 374–379 µs a
  64 KiB call with 2 copies against 192–206 µs with 4, Linux 70 µs and
  71–121 µs: 5.3–5.4 times, and 1.7–2.7 with 4; `vfat_seq_read_cold`
  199–234 µs against 171 µs, 6.8–8.5 and 1.9–2.3 times), in both runs;
  `vfat_seq_read_cold` with one copy is 1.8 times (45 µs against 25 µs,
  where myfs's is 1.33); and EROFS's random reads from the disk with 4
  copies are 1.9–2.2 times, though EROFS fills a page without its
  volume's lock. The read-ahead of several sequences, or the I/O threads
  (since 2026-12-01 they wait for no request they could start: measure
  again first).
- [ ] **IO-3 Sockets' receives as requests that carry the bytes**: a TCP or
  Unix-domain `recv` that waits is ended with "something changed" and
  copies itself (`io.waitKillable`), as the terminal's and inotify's do;
  a pipe's and an eventfd's are ended with their bytes. Once a benchmark
  shows the second look, the segment's data handed to the request
  (`MSG_PEEK`, `MSG_WAITALL`, `SO_RCVLOWAT` and the window a read opens
  are what make it more than a copy).
- [ ] **IO-4 A page cache's waiter woken only by what it waits for**: a
  thread waiting for a busy page, a request or a page's pins sleeps on
  one queue of the cache's, which every such change wakes
  (`pagecache.Env.busy`); a request's own queue (`io.Queue`) for each.
- [ ] **IO-5 NVMe commands a thread waits for on the completion core too**:
  the driver's waiting calls (`nvme.read`, `write`, `flush`, the admin
  commands, the requests the page cache cannot start) still sleep on a
  queue per command ID and watch their own time (`waitFor`, `stalled`);
  a request of their own ended by the interrupt, with the watchdog's
  timeouts, would leave one way.
- [ ] **IO-6 Threads of one epoll instance woken one at a time**: a change
  wakes every thread waiting in `epoll_wait` on it; Linux's waits are
  exclusive, and it wakes the next only if events are left.
- [ ] **IO-7 Edges as Linux reports them**: MyOS reports a few Linux does not
  (an edge-triggered watch on an epoll instance for a change below a
  level-triggered watch already on the ready list; an `EPOLLOUT`-only
  edge-triggered watch on a UDP socket for each datagram that comes).
  Harmless, not exact.
- [ ] **IO-8 Pipes writable to `poll` as Linux's are**: writable while one byte
  is free, but a write of up to a page (`PIPE_BUF`) needs room for all of
  it, so it can fail with `EAGAIN` while `poll` says writable (Linux's
  pipe has room in pages). For that, every read is an edge for an
  edge-triggered writer; Linux has one only for a read from a full pipe.
- [ ] **IO-9 Private mappings of a file on a disk share the cache's pages
  until written** (copy-on-write from the cache, as Linux): one copy of a
  library's pages for every process mapping it, and a page past a cut
  taken away (`SIGBUS`). Today each touched page is read into a page of
  the process's own, which stays readable after the file is cut short.
- [ ] **IO-10 Faults in a mapped file read ahead by file**, as `read` is: today
  a fault fills one page, and only the device's own look for sequences
  reads ahead (`pagecache_core.lookAhead`).
- [ ] **IO-11 A finer way to find a page's mappings** for write-back and
  reclaim than visiting every region of every mapper under one mutex
  (`filemap.zig`'s `mappers_lock`): a reverse map or an interval tree per
  object, once a benchmark of many mappers or large mappings shows it.
- [ ] **IO-12 Room kept for a page written through a mapping**, and its
  modification time set at that first write (Linux's `page_mkwrite`,
  which gives `SIGBUS` on a full volume): `write` keeps room since the
  writing side (2026-12-01), a mapping's write does not, so a full
  volume is found at its write-back (`ENOSPC` from `msync`, `fsync` and
  `close` then), and its time is that of the write-back.
- [ ] **IO-13 Room kept without the volume's mutex**: every `write` to a file
  on a disk takes it a moment to keep room (`myfsfs.keepRoom`,
  `fatfs.keepRoom`); a count of the volume's, as the finer locking of
  myfs comes ([locking](locking.md), the table of calls).
- [ ] **IO-14 The room a myfs page keeps, measured**: two blocks for each page
  written and not yet in the volume (`ROOM_PER_PAGE`), which is the
  worst case of the tree; on a volume nearly full each `write` then
  waits for a commit round before `ENOSPC` is sure. Count what the tree
  takes, if a program on a nearly full volume shows it.
- [ ] **IO-15 A write through a mapping wakes the committer**, as a `write`
  does: today the commit after it comes once the write-back thread has
  written the page (up to 35 seconds; `persistence.md`, "Mappings").
- [ ] **IO-16 An error of a FAT32 file told once to each open file**: FAT32's
  nodes of a file share one `fatfs.File`, so a failed write-back is told
  to every `close` after it, not once to each (as myfs's are).
- [ ] **IO-17 A ring interface for I/O**, if one is ever offered (the completion
  core is underneath): a few operations, no hidden worker threads, the
  same checks as the ordinary calls (io_uring's record: [beyond
  Linux](design-beyond-linux.md), section 3).

## Storage and filesystems

Next free id: FS-28

*Planned*

- [ ] **FS-1 Writing a large file as fast as Linux's ext4**: `native_seq_write`
  3.7 times Linux with one copy (72.8 µs a 64 KiB call against 19.7 µs)
  and 3.6 with four (235 µs against 65 µs), measured 2026-12-01 after the
  writing side ([development](development.md#storage-against-linux)).
  The profile of it alone (`tools/bench/results/storage-21c60bb-seq-write-profile.txt`):
  45% in `copyInDirty` at the page cache's one lock, 22% idle (the
  writer waiting for the write-back thread, the `fsync` for a syncer),
  12% the copy from the program, `crc32c` 2.6%; the lock met 3.9
  million times in the run, 2.7 s waited. Where to look: the writer
  takes the lock about three times a page (`getPage`, `markWritten`,
  `unpinAll`: once a call would do), and the write-back once a page and
  twice a block for the volume's copy of the data (myfs's file pages are
  copied again into the device's pages: write the file's page as the
  block, with no second copy); one object written back by one thread at
  `fsync` (several runs in flight); copy-on-write and the commit are not
  what it costs. Not moved by myfs's locks (2026-12-01): 4.03 with one
  copy, 3.81 with four. 2.98 with one after the cached reads
  (2026-12-02; most likely the index sized to the cache, the writer's
  lookups shorter: not profiled). The copy from the program could go
  straight into the pages as a read's does (`uaccess.copyToUserNoFault`
  the other way, a page that faults moved through a buffer at the system
  call), once the lock is not what it costs.
- [ ] **FS-2 myfs: many small files written at once; changes in parallel**:
  `native_create` 1.53/10.3/14.1 times Linux with 1/2/4 copies (2026-12-01,
  after myfs's locks; 1.34/9.8/18.9 before them, and 5.5 and 11.8 with
  2 and 4 before the writing side), `native_unlink` 1.05/1.85/3.28. A
  `write` keeps room and a `close` tells errors with no lock of the
  volume's now, and lookups run in parallel; what is left is that
  changes take turns (`Volume.change` and the tree alone: one
  copy-on-write tree, whose every change dirties its root;
  [filesystem](filesystem.md#locking-in-the-kernel)), and that a
  commit holds them across its two flushes: the profile of
  `native_create` with 4 copies is half idle. Two steps, each measured:
  a commit that lets changes into the next transaction once it has
  written the tree (the nodes it wrote are clean; a change after it
  copies them again, and the blocks it frees are the next commit's),
  so that only the writing of the tree is between two changes; then
  changes in parallel (a tree locked by node, taken from the root down
  and let go as a change goes, as btrfs's, or a transaction a change of
  one directory joins). Each file also has an object from its first
  `write`, the volume letting one of its 1024 go for each new one past
  that (written back by a syncer).

- [ ] **FS-3 A and B partitions for the system image**: boot from the one
  marked active; an update writes the other with `tools/mkerofs`'s image
  (checked: the superblock checksum and a digest of the whole image) and
  switches only when it is whole; the previous one kept to go back to.
  How the active one is marked, when a boot counts as good and who may
  update are decided here.
- [ ] **FS-4 EROFS: compressed files** (LZ4 first; the layouts
  `compressed_full` and `compressed_compact`, compressed tails and
  fragments), tested against `mkfs.erofs -z` images. Today a compressed
  inode is refused (`error.Compressed`, `ENOENT` through the VFS).
  Planned since 2026-12-07: the desktop ISO's seed is such an image in a
  live session ([programs](#programs-and-compatibility)).
- [ ] **FS-5 The state over the image as overlayfs has it**: a file of the
  image opened to be written copied to the state volume first (copy-up),
  and a name of the image taken away with a mark on the volume (a
  whiteout), so `unlink`, `rmdir` and `rename` of the image's names under
  `/etc` work (`fs/subtree.zig` refuses them with `EROFS` today; replacing
  a file by rename works). And partitions named by UUID as well as by
  label (`root=UUID=`).
  - Decided 2026-12-07: over the whole tree, `/usr` too, not `/etc`
    alone, so that a package manager on the running system writes its
    files to the state volume and the image stays read-only (chosen over
    a root on myfs and over a new image written to the other partition).
- [ ] **FS-6 A path walked once a system call.** With the cache of names
  (2026-12-01) a `stat` on myfs is 4.1 times Linux's (815 ns),
  `native_lookup` 4.1, `erofs_lookup` 3.1, and part of what is left is
  the VFS's own (in the profile of `erofs_lookup`, `vfs.resolve` is the
  largest part of the kernel's own time): `vfs.followLinksChecked` asks
  `readLink` of every part's path, each walked from the mount's root
  again (a path of k parts is k(k+1)/2 looks in the cache); every call
  into the VFS finds its mount by pinning every mount there is
  (`vfs.resolve`: an atomic on a line all CPUs share, for each). Walk a
  path once, a name after another, keeping where the walk is (Linux's
  `nameidata`), and find a mount without writing to it.
  - After myfs's locks (2026-12-01) a `stat` on myfs takes no lock of the
    volume's, and what is left with several copies is this: `native_stat`
    2.43/4.49/11.7 times Linux with 1/2/4 copies (498 ns, 2.53 µs with 4),
    `native_lookup` 2.70/4.11/12.2; in the profile of `native_stat` with
    4 copies `vfs.resolve` leads (every mount pinned, an atomic each on a
    line all CPUs share, for each of the paths a `stat` asks: `named`,
    then `statFile`).

*When needed*

- [ ] **FS-7 myfs's `fsync` as fast as ext4's**: `native_fsync_append` (512
  bytes appended and synced) 1.46–1.49 ms against ext4's 0.85–0.87 ms
  (1.7 times), and 2.9 ms against 1.9 ms with 4 threads (1.5 times;
  2026-12-01; on 2026-11-30 2.0–2.2 and 2.4–2.8 times). The time was the
  disk's on 2026-11-30 (not profiled again): a commit writes the data
  and the changed tree, flushes, writes the superblock and flushes
  again, and several threads' commits go one after another. To do: the commit's writes in flight together, the
  superblock with FUA instead of a second flush where the device has it,
  and commits of several threads joined (group commit). (myfs commits the
  whole volume and copies data on write; ext4 journals metadata only.)
- [ ] **FS-8 Where the tail of myfs's `create` comes from**: 97 µs on average
  with a 99th percentile of 22 µs, so a few take milliseconds (a commit
  every 8 MiB, or write-back, under the volume's lock; 2026-11-30).
  Smaller on 2026-12-01: 10.2–10.7 µs on average, 9.9–10.0 µs at the 99th
  percentile; `native_create` is 3.2–3.6 times ext4's with one copy.
- [ ] **FS-9 myfs's free-space bitmaps read as needed**, through the page
  cache, not whole into memory at mount (two bitmaps of a bit per block:
  2 × 3.2 MiB for 100 GiB).
- [ ] **FS-10 myfs: a block written merged with the extent after it too**, not
  only the one before (a file written backwards gets an extent per block).
- [ ] **FS-11 myfs: `fallocate` that reserves blocks** (today it makes the file
  longer, sparse), and `FALLOC_FL_PUNCH_HOLE`.
- [ ] **FS-12 `syncfs` of one filesystem**, returning its error (it is `sync`
  today, and returns 0).
- [ ] **FS-13 Access times on myfs** (`relatime`): reads do not change them.
- [ ] **FS-14 myfs, later, once it is right**: snapshots (nearly free with
  copy-on-write, through an interface of MyOS's own), clones (`FICLONE`,
  which .NET's `File.Copy` tries first), compression.
- [ ] **FS-15 EROFS: lookups without the volume's mutex.** The volume never
  changes, yet each call into it takes turns at one mutex: `erofs_lookup`
  is 6.6–7.5 times Linux with one copy and 73–84 times with 4
  (2026-12-01); 3.7 and 9.1 since the VFS's cache of names, which
  leaves one turn a lookup (`erofsfs.nodeOf`, reading the inode). Readers
  of an image need no lock against each other beyond the caches they
  share (`erofsfs.zig`).
- [ ] **FS-16 The filesystem in memory: a file found without a scan.**
  `ramfs` keeps its entries in one list by path and looks through it for
  every lookup; under the VFS's cache of names only a file's node is
  asked of it (`tmpfs.lookup`: no handle for `vfs.Fs.node_of`, as a
  file's place in memory may be freed). A table by name, or a handle
  that stays good (a number the file keeps), when a program has many
  files in `/tmp`.
- [ ] **FS-17 EROFS: read-ahead by file** (`filemap.Fs.ahead`, as myfs and
  FAT32 have): `erofs_seq_read_cold` is 4.1–4.3 times Linux (63 µs a
  64 KiB call against 15 µs; myfs's is 1.33) with only the device's own
  look for sequences (2026-12-01).
- [ ] **FS-18 EROFS: devices, FIFOs and sockets of an image through the VFS**
  (the reader reads them; the VFS has no nodes for them outside `/dev`),
  and `EIO` rather than `ENOENT` for a file of a damaged or compressed
  image.
- [ ] **FS-19 Mounted volumes in `/proc/mounts` and `/proc/self/mountinfo`**
  (FAT32's are missing; `statfs` reports them).
- [ ] **FS-20 `umount2` as Linux's**: `EBUSY` for a working directory or an open
  directory on the volume (only open files make it busy today), and
  `MNT_DETACH`.
- [ ] **FS-21 FAT32: `EIO` for read errors** through `sendfile`,
  `copy_file_range` and `execve`, and for a damaged directory (a lookup
  says `ENOENT`, a listing ends).
- [ ] **FS-22 FAT32: `MAP_SHARED` that may write** (`EACCES` today), through the
  page cache as myfs's (`filemap.zig`: an object per file in `fatfs.zig`'s
  `File`; its dirty pages written back before a FAT commit).
- [ ] **FS-23 FAT32: times**: a directory's change time kept when entries in it
  change, access dates on reads, directory times in `stat` (today as with
  `noatime`, and a directory keeps the time it was made).
- [ ] **FS-24 FAT32: names ending in a dot or a space** taken as Linux's `vfat`
  takes them (the dots and spaces dropped); refused with `EINVAL` today.
- [ ] **FS-25 FAT32's `fsync`**: `vfat_fsync_append` 1.33 ms against Linux's
  0.76 ms, 1.75 times, and 1.4–1.5 times with 4 threads (2026-12-01;
  1.5–1.6 on 2026-11-30, when the time was the disk's and write-back went
  a page at a time). Not profiled again.
- [ ] **FS-26 FAT32: a page not yet cached filled without the volume's lock
  held across the read from the disk** (`fatfs.objectRead`): random reads
  from the disk with 4 copies are 4.9–5.0 times Linux (1.1–1.3 with one;
  2026-12-01), each thread's miss waiting for the others'. With 4 copies
  `vfat_rand_write` is 2.0–2.5 times and `vfat_create` 1.65–1.72, every
  change taking the same lock. myfs's way (2026-12-01: its readers
  share a reader-writer lock, `sync/rwlock.zig`, and fill pages in
  parallel; 4 copies 1.65 times Linux from 5.0) would fit here.
- [ ] **FS-27 FAT32: a cached read without the volume's mutex**: every `read`
  takes it to find the file's object (`fatfs.readUser`, `objectFor`),
  so `vfat_rand_read` is 1.26 times Linux with one copy but 2.1–2.4
  with 2 and 4 (2026-12-02), where myfs's, whose open file holds its
  object (`myfsfs.objectThrough`), is 1.2–1.9. The object held by the
  node once found, as myfs does.

## Networking

Next free id: NET-19

*Planned*

- [ ] **NET-1 Per-core connection tables**: a connection's work on the CPU its
  program runs on, from the card's interrupt to the woken thread
  ([beyond Linux](design-beyond-linux.md), decision 2). Needs a virtio-net
  queue pair per CPU (`VIRTIO_NET_F_MQ`, the device's hash steering, an
  MSI-X vector and a receive thread per queue); then the listener of a
  `SO_REUSEPORT` group chosen by the CPU a connection comes in on (Linux's
  `SO_INCOMING_CPU`), and the table split by CPU. Over loopback a
  connection's segments are already taken in on the CPU that sent them.

*When needed*

- [ ] **NET-2 Segments found without the stack's lock**: `tcp_connect` still
  waits for it (5 million times in a run, 6.8 s), as every segment finds
  its connection under it. Locks per bucket of the hash (Linux's
  `ehash_locks`), or lookups without a lock, and the slots and TIME-WAIT
  list per CPU.
- [ ] **NET-3 A lock per UDP socket and per listener**, as per TCP connection:
  a datagram is queued, and a listener's queue changed, under the stack's
  lock today.
- [ ] **NET-4 TCP: `bind` to port 0 chooses a port at once** (it chooses at
  `listen` or `connect`; `getsockname` says 0 until then; Linux chooses at
  `bind`).
- [ ] **NET-5 TCP: challenge acknowledgments limited in rate** (RFC 5961,
  section 7; Linux's `tcp_challenge_ack_limit`); every unacceptable
  segment, reset or SYN on an open connection is answered now.
- [ ] **NET-6 TCP: a segment with a malformed option** (a length of nothing, an
  MSS of three bytes) is dropped whole; Linux stops reading the options
  there, or passes over the one option. Decide which, with what peers send.
- [ ] **NET-7 DHCP: the network told apart when the link comes back**: the
  renewal goes to the server of the lease, and on another network nobody
  answers and the old address stays until T1. Detect it as RFC 4436 does
  (an ARP probe of the old gateway) or ask with an INIT-REBOOT broadcast.
- [ ] **NET-8 A gateway set by hand outlives a renewal?** Today it is set back
  to the server's router at the next renewal (the lease is kept when only
  the gateway changes). Decide, as on Linux, where the DHCP client's
  routes are its own.
- [ ] **NET-9 virtio's `VIRTIO_F_EVENT_IDX` for the receive queue**: the
  no-interrupt flag is a hint a device may ignore; an event index says
  from which buffer on it wants to be told (Linux's driver negotiates it).
- [ ] **NET-10 ICMP "time exceeded"** when a datagram whose first fragment came is
  given up (RFC 1122, 3.3.2), as Linux does; and an echo request longer
  than a frame answered (the reply would be fragmented; dropped now).
- [ ] **NET-11 UDP: multicast, `SO_BROADCAST` that is checked, `connect(AF_UNSPEC)`**
  to give a datagram socket's peer up.
- [ ] **NET-12 Control messages on a datagram socket**: `IP_PKTINFO`'s
  `ipi_ifindex` on a `sendmsg` is checked, not followed (one card, one
  route); `IP_TTL`, `IP_TOS`, `SO_MARK`, `SCM_TXTIME` are `EINVAL`.
- [ ] **NET-13 `SO_LINGER` with a time everywhere Linux waits**: only `close`
  waits today; not `dup2`/`dup3` over the last descriptor, nor `execve`
  closing it (`O_CLOEXEC`), nor a thread whose call on the socket ends
  after the `close` (Linux: whoever lets go of it last).
- [ ] **NET-14 Unix-domain sockets, what is left**: the backlog of a listener
  (a fixed 16), credentials passed (`SCM_CREDENTIALS`, `SO_PASSCRED`),
  `SOCK_SEQPACKET`, a socket's `d_type` in a listing (checked for `stat`
  only); more than 32 descriptors in one message (Linux: 253), descriptors
  with more than 64 KiB of a stream in one call, and given to a read that
  only looks (`MSG_PEEK`); a socket passed into its own queue and then
  closed is never freed (Linux collects such rings: `unix_gc`).
- [ ] **NET-15 Names**: `/etc/resolv.conf` is not in a listing of `/etc` (it is
  made when opened); `/etc/gai.conf` in the image; a name looked up
  through QEMU's name server and the host's (needs the network outside);
  Go's own resolver and .NET's `Dns` class tried; `search` and `domain`
  lines from DHCP's options.
- [ ] **NET-16 Interfaces through `ioctl`, what is left**: `SIOCGIFCONF`,
  `SIOCETHTOOL` (.NET asks the speed; `ENOTTY` now), and the setting ones
  (`SIOCSIFADDR`, `SIOCSIFNETMASK`, `SIOCSIFFLAGS`, `SIOCADDRT`,
  `SIOCDELRT`) with route netlink's rule.
- [ ] **NET-17 Route netlink, what the stack cannot hold yet**: a second address
  on the card (`EBUSY`), routes to other networks and a table of them
  (`EOPNOTSUPP`), a route's metric (`RTA_PRIORITY` taken, not kept),
  changing a link (`RTM_NEWLINK`/`RTM_SETLINK`: `ip link set up`, the
  MTU), neighbours (`RTM_GETNEIGH`), IPv6, counters per interface
  (`IFLA_STATS64`: glibc's `ifa_data` is null).
- [ ] **NET-18 Netlink between programs** (a message to another socket's port, to
  a group) and other netlink families (`NETLINK_KOBJECT_UEVENT`,
  `NETLINK_AUDIT`, ...): `ECONNREFUSED`, `EPERM` and `EPROTONOSUPPORT` now.

## Memory and scheduling

Next free id: MEM-9

*When needed*

- [ ] **MEM-1 TSC-deadline mode's errata and a way to refuse it**: Linux turns
  the mode off on some Intel server CPUs with old microcode (Haswell-X,
  Broadwell-X, Skylake-X: `apic_check_deadline_errata`) and has
  `lapic=notscdeadline`; MyOS trusts CPUID. A list of the same, and a
  kernel option to force count mode, once MyOS runs on such hardware.
- [ ] **MEM-2 The clock watched after bring-up**: the TSCs are checked as each
  CPU comes up, and KVM's word that it keeps them in step
  (`PVCLOCK_TSC_STABLE_BIT`) is read then (2026-12-01); nothing looks
  again. Linux's clocksource watchdog compares the TSC with the HPET
  every half second and leaves it when they part, and follows KVM's
  flag. When the clocks case's check 3 fails again (it prints how far
  the time went back and on which CPUs) or MyOS runs on machines whose
  TSCs drift: such a watch, and a way to leave the TSC while programs
  read it through the vDSO (`clock.disableTsc` is safe only before any
  has).
- [ ] **MEM-3 Faults, `mmap` and `munmap` of one process under finer locks**
  than one per address space (a lock per region, or per page table as
  CortenMM has: [research](research.md)). After 2026-11-30 the lock's
  waits at 8 CPUs are 1.8 s in a whole run, most in `mmap_churn`, where
  every call of every thread takes it (0.45 of Linux's time anyway).
  `mprotect`, `mremap`, `MAP_FIXED` over a mapping and a shrinking `brk`
  still flush under it.
- [ ] **MEM-4 Fewer TLB flushes for `madvise(MADV_DONTNEED)`**: 1.3–1.6 times
  Linux's time with 8 threads (2026-11-30; the address-space lock no
  longer in it), and `mmap_churn` with 2 threads at 4 CPUs. Each call
  interrupts the other CPUs that run the process, and a range of 2 MiB
  pages is flushed whole (more than 32 pages: CR3 loaded again) where an
  `invlpg` per 2 MiB page would do. Candidates: flushes by 2 MiB stride,
  AMD's INVLPGB where the CPU has it ([research](research.md)).
- [ ] **MEM-5 2 MiB pages shared copy-on-write by `fork`** (copied as 512 small
  pages now).
- [ ] **MEM-6 The scheduler lock split per CPU** if a benchmark with more than
  8 CPUs shows it (measured 2026-11-28 on 8: 0.03 % of the CPU time
  waited).
- [ ] **MEM-7 Profile and remove the hot spots the benchmarks show.** A sampling
  profiler is in kernels built with `-Dbench` (`profile.zig`,
  `/proc/profile`; `tools/bench/run.sh --only NAME --myos-only` profiles
  one benchmark).
- [ ] **MEM-8 Known slow paths**, to measure first and fix where a benchmark says
  so:
  - `read`/`write` of files in memory bounce every 256 bytes through a
    kernel stack buffer, and `write` goes through the formatter as well.
  - Spawning a program copies the whole file to the heap and then into
    pages, although the initrd is already in memory (Debug builds: about
    1.1 MiB per spawn, debug info included).
  - `print` keeps interrupts off while it writes to the polled serial
    port: about 22 ms for 256 bytes at 115200 baud, more than two ticks.
  - The kernel heap's blocks over 2 KiB, and its slabs, come from a
    first-fit list, linear in the number of free chunks (size classes are
    in front for small blocks).
  - A heap block freed on another CPU goes to that CPU's cache, not back
    to the one it came from (snmalloc returns them to their owner in
    batches).
  - The kernel heap never gives pages back to the page allocator: memory
    it grew by for one large allocation stays with it.
  - The page allocator scans its bitmap when a CPU's cache needs filling
    (a word at a time).
  - `vmm.unmap` scans whole page tables (512 entries a level) to see
    whether they became empty; a count per table would avoid it.
  - Every switch between two processes reloads CR3 without PCID and
    flushes the user TLB entries. Measured 2026-11-28 and left (see
    [decisions](decisions.md)): PCID needs a flush generation per address
    space and a tag cache per CPU, for a gain that has to show in a
    workload of many processes on few CPUs first.

## Views, rights and profiles

Next free id: VIEW-12

*Planned* (with the desktop's groundwork; [beyond Linux](design-beyond-linux.md), decision 1)

- [ ] **VIEW-1 Profiles applied from outside**: a short declaration of a view,
  rights, limits, the network grant (`myos_net`: set by the process itself
  until then) and the abstract names it may bind (`myos_names`), which the
  launcher applies at `execve` (pledge's vocabulary), with ready ones for
  ".NET app", "Go server" and "command". A graphical program is started
  through one.
  - Decided 2026-12-01 ([research](research.md#graphics-and-the-desktop)):
    also a "graphical app" profile (one Wayland connection, made and
    tagged by the launcher through `security-context-v1`; a render node
    only if the GPU is granted; no input devices) and a "compositor"
    profile (the primary DRM node and the input devices; no network).
- [ ] **VIEW-2 Rights taken back from a running process**: a right on a
  descriptor that the one who gave it can revoke, so a compositor's
  display and input devices can be taken away at a seat switch (Linux:
  DRM master dropped, `EVIOCREVOKE`), and a grant withdrawn generally.
- [ ] **VIEW-3 Linux's self-sandboxing calls onto views and rights**, for
  programs that confine themselves: Landlock (`landlock_create_ruleset`
  and the rest) onto views, seccomp filters onto rights. Denials are clean
  errors, never `SIGSYS` unless the filter asks for it.
- [ ] **VIEW-4 Views that move as well as hide**: a directory shown at another
  path, or as `/` (`chroot`, `pivot_root`, a container's root), and a
  filesystem mounted into one view only; paths shown back to the process
  (`getcwd`, `/proc/self/exe`, `/proc/self/maps`) in its view's terms; with
  them `chroot` itself.
  - Decided 2026-11-30: all of it, built together with the profiles,
    which are what will use it.
  - Looked at 2026-11-30, not built: what Linux programs call (`chroot`,
    `pivot_root`, `mount` with `MS_BIND`) and what they then see (`..` at
    the root stays there, symbolic links read from the new root, `getcwd`
    and `/proc` links of what lies outside said as Linux says them) are
    Linux's ABI and settled. Every place that shows a path
    back (`getcwd`, `/proc/<pid>/{cwd,exe,root,fd,maps,mountinfo}`,
    `readlink`, inotify, a socket's name) changes with it; one translation
    in `view.zig` both ways, tested on the host, keeps them agreeing.
  - Decided 2026-12-07, what programs and launchers see: (1) a launcher
    composes a view that moves both ways, each only narrowing: a MyOS
    call taking pairs (path shown, path it is), for launchers and
    profiles, and Linux's calls acting on the caller's view only (as an
    unshared mount namespace); (2) the Linux calls keep Linux's `EPERM`
    without an effective user 0 (`CAP_SYS_CHROOT`, `CAP_SYS_ADMIN`:
    programs check it), and the MyOS call narrows for anyone; (3) a
    process in a view may mount into it only the devices the view was
    given (they are in `/dev` since 0.1).
- [ ] **VIEW-5 Mounts into per-process views**: mounts are global today, so
  `mount` is only for processes without a view. Decided 2026-11-30: with
  the views that move.
- [ ] **VIEW-6 Who may change the machine's network**: now Linux's effective user
  0 on both the socket's opener and the sender, and the network grant's
  `CONFIGURE` rule for a process that has a grant. Options: keep both
  (Linux's rule for programs that check for root, the grant to confine);
  the grant alone (the identity is the profile; a process with no grant
  could then change everything); or a right of a profile apart from the
  grant. And whether a confined process sees every interface and address
  in the dumps, or only those its grant reaches. Decided 2026-11-30: the
  rule stays until the profiles, which settle it.
- [ ] **VIEW-7 `chown` to a user or group a view does not list**: allowed today
  (giving a file away takes no identity, and permissions are not
  enforced). Decide with the enforcement of permissions below:
  recommended `EPERM` then, so a bound server cannot make files that look
  like another user's.
- [ ] **VIEW-8 Who may install**: `apt` and `dpkg` change the whole system, the
  person at the desktop is not user 0, and MyOS has no setuid programs,
  so `sudo`, `su` and polkit's `pkexec` as Debian ships them do nothing.
  Decide and build the way in: a right of a profile ("installer") that a
  stand-in for `sudo` asks for, with a prompt the compositor draws; or
  setuid after all. With the profiles.

*When needed*

- [ ] **VIEW-9 Permissions enforced between processes**, once there is a reason
  (several people or services on one machine): on top of the identities,
  never in place of views and rights.
- [ ] **VIEW-10 Memory divided between unrelated programs**: accounting per view or
  profile (there are no users in the kernel) or per group of processes,
  with a share each cannot exceed. The per-process limits bound one
  program and what it starts; they do not stop it from using up memory
  other programs need.
- [ ] **VIEW-11 A process charged for the kernel memory it causes** beyond its
  pages: its process and thread structures, saved x87/SSE/AVX state,
  open-file records, pipe and socket buffers.

## Hardening

Next free id: HARD-7

*Planned*

- [ ] **HARD-1 Spectre beyond bounds-check bypass**: branch target injection
  (retpolines or IBRS, IBPB on process switch, STIBP), return stack
  underflow and the newer ones, decided per CPU from its capability bits
  as for Meltdown. First step, cheap: enhanced IBRS (Intel) or AutoIBRS
  (AMD) at boot where the CPU has it; check the details first (the note in
  [research](research.md) was written from memory).
- [ ] **HARD-2 LASS where the CPU has it** (linear address space separation): one
  CR4 bit that makes ring 3 accesses to kernel addresses fault before the
  page walk, closing timing probes of the kernel's layout that KASLR alone
  does not. It reuses `user_copy`'s `stac`/`clac` section. Needs a CPU
  model in QEMU that has it to test ([research](research.md#linear-address-space-separation-lass)).
- [ ] **HARD-3 The kernel's fixed regions at random addresses** as well as its
  image: the direct map of physical memory, the heap, the kernel stacks
  and the device window. A leaked pointer into one of them is as good as
  before KASLR.

*When needed, or waiting for something*

- [ ] **HARD-4 Stack protectors in the kernel**, and a crash scenario showing a
  smashed kernel stack detected. The compiler puts a canary between a
  function's locals and its return address and checks it on return.
  - Waiting for Zig: 0.17 refuses `-fstack-protector` for a target without
    a C library ("enabling stack protection requires libc"). Try again
    whenever the Zig version is raised.
  - Ready: the canary from `src/kernel/random.zig`; the compiler's runtime
    provides `__stack_chk_guard` and `__stack_chk_fail`. So it is the
    build option, setting the canary early in boot, and one scenario.
- [ ] **HARD-5 A FRED entry path** beside the IDT and `syscall` one, once QEMU can
  emulate FRED in CI: entry and return that cannot be caught half-done,
  replacing `swapgs`, the emergency stacks and `sysretq`
  ([research](research.md)).
- [ ] **HARD-6 Kernel page-table isolation after all?** So that CPUs affected by
  Meltdown can run untrusted programs (they are refused at boot today:
  [decisions](decisions.md)).

## Programs and compatibility

Next free id: PROG-9

*Planned*

- [ ] **PROG-1 `dpkg` and `apt` on a running MyOS**: Debian's own package
  manager, unmodified, installing onto the state volume through the
  state laid over the whole tree
  ([storage](#storage-and-filesystems)), so a program is installed as on
  Debian (`apt install`) and a vendor's `.deb` repository can be added.
  The first tree made on the build host (`mmdebstrap`, pinned through
  `snapshot.debian.org`) and put on the state volume; `apt` runs on MyOS
  from then on. What it asks of the kernel is fixed as it shows: the
  essential set its scripts assume (`dash`, `coreutils`, `perl-base`,
  `tar`), the helpers it forks and their pipes, its locks (`fcntl`), the
  user `_apt` it downloads as, its HTTPS method and signature check; a
  `policy-rc.d` that starts no service. Needs the state over the whole
  tree; not `chroot`, which `dpkg` calls only when given another root.
  `tools/add-glibc`'s list goes when the tree replaces it.
  - Its first case is the real `curl` (decided 2026-12-07, in place of
    a task of its own that fetched it by hand): `apt install curl`,
    then tested against the host's server, over TLS too, with the CA
    certificates the package brings; then `app/bin/curl.zig` (HTTP/1.0
    GETs, no TLS) goes. Decide then whether `ping` and `nc` go the same
    way (`iputils-ping`, `netcat-openbsd`) or stay as tools an image
    without a C library still has.
  - Decided 2026-12-07: as early as it can be, so that fetching,
    installing and running real packages is what tests the system: the
    state over the whole tree first, then this as user 0 (who may
    install comes with the profiles), then the minimal ISO.
  - Decided 2026-12-07: Debian is the one source of packages, for the
    desktop too (weighed against Arch with the AUR, which needs a
    toolchain, `fakeroot` and `sudo` on MyOS and follows no release, and
    against a tree for each of several sources). The base is the tree
    on the state volume, so another can take its place later.
  - Decided 2026-12-07: the image holds nothing from Debian (the
    kernel, the drivers and MyOS's static programs only), so an image
    updated through A and B never leaves installed packages on a C
    library it replaced. Debian's first tree comes as a seed beside the
    image on the ISO: a list of packages made into one archive at build
    time, unpacked onto the state volume at the first boot, `apt` owning
    every file of it from then on, `libc6` too.
  - Decided 2026-12-07: two ISOs from one build, differing in the seed
    alone. *Minimal*: the smallest tree `apt` runs in, and the person
    brings in the rest. *Desktop*: the compositor, a terminal, fonts,
    Mesa and the session's parts as well, booting into a window (and
    what CI's desktop cases run on); made once sway or labwc runs.
  - Without a disk, and for the desktop's seed in a live session: the
    seed mounted read-only as a compressed EROFS layer with the changes
    in memory, copied to the state volume only when installed (needs
    EROFS's compressed files). Measure both seeds' sizes here.

*When needed*

- [ ] **PROG-2 Pseudo-terminals, what is left**: packet mode (`TIOCPKT`, which
  some terminal multiplexers and `ssh` servers use), flow control by
  Ctrl+S and Ctrl+Q (`IXON`), `VMIN` and `VTIME` other than one character
  and no timeout, the other control characters (`VWERASE`, `VLNEXT`,
  `VREPRINT`) and `ECHOCTL`'s other keys, `TOSTOP`, and a slave's read of
  a line longer than 256 bytes in one call (it is given in pieces of 256,
  the kernel's buffer: `syscall.ptyRead`). And `/proc/self/fd/<n>` as
  links, which glibc's `ttyname` reads first (it finds a pseudo-terminal
  by looking through `/dev/pts` meanwhile).
- [ ] **PROG-3 `ping` as the real one** (if it stays MyOS's own): goes on until
  interrupted when no count is given (now four), errors that come back
  for a request (ICMP unreachable, time exceeded) shown, `connect` and
  `bind` on the echo socket. And `nc -u` for UDP.
- [ ] **PROG-4 Other processes' threads**: `tgkill`, `rt_tgsigqueueinfo` and the
  `sched_*` calls on a thread of another process, as Linux allows (today
  `ESRCH`: `syscall.zig`, `schedTarget`, `sysTgkill`), within what the
  caller's view lets it see.
- [ ] **PROG-5 pidfds**: `pidfd_open`, `pidfd_send_signal`, `waitid(P_PIDFD)`
  and `CLONE_PIDFD`, when a runtime asks (systemd-style supervisors,
  newer glibc's `posix_spawn`).
- [ ] **PROG-6 Unix-domain autobind**: `bind` with only the family gives an
  abstract name of the kernel's choosing, as Linux does (today `EINVAL`).

*Ideas, not plans* (the native ABI is Linux's, and there is one of it)

- [ ] **PROG-7 A second syscall ABI**: each process carries an ABI tag and the
  dispatcher (`src/kernel/syscall.zig`) picks the table from it, with the
  numbers in a sibling of `src/abi/linux.zig`; the entry path is already
  independent of the ABI. FreeBSD's Linux emulation and WSL1 work so.
- [ ] **PROG-8 Windows programs**: Windows's stable interface is its DLLs
  (`ntdll`, `kernel32`), not its syscall numbers, so this is a PE loader
  plus user-space implementations of those DLLs on the native ABI (what
  Wine does). Not needed for .NET, which runs as a linux-musl build.

## Hardware and platform

Next free id: HW-10

*Planned* (the first boot on a real machine; decided 2026-12-01)

- [ ] **HW-1 A Realtek RTL8125**: the test machine's own 2.5 GbE card (Linux's
  `r8169` drives it), under the same interface as virtio-net and the
  e1000e (`netdev`), as a binary of its own through the driver
  interface; QEMU does not emulate it, so it is tried on the machine
  itself. Its Wi-Fi is the task below.
- [ ] **HW-2 A first boot on a real machine**: the system from Limine's
  entry in memory (no partition of its own, no disk written), on a CPU not
  affected by Meltdown; what it finds, what fails, written down, and a
  task for each. Needs the tasks above. Then CPU feature discovery
  checked on it.
- [ ] **HW-3 Wi-Fi**: a machine with no cable must reach the network, or it
  can install nothing. Decided 2026-12-07: planned (it was not). Three
  parts, a stack of their own: the 802.11 layer (stations first:
  scanning, authentication and association, the 4-way handshake's keys,
  CCMP and GCMP, rate control, power save); Linux's `nl80211` over
  netlink, so `iwd` or `wpa_supplicant` run unmodified and do WPA2 and
  WPA3; and a first driver with its firmware loaded from the tree, the
  test machine's Realtek RTL8922AE (Wi-Fi 7; Linux's `rtw89`), under the
  driver interface as a binary of its own. Research first, into
  [research](research.md): how much of 802.11 the card's firmware does
  itself, what of `nl80211` `iwd` needs, whether QEMU can test any of
  it in CI (Linux has `mac80211_hwsim`; a virtual radio of MyOS's own
  under the same layer), the regulatory domain, and whether the driver
  is in the kernel or a process as the GPU's will be.
  - Decided 2026-12-07: after the first compositor runs (the minimal
    ISO and the first desktop come first, in QEMU and on machines with
    a cable), and before the desktop ISO is given out for laptops.

*When needed*

- [ ] **HW-4 virtio-net and NVMe as binaries of their own**: both are read
  by the in-kernel tests (`tests/kernel/helpers.zig`: statistics, the
  receive thread, the held doorbell), so the driver interface needs a
  way to ask a driver for those first; NVMe also its per-CPU queues
  and block completions.
- [ ] **HW-5 The loader picks up every driver in the initrd**: rather than
  `main.zig` naming each driver image, the loader enumerates the driver
  images in the initrd (`drivers/*.elf`) and loads each one -- checking
  its descriptor, the interface version and the W^X rules, and refusing
  what does not fit -- so adding a driver is putting its image in the
  folder and nothing more. The e1000e is the first; virtio-net, NVMe
  and the RTL8125 join it as binaries of their own.
- [ ] **HW-6 Driver frames named in backtraces**: a loaded driver's symbols
  beside the kernel's (`src/kernel/debug/symbols.zig`), and the stack
  frame check over driver binaries.
- [ ] **HW-7 A restart seen coming back**: the `reboot` scenario ends the
  machine on the reset request (QEMU runs with `-no-reboot`); a scenario
  without it, with a marker file written before the restart and read
  after, would show the machine come back -- and prove the sync the
  reboot path makes.
- [ ] **HW-8 SATA disks (AHCI)** and USB storage: NVMe is the only storage
  driver.
- [ ] **HW-9 NUMA**: nodes told apart (ACPI's SRAT), memory given from the
  CPU's own node, and `/sys/devices/system/node` saying so (today one
  node with everything: `procfs.zig`). When a machine with several nodes
  is a target.

## Testing, CI and observability

Next free id: TEST-7

*When needed*

- [ ] **TEST-1 Kernel cases that count every timer of the kernel**: `kernelStress`
  (check 7) and `timerChecks` (checks 1, 7, 13, 15, 17) compare
  `timer.pending()` with an earlier count, so another part's timer that
  comes or goes meanwhile fails them, as it failed the wait-queue case
  (fixed 2026-12-01 with `timer.pendingOf`). Count only their own timers
  the same way.
- [ ] **TEST-2 What `check-frames` cannot see**: a function reached only through a
  pointer in a data table, and assembly that moves RSP by a computed
  amount. Or build with stack probes (`stack_check`), the fallback if a
  function ever needs a larger frame.
- [ ] **TEST-3 A syscall fuzzer steered by kernel coverage** (the fixed-sequence
  fuzzer stays in CI). Needs coverage instrumentation in the kernel and a
  way to get it out to the fuzzer.
- [ ] **TEST-4 Linux's own packetdrill scripts** (`tools/testing/selftests/net/packetdrill`,
  and packetdrill's `gtests`; GPLv2, fetched by hand and kept outside the
  repository) played once through `tests/host/tcp_script.zig`: which pass,
  which need the runner extended (blocking calls on threads, Python in
  `%{ }%`, sysctls, more than one connection), and where MyOS differs;
  what is worth keeping becomes scripts of MyOS's own.
- [ ] **TEST-5 The ASP.NET Core case run twice and its memory compared**, as the
  other server cases are, once the .NET runtime starts faster under
  emulation or the watchdog is per case.
- [ ] **TEST-6 CPU and memory usage statistics, scheduler tracing and kernel
  profiling** beyond `/proc/syscalls`, `/proc/lockstat`, `schedstat` and
  the `-Dbench` profiler.

---

## Desktop

Next free id: DESK-23

As decided on 2026-12-01 ([research](research.md#graphics-and-the-desktop)):
Wayland is the only display protocol, MyOS's own programs included;
Debian's compositors run first, unmodified, and a compositor of MyOS's own
in Zig follows; QEMU's virtio-gpu is driven in the kernel and real GPUs
by drivers that are processes; NVIDIA's (Turing on) is the first real
GPU. Not goals for now: KDE Plasma and GNOME as desktops (their
programs run as programs), X11 window managers (X11 programs run through
Xwayland).

**Done when:** several user programs show windows and are used through
them, and a graphical terminal runs.

*Groundwork* (with the profiles)

- [ ] **DESK-1 The framebuffer mapped write-combining** (through the PAT), not
  with ordinary caching: the usual setting, and much faster for drawing
  ([research](research.md)).
- [ ] **DESK-2 A KMS core with Linux's uAPI**: `/dev/dri/card0` with DRM master,
  atomic commits and the legacy calls libdrm still uses, dumb buffers,
  `dma-buf` export, `/sys/class/drm`. Its first device the firmware's
  framebuffer (as Linux's `simpledrm`); the kernel still draws a panic
  over whatever the compositor showed. Tested by a program that sets a
  mode and draws, the screen (QEMU's `screendump`) compared with
  reference images.
- [ ] **DESK-3 Input devices as evdev**: `/dev/input/event*` with the `EVIOC*`
  calls libinput uses, `/sys/class/input`; virtio-input first (a
  keyboard and a tablet), a PS/2 mouse beside the keyboard. Tested with
  events injected through QEMU's monitor.

*A first desktop, without a GPU*

- [ ] **DESK-4 The seat and the devices found**: `seatd` and `libudev-zero`,
  unmodified, the devices given to the compositor through its profile,
  and devices coming and going announced as Linux does (a
  `NETLINK_KOBJECT_UEVENT` socket, the `uevent` files).
- [ ] **DESK-5 Debian's graphical packages installed** as the C library is
  (`tools/add-glibc/`: pinned by checksum, outside the repository):
  wlroots, sway or labwc, River, foot, fontconfig and fonts.
- [ ] **DESK-6 sway or labwc running** with foot in it, on the KMS core and
  evdev, rendering with pixman. Tested by a scripted Wayland client and
  `screendump`.
- [ ] **DESK-7 Xwayland** for X11 programs, under Debian's compositors.
- [ ] **DESK-8 D-Bus**, unmodified, when the first program asks for it.

*The session and sound*

- [ ] **DESK-9 A session set up at login**: a login step, `XDG_RUNTIME_DIR`
  (`/run/user/<uid>`, made and removed with the session), the
  environment a compositor and its programs expect, and the `logind`
  interface on D-Bus that programs ask (`org.freedesktop.login1`):
  Debian's `elogind` unmodified if it runs, with `seatd` beside it or in
  its place.
- [ ] **DESK-10 A session's services started**: Debian's packages ship systemd
  user units (PipeWire, the portals) and nothing on MyOS reads them.
  Decide what starts them (init reading the units' few keys, a list in
  the session's profile, or D-Bus activation alone) and build it.
- [ ] **DESK-11 xdg-desktop-portal** with a backend: the D-Bus interface
  programs call for a file chooser, settings, screenshots and screen
  sharing; the chooser behind it is the powerbox below.
- [ ] **DESK-12 Sound**: a sound device behind ALSA's uAPI (`/dev/snd`, the PCM
  and control calls PipeWire uses), virtio-snd first, then Intel HDA and
  USB audio for a real machine; PipeWire and WirePlumber unmodified on
  it. Tested by a program that plays and QEMU's recording of it.
- [ ] **DESK-13 The network set from the desktop**: what a panel and programs ask
  about the network over D-Bus (NetworkManager's interface, or a
  smaller service that answers it), over the stack's own netlink.

*The GPU*

- [ ] **DESK-14 virtio-gpu, the display**: its 2D side under the KMS core, with
  several outputs, a size that follows QEMU's window, EDID and hotplug.
- [ ] **DESK-15 Mesa's CPU renderers for clients** (llvmpipe, lavapipe): GTK4
  programs and Ghostty. Find out whether Ghostty's `dma-buf`s need a
  kernel device (Linux's `udmabuf`).
- [ ] **DESK-16 virtio-gpu, the 3D side**: Linux's `virtgpu` uAPI (about a dozen
  ioctls), GEM handles, `dma-buf`, sync objects and `sync_file`s
  (explicit sync first; the implicit side only as far as Mesa needs it),
  so Mesa's virgl, Venus (and Zink on it) and DRM native contexts run
  unmodified. Find out whether CI can test it without a GPU
  (virglrenderer on the host's lavapipe).
- [ ] **DESK-17 Devices served by processes**: a process given a device's MMIO
  and interrupts, its DMA confined by the IOMMU (VT-d first, which QEMU
  emulates; AMD-Vi), and the ioctls on its device node forwarded to it,
  so programs still see Linux's uAPI. For real GPUs first, and any driver
  after.
- [ ] **DESK-18 NVIDIA's GPUs from Turing (RTX 20) on**, as such a process: a thin
  driver over the GSP firmware (as Linux's Nova; Haiku's port of NVIDIA's
  open kernel module is the other reference), Mesa's NVK on top. Needs a
  machine with such a card to test on.
- [ ] **DESK-19 GPU memory charged to the process** that made it, and a GPU hang
  reset for the context that caused it.

*MyOS's own compositor*

- [ ] **DESK-20 A compositor of MyOS's own in Zig**, the default once it is
  ready: Wayland to programs, `river-window-management-v1` to window
  managers (River's run on it), Xwayland, its rendering tested on the
  host against reference images. It refuses what a program's profile does
  not allow (screen capture, global grabs, virtual input, surfaces over
  everything) and draws a mark no client can on prompts and the chooser.
- [ ] **DESK-21 The file chooser as a powerbox**: a trusted chooser that adds the
  chosen file to the program's view, through a right only it holds ("add
  to another process's view").
- [ ] **DESK-22 A launcher, and a simple editor or file viewer**, as the desktop's
  first programs of MyOS's own.
---

## Development rules

- Small, independently testable changes; a task is done when its tests
  are ([testing](testing.md)).
- A regression test with every subsystem and every fix of a bug.
- x86-64-specific code apart from architecture-neutral interfaces
  (`src/arch/x86_64/`).
- Explicit errors over panics for failures that can be recovered from.
- Never trust pointers, addresses, lengths or executable contents from
  user space.
- Disposable QEMU disk images for storage development.
- The documentation changed with the APIs and invariants it describes.
- A task meant to make something faster, or one that changes a path a
  benchmark covers (the I/O core, the page cache, the filesystems, the
  scheduler, the network stack, locks), is measured before and after with
  `tools/bench/run.sh --save` on an idle machine: the numbers go into
  [development](development.md#measured-against-linux) and the PR, and
  what got worse by more than 10 % is explained or is a task (decided
  2026-12-01).
