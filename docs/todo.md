# Roadmap

Open work only, and the only document with tasks: the others say how
things are today, or describe a target and say so. What is built, and
how, is in the [architecture](architecture.md) and the documents it
links; why it is as it is, in [decisions](decisions.md). Version 0.1 (2026-12-01) finished the
milestones up to then; the roadmap as it stood, with every finished task
and its notes, is this file at the tag `v0.1.0`
(`git show v0.1.0:docs/todo.md`), which is where the old milestone numbers
(2.9, 11.4, 12.0, ...) in commits and code comments point. Version 0.2
(2026-12-09): the ISO is MyOS alone and installs it onto a disk, Debian
installs from its prompt, and Debian's packages install and run. Version
0.3 (2026-12-14): Linux's users, permissions and capabilities are
enforced, every view has a mount table, and the display and input are
there for a desktop to be built on.

## Next

The order of the work that has one, first at the top. A line names a
step and, in parentheses, the tasks it is made of by their ids; the tasks
themselves are in their areas. Every planned task is named here: one
with no place in the order is not planned, and stands under *When
needed*.

- The GPU: a real one served by a process, whose rights can be taken back (DESK-80, DESK-18)
- Wi-Fi: the card, with me at it (HW-3)
- **Version 0.4: a stable desktop: sway, a GPU, Wi-Fi and niri, with programs confined by profiles.**
- Where MyOS is only slower or smaller: a read from the disk and a write of a large file as fast as ext4, and more than 32 mounts (IO-23, FS-1, IO-21, IO-22, FS-167, FS-96)
- What other ordinary programs meet: a pipe as large as Linux's, more processes, threads under `/proc`, and three programs that wait for ever (IO-25, MEM-23, PROG-54, PROG-53, PROG-52)
- Changes in myfs side by side (FS-106)
- What the measurements showed: the walk and `stat` cheaper, the image answering `stat` from memory, a connection found without the stack's lock, the scheduler's lock under servers, the storage set with several threads under the preempt window (FS-172, FS-173, NET-1, MEM-6, MEM-32)
- A file is an object, not its path, for what it makes right, not for speed (FS-52, FS-150, FS-135, FS-136, FS-122, FS-113)
- What a Debian userland makes dear: installs as fast as on ext4, and names and listings as fast (FS-57, FS-105)
- The disks people have (HW-8)
- The desktop ISO (PROG-11)
- A and B partitions for the system image (FS-3)
- Hardening (HARD-6, HARD-1, HARD-2, HARD-3)
- **Version 0.5: where MyOS was only slower, smaller or missing hardware, made good, and hardened.**
- Decide where programs come from once Debian is gone, and who may change the system (PROG-60, VIEW-8, PROG-62)
- **Version 0.6: programs from MyOS's own packages, Debian gone.**
- MyOS's own compositor, in place of niri (DESK-20, DESK-21, DESK-22, DESK-43)
- **Version 0.7: MyOS its own: its own compositor, and no other system underneath.**

Beside these, whenever I am at the test machine: the test
machine's network card, then the first boot on it, then MyOS
installed beside another system (HW-1, HW-2, HW-14).

## How this file is kept

- **By area, not by milestone.** A task sits under the part of the system
  it changes. The order of the work is [Next](#next) and nowhere else: a
  list of steps naming tasks by id, so a task is written in one place
  only. A finished item is taken out of its area and out of Next.
- **Every task has an id**: its area's letters and a number (`FS-5`),
  at the head of its title. An id is a name and says nothing of order or
  weight. It is never changed and never given again: a new task takes
  its area's *Next free id*, written under the area's heading, and that
  line goes up by one. A task that moves between Planned and When needed
  keeps its id; one that moves to another area keeps it too. Commits
  and pull requests may name a task by its id; code comments and the
  other documents do not.
- **Two kinds of task in each area.** *Planned*: decided, to be done,
  and placed in Next.
  *When needed*: known and written down, but done only
  when a program, a benchmark or a bug asks for it (corners of exactness
  with Linux that no program has met, features nothing uses yet, speed
  already within about twice Linux's). One that turns out to be needed
  moves to Planned.
- **One task, one entry**: a bold title, then what is to be done and
  why, and where in the code. A measurement is given where it is the
  reason for the task. What was decided goes into
  [decisions](decisions.md) and is linked, not kept here; what is done
  of a task is taken out of it, and the documents describe the result.
  A long design discussion goes into a document and is linked.
  Another task is named by its id, never by where it stands ("below").
  A planned task ends with what it *Needs* (ids) where it needs
  something, and with *Done when*: what can be seen or tested once it
  is finished.
- **Done means removed.** The commit that finishes a task takes it out and
  says what was done; what is worth keeping goes into the documents (a
  decision into [decisions](decisions.md), the figure as it now stands
  into [development](development.md#where-things-stand), how a part
  works into the comment at the top of its file).
- **Found on the way**: a new task in its area, under When needed unless
  it was decided otherwise.

## Direction

- Security by design
- Easy to extend
- Minimal core
- Fast

---

## I/O core and the page cache

Next free id: IO-27

*Planned*

- [ ] **IO-25 A pipe as large as Linux's, and a `read` that takes what
  is there**: a pipe holds 4096 bytes where Linux's holds 65536, so a
  program that writes 64 KiB before anyone reads waits for ever;
  `F_GETPIPE_SZ` and `F_SETPIPE_SZ` are `EINVAL` and
  `/proc/sys/fs/pipe-max-size` is not there; and one `read` returns at
  most 256 bytes (`pipeRead`'s `CHUNK`) where Linux returns everything
  in the pipe up to the count. On a non-blocking descriptor a write of
  257 to `PIPE_BUF` bytes puts in what fits, where Linux puts in all or
  nothing: all or nothing needs `poll` to say "can be written" only
  while a whole page is free, which a pipe of one page is only when
  empty (tried: `apt`'s methods then never see their pipe writable
  after a first message, and two cases of the suite fail). A write of 4096 bytes that waits needs the
  pipe empty, and smaller writes that fit may go in before it for as
  long as they come. Linux allocates a pipe's pages as they
  are written, so 64 KiB is its limit, not its cost.
  - *Done when*: 65536 bytes are written to a pipe nobody reads without
    a wait, a write of up to 4096 bytes that may not wait goes in whole
    or is `EAGAIN`, `poll` says a pipe can be written while 4096 bytes
    are free, a `read` of 65536 returns them at once, `F_GETPIPE_SZ`
    answers and `F_SETPIPE_SZ` sets within Linux's bounds, an empty
    pipe costs no more memory than today, and `pipe_pingpong` is no
    slower.
- [ ] **IO-23 A first read in sequence from the disk as fast as
  Linux's**: `native_seq_read_cold` with one reader is 3.0 times
  ext4's (23 µs a 64 KiB call against 7.6) and `erofs_seq_read_cold`
  2.5 times (19 to 21 µs against 7.8); what several readers cost is
  another task (IO-2). Nothing is gained for it. Measured, in order of
  size:
  1. **A command to the disk takes 61 µs for 128 KiB where Linux's
     takes 26 µs for about 250 KiB.** Every command is 32 single pages
     wherever the allocator had them (none beside another), and about
     two are in flight; Linux's large folios give a command a few
     pieces. With no work of the CPU's at all this alone holds a
     64 KiB call at about 15 µs. Not settled: whether it is the
     pieces, or the interrupt that ends a command reaching a CPU that
     has halted (the idle poll is 50 µs, a command 56 to 62).
  2. **About 14 µs of the reader's own work a call, against about 4
     on Linux**: the checksum 4.4 µs (one `crc32` stream, about 1190
     cycles a page), the block read through the device's cache and
     copied into the file's page 2.5 µs, the extent walk and the
     read-ahead's submit 1.8 µs, the device's page forgotten 1.35 µs,
     the copy to the program and the file's pages about 3 to 4 µs.
  3. **The window is 128 KiB** (`MAX_READ_RUN`) where this Linux's is
     256 KiB, and opens at the last window's first page, so the reader
     waits 9.3 µs a call for pages already asked for.
  The steps, each measured before the next: a window's pages from one
  run of memory, first as an experiment that says whether a command's
  time falls (IO-1 is the whole of that); a sequential file's window
  read as the file's own pages straight from the device, with the
  extents known (no second copy, no look-up and forgetting a page,
  about 5 µs a call on myfs and 4 on EROFS); the checksum in three
  streams, or on the I/O thread when the command ends (2.5 to 4 µs);
  a window of 256 KiB with the next opened at its middle, as Linux's.
  - *Done when*: `native_seq_read_cold` and `erofs_seq_read_cold` with
    one reader are within 1.3 times Linux's, with the warm reads no
    slower, and what each step gave is in
    [development](development.md#where-things-stand).
- [ ] **IO-21 A file's `write` takes the cache's lock once, not three
  times**: a `write` into a file's pages takes `cached_pages` to find
  and pin them (`pagecache_core.Cache.copyInDirty`), to make them
  written (`markWritten`) and to unpin them (`unpinAll`). Making 2000
  files a copy with 4 copies, these were a fifth of the waits at the
  lock (`/proc/lockstat`, 2026-12-13); all the waits at it
  came to 20 ms in the whole benchmark, so it is not yet dear. Marking
  them written and unpinning them in one turn, as Linux's `folio_batch`
  puts a run of pages on their lists at once, is the first step.
- [ ] **IO-22 Files let go are written back in batches, not one sync
  through a syncer each**: each file object a myfs volume lets go
  (`filemap.nodeRelease`, from the releaser) is synced through a
  syncer (`pagecache.syncAway`), which wakes the syncer and then the
  asker: making 2000 files a copy with 4 copies, two fifths of the
  waits at the scheduler's lock were these sleeps and wake-ups
  (`/proc/lockstat`, 2026-12-13). Linux writes back the
  dirty inodes on its flusher's lists, many at a time, and lets an
  inode go once it is clean.

*When needed*

- [ ] **IO-18 Private mappings of EROFS and FAT32 files, and of the image
  in memory, share the cache's pages too**: only myfs (and the overlay
  over it) gives a file's object to a mapping (`vfs.Ops.map_object`), so
  a private mapping of any other file, and `execve` of a program there,
  still copies each page it touches (`user_memory.newPageFault`,
  `elf.loadAt`), and such a page stays readable after the file is cut
  short. EROFS has objects for its files already (`erofsfs.zig`), and is
  to be the system image; the image in memory (`tarfs`) keeps a file's
  bytes 512 bytes into a tar block, not on a page of their own. Needed
  once programs run from EROFS, or the test image's libraries
  (`sysroot/` in the initrd) are what a measurement is of.
- [ ] **IO-19 `execve` reads only what it checks of a program mapped
  from the cache**: it reads the whole file into the kernel's heap to
  parse it (`process.readFile`), 1.2 MiB for Debian's `bash`, every
  time, though the segments are mapped from the page cache;
  the headers and the interpreter's name are what is needed (Linux reads
  the first page and the program headers). The heap keeps what eight
  `execve`s at once grew it by (`tests/user/filemap.zig`, exec).

- [ ] **IO-1 A file's pages physically contiguous, as Linux's large folios**:
  a cached sequential read is 1.3–1.6 times Linux with one copy (2.2–2.4
  µs a 64 KiB call against 1.4–1.7, 2026-12-02), and 85% of it is the
  copy instruction itself; the same 64 KiB read over and over is as
  fast as Linux's (0.76 µs against 0.82), so what is left is where the
  pages lie (`native_seq_read` in
  [development](development.md#where-things-stand) is the read as it
  is measured now). Linux keeps a file's pages in folios of 64 KiB and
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
  (they wait for no request they could start now: measure again first).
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
- [ ] **IO-10 Faults in a mapped file read ahead by file**, as `read` is: today
  a fault fills one page, and only the device's own look for sequences
  reads ahead (`pagecache_core.lookAhead`).
- [ ] **IO-11 A finer way to find a page's mappings** for write-back and
  reclaim than visiting every region of every mapper under one mutex
  (`filemap.zig`'s `mappers_lock`): a reverse map or an interval tree per
  object, once a benchmark of many mappers or large mappings shows it.
  Every process that maps a library or runs a program from myfs is a
  mapper of its object, so taking one clean page of `libc.so.6` back
  visits every process running a Debian program; and a process stays a
  mapper until it ends.
- [ ] **IO-12 Room kept for a page written through a mapping**, and its
  modification time set at that first write (Linux's `page_mkwrite`,
  which gives `SIGBUS` on a full volume): `write` keeps room, a
  mapping's write does not, so a full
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
  written the page (up to 35 seconds; [persistence](persistence.md#mappings)).
- [ ] **IO-16 An error of a FAT32 file told once to each open file**: FAT32's
  nodes of a file share one `fatfs.File`, so a failed write-back is told
  to every `close` after it, not once to each (as myfs's are).
- [ ] **IO-17 A ring interface for I/O**, if one is ever offered (the completion
  core is underneath): a few operations, no hidden worker threads, the
  same checks as the ordinary calls (io_uring's record: [research](research.md#io-and-networking)).

## Storage and filesystems

Next free id: FS-175

*Planned*

- [ ] **FS-172 The walk and `stat` cheaper, as measured against
  Linux's**: a `stat` of a cached name on myfs is 320 ns against
  ext4's 182 ([development](development.md#where-things-stand) has
  the parts). The name cache stays one of names
  ([decisions](decisions.md#the-vfs-keeps-names-not-inodes)); these
  are what the parts showed, each with what it should give:
  1. `stat`'s question keeps the walk's hold of the mount, where it
     lets it go and holds it again by comparing the path (21 ns now;
     15 to 20).
  2. A name's entry says that a mount sits on it, so the walk does not
     hash the path so far for every name to ask (`mountAt`, `holds`,
     `sees`, `crossed` are 9% of the call; 15 to 25 on a path of four
     names). A name costs 28 ns where Linux's costs 10.
  3. The walk's start, 35 ns where Linux's whole fixed part is about
     29 (10 to 15).
  4. myfs answers from an inode kept decoded (`Inode.decodeInto` shows
     in the profile; about 10), and why `fstat` on myfs is 120 ns
     against 82 on EROFS.
  5. A name that is not there costs 278 ns against Linux's 119, and 50
     to 60 more than the walk alone: find where.
  - *Done when*: each step is measured alone (`native_stat`,
    `native_lookup`, the walk alone, `fstat`, a missing name), what it
    gave is in [development](development.md#where-things-stand), and
    `native_stat` is within 1.4 times ext4's.
- [ ] **FS-173 EROFS answers `stat` from memory**: for an inode not
  asked in order the answer is 185 ns of a 506 ns `stat` (Linux's
  whole call: 192): it is read from the volume's cached pages under
  the volume's mutex each time. The image is what every program's
  files are looked up in, through the overlay's lower layer too, where
  a lookup at random is 509 ns against 283 and a `stat` of a directory
  455 to 520 against 157 to 205. An inode's attributes kept in memory
  by the filesystem (its own cache, as myfs has one, no larger than
  myfs's rule gives), read without the mutex.
  - *Done when*: `erofs_lookup` and `overlay_lookup` at random are
    within 1.5 times Linux's, a `stat` of a directory through the
    overlay is measured before and after, and the cache gives its
    memory back under pressure.
- [ ] **FS-52 A file is an object, not its path**: the walk hands out
  what it came to as an object (the mount and the filesystem's handle,
  as the cache of names keeps them), and every call acts on that.
  Permissions are of objects, and `dpkg`, `tar` and `rm -r` work
  through directory descriptors, so a check on one walk and a change
  on another is a race
  ([decisions](decisions.md#views-go-by-names-a-file-is-an-object)).
  Views stay on names, looked at on the walk. Where it stands is in
  [decisions](decisions.md#names-and-the-vfs): the calls that change a
  name act on the walk's answer by handles, and a held directory is an
  object. What is left: a filesystem is still asked by a path in some
  calls that only read, a held directory keeps a text of its path
  which the calls after a walk go by, a mount point is found by its
  path, and inotify goes by paths. It is split into tasks, each a pull
  request of its own that leaves every test passing, the names'
  benchmarks run after each: FS-122, FS-135, FS-136, FS-150 and
  FS-113. The overlay's record of an open file (FS-47) is looked at
  again when they are done.
  - *Done when*: no call asks a filesystem by a path after its walk,
    the names' benchmarks are measured before and after,
    and a `stat` of a name in the working directory or through a
    directory's descriptor costs the same one, four and eight
    directories deep (it is walked from the root today, every name
    above it looked up again, and a path relative to the working
    directory takes the process's `files_lock` to read which it is:
    `syscall.zig`, `plainFromUser`).
- [ ] **FS-122 Every call through a held directory goes by its object,
  and the directory keeps no text**: `stat` and an `open` that only
  reads go by the object of a descriptor's directory where they can
  (`syscall.heldWalk`, `vfs.walkHeld`): plain names the cache of names
  has, of a filesystem that answers by handles (myfs, the overlay), for
  a process with no view, from a directory no mount lies below. A name
  given from the working directory does not: the try is made by the
  system call for a call that names a directory, so that a path from
  the root runs nothing more, and where the walk by the text
  knows a path to be relative (`syscall.Path.givenOf`) is where one
  from the working directory can be walked so. Every other call from a
  held directory
  still makes the whole path's text (`syscall.Path.heldGiven`) and acts
  by it after its walk (`Path.text`: some 140
  uses in `syscall.zig`): the calls that change a name (`openat` with
  `O_CREAT` or for writing, `mkdirat`, `unlinkat`, `renameat`,
  `linkat`, `symlinkat`, `fchmodat`, `fchownat`, `utimensat`), which
  give the filesystem the directory's handle and the name already but
  take them from the text's walk; `faccessat`, `readlinkat`, `execve`,
  `chdir`, `statx`'s and `statfs`'s paths; a name the cache has not, a
  link on the way and `..`, which the walk by the object leaves to the
  text; and what is done to a directory through its descriptor
  (`getdents64`, `fstat`, `fchmod`, `fchown`, `futimens`, `fsync`,
  `fchdir`), which asks the filesystem by the directory's text. To do,
  in steps: the walk by the object asks the filesystem for a name the
  cache has not (`Fs.what_in`, which the overlay has not: it asks by
  the path) and follows a link from the directory it is in; the calls
  above take the walk's answer with no text (`Path.text` empty, each
  use of it given the handle or left out); a directory is listed and
  its metadata read and changed by its handle. With the first of
  these a call no longer walks twice, and the hints that keep a call
  from trying a directory's object after a try that came to nothing
  (`syscall.HeldHints`) go. Then the held directory
  of the tree keeps no text (`getcwd` and `/proc` make it already:
  `dirs.pathOf`), and what still needs one (a view, FS-135's mount
  points until then, inotify until FS-113) makes it from the tree.
  Where: `syscall.zig` (`Path`, `heldWalk`), `vfs.zig` (`walkHeld`,
  `walkGiven`), `dirs.zig`, `overlay.zig` (`what_in`). *Needs* FS-135
  for the last step. *Done when*: a walk from a held directory copies
  no text where no view asks, and a held directory of the tree keeps no
  text.
- [ ] **FS-135 A mount point is found by the directory, not by its
  path**: a walk asks whether a filesystem is mounted at the path it
  has walked so far (`vfs.mountAt`, `mountpoints.zig`: by the text's
  length and last bytes), so a walk needs the text of every directory
  on its way, and a held directory with a mount anywhere below it is
  walked from by the text (`vfs.heldClear`; the working directory `/`,
  always). A mount is on a directory: kept by the mount it is in and
  the directory's handle, where the handle lasts (a mark with the
  directory's entry in the cache of names, as Linux's `DCACHE_MOUNTED`,
  and the table asked only for a marked one), a walk by the object
  crosses it with no text; a mount on a path its filesystem has not (as
  the test kernel's are) stays by the path. A mount that goes also
  makes the directories above it clear again, which today waits for the
  next mount or move of a directory (`vfs.noteBelow`). Where: `vfs.zig`
  (`mountAt`, `Walk.crossed`, `heldClear`), `mountpoints.zig`,
  `names_core.zig`. *Done when*: a walk from `/` and from a directory
  above a mount goes by the object, and `mountAt` is asked with a path
  only for a mount on a path that is no directory's.
- [ ] **FS-136 The filesystems in memory, FAT32 and an EROFS volume
  mounted by itself are walked by a held directory's object**: such a
  walk is not made in a filesystem that cannot say what a file is by
  its handle alone, of directories whose handles are never another's
  (`vfs.saysByHandles`: `Fs.file_meta`, `Fs.meta_at`, `Fs.node_of`,
  `Fs.root`): tmpfs (`/tmp`, `/run`, `/dev/shm`) has no `file_meta`
  and no `node_of`, FAT32 no `meta_at` and no `file_meta`, and EROFS
  names no root (`Fs.root` 0, though its handles last: it is walked so
  under an overlay, as the system's root is), so every name from a
  directory there is walked by the text. Where: `ramfs.zig`,
  `tmpfs.zig`, `fatfs.zig`, `erofsfs.zig`. *Done when*: `/test/dirobj
  held /tmp` counts walks by the object as it does on myfs
  (`image_cases.heldObjects`), and `vfat_tree_walk` and
  `erofs_tree_walk`, 1.5% and 4.5% slower since the walk by the object
  for the try that is not made, are no slower than 9729d97's.
- [ ] **FS-150 An `open` of a whole path costs what it did before the
  walk by the object**: measured against 9729d97's tree (2026-12-14),
  `native_lookup` is 2% slower with
  two and four copies (371–376 → 380–382, 385 → 393–394 ns; the same
  with one), though a call that names no directory runs nothing of
  the walk by the object: one compare of the descriptor argument in
  `sysOpenAt` and a jump to what it ran before (`openAtByText`). The
  overlay's part alone does not show it. A `stat` of a whole path is
  within what one boot differs from another by (`native_stat`
  346–353 → 353–364, two boots of three within 3 ns), which is as
  large as what is looked for: to tell 2% it takes more boots a tree
  than three, and the benchmark does not say why a boot is 10 ns
  slower in every `stat` (where its pages lie, most likely). To look
  at: the two trees' `native_lookup` over ten boots each; the
  kernel's profile of it in both; what shares a cache line with what
  an `open` reads (`vfs.held_walks`, `mounts_made`, `by_handles`,
  `syscall.PathSlot.held`). Where: `syscall.zig` (`sysOpenAt`,
  `openAtByText`, `PathSlot`), `vfs.zig`, `tools/bench`. *Done when*:
  `native_lookup`, `native_stat` and `overlay_stat` (1, 2, 4 copies)
  are within their spread of the tree before over ten boots each,
  with `native_tree_walk` and `overlay_tree_walk` no slower than now.
- [ ] **FS-113 inotify's watches and what is told to them go by the
  object**: a watch is kept by the path it was put on
  (`inotify.zig`), and every change is told by the path it was made
  through (`kinotify.notify(path, ...)`, some 25 places in
  `syscall.zig`; a file open for writing keeps its path for it,
  `installMade`): a file watched through one name is not told of a
  change through another (a hard link, a bind mount, a renamed
  directory above it), and the path is one more thing the calls keep a
  text for. They go by the object: a watch by the mount and the handle
  of what it is on, a change told with the handle of the directory it
  was made in and the name, which the calls that change have
  (`vfs.Name`). Where: `inotify.zig`,
  `syscall.zig` (the `notify` calls, `installMade`). *Done when*:
  inotify's watches go by the object, a change through a second hard
  link and through a renamed directory is told (`/test/inotify`), and
  no open file keeps a path.
- [ ] **FS-1 Writing a large file as fast as Linux's ext4**: `native_seq_write`
  is 3.0 times Linux with one copy and 3.6 with four (235 µs a 64 KiB
  call against 65 µs; the run in
  [development](development.md#where-things-stand) has it at 5.4 and
  5.0, 57 µs against 11).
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
  `fsync` (several runs in flight). Copy-on-write, the commit and
  myfs's own locks are not what it costs. The copy from the program
  could go straight into the pages as a read's does
  (`uaccess.copyToUserNoFault` the other way, a page that faults moved
  through a buffer at the system call), once the lock is not what it
  costs.
  - *Done when*: `native_seq_write` is within twice Linux's with one
    copy and with four, measured before and after.
- [ ] **FS-105 A change in the install of Debian within twice the
  benchmark's loop**: in the install `link` is 1.7 to 1.8 times
  `overlay_create`'s loop (28.5 k to 30.0 k cycles against 16.6 k),
  `unlink` 1.8 to 2.1 times `overlay_unlink`'s (16.8 k to 19.1 k
  against 9.2 k) and `rename` 2.0 to 2.2 times (33.7 k to 37.0 k;
  `/proc/syscalls` around the install, 2026-12-14): `rename` is at the
  line and not under it. None of what is left is the overlay asking a
  layer by a path: of a `rename` in the install, its two walks (FS-57), myfs's own change
  in a directory of thousands of names (12.8 k cycles; FS-106), and the
  overlay's own part of a change in a directory of the top alone (4 k;
  FS-148). To be measured again after each of those.
  - *Needs* FS-57. *Done when*:
    `rename`, `link` and `unlink` in the install take at most twice what
    `overlay_create`'s and `overlay_unlink`'s loops do, measured before
    and after.
- [ ] **FS-3 A and B partitions for the system image**: boot from the one
  marked active; an update writes the other with `tools/mkerofs`'s image
  (checked: the superblock checksum and a digest of the whole image) and
  switches only when it is whole; the previous one kept to go back to.
  How the active one is marked, when a boot counts as good and who may
  update are decided here; and, since Debian's packages come through
  `apt`, whether a new image comes the same way (a package of
  MyOS's own whose install writes the other partition) or by an updater
  of its own. `myos-install` makes both partitions already (`root-a`
  written, `root-b` empty).
  - *Done when*: a QEMU case updates a running system, restarts into
    the new image, and after an update cut short or an image that does
    not boot comes up in the old one.
- [ ] **FS-57 What `stat` says, kept with the name**: the cache of names
  keeps what kind a name is, and a directory's permission bits and
  owner for the walk
  ([decisions](decisions.md#a-directorys-permission-bits-and-owner-are-kept-with-its-name));
  size, times, a file's owner and mode, and the link count are asked of
  the filesystem at every `stat` (`Fs.file_meta`), which on EROFS takes
  the volume's mutex (FS-15) and through the overlay asks a layer. Kept
  beside the entry of the cache, filled by the first `stat` and taken
  away by whatever changes them (a write, `chmod`, `chown`,
  `utimensat`, `truncate`, a link made or removed: all go through the
  VFS), so a `stat` again asks no filesystem.
  - A file's attributes differ from a directory's kept bits in two
    ways. They change with every write (size, times), so the one count
    for the machine that makes a directory's kept bits wrong would make
    every kept `stat` wrong all the time: a file's need a count of
    their own, or to be taken away by the change, through every mount
    the file is seen by. And an entry is 64 bytes with no room left:
    what `stat` says is some 80 bytes more, beside the entry, for the
    files that were asked.
  - It changes the decision that what `stat` says beyond the kind is
    the filesystems' own
    ([decisions](decisions.md#the-vfs-keeps-names-not-inodes)), which is
    rewritten there when this is done. myfs's own cache of inodes (read
    as a seqlock) goes or stays by what is measured.
  - *Needs* FS-52. *Done when*: a
    second `stat` of a file calls no filesystem (counted in a host
    test), every call that changes an attribute is seen by the next
    `stat` (a test for each), and `native_stat` and `erofs_lookup` are
    measured before and after with 1, 2 and 4 copies.

- [ ] **FS-106 myfs: readers of the tree without a lock, then changes in
  parallel**: with 1/2/4 copies, `native_create` is 1.20/3.11/5.70 times
  Linux's (3.5/9.8/20.6 µs against 2.9/3.2/3.6) and `native_unlink`
  0.78/1.71/3.58 (2.0/4.7/12.2 µs against 2.5/2.8/3.4, 2026-12-10;
  [development](development.md#where-things-stand) has the latest
  run). Every change
  takes the whole tree and its readers take turns with it
  ([locking](locking.md#the-locks-of-a-myfs-volume)): with 4 copies the
  tree's readers slept 91 000 times a run waiting for its writers, and
  changes waited 27 000 times for readers to leave; the profile is a
  fifth idle and a fifth spinning. The plan, each step measured:
  1. **Readers that take no lock**, as Linux's lookups walk the
     dentries under RCU. A copy-on-write tree is where that fits: a
     reader takes the root once and walks down from it; a change never
     writes a node a reader can reach, but makes the nodes it changes
     anew and publishes the new root with one store; the nodes it
     replaced are freed only after a grace period. It needs nodes never
     written in place once published (today a dirty node is changed in
     place by the next change of it), the grace period the cache of
     names has already (`names_core.zig`, "Reading without locks"),
     with a reader that needs a node from the disk walking again with
     `tree` shared, and the same wait for a node trimmed or a page
     dropped.
  2. **Room and counts without the transaction's lock**: the free-space
     map behind a lock of its own, the counters (`next_ino`, `inodes`,
     `written`, the tree's `dirty`) atomic, the bits of the changed
     inodes set atomically, the room an operation may need taken from a
     counter (`reserve`) and given back at its end.
  3. **The tree's state kept per change, not per tree**: the path down
     (`Tree.path`) and the scratch buffers (`Volume.buf`, `buf2`) in
     the change's own memory.
  4. **A lock per node of the tree for changes**, taken from the root
     down as btrfs's are (`btrfs_search_slot`): let go of a level above
     once the node below is held, exclusive on the leaf; a change that
     splits or merges walks again with each node on the way exclusive.
  5. **A lock per inode for what POSIX makes one step**: a directory's
     for the names in it. `rename` takes two in the order of their
     inode numbers, and a volume-wide one first if the directories
     differ (Linux's `s_vfs_rename_mutex`, which keeps a directory from
     being moved below itself meanwhile).
  6. **`change` becomes a reader-writer lock**: changes take it shared,
     the commit exclusive while it writes the tree and the map, then
     lets them in.
  - Steps 2 to 6 go together before changes run in parallel, and the
    host's model check of the volume's operations is to run them from
    several threads.
  - Step 1 was built alone and is right, tested and slower, so it is
    taken up together with the others, measured together. A change that
    copies each node it changes took `native_create` from 3.8/9.3/20.4
    to 4.6/12.9/25.9 µs and `native_unlink` from 1.8/4.3/12.2 to
    2.3/6.1/15.5: a file made and written copies 8 nodes (26 KB), an
    unlink 5 (14 KB), and changes still take turns. `native_lookup` and
    `native_stat` did not move: the caches of names and of inodes
    answer before the tree is reached. A variant that lets readers in
    with no lock only between changes (a change shuts them out, waits a
    grace period and changes in place) measured 3.9/10.4/22.7 and
    1.8/4.4/11.7, no gain either.
  - *Done when*: `native_create` and `native_unlink` are within twice
    Linux's with 1, 2 and 4 copies, and `dpkg`'s part of the install of
    Debian ([development](development.md#where-things-stand)) is too.
- [ ] **FS-96 The counts of holds, no larger for a larger table**: each
  of the 256 counts' lines (`vfs.Pins`, one for each CPU the kernel may
  have) has a 4-byte count for every slot, so the table's 32 slots
  (`vfs.MAX_MOUNTS`) take two cache lines a CPU (32 KiB together). Half
  as wide counts would fit one line again, if a count can be shown never to pass 65535 holds of
  one mount taken on one CPU at once (a hold lasts a call, and a call
  may sleep in a filesystem); or lines only for the CPUs there are.
  *Done when*: the counts take 16 KiB or less with 32 slots, and the
  model (`tests/models/mount_pin.zig`) holds.
- [ ] **FS-167 More than 32 mounts**: every mount table is a set of the
  one table's 32 slots (`vfs.MAX_MOUNTS`), for the whole machine: the
  boot takes 10 and a Debian tree 5 more, and a mount beyond the last
  slot is `ENOSPC`. Linux's limit is 100,000 a namespace. A few
  programs that each `unshare` and mount (containers, `bwrap` around
  every program of a desktop) use them up. What a slot costs today is
  a count for every CPU (FS-96) and a bit in every table; the walk
  reads the slots without a lock, which must stay so.
  - *Needs* FS-96 (so that more slots do not cost a cache line each for
    every CPU). *Done when*: 256 mounts can be made, a ring-3 case
    makes and removes them from several processes at once, the table's
    memory with 256 slots is written down and is no more than today's
    for 32, and `native_stat` and `native_lookup` are no slower.
*When needed*

- [ ] **FS-174 The VFS's other spun-for flag, and what an ending process reaches**: `kin_busy` in `vfs.zig` is taken
  with interrupts on and spun for, as the tables of mounts' flags were;
  a waiter with interrupts off on the same CPU as a holder the tick put
  aside would spin for ever. Only the test runner takes it so today.
  `closeKin` waits there for name changes that may sleep, so
  interrupts off around it is not the answer as it is. A process that
  ends runs with interrupts off throughout (`closeFiles`, `leaveView`,
  `freeAddressSpace`): every flag it spins for needs a holder that is
  not put aside.
  - *Done when*: each spun-for flag an ending process can reach is
    listed in [locking](locking.md) with why its holder keeps running,
    and `kin_busy` has a test as the tables' flags have.

- [ ] **FS-168 File calls where LTP found Linux's answer another**:
  `open` of a directory with `O_CREAT` succeeds where Linux says
  `EISDIR`; `pread`, `preadv` and `preadv2` of a directory are
  `ESPIPE` where Linux says `EISDIR`; a `pwrite` on an `O_APPEND`
  descriptor leaves the file 2048 bytes where Linux's is 3072
  (`pwrite04`: Linux appends whatever the offset); `statx` with a
  reserved bit of the mask succeeds where Linux says `EINVAL`;
  `fsync` and `fdatasync` of a pipe or a device node return 0 where
  Linux says `EINVAL`; `sendfile` to a descriptor not open for
  writing returns 0 for an empty input where Linux says `EBADF`, and
  takes an offset of -1; `dup3` of a descriptor onto itself is `EBADF`
  where Linux says `EINVAL`; `execve` and `bind` through a file used
  as a directory are `ENOENT` where Linux says `ENOTDIR`;
  `fallocate` with `PUNCH_HOLE` on a memfd is `EOPNOTSUPP`;
  `O_DIRECT` takes any count and offset; `F_SETLEASE`, `F_GETOWN_EX`
  and `F_SETSIG` are `EINVAL`. The `pwrite` case first: it is the
  one that changes what is in a file.
- [ ] **FS-169 `renameat2` with flags**: `RENAME_NOREPLACE` and
  `RENAME_EXCHANGE` are `EINVAL`. glibc's `renameat2` has no
  fallback for them, and `mv -n`, `systemd` and package tools use the
  first to make a name only if it is free. When a program asks.
  *Done when*: both work on myfs, the overlay and tmpfs in one
  change of the directory, crash replay included, and a filesystem
  that cannot (FAT32) says `EINVAL`.
- [ ] **FS-170 inotify's events as Linux orders and masks them**:
  LTP's `inotify01`, `02`, `04`, `10` and `12` get other masks and
  another order than on Linux. When a program's watch misses or
  doubles an event.
- [ ] **FS-171 `ETXTBSY` on tmpfs**: a file of a tmpfs that a process
  runs can be opened for writing, and one open for writing can be
  run, which the overlay over myfs refuses (LTP's `creat07`,
  `execve04`).
- [ ] **FS-157 The directory a `..` leads to, when its entry has left
  the cache of names**: a checked walk that starts at the directory a
  `..` from a held one leads to reads that directory's bits from its
  entry in the cache of names, and keeps there what it asked
  (`vfs.aboveWords`, `keepAttrs`). The entry is
  there while some walk came to the directory by its name; once it is
  evicted, nothing makes it again but such a walk, and until then each
  `stat("../x")` asks the filesystem for the directory's bits, as all
  did before. The walk cannot make the entry from what the tree of
  held directories says alone: an entry also says whether the
  directory is a lower layer's (`names_core.Found.lower`), which only
  its filesystem knows. Either the walk asks the filesystem for the
  name on a miss and keeps the answer (a look more, off the frames
  that are under a filesystem), or a held directory's node keeps its
  entries from being evicted. Where: `aboveWords` (`vfs.zig`),
  `names_core.zig`. *Done when*: with the cache of names emptied, a
  second `stat("../x")` from a held directory as a checked user asks
  no filesystem for a directory's bits (a host test), or a measurement
  shows the entries are never gone where it matters.
- [ ] **FS-158 `..` from a held directory of an EROFS volume, walked
  from its parent**: a held directory is in the tree of held
  directories only where its filesystem says the handle of its own
  directory (`vfs.Fs.root`, asked by `holdDir` before `holdInTree`).
  EROFS has handles that last (`dirs_last`, the inode's number and
  one) and names none for its root, so a directory of an EROFS volume
  goes by its text, and a path that leaves it by `..` is walked from
  the root of everything, each name a look in the cache and each
  directory searched again. Measured 2026-12-14 with `stat_up` of
  `tools/bench` (`stat("../x")` from an open directory four names
  deep): 416 ns as user 0 and 485 as user 1000 on EROFS, where myfs
  takes 288 and 319 ([development](development.md#permissions)). A
  userland's lower layer is EROFS, but under the overlay, which has
  handles of its own: this is the volume mounted alone. Where:
  `erofsfs.zig` (the `vfs.Fs` it gives), `vfs.holdDir`. *Done when*:
  `..` from a directory of an EROFS volume starts at the directory
  above (a host or kernel case counting the names asked), and
  `erofs_stat_up` is measured before and after.
- [ ] **FS-152 What a walk that is not checked still asks of a
  directory**: a new file's group, and whether a new directory is
  set-group-ID, are the directory's (`syscall.madeBy`, `cred.made`),
  so every `open` with `O_CREAT`, `mkdir`, `mknod` and `symlink` wants
  its bits and group whoever calls. A checked walk hands them out
  (`vfs.Walked.dir_attrs`); the walk of user 0
  with its capabilities reads nothing kept, so `vfs.parentAttrs` asks
  the filesystem for them, by the directory's handle, once a name made
  (`dpkg` and `apt` run as user 0). And a link followed at a path's end
  asks for the bits of the directory it is in, for the sticky bit, for
  every caller (`linkAllowed`, `followable`), though a checked walk
  has them (`Walk.dir_attrs`). For user 0 the words would have to be
  read where its walk now reads none (`Walk.kept`), and kept by
  whoever asks (`parentAttrs` knows the directory's handle and not
  where its entry is: `Keeper.set_attrs` goes by the directory above
  and the name); how the walk's check is written moved user 0's
  `native_lookup` by 2% before, with none of it run. *When*:
  a profile of an install, or `native_create` with 4 copies, shows the
  asking (some 50 ns alone, more where the filesystem's locks are
  taken by others). *Done when*: user 0's `open` with `O_CREAT` asks
  no filesystem for the directory's bits (counted in a host test), a
  `chmod` between is seen, and `native_create`, `native_stat` and
  `native_lookup` are measured before and after with 1, 2 and 4 copies.
- [ ] **FS-145 The change time of a directory in memory on `chmod`
  and `chown`**: a `tmpfs` (and `/tmp`) sets the change time of a
  file it changes the bits or owner of (`tmpfs.setMode`,
  `tmpfs.setOwner`), and leaves that of a directory, a link and a
  FIFO as it was, where Linux sets every inode's (`notify_change`).
  *When*: a program is seen to go by a directory's
  `st_ctime` (a backup tool, `make`). *Done when*: `stat` says a new
  change time after a `chmod` and a `chown` of each kind, the mount's
  own directory too, in `/test/tmp`.
- [ ] **FS-146 A listing through the overlay finds its directory by
  its handle**: `getdents64` gives the overlay the directory's path for
  every batch (`Fs.list`, `overlay.list`: `findDir`), and the overlay
  asks its top by that path, walked from the top's root, which nothing
  keeps warm now that walks go by the directory's handle: 9.4 k cycles
  of the 20 k a `getdents64` takes in the install of Debian (659
  calls, 2026-12-14, by `/proc/syscalls`). The open directory
  has its handle (`vfs.Dir`, `vfs.dirs.handlesOf`, as `fstat` of it
  uses): a listing given it asks the top by the copy's handle
  (`KeptDir.top`) or by the top's own, and the lower layers by the kept
  path. Where: `Fs.list` and `Fs.next` (`vfs.zig`), `overlay.list`,
  `sysGetdents64`. *Done when*: a listing of a directory of the top
  alone asks no layer by a path, in a host test, and `getdents64` in
  the install and `overlay_ls_bin_cold` are measured before and after.
- [ ] **FS-147 What the overlay still asks its top by a path**: a
  change in a directory the image has too asks the top by the handle of
  the directory's copy only with one lower layer and once that handle
  is known (`Spot.top`); with more layers (`count > 2`: a userland over
  the state over the image is not laid so today) and before the copy is
  known it goes by the path (`findAt`, `topWhat`, `topAt`, `sameDir`,
  `roomFor`, `roomForRename`). By the path always: a copy-up (`topDir`,
  `copyDir`, `makeDir`, `copyFile`, `copyLink`, `nameCopy`, `copied`),
  `rmdir` of a directory the image has a part of (`emptyDir`,
  `handleAt`), an open file followed to its copy (`stillThere`), and the
  questions the VFS still asks by a path (`lookup`, `is_dir`,
  `readlink`, `mode_of`, `owner_of`, `meta_of`). Each is a walk of the
  top from its root, some 8 to 10 k cycles for a deep path with nothing
  kept (myfs's memo of paths is filled only by a question by a path).
  `unlinkat` in the system's `/etc` is 31 to 40 k cycles (a shell's
  `rm`), `unlink` in a directory of the top alone 17 to 19 k (dpkg's,
  2026-12-14). To be done where a
  program is seen to pay for it. *Done when*: the ones a measured
  workload meets ask by a handle, with host tests counting the
  questions.
- [ ] **FS-148 The overlay's own part of a change in a directory of
  the top alone**: some 4 k cycles of a `rename` in the install of
  Debian (2026-12-14: the change lock, `spotOf` and `renameFrom` 1.9 k,
  `roomForRename` 1.1 k, the names given to the top), where the walk
  found both names just before, the overlay asks the top what is at
  each again, and myfs looks at each a third time in its own change
  (`stillNamed`, `replacedBy`). The top's change says `error.Stale` by
  itself if a name is not what the caller found, so in a directory of
  the top alone the overlay's looks can go; with FS-128, which takes
  its lock away there. *Done when*: a change in a directory of the top
  alone asks the top once a name beyond the change itself, in a host
  test, and `overlay_rename` is measured before and after.
- [ ] **FS-131 A count of directories' changed bits for each
  filesystem**: one count for the machine says whether the bits and
  owner kept of a directory are still right (`dirattrs.zig`), so one
  `chmod` or `chown` of any directory makes every checked walk ask each
  directory of its path once again. An installer changes the owner and
  bits of every directory it unpacks; while it runs, the walks of
  users who are not user 0 are as slow as they were before anything
  was kept. A count for each filesystem (the overlay putting up those
  of its layers and its own) would keep a change on one volume from
  the others. *When*: a measurement shows walks
  slowed by changes on another filesystem. *Done when*: a `chmod` of a
  directory on one volume leaves what is kept of another's (counted in
  a host test), every mount of the changed volume still sees it (the
  tests of the directories' kept bits hold), and `native_lookup` as user
  1000 beside a loop of `chmod` on another volume is measured before
  and after.
- [ ] **FS-123 A held directory moved where its mount does not reach**:
  a directory held through a mount of a directory (a tree mounted from
  a volume) and moved, through the volume, out from under that
  directory, says so (`dirs.isOutside`), and is then `ENOENT` for every
  name walked from it, for `getcwd`, and has no link in `/proc`. Linux
  walks names from it (its `dentry` is where it is), refuses `..` from
  it (`path_connected`), and `getcwd` still gives a path (what it is to
  be checked on Linux). To be done as Linux's when a program needs it.
  Where: `syscall.zig` (`Path.fromHeld`, `sysGetcwd`), `dirs.zig`. *Done when*: a name in
  such a directory is found, `..` from it is `ENOENT` and `getcwd` says
  what Linux's says, in a test.
- [ ] **FS-125 myfs's cache of inodes gives memory back under
  pressure**: the cache (`myfs/icache.zig`, a slot of 120 bytes for
  every 16 pages, 16384 with 1 GiB, for all volumes) is held whole
  while any volume is mounted, where Linux gives the inodes it keeps
  beyond its hash table back when memory runs low (its shrinker of the
  inode cache). The cache is to give slots back when memory is low (as
  the page cache does below its watermark, `pagecache.zig`), keeping at
  least what Linux's table would be, and to grow again when there is
  room
  ([decisions](decisions.md#myfss-cache-of-inodes-one-for-every-volume-a-slot-for-every-16-pages-of-memory)).
  *Done when*: with memory low the
  cache's memory goes down to the floor and every inode still reads
  right (a test), and `native_lookup` and `native_stat` are measured
  before and after.
- [ ] **FS-124 myfs's tree nodes kept, counted over all volumes**: each
  mounted volume keeps up to a 512th of the machine's pages of its
  tree's nodes in memory (`myfsfs.zig`, `Tree.keepNodes`: 512 nodes
  with 1 GiB, at most 4096, a node read and taken apart two or three
  pages), so every volume mounted adds as much again, as the cache of
  inodes did before it was made one for all volumes
  ([decisions](decisions.md#myfss-cache-of-inodes-one-for-every-volume-a-slot-for-every-16-pages-of-memory)).
  Linux keeps a filesystem's
  metadata blocks in its page cache and gives them back under
  pressure. The nodes kept are to be one count for all volumes (or
  counted in the page cache's quarter of memory), never above what
  Linux would hold. *Done when*: two volumes mounted keep no more
  nodes together than one alone, in a test, and `native_lookup` and
  `native_tree_walk` are measured before and after.
- [ ] **FS-128 A change in a directory of the top alone without the
  overlay's lock**: every change through the overlay takes its change
  lock (`Overlay.lock`), the ones that go by a directory of the top alone
  too (a name in a directory the overlay knows by the top's own handle,
  `overlay.spotOf`), though they look at nothing a lower layer
  has, and the top's own change says `error.Stale` if the name is not
  what the caller found. With 4 copies `overlay_create` is 32 µs
  against `native_create`'s 21 and `overlay_rename` 17 µs against
  `native_rename`'s 13 (2026-12-13). To be done if the overlay's part is
  what is left between those once myfs's own (FS-106) is done, with what a
  change by the path checks that another change by the handle could
  change meanwhile gone through (none makes a whiteout, an opaque
  directory or a directory). *Done when*: the benchmark's `overlay_*`
  changes with 4 copies are within 1.2 times the `native_*` ones, and a
  host test runs changes by the handle and by the path at once.
- [ ] **FS-132 The VFS's look by the path for a filesystem without
  handles goes**: every filesystem that can be changed by a name goes
  by directories now (`Fs.root`), and the VFS refuses a change of a
  name of one that does not (`error.ReadOnly`), but it still keeps the
  checks it made for one that went by the path: the name looked at
  again before what is changed of its file by its node (`stillFound`,
  `namedStill`, `truncateWalked`, `attrsSeen`'s change count,
  `OfObject.beginSeen`). Those filesystems are the ones that cannot be
  changed (the archive in memory, EROFS), where nothing is changed of a
  file either: the branches can go, with a test that such a file is
  refused at once. Where: `vfs.zig`. *Done when*: no branch of the VFS
  is for a filesystem with `Fs.root` 0 that can be changed, and the
  tests pass.
- [ ] **FS-120 `execve` runs what its walk found**: `execve` walks its
  path, and then `proc.execve` walks it again by the text it came to
  (`process.zig`, `vfs.lookupWalked` of its own walk), so a directory
  above renamed between the two makes it `ENOENT` once, where Linux
  runs the file its walk found. The file is to be taken from the
  system call's walk (`vfs.fileWalked`), or the call made again as the
  calls that change a name are (`syscall.walkedTries`). *Done when*: a
  program run by a path relative to a directory whose parent is renamed
  meanwhile runs, in a test.
- [ ] **FS-121 `chmod`, `chown` and `utimensat` of `.` in a directory
  that is no more**: Linux changes the removed directory itself by
  `fchmodat(fd, ".")`, `fchownat` and `utimensat(fd, ".")` (0, checked
  on Linux 7.3); here these walk the path, which names nothing, and are
  `ENOENT`. `fchmod`, `fchown` and `futimens` of its descriptor change
  it (`syscall.changeGoneDir`); the calls by a path are to take the
  held directory itself (`Path.fromObjects`, `walked.object`), as
  `stat(".")` does. *Done when*: `dirobj.zig` changes a removed
  directory by `.` and `fstat` of it says so.
- [ ] **FS-117 Why `unlink` of many small files got slower with 1 and 2
  copies**: over the steps that let changes in while a commit waits,
  made a file with its mode in one change and made the locks spin
  (2026-12-10), `native_unlink` went from 0.67 to
  0.78 times Linux's with one copy and from 1.49 to 1.71 with two, while
  `create` and 4 copies of `unlink` got faster. One run a step: first
  three runs of main against 1c5305c to see whether it is there; then,
  with the profile of each, which step it came with (a spin that costs
  where nobody else waits, or the commit's write-back of others' blocks,
  FS-118).
- [ ] **FS-118 A commit writes back only its own blocks before its
  superblock**: myfs writes the superblock with Force Unit Access
  (`blockfs.devWriteFua`), which writes back everything dirty on the
  device's object first, and since a commit lets changes in while it
  waits for the device, that is the data blocks other writers wrote
  meanwhile too: a commit's `fsync` waits for them. Linux's journal
  waits for the transaction's own buffers. Worth it once a measurement
  shows it: `fsync` of a small file while other threads write large
  files to the same volume, its time against the same `fsync` alone
  (and against Linux's), and the blocks the superblock's write took
  with it (counted in `pagecache.syncDurable`).
- [ ] **FS-119 `ETXTBSY` for programs run from files without an object**:
  a program file is denied writers through its page-cache object
  (`filemap.zig`, "Programs that run from it"), which only myfs's files
  have, so one run from `/tmp`, a FAT32 volume or a read-only layer of
  the overlay may be opened for writing while it runs (`ETXTBSY` on
  Linux; the overlay's layer is copied up, the others' processes have
  copies of their pages, so no running code changes), and a program the
  kernel starts (`process.spawnPath`) holds none. Wanted when a program
  counts on the error there (a package's script that tests for it).
- [ ] **FS-81 Every descriptor's path in `/proc/<pid>/fd`**: an open file
  keeps its path only when it is a directory or open for writing
  (`syscall.installOpened`), so the link of a file opened for reading
  says `anon_inode:[file]` where Linux says its path. Wanted when a
  program reads another's (`lsof`) or its own files' names back. *Done when*: `ls -l /proc/self/fd` shows the path of
  a file opened for reading, without a copy of the path for each `open`
  (`native_lookup` measured before and after).
- [ ] **FS-83 Process and thread IDs as Linux gives them**: MyOS's count
  up and are never used again (`thread.next_id`); `/proc` shows only IDs
  below 2^22 (Linux's `PID_MAX_LIMIT`, `procfs_core.MAX_ID`), so after
  four million threads a process has no directory there. Linux reuses
  IDs below `pid_max` (`/proc/sys/kernel/pid_max`). *Done when*: IDs
  wrap below `pid_max`, never giving one that is in use, and a host test
  shows it.
- [ ] **FS-114 A name in a directory of the filesystem in memory found
  without a look at every entry**: `ramfs.foundIn` (`tmpfs`'s
  `Fs.what_in`) finds the directory by its handle, then the name by
  comparing the path of every entry of the filesystem with the
  directory's and the name, so a lookup in `/tmp` costs as many
  comparisons as `/tmp` has entries. An index of the names by their
  directory's handle (a hash of the two, as the cache of names keeps).
  - *Done when*: a lookup in a directory of the filesystem in memory costs the same
    with 10 and with 10 000 entries in it (`native_lookup` on `/tmp`
    measured before and after), and `ramfs_test.zig` still passes.
- [ ] **FS-115 The moves of directories, not one lock for the whole
  system**: a `rename` of what may be a directory and every `rmdir`
  hold one mutex (`names.zig`, `moves_lock`) while their filesystem
  makes the change, and every walk of a relative path waits while one
  is in progress (`dirs.isMoving`, `awaitMoves`), on every volume: an
  `rm -r` of a tree on one volume makes the relative lookups of every
  other process wait for its disk. Narrowed, by the mount (a flag and
  a lock for each) or by a count of moves that a reader checks (a
  seqcount) in place of the flag, if a measure shows it.
  - *Done when*: a benchmark of several processes,
    one removing a tree of 10 000 names on one volume while the others
    look relative paths up on another, is measured, and if the lookups
    wait on the removal, they do not after the change.
- [ ] **FS-116 A symbolic link made with its owner**: a link is made
  root's whatever the caller's IDs (`Fs.symlink` takes no owner;
  myfs's `symlink` is given 0 and 0), where Linux gives it the caller's
  filesystem user and group. Wanted when a program made by a user
  other than 0 looks at the owner of its links (`lchown` aside).
  - *Done when*: `symlink` gives the link the caller's
    filesystem IDs in the same change, on myfs, the filesystem in
    memory and through the overlay, and a ring-3 case shows it.
- [ ] **FS-101 `seekdir` to a listing's position**: `lseek` of a
  directory takes only 0 (`syscall.zig`, `sysLseek`), so `seekdir` to a
  position `telldir` or `getdents64`'s `d_off` gave fails with
  `EINVAL`, where Linux goes on from there. Every filesystem's
  position (myfs's, EROFS's, the overlay's with its layer, FAT32's,
  the ones in memory) taken from a program as it is, so each must be
  checked to refuse or end at one it never gave, not only to go on
  from one it did.
  - *Done when*: a ring-3 case lists a directory of each filesystem,
    goes back to each record's `d_off` and gets the records after it,
    and positions made up (past the end, between entries, the
    overlay's with a layer it has not) end the listing or go on
    without a fault.

- [ ] **FS-100 The other calls through a link that leads to an object**:
  `open`, `stat` and `access` of `/proc/self/fd/<n>` and `/proc/self/cwd`
  act on the open file or directory itself (`vfs.walk`'s `objects`,
  `syscall.openObject`); every other call follows the link by its text,
  so `execve`, `chmod`, `chown`, `truncate`, `utimensat` and `chdir`
  through the link of a file with no name left (or of a pipe) are
  `ENOENT` where Linux acts on the object (`fexecve` of a file removed
  since is glibc's use of it), and so is a path that goes on below the
  link of a directory removed since. A file under an overlay that is
  still its lower layer's, opened again for writing through its link,
  is `EROFS` (the copy-up goes by a path). `/proc/<pid>/exe` leads to
  its object by a way of its own (`syscall.Named.exe_link`) and could
  go by this one; `/proc/<pid>/root` is a text; another process's
  links lead to their text alone, not to the object. Wanted when a
  program fails for one of them. *Done when*: `fexecve` of a file
  opened and removed runs it, and `chmod` and `truncate` through
  `/proc/self/fd/<n>` of a file removed since change it.
- [ ] **FS-63 A disk's partitions read again while it runs (`BLKRRPART`)**:
  the kernel reads a disk's table once, at boot. After `myos-install`
  writes a new one, `/dev/nvme0n1p1` and the rest are those of the old
  table (or none) until a restart, which is all the installer needs.
  `fdisk` and `parted` ask for `BLKRRPART` and get `ENOTTY`. The
  registry never takes a device away, so this needs partition devices
  that can go, refused while open or mounted (`EBUSY`, as Linux).
  - *Done when*: a table written from MyOS's prompt shows its
    partitions in `/dev` without a restart, and a mounted partition's
    disk refuses it.
- [ ] **FS-64 `lsblk` shows the disks and their partitions**:
  `/sys/block` lists the disks, each with its `size` and
  `device/model`, which is what `myos-install` reads. `lsblk` wants
  more of Linux's layout: a disk's `dev` (its number), its partitions
  as directories of its own (`nvme0n1/nvme0n1p1` with `dev`, `size`,
  `start`, `partition`), `ro` and `removable`, and `/sys/dev/block`
  with a link for each number. What else it reads is found by running
  it.
  - *Done when*: `lsblk` from Debian shows the disks and their
    partitions, with their sizes.
- [ ] **FS-65 A block device held by its writer**: the check runs one
  way only. A device opened for writing is refused while it, its disk
  or one of its partitions is mounted (`EBUSY`, `devnode.busy`), but
  once `myos-install` has a disk open for writing, nothing stops a
  mount of one of its partitions under it. Linux's answer is
  `O_EXCL` on a block device: held exclusively, refused to `mount` and
  to another `O_EXCL` open while held. Here: a count of writers on
  the device (and through it on its disk and partitions) that `mount`
  and `sysdisk` check, given back at the last close; `myos-install`
  opens with `O_EXCL`.
  - *Done when*: a kernel case opens a disk for writing, a mount of
    its partition is `EBUSY` until it is closed, and a second
    `O_EXCL` open is `EBUSY`.
- [ ] **FS-49 What `stat` says, the rest**: `/proc/<pid>/maps` gives
  `00:00 0` for a mapped file's device and inode where Linux gives them;
  an open file of `/proc` has the number `stat` of
  the path it was opened by gives, which for `/proc/self/stat` and
  `/proc/<pid>/stat` of one process are two; a mount point with a space
  or a tab in its path is not written as Linux writes it in
  `/proc/mounts` (`\040`).
- [ ] **FS-61 Hard links of FIFOs, sockets' names and device nodes**:
  `link` of one is `EPERM` on every filesystem (`syscall.linkTry`;
  `ramfs.link` and myfs's take regular files only), where Linux makes a
  second name for it. Wanted when a program links one (`cp -al` of a
  tree with nodes, `debootstrap`'s copies).
- [ ] **FS-62 A file of `/dev` mapped shared**: a regular file made in
  `/dev` reads and writes as one in `/tmp`, but `fs/devtmpfs.zig` gives
  no `map_page`, so `mmap` of it with `MAP_SHARED` fails where Linux
  maps it. Wanted when a program keeps such a file in `/dev` (`/dev/shm`
  is usually its own mount).
- [ ] **FS-51 Inode numbers for pipes, sockets and anonymous files**:
  `fstat` of a pipe, a socket, an `eventfd`, `epoll`, `signalfd` or
  `inotify` descriptor says inode 0 on device 0, where Linux gives each
  its own number (`get_next_ino`; `vfs.nextIno` here) on its pipefs,
  sockfs or anon_inodefs device, which `/proc/<pid>/fd` shows as
  `pipe:[n]` and programs compare to tell two pipes apart.
  - *Done when*: each says a number of its own, made once when it is
    made, and `/test/inodes` checks two pipes differ.
- [ ] **FS-40 Whiteouts on a myfs volume through the VFS**: a device's
  node on myfs is one through the VFS, but a whiteout is
  `What.kind` `.other` with `whiteout` set, and listings skip it: a
  program sees nothing there, where Linux shows a whiteout of an upper
  directory as a character device 0/0 (`stat`, `readdir` with
  `DT_CHR`, `unlink`). myfs itself gives them so (`Volume.lookup`,
  `readDir`); nothing needs them through the VFS while the overlay
  (`fs/overlay.zig`) is what reads a layer.
- [ ] **FS-50 A disk's own device number for what is mounted from it**:
  every mount is an anonymous device (major 0), a volume on a disk too,
  where Linux gives a file of one its block device's number (`st_dev`
  the `st_rdev` of `/dev/<name>`, and the same in
  `/proc/self/mountinfo`), which is how `df`, `findmnt` and `lsblk` find
  a file's disk. `dpkg` and `apt` only compare two files' devices
  (looked up in their sources, 2026-12-08). Wanted when a program that
  goes from a file to its disk is.
- [ ] **FS-42 A myfs below the overlay's top**: a listing's position
  holds a lower layer's own in 56 bits (`LOWER` in `fs/overlay.zig`),
  which EROFS's byte offsets fit and myfs's 62-bit ones do not: a myfs
  layer below the top ends its listing at the first entry past that
  (`rmdir`'s check that a directory is empty does not go by positions,
  and is right). Wanted once a writable layer lies over another, as the
  live session's changes in memory over a state (PROG-11) may.
  - *Done when*: the overlay's host test lists a middle myfs layer's
    names whole, resuming from every position.
- [ ] **FS-43 A directory of the state renamed over a name the image
  has**: `EXDEV` today (`fs/overlay.zig`, `roomForRename`), where
  overlayfs makes the moved directory opaque (a directory renamed onto
  a whiteout, or over an empty directory of the image's). One operation
  of myfs's that renames and sets the opaque flag together, so a crash
  leaves neither the image's names showing through nor the rename half
  done. (Opaque, the moved directory is still the state's alone, so it
  keeps its handle: what a walk from a held directory goes by,
  `lasting` in `fs/overlay.zig`.)
  - *Done when*: the host test's model renames such directories, and
    `myfs_persist` crash states keep the rename and the flag together.
- [ ] **FS-44 A copy-up that keeps the image's holes**: the overlay's
  copy of a file of the image (`copyData` in `fs/overlay.zig`) reads and
  writes every byte, so a sparse file of the image takes its whole size
  on the state once it is written to; Linux's copy-up skips holes
  (`SEEK_DATA`). Wanted once the image has large sparse files.
  - *Done when*: a sparse file of an EROFS image copied up takes the
    blocks of its data only, and reads back the same.
- [ ] **FS-45 Hard links of the image across a copy-up**: a file the
  image has under two names is copied up by one of them, and the other
  shows the image's file still (overlayfs's behaviour without its
  `index` feature); the overlay's record of an open file (`Follow`) is
  found by the inode, so a descriptor opened by the other name follows
  the copy. Wanted if a package's hard links are changed in place.
  - *Done when*: both names show the copy after one is changed, and
    `st_nlink` agrees, in the overlay's host test.
- [ ] **FS-46 A change through a descriptor of an image file whose name
  is gone**: `fchmod`, `fchown` and `futimens` through a descriptor open
  on a file of the image whose name was taken away (or now names
  another file) give `EROFS`; Linux copies such a file up too, with no
  name. Wanted if a program is found to do it.
- [ ] **FS-47 An open of the image's file without a record of its own**:
  each node the overlay hands out for a file of a lower layer is of a
  record on the heap (`Follow`, with its path), made at the open and
  looked for under a lock, so that the open file follows a copy-up; an
  `execve` of the image's program or a library opened by the dynamic
  loader pays it. To be measured; made cheaper if it shows (a record made only for a
  descriptor, or kept with the cache of names).
  - *Done when*: the cost of an open of the image's file over the overlay
    and without it is in [development](development.md), and the record's
    part of it is a task or is gone.
- [ ] **FS-8 Where the tail of myfs's `create` comes from**: a few
  creates take milliseconds (a commit every 8 MiB, or write-back, under
  the volume's lock): 10.2–10.7 µs on average and 9.9–10.0 µs at the
  99th percentile, so the mean is above nearly every call.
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
- [ ] **FS-159 myfs: small files kept in the tree**, as short links'
  targets are: a new kind of item under an incompatible feature flag,
  so a small file takes no block of its own and is read with its
  inode. A tree of many small files (Debian's `/etc`, `/usr/share`)
  takes a 4 KiB block a file today
  ([persistence](persistence.md#file-data)). When a volume's room or
  the reading of many small files is seen to matter. *Done when*: a
  file up to the size chosen holds no block, `fsck-myfs` checks the
  item, a volume without the feature is read and written as it is, and
  `native_create` and a read of many small files are measured before
  and after.
- [ ] **FS-160 myfs: a log for `fsync`**: a log's root in the
  superblock's unused bytes under an incompatible feature flag, so
  that `fsync` of one file writes that file's changes and not a whole
  commit. With much else dirty, one file's `fsync` writes all of it
  today. It is a second recovery path, and it must keep the promise
  that a `rename` is never on the medium before the writes before it,
  which is why there is none
  ([decisions](decisions.md#myfss-superblock-is-written-with-force-unit-access-not-a-log-for-fsync)).
  When a measured workload pays for whole commits at `fsync`. *Done
  when*: the crash replay passes with the log in every state, and
  `fsync_append` beside other writers is measured before and after.
- [ ] **FS-161 A repairing `fsck-myfs`**: the tool checks and repairs
  nothing, and a volume whose newest commit is damaged is refused
  ([persistence](persistence.md#the-tools-mkfs-myfs-and-fsck-myfs)). When a volume with data
  somebody needs is found damaged. *Done when*: for each kind of
  damage chosen as repairable (`check.zig`'s `Problem`), a host test
  damages a volume that way, the tool repairs it, and the checker then
  finds it whole.
- [ ] **FS-15 EROFS: lookups without the volume's mutex.** The volume never
  changes, yet each call into it takes turns at one mutex:
  `erofs_lookup` is 3.7 times Linux with one copy and 9.1 with 4, with
  one turn a lookup left under the VFS's cache of names
  (`erofsfs.nodeOf`, reading the inode; 2026-12-01). The latest runs
  have it at 2.3 and 8.4
  ([development](development.md#where-things-stand)). Readers
  of an image need no lock against each other beyond the caches they
  share (`erofsfs.zig`).
- [ ] **FS-36 EROFS: fragments** (`-Efragments`, `-Eall-fragments`): the
  tails of compressed files, or whole files, kept in one packed inode
  the superblock names. Refused today (`error.Unsupported`, `EIO` to a
  read; the reason in the file's top comment); `mkfs.erofs` does not
  make them unless asked. Needs a decoded extent of the packed inode
  kept for the files that share it.
  - *Done when*: every file of a `mkfs.erofs -zlz4hc -Efragments` and
    `-Eall-fragments` image of the test tree reads back as its source.
- [ ] **FS-37 EROFS: the other compression algorithms** (LZMA, DEFLATE,
  zstd: `-zlzma`, `-zdeflate`, `-zzstd`), each a decoder of my own in
  Zig with the bounds of the LZ4 one; refused today
  (`error.Unsupported`). When an image I must read uses one.
- [ ] **FS-38 EROFS: lclusters of more than one block** (`h_clusterbits`
  not 0, made by no `mkfs.erofs` today) **and the 48-bit layout's extent
  records** (`Z_EROFS_ADVISE_EXTENTS`); both refused today
  (`error.Unsupported`).
- [ ] **FS-39 EROFS: a pcluster decoded into all of its pages at once**,
  as Linux does, instead of each page from the extent's start or from
  where the last read of the volume stopped (`erofs.Decoding`): a read
  that goes backwards, or two files read in turn, decodes again what it
  had. To be measured first: the read of a compressed file against
  Linux's.
- [ ] **FS-16 The filesystem in memory: a file found without a scan.**
  `ramfs` keeps its entries in one list by path and looks through it for
  every lookup; under the VFS's cache of names only a file's node is
  asked of it (`tmpfs.lookup`: no handle for `vfs.Fs.node_of`, as a
  file's place in memory may be freed). A table by name, or a handle
  that stays good (a number the file keeps), when a program has many
  files in `/tmp`. Seen 2026-12-14: `dpkg --root` of the seed's 69
  packages (2,300 names) into a `tmpfs` took 55.8 s under the emulator
  in Debug, into a tree on the volume 39.5 s (with KVM 5.6 s and 6.2 s):
  the scans are what the emulator makes dear.
- [ ] **FS-17 EROFS: read-ahead by file** (`filemap.Fs.ahead`, as myfs and
  FAT32 have): `erofs_seq_read_cold` is 4.1–4.3 times Linux (63 µs a
  64 KiB call against 15 µs; myfs's is 1.33) with only the device's own
  look for sequences (2026-12-01).
- [ ] **FS-18 EROFS: devices, FIFOs and sockets of an image through the VFS**
  (the reader reads them; the VFS has no nodes for them outside `/dev`),
  and `EIO` rather than `ENOENT` for a file of a damaged or compressed
  image.
- [ ] **FS-20 `umount2` as Linux's**: `EBUSY` for a working directory or an open
  directory on the volume (only open files make it busy today), and
  `MNT_DETACH` for a mount that is no bind (a bind, and a mount that
  was moved or remounted in one table, is detached: `vfs.unbind`; any
  other is `EINVAL`).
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
  0.76 ms, 1.75 times, and 1.4–1.5 times with 4 threads. Not profiled.
- [ ] **FS-26 FAT32: a page not yet cached filled without the volume's lock
  held across the read from the disk** (`fatfs.objectRead`): random reads
  from the disk with 4 copies are 4.9–5.0 times Linux (1.1–1.3 with one;
  2026-12-01), each thread's miss waiting for the others'. With 4 copies
  `vfat_rand_write` is 2.0–2.5 times and `vfat_create` 1.65–1.72, every
  change taking the same lock. myfs's way (its readers share a
  reader-writer lock, `sync/rwlock.zig`, and fill pages in parallel: 4
  copies are 1.65 times Linux) would fit here.
- [ ] **FS-27 FAT32: a cached read without the volume's mutex**: every `read`
  takes it to find the file's object (`fatfs.readUser`, `objectFor`),
  so `vfat_rand_read` is 1.26 times Linux with one copy but 2.1–2.4
  with 2 and 4 (2026-12-02), where myfs's, whose open file holds its
  object (`myfsfs.objectThrough`), is 1.2–1.9. The object held by the
  node once found, as myfs does.
- [ ] **FS-138 The walk of a path made plain, gone**: a path is walked
  as the program gave it (`vfs.walkGiven`: one copy, `.` and `..`
  walked, a link walked on from its directory), but not in a view that
  moves (`chroot`, `pivot_root`, `myos_view_move`), whose paths are
  made the paths they are before each pass (`viewmoves.moveIn`), nor
  for the interpreter and the libraries `execve` loads
  (`process.zig`, `Following`), nor in the kernel's own calls by a path
  (`vfs.followLinks`): those are made plain first (`vfs.normalize`) and
  walked by `vfs.walk`, which starts again from the root after a link
  and has `a/link/..` as `a`. So a `chroot`ed program still gets `..`
  after a link wrong, and there are two walks to keep alike. With the
  mount table taking over what `viewmoves.zig` does, when a
  root is a mount and no path is rewritten. *Done when*: `vfs.walk`,
  `Walker`, `spliceTarget` and `Path.plainOf` are gone, `/test/paths`
  passes inside a `chroot`, and the names' benchmarks are measured
  before and after.
- [ ] **FS-139 `..` by the directory's parent, not by the names again**:
  the walk of a path as given takes `..` by cutting the last name off
  the path walked so far and going through the names left again from
  the root or the held directory it began at (each a hit in the cache
  of names: `GivenWalker.stand`), so a path with k `..` after n names
  looks at some k times n names. A directory's parent kept with its
  entry in the cache of names (Linux's `d_parent`) makes it one step,
  and lets a path of a held directory with `..` in it go without the
  directory's text. When a program's paths with `..` are measured slow
  (a build's `../../include/...`).
- [ ] **FS-140 Linux's errors for a path that ends in `.` or `..`**:
  the last name of `rmdir("a/.")` is `.` on Linux (`EINVAL`), of
  `rmdir("a/..")` `..` (`ENOTEMPTY`), and a `rename` to or from either
  is `EBUSY`; here the walk comes to the directory the path names and
  the call acts on it by that name (`rmdir("a/.")` removes `a`,
  `rename("a/.", "b")` renames it). When a program is found to count on the error
  (`rm -r .` is refused by `rm` itself).
- [ ] **FS-71 `sync_file_range` on the range, and write-back started**:
  the call is there for dpkg, which asks for write-back to start on
  each file it unpacks (`SYNC_FILE_RANGE_WRITE`) and later waits
  (`WAIT_BEFORE`): started alone it does nothing here (the page cache
  writes back on its own), and with `WAIT_AFTER` it is a data sync of
  the whole file, not of the range. Starting the write-back of one
  object without waiting, and a sync of a range, in the page cache,
  when an install's time is looked into.
- [ ] **FS-72 Extended attributes**: the twelve calls are there and say
  there are none (`listxattr` 0, the others `EOPNOTSUPP`), which is
  what `tar`, `cp -a`, `ls -l` and dpkg accept. Kept on myfs (an item
  of its own beside the inode) when a program needs one:
  `security.capability` for a program given a capability instead of
  setuid (`ping` on Debian, now that permissions are enforced), `user.*` for a desktop's
  file manager. Who may set which, as Linux's `xattr_permission`:
  `trusted.*` only with `CAP_SYS_ADMIN` (and not read without it),
  `security.capability` with `CAP_SETFCAP`, `user.*` on files and
  directories by write permission (in a sticky directory, its owner or
  `CAP_FOWNER`).
- [ ] **FS-90 A tree node not in memory is read from the top of the
  call, not under it.** The deepest paths of the kernel stack all end the
  same way: a call into myfs through the overlay finds a node of the
  tree not in memory, and `Tree.load` reads it there, about 3 KiB below
  itself in a Debug build whichever way the read ends (the page cache's
  claim of the pages allocating; the wait for the device, into the
  scheduler; the decoded node's allocations; read-ahead's page). The
  frames above it were made small (2026-12-09,
  [testing](testing.md#stack-frame-check)): the suite's deepest is
  10.3 KiB of the 12 allowed, and cutting one of those tails alone gives
  nothing, since the others are within 200 bytes of it. The design that
  takes all of them, about 3 KiB off every such path: a lookup in the
  tree that meets a node not in memory returns "not loaded" with the
  node's place, the volume's operation unwinds to its top (it has
  changed nothing yet: the walk down comes before any change, as
  `walkDirty` does for `put`), reads and decodes the node there, and
  starts again. The same for EROFS's inode and directory blocks under a
  lookup. (The other way for the removal of a file's blocks under
  `rename` and `unlink`, the file made an orphan under the call and
  freed by the committer, was not taken: the space would be free only
  after the committer's round, so `statfs` after an `unlink` and a write
  that meets a full volume would both have to wait for it.) When the peak comes near the limit again, or the stack is to
  be made smaller.
- [ ] **FS-98 The pages of a removed file that were not yet written
  back give their room back with the file.** A myfs file written and
  removed before its pages were written into the volume (its last name
  gone with nobody holding it, or the last close of one removed while
  open) has its inode freed at once, but its pages stay in its object
  until the releaser has discarded it, and each is counted in
  `Volume.unwritten` until then: `statfs` shows them as taken (`free -
  unwritten`) and `keepRoom` counts them, for a few ticks (seen
  2026-12-09 on one CPU under TCG: 100 pages written, the file removed,
  100 blocks short until the releaser had run). A commit does not take
  them off either: `writeBackObjects` goes by the chains, which the
  object has left (`unchainObjects`). The fix: the object's pages
  counted out of the volume's group in the change that frees the inode
  (`pagecache_core.Object.group` taken from the object under the
  cache's lock, with what it counts), or the pages dropped by whoever
  freed the file, once its change is over. When a program is seen to
  meet it.
- [ ] **FS-99 A free at the deepest point, measured as an allocation
  is.** `heap.free` of a small block that finds its CPU's magazine full
  gives half of it back to the slabs under the heap lock
  (`halveMagazine`, `release`), and a slab all free goes back to the
  free list there (`insertFree`); a large block always goes to the free
  list. Which of these a free at the end of the deepest path is depends
  on what ran before, as it did for an allocation
  ([testing](testing.md#stack-frame-check), `MYOS_ALLOC_DEPTH`), and it
  is not measured: a case that measures a free into a magazine with
  room and one into a full one whose slab then goes back, the
  difference added to `MYOS_STACK_PEAK_GROWING` beside the allocation's;
  if it is the larger of the two, the halving on the CPU's interrupt
  stack as the search for a new slab is (`heap.zig`, `takeChunkAway`).
  When the peak comes near the limit again.
- [ ] **FS-92 The frames of the system calls that take a path.** What is
  left above a walk in a Debug build, where the next kilobyte is after
  FS-90: each system call that takes a path keeps the `Path.Result` and
  a copy of the `Path` (which carries a `vfs.Walked`) in its frame
  (`sysExecve` 560, `sysOpenAt` and `openCreated` 512, `sysStatfs`,
  `statPath`; an out-pointer instead of the result, in the 28 callers);
  `openNamed` 816 and `createOnce` 640; `vfs.walk` keeps its `Walk`,
  `Moved` and `Walker` (704) and `vfs.whatAt`, the walk of the calls
  that take a plain path, 512. When the peak comes near the limit again.
- [ ] **FS-32 An unmount that fails hides the mount for a moment.** `unmount`
  closes the slot before it looks whether the mount is held or busy, and
  opens it again if it is: a walk in between does not see the mount and
  finds what is under the mount point. Linux's `umount`
  of a busy mount hides nothing. A state of its own for "being
  unmounted", which walks see as mounted and wait out or take as busy,
  when a program is seen to meet it.
- [ ] **FS-162 `unlink` and `rename` have two speeds from boot to
  boot**: on one build `native_unlink` and `overlay_unlink` with one
  copy come out at either of two values in a boot (about 2080 or
  2720 ns, 2330 or 3030 ns), `native_rename` likewise (3300 or
  3590 ns), `overlay_lookup` with one copy near 530 or near 950 ns,
  and a cold listing through the overlay (`overlay_ls_lib_cold`) at
  the disk's two speeds. A median over
  a few boots falls on one or the other and reads as a change of a
  quarter. Find what differs between the boots (where the kernel's
  data or the files' blocks lie, most likely). *Done when*: the cause
  is known, and either the two speeds are one or the benchmark's
  result says which of the two a boot was.
- [ ] **FS-163 `native_create` as a checked user with 4 copies, 2.6%
  slower with no cause found**: since a made name's directory is
  checked by the words the walk read, `native_create` as user 1000
  with 4 copies is 2.6% slower (every median of the change above every
  one of the tree before), and with 2 copies by as much within the
  boots' spread (2026-12-14; the benchmark as it stands is in
  [development](development.md#permissions)). Whether
  it is where the code lies or how four copies take turns at myfs's
  change lock (20 µs a file against 3.6 alone) is not known. *Done
  when*: the cause is found and fixed, or shown to be the layout of
  the code.
- [ ] **FS-164 A first lookup of a name from the disk on myfs**:
  `native_lookup_cold` is 5.9 times ext4's (82 µs a name against 14 to
  19 µs; [development](development.md#where-things-stand)). Not
  profiled. When a cold start of a userland is looked into. *Done
  when*: what the 82 µs are spent on is known (the tree's nodes read
  one by one, most likely), and `native_lookup_cold` is measured
  before and after what is done about it.
- [ ] **FS-165 `ls -l` through the overlay by several copies at once**:
  `overlay_ls_bin` is 1.8 and 1.9 times Linux's with 2 and 4 copies
  and `overlay_ls_lib` 2.1 and 2.2 (1.13 and 1.36 with one;
  2026-12-13), not profiled; `native_stat` with 4
  copies is 3.0 times Linux's too, and every `lstat` here goes into
  myfs (FS-57). *Done when*: the two are profiled with 4 copies, and
  what the profile shows is fixed or is a task.
- [ ] **FS-166 `overlay_lookup` with four copies 1.5% slower since a
  view has one root, with no cause found**: some 25 ns
  (1847 to 1879 ns against 1827), on the one line where four copies
  meet at a lock, though no line of that path changed
  (2026-12-14): most likely where the kernel's data
  came to lie. *Done when*: which data moved is found and put right,
  or it is let go with the reason written down.

## Networking

Next free id: NET-40

*Planned*

- [ ] **NET-1 Per-core connection tables**: a connection's work on the CPU its
  program runs on, from the card's interrupt to the woken thread
  ([decisions](decisions.md#a-tcp-stack-of-myoss-own-in-the-kernel)). Needs a virtio-net
  queue pair per CPU (`VIRTIO_NET_F_MQ`, the device's hash steering, an
  MSI-X vector and a receive thread per queue); then the listener of a
  `SO_REUSEPORT` group chosen by the CPU a connection comes in on (Linux's
  `SO_INCOMING_CPU`), and the table split by CPU. Over loopback a
  connection's segments are already taken in on the CPU that sent them.
  Measured (2026-12-14): making connections, the stack's one lock is
  the cost. Eight programs connecting over loopback spend 69% of all
  CPU time waiting for it, and MyOS makes about 200,000 connections a
  second however many programs there are (Linux: 277,000 with eight);
  a connection with eight copies is 44 µs against 29. Every segment
  looks its connection up under that lock (`tcpIn`, `findConn`), and
  `tcpOpen` chooses the port and takes a slot under it. First, and
  measured alone: a segment's connection found without the stack's
  lock (a lock for each chain of the hash, or a read with none), and
  how long the lock is held at each place it is taken, which
  `/proc/lockstat` does not say. Then the tables for each core, if the
  first leaves a ceiling.
  - *Done when*: `tcp_connect` with 8 copies is within 1.2 times
    Linux's and no slower with one, measured after each step; for the
    tables for each core, a connection's segments from the card are taken in on
    the CPU its program runs on (counted in a QEMU case with several
    queues), and the HTTP benchmarks with 4 and 8 CPUs are measured
    before and after.

*When needed*

- [ ] **NET-35 Wi-Fi beyond a station's first join**: roaming and fast
  transition, 6 GHz, multi-link (MLO), power save beyond the
  firmware's, wake on wireless, an access point of MyOS's own with
  `hostapd`, enterprise EAP, A-MSDU, QoS (WMM), the control port's
  transmit status, `iwd` (D-Bus and `AF_ALG`).
  - *Done when*: each is a task of its own when something needs it.
- [ ] **NET-37 Packet sockets beyond `wlan0`'s needs**: packet sockets on
  `eth0` and `lo`, `PACKET_OUTGOING`, `PACKET_ADD_MEMBERSHIP`, the
  mapped rings and socket filters on them, `/proc/net/dev`'s counters,
  the other `RTM_NEWLINK` changes, and what `myos_socket_net` means on a
  packet socket (refused, or a filter by address).
  - *Done when*: each is a task of its own when a program needs it.
- [ ] **NET-39 AES-NI for Wi-Fi's ciphers**: CCMP and GCMP use a
  constant-time bitsliced AES, as the kernel keeps no vector state; the
  CPU's AES instructions with the vector state saved around them (as
  Linux's `kernel_fpu_begin`), measured against it.
  - *Done when*: the Wi-Fi test passes with AES-NI, and the bench shows
    the cost per frame of both.
- [ ] **NET-29 Where Unix and netlink sockets still answer otherwise
  than Linux's**: a stream socket connecting to a `SOCK_SEQPACKET`
  listener gets `ECONNREFUSED` (Linux: `EPROTOTYPE`); a netlink
  message to a port whose queue is full is dropped with `ENOBUFS` at
  the receiver (Linux makes the sender wait); `SO_RCVBUFFORCE` is
  taken but the queue stays 32 KiB; the parent-death signal is the
  process's, where Linux keeps one per thread and sends it when the
  thread that set it ends.
  - *Done when*: each answers as Linux's, with a ring-3 check for it.
- [ ] **NET-28 Socket calls where LTP found Linux's answer another**:
  `getsockname`, `getpeername`, `recvfrom` and `recvmsg` take an
  address length Linux refuses with `EINVAL`; `MSG_OOB` and
  `MSG_ERRQUEUE` are ignored and ordinary data is returned, where
  Linux has urgent data and an error queue (a program that asks for
  either and gets the stream reads what it did not ask for);
  `getsockopt` says `ENOPROTOOPT` where Linux says `EFAULT`,
  `EOPNOTSUPP` or `EINVAL`; `socketpair`, `connect`, `sendto` and
  `send` differ in the error for a few wrong calls; `SO_SNDBUFFORCE`
  and `MCAST_JOIN_GROUP` are `ENOPROTOOPT`. The two flags first:
  refuse them cleanly if they are not built.
- [ ] **NET-24 The other end of a Unix-domain socket as a pidfd**:
  `SO_PEERPIDFD`, `SO_PASSPIDFD` and `SCM_PIDFD`, which newer systemd,
  D-Bus brokers and polkit ask before falling back to the process's
  number (`SO_PEERCRED`). The pidfds are there (`pidfd.zig`:
  the process kept by a handle, not by its number), so it is a pidfd
  made for the peer and passed; until then the options are
  `ENOPROTOOPT`.
  - *Done when*: a server gets a pidfd of its client that stays the
    client's after the client has ended and its number is given again.

- [ ] **NET-23 A TCP connection's buffers as data comes**: every
  connection takes two buffers of 64 KiB from the heap when it is
  opened (`BUFFER` in `src/kernel/net/stack.zig`) and gives them back
  when it closes, whether it carries one byte or a megabyte: 1100
  short connections move 275 MiB through the heap. Linux takes memory
  for a socket's queues as segments come (`sk_buff`s), and its buffer
  sizes are limits, not what is taken. Buffers that start small and
  grow with what is queued, or come as segments do, would cut that.
  - *Done when*: a connection that carries a few bytes takes a few KiB
    or less (counted in a case), and the HTTP benchmarks are measured
    before and after.

- [ ] **NET-22 `ip_local_port_range` set, and UDP's error when no port is
  left**: the range (32768-60999, `tcp.PORT_FIRST`/`PORT_LAST`) is fixed
  and `/proc/sys/net/ipv4/ip_local_port_range` read only; Linux lets user
  0 write it (and `ip_local_reserved_ports`, `IP_LOCAL_PORT_RANGE` per
  socket). A UDP socket that finds no free port says `ENOMEM`; Linux
  says `EADDRINUSE` to `bind` and `EAGAIN` to a send or `connect` that
  chose one. *Done when*: a program that writes the range gets ports
  from it, and the two errors are Linux's (a ring-3 case).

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
  (a fixed 16), `SOCK_SEQPACKET` (with `SO_PEERCRED` and `SCM_CREDENTIALS`
  as the other two kinds have them), a socket's `d_type` in a listing (checked for `stat`
  only); more than 32 descriptors in one message (Linux: 253), descriptors
  with more than 64 KiB of a stream in one call, and given to a read that
  only looks (`MSG_PEEK`); a socket passed into its own queue and then
  closed is never freed (Linux collects such rings: `unix_gc`).
- [ ] **NET-15 Names**: `/etc/resolv.conf` is not in a listing of `/etc` (it is
  made when opened); `/etc/gai.conf` in the image; a name looked up
  through QEMU's name server and the host's (needs the network outside);
  Go's own resolver and .NET's `Dns` class tried; `search` and `domain`
  lines from DHCP's options. With Debian's tree the files of `/etc` are
  its packages' (the state lies over the whole tree): the kernel's
  `/etc/resolv.conf` is only what there is where no real one is.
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
- [ ] **NET-20 IPv6**: addresses, neighbour discovery, ICMPv6, and TCP
  and UDP over it, with what route netlink says of it (NET-17). When a
  network without IPv4, or a program that will not do without, is met.
- [ ] **NET-18 Route netlink between programs** (a message to another socket's
  port, to a group; device events have it) and other netlink families
  (`NETLINK_AUDIT`, ...): `ECONNREFUSED`, `EPERM` and `EPROTONOSUPPORT` now.
- [ ] **NET-26 Raw and packet sockets**: `socket(AF_INET, SOCK_RAW)` and
  `AF_PACKET` are `EPERM` without `CAP_NET_RAW`, as on Linux, and with
  it there are none (`EPROTONOSUPPORT`, `EAFNOSUPPORT`). `ping` needs
  neither (an ICMP datagram socket, anyone's); a DHCP client of
  Debian's (`dhclient`, `udhcpc`), `tcpdump` and `traceroute -I` need
  them. When one of those is run: a raw IPv4 socket that gets the
  packets of its protocol and sends with or without `IP_HDRINCL`, and a
  packet socket on an interface, both for a thread with `CAP_NET_RAW`.

## Memory and scheduling

Next free id: MEM-33

*Planned*

- [ ] **MEM-32 The quiet storage set with several threads under the
  preempt window**: one quiet run each (`tools/bench/run.sh
  --myos-only --only "native_"`, another build beside them) showed
  the window against the first-tick guard slower with 4 threads:
  `native_create` +100%, `native_unlink` +57%, the cold sequential and
  random reads +31% and +37%, `native_fsync_append` +13%, and
  `native_seq_read` +15 to 21% with 1 to 4. Measured before the timer
  was written only where set for later, which some of it may be.
  - *Done when*: three runs each on an idle host, the window against
    the first tick, and each benchmark more than 10% slower explained
    or made good.
- [ ] **MEM-6 The scheduler's lock under servers that wake threads**:
  one lock covers every CPU's ready queue
  ([decisions](decisions.md#a-ready-queue-for-each-cpu-under-one-scheduler-lock)).
  Measured 2026-11-28 on 8 CPUs it was 0.03% of the CPU time waited;
  measured 2026-12-14 with Go's `net/http` serving 4 and 8 copies it
  is 17 to 21% (ASP.NET, which spins in its own code and hardly wakes
  threads through `futex`, 8.5 s of 120 with 8 copies). Go makes about
  four times the `futex` and `nanosleep` calls for a request that it
  makes on Linux; a sleep of under 2 ms gives the CPU away and comes
  back, which is where they come from. First a clean measurement
  (nothing else running on the machine) of where the lock is waited
  for and by which calls; then a lock for each queue, with wake-ups
  and stealing taking two in a fixed order, if that is what it shows.
  - *Done when*: the measurement is in
    [development](development.md#where-things-stand), and with what
    it led to `http_go` with 4 and 8 copies waits under 5% of the CPU
    time for the lock, with one copy no slower.
- [ ] **MEM-26 An idle CPU 0 wakes once a second**, for the test
  kernel's watchdog (`IDLE_MAX_NS`).
  - *Done when*: outside the test kernel an idle machine takes no
    timer interrupt it has no timer for.
- [ ] **MEM-23 More than 1024 processes below `init`**: a `fork` is
  refused with `EAGAIN` when any ancestor has 1024 descendants
  (`Limits.max_descendants`, `process.zig`), `init` too, and only
  `init` could raise its own: 1024 for the whole machine, where Linux
  counts `RLIMIT_NPROC` for each user, lets user 0 past it and has
  `threads-max` follow the memory. `hackbench 50 process 1000` fails,
  `ulimit -p` changes nothing, and what it leaves blocked makes every
  later `fork` fail until it is killed. The descendant count also does
  not hold a process that forks and exits at once: the child moves to
  the adopter and the count goes off the old ancestors
  (`reparentChildren`), so six such loops with `RLIMIT_NPROC` 64 in
  `/test/login` are not held by it. Linux counts `RLIMIT_NPROC` for
  each real user (`EAGAIN` at `fork` and `clone`; `CAP_SYS_RESOURCE`
  and `CAP_SYS_ADMIN` pass it; the count moves with the real user at
  `setuid`), beside or in place of the descendant charge.
  - *Done when*: the machine's ceiling follows its memory as Linux's
    `threads-max` does (and is no larger), `RLIMIT_NPROC` is a user's
    limit that user 0 passes, `hackbench 50 process 1000` runs on
    2 GiB, running out is still a clean `EAGAIN`, a ring-3 check shows
    fork-and-exit loops held by a user's `RLIMIT_NPROC`, and
    `/test/login` with the fork refusal at a session's end taken out
    fails by its check number (115) instead of running out of memory.
- [ ] **MEM-28 An ended process's memory given back at its end, not when
  it is waited for**: six processes that each fork and exit at once,
  killed with their session in `/test/login` while the fork refusal
  was taken out, used up the machine's memory within a second or two
  ("no memory for the page it touched ... the machine has 0 free")
  with some 6 to 12 of them alive at a time. In the test kernel no
  `init` adopts orphans (`init_process` is null), so an orphan goes to
  the ended process's parent (`reparentChildren`), there the test
  process, which collected them every 50 ms; what piles up meanwhile
  is ended processes not yet waited for. Not yet measured: how many,
  and how much each one holds. Linux frees the address space, page
  tables and files at exit (`exit_mm`, `exit_files`); a zombie keeps
  only its small record.
  - *Done when*: an ended process keeps only its record until it is
    waited for (its address space, page tables and descriptors given
    back at its end), and a ring-3 check of a fork-and-exit loop whose
    orphans are collected slowly shows memory not growing with them.

*When needed*

- [ ] **MEM-31 The CPUs' TSCs compared with each other at each watch look**:
  the watch of a TSC that is not invariant compares it with the HPET
  on CPU 0 alone. Linux's clocksource watchdog also compares the other
  CPUs' TSCs with CPU 0's, so a TSC that drifts apart on another CPU
  after bring-up is left too.
  - *Needs* nothing. *Done when*: each look compares every CPU's TSC
    with CPU 0's, as Linux's does, a CPU whose TSC parts makes the
    clock leave the TSC, and a test that skews one CPU's TSC sees it.
- [ ] **MEM-27 A short sleep on an idle virtual machine, early by what
  the host takes to wake**: under KVM a sleep of a few milliseconds
  ends about 325 µs late (`sleep_late_5ms` 381 µs, Linux 71 µs) because
  the host's package goes to a deep idle state while every virtual CPU
  idles; Linux's figure is lower only because its other virtual CPUs
  wake often. A per-CPU average of how late the timer interrupt comes
  after a long halt (1 ms or more) would let the timer be set that
  much earlier for such halts, with polling and a short halt for the
  rest: up to about 300 µs of CPU per long sleep, a power cost Linux
  does not pay.
  - *Done when*: `sleep_late_5ms` is within 1.5 times Linux's on an
    idle host, and an idle machine burns no more than that per timer.
- [ ] **MEM-24 Mappings where LTP found Linux's answer another**: a
  `MAP_GROWSDOWN` mapping does not grow (a touch below it is
  `SIGSEGV`; old thread libraries and some runtimes' stacks ask for
  it); `MAP_32BIT` is ignored; `mmap` says `EACCES` in one case where
  Linux says `EINVAL` and `EINVAL` in one Linux takes (`mmap06`,
  `mmap20`); `msync` takes one invalid case; two mappings beside each
  other with the same rights show as one in `/proc/self/maps` where
  Linux shows two (`vma01`); `mtest05` got `ENODEV` from `mmap` in
  one of six cases, not looked up. When a program depends on one;
  the `ENODEV` to be looked up first.
- [ ] **MEM-15 The frames left on the deepest paths**: what the
  suite's deepest chains still have that is large
  ([testing](testing.md#stack-frame-check)), none of it on
  the deepest one now (a page of a file read from myfs under a path's
  copy from user memory, 10744 bytes with `-Dstack-probe`). A view's
  move that binds a directory: `syscall.sysViewMove` 1376 bytes,
  `viewMoved` 752, `vfs.newBound` 1344, `bindAt` 816, `holdDir` 832.
  The text of a file of `/proc`: `procfs.statusText` 2008 and
  `smallText` 1848 under `syscall.openGenerated` 928, with the
  standard library's formatting below them (some 2.5 KiB to the
  allocation). A test's own frame under a cold lookup
  (`main.erofsVolume` 2592). And `evdev_core.indexIn` reads its number
  with `std.fmt.parseInt`, 740 bytes deep (a parser written by hand
  would take other texts than it does). When one of them is the suite's deepest
  again, or the peak comes within 1 KiB of the 13312 the tests allow.
- [ ] **MEM-12 `execve`'s arguments copied once, into the new stack**:
  the strings are copied from the caller into the kernel's heap
  (`syscall.copyStringList`, up to 2 MiB with their pointers), then laid
  out in a second block on the heap (`process.writeStartupData`, up to
  `START_MAX`), then copied to the new program's stack pages: two
  copies and up to about 4 MiB of heap for a moment, each `execve`.
  Linux copies them once, straight into the new stack's pages
  (`copy_strings`). Worth it when a benchmark of `execve` with large
  arguments (`xargs`, a package's script over a directory) shows the
  copies, or the heap is short of the room.

- [ ] **MEM-1 TSC-deadline mode's errata and a way to refuse it**: Linux turns
  the mode off on some Intel server CPUs with old microcode (Haswell-X,
  Broadwell-X, Skylake-X: `apic_check_deadline_errata`) and has
  `lapic=notscdeadline`; MyOS trusts CPUID. A list of the same, and a
  kernel option to force count mode, once MyOS runs on such hardware.
- [ ] **MEM-2 The clock watched after bring-up**: the TSCs are checked as each
  CPU comes up, and KVM's word that it keeps them in step
  (`PVCLOCK_TSC_STABLE_BIT`) is read then; nothing looks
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
    [decisions](decisions.md#no-kernel-page-table-isolation)): PCID needs a flush generation per address
    space and a tag cache per CPU, for a gain that has to show in a
    workload of many processes on few CPUs first.
- [ ] **MEM-9 Setting the clock**: `settimeofday`, `clock_settime`
  (`CLOCK_REALTIME`), `adjtimex` and `clock_adjtime` are not there
  (`ENOSYS`); the wall clock is the firmware's at boot plus the
  monotonic one (`clock.wall_offset_ns`). To do when a program sets the
  time (an NTP client, `date -s`): the offset changed under a lock, the
  vDSO's copy of it with it (`clock.vdsoState`), timers on
  `CLOCK_REALTIME` with an absolute time (`clock_nanosleep` with
  `TIMER_ABSTIME`) looked at again; each call refused without
  `CAP_SYS_TIME` (`EPERM`) as Linux, `adjtimex` reading for anyone.
- [ ] **MEM-10 Real-time and other scheduling policies**: every thread
  is `SCHED_OTHER`; `SCHED_FIFO` and `SCHED_RR` are asked as Linux asks
  them (`EPERM` without `CAP_SYS_NICE` past `RLIMIT_RTPRIO`) and then
  refused (`EINVAL`), `sched_get_priority_max` says nothing of them,
  and `SCHED_BATCH`, `SCHED_IDLE`, `SCHED_RESET_ON_FORK` and
  `sched_setattr` are `EINVAL`. When a program needs them (PipeWire and
  `rtkit` ask for real-time threads, and go on without): the policies in
  the scheduler, with Linux's rules for leaving one
  (`user_check_sched_setscheduler`, `cred.mayRealtime`) and
  `RLIMIT_RTTIME`.
- [ ] **MEM-11 `mlockall`, `munlockall` and pages made at `mlock`**:
  `mlock`, `mlock2`, `munlock`, `MAP_LOCKED` and a locked mapping that
  `mremap` grows are counted against `RLIMIT_MEMLOCK` as Linux's
  (`Region.locked`); `mlockall` and `munlockall` are not there
  (`ENOSYS`), and a lock does not make its pages at once (memory is
  never paged out, but a page not yet touched can still fail to be
  had). To do when a program locks all its memory (`cryptsetup`, a
  real-time audio server): `MCL_CURRENT` over every region,
  `MCL_FUTURE` marking what `mmap`, `brk` and the stack's growth make
  from then on (`EAGAIN` past the limit, as Linux's
  `mlock_future_ok`), `MCL_ONFAULT`; and the pages of a locked range
  made at the call, as Linux's `populate_vma_page_range`.
- [ ] **MEM-16 What a Debian `bash` takes beyond Linux's**: a
  `bash -c` of Debian's takes 615 kB a process here and 320 kB on
  Linux (`sleep` 138 kB against 151 kB;
  [development](development.md#where-things-stand)). MyOS's figure has
  the kernel's own pages for the process in it (16 KiB of kernel
  stack, the `Process`), Linux's has not; the rest is not accounted for. *Done when*: what
  the difference is made of is written down, and what of it is waste
  is gone or is a task.
- [ ] **MEM-17 A timer queue for each CPU**: CPU 0 runs the one timer
  queue under the one timer lock, and every CPU arms its timers
  through it (`timer.zig`). A queue and a lock for each CPU, when a
  measurement shows timers armed often from every CPU waiting for the
  lock. The callbacks are safe either way (`timer.WakeTimer`).
- [ ] **MEM-18 The process-tree lock made finer**: one lock
  (`process.tree_lock`) covers parent and child links, counts, exit
  statuses and waiters, so `fork`, `execve`, `exit` and `wait4` of
  unrelated processes all take it. A lock for each process's children,
  say, when a benchmark of `fork` or `wait4` on many CPUs shows the
  waiting.
- [ ] **MEM-19 Extended state restored on the return to user mode**:
  a switch saves a user thread's x87, SSE and AVX state with XSAVEOPT
  where the CPU has it, and restores it at the switch in. Linux
  restores only on the return to user mode, and not at all when the
  CPU still holds that thread's state
  ([research](research.md)). When a benchmark of switches between
  kernel work and one user thread shows the restore.
- [ ] **MEM-20 LLFree's bitmap behind the pages' caches for each
  CPU**: free pages are one bitmap behind caches for each CPU
  (`pmm.zig`). If finding a free 2 MiB frame in it ever shows in a
  benchmark, LLFree's lock-free bitmap with reservations for each CPU
  is the candidate ([research](research.md#llfree-usenix-atc-2023)).
- [ ] **MEM-21 Zeroed pages kept ready**: `MADV_DONTNEED` followed by
  a touch is the path Go's and .NET's collectors take, and the fault
  zeroes its page under the address space's lock. A stock of zeroed
  pages, when that fault shows in a benchmark (the flushes of the same
  path are MEM-4).

## Views, rights and profiles

Next free id: VIEW-62

The tasks here are of two layers, kept apart
([decisions](decisions.md#two-layers-linuxs-access-control-as-abi-views-around-it)):
Linux's access control, built as Linux has it, and views, rights on
descriptors and the network grant around it, which can only refuse
more.

*Planned* ([decisions](decisions.md#security-by-design-views-rights-and-the-network-grant))

- [ ] **VIEW-8 Who may change the system**: the person at the desktop
  is not user 0, and installing changes the whole system. The rule is
  MyOS's own and is decided with where programs come from: what a
  session's view lets a program that became user 0 change (the system's
  tree, for that command and what it starts, and nothing of another
  person's), how the person is asked where the view, not the password,
  is what stands in the way, and that a person's shell held by the
  default profile stays held through `sudo` until this says otherwise.
  Debian's `sudo`, `su` and `pkexec` are one way in, not what this is
  built for
  ([decisions](decisions.md#two-layers-linuxs-access-control-as-abi-views-around-it)).
  - *Needs* PROG-60. *Done when*: a person who is not user 0 cannot
    change the system as they are, can through the way decided, and a
    program they run cannot do so without them.
- [ ] **VIEW-59 The ready profiles corrected against a session that
  runs**: "graphical app" and "compositor" are written from what is
  known, and "command" lets a program read all of `/proc` and `/run`,
  wider than it needs. With the first session (sway, in the `desktop` scenario): what a
  compositor, its programs, D-Bus and a portal open and whom they
  start, a render node only where the GPU is granted, and a program
  held by a profile reaching the session's sockets, which a view of
  its own does not see today (abstract names bound in a wider view).
  - *Done when*: sway and foot run held by their
    profiles, and each grant in the ready profiles is one a program
    was seen to need.
- [ ] **VIEW-60 The table loaded again when people or the system's
  tree change**: a person's home and the system's top-level
  directories are in the table as they were when it was loaded, so a
  user added since has no home in the default, and a new top-level
  directory is not seen, until `profiles load` runs again.
  - *Done when*: a user added while the system runs gets their home in
    the default without a restart (the loader told by whatever adds a
    user, or the kernel asking).
- [ ] **VIEW-25 A change of a file's mode or owner decided in the
  filesystem's own step**: `chmod`, `chown` and the clearing of the
  set-ID bits by a write (`syscall.removePrivs`) read the file's mode
  and owner, decide, and then set the new value in a second call to the
  filesystem. The object is the same in both (`vfs.setModeChecked`: by
  its handle, or refused if the name names another), but a change of the
  same file between the two (another `chmod`, a `chown` by user 0) is
  not seen: a `chmod` decided for the old owner lands after the file was
  given away, and a write's clearing of the bits writes back the mode it
  read, undoing a `chmod` made meanwhile. Linux decides under the
  inode's lock.
  - *Done when*: the filesystems' `set_mode` and `set_owner` (by name
    and by node) take the decision (or the mode expected) and make it
    under their own lock, and a ring-3 case running a `chmod` against
    concurrent `chown`s and writes many times never ends with a mode
    neither call would have given.
- [ ] **VIEW-26 Pipes and sockets owned by who made them**: Linux gives
  a pipe's and a socket's inode its maker's filesystem user and group;
  `fstat` of one says user 0 here, `fchown` asks Linux's rule as if the
  caller were the owner and keeps nothing, and `fchmod` of a socket is
  taken and not kept.
  - *Done when*: a pipe and a socket keep their maker's user, group and
    bits; `fstat` says them, and `fchown` and `fchmod` of them by
    another user without the capabilities are `EPERM`, from ring 3.

*When needed*

- [ ] **VIEW-61 A revoke ends a wait on either of a call's two files**:
  a thread records only the open file of its last `getFile`, so in a
  call through two descriptors (`sendfile`, `splice`, `copy_file_range`)
  a revoke of the first does not end a wait under way.
  - *Done when*: a `splice` blocked on its input pipe ends with `ENODEV`
    when that pipe is revoked, in a ring-3 check.
- [ ] **VIEW-34 `/proc/<pid>/mem`**: Linux reads and writes a
  process's memory through it for whoever may attach to it
  (`PTRACE_MODE_ATTACH_FSCREDS`, at `open`); MyOS has no `mem` at all.
  Debuggers and `gcore` use it.
  - *Done when*: user 1000 reads and writes another of its own dumpable
    processes' memory through `mem`, and is refused user 0's
    (`EACCES`), from ring 3.
- [ ] **VIEW-35 `fstat` of an open text of `/proc`**: `stat` of
  `/proc/<pid>/status` says the process's user and Linux's bits, but
  `fstat` of it once open says user 0's and 0444 (the open file's node
  is the text's, not the filesystem's).
  - *Done when*: `fstat` and `stat` of every text of `/proc/<pid>` say
    the same owner and mode, from ring 3.
- [ ] **VIEW-39 vfat's `showexec` and `quiet`, and a `chmod` it cannot
  keep**: the options are taken and change nothing (Linux: `showexec`
  gives the execute bits only to `.EXE`, `.COM` and `.BAT`; `quiet`
  makes a refused `chown` and `chmod` succeed); a `chmod` whose bits a
  FAT volume cannot hold is `EPERM`, where Linux's
  `fat_sanitize_mode_change` leaves the mode and returns 0.
  - *Done when*: the three behave as Linux's, from ring 3 on the test
    disk's FAT32 volume.
- [ ] **VIEW-40 Hard links to FIFOs, sockets and device nodes**: `link`
  of one is `EPERM` always; Linux makes them (with
  `fs.protected_hardlinks`, only for the owner or `CAP_FOWNER`:
  `cred.mayLink` already says so).
  - *Done when*: `link` of a FIFO and a device node on `/tmp` and myfs
    works for its owner and is `EPERM` for another, from ring 3.
- [ ] **VIEW-41 `O_NOATIME` kept with the open file**: it is checked at
  `open` and `F_SETFL` and then forgotten: `F_GETFL` never says it, and
  no access time is kept anyway (myfs and `/tmp` keep none from
  reads).
  - *Done when*: `F_GETFL` says `O_NOATIME` where it was given, as
    Linux's.

- [ ] **VIEW-30 A mount table as large as memory allows**: the machine's
  mounts are 32 slots (`vfs.MAX_MOUNTS`), every table's together (a
  table is a bit for each slot), which twenty mounts in one view beside
  the boot's fill; Linux has no fixed limit (`mount-max`, 100000 a
  namespace). To do: slots that grow (the mount points' line,
  `mountpoints.zig`, says a slot in a cache line for 32 of them; more
  need a second level, or a table of its own per view), with the walk
  as fast as it is with 32 (`native_lookup`, `overlay_lookup`).
  A bind, a moved mount and a mount remounted in one table of two
  each take a slot too (`vfs.bind`).
  - When a sandbox or a desktop session needs more than a dozen
    mounts of its own beside another's.
- [ ] **VIEW-33 `umount` of a mount another table holds too, busy by the
  caller's table alone**: a mount two tables hold is one slot, and
  `umount2` of it in one says `EBUSY` while a directory of it is held
  or a file of it open by a process of any table (`vfs.unmountFrom`);
  Linux says it by the mount of the caller's namespace alone (each
  namespace has its own `struct mount`). To do: holds counted per
  table (a held directory, an open file knowing the table it was
  reached through), or a slot made for each table that holds a mount
  once one of them unmounts it.
  - When a program meets it (a container's runtime unmounting what its
    host has busy).
- [ ] **VIEW-42 A file mounted on a file**: `mount` with `MS_BIND` of
  what is no directory is `EINVAL` (onto a directory `ENOTDIR`, as on
  Linux); Linux binds a file, a device's node or a socket's name onto
  a file. A mount point is a directory everywhere here (the walk goes
  into a mount at a name and asks it for `/`; `subtree.zig` shows a
  directory). To do: a mount whose root is a file (the walk ends at
  the mount point with the file of the source, by its handle), listed
  with its root in `mountinfo`.
  - When a sandbox binds one (`bwrap --bind` of `/etc/resolv.conf`, a
    container runtime's `/etc/hosts` and `/dev/null` over a file).
- [ ] **VIEW-43 A mount on a mount point**: `mount` with `MS_BIND` or
  `MS_MOVE` onto a directory that is a mount point of the caller's
  table already is `EBUSY`, so a bind of a mount point onto itself
  (`mount --bind / /`, `mount --rbind /sys /sys`) and a second mount
  over a first are refused; Linux lays the new mount over the old one,
  which shows again when the new one is unmounted. A table holds one
  mount at a path (`vfs.sees` takes the longest path; two at one path
  are not told apart). To do: an order among the mounts at one path
  (the last made is walked into), kept by the table, and `umount2`
  taking the top one.
  `pivot_root` with a `put_old` that is a mount point is `EBUSY` for
  the same reason. `bwrap` itself mounts its base, a `tmpfs`, over
  `/tmp`, which is a mount point: its sequence runs here with the base
  on a directory below it (`/test/binds`), and `bwrap` as it is built
  needs this task.
  - When a program does it (a container runtime that binds its root
    onto itself where that root is a mount point already).
- [ ] **VIEW-50 A directory held across `pivot_root` reaches its tree**:
  a directory of the old root held open across `pivot_root` (or the
  working directory, by `fchdir`) is said by its path as it was, which
  `getcwd` gives after "(unreachable)", and `umount2(".", MNT_DETACH)`
  from it detaches the old root (`unmountStacked`). A path relative to
  it is walked by that text in the caller's table, where the old
  root's mounts are no more: it names nothing, where Linux reaches
  the old tree through the directory for as long as it is held. The
  same for a directory held across `umount2` with `MNT_DETACH` of a
  bind, and for another process of the pivoted table that worked
  elsewhere in the old root than at its top, or had a root of its own
  there outside the new root (`chroot`): the caller's working
  directory is moved below `put_old` (`syscall.zig`'s `pivotTo`), theirs
  is the path it was, which names nothing once the old root's mounts
  left the table, where on Linux each stays where it is, in the old
  root at `put_old`. To do: a held directory names its mount, not only
  its path.
  - When a runtime reads from the old root after its pivot (runc,
    bwrap and systemd-nspawn only change to it and unmount), or pivots
    beside a process that works below the old root.
- [ ] **VIEW-51 `chmod` and `chown` of a filesystem in memory's own
  directory**: the directory a `tmpfs` is mounted with has the bits and
  owner its `mode=`, `uid=` and `gid=` gave (`ramfs.zig`'s `root_mode`),
  `/tmp`'s 1777 and user 0, and `chmod` or `chown` of it is `EINVAL`
  (`ramfs.setMode` of the root); Linux changes them. To do: the two
  for the root, told to the names kept above the mount (a mount
  point's bits are its filesystem's root's, `FS-57`).
  - When a program does it (`systemd-tmpfiles`, `install -d -m` onto a
    mount point).
- [ ] **VIEW-52 The old root on top of the new one is no mount**: after
  `pivot_root(".", ".")` the old root is not in the table at all (the
  table's view keeps that it is to be detached, `view.View.stacked`),
  so `/proc/self/mountinfo` has one line for `/` where Linux has two
  until the `umount2`, and the mounts of the old root are taken out of
  the table at the pivot, not at the `umount2`.
  - When a program looks between the two calls.
- [ ] **VIEW-44 `MS_REMOUNT` of the filesystem: read-only and back, and
  its options**: `mount` with `MS_REMOUNT` and without `MS_BIND` sets
  the mount's own flags (`vfs.remountFlags`), but asking a filesystem
  that takes changes to be read-only is `EBUSY`, and one that is
  read-only stays so whatever is asked (as EROFS on Linux; myfs and
  FAT32 mounted read-only would become writable there); the data
  (`size=` of a tmpfs, FAT's `uid=`) is not read. Linux's `do_remount`
  makes the superblock read-only once no file is open for writing
  (`EBUSY` else) and what it holds is written out. To do: an
  `Fs.remount` for myfs and FAT32 that refuses while a file is open
  for writing or mapped shared and writable, commits or flushes, and
  refuses writes from then on; and the way back.
  - When a program needs it (`mount -o remount,ro /` before a
    filesystem check or at shutdown by an init system).
- [ ] **VIEW-45 A bind busy and found as Linux's mount is**: a bind is
  unmounted while a file is open through it (its filesystem stays
  while the mount it was made of does; a held directory or a working
  directory does make it `EBUSY`), where Linux says `EBUSY`; a mount
  two tables hold that one of them remounts (`MS_REMOUNT | MS_BIND`)
  or moves becomes a mount of that table's own, and the directories
  held and files open through the old one stay with it and its flags;
  `rename` and `link` between two mounts of all of one filesystem at
  paths of the same length go through, where Linux says `EXDEV`
  (`vfs.renameOnce` tells mounts apart by their filesystem and the
  length of their path). To do: with VIEW-33, the holds of a mount
  counted per table and per mount, and the two names of a `rename`
  compared by their mounts.
  - When a program meets one of them.
- [ ] **VIEW-46 A bind of a directory asked by handles, not by a path
  put together**: a bind of a directory of a mount (`subtree.zig`
  followed by `vfs.boundWhere`) asks its filesystem by the path of the
  directory as it is now with the rest after it, so a name looked up
  through the bind while the directory is being renamed elsewhere may
  be `ENOENT` once (the path was the old one), and each call copies
  the path; the mounts of one filesystem tell each other of a changed
  name by translating its path into each mount (`vfs.kinForget`: 12
  KiB taken for a moment at each change in a filesystem with binds;
  without that memory those mounts keep no names from then on), and
  a filesystem whose handles are used again (FAT32) keeps no names at
  all while a bind of it is mounted. To do: the bind's root as a
  handle the calls start from (`Fs.what_in`, `Name`), and one cache of
  names for a filesystem however often it is mounted.
  - With FS-52 (a file is an object, not its path), or when a profile
    shows a bind's lookups.
- [ ] **VIEW-47 A change of the mounts of one filesystem that waits
  rather than spins**: making or taking away a bind closes every mount
  of its filesystem to changes of names for a moment
  (`vfs.closeKin`), and waits for the changes under way in them by
  spinning; a change that waits long (a `rename` behind a slow device)
  holds the CPU of whoever binds. To do: a wait that sleeps, or the
  count of changes kept for the filesystem instead of each mount.
  - When a profile or a stall shows it.
- [ ] **VIEW-53 A descriptor table of one thread's own
  (`CLONE_FILES`)**: `unshare(CLONE_FILES)` beside other threads is
  `EINVAL`, and `clone` of a thread without `CLONE_FILES` shares the
  table all the same; Linux gives the thread a copy of the descriptor
  table, as it gives a mount table, a root and a working directory
  (which a thread can have for itself here, `process.ThreadFs`). The
  table, its close-on-exec flags and its lock
  are the process's (`Process.files`, `fd_info`, `files_lock`, some
  140 uses in `process.zig` and `syscall.zig`). To do: the table
  reached through the thread as the view is, a copy made at `unshare`
  and at `clone`, `execve` taking the calling thread's, record locks
  and `close_range(CLOSE_RANGE_UNSHARE)` going by the table. `clone`
  of a process with `CLONE_FS` gets a copy too where Linux shares
  (syscalls.md): the same change, between processes.
  - When a program needs it (none seen: Go's runtime and the container
    tools unshare the mounts, not the descriptors).
- [ ] **VIEW-54 A thread's own mounts and directory in `/proc`**:
  `/proc/<pid>/mountinfo`, `mounts`, `cwd` and `root` say the process's,
  which is its main thread's, as on Linux; a thread that has its own
  (`unshare(CLONE_NEWNS)` beside other threads) reads its own on Linux
  through `/proc/thread-self` and `/proc/<pid>/task/<tid>/`, which here
  have `comm`, `stat` and `status` only, and there is no
  `/proc/thread-self` (Go's `moby/sys/mountinfo` reads
  `/proc/thread-self/mountinfo` and falls back to `/proc/self`, where
  it then reads the main thread's mounts). `/proc/self/root` says `/`
  whichever thread reads it. To do: `thread-self`, and `mountinfo`,
  `mounts`, `cwd` and `root` in a thread's directory, from that
  thread's own (`process.ThreadFs`).
  - When a program reads them (a container tool written in Go that
    looks at its mounts after `unshare` on a locked thread).
- [ ] **VIEW-55 `pivot_root` of a table the caller's view does not
  own**: a pivot changes the table where it is only if the table is the
  caller's view's own (`unshare(CLONE_NEWNS)`, a first mount) or the
  view was made by a pivot of it (`view.inOwn`). A caller that sees the
  machine's table, or one whose view was made from the table's by a
  narrowing or a `chroot`, pivots a copy (`view.unshared`), as its first
  `mount` would be in a copy: the other processes of the table keep
  the table and their root, where Linux changes them all. To do, if
  wanted at all: the machine's table pivoted (an init that leaves an
  initramfs does it on Linux; here the kernel mounts the root), and a
  narrowed view's mounts and pivots in the table it was narrowed in.
  - When a program pivots for others from such a view (none seen: the
    container tools take a namespace first).
- [ ] **VIEW-56 A root above the pivoted one sees the new root in the
  old one's place**: a process of the table whose root is above the
  caller's (the caller did `chroot` into a mount, another did not)
  keeps its root, and the mounts outside the caller's old root stay
  (`vfs.pivotLeave` with `outside`); the old root's mounts leave, and
  the new root is seen from above where it was mounted, with the old
  root below it at `put_old`. On Linux the new root's mount takes the
  old one's place in its parent, so from above the old root's path
  shows the new root. To do: the new root's mount bound at the old
  root's path where a root above is left.
  - When a program looks from above (a runtime that pivots inside a
    `chroot` while its parent in the same namespace reads the tree).
- [ ] **VIEW-57 `getcwd` and `execve` beside a `pivot_root` of another
  process**: a call that began with the old root and finds nothing is
  made again by the new one (`syscall.Path`, `Reach.atEnd`), but
  `getcwd` reads the view and the working directory one after the
  other, and beside a pivot can say the new directory by the old root
  ("(unreachable)" and the path, once); and the walk `execve` makes for
  the program, its interpreter and a script's (`process.zig`'s
  `Following`) is not made again: `ENOENT` where the name is in both
  roots. To do: the two read together (`viewHeldOf` with the
  directory, under the descriptor table's lock), and the retry in
  `execve`'s walk.
  - When a program fails by it (it takes another process of the table
    in a system call at the moment of the pivot).
- [ ] **VIEW-58 `rmdir` of a directory that is a mount point in
  another table only**: `rmdir` is `EBUSY` for a directory that is a
  mount point, or has one below it, in any mount table that lives
  (`vfs.holdsMount` looks at every mount some table holds), also one
  the caller does not see.
  Linux refuses only a mount point of the caller's own namespace and,
  since 3.18, removes one that is a mount point elsewhere, detaching the
  mounts there (`detach_mounts`). To do: the caller's table decides, and
  the mounts of other tables at or below the directory are detached.
  - When a program removes a directory a container still has mounted
    (a runtime cleaning up a bundle while a namespace lives).
- [ ] **VIEW-36 `mprotect` adding `PROT_EXEC` to a file's mapping under
  a `noexec` mount**: `mmap` with `PROT_EXEC` of a file under a mount
  with `MS_NOEXEC` is `EPERM`, but `mprotect` of a
  mapping made without it adds `PROT_EXEC` all the same; Linux refuses
  it (`EACCES`, the mapping's `VM_MAYEXEC` cleared at `mmap`). To do:
  what a mapping may become kept with it at `mmap`, and `mprotect`
  asking it.
  - When a program depends on it (a sandbox's tests, LTP's `mprotect`
    cases).
- [ ] **VIEW-37 A read-only mount's `EROFS` in Linux's order for a name
  that is not there and a `rename`**: `unlink` and `rmdir` of a name
  that is not there under a read-only mount say `ENOENT` (Linux
  `EROFS`: `mnt_want_write` comes before the lookup), `rename` says a
  missing source's `ENOENT` before `EXDEV` and `EROFS`, and a `rename`
  between two read-only mounts says `EROFS` where Linux says `EXDEV`;
  `getxattr` family name errors come after the lookup. Where the
  filesystem itself is read-only (an EROFS volume, the boot's tree)
  and its mount is not, the calls that change say what they find
  before `EROFS`, as before mounts had flags: `unlink` and `rmdir`
  `EISDIR`, `ENOTDIR` and `EBUSY`, `rename` `EXDEV` (the `errors`,
  `files`, `tmp` and `fatwrite` cases expect that order today). To do:
  the
  mount looked at by the parent's walk before the last name is looked
  up, in `syscall.zig`'s `removeRefused` and `renameRefused`.
  - When a program or LTP's cases depend on the order.
- [ ] **VIEW-38 `statfs` of a filesystem with no numbers of its own**:
  an EROFS volume and `devtmpfs` have no `statfs` (`vfs.Fs.statfs`),
  and `statfs` says `TMPFS_MAGIC` and `ST_RDONLY` for them wherever
  they are mounted, a writable `devtmpfs` too; Linux says
  `EROFS_SUPER_MAGIC_V1` and the image's blocks, and `devtmpfs`'s
  `TMPFS_MAGIC` read-write. To do: a `statfs` for each, and the
  fallback's `ST_RDONLY` taken from whether the filesystem can be
  changed.
  - When a program looks at it (`df`, a package's check for room).
- [ ] **VIEW-21 Capabilities kept with a file**: `execve` of a file
  with `security.capability` (versions 2 and 3, the latter's root ID)
  gives its permitted, inheritable and effective sets by
  capabilities(7)'s formula (`cred.exec` takes them as empty today),
  ambient cleared and `AT_SECURE` as Linux; a file's capabilities
  cleared by a write and by `chown`; `setcap` (with `CAP_SETFCAP`) and
  `getcap`. Debian's `iputils-ping` gives `ping` `cap_net_raw+p` this
  way when it is installed.
  - *Needs* FS-72. *Done when*: Debian's `setcap` and `getcap` from
    `libcap2-bin` set and say a capability on myfs, Debian's `ping` run
    by `nobody` gets `CAP_NET_RAW` from its file, and the `userland`
    scenario installs `iputils-ping` and `libcap2-bin` to show both (a
    change of the archive, tools/archive/names.txt).

- [ ] **VIEW-3 seccomp filters**: `seccomp(SECCOMP_SET_MODE_FILTER)` and
  `prctl(PR_SET_SECCOMP)`, for programs that confine themselves. A
  filter is a small program (classic BPF: loads, jumps forward only,
  no loops) run on every system call's number and arguments; an
  interpreter for those in the kernel, checked when a filter is
  installed, with the actions Linux has (`ALLOW`, `ERRNO`, `KILL`,
  `TRAP`, `LOG`; `USER_NOTIF` and `TRACE` when something asks). When a
  package needs it (`bwrap`, which the portals and GTK's image loaders
  run, or a browser: about DESK-11 or DESK-42).
  - *Done when*: OpenSSH's filter and
    `bwrap`'s run as on Linux in QEMU, and a host test runs filters
    against a model of the interpreter.
- [ ] **VIEW-18 Landlock**: `landlock_create_ruleset`,
  `landlock_add_rule` and `landlock_restrict_self`, as Linux: a rule is
  of the directory a descriptor was opened on (the object, FS-52), its
  rights are Linux's (read, write, execute, make and remove by kind,
  refer), a refusal is `EACCES`, and layers add up. Beside views, not
  onto them: a view refuses with `ENOENT` and has no rights by kind.
  Which of Landlock's versions (its ABI number) is said to programs is
  decided here.
  - *Needs* FS-52. *Done when*: Landlock's own sandboxer
    sample and the kernel's selftests for the version said run as on
    Linux.
- [ ] **VIEW-19 User and process-ID namespaces**: `unshare` and `clone`
  with `CLONE_NEWUSER` (the maps of `/proc/<pid>/uid_map` and
  `gid_map`, capabilities that hold inside it only) and `CLONE_NEWPID`
  (a first process numbered 1, `/proc` of the namespace), which
  `bwrap`, Flatpak and browsers' sandboxes are made of; `CLONE_NEWNET`,
  `CLONE_NEWIPC` and `CLONE_NEWUTS` as far as those ask. Linux's user
  namespaces have been a steady source of privilege escalations
  ([research](research.md#security-and-the-process-model)): what a process
  in one may reach stays inside its view, whatever its capabilities
  there. When the first package needs them, with VIEW-3.
  - *Done when*: `bwrap --unshare-all` with a
    root of its own runs a program in QEMU as on Linux, and that
    program reaches nothing its starter's view does not have.

- [ ] **VIEW-10 Memory divided between unrelated programs**: accounting per view or
  profile (there are no users in the kernel) or per group of processes,
  with a share each cannot exceed. The per-process limits bound one
  program and what it starts; they do not stop it from using up memory
  other programs need.
- [ ] **VIEW-11 A process charged for the kernel memory it causes** beyond its
  pages: its process and thread structures, saved x87/SSE/AVX state,
  open-file records, pipe and socket buffers.
- [ ] **VIEW-15 The names of a moved place walked once**: in a view that
  moves, every walk goes through the names of the place a move shows
  (`/srv/c` for a `chroot` there) before the path's own, one look in the
  cache each. Measure (the walk's benchmarks with a `chroot`); if it
  shows, keep the place's entry in the cache with the view and start
  the walk there (`Walk.begin`).
  - *Done when*: `stat` in a `chroot` five names deep costs what it
    costs outside, within the run's noise.
- [ ] **VIEW-27 System V shared memory within a view**: the segments
  are one table for the machine (`shm.zig`), found by key and by ID
  from any view, with only their owner's mode and Linux's capabilities
  to refuse; Linux keeps them per IPC namespace. A program confined by
  a profile can reach a segment of a program outside it whose mode lets
  its user. When the first profile of a program that uses them is
  written (an X11 program's `MIT-SHM`, DESK-7): the segments a view sees
  are those made in it, as abstract names are (`myos_names`).
  - *Done when*: from ring 3, a process in a view neither finds by key
    nor attaches by ID a segment made outside it, and two processes of
    one view share one as before.

## Hardening

Next free id: HARD-8

*Planned*

- [ ] **HARD-1 Spectre beyond bounds-check bypass**: branch target injection
  (retpolines or IBRS, IBPB on process switch, STIBP), return stack
  underflow and the newer ones, decided per CPU from its capability bits
  as for Meltdown. First step, cheap: enhanced IBRS (Intel) or AutoIBRS
  (AMD) at boot where the CPU has it; check the details first (the note in
  [research](research.md) was written from memory).
  - *Done when*: the boot log says, for the CPU it runs on, which of
    them it is open to and what was turned on for each, a host test
    covers the choice for a table of CPUs, and the cost is measured.
- [ ] **HARD-2 LASS where the CPU has it** (linear address space separation): one
  CR4 bit that makes ring 3 accesses to kernel addresses fault before the
  page walk, closing timing probes of the kernel's layout that KASLR alone
  does not. It reuses `user_copy`'s `stac`/`clac` section. Needs a CPU
  model in QEMU that has it to test ([research](research.md#linear-address-space-separation-lass)).
  - *Done when*: on such a CPU model a program's read of a kernel
    address faults before the page walk (a crash scenario), and the
    whole suite passes with the bit set.
- [ ] **HARD-3 The kernel's fixed regions at random addresses** as well as its
  image: the direct map of physical memory, the heap, the kernel stacks
  and the device window. A leaked pointer into one of them is as good as
  before KASLR.
  - *Done when*: two boots put each region at different addresses (a
    scenario compares them), and the suite passes.
- [ ] **HARD-6 Kernel page-table isolation after all?** So that CPUs affected by
  Meltdown can run untrusted programs (they are refused at boot today:
  [decisions](decisions.md#no-kernel-page-table-isolation)). An ISO
  given out to people does not start on Intel's machines from before
  about 2018; on a CPU not affected nothing is to change and nothing
  to be paid.
  - *Done when*: on a CPU model that is affected MyOS boots with the
    kernel's pages out of a program's page tables, the Meltdown
    scenario reads nothing, the suite passes there, and what a system
    call costs with it is measured.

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

## Programs and compatibility

Next free id: PROG-66

*Planned*

- [ ] **PROG-45 openssh-server's own script makes no host keys**: on
  Debian, configuring `openssh-server` makes its three host keys
  (`create_keys` in its postinst, from the `HostKey` lines
  `sshd -G` gives). Under MyOS it makes none, said nothing, and ended
  with status 0, and `dpkg-reconfigure openssh-server` makes none either
  (2026-12-13), while `sshd -G` from the shell gives the three lines and
  `ssh-keygen -A` makes them; the scenario `userland` makes them with
  `ssh-keygen -A` (as the package's `sshd-keygen.service` does) and
  prints both counts. Find which step of the script comes out otherwise
  under MyOS (debconf's frontend around it, the `sed` of `sshd -G`, the
  pipe) and fix that.
  - *Done when*: the scenario's `postinst-keys` line says 3 and its own
    `ssh-keygen -A` is gone.
- [ ] **PROG-11 The desktop ISO, and a session from it without installing**:
  a second seed with the compositor, a terminal, fonts, Mesa and the
  session's parts, booting into a window; it is also what CI's desktop
  cases run on. (To look at again before it is begun, 2026-12-08: with
  the release's ISO MyOS alone (0.2), this is either the one ISO that does
  carry a userland, for a session without a network, or it goes and
  the desktop is `apt install` after `userland install debian`.) In a live session the seed is mounted read-only as an
  EROFS image compressed with LZ4 under the changes, which are kept in
  memory (one more of the overlay's layers), and is copied to the state volume only when
  MyOS is installed (`myos-install`).
  - *Done when*: the ISO
    boots in QEMU to the compositor with a terminal in it with no disk
    at all, a program is installed with `apt` in that session, and
    installed to a disk it comes up the same after a restart; its size
    and the memory a live session takes are written down.

- [ ] **PROG-52 Three programs that wait for ever**: found by LTP, the
  kernel goes on in each and no cause is known.
  `rt_sigtimedwait01` stops at "sigwaitinfo responds to an ignored
  signal": `rt_sigtimedwait` for a blocked signal set to `SIG_IGN`
  ends with `EINTR` where Linux returns the signal (3 of 3 runs;
  `signal.zig` does keep such a signal, so the cause is elsewhere).
  `locktests` (fcntl locks between processes that talk through
  pipes) stops at "try to set a write lock on a write lock", twice of
  two: to be run again, a pipe's write of up to 4096 bytes being whole
  now.
  `starvation` (sched) did not finish in 51 s. With them,
  `epoll_wait16`: one event wakes four waiters where two are
  expected.
  - *Done when*: each has its cause written in the pull request and
    either a fix with a case that fails without it, or the reason it
    is the test's own.
- [ ] **PROG-53 An `int` argument is its low 32 bits**: a system call's
  `int` (a pid, a signal, `who`, `which`, a descriptor) is compared as
  the whole 64-bit register in places: `getrusage(RUSAGE_CHILDREN)`
  through a raw `syscall()` whose upper half is zero is `EINVAL`
  (`sysGetrusage` takes -1 as 64 bits), and `waitpid`, `getpriority`,
  `setpriority` and `tgkill` may be the same. Linux's entry takes the
  low half and extends its sign.
  - *Done when*: every handler whose argument is an `int` or an
    `unsigned int` in Linux's prototype takes it so in one place (the
    dispatch table's types or a helper, not a cast at each use), and
    a ring-3 case calls a handful with rubbish in the upper half.
- [ ] **PROG-54 Every thread under `/proc`**: `/proc/<pid>/task/<tid>/`
  and `/proc/<tid>/` of a thread that is not its process's first have
  no `stat` with the thread's own state, so a program that waits to
  see a thread asleep (`S`) never does (LTP's `futex_wait03`,
  `futex_wake02`); debuggers, `top -H` and runtimes' diagnostics read
  the same.
  - *Done when*: `task/` lists every thread, `stat` and `status` of
    each tell its own state, name and CPU time, `/proc/<tid>` opens
    without being listed (as on Linux), and a ring-3 case sees a
    thread blocked in `futex` as `S`.

- [ ] **PROG-60 Decide where programs come from once Debian is gone**:
  a decision of mine, not work yet. What I want is no dependency on
  another system, and still a place to get programs and desktops from.
  The ways seen so far: packages as read-only images built in CI and
  fetched, checked and mounted by `install` (a compositor and its
  libraries built from source, programs published self-contained taken
  as their projects ship them); a small fetcher of MyOS's own toward
  the Nix cache; another system's package manager in a tree of its own,
  as Debian's is now. With it: where the packages are kept, how they
  are signed and updated, and whether a shell and a terminal are chosen
  with `install`.
  - *Needs* nothing. *Done when*: the choice and its reasons are in
    [decisions](decisions.md), and the tasks it makes are here.

- [ ] **PROG-62 Drivers as packages**: a driver program and its
  firmware built and shipped apart from MyOS, installed through MyOS's
  own packages and updated apart from the kernel, as Fuchsia's drivers
  and macOS's DriverKit are (and not as Linux's modules, which must be
  built again for each kernel). A stable driver interface: `driver.Api`
  with compatibility rules, so a driver built for an older kernel keeps
  working on a newer one. A manifest in each driver's package: the
  devices it drives (PCI vendor and device ids, classes) and the rights
  it asks for; the kernel picks the driver for a device from those
  installed, in place of the fixed list in `driver_programs.zig`.
  Packages signed, and a driver new to the machine started only once
  the person (or a policy) has allowed it; the IOMMU still keeps its DMA
  to its own device.
  - *Needs* PROG-60. *Done when*: a driver built outside MyOS's tree,
    packaged with its firmware and a manifest, is installed through the
    package manager, drives its device in a scenario after a kernel
    update it was not built against, and an unsigned or unallowed
    driver is refused.

*When needed*

- [ ] **PROG-63 Accounts changed on MyOS after Debian is installed**:
  MyOS's accounts are carried into Debian's `/etc/passwd`,
  `/etc/shadow` and `/etc/group` once, when the tree is made
  (`userland install debian`, `seed` at the first boot;
  `app/accounts.zig`). An account made, or a password changed, on
  MyOS's own userland later (at `userland=none`, say) is not seen
  under Debian, and one changed under Debian is not seen on MyOS. When
  a person is to keep one password across the two: carried again at
  each boot that lays the tree, or one set of files for both.
  - *Done when*: a password changed at MyOS's own prompt after
    Debian is installed logs in under Debian at the next boot.
- [ ] **PROG-64 A seed cut off while unpacking, and the accounts**:
  `seed` reads MyOS's accounts from `/etc` before it unpacks; a boot
  cut off after Debian's `/etc/passwd` was unpacked but before the
  marker (`/var/lib/myos/seeded`) reads Debian's half-unpacked files
  as MyOS's own on the rerun, so the image's accounts (root's
  password with them) may not be carried. To read them from the image
  alone (below the tree) instead of through the overlay.
  - *Done when*: a seed boot stopped after `etc/passwd` is unpacked,
    then booted again, logs root in with the image's password.
- [ ] **PROG-61 Another process's CPU clock, and sleeping on a CPU
  clock without polling**: a timer or a `clock_nanosleep` on another
  process's CPU-time clock (`clock_getcpuclockid` of another pid) is
  `EINVAL`, where Linux allows it; and `clock_nanosleep` on a CPU-time
  clock looks at the clock at every tick, where it could be woken by
  the CPU-time watch the POSIX timers use.
  - *Done when*: a ring-3 check times another process's CPU clock and
    sleeps on one, and a sleep on a CPU clock takes no tick of its own
    while the clock does not move.
- [ ] **PROG-55 Is `init` process 1 in every boot?** In the test
  kernel's `apt` scenario `init` was process 22 and `/proc/1` was not
  there (LTP's `getpgid01`, `pidfd_send_signal02`); not looked at on
  the ordinary kernel. Programs take process 1 for the one that
  adopts orphans and for the one never to signal. If it is only the
  test kernel's threads that take the numbers first, the test kernel
  is to give `init` number 1 too, so what CI runs is what ships.
- [ ] **PROG-56 `prctl`, `clone` and signals, where LTP found Linux's
  answer another**: `PR_SET_TSC`, `PR_GET_TSC`
  and strict seccomp are `EINVAL`; `CLONE_PARENT` is `EINVAL`, and
  `clone3` refuses flag sets Linux takes (`clone301`,
  `close_range02`); `SA_RESETHAND` clears `SA_SIGINFO`; signal 64 is
  lost by `sigrelse`; the core-dump bit of a wait status is never set;
  `setpgid` says `EPERM` where Linux says `EACCES`; `sched_getparam`
  and `sched_setparam` of another process are `ESRCH`;
  `sched_get_priority_max` and `_min` are `EINVAL` for `SCHED_BATCH`
  and `SCHED_IDLE`; `SCHED_RESET_ON_FORK` is not honoured;
  `reboot`'s `CAD_ON` and `CAD_OFF` are `EINVAL`; `gettimeofday` with
  a bad pointer succeeds and `getitimer` with one is `EINVAL` where
  Linux says `EFAULT`; `ARCH_SET_CPUID` is `EINVAL` where Linux says
  `ENODEV`. When a program depends on one.
- [ ] **PROG-57 Futexes, `epoll`, record locks and terminals, where
  LTP found Linux's answer another**: `FUTEX_WAKE` and
  `FUTEX_CMP_REQUEUE` on an address not mapped return 0 where Linux
  says `EFAULT`, and take negative counts Linux refuses with
  `EINVAL`; `epoll_ctl` adds `/dev/zero` where Linux says `EPERM`;
  `F_GETLK` tells of a lock in the way but not the first by position
  (`reclock.zig` keeps its list newest first); `TCGETA`, `TCSETA`,
  `tcsendbreak` and `TIOCSETD` are `ENOTTY` on a pseudo-terminal;
  `sgdt`, `sidt` and `smsw` in a program are `SIGSEGV` where Linux
  answers with dummy values. When a program depends on one.
- [ ] **PROG-58 System calls LTP asked for that are not there**, beside
  those with tasks of their own: `mincore`; `openat2`; `personality`;
  `splice`, `tee` and `vmsplice`; System V semaphores and message
  queues; POSIX message queues; `keyctl`, `add_key` and
  `request_key`; `fanotify_init`; Linux's AIO (`io_setup` and the
  rest); `userfaultfd`; `name_to_handle_at` and `open_by_handle_at`;
  `fsopen`, `fspick`, `open_tree` and `mount_setattr`; `memfd_secret`;
  `futex_waitv`; `process_vm_readv` and `_writev`; `pidfd_getfd`;
  `kcmp`; `sched_setattr` and `sched_getattr`; `ioprio_get` and
  `_set`; `readahead`; `syslog`; `acct`; `mseal`; `pkey_alloc`;
  `remap_file_pages`; `sysfs`, `ustat`, `vhangup`, `futimesat`,
  `_sysctl`. Each is a clean `ENOSYS`. One is added when a program
  asks for it and has no fallback; `io_uring`, `bpf`, `perf_event_open`,
  kernel modules, `setns` and `landlock` are left out on purpose.
- [ ] **PROG-59 Files of `/proc`, `/sys` and `/dev` LTP asked for that
  are not there**: `/proc/sys/fs/lease-break-time` and
  `/proc/sys/fs/inotify/*`; `/proc/sys/kernel/msgmni`, `shmmax`,
  `core_pattern`, `printk`, `overflowuid` (and `shm_next_id` cannot
  be written); `/proc/sysvipc/shm`; `/proc/self/oom_score_adj`;
  `/proc/self/smaps`, `pagemap` and `mem`; `/proc/self/ns/*`;
  `/proc/kallsyms`, `/proc/swaps`, `/proc/interrupts`;
  `/proc/sys/vm/overcommit_memory`; `/sys/class/net`; `/dev/kmsg`.
  One is added when a program needs it.
- [ ] **PROG-47 `fexecve`: `execveat` with `AT_EMPTY_PATH`**: `execveat`
  takes no flags (`EINVAL`), so a program is not run by its descriptor
  alone, one made with `O_PATH` included; glibc's `fexecve` asks for
  just that and has no other way when the call answers anything but
  `ENOSYS`. `proc.execve` runs a program by its path; a file open for
  reading keeps none.
  - *Done when*: `fexecve` of a descriptor open for reading and of one
    made with `O_PATH` runs the program, from ring 3, with the rules of
    `execve` (the execute bit, a script's interpreter given
    `/dev/fd/<n>`, `ENOENT` for a script whose descriptor is
    close-on-exec).
- [ ] **PROG-48 An `O_PATH` descriptor of what is neither a file nor a
  directory is the thing, not its path**: a descriptor made with
  `O_PATH` holds a directory as an object and a file of a filesystem by
  its node, as Linux holds the inode; a symbolic link itself, a device's
  node, a FIFO, a socket's name and a text the kernel makes are kept as
  the path they were found by (`open_file.Kind.path`), since nothing in
  the VFS holds one of those without opening it. So after a `rename` or
  an `unlink` of that name `fstat`, `readlinkat` with an empty path and
  an `open` through `/proc/self/fd` say `ENOENT`, or are of what has the
  name by then, where Linux still has the thing. The same lack shows in
  three more places: `linkat` with `AT_EMPTY_PATH` makes its link by the
  path the open file keeps (one made with `O_PATH`, or open for writing)
  while that still names the file, and is `ENOENT` for a file open for
  reading only; an `open` with `O_PATH` through `/proc/self/fd/<n>` of
  a pipe, a socket or another thing with no name is `ENXIO`, where
  Linux gives a descriptor of it; and `faccessat2` with `AT_EMPTY_PATH`
  is `ENOENT`. Goes with FS-52.
  - *Done when*: a link, a FIFO and a device's node renamed and removed
    after an `O_PATH` open of them are still what the descriptor says
    (`fstat`, `readlinkat`, the `open` through its link), `linkat` with
    `AT_EMPTY_PATH` links a file open for reading, and `O_PATH` of a
    pipe's link gives a descriptor, from ring 3.
- [ ] **PROG-49 A file of the image opened again for writing through
  `/proc/self/fd`**: an `open` for writing through the link of a
  descriptor that was opened for reading, or made with `O_PATH`, asks
  whether the node it holds can be written (`syscall.reopen`), and a
  file of a lower layer of the overlay cannot: `EROFS`, where an `open`
  of the path copies the file to the top layer first
  (`vfs.prepareWrite`) and Linux's does the same through the link.
  systemd opens with `O_PATH` and then again through the link as its
  way of opening safely (`fd_reopen`). Read from the code, not yet seen
  to fail in a program (2026-12-14).
  - *Done when*: a file of the image opened with `O_PATH` and again for
    writing through its link is written, in the userland scenario or
    from ring 3 on an overlay.
- [ ] **PROG-1 `dpkg` and `apt` on a running MyOS, what is left**:
  Debian's own `dpkg` and `apt` run as they are, as user 0, and the
  scenario `userland` shows it in CI against the pinned archive
  ([testing](testing.md),
  [development](development.md#the-archive-debians-own-packages-for-cis-apt)).
  Left: the tests' own C library (`scripts/fetch-sysroot.sh`, its list
  in `tests/fixtures/sysroot/`) goes when the cases that use it (the
  kernel suite's glibc, .NET and Rust programs, `script`, tmux) run on
  the seed's C library. The kernel suite runs its programs from the
  initrd, with no userland, and the seed is fetched only for the
  scenarios that boot it: decide whether the suite's cases of a C
  library move to a scenario with the seed, or keep their own. To be
  looked at after 0.3.
  - *Done when*: the tests' own C library is decided on, and gone or
    kept by that decision.
- [ ] **PROG-30 What systemd's tools ask for and go without**: seen
  when `systemd`'s and `dbus`'s packages were configured, none of it
  fatal. `/proc/sys/kernel/random/boot_id`
  (`systemd-tmpfiles` cannot fill in `%b` and passes over the lines of
  `systemd-tmp.conf` that have it); `/proc/sys/kernel/cap_last_cap`,
  `/proc/filesystems`, `/proc/1/root` and `/proc/sys/kernel/ngroups_max`
  (`useradd`); `name_to_handle_at` (`ENOSYS`: `systemctl`,
  `systemd-sysusers`, `systemd-tmpfiles` and `journalctl` fall back to
  comparing mount IDs); `prctl` with `PR_CAPBSET_READ`,
  `PR_GET_SECUREBITS`, `PR_GET_NO_NEW_PRIVS` and `PR_CAP_AMBIENT`
  (`EINVAL`; with
  the credentials); `splice` (`grep` copies instead); a
  netlink audit socket (`EPROTONOSUPPORT`, `useradd` goes on).
  `invoke-rc.d` finds no runlevel, which is right while no service is
  started. When a program is seen to do less for one of them.
- [ ] **PROG-35 What the installed Debian's programs ask for and go
  without**: seen when it was used by hand, none of it fatal. `pstree` prints `?` for the whole tree: it starts at
  process 1, and the first process here has another number (16; the
  kernel's threads take the first). `sudo`: `prctl(PR_SET_DUMPABLE)`
  (`EINVAL`) and `fcntl` with `F_SETLK` and `F_SETLKW` on the console
  (`EINVAL`; its record locks are for files). `strace` needs `ptrace`
  (PROG-18).
  - *Done when*: `pstree -p` draws the tree from process 1, and `sudo`
    makes neither call in vain.
- [ ] **PROG-40 `/dev/tty` without a controlling terminal is `ENXIO`**:
  MyOS opens the console for it, where Linux's `tty_open` fails with
  `ENXIO` for a process that has no controlling terminal. Debian's
  `sudo` under util-linux `su -c` (which starts a new session) opened
  `/dev/tty`, got the console and read `EIO` from it instead of being
  told there is no terminal (`userland` scenario, 2026-12-10).
  - *Done when*: opening `/dev/tty` with no controlling terminal is
    `ENXIO`, opening it with one gives that terminal (a ring-3 check in
    `/test/pty` for both), and `sudo -S` under `su -c` reads its password
    from its input as on Linux.
- [ ] **PROG-39 More than 1024 descriptors**: a process's table holds
  `MAX_FILES` (1024, Linux's default soft limit) at the most, and
  `RLIMIT_NOFILE` cannot be raised past it by anyone. Linux lets a
  process with `CAP_SYS_RESOURCE` raise its hard limit up to
  `fs.nr_open` (1048576), and its default hard limit is 4096. Debian's
  `dbus-daemon` asks for 65536 when it starts as user 0 (it says it
  could not and goes on), and D-Bus's `test-dbus-daemon` skips its
  `/fd-limit/session` and `/fd-limit/system` cases for it (`userland`
  scenario, 2026-12-10). The table grows by doubling, so a larger
  ceiling costs only the processes that use it. A hard limit is raised
  with `CAP_SYS_RESOURCE`, up to `MAX_FILES` for this one.
  - *Done when*: the hard limit is 4096 by default, can be raised to
    `nr_open` with `CAP_SYS_RESOURCE` (`EPERM` without), the table holds
    what the limit allows, and those two cases of `test-dbus-daemon`
    pass instead of being skipped.
- [ ] **PROG-23 A boot entry in the firmware (`efibootmgr`)**: the
  installed disk starts under UEFI through the fallback path
  (`EFI/BOOT/BOOTX64.EFI`), which every firmware tries for a disk with
  no entry of its own. A machine with several systems wants its own
  entry, named MyOS: EFI variables, read and written through
  `efivarfs`, which the kernel does not have.
  - *Needs* HW-14 (where the fallback path is another system's).
    *Done when*: the installer adds an entry, OVMF boots it in a QEMU
    case, and `efibootmgr` from Debian lists it.
- [ ] **PROG-32 Device nodes and FIFOs of an archive made**: `seed` and
  `userland` unpack with `app/untar.zig`, which counts a device node or
  a FIFO of the archive and does not make it (from when no filesystem
  here kept them; myfs does now). The pinned seed has none (it is made
  without `/dev`, and `seed` said `0 device nodes and FIFOs` of it,
  2026-12-09). When a package unpacked this way has one.
- [ ] **PROG-33 What `userland remove` leaves open**
  ([development](development.md#debian-taken-away-again)):
  - A `dpkg` an install left running is not looked for. An install
    ended with SIGKILL frees the tree's lock while its `dpkg` works
    on: a removal then takes the
    mounts away if nothing has a file open in them, and deletes the
    tree under that `dpkg`. To find it: the processes whose root is
    the tree (`/proc/<pid>/root`), ended as an install ends its own.
  - It does not say how much it will delete before it asks (the tree
    would be walked twice), only how much room came back.
  - A removal cut off in the deleting is tested from the state the cut
    leaves, which the test kernel makes (`userland_cut`), and not by
    cutting a running one: Ctrl+C during the 2 s it takes is a matter
    of timing.
  - All of Debian installed again after a removal, and booted, is
    checked where the scenario `userland` runs with KVM, which in CI
    is the Debug run alone (in the release runs, under the emulator,
    the install after the removal is of three tiny packages): there
    too once an install under the emulator takes seconds, not minutes.
  - Only `debian` is known to it, as to `install` (PROG-21).
  - When one of them is met.
- [ ] **PROG-21 A second userland to install**: another distribution's
  smallest tree beside Debian's as something `install` knows (Arch's
  through `pacman`, Alpine's through `apk` on musl), each its own
  pinned list and its own way of making its database. Nothing in the
  ISO or on the disk stands in its way; what it costs is
  that every one is its own run through what its programs ask of the
  kernel. Two at once, each the root of its own sessions, have what they
  need of the kernel (`pivot_root`, a mount table for each view).
  When there is a program that Debian does not have.
- [ ] **PROG-16 The shell runs other files in its own variables (`.`)**:
  MyOS's shell runs `/etc/profile` and `~/.profile` as a login shell,
  but has no `.` (or `source`), so a profile cannot run another file,
  as Debian's `/etc/profile` does with `/etc/profile.d/*.sh`; nor
  `${NAME:-default}`, `if` or `for`, which such files use. Debian's
  `sh` and `bash` read theirs themselves once they are there.
  - *Done when*: a profile that runs another file with `.` has that
    file's variables in the shell, in a case of the `shell` scenario.
- [ ] **PROG-2 Pseudo-terminals, what is left**: packet mode (`TIOCPKT`, which
  some terminal multiplexers and `ssh` servers use), flow control by
  Ctrl+S and Ctrl+Q (`IXON`), `VMIN` and `VTIME` other than one character
  and no timeout, the other control characters (`VWERASE`, `VLNEXT`,
  `VREPRINT`) and `ECHOCTL`'s other keys, `TOSTOP`, and a slave's read of
  a line longer than 256 bytes in one call (it is given in pieces of 256,
  the kernel's buffer: `syscall.ptyRead`). And `/proc/self/fd/<n>` as
  links, which glibc's `ttyname` reads first (it finds a pseudo-terminal
  by looking through `/dev/pts` meanwhile), and which `/dev/fd`,
  `/dev/stdin`, `/dev/stdout` and `/dev/stderr` point into (they lead
  nowhere until then).
- [ ] **PROG-3 `ping` as the real one** (if it stays MyOS's own): goes on until
  interrupted when no count is given (now four), errors that come back
  for a request (ICMP unreachable, time exceeded) shown, `connect` and
  `bind` on the echo socket. And `nc -u` for UDP.
- [ ] **PROG-4 Other processes' threads**: `tgkill`, `rt_tgsigqueueinfo` and the
  `sched_*` calls on a thread of another process, as Linux allows (today
  `ESRCH`: `syscall.zig`, `schedTarget`, `sysTgkill`), within what the
  caller's view lets it see. Whom: `kill`'s rule for the signals
  (`cred.maySignal`); for `sched_setaffinity`, `sched_setscheduler` and
  `sched_setparam` the caller's effective user the target's real or
  effective one, or `CAP_SYS_NICE` (`cred.mayReschedule`, which
  `setpriority` asks already), as Linux's `check_same_owner`.
- [ ] **PROG-41 `prlimit64` of another process**: `ESRCH` today for
  any process but the caller (`prlimit -p`, and `systemd` reading a
  service's limits, use it). Linux allows it when the caller's real
  user is the target's real, effective and saved user, and its real
  group likewise, or it has `CAP_SYS_RESOURCE`
  (`check_prlimit_permission`); a change of another process's limits
  made under a lock the target's own reads of them take too.
- [ ] **PROG-18 `ptrace`**: none today, so `strace` and `gdb` do not run
  on MyOS. `PTRACE_TRACEME`, `PTRACE_SEIZE` and `PTRACE_ATTACH` (whom a
  process may trace is `cred.mayTraceRead`'s and the view's), stops at system calls
  and signals, registers and memory read and written, the options that
  follow `fork` and `clone`. When a program must be looked at on MyOS
  itself and the kernel's own log is not enough. A traced process's
  `execve` of a set-user-ID or set-group-ID program gains
  nothing unless the tracer has `CAP_SYS_PTRACE`, as Linux's
  `LSM_UNSAFE_PTRACE` and `ptracer_capable` (`cred.exec`'s `nosuid`).
- [ ] **PROG-36 A dump of a .NET process**: `createdump` (what
  `dotnet-dump collect` and a crash with `DOTNET_DbgEnableMiniDump=1`
  start) ends with `open(/proc/<pid>/mem) FAILED No such file or
  directory` and writes nothing, where Linux writes the dump
  (166 MiB for the ASP.NET Core fixture). It reads another process:
  `/proc/<pid>/mem`, `maps`, `auxv` and `task` (another process's
  directory has `stat`, `status`, `cmdline` and the like only:
  `procfs_core.zig`, `OTHERS_ENTRIES`), after `PTRACE_ATTACH` to each
  thread and `prctl(PR_SET_PTRACER)` in the one that asks for it. The
  program that was to be dumped goes on as on Linux. It is
  the one thing .NET asked for on the installed Debian and did not get
  ([development](development.md#net-on-the-installed-debian)). When a
  .NET program must be looked at after it crashed on MyOS.
  - *Needs*: PROG-18.
- [ ] **PROG-6 Unix-domain autobind**: `bind` with only the family gives an
  abstract name of the kernel's choosing, as Linux does (today `EINVAL`);
  and so does Linux's `connect` and `sendmsg` of a socket with no name
  that has `SO_PASSCRED`, so its peer learns where it is (today it
  stays without one).
- [ ] **PROG-42 `/proc/<pid>/fdinfo`, with a pidfd's `Pid` line**:
  MyOS has no `fdinfo` directory. Linux's has a file for each
  descriptor (`pos`, `flags`, `mnt_id`, `ino`, and what its kind adds);
  a pidfd's says `Pid:` and `NSpid:` (-1 once the process was
  collected), which glibc's `pidfd_getpid` reads (`EBADF` without the
  file, so a program that asks gets no answer). When a program asks.
- [ ] **PROG-43 `pidfd_send_signal` through a `/proc/<pid>` directory**:
  Linux takes a descriptor of a process's directory in `/proc` as well
  as a pidfd (`pidfd_to_pid`); here it is `EBADF`, as for any
  descriptor that is no pidfd (`pidfd.zig`). Nor is `pidfd_getfd`
  (Linux 5.6: a copy of another process's descriptor, `ENOSYS` here).
  When a program asks. (What came after 6.1, `PIDFD_THREAD`, the
  `PIDFD_SIGNAL_*` flags and `PIDFD_GET_INFO`, is not offered while
  MyOS says it is 6.1.)
- [ ] **PROG-44 `kill` of a process just collected**: once a parent
  has waited for a child, the child's structure stays in the list of
  processes until its thread is freed (a moment later, by the next
  thread on that CPU), and `kill` of its ID meanwhile finds it as a
  zombie and answers 0 where Linux answers `ESRCH`
  (`process.signalPidInfo`; `/proc/<pid>` shows it too). A pidfd
  already counts a process that has ended with nobody left to collect
  it as gone (`pidfd.zig`); `kill` could ask the same, minding the
  processes the kernel starts, which have no parent. When a program
  meets it.

*Ideas, not plans* (the native ABI is Linux's, and there is one of it)

- [ ] **PROG-7 A second syscall ABI**: each process carries an ABI tag and the
  dispatcher (`src/kernel/syscall.zig`) picks the table from it, with the
  numbers in a sibling of `src/abi/linux.zig`; the entry path is already
  independent of the ABI. FreeBSD's Linux emulation and WSL1 work so.
- [ ] **PROG-8 Windows programs**: Windows's stable interface is its DLLs
  (`ntdll`, `kernel32`), not its syscall numbers, so this is a PE loader
  plus user-space implementations of those DLLs on the native ABI (what
  Wine does). Not needed for .NET, which runs as its Linux build.

## Hardware and platform

Next free id: HW-33

*Planned* (the first boot on a real machine)

- [ ] **HW-1 A Realtek RTL8125**: the test machine's own 2.5 GbE card (Linux's
  `r8169` drives it), under the same interface as virtio-net and the
  e1000e (`netdev`), as a process through its device node as the
  e1000e; QEMU does not emulate it, so it is tried on the machine
  itself. The machine's Wi-Fi is HW-3.
  - *Done when*: on the test machine MyOS gets an address by DHCP
    through it and the network cases that need no second machine pass
    there; in CI its code is built and its host tests (the registers'
    order against a model of the card) pass.
- [ ] **HW-2 A first boot on a real machine**: the system from Limine's
  entry in memory (no partition of its own, no disk written), on a CPU not
  affected by Meltdown; what it finds, what fails, written down, and a
  task for each. Then CPU feature discovery checked on it.
  - *Needs* HW-1 (for the network there; the boot itself does not).
    *Done when*: the machine reaches the shell from the ISO, the suite's
    cases that can run there have run, and every failure is a task.
- [ ] **HW-3 The RTL8922AE, the test machine's Wi-Fi, on the card**:
  the driver process (`drivers/rtw89_*.zig`, Linux's `rtw89` the
  reference) and the kernel's side of it are written and pass against
  a model of the card and a fake radio in QEMU
  ([architecture](architecture.md#subsystems),
  [testing](testing.md)); what is left is what only the card can show.
  Done with the card given to QEMU (VFIO; the wired port keeps the
  machine on the network), with me at it, by the steps in
  [using](using.md#the-rtl8922ae-wi-fi-card): the driver's log says the
  stage it is in (`rtw89: stage <name>`), and with `trace` every
  command and message. The driver never writes the card's efuse or any
  other memory that outlives a reset: the first thing looked at after
  each run is its line `register writes refused by the efuse guard`,
  which must say 0. Each step that fails is fixed against Linux's
  `rtw89` for the pinned firmware before the next.
  1. Power on: `stage chip` to `stage power_cycle` pass; the chip is
     reported as the 8922A with its cut, the efuse's MAC address is the
     card's own (as Linux shows it), the secure-boot key the efuse
     chooses is one the firmware file has.
  2. Firmware: `stage fwdl_wcpu`, `fwdl_bbmcu` and `fw_ready` pass; the
     version logged is the pinned file's.
  3. MAC, PCIe and radio init: `stage mac_init`, `pci_post` and
     `radio_init` pass; every calibration ends well (the log counts
     those that did not), none times out.
  4. `stage station` and `running`: `wlan0` is there (`radio attached`),
     the firmware answered the paths' command (the line says how many
     of them; none answered is this firmware not knowing it, then it is
     left out).
  5. A scan (`iw dev wlan0 scan` under Debian, or `wpa_supplicant`'s
     own) finds the networks of 2.4 and 5 GHz that Linux finds there,
     with signals within a few dB of Linux's (`link: first frame heard`).
  6. A WPA2-PSK join with `wpa_supplicant` unmodified: `link:
     associated` with the access point's rates, an address by DHCP on
     `wlan0`, `ping` and `apt update` over it; `link: first frame sent
     and acknowledged` (the release reports' format is the card's).
  7. A WPA3-SAE join with management frame protection, the same.
  8. The link kept for ten minutes with traffic: the beacon interval
     and DTIM period told with the association (the scan's beacon) or
     after the first beacon; no disconnection by
     the kernel's watch (beacons must reach the station layer: the
     firmware's beacon filter is not turned on); the rate the firmware
     picks moves with the signal (`iw dev wlan0 station dump` shows the
     signal's mean); a scan while associated does not lose the link.
  9. The access point switched off: the station leaves by itself after
     3.2 to 3.8 s at a beacon interval of 102.4 ms (reason 4), and
     joins again when it is back.
  10. `kill <pid>`: `stopped: the network left, the card powered off`,
      and a second start brings the card up again without a restart of
      the machine. `kill -9 <pid>`: `wlan0` is gone, the kernel has the
      card back, and a start brings it up again.
  11. The two config-space writes (HW-27) where the card needs them:
      whether the bring-up passes without (completion timeout, ASPM).
  12. What the model of the card assumes of the firmware and only the
      card can say, looked at with `trace` during the steps above:
      - whether the firmware answers the paths' command (trx-protect),
        each packet handed to it (packet offload), and a scan whose
        list has the operating channel's entry (the scan while
        associated);
      - whether beacons reach the host while associated with the RX
        filter the driver leaves at its default;
      - whether a PPDU's status follows each frame with the same count
        (the frames kept for it go on after 2 ms without: `link:` says
        how many went so);
      - whether an L1 error is told ahead (`0x999` before `0x1000`);
      - what a release report says of a frame nobody acknowledged
        (the station's watch counts on it);
      - how long the association's commands take, against the access
        point's EAPOL timeout (the first message of the handshake must
        not wait behind them);
      - the channel set again on a live link when the paths go from
        one each to both on one band and back (2+0 and 1+1), and that
        the second PHY left as the join put it after a leave (Linux
        tells the paths at a station's add only) does no harm to the
        next scan and join;
      - the crystal's steps: whether the access point's frequency
        offset goes toward zero with them, and what the crystal reads
        back.
  13. Then the kernel starts the driver by itself for the card's ID
      (`kernel/driver_programs.zig`), and `using.md` says Wi-Fi works.
  - *Needs* HW-2 for the bare machine; with VFIO, a Linux host on it.
    *Done when*: the test machine joins a WPA2 and a WPA3 network with
    `wpa_supplicant` unmodified and `apt` works over it, by the steps
    above; in CI its code is built and its host tests pass, among them
    the one that shows the driver has no path that writes the efuse.
- [ ] **HW-27 A driver process writes its device's named config-space
  fields**: the device node gives config space read only, but the
  RTL8922AE's bring-up writes two of its fields in Linux (the PCIe
  completion timeout disabled, and its ASPM L1 settings). The node gets
  a write of a named, kernel-checked set of fields (completion timeout,
  ASPM control) and refuses every other register: the BARs, the command
  register, MSI and the capability list stay the kernel's.
  - *Needed by* HW-3's verification on the card. *Done when*: a host
    test and an in-kernel case show the named fields written and every
    other offset refused, and the RTL8922AE's driver uses it.
- [ ] **HW-29 Driver programs the kernel starts run without the
  capabilities they do not need**: they run as user 0 with every
  capability, `CAP_IPC_LOCK` among them, so the `RLIMIT_MEMLOCK` their
  DMA memory is charged to binds none of them. Each is started with
  the capabilities it needs only (none, as far as is known: its device
  is handed to it by its node), and the one that pins more than the
  default 8 MiB with its per-program limit raised instead
  (`Program.memlock`), as libvirt starts QEMU for VFIO.
  - *Done when*: an in-kernel case shows a started driver without
    `CAP_IPC_LOCK` and held to its limit, and every driver's scenario
    passes.
- [ ] **HW-8 SATA disks (AHCI)** and USB storage (the xHCI driver's bulk
  transfers and the mass-storage class, SCSI's few commands over it):
  NVMe is the only storage driver. Both under the block interface NVMe
  is under, each a process through its device node.
  People's machines have SATA disks, and an ISO is written to a USB
  stick; `myos-install` writes NVMe disks only until this is there. (It
  does not read the stick: the image comes from the boot loader's
  modules in memory, HW-13.)
  - *Done when*: the storage cases pass on QEMU's AHCI disk and on its
    USB stick as they do on NVMe, MyOS installs onto the one from the
    other, and a disk pulled out while in use gives `EIO`, not a hang.

- [ ] **HW-14 MyOS installed beside another system**: `myos-install`
  takes a whole NVMe disk, erases it and lays out its own five
  partitions with Limine of its own. A machine that already has Linux
  with GRUB or Limine has to give MyOS a disk of its own. Instead:
  `myos-install` into free space or partitions the person names on a
  disk in use (the image's two places and the state, nothing else of
  the disk written), MyOS's kernel and drivers put on the existing EFI
  system partition beside what is there, and an entry added to the
  boot loader that is there: a `/MyOS` entry in Limine's
  `limine.conf`, or for GRUB a chainload of Limine's EFI program with
  MyOS's entry (GRUB cannot start a kernel of Limine's protocol
  itself). Nothing of the other system changed but that entry.
  - *Needs* HW-2. *Done when*: on a QEMU disk with a Debian install on
    GRUB, and on one with Limine, MyOS is installed into free space,
    both systems start from the boot loader's menu, and every byte of
    the other system's partitions is as it was; `myos-install` refuses
    space that is in use.

*When needed*

- [ ] **HW-30 The RTL8922AE beyond 802.11g's rates**: the station
  layer joins as an 802.11a/b/g station (54 Mb/s at the most, 20 MHz),
  and the driver tells the firmware so (rates, channel access without
  WMM, no block acknowledgement). 802.11n/ac/ax/be: the capabilities
  in the association, QoS data and WMM's parameters, block
  acknowledgement sessions both ways (the firmware's BA CAM) and
  A-MSDU, the rate adaptation's HT to EHT masks, channels wider than
  20 MHz from the station layer to the radio (the radio side sets
  them already), 6 GHz in scans.
  - *Needs* HW-3 on the card. *Done when*: a join to an 802.11ax access
    point runs at its rates on 80 MHz, in a host test of the station
    layer and the driver's commands, and measured on the card.
- [ ] **HW-31 The RTL8922AE's rest of Linux's driver**: transmit path
  diversity (the firmware's capability message says whether it
  applies; the CMAC table's path command is not written), the
  firmware's beacon filter and connection monitor with power save
  (the kernel watches the connection itself, the card never sleeps),
  the station layer's country handed to the radio (the efuse's country
  sets the power limits now), antenna gain, SAR and 6 GHz power types,
  320 MHz, Bluetooth coexistence (Wi-Fi alone now), the secure-boot
  check of a firmware the card would refuse.
  - *Needs* HW-3 on the card. *Done when*: each is a task of its own
    when the card shows it is needed.
- [ ] **HW-32 A scan whose end the radio's driver never tells**: the
  connection's watch is held for the scan's time at the most (150 ms a
  channel and two seconds), but the scan itself stays under way for
  the station layer until its end is told: every later scan is
  `EBUSY` until the driver goes. The scan is ended by the kernel when
  that time is over (told to `nl80211` as aborted, the driver asked to
  stop it), as mac80211's drivers end theirs with a timer of their own.
  - *Done when*: an in-kernel case with a radio that never tells a
    scan's end shows the scan told as aborted and the next one taken.
- [ ] **HW-28 The RTL8922AE's ciphers on the card**: the kernel's
  station layer encrypts and decrypts every frame in software (CCMP,
  GCMP, BIP), and the card sends and takes frames as they are. The card
  can do it itself from its security CAM, whose commands the driver
  has (`drivers/rtw89_cam.zig`, unused): the keys would go from the
  station layer down the radio's ring (a ring entry kind of their own,
  checked by the kernel), the station layer would leave a radio that
  offloads its ciphers alone (no encryption, the card's decrypted
  frames taken as such), and key material would be in the driver
  process. That changes the decision
  [a card's radio driven by a process](decisions.md#a-cards-radio-driven-by-a-process-the-station-stays-in-the-kernel-a-scan-is-handed-whole)
  ("nothing of 802.11's state is in the process").
  For when software ciphers are measured as too slow on the card.
  - *Needs* HW-3 on the card. *Done when*: the cost of the software
    ciphers on the card is measured, the decision changed with a yes,
    and a WPA2 and a WPA3 join pass with the card's ciphers, the keys
    in a host test and the in-kernel radio cases.

- [ ] **HW-25 Devices on a machine without an IOMMU**: a driver process is
  given a device only under VT-d or AMD-Vi, so a machine whose IOMMU is
  missing or off in the firmware (and a VM without an emulated one) has
  no network, no USB keyboard or mouse, and no disk: MyOS runs from the
  initrd alone.
  A way for such a machine, decided then: an opt-in mode with DMA not
  confined (Linux's VFIO no-IOMMU is the comparison), or drivers kept in
  the kernel for it.
  - *Done when*: decided, and the suite passes on a machine without an
    IOMMU in the way decided.
- [ ] **HW-19 Interrupt remapping for handed-out devices**: VT-d's
  interrupt remapping table, and on AMD-Vi the handed-out device's
  device table entry with IV set and an interrupt remapping table of
  its own (QEMU: `amd-iommu,intremap=on`, which wants
  `kernel-irqchip=split`), so a device handed to a process can raise
  only the vectors the kernel gave it; then opening a device's node
  may no longer need `CAP_SYS_RAWIO`.
  - *Done when*: under each of VT-d and AMD-Vi, a device in a process
    that writes by DMA to `0xFEE00000` raises no interrupt, and the
    fault is logged.
- [ ] **HW-20 The kernel's own drivers confined by the IOMMU**: they
  are passed through today, as Linux's `iommu=pt`. Each gets a domain
  that maps only the memory it gives its device (a DMA-mapping call in
  `driver.zig`).
  - *Done when*: NVMe, virtio-net, e1000e and xHCI pass with
    translation on and no pass-through entries, and the cost on the
    disk benchmarks is measured.
- [ ] **HW-22 A device reset when it is taken back**: a function-level
  reset, or the D3hot to D0 one, from a worker thread (both wait), so
  the device's own state is cleared too, not only its configuration.
  The NVIDIA GB20x's driver needs it: a driver that is killed leaves
  the card's firmware running, and the next start is refused until the
  card is reset (my RTX 5070 Ti offers a function-level reset and a
  bus reset, as Linux's `reset_method` lists them).
  - *Done when*: a device with FLR is reset after its driver is killed,
    and the GB20x's driver, killed and started again, brings the card
    up.
- [ ] **HW-23 The boot disk's driver as a process from the initrd**,
  started before any disk is mounted, the root mounted through it.
  - *Done when*: a boot with NVMe driven from ring 3 mounts its root.
- [ ] **HW-24 Drivers looked after**: DMA memory given back while the
  driver runs (a free call), and PCIe access control against DMA from
  one device to another. (A dead driver is started again by the kernel
  already.)
  - *Done when*: freed DMA memory is no longer reachable by the device,
    and one device cannot reach another's memory by DMA.
- [ ] **HW-12 Several NVMe controllers, and namespaces past the first**:
  the kernel's driver takes the first controller it finds and its
  namespace 1; the others go to the driver that runs as a process
  (`nvme1n1` and on), only behind an IOMMU, each with its namespace 1
  alone. Each active namespace a disk of its own (`nvme0n2`), and
  `myos-install` tried on a second controller's disk.
  - *Done when*: a QEMU case with two controllers, one of them with
    two namespaces, shows three disks, each read and written alone,
    and `myos-install` installs onto the second controller's disk
    while the first's bytes stay as they were.
- [ ] **HW-13 The ISO read from its medium**: there is no driver for a
  CD (AHCI's ATAPI) or a USB stick, so the ISO's own files are not seen
  once MyOS is up. Nothing needs them: Limine puts the kernel, the
  drivers and the system's image in memory as modules (`/dev/boot-*`),
  which `myos-install` copies from, at the cost of the image's size in
  memory (200 MiB now). Needed when an image is too large for that,
  or a live session keeps much more on the medium (PROG-11).
  - *Needs* HW-8. *Done when*: the ISO's image is mounted from the CD
    or stick it was started from, and `myos-install` copies from there.
- [ ] **HW-7 A restart seen coming back**: the `reboot` scenario ends the
  machine on the reset request (QEMU runs with `-no-reboot`); a scenario
  without it, with a marker file written before the restart and read
  after, would show the machine come back -- and prove the sync the
  reboot path makes.
- [ ] **HW-10 ACPI's methods run, and a laptop's power**: the tables are
  read without an AML interpreter (`firmware/acpi.zig`: the `_S5`
  package alone), so nothing the firmware says through methods is
  known: the battery and the charger, the lid and the power button,
  temperatures and fans, a device's power states. An interpreter, then
  suspend to memory (S3 or s2idle), the CPU's frequency (amd-pstate,
  Intel's HWP) and deeper idle states than `hlt`. When MyOS is to run
  on a laptop off its charger (after HW-2).
- [ ] **HW-11 USB beyond keyboards and mice**: the xHCI driver does the
  interrupt endpoints of boot-protocol HID devices (`xhci.zig`,
  `hid.zig`); a USB stack would have hubs, devices that come and go
  while it runs, control, bulk and isochronous transfers for any
  driver, and HID report descriptors read. HW-8 brings bulk transfers
  for storage; this is the rest, when a device that needs it is to
  work (a hub, a headset, a webcam, a USB network or Wi-Fi adapter).
- [ ] **HW-9 NUMA**: nodes told apart (ACPI's SRAT), memory given from the
  CPU's own node, and `/sys/devices/system/node` saying so (today one
  node with everything: `procfs.zig`). When a machine with several nodes
  is a target.
- [ ] **HW-15 The framebuffer's speed on the test machine**: the
  framebuffer is mapped write-combining (`arch/x86_64/pat.zig`), measured
  so far only in QEMU, where it shows what reading the screen back costs
  and little of what writing to it gains
  ([development](development.md#the-framebuffer-write-combining)).
  On a real machine the firmware's MTRRs most often made it uncached
  before; the boot log's `info(pat)` line says what they make of it there.
  - *Done when*: the test kernel's framebuffer case (a fill, a line and
    its scroll, a scroll) has run on the test machine with the framebuffer
    write-combining and with it write-back as before (a command-line word
    that leaves the PAT alone, added for this), and both sets of numbers
    and the `info(pat)` line are in development.md.

## Testing, CI and observability

Next free id: TEST-39

*Planned*

- [ ] **TEST-17 "I/O stress" stopped by the watchdog, once**: in CI
  (2026-12-13, the four-CPU suite under UEFI, Debug) the case's second
  run on the FAT32 volume, which takes under a second, was not done
  after 90 s. Nothing was deadlocked: three CPUs ran ordinary code in
  `unlink` and `stat` on the volume, the eight workers had made 170 to
  205 calls each, and the NVMe watchdog had just ended a round, which
  fits completions or wake-ups that came a second late; the report did
  not say. More than 300 runs of the case with QEMU held to two loaded
  host CPUs did not show it. The hang's report says the disk's queues
  and where the sleeping threads wait since then (docs/testing.md):
  read it the next time it is seen, find the cause and fix it.

- [ ] **TEST-37 A WPA3 join's data once unanswered in CI**: in one CI
  run (49683117185) both release `tests_kvm` jobs failed
  `/test/wifi_join wpa3` at check 104: after the WPA3 join, the ARP
  request for the AP through a packet socket on `wlan0` got no reply in
  5 s. The same jobs passed in 7 runs since, on that code and after, and
  in over 400 local runs (KVM, two host CPUs shared with busy loops).
  Read and ruled out: the 4-way handshake's last message going after
  the ARP, a DHCP keeper on `wlan0`, the stack taking the reply from the
  packet socket, SAE and association retries, netlink ports, a lost
  wakeup in a timed receive. On a failure of check 104 the test now
  prints the AP's stage, keys and data counts, the station's counters
  with the line of its last drop, the air's last 48 frames with their
  protected bit, the packet socket's delivery counts and the socket's
  queued bytes: read them the next time it is seen, find the cause and
  fix it. Beside it, unlike mac80211, `cipher.Replay.slot` counts
  non-QoS data on the management frames' slot (16, not 0).
  - *Done when*: the cause is found and fixed, with a check that fails
    without the fix.

*When needed*

- [ ] **TEST-38 QEMU's llvmpipe given /dev/udmabuf again**: Mesa 26.3.2's
  `lp_fence_get_fd()` finishes every context of the screen from the
  calling thread without a lock; with `/dev/udmabuf` open to QEMU,
  virglrenderer's fence thread calls it while QEMU's main thread draws,
  and QEMU crashes in `lp_setup_bin_triangle` (reported to Mesa:
  https://gitlab.freedesktop.org/mesa/mesa/-/work_items/17304). CI's
  gpu job keeps `/dev/udmabuf` from QEMU and gives it only to Venus's
  render server, through a set-group-ID `setpriv`
  (`MYOS_RENDER_SERVER_VIA`, ci.yml's render-node step). When a Mesa
  release fixes `lp_fence_get_fd()`, `scripts/install-mesa.sh` moves to
  it and the workaround goes: `/dev/udmabuf` open to the job's user as
  before, `MYOS_RENDER_SERVER_VIA` and its wrapper out of
  `scripts/test-qemu.sh`.
  - *Done when*: a Mesa release with the fix is pinned, and the
    `udmabuf` group and the render server's launcher are gone.
- [ ] **TEST-34 CI's QEMU at 11.2.0**: when QEMU 11.2.0 is released, CI's
  QEMU (`tools.versions`, `scripts/install-qemu.sh`) moves to it; it has
  the fix for AMD-Vi's events written with address 0 (commit 4adfb43),
  so `/test/pcidev` stops taking address 0 under QEMU's `amd-iommu`. The
  events' read and write flags are still wrong there (a page fault's
  access in GN/NX with I always set, RW never set: a write is told as a
  read), reported to QEMU:
  https://gitlab.com/qemu-project/qemu/-/work_items/5186; `/test/pcidev`
  allows for it (`qemu_amd`: a write fault may be told as a read).
  - *Done when*: CI runs 11.2.0 and the allowance for address 0 is gone;
    and once a QEMU release CI runs fixes the flags, the allowance for
    them is gone too (`qemu_amd` with it).
- [ ] **TEST-31 The walk's own frames smaller, and setting times
  measured**: every path a system call walks has `Path.fromWalkInto`
  (its `Walking` is 424 bytes) and `vfs.walkGiven` (624) on the stack,
  and making a directory in myfs has `volume.mkdirFlags` (736); each
  is a share of the deepest paths. No benchmark sets a file's times or
  copies one up through an overlay, so those paths' speed is not seen.
  - *Done when*: the deepest path is some hundreds of bytes lower
    again, and `tools/bench` has a `utimensat` and a copy-up case,
    each against Linux.
- [ ] **TEST-18 `/test/filemap` check 199 fails on a loaded host**: the
  eight programs that map one file "took 1798 pages" where fewer than
  794 are allowed (1 of 6 runs, four emulated CPUs on two loaded host
  CPUs, 2026-12-13). `runHolders` counts the machine's free pages before
  and after, so it also counts what the kernel's heap grew by when more
  of the eight `execve`s read the program at once than in the warm-up
  round. Count what the programs' own mappings took (TEST-14's rule).
- [ ] **TEST-19 "the card's link down and up" check 10 on a loaded
  host**: right after the link went down ARP knew the host again
  (`helpers.networkLinkChange`, `stack.knows(host)`), once, in the whole
  four-CPU suite under UEFI with two busy host CPUs beside QEMU
  (2026-12-13). Most likely a frame of the host's taken in after the
  link was seen down taught it again: find whether the stack takes
  frames in then (its fault) or the check looks too early (the case's).
- [ ] **TEST-15 A profile of a load that waits often**: `/proc/profile`
  samples at the tick, which is one timer 10 ms on, set again each time
  a CPU leaves its idle loop (`timer.arm(.running)`), so a load whose
  CPUs idle every few milliseconds is hardly sampled: 48 samples of the
  5 seconds of dpkg's install, where every call was
  then timed by hand. Sample on a timer of its own (the HPET or the
  APIC's, at Linux's `perf` default of 4000 a second), or keep the tick's
  phase across idle, in kernels built with `-Dbench`; measure that a
  run of the install has thousands of samples.
- [ ] **TEST-14 Cases that can fail without a bug**: read 2026-12-09, each
  checks a time bound, a count others move too, or memory in a state it
  does not set up. Make each count only what it is about (its own
  objects, as the EROFS case counts its volume's pages asked; the
  pools' pages with the free ones: `helpers.pagesBesidePools`; what its
  own CPU took: docs/testing.md, "a case counts what it owns"), wait
  for a condition, not a time, or give a bound the wait really has.
  What is left:
  - *Times.* "UDP longer than a frame": one datagram through the host's
    echo and back, not sent again; one the host loses fails it, and
    sending it again would hide a fragment the stack got wrong now and
    then. Find what the stack can check of its own fragments instead.
    "page cache: on the NVMe disk, neighbours ..." and "... write-back
    by the timer ...": how fast a thread of the cache keeps up with the
    case (read-ahead counted done, throttles counted). The DHCP lease
    with short times: "renewing and rebinding" (two unanswered) assumes
    the ask at T1 ends before T2 (half a second).
  - *Counts others move.* "process exit status outlives the process
    ...": the footprints with the exited process and at the end (pages,
    stacks, its heap bytes more than before) are the whole machine's,
    and so are the count of threads alive (check 20: a kernel thread
    started meanwhile, an I/O thread of the page cache) and of
    processes. Every case with one `expectFootprint` or a
    whole `footprint` compared at its end after the network has run
    (the sockets cases, SO_REUSEPORT, the Go server, netgrant, netlink,
    sockopts, linger, timeouts, messages, UDP, unix; "per-process
    limits", "user faults kill only the process", "syscall return
    states" too): a heap user of the background moves the heap's bytes.
  - *Memory in a state.* "myfs: a file that is read has its pages in
    the cache ...": counts its own file's object, but still fails if the cache is at its limit and drops a clean page of
    it before the count.

- [ ] **TEST-11 The `userland` scenario's apt that could not connect**:
  once (2026-12-09, Debug, KVM, two CPUs, the host under load) `apt-get
  install` of the archive's 48 packages fetched 35 and failed every
  other with "Unable to connect to 10.0.2.2:<port>". That message is a
  follow-on: apt's http method puts an address whose connection failed
  once (refused, timed out, or any error `SO_ERROR` told) in a set it
  keeps for the rest of the run and never tries it again, retries too
  (seen with a proxy nobody listens at: the first failure says
  "Connection refused", every one after it "Unable to connect"); the
  first failure's own message was not printed. The server's log had no
  line for the 36th connection, so it never answered it. Not reproduced
  in 28 more runs of that boot (KVM; QEMU on one host CPU with a busy
  loop on it; three runs at once with seven busy loops) nor in two runs
  of the whole scenario, one beside a `zig build`; the pcaps of those
  runs were clean (no SYN sent again, no reset from QEMU's network, SYN
  to SYN-ACK at most 7 ms, no port of the guest's used twice).
  MyOS's `connect` sends a SYN nobody answers again after 1, 2, 4 s ...
  and gives up after six, and takes a reset as refused, as Linux does
  (`tests/host/tcp_test.zig`). The scenario now keeps what tells the
  cause the next time it happens: apt's own word on the first failed
  fetch (`Debug::pkgAcquire::Worker`), each boot's part of the server's
  log (`served.log`, with a line for a connection that brought no
  request or whose answer could not be sent), and the Debian boot's
  frames (`net.pcap`) when that boot fails; a failed CI job uploads
  them as `userland-net-<mode>` (the pcap cut to the frames' headers).
  Then find the cause there.
  One candidate is ruled out: a local port taken again to the same peer
  within its TIME-WAIT, which QEMU's user networking may answer with a
  reset. `connect` walks the range per peer as Linux does, so a port
  comes back to the same peer only after the whole range.

- [ ] **TEST-1 Kernel cases that count every timer of the kernel**: `kernelStress`
  (check 7) and `timerChecks` (checks 1, 7, 13, 15, 17) compare
  `timer.pending()` with an earlier count, so another part's timer that
  comes or goes meanwhile fails them. Count only their own timers, as
  the wait-queue case does with `timer.pendingOf`.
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
- [ ] **TEST-9 The test image not held whole in memory**: the test
  kernel's image, with its fixtures (the .NET programs most of it), is
  208 MiB that the boot loader puts in memory, so the test machine has
  512 MiB and each fixture
  added takes from every case's room. The fixtures on the test disk, or
  the image as an EROFS volume read from the ISO, so that the machine's
  memory is what the cases need.
- [ ] **TEST-6 CPU and memory usage statistics, scheduler tracing and kernel
  profiling** beyond `/proc/syscalls`, `/proc/lockstat`, `schedstat` and
  the `-Dbench` profiler. For tracing: a ring of events for each CPU,
  cheap enough to leave on, dumped on demand and in a panic's report
  ([research](research.md)).
- [ ] **TEST-21 An install-like benchmark that runs without Debian**:
  a benchmark in `tools/bench` with the shape of `dpkg`'s work (a file
  unpacked as `.dpkg-new`, `fsync`, a `rename` into place, many
  `execve`s) that `tools/bench/run.sh` runs on both guests, so the
  install's speed is measured where there is no seed. The tasks judged
  by the install (FS-105, FS-106) can be measured only with the seed
  today. *Done when*: the benchmark is in the runs' results for MyOS
  and Linux, and its ratio is near the install's own.
- [ ] **TEST-22 The install of Debian measured against Linux again**:
  Linux's side (the same 69 packages by the same `userland` program
  over ext4: `dpkg`'s part 2.50 to 2.54 s) is of 2026-12-09 and was
  not run again when MyOS's was last measured (2.76 to 2.90 s, 1.1
  times); and the three steps of `userland install debian` together
  (43 s with KVM, 2026-12-09) were never measured against
  `debootstrap` on Linux
  ([development](development.md#where-things-stand) has `dpkg`'s
  part). *Done when*:
  both sides are measured in one sitting and both figures are in
  development.md.
- [ ] **TEST-23 The benchmark as another user than 0, kept in the
  tree**: every figure for a checked user's walk was made with a local
  build of `tools/bench/bench.zig` that sets the filesystem user to
  1000 around the timed part (`setfsuid`), and the profiles of one
  walk with builds that loop one benchmark; neither is kept. *Done
  when*: `tools/bench/run.sh` runs the storage benchmarks as user 1000
  by an option, and one benchmark in a loop for the profile by
  another.
- [ ] **TEST-24 `native_seq_write` and `http_go` with one copy spread
  too widely to compare**: one run of `native_seq_write` on myfs gives
  34 to 161 µs a call across its five runs, and `http_go` with one
  copy 11.8 to 42 µs (its fastest calls 7.8 to 8.0 µs).
  Find what makes the spread (the
  write-back's timing for the first, most likely), or mark the two in
  the results as not comparable. *Done when*: each has a spread as the
  other benchmarks', or the results say they have none to compare by.
- [ ] **TEST-25 CI's Debug `others` job, measured with `userland`'s
  boots under KVM**: the job's time with those boots was written as an
  expectation (about 10 minutes, just under 7 without them), never as
  a measurement. *Done when*: the figure of a CI run is in
  [testing](testing.md), or the line is gone.
- [ ] **TEST-26 `.vscode/launch.json`'s comment on test programs'
  symbols**: it says to add a `target modules add` line for every test
  program; all are linked at `0x400000`, so several lines give
  overlapping symbols ([debugging](debugging.md)). *Done when*: the
  comment says one program at a time.
- [ ] **TEST-27 A model checked against the code it describes**: the
  models in `tests/models/` name the functions they describe, and
  keeping the two in step is by hand
  ([research](research.md)). A candidate only: a check that fails when
  a function a model names changes without the model (a hash of the
  named functions' text kept beside each model, say). When a model is
  found to have fallen behind its code.

---

## Desktop

Next free id: DESK-84

What the desktop is to be is in
[decisions](decisions.md#the-desktop-as-decided-2026-12-01).

**Done when:** several user programs show windows and are used through
them, and a graphical terminal runs.

*Setting a desktop up*

*The GPU*

- [ ] **DESK-33 A commit's out-fence, and commits that return before
  they are done**: a commit takes the plane's `IN_FENCE_FD` (a sync
  file's descriptor) and waits for it in the ioctl, before the commit
  is put in place, so even a `NONBLOCK` commit returns only once the
  fence is signalled. The CRTC's `OUT_FENCE_PTR` is not attached, so a
  compositor that looks for it does without. To do: `OUT_FENCE_PTR`
  giving a sync file that is signalled when the commit is on the
  screen, and a `NONBLOCK` commit that returns before its fence is
  signalled and is put in place after, which is when Linux's `EBUSY`
  for a second commit before the first is done begins to exist here.
  - *Needs* nothing. *Done when*: a ring-3 test commits `NONBLOCK`
    with a fence that is signalled later and sees the call return at
    once and the framebuffer shown only after the signal, reads a
    commit's out-fence, and gets `EBUSY` for a commit made while one
    waits.
- [ ] **DESK-58 A served node's submits queued behind their fences,
  not waited for by the caller**: a request of a driver process's that
  names points of the caller's sync objects to wait for has the kernel
  wait for them on the caller's thread before the driver sees the
  request again (`pcnode.zig`, `drm/served.zig`), so a submit blocks
  its caller until its in-fences are signalled. Linux's GPU drivers
  queue a submit behind its fences instead (`drm_sched`) and return at
  once, and Vulkan's queues expect that of a submit with waits. The
  driver told of the fences (an id for each it can wait on, or the
  kernel holding the request back until they are signalled while the
  caller goes on), so a submit returns at once.
  - *Needs* DESK-18 showing it matters (NVK submits from its own
    thread when a wait is not yet there). *Done when*: a test driver
    on QEMU's `edu` device gets a submit whose in-fence is signalled
    a second later; the caller's call returns at once, and the
    driver's device work starts only after the fence.
- [ ] **DESK-18 NVIDIA's GPUs from Turing (RTX 20) on**, as such a process: a thin
  driver over the GSP firmware (as Linux's Nova; Haiku's port of NVIDIA's
  open kernel module is the other reference), Mesa's NVK on top. Needs a
  machine with such a card to test on: mine has an RTX 5070 Ti, and a
  second GPU (AMD's, built in) that can hold the screen while QEMU is
  given the NVIDIA card (VFIO), so the driver is tried in the scripted
  tests, on that machine only and with me at it. It is written ahead,
  against a model of the card, and tried on the card with me.
  The driver never writes the card's VBIOS, its firmware's flash or any
  other memory that outlives a reset; a host test shows it has no such
  path.
  - Research first, ending with my yes or no,
    as HW-3: how far Nova and NVK are by then, how large the
    thin driver is, and what a GPU with open documentation and a
    smaller driver (Intel's, AMD's) would cost in its place.
  - *Written*, for the GB20x family (`src/drivers/nvidia_*.zig`, run by
    hand as `/usr/lib/myos/drivers/nvidia`), as one driver:
    - the bring-up to GSP-RM running: the chip identified and anything
      else refused, GSP-RM 570.144's files parsed and the FMC's
      signature checked, the framebuffer's reserved parts worked out,
      the Chain of Trust sent to the FSP, the command and message rings
      with their first RPCs, and the unload. Its firmware is fetched
      onto the machine by `firmware fetch`, not shipped.
    - GSP-RM's objects (`nvidia_rm.zig`) and memory (`nvidia_mem.zig`,
      `nvidia_mmu.zig`): the VRAM heap, the driver's own page tables in
      VRAM, BAR 1's windows, GPU address spaces handed to GSP-RM as
      externally owned, system memory mapped by its bus address; checked
      once at the start through BAR 1.
    - the channels (`nvidia_chan.zig`) with a copy engine's channel of
      the driver's own (`nvidia_copy.zig`), and the render node's
      nouveau uAPI for NVK (`nvidia_drm.zig`), attached as `nouveau`
      1.4.3 and served on the kernel's node (`nvidia_node.zig`).
    - the display (`nvidia_disp.zig`, `nvidia_evo.zig`, `nvidia_dp.zig`,
      `nvidia_present.zig`): TMDS and DisplayPort (SST, the link trained
      through GSP-RM) outputs with their EDIDs, mode sets, flips at
      their vblank, hot-plugs, served through the kernel's DRM card,
      the pictures copied into VRAM by the copy engine.
    - all of it started and ended in order by `nvidia_card.zig`; host
      tests run each part and the whole driver against a model of the
      card, and end with nothing held.
    - what the session on the card needs: every step said as a `STAGE`
      line and a failure with the last register and call, `--trace`
      and `--trace-regs`, `--check` (reads only) and `--pattern` (a
      picture of the driver's own on every monitor);
      `scripts/run-qemu.sh --vfio` and `MYOS_NVIDIA_FIRMWARE=1
      scripts/build.sh` for the card given to QEMU
      ([using](using.md#an-nvidia-card)).
    - checked against nouveau and nova-core in Linux 7.4 where the
      model had been written from the driver: the FMC's boot
      parameters, the FSP's answer, the message ring's advance, the
      display's internal controls, look-up tables and AUX rule, the
      channels' privilege, USERD and order of calls.
  - *Waits for the card*: DESK-80; then NVK on top, and the kernel
    starting it on its own with its `RLIMIT_MEMLOCK` raised
    (`kernel/driver_programs.zig`).
  - *Needs* HW-2, DESK-80. *Done when*: on that machine the
    compositor shows on the card's output and `vkcube` renders through
    NVK.
- [ ] **DESK-80 The GB20x's driver tried on the card**, with me at it:
  the RTX 5070 Ti given to QEMU by VFIO, each step's log kept. The
  steps and what each line means are in
  [using](using.md#an-nvidia-card); nothing of it has run on a card.
  1. The host: the monitor on the built-in GPU's port (the card is the
     one the host starts its screen on), started with
     `vfio-pci.ids=10de:2c05,10de:22e9
     modprobe.blacklist=nvidia,nvidia_drm,nvidia_modeset,nvidia_uvm,nouveau,nova_core`
     on the kernel's command line; `lspci -nnk -s 01:00` says
     `vfio-pci` for both functions. A second monitor (or the same
     one's other input) on the card: HDMI first, DisplayPort after.
  2. `MYOS_NVIDIA_FIRMWARE=1 scripts/build.sh`, then
     `sudo scripts/run-qemu.sh --vfio 01:00.0 --vfio 01:00.1 2>&1 | tee nvidia.log`.
     The kernel's log names the card among the PCI devices and
     `firmware list` its address. If the machine does not start or the
     card's BAR 1 (16 GiB) is not placed, that is QEMU's and OVMF's
     setup, not the driver's.
  3. Logged in as root: `nvidia --check /dev/bus/pci/<address>`:
     `CHECK ok` with `GB203`, a framebuffer of 16 GiB, and the BARs.
     Settles: the chip's identification, the BAR layout, the FSP's
     boot state read through the register list.
  4. `nvidia --pattern /dev/bus/pci/<address>`: the `STAGE` lines up to
     `running` (the bring-up: the Chain of Trust, the FMC, GSP-RM's
     first answers), `vram_round_trip`, `channels`, `copy_engine`, the
     `OUTPUT` lines (the monitor found, its EDID's size and mode),
     `PATTERN output <n>: … shown at a vblank ok`, and the picture on
     the monitor: eight bars in the order white, yellow, cyan, green,
     magenta, red, blue, black, a grey ramp below, a white line all
     around. Then `STAGE released ok`, `STAGE unloaded ok` and `GSP-RM
     stopped, its core halted`. Once more ended with Ctrl+C while the
     picture is held: the same three lines, and the next run starts. Once
     with HDMI, once with DisplayPort (`MODE … DisplayPort link <n>
     lanes at <n> kHz`), once with the monitor pulled and put back
     while the picture is held (`HOTPLUG`).
  5. `nvidia /dev/bus/pci/<address>`, left serving: `render_node` and
     `display.served`. First in the same machine, which says whether
     the card can be brought up a second time after an unload without
     a reset; if that is refused or fails, in a machine started again. With Debian installed in the
     machine: `modetest -M virtio_gpu -c`, then a mode set with
     `modetest -M virtio_gpu -s <connector>:<mode>`, then sway on it.
  6. A failure: the last `STAGE`, the `FAIL` lines; QEMU started
     again, the step run with `--trace` (and `--trace-regs` before
     `running`), the log kept.
  What only the card settles, each a place the driver follows a
  reference the model cannot prove: the FSP's answer's layout and the
  boot parameters' (nova-core's); GSP-RM 570.144's sizes of the
  structures the driver fills by offset; the heap GSP-RM is given
  (134 MiB for 16 GiB, by nova-core's and NVIDIA's own bounds of 88
  to 280 MiB, where nouveau gives at least 170); waits of 5 s
  where nouveau waits longer; whether GSP-RM's answer carries its
  call's sequence number (no reference relies on it: an answer is
  matched by its function and the handles it repeats, so the answer
  to a call that timed out and was made again the same cannot be told
  from the second's);
  the page entries' classification bits (nouveau's header and
  nova-core name them differently); the TLB invalidation's flags on
  BAR 1; page tables written through BAR 0's window while GSP-RM owns
  BAR 2; the golden context made in an address space of the driver's
  own tables; the copy class's methods (0xcab5 as 0xa0b5's); the
  interrupt tree's leaves above 8; push buffers in VRAM; a surface
  scanned out of system memory where no copy engine runs; the status
  values GSP-RM answers with. Of the display: the display ids GSP-RM
  gives a DP++ port (one for DisplayPort and one for TMDS on the same
  connector, of which the driver must show the one a monitor answers
  on); HDMI as TMDS without HDMI's own setup (infoframes, scrambling
  above 340 MHz); a surface scanned out of memory the kernel's display
  owns, which the card reads as PCI-coherent system memory. Of the
  machine: the bus addresses a driver's memory has, 248 to 512 GiB,
  which with the card given to QEMU the host's IOMMU must map too
  (its address width, and the ranges the host reserves).
  **Before step 4, once: whether a reset brings the card back.** A
  run that leaves GSP-RM running (a driver killed, an unload that
  failed) needs the card reset, and whether the reset QEMU asks the
  host for at the machine's start clears a GB203 in that state is not
  known. Tried deliberately: `nvidia --pattern`, `kill -9` of it
  while the picture is held, QEMU started again, `nvidia --check`
  and `nvidia --pattern` again. If the card does not come back
  (`GSP-RM runs already`, or the chip no longer read), only a restart
  of the host clears it; the card is the one the host starts its
  screen on, so the host is restarted before anything else is tried
  on it, and from then on every run that ends without `GSP-RM
  stopped, its core halted` is followed by a restart of the host.
  - *Needs* me at the machine. *Done when*: steps 3 to 5 pass on the
    HDMI and the DisplayPort output, their logs kept, and what failed
    is fixed or a task.
- [ ] **DESK-70 A VRAM buffer with no BAR 1 window on the GB20x's node**:
  the render node hands out a VRAM buffer only with a window of BAR 1
  (`DRM_BUFFER_BAR`), so the buffers NVK may make are bounded by BAR 1's
  size, not by VRAM's. The node needs a kind of buffer the CPU does not
  map (or maps on demand), as nouveau's VRAM-only buffers.
  - *Needs* DESK-18. *Done when*: on the card a program holds more VRAM
    in buffers than BAR 1 is large, and the model shows the buffers with
    no window are never mapped by the CPU.
- [ ] **DESK-71 NVK's large requests through the served node**. The
  node's rounds carry 56 GEM handles, 56 sync points to wait for, and
  eight objects to signal per request. NVK asks for up to 4096 bind ops
  and 256 syncs, so a larger VM_BIND or EXEC is refused with `E2BIG`.
  The node should take more per round, or the driver should cut a
  request into parts that keep nouveau's all-or-nothing checks. An
  EXEC's in-fences should be waited for by the driver, not on the
  caller's thread, as nouveau's scheduler does.
  - *Needs* DESK-18. *Done when*: a VM_BIND of 4096 ops and an EXEC
    with 256 syncs pass in the host tests and on the card.
- [ ] **DESK-72 HDMI as HDMI on the GB20x**: the AVI infoframe, audio,
  and modes above 340 MHz (TMDS scrambling, told to the sink through SCDC,
  which keeps nothing over a power cycle); the port is driven as DVI now,
  up to 340 MHz.
  - *Needs* DESK-18. *Done when*: a 4K monitor runs at 60 Hz on the
    card's HDMI port and plays sound, and the model checks the
    infoframe and the scrambling.
- [ ] **DESK-73 The GB20x's display interrupt**: a flip's end and vblank
  told by the display's interrupt (MSI-X through the node), not read
  from the window's notifier every 10 ms while a flush waits.
  - *Needs* DESK-18. *Done when*: a flip ends within a millisecond of
    its vblank on the card, the driver idle between frames, and the
    model raises and checks the interrupt's acknowledgement.
- [ ] **DESK-74 A display ring's scanout says its mode, the driver its
  limits**: `GPU_SCANOUT` carries the CRTC's mode (the GB20x's driver
  picks the first EDID mode of the size now, so of two refresh rates of
  one size only the first can be set), and a driver tells the kernel the
  highest pixel clock of each output, so that modes it would refuse are
  not listed.
  - *Done when*: a program sets the second refresh rate of a size on
    the GB20x's model and gets it, and a mode above an output's clock
    is not listed; virtio-gpu unchanged.
- [ ] **DESK-75 A hardware cursor on the GB20x**: the cursor channel
  (`GB202_DISP_CURSOR`) with its image in VRAM, offered through the
  display ring; compositors draw the cursor into the picture now.
  - *Needs* DESK-18. *Done when*: sway's cursor moves without a flip on
    the card, and the model checks the cursor's methods.

*MyOS's own compositor*

- [ ] **DESK-20 A compositor of MyOS's own in Zig**, the default once it is
  ready: Wayland to programs, `river-window-management-v1` to window
  managers (River's run on it), Xwayland, its rendering tested on the
  host against reference images. It refuses what a program's profile does
  not allow (screen capture, global grabs, virtual input, surfaces over
  everything) and draws a mark no client can on prompts and the chooser.
  - *Done when*:
    the `desktop` scenario (with vkcube and glmark2) passes on it in place of
    Debian's, one of River's window managers runs on it, and a program
    whose profile does not allow a screen capture is refused one.
- [ ] **DESK-21 The file chooser as a powerbox**: a trusted chooser that adds the
  chosen file to the program's view, through a right only it holds ("add
  to another process's view").
  - *Needs* DESK-11, DESK-20. *Done when*: a program whose
    view has none of the person's files opens the one they chose
    through the portal and no other.
- [ ] **DESK-22 A launcher, and a simple editor or file viewer**, as the desktop's
  first programs of MyOS's own.
  - *Needs* DESK-20, DESK-21. *Done when*: the launcher lists what
    `apt` installed (their `.desktop` files) and starts each with its
    profile, and the editor opens and saves a file through the
    chooser.
- [ ] **DESK-43 A MyOS logo at start**: MyOS's own logo drawn from the
  first frame the boot has a screen (the UEFI framebuffer, then the GPU's
  once its driver is there) until the login or the desktop takes the
  screen over, with the boot's messages kept a key away; the logo MyOS's
  own, not a Linux distribution's.
  - *Needs* DESK-20. *Done when*: a boot under QEMU shows the logo from
    the first frame until the login (seen in the `desktop` scenario's
    screen check), and a key shows the boot's messages.

*When needed*

- [ ] **DESK-68 `desktop remove` puts back how apt had the list's
  packages marked**: `desktop install niri` asks apt for the list's
  packages by name, so one of them that was installed before only for
  another package (marked automatic) is marked as asked for from then
  on, and `desktop remove niri` leaves it so: the packages are the
  ones from before, that mark is not. And a package of the list's that
  a person installs by name between an install that stopped and its
  next run is taken for the install's and removed with it. The install
  keeps, before each run of apt, which of the list's packages are
  installed and how they are marked, and the removal marks and takes
  only by that.
  - *Needs* nothing. *Done when*: in the `desktop_niri` scenario a
    package of the list's that was marked automatic before the install
    is so again after the removal, and one installed by name between
    two runs of the install stays.
- [ ] **DESK-64 The firmware a machine needs, offered when it is
  installed**: `firmware fetch` brings the device firmware of the
  hardware present, but only when it is run: nothing after
  `myos-install`, at the installed system's first prompt, says that a
  device here needs firmware it does not have. The first boot of an
  installed MyOS says which of its devices `firmware list` finds
  without their files, and how to fetch them, as Debian's installer
  names the firmware it is missing.
  - *Needs* nothing. *Done when*: the first boot of a disk
    `myos-install` made, on a machine given a device of the table's
    (a QEMU device whose ids a test table names), says the package
    and the command, and says nothing once its files are in place.
- [ ] **DESK-65 A served GPU's `driver` link in `/sys`**: every PCI
  device a driver program runs for has its `driver` link and its
  directory in `/sys/bus/pci/drivers` (`kernel/pci_sysfs.zig`), but a
  GPU whose node a driver process serves is laid out by
  `drm/served.zig`, which has neither. Programs that find a GPU's
  driver by that link (Mesa's loader falls back to it) see none.
  - *Needs* nothing. *Done when*: in the `userdriver` scenario
    `/sys/bus/pci/devices/<the edu device>/driver` names the test
    driver's directory, which links back to the device.
- [ ] **DESK-76 A program maps only its own VRAM on the GB20x, cleared
  by the card**: VRAM is cleared before it is handed out, by the CPU
  through BAR 1 (a window made for it where the block has none). It
  is to be cleared by the copy engine (nouveau clears through it too),
  and the driver's maps into a program's address space are to take
  only VRAM that program holds.
  - *Needs* DESK-18. *Done when*: a host test shows a block of another
    program's is refused, and the time to make a large buffer is
    measured before and after on the card.
- [ ] **DESK-77 NVIDIA's page tables written faster**: the driver writes
  them through BAR 0's window onto VRAM, two 32-bit writes an entry and
  a window move each 64 KiB, and holds at most 64 MiB of tables. If
  binding buffers shows up in NVK's timings on the card, write them
  through BAR 2 or the copy engine instead, and let the table pool
  grow.
  - *Needs* DESK-18 running NVK. *Done when*: the time to bind and
    unbind is measured before and after on the card.
- [ ] **DESK-78 Sparse bindings on the GB20x**: the driver's memory
  refuses a sparse range (`VM_BIND`'s sparse flag answers `ENOMEM`), which
  Vulkan's sparse resources need: sparse entries in the page tables
  (valid off, the sparse PCF), unmapped back to sparse, not to invalid.
  - *Needs* DESK-18 running NVK. *Done when*: NVK's sparse binding
    tests pass on the card, and the model reads sparse entries back.
- [ ] **DESK-81 The GB20x's display where it is short of nouveau's**:
  a head the firmware left lit found and turned off before the first
  mode set (`GET_ACTIVE`), for a card whose option ROM ran; push
  buffers in system memory, nouveau's default, if the ones in VRAM do
  not work on the card; DisplayPort's link training tunable repeaters
  (LTTPRs: their capabilities at DPCD 0xf0000 are not read, and a
  training aims at the sink alone, never at each repeater in turn); the
  sink count (DPCD 0x200) read at the sink's interrupt, the output
  marked changed when it differs; a deferred I2C write asked after with
  I2C's write status update, not sent whole again. The sink's
  interrupt and a plug under a lit head check the link and train it
  again in the model only.
  - *Needs* DESK-80. *Done when*: a DisplayPort monitor switched off
    and on shows its picture again without a new mode set on the card,
    and a monitor behind a repeater (a dock, a long active cable) trains.
- [ ] **DESK-82 The GB20x's channels where they differ from nouveau's**:
  the golden context in an address space GSP-RM manages
  (`NV90F1_CTRL_CMD_VASPACE_COPY_SERVER_RESERVED_PDES`; it is made in
  one of the driver's own tables now); a channel that had a
  robust-channel error kept on GSP-RM until its program frees it (it
  is freed at once now); the node's answers where they are not
  nouveau's (`ENOSYS` for an engine it does not know, `ENOSPC` for a
  map over another, the sizes `GETPARAM` says, no notifier object, a
  `VM_INIT` range past 2^40 refused where nouveau takes one up to
  2^47); 62 channels in all and 8 a file; the page tables of all
  address spaces from one pool of 64 MiB of VRAM, of which one address
  space takes at most half, where nouveau allocates each table from
  VRAM as it is needed; one file at most half of the 1024 buffers and
  half of the 1024 pieces of pending work, where nouveau has no such
  tables; an `EXEC` held for a full ring answered `EBUSY` after 5 s,
  where nouveau's scheduler keeps it and calls the channel hung after
  10 s; memory the card may still reach after a TLB invalidation or a
  free GSP-RM did not take kept out of use until the driver process
  ends, with nothing that restarts the driver or resets the card.
  - *Needs* DESK-80. *Done when*: each is as nouveau's in the host
    tests, or shown on the card not to matter.
- [ ] **DESK-83 The firmware's screen handed to a display's driver**: a
  card that holds the firmware's framebuffer is given to no driver, so
  on a machine whose only GPU it is the driver cannot run; and the
  first display attach of a driver run by hand is refused while a
  program holds the firmware's card open (Linux takes simpledrm's card
  away under it, as the driver the kernel starts does here). A card a
  program holds past a driver run by hand stays that display's without
  a driver until the program closes it (its calls wait 5 s each), and
  one with a 3D side is never given back to the firmware.
  The console moves off the framebuffer, the card is handed out, and
  the DRM card passes from the firmware to the driver with its files
  told. The card of a display served by a driver process also says
  `virtio_gpu` as its driver's name, whoever serves it: it is to say
  the driver's.
  - *Needs* DESK-18. *Done when*: on a machine with one GPU the driver
    takes the card the console was on, and sway started before the
    driver shows on the driver's outputs after.
- [ ] **DESK-79 DisplayPort beyond one SST stream on the GB20x**: MST
  (several monitors on one port), DSC, more than 8 bits a colour, link
  training through repeaters one by one (LTTPR non-transparent), the
  sink's post-training adjustments, and eDP's table of rates. Only one
  SST stream at 8 bits a colour is driven now.
  - *Needs* DESK-18. *Done when*: two monitors on one DisplayPort port
    of the card show two pictures, and the model checks the MST
    sequence.
- [ ] **DESK-52 A `passwd` of MyOS's own**: on MyOS's own userland a
  password is set only by `myos-install` and by the console's `login`
  where root has none; nothing changes one later, or sets a person's
  (under Debian, Debian's `passwd` and `chpasswd` do). A `passwd` in
  Zig that writes `/etc/shadow` as `login` does (`app/accounts.zig`,
  `pwhash.setPassword`): user 0 for anyone, a person for themselves
  after their current password, which needs it set-user-ID or a
  service user 0 runs.
  - *Needs* nothing. *Done when*: a ring-3 test changes a person's
    password with it, the old one is refused at `login` and the new
    one let in, and a person cannot change another's.
- [ ] **DESK-56 A foreign `dma-buf` made known to a node's driver**: a
  `dma-buf` imported into a render node a driver process serves that
  is not one of its driver's buffers (a dumb buffer's, another GPU's)
  gets a handle, but the driver is told it as id 0, with no way to
  reach its memory. A GPU's driver needs the pages mapped in its
  device's domain to render into a compositor's buffer.
  - *Needs* nothing. *Done when*: a test driver on QEMU's `edu` device
    is given a dumb buffer of `/dev/dri/card0` imported by a program,
    maps it in its domain and fills it through DMA, and the program
    reads what it wrote.
- [ ] **DESK-61 A buffer in one GPU's memory shown by another**: the
  `dma-buf` of a buffer in a driver process's BAR is refused by every
  device but its own node (`EINVAL`, `drm.zig` `primeImportBar`), as
  no other device's DMA may reach a BAR here. A compositor on one GPU
  showing a program drawn on another (Linux's PRIME render offload: a
  laptop's NVIDIA card drawing for the built-in GPU's screen) needs
  it. Linux's `amdgpu` and `nouveau` move such a buffer to system
  memory when another device attaches; here the driver would be told
  to (a release-like entry naming the buffer), copy it to a buffer of
  the kernel's memory, and the `dma-buf` follow it, the CPU's
  mappings taken back and faulted in again from the new pages.
  - *Needs* DESK-18, and two GPUs to draw on one and show on the
    other. *Done when*: a test driver on QEMU's `edu` device moves a
    buffer of its BAR to its window when a `dma-buf` of it is imported
    on `/dev/dri/card0`; a program's mapping of it reads the same
    bytes before and after, and the card shows it.
- [ ] **DESK-62 A `dma-buf` of a device's memory as Linux names and
  reads it**: such a `dma-buf`'s mapping is named by its node in
  `/proc/<pid>/maps` (`/dev/dri/renderD<n>`) where Linux names it
  `/dmabuf:` and the name a program gave it (`DMA_BUF_SET_NAME`, not
  there either), and `read` of it gives nothing where Linux's is
  `EINVAL` (a `dma-buf` of the kernel's memory reads its bytes, as a
  `memfd`). Tools that list a process's buffers (`dmabuf_dump`,
  `/proc/<pid>/fdinfo`'s `exp_name`) read those.
  - *Needs* a tool or program that reads them. *Done when*: a ring-3
    test names a `dma-buf` with `DMA_BUF_SET_NAME`, finds its mapping
    under that name in `/proc/self/maps` and its exporter in
    `/proc/self/fdinfo`, and `read` of it is `EINVAL`.
- [ ] **DESK-47 A `dma-buf`'s fences as a sync file, and back**:
  `DMA_BUF_IOCTL_EXPORT_SYNC_FILE` and `DMA_BUF_IOCTL_IMPORT_SYNC_FILE`
  are not there (a `dma-buf` takes `DMA_BUF_IOCTL_SYNC` alone): the
  implicit side of fencing, which Mesa's Vulkan and compositors use to
  join explicit sync with buffers that carry their fences.
  - *Needs* nothing. *Done when*: a ring-3 test exports the fence of a
    buffer a command stream is writing, sees it signalled when the
    stream is done, and a fence it imports is waited for by the next
    reader.
- [ ] **DESK-51 What a process holds of the GPU, shown, and each ring
  watched by itself**: the bytes charged to a process are not in
  `/proc/<pid>/fdinfo` (Linux's `drm-total-memory`, which `nvtop` and
  `gputop` read), and a context's streams are watched for a hang in
  one order for all its rings, where the host runs each ring by itself
  (Venus's queues), so a long stream on one ring delays the clock of
  another's.
  - *Needs* nothing. *Done when*: `fdinfo` of a render node file lists
    its process's buffers' bytes as Linux's keys, and a test kernel's
    case blames the right ring's context when two rings of one context
    run streams of different lengths.
- [ ] **DESK-12 Sound**: a sound device behind ALSA's uAPI (`/dev/snd`, the PCM
  and control calls PipeWire uses), virtio-snd first, then Intel HDA and
  USB audio for a real machine; PipeWire and WirePlumber unmodified on
  it. Tested by a program that plays and QEMU's recording of it. The
  interface and virtio-snd are this task; each real card's driver
  becomes a task of its own when this one is begun.
  - *Needs* DESK-10. *Done when*: `aplay` straight to the device and
    `pw-play` through PipeWire both give the tone that was played in
    QEMU's recording, with no gap in ten seconds of it, and a
    recording through virtio-snd's input gives back what QEMU fed it.

- [ ] **DESK-39 The PS/2 keyboard and mouse found by libinput**: on a
  machine with only PS/2 input, libinput finds no device (their
  `/dev/input/eventN` nodes are there; what udev or libinput misses on
  them is not known), and sway 1.10.1 then crashes on its way out (it
  destroys its backend twice).
  - *Done when*: sway on a machine with only PS/2 input takes keys
    from the PS/2 keyboard, in a scenario.
- [ ] **DESK-40 virtio-gpu's cursor plane**: its cursor queue
  (`UPDATE_CURSOR`, `MOVE_CURSOR`) behind a cursor plane, as Linux's
  driver has; compositors draw the pointer into the picture today.
  - *Done when*: sway uses the cursor plane on virtio-gpu, and the
    host's screen dump shows the pointer where it was moved.
- [ ] **DESK-41 CEA modes from an EDID's extension block**: the video
  codes (VICs) of the CEA block are not read, only its detailed
  timings.
  - *Done when*: a host test reads an EDID with VICs into the modes
    Linux's `drm_edid.c` gives for it.
- [ ] **DESK-42 GTK4 programs and Ghostty on Mesa's CPU renderers**: a
  GTK4 program (`gtk4-demo`) and Ghostty under sway on llvmpipe. Ghostty
  hands GTK its frames as `dma-buf`s exported through EGL; Mesa's
  llvmpipe and lavapipe make those only through `/dev/udmabuf` (Linux's
  `udmabuf`: `UDMABUF_CREATE` on a sealed memfd), which MyOS lacks.
  Ghostty is not in Debian trixie; GTK4's demos bring
  `dbus-user-session`, `libpam-systemd` and `systemd-sysv` (32 packages,
  14.7 MiB).
  - *Done when*: a GTK4 program and Ghostty draw under the compositor
    as their reference screens show.
- [ ] **DESK-37 Virtual terminals for the seat**: Linux's VT calls
  (`VT_GETSTATE`, `VT_ACTIVATE`, `VT_WAITACTIVE`, `VT_SETMODE`,
  `KDSETMODE`, `KDGKBMODE`/`KDSKBMODE`) on `/dev/tty0` and
  `/dev/ttyN`, so `seatd` runs as it does by default and sessions can
  be switched with Ctrl+Alt+Fn. Today it runs with `SEATD_VTBOUND=0`.
  - *Done when*: `seatd` without that setting runs sway, and switching
    to another terminal and back gives sway its display and devices
    back.
- [ ] **DESK-38 An empty DRM lease**: `DRM_IOCTL_MODE_CREATE_LEASE`
  answers `EINVAL`, where Linux grants a lease with no objects in it;
  wlroots tries one and falls back to opening the card itself.
  - *Done when*: an empty lease is granted and closed as Linux's, with
    a ring-3 check.
- [ ] **DESK-35 Devices plugged in and out while MyOS runs**: xHCI's
  port changes are not handled, so a USB device there at boot is the
  only one there will be, and an input device never goes away: no
  `remove` event, its `/dev` node and `/sys` entries stay. A keyboard
  or mouse plugged in later is not seen by libinput or the compositor.
  Includes the `add` and `remove` device events for `inputN`, `eventN`
  and the USB device, a descriptor still open on a removed device
  answering `ENODEV` (as Linux's `EVIOCREVOKE` leaves it), and the
  input slot used again.
  - *Done when*: in QEMU, `device_add usb-kbd` and `device_del` from
    the monitor show `add` and `remove` in `udevadm monitor --kernel
    --udev`, the compositor takes keys from the new keyboard, and a
    program holding the removed device's node gets `ENODEV`.
- [ ] **DESK-36 `/dev/uinput`**: input devices made by programs, Linux's
  uinput (`UI_DEV_SETUP`, `UI_SET_EVBIT` and its kin,
  `UI_DEV_CREATE`, `UI_DEV_DESTROY`, events written to it), each an
  evdev device with its `add` and `remove` events. `ydotool`,
  `evemu`, `libevdev`'s uinput calls, input remappers and remote
  desktop servers use it, and tests could inject input without QEMU's
  monitor. User 0's, mode 0600 as the other input nodes.
  - *Needs* DESK-35. *Done when*: `evemu-device`, or a ring-3 test
    through the same calls, makes a keyboard that `udevadm info` shows
    with `ID_INPUT_KEYBOARD=1`, events written to it reach a reader of
    its `/dev/input/eventN`, and destroying it sends `remove`.
- [ ] **DESK-7 Xwayland** for X11 programs, under Debian's compositors.
  - *Done when*: `xterm` and one toolkit program
    (GTK3 on X11) show and take keys under the compositor, in a screen
    dump; what X11 asks that Wayland's programs did not (System V
    shared memory for `MIT-SHM`, which is there; abstract sockets) is
    built or is a task.
- [ ] **DESK-8 D-Bus**, unmodified: the system bus and a session's bus
  (`dbus-daemon` or `dbus-broker`, whichever Debian's packages bring).
  DESK-11 and DESK-13 are spoken over it. It knows who is at the
  other end of a Unix socket by `SO_PEERCRED` and `SCM_CREDENTIALS`.
  - *Needs* PROG-1. *Done when*: both buses start, `busctl` or
    `dbus-send` lists and calls a service on each, a service is
    started by a call to its name (activation), and a peer's user is
    told right.
- [ ] **DESK-10 A session's services started**: Debian's packages ship systemd
  user units (PipeWire, the portals) and nothing on MyOS reads them.
  Decide what starts them (init reading the units' few keys, a list in
  the session's profile, or D-Bus activation alone) and build it.
  - *Needs* nothing. *Done when*: after a login PipeWire and the
    portal are running without anyone having started them by hand,
    one that ends is started again, and all end with the session.
- [ ] **DESK-11 xdg-desktop-portal** with a backend: the D-Bus interface
  programs call for a file chooser, settings, screenshots and screen
  sharing. First with a backend Debian has for wlroots' compositors
  (`xdg-desktop-portal-wlr`, `-gtk`); the chooser behind it becomes the
  powerbox (DESK-21) once that is there.
  - *Needs* DESK-8, DESK-10. *Done when*: a GTK program's "open file"
    goes through the portal and opens the file chosen, and a program
    reads the dark or light setting through it.
- [ ] **DESK-13 The network set from the desktop**: what a panel and programs ask
  about the network over D-Bus (NetworkManager's interface, or a
  smaller service that answers it), over the stack's own netlink. Find
  out first which it is to be: whether Debian's NetworkManager runs on
  what route netlink has (NET-17 lists what it lacks), or `iwd` and
  `systemd-networkd`-free tools (`ifupdown`, `dhcpcd`) with a small
  answerer for the few calls programs make (is there a network, is it
  metered).
  - *Needs* DESK-8. *Done when*: a browser or `nmcli`-like program
    learns over D-Bus that the network is up or down as the cable is
    put in and pulled (QEMU's `set_link`), and an address can be set
    from the desktop.
- [ ] **DESK-24 The USB tablet, and HID devices by their report
  descriptors**: `hid.zig` reads only the boot protocol's fixed reports,
  so the tablet (`usb-tablet`) is no input device yet, and a device with
  more than a boot keyboard's or mouse's report is not read right. To
  do: the report descriptor parsed as Linux's `hid-core` does, its
  usages mapped as `hid-input` maps them (absolute axes with their
  ranges, `INPUT_PROP_DIRECT` for a tablet), and the boot protocol asked
  for (`SET_PROTOCOL`) where only it is read.
- [ ] **DESK-25 What a keyboard does besides its keys**: no keyboard here
  repeats a held key by itself (Linux's `input_start_autorepeat`, at
  `EVIOCSREP`'s delay and period: value 2 events); the key map cannot be
  read or changed (`EVIOCGKEYCODE` and `EVIOCSKEYCODE`, and their `_V2`,
  are `EINVAL`); `EV_LED` writes are kept but not sent to the keyboard
  (PS/2's 0xED, a USB keyboard's output report, virtio-input's status
  queue).
- [ ] **DESK-26 Input devices in their bus's place in `/sys`**: every
  device is under `/sys/devices/virtual/input`; Linux has each under the
  device it is on (the PCI function, `serio0`, the USB interface), with
  the driver core's `uevent` lines (`DEVPATH`, `SUBSYSTEM`) and links
  that udev's `path_id` and `input_id` read to name a device by where it
  is (`ID_PATH`, `/dev/input/by-path`).
- [ ] **DESK-27 Input devices that go away**: a device stays for as long as
  the kernel runs. A USB keyboard pulled out (or a virtio device
  removed) is to end as Linux ends one: its open files get `ENODEV`
  and `POLLHUP`, its node and its directory in `/sys` go, and its
  `uevent` is sent; its number is given again.
- [ ] **DESK-28 Multi-touch**: no device has multi-touch slots
  (`ABS_MT_SLOT` and the axes kept per slot, Linux's `input_mt`), so
  `EVIOCGMTSLOTS` is `EINVAL`. QEMU's `virtio-multitouch-pci` is one to
  test it with; touchpads and touchscreens need it.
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
  `tools/bench/run.sh --save` on an idle machine: the numbers before
  and after go into the PR, the figure as it now stands into
  [development](development.md#where-things-stand), and what got worse
  by more than 10 % is explained or is a task.
