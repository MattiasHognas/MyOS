# Roadmap

Open work only. What is built, and how, is in the
[architecture](architecture.md) and the documents it links; why it is as
it is, in [decisions](decisions.md). Version 0.1 (2026-12-01) finished the
milestones up to then; the roadmap as it stood, with every finished task
and its notes, is this file at the tag `v0.1.0`
(`git show v0.1.0:docs/todo.md`), which is where the old milestone numbers
(2.9, 11.4, 12.0, ...) in commits and code comments point. Version 0.2
(2026-12-09): the ISO is MyOS alone and installs it onto a disk, Debian
installs from its prompt, and Debian's packages install and run; what
of its tasks is left stands at the top of [Next](#next).

## Next

The order of the work that has one, first at the top. A line names a
step and, in parentheses, the tasks it is made of by their ids; the tasks
themselves are in their areas. Every planned task is named here: one
with no place in the order is not planned, and stands under *When
needed*.

- What is left before the stop: room on the kernel stack (MEM-14)
- **Version 0.3, and a stop: I decide before the first desktop is begun.**
- A first desktop, without a GPU, as user 0 (DESK-4, DESK-23, DESK-5, DESK-6, DESK-7, DESK-8)
- A file is an object, not its path (FS-52, FS-150, FS-135, FS-136, FS-122, FS-113)
- What a Debian userland makes dear: installs as fast as on ext4, and names and listings as fast (FS-57, FS-105)
- Profiles, made from what that session needs, and the rules they settle (VIEW-1, VIEW-8, VIEW-6)
- Rights taken back from a running process (VIEW-2)
- **Version 0.4: a desktop with a terminal in it, and programs confined by profiles.**
- The session and sound (DESK-9, DESK-10, DESK-11, DESK-12, DESK-13)
- The disks people have (HW-8)
- The desktop ISO (PROG-11)
- Wi-Fi (HW-3)
- The GPU (DESK-14, DESK-15, DESK-16, DESK-17, DESK-18, DESK-19)
- MyOS's own compositor (DESK-20, DESK-21, DESK-22)
- A and B partitions for the system image (FS-3)
- Hardening (HARD-6, HARD-1, HARD-2, HARD-3)
- Writing a large file as fast as ext4 (FS-1)
- Per-core connection tables (NET-1)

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
  Another task is named by its id, never by where it stands ("below").
  A planned task ends with what it *Needs* (ids) where it needs
  something, and with *Done when*: what can be seen or tested once it
  is finished.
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

Next free id: IO-23

*When needed*

- [ ] **IO-21 A file's `write` takes the cache's lock once, not three
  times**: a `write` into a file's pages takes `cached_pages` to find
  and pin them (`pagecache_core.Cache.copyInDirty`), to make them
  written (`markWritten`) and to unpin them (`unpinAll`). Making 2000
  files a copy with 4 copies, these were a fifth of the waits at the
  lock (2026-12-13, [development](development.md)); all the waits at it
  came to 20 ms in the whole benchmark, so it is not yet dear. Marking
  them written and unpinning them in one turn, as Linux's `folio_batch`
  puts a run of pages on their lists at once, is the first step.
- [ ] **IO-22 Files let go are written back in batches, not one sync
  through a syncer each**: each file object a myfs volume lets go
  (`filemap.nodeRelease`, from the releaser) is synced through a
  syncer (`pagecache.syncAway`), which wakes the syncer and then the
  asker: making 2000 files a copy with 4 copies, two fifths of the
  waits at the scheduler's lock were these sleeps and wake-ups
  (2026-12-13, [development](development.md)). Linux writes back the
  dirty inodes on its flusher's lists, many at a time, and lets an
  inode go once it is clean.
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
  time, though the segments are mapped from the page cache since IO-9;
  the headers and the interpreter's name are what is needed (Linux reads
  the first page and the program headers). The heap keeps what eight
  `execve`s at once grew it by (`tests/user/filemap.zig`, exec).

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
- [ ] **IO-10 Faults in a mapped file read ahead by file**, as `read` is: today
  a fault fills one page, and only the device's own look for sequences
  reads ahead (`pagecache_core.lookAhead`).
- [ ] **IO-11 A finer way to find a page's mappings** for write-back and
  reclaim than visiting every region of every mapper under one mutex
  (`filemap.zig`'s `mappers_lock`): a reverse map or an interval tree per
  object, once a benchmark of many mappers or large mappings shows it.
  - Since IO-9 (2026-12-09) every process that maps a library or runs a
    program from myfs is a mapper of its object, so taking one clean
    page of `libc.so.6` back visits every process running a Debian
    program; and a process stays a mapper until it ends.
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

Next free id: FS-159

*Planned*

- [ ] **FS-52 A file is an object, not its path**: inside the kernel a
  file or directory was known by its path. The calls that change a name
  act on the walk's answer now, and an open directory and a working
  directory are objects that follow a `rename` and know a removal
  (`dirs.zig`), which a walk from them starts at where the filesystem's
  handle of a directory lasts (the system's root, an overlay, too); but
  a filesystem is still asked by a path in the calls that only read,
  and the path of a held directory is a text the VFS rewrites, which
  those calls go by. To do: the walk hands out what it came to as an
  object (the mount and the
  filesystem's handle, as the cache of names keeps them); every call
  acts on that; a walk from an open directory or the working directory
  starts at its object; the overlay's record of an open file (`Follow`)
  goes by the object. Views stay on names, looked at on the walk.
  - Decided 2026-12-08: planned, and before `apt` (chosen
    over `apt` first): `dpkg`, `tar` and `rm -r` work through directory
    descriptors, and permissions are of objects, so a check on
    one walk and a change on another is a race. Reasons and what others
    met: [decisions](decisions.md#after-010).
  - It takes in what stood here as FS-30 (the other calls on the walk's
    answer). FS-47 (the overlay's record) is looked at again when it
    is done.
  - In steps, each a pull request of its own that leaves every test
    passing (2026-12-08), the names' benchmarks run after each. Done:
    the calls that change a name act on the walk's answer, and a
    filesystem is given the directory and the last name for them, by
    handles never used again (`vfs.Name`, `Fs.root`: myfs, the
    filesystem in memory, the overlay's top), which closed the two
    races of a change against a rename above it and against another
    change of its name ([decisions](decisions.md)); and an open
    directory and a working directory are objects of the VFS's
    (`vfs.Dir`), told of every `rename` and `rmdir`, whose present path
    the calls through them go by; and a walk from one starts at the
    object (its mount and the filesystem's handle of it: myfs, the
    filesystems in memory, EROFS, and the overlay, whose directory has
    one handle before its copy-up and after: the topmost read-only
    layer's, or the top's own), a move of a directory is waited for
    by whoever reads a held directory's path, an object is made only of
    the directory its walk found, a removed directory answers
    `stat(".")`, `fstat` and `openat(fd, ".")` as Linux's, and `umount`
    of a filesystem with a held directory is `EBUSY`
    ([architecture](architecture.md#subsystems),
    [decisions](decisions.md)); and since then, what `stat` says of a
    directory, a link and a FIFO by the handle the walk found (#149), a
    directory made with its mode and owner in the one change (#150),
    and a FIFO, a socket's name and a device node made with theirs in
    the one change (#151), a name looked up by its directory's handle
    (#152), and `statfs`, the error of a missing path and `readlink` by
    the walk's answer (#153), and the calls after the walk acting on the
    file it found and on a directory that is no more, the last try of a
    change made with no move of a directory beside it (FS-109,
    [decisions](decisions.md); `walk_test.zig` races `rename` against
    `unlinkat`, `openat` and `truncate` through a held directory). A
    directory held is a node of a tree of the held directories, one for
    every mount it is seen through, told of a `rename` and an `rmdir` by
    the object; `..` from it is its parent, and `getcwd` and `/proc` make
    its path from the tree (`dirs.zig`, [decisions](decisions.md)). The
    filesystems the kernel makes up (`/proc`, `/sys`, `/dev/pts`, and
    `/dev`) have handles that last and say what a directory is (a
    process's by its ID), a name is found in a directory by its handle,
    and a held one of theirs is a node of the tree too; a process's
    directory held past its end finds nothing (`ENOENT`, a listing of it
    too). No filesystem is given a path to change: FAT32 numbers its
    directories, the overlay keeps the path of a directory a read-only
    layer has a part of by its handle and asks its top by the handle of
    one of the top alone, and the VFS no longer looks at a name's
    directory by the path again ([decisions](decisions.md)). A `stat`
    and an `open` for reading of names given from a held directory are
    answered from its object and the cache of names, with no path made,
    where no view and no mount below it asks for one, and the overlay's
    record of an open file goes by the directory it was found in and its
    name ([decisions](decisions.md), [architecture](architecture.md#subsystems)).
    The rest is split into tasks, each a pull request of its own that
    leaves every test passing: FS-122, FS-135, FS-136, FS-150 and
    FS-113.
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
  walk by the object**: measured against 9729d97's tree (2026-12-14,
  [development](development.md)), `native_lookup` is 2% slower with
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
  (`vfs.Name`). The overlay's record of an open file goes by the
  directory and the name since 2026-12-14. Where: `inotify.zig`,
  `syscall.zig` (the `notify` calls, `installMade`). *Done when*:
  inotify's watches go by the object, a change through a second hard
  link and through a renamed directory is told (`/test/inotify`), and
  no open file keeps a path.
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
  - *Done when*: `native_seq_write` is within twice Linux's with one
    copy and with four, measured before and after.
- [ ] **FS-105 A change in the install of Debian within twice the
  benchmark's loop**: `rename`, `link` and `unlink` in the install were
  2.4, 3-4 and 3.3 times `overlay_create`'s and `overlay_unlink`'s loops
  (2026-12-10), and the aim is twice. What a layer was asked by a path
  for is done ([development](development.md), 2026-12-14): a change asks
  the top by a handle in a directory of the top alone and in one the
  image has too (`overlay.spotOf`, `Spot.top`), and the walk before it
  asks the overlay by the directory (`overlay.whatAt`). `link` is 1.7 to
  1.8 times a create's loop now (28.5 k to 30.0 k cycles against
  16.6 k), `unlink` 1.8 to 2.1 times an unlink's (16.8 k to 19.1 k
  against 9.2 k), `rename` 2.0 to 2.2 times (33.7 k to 37.0 k): the
  loops came down too (22.9 k and 11.0 k before), more than the calls
  in the install, so by this measure `rename` is at the line and not
  under it.
  - Left, none of it the overlay asking a layer by a path: of a `rename`
    in the install, its two walks (26.6 k cycles of 49.4 k before the
    walk asked by the directory; FS-57), myfs's own change in a
    directory of thousands of names (12.8 k; FS-2's), and the overlay's
    own part of a change in a directory of the top alone (4 k; FS-148).
    To be measured again after each of those.
  - Found 2026-12-10 (FS-104). *Needs* FS-57. *Done when*:
    `rename`, `link` and `unlink` in the install take at most twice what
    `overlay_create`'s and `overlay_unlink`'s loops do, measured before
    and after.
- [ ] **FS-3 A and B partitions for the system image**: boot from the one
  marked active; an update writes the other with `tools/mkerofs`'s image
  (checked: the superblock checksum and a digest of the whole image) and
  switches only when it is whole; the previous one kept to go back to.
  How the active one is marked, when a boot counts as good and who may
  update are decided here; and, since Debian's packages come through
  `apt` (PROG-1), whether a new image comes the same way (a package of
  MyOS's own whose install writes the other partition) or by an updater
  of its own.
  - The partitions are there: `myos-install` makes `root-a` (written)
    and `root-b` (empty, its first MiB zeroed), and the installed
    command line names `root-a` by label. *Done
    when*: a QEMU case updates a running system, restarts into the new
    image, and after an update cut short or an image that does not boot
    comes up in the old one.
- [ ] **FS-57 What `stat` says, kept with the name**: the cache of names
  keeps what kind a name is, and a directory's permission bits and
  owner for the walk (2026-12-14, below); size, times, a file's owner
  and mode, and the link count are asked of the filesystem at every
  `stat` (`Fs.file_meta`), which on EROFS takes the volume's mutex
  (FS-15) and through the overlay asks a layer. Kept beside the entry
  of the cache, filled by the first `stat` and taken away by whatever
  changes them (a write, `chmod`, `chown`, `utimensat`, `truncate`, a
  link made or removed: all go through the VFS), so a `stat` again asks
  no filesystem.
  - It changes the decision of 2026-12-01 that what `stat` says beyond
    the kind is the filesystems' own
    ([decisions](decisions.md#storage), "The VFS keeps names, not
    inodes"): written there when this is done. myfs's own cache of
    inodes (read as a seqlock) goes or stays by what is measured.
  - Found 2026-12-08 (FS-55; FS-103 was done without it, 2026-12-10).
    *Needs* FS-52. *Done when*: a
    second `stat` of a file calls no filesystem (counted in a host
    test), every call that changes an attribute is seen by the next
    `stat` (a test for each), and `native_stat` and `erofs_lookup` are
    measured before and after with 1, 2 and 4 copies.
  - Done of it (2026-12-14): the directories' half, which the walk
    needs since permissions are enforced
    ([decisions](decisions.md#storage), "A directory's permission bits
    and owner are kept with its name";
    [development](development.md#permissions)). What is left differs
    from it in two ways. A file's attributes change with every write
    (size, times), so one count for the machine, which is what makes a
    directory's kept bits wrong, would make every kept `stat` wrong all
    the time: a file's need a count of their own, or to be taken away
    by the change, through every mount the file is seen by. And an
    entry is 64 bytes with no room left: what `stat` says is some 80
    bytes more, beside the entry, for the files that were asked.

*When needed*

- [ ] **FS-157 The directory a `..` leads to, when its entry has left
  the cache of names**: a checked walk that starts at the directory a
  `..` from a held one leads to reads that directory's bits from its
  entry in the cache of names, and keeps there what it asked
  (`vfs.aboveWords`, `keepAttrs`; FS-151, 2026-12-14). The entry is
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
  (`vfs.Walked.dir_attrs`, FS-130, 2026-12-14); the walk of user 0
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
  `native_lookup` by 2% before, with none of it run
  ([development](development.md#permissions)). Seen 2026-12-14. *When*:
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
  Seen while its own directory's bits and owner were made changeable
  (2026-12-14). *When*: a program is seen to go by a directory's
  `st_ctime` (a backup tool, `make`). *Done when*: `stat` says a new
  change time after a `chmod` and a `chown` of each kind, the mount's
  own directory too, in `/test/tmp`.
- [ ] **FS-146 A listing through the overlay finds its directory by
  its handle**: `getdents64` gives the overlay the directory's path for
  every batch (`Fs.list`, `overlay.list`: `findDir`), and the overlay
  asks its top by that path, walked from the top's root, which nothing
  keeps warm now that walks go by the directory's handle: 9.4 k cycles
  of the 20 k a `getdents64` takes in the install of Debian (659
  calls, 2026-12-14, [development](development.md)). The open directory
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
  the others. Found 2026-12-14. *When*: a measurement shows walks
  slowed by changes on another filesystem. *Done when*: a `chmod` of a
  directory on one volume leaves what is kept of another's (counted in
  a host test), every mount of the changed volume still sees it (the
  tests of FS-57's directories' half hold), and `native_lookup` as user
  1000 beside a loop of `chmod` on another volume is measured before
  and after.
- [ ] **FS-106 myfs: readers of the tree without a lock, then changes in
  parallel**: with 1/2/4 copies, `native_create` is 1.20/3.11/5.70 times
  Linux's (3.5/9.8/20.6 µs against 2.9/3.2/3.6) and `native_unlink`
  0.78/1.71/3.58 (2.0/4.7/12.2 µs against 2.5/2.8/3.4), on 2026-12-10
  after FS-2. FS-2 brought them down from 1.23/4.14/9.70 and
  0.67/1.49/3.98: a commit lets changes in while it waits for the
  device, a file is made with its mode in one change, and the kernel's
  mutex and reader-writer lock spin as Linux's do. What is left is that
  every change takes the whole tree and its readers take turns with it:
  with 4 copies the tree's readers slept 91 000 times a run waiting for
  its writers, and changes waited 27 000 times for readers to leave; the
  profile is a fifth idle and a fifth spinning. The plan, in
  [filesystem](filesystem.md#locking-in-the-kernel) ("What changes
  taking turns costs"): first readers of the tree under a grace period
  with no lock, as Linux's RCU-walk (nodes never written in place once
  a reader can reach them, a new root published by a change, the nodes
  it replaced freed after a grace period, a reader that needs the disk
  walking again with `tree` shared); then room and counts without the
  transaction's lock, the path and buffers per change, a lock per node
  of the tree as btrfs's, a lock per directory, and `change` shared.
  Each step measured.
  Tried on 2026-12-13 and set aside: the first step, built whole
  (a change copies each node it changes, readers walk the published
  root in a read section), is right and tested and slower. With 1/2/4
  copies `native_create` went from 3.8/9.3/20.4 to 4.6/12.9/25.9 µs
  and `native_unlink` from 1.8/4.3/12.2 to 2.3/6.1/15.5: a file made
  and written copies 8 nodes (26 KB), an unlink 5 (14 KB), and changes
  still take turns. `native_lookup` and `native_stat` did not move:
  the caches of names and of inodes answer before the tree is reached.
  A variant that lets readers in with no lock only between changes
  (a change shuts them out, waits a grace period and changes in
  place) measured 3.9/10.4/22.7 and 1.8/4.4/11.7, no gain either. So
  the readers alone are not worth their copies: this is taken up again
  with the steps that let changes run in parallel, measured together.
  - *Done when*: `native_create` and `native_unlink` are within twice
    Linux's with 1, 2 and 4 copies, and the install of Debian measured
    in `docs/development.md` (FS-102) is too.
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
  room. Found 2026-12-13, when its size was decided
  ([decisions](decisions.md#storage)). *Done when*: with memory low the
  cache's memory goes down to the floor and every inode still reads
  right (a test), and `native_lookup` and `native_stat` are measured
  before and after.
- [ ] **FS-124 myfs's tree nodes kept, counted over all volumes**: each
  mounted volume keeps up to a 512th of the machine's pages of its
  tree's nodes in memory (`myfsfs.zig`, `Tree.keepNodes`: 512 nodes
  with 1 GiB, at most 4096, a node read and taken apart two or three
  pages), so every volume mounted adds as much again, as the cache of
  inodes did before it was made one for all volumes (2026-12-13,
  [decisions](decisions.md#storage)). Linux keeps a filesystem's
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
  what is left between those once myfs's own (FS-2) is done, with what a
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
  (2026-12-10, [development](development.md#storage-against-linux),
  "Many small files made at once"), `native_unlink` went from 0.67 to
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
  says `anon_inode:[file]` where Linux says its path; and only the
  caller's own `fd` is there (Linux shows another process's of the same
  user). Wanted when a program reads another's (`lsof`) or its own
  files' names back. *Done when*: `ls -l /proc/self/fd` shows the path of
  a file opened for reading, without a copy of the path for each `open`
  (`native_lookup` measured before and after).
- [ ] **FS-83 Process and thread IDs as Linux gives them**: MyOS's count
  up and are never used again (`thread.next_id`); `/proc` shows only IDs
  below 2^22 (Linux's `PID_MAX_LIMIT`, `procfs_core.MAX_ID`), so after
  four million threads a process has no directory there. Linux reuses
  IDs below `pid_max` (`/proc/sys/kernel/pid_max`). *Done when*: IDs
  wrap below `pid_max`, never giving one that is in use, and a host test
  shows it.
- [ ] **FS-96 The counts of holds, no larger for a larger table**: each
  of the 256 counts' lines (`vfs.Pins`, one for each CPU the kernel may
  have) has a 4-byte count for every slot, so 24 slots made a line two
  (32 KiB together, 16 KiB with 12 slots). Half as wide counts would fit
  one line again, if a count can be shown never to pass 65535 holds of
  one mount taken on one CPU at once (a hold lasts a call, and a call
  may sleep in a filesystem); or lines only for the CPUs there are.
  *Done when*: the counts take 16 KiB or less with 24 slots, and the
  model (`tests/models/mount_pin.zig`) holds.
- [ ] **FS-114 A name in a directory of the filesystem in memory found
  without a look at every entry**: `ramfs.foundIn` (`tmpfs`'s
  `Fs.what_in`) finds the directory by its handle, then the name by
  comparing the path of every entry of the filesystem with the
  directory's and the name, so a lookup in `/tmp` costs as many
  comparisons as `/tmp` has entries. An index of the names by their
  directory's handle (a hash of the two, as the cache of names keeps).
  - Found 2026-12-13 (the walk by the handle, #152). *Done when*: a
    lookup in a directory of the filesystem in memory costs the same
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
  - Found 2026-12-13. *Done when*: a benchmark of several processes,
    one removing a tree of 10 000 names on one volume while the others
    look relative paths up on another, is measured, and if the lookups
    wait on the removal, they do not after the change.
- [ ] **FS-116 A symbolic link made with its owner**: a link is made
  root's whatever the caller's IDs (`Fs.symlink` takes no owner;
  myfs's `symlink` is given 0 and 0), where Linux gives it the caller's
  filesystem user and group. Wanted when a program made by a user
  other than 0 looks at the owner of its links (`lchown` aside).
  - Found 2026-12-13 (a directory over a whiteout made with its
    owner). *Done when*: `symlink` gives the link the caller's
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
  - Found 2026-12-09 (FS-54's ring-3 case, which could not seek).
    *Done when*: a ring-3 case lists a directory of each filesystem,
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
  go by this one; `/proc/<pid>/root` is the text `/`; another process's
  links are not shown (with FS-81). Wanted when a program fails for
  one of them. *Done when*: `fexecve` of a file opened and removed runs
  it, and `chmod` and `truncate` through `/proc/self/fd/<n>` of a file
  removed since change it.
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
  node on myfs is one through the VFS (FS-53), but a whiteout is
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
  loader pays it. Measured with the overlay (*The overlay measured*,
  under *Planned*); made cheaper if it shows (a record made only for a
  descriptor, or kept with the cache of names).
  - *Done when*: the cost of an open of the image's file over the overlay
    and without it is in [development](development.md), and the record's
    part of it is a task or is gone.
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
  - 2026-12-10 (FS-55): a lookup one copy does got 15% faster (a name
    asked of its directory by handle, the directory's inode kept), and
    with 4 copies 4–5% slower (2104–2169 → 2214–2277 ns): the four take
    turns at the mutex more often
    ([development](development.md#storage-against-linux)).
- [ ] **FS-36 EROFS: fragments** (`-Efragments`, `-Eall-fragments`): the
  tails of compressed files, or whole files, kept in one packed inode
  the superblock names. Refused today (`error.Unsupported`, `EIO` to a
  read; the reason in the file's top comment); `mkfs.erofs` does not
  make them unless asked. Needs a decoded extent of the packed inode
  kept for the files that share it (taken out of FS-4, 2026-12-07).
  - *Done when*: every file of a `mkfs.erofs -zlz4hc -Efragments` and
    `-Eall-fragments` image of the test tree reads back as its source.
- [ ] **FS-37 EROFS: the other compression algorithms** (LZMA, DEFLATE,
  zstd: `-zlzma`, `-zdeflate`, `-zzstd`), each a decoder of our own in
  Zig with the bounds of the LZ4 one; refused today
  (`error.Unsupported`). When an image we must read uses one (taken out
  of FS-4, 2026-12-07).
- [ ] **FS-38 EROFS: lclusters of more than one block** (`h_clusterbits`
  not 0, made by no `mkfs.erofs` today) **and the 48-bit layout's extent
  records** (`Z_EROFS_ADVISE_EXTENTS`); both refused today
  (`error.Unsupported`) (taken out of FS-4, 2026-12-07).
- [ ] **FS-39 EROFS: a pcluster decoded into all of its pages at once**,
  as Linux does, instead of each page from the extent's start or from
  where the last read of the volume stopped (`erofs.Decoding`): a read
  that goes backwards, or two files read in turn, decodes again what it
  had (taken out of FS-4, 2026-12-07). Measured first (development.md):
  the read of a compressed file against Linux's.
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
  was moved or remounted in one table, is detached since 2026-12-14:
  `vfs.unbind`; any other is `EINVAL`).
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
  mount table taking over what `viewmoves.zig` does (VIEW-28), when a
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
  object without waiting, and a sync of a range, in the page cache;
  with FS-102, when an install's time is looked into.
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
  finds what is under the mount point (as before this, for a shorter
  moment: now the look at every CPU's count is in it). Linux's `umount`
  of a busy mount hides nothing. A state of its own for "being
  unmounted", which walks see as mounted and wait out or take as busy,
  when a program is seen to meet it.

## Networking

Next free id: NET-27

*Planned*

- [ ] **NET-1 Per-core connection tables**: a connection's work on the CPU its
  program runs on, from the card's interrupt to the woken thread
  ([beyond Linux](design-beyond-linux.md), decision 2). Needs a virtio-net
  queue pair per CPU (`VIRTIO_NET_F_MQ`, the device's hash steering, an
  MSI-X vector and a receive thread per queue); then the listener of a
  `SO_REUSEPORT` group chosen by the CPU a connection comes in on (Linux's
  `SO_INCOMING_CPU`), and the table split by CPU. Over loopback a
  connection's segments are already taken in on the CPU that sent them.
  - *Done when*: a connection's segments from the card are taken in on
    the CPU its program runs on (counted in a QEMU case with several
    queues), and the HTTP benchmarks with 4 and 8 CPUs are measured
    before and after.

*When needed*

- [ ] **NET-24 The other end of a Unix-domain socket as a pidfd**:
  `SO_PEERPIDFD`, `SO_PASSPIDFD` and `SCM_PIDFD`, which newer systemd,
  D-Bus brokers and polkit ask before falling back to the process's
  number (`SO_PEERCRED`, NET-19). The pidfds are there (`pidfd.zig`:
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
  its packages' (the state over the whole tree, decided 2026-12-07): the kernel's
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
- [ ] **NET-18 Netlink between programs** (a message to another socket's port, to
  a group) and other netlink families (`NETLINK_KOBJECT_UEVENT`,
  `NETLINK_AUDIT`, ...): `ECONNREFUSED`, `EPERM` and `EPROTONOSUPPORT` now.
- [ ] **NET-26 Raw and packet sockets**: `socket(AF_INET, SOCK_RAW)` and
  `AF_PACKET` are `EPERM` without `CAP_NET_RAW`, as on Linux, and with
  it there are none (`EPROTONOSUPPORT`, `EAFNOSUPPORT`). `ping` needs
  neither (an ICMP datagram socket, anyone's); a DHCP client of
  Debian's (`dhclient`, `udhcpc`), `tcpdump` and `traceroute -I` need
  them. When one of those is run: a raw IPv4 socket that gets the
  packets of its protocol and sends with or without `IP_HDRINCL`, and a
  packet socket on an interface, both for a thread with `CAP_NET_RAW`.

## Memory and scheduling

Next free id: MEM-15

*Planned*

- [ ] **MEM-14 Room on the kernel stack**: the suite's deepest path
  takes 11320 bytes of the 16 KiB stack on my machine, 11896 had the
  deepest allocation grown the heap, and CI's emulator measures some
  500 more, against the 12288 the tests allow: an ordinary change can
  fail the check (it did once, 2026-12-14, and three of that day's
  changes had to cut frames of their own first). The stack stays 16 KiB
  and the limit 12288. To do: the deepest chains found with the probe
  (`zig build test-kernel -Dstack-probe=true`, then the suite:
  `MYOS_STACK_PROBE deepest ...` for each system call) in the suite and
  in the boot into Debian, and cut where they are deepest: a FAT32
  `open` that makes a file, `open` on myfs that makes one where the
  tree splits, a directory of `/sys` opened, `getdents64` through the
  overlay, `execve`'s walk. Frames moved off the path (a callee not
  inlined, a buffer on the heap or kept for each CPU), never a check
  dropped. *Done when*: the suite's two peaks are under 10900 and 11300
  bytes on my machine and the boot into Debian's under 11000, the
  deepest five chains before and after are in
  [development](development.md), and the names' benchmarks are
  measured before and after.

*When needed*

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
- [ ] **MEM-13 Kernel timers finer than the tick**: a kernel timer is
  due at a tick (10 ms, `timer.zig`), so a timerfd, `setitimer` and a
  wait with a timeout expire up to a tick late; a sleep of under 2 ms
  gives the CPU away until its time instead. Linux's high-resolution
  timers are due at their nanosecond, the CPU's one-shot timer set for
  them. When a compositor's frame timer (16.7 ms at 60 Hz) or an input
  library's key repeat is seen to stutter for it: deadlines in
  nanoseconds in the timer queue, the one-shot timer set for the first.
  - *Done when*: a timerfd of 1 ms read 1000 times in a row takes
    about 1 s, not 10 s, and no tick is added while nothing is due.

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

## Views, rights and profiles

Next free id: VIEW-59

Two layers, kept apart (decided 2026-12-08,
[decisions](decisions.md#after-010)). What Linux's programs can see of
who may do what (users and groups, a file's owner and mode, set-user-ID
programs, capabilities, mount namespaces, seccomp, Landlock) is ABI, and
is built as Linux has it, on objects, and tested against Linux's own
suites. Views, rights on descriptors and the network grant are MyOS's
own, around that: they can only refuse more, and nothing of Linux's is
built by means of them, so a refusal is either Linux's (the same on
Linux) or the view's (said in one place).

*Planned* ([beyond Linux](design-beyond-linux.md), decision 1)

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
  - Decided 2026-12-07: a program with no profile of its own runs with
    its session's view (the person's home, the system's tree read-only,
    the session's sockets), which everything started in the session
    inherits. So a program installed with `apt` works as on Debian and
    cannot change the system, and a narrower profile is added where one
    is written. This must not hang on who starts the program: under an
    unmodified compositor it is the compositor or a shell, not a
    launcher of MyOS's.
  - To decide here, into [beyond Linux](design-beyond-linux.md): how a
    profile is written and where it is kept (a file a package may
    bring, a directory of them); how it finds its program when anyone
    may start it (by the program's path at `execve`, the kernel or a
    small loader applying it, or a command put in front); who makes the
    session's view, and when (DESK-9's login step).
  - Decided 2026-12-08: after the first desktop has run as user 0
    (DESK-6), not before graphics as decided 2026-11-27: what is to be
    decided here is asked of a session that runs (what a compositor,
    its programs, D-Bus and a portal open and whom they start), not
    worked out ahead of one. The first desktop runs with no profile
    meanwhile, in QEMU.
  - *Needs* DESK-6. *Done when*: a program started
    from a shell with no profile cannot write under `/usr` or read
    another person's home; the same program with a profile that takes
    the network away cannot connect, started by anyone; the ready
    profiles run the .NET, Go and command cases as they run today.
- [ ] **VIEW-2 Rights taken back from a running process**: a right on a
  descriptor that the one who gave it can revoke, so a compositor's
  display and input devices can be taken away at a seat switch (Linux:
  DRM master dropped, `EVIOCREVOKE`), and a grant withdrawn generally.
  How is to be worked out here (a right checked through a handle the
  giver can empty, so every copy of the descriptor loses it at once,
  across `dup`, `fork` and a descriptor passed over a socket; what a
  call under way and a mapping already made do then).
  - *Needs* VIEW-1. *Done when*: a descriptor given with a right and
    then revoked fails with a clean error in the process it was given
    to, in its children and where it was passed on, and a mapping made
    through it is gone or refused as decided; `EVIOCREVOKE` and the
    drop of DRM master (`drm/drm.zig`) are built on it.
- [ ] **VIEW-6 Who may change the machine's network**: now Linux's effective user
  0 on both the socket's opener and the sender, and the network grant's
  `CONFIGURE` rule for a process that has a grant. Options: keep both
  (Linux's rule for programs that check for root, the grant to confine);
  the grant alone (the identity is the profile; a process with no grant
  could then change everything); or a right of a profile apart from the
  grant. And whether a confined process sees every interface and address
  in the dumps, or only those its grant reaches. Decided 2026-11-30: the
  rule stays until the profiles, which settle it.
  - *Needs* VIEW-1. *Done when*: the rule chosen is written in
    [decisions](decisions.md) and the network cases test it both ways.
- [ ] **VIEW-8 Who may install**: `apt` and `dpkg` change the whole
  system and the person at the desktop is not user 0.
  - Decided 2026-12-07: the system's tree is kept from a person's
    programs twice over: their session's view has it read-only
    (VIEW-1), and permissions are enforced.
  - Changed 2026-12-08: the way in is Debian's own. Set-user-ID
    programs run as Linux runs them (VIEW-16), so `sudo`, `su` and
    polkit's `pkexec` work as shipped, and the stand-in for `sudo`
    with a right of a profile is not built. What is left for this task
    is the view's side: what a session's view lets a program that
    became user 0 through `sudo` change (the system's tree, for that
    command and what it starts, and nothing of another person's), and
    how the person is asked where the view, not the password, is what
    stands in the way.
  - *Needs* VIEW-1, PROG-1. *Done when*: a person who
    is not user 0 cannot run `apt install` as they are, can with
    Debian's `sudo`, and a program they run cannot do so without them.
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

- [ ] **VIEW-34 Another process's `fd`, `cwd`, `root`, `exe`, `environ`
  and `mem` in `/proc`**: Linux shows them to whoever may trace the
  process (ptrace(2)'s access mode check, `cred.mayTraceRead`, which
  `maps` already uses); MyOS lists `fd`, `cwd`, `root` and `exe` only in
  the caller's own directory, and has no `environ` or `mem` at all.
  `ps e`, `lsof` and `pgrep -a` read them.
  - *Done when*: user 1000 lists and reads another of its own dumpable
    processes' `fd`, `cwd`, `exe` and `environ`, and is refused user
    0's (`EACCES`), from ring 3.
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
  (which a thread can have for itself here since 2026-12-14,
  `process.ThreadFs`). The table, its close-on-exec flags and its lock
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
  with `MS_NOEXEC` is `EPERM` (since 2026-12-14), but `mprotect` of a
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
  - Taken out of VIEW-17 (2026-12-10), which built the sets, `capget`,
    `capset`, `prctl`'s and the transitions of `execve` and `set*id`.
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
  `TRAP`, `LOG`; `USER_NOTIF` and `TRACE` when something asks).
  - Changed 2026-12-08: it was "onto rights", perhaps read once into
    the set of calls a filter lets through. Filters of real programs
    (Chromium's, Firefox's, `systemd`'s) look at arguments, which a set
    of calls cannot say; and it waited to be planned until a package
    needs it (`bwrap`, which the portals and GTK's image loaders run,
    or a browser: about DESK-11 or DESK-15).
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
  decided here (taken out of VIEW-3, 2026-12-08).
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
  ([beyond Linux](design-beyond-linux.md), section 2): what a process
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

Next free id: HARD-7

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
  [decisions](decisions.md)).
  - Decided 2026-12-07: planned. An ISO given out to people would not
    start on Intel's machines from before about 2018; on a CPU not
    affected nothing changes and nothing is paid.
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

Next free id: PROG-50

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
  - *Needs* DESK-6, DESK-9. *Done when*: the ISO
    boots in QEMU to the compositor with a terminal in it with no disk
    at all, a program is installed with `apt` in that session, and
    installed to a disk it comes up the same after a restart; its size
    and the memory a live session takes are written down.

*When needed*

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
  Debian's own `dpkg` and `apt` run as they are on the seed's tree, as
  user 0, installing onto the state volume through the state laid over
  the whole tree (2026-12-08). What they asked of the kernel and got:
  `select`, `pselect6` and `ppoll` (apt's methods), `sync_file_range`
  (dpkg, on what it unpacks), the extended-attribute calls (answered:
  none), `fchmodat2`, a script told the name it was run by and not
  where its link led (`addgroup`, a link to `adduser`), a process
  group whose leader has ended and is not yet waited for (dash, for a
  pipeline), and `/etc/resolv.conf` giving way to a real file
  ([syscalls](syscalls.md)). The QEMU scenario `apt`
  ([testing](testing.md)) shows it against Debian's own archive, so it
  is run by hand and not by CI: `dpkg --configure -a`, `apt-get
  update`, an install of packages with scripts (`ca-certificates`,
  `adduser`), each run (`curl` over TLS with those certificates), a
  package with a service and one with many files (`openssh-server`,
  which brings `systemd` and `dbus`, and `git`: systemd's tools make
  their users through the links of `/proc/self/fd`), `libc6` installed
  again under the running programs, a removal, `dpkg --audit`, and all
  of it there after a restart. Used by hand as a person would on the
  Debian `userland install debian` leaves (2026-12-09: 99 packages,
  among them `git`, `gcc`, `python3`, `tmux`, `sudo`, `rsync`, `man-db`,
  with `apt`'s update, install, remove, purge, autoremove, upgrade and
  download and `dpkg`'s queries), it asked for and got: a program loaded
  under a memory limit raised to unlimited, arguments of Linux's sizes,
  times on the directories of `/tmp`, `/proc/uptime`, `loadavg` and
  `version`, `clock_getres`, the console's name to `fstat`, another
  owner for a pseudo-terminal's node, `__WALL` and the machine's name
  in `/etc/hosts` ([syscalls](syscalls.md)). In CI the scenario
  `userland` has `apt` itself fetch from the host: an archive of three
  tiny packages with its `Release` and `Packages`, from which `apt-get`
  updates, installs by name with a dependency and a script, upgrades,
  removes and purges; and from a part of Debian's own archive at the
  seed's snapshot that the host serves (the archive,
  [development](development.md#the-archive-debians-own-packages-for-cis-apt)):
  `apt-get update` with Debian's signature checked (and refused where
  the signed file was changed), the packages of
  `tools/archive/names.txt` installed by name with what they need, each
  run; since 2026-12-13 among them a package with a service
  (`openssh-server`, with `systemd` and `dbus`: `sshd` started and
  answering) and one with many files (`git`: a repository committed
  to, cloned and pulled), `libc6` and `libc-bin` upgraded under the
  running programs from trixie at a later snapshot (the first after
  the point release 13.8) and installed again, and a boot after it
  where all of it is there and `git` is removed with `apt` ([testing](testing.md)). Left:
  - The tests' own C library (`scripts/fetch-sysroot.sh`, its list in
    `tests/fixtures/sysroot/`; what is left of `tools/add-glibc`,
    retired 2026-12-09) goes when the cases that use it (the kernel
    suite's glibc, .NET and Rust programs, `script`, tmux) run on the
    seed's C library. The kernel suite runs its programs from the
    initrd, with no userland, and the seed is fetched only for the
    scenarios that boot it: decide whether the suite's cases
    of a C library move to a scenario with the seed, or keep their own.
  - Decided 2026-12-07: as early as it can be, so that fetching,
    installing and running real packages is what tests the system, and
    as user 0 at first (who may install is VIEW-8).
  - Decided 2026-12-07: Debian is the one source of packages, for the
    desktop too (weighed against Arch with the AUR, which needs a
    toolchain, `fakeroot` and `sudo` on MyOS and follows no release, and
    against a tree for each of several sources). The base is the tree
    on the state volume, so another can take its place later.
  - *Done when*: the tests' own C library is decided on (the scenario
    `userland` runs all of the above in CI against the pinned archive
    since 2026-12-13; the C library was left as it is then, to be
    looked at again after 0.3).
- [ ] **PROG-30 What systemd's tools ask for and go without**: seen
  when `systemd`'s and `dbus`'s packages were configured (PROG-1,
  2026-12-08), none of it fatal. `/proc/sys/kernel/random/boot_id`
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
  without**: seen when it was used by hand (PROG-1, 2026-12-09), none
  of it fatal. `pstree` prints `?` for the whole tree: it starts at
  process 1, and the first process here has another number (16; the
  kernel's threads take the first). `sudo`: `prctl(PR_SET_DUMPABLE)`
  (`EINVAL`) and `fcntl` with `F_SETLK` and `F_SETLKW` on the console
  (`EINVAL`; its record locks are for files). `strace` needs `ptrace`
  (PROG-18). Permissions were not enforced when this was written, so
  `sudo` and `su` changed who a process is and nothing was refused.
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
  with `CAP_SYS_RESOURCE` (since 2026-12-10), up to `MAX_FILES` for
  this one.
  - *Done when*: the hard limit is 4096 by default, can be raised to
    `nr_open` with `CAP_SYS_RESOURCE` (`EPERM` without), the table holds
    what the limit allows, and those two cases of `test-dbus-daemon`
    pass instead of being skipped.
- [ ] **PROG-38 `PR_SET_PDEATHSIG`**: a signal a process asks for when
  the thread that made it ends (cleared by a change of identity and by
  an `execve` that starts secure, as Linux). `PR_GET_PDEATHSIG` says 0
  today, which is true while none can be set (`setpriv --dump` asks);
  `setpriv --pdeathsig`, `systemd` and browsers' helpers set one.
  `udevadm` sets one for the pager it starts when it writes to a
  terminal: `udevadm info /dev/dri/card0` says "Failed to set death
  signal: Invalid argument" and ends with status 141, with nothing
  shown (2026-12-14); with `--no-pager` it shows the device, which is
  how the scenario `modetest` asks. That step is to lose its
  `--no-pager` with this task.
  - *Done when*: a child that asked for `SIGTERM` gets it when its
    parent ends, from ring 3 and with `setpriv --pdeathsig`.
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
    ended with SIGKILL frees the tree's lock while its `dpkg` works on
    (PROG-19, the cut that is not followed): a removal then takes the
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
    too once an install under the emulator takes seconds, not minutes
    (FS-102).
  - Only `debian` is known to it, as to `install` (PROG-21).
  - When one of them is met.
- [ ] **PROG-21 A second userland to install**: another distribution's
  smallest tree beside Debian's as something `install` knows (Arch's
  through `pacman`, Alpine's through `apk` on musl), each its own
  pinned list and its own way of making its database. Nothing in the
  ISO or on the disk stands in its way after PROG-19; what it costs is
  that every one is its own run through what its programs ask of the
  kernel. Two at once, each the root of its own sessions, have what they
  need of the kernel (`pivot_root`, a mount table for each view).
  When there is a program that Debian does not have.
- [ ] **PROG-16 The shell runs other files in its own variables (`.`)**:
  MyOS's shell runs `/etc/profile` and `~/.profile` as a login shell,
  but has no `.` (or `source`), so a profile cannot run another file,
  as Debian's `/etc/profile` does with `/etc/profile.d/*.sh`; nor
  `${NAME:-default}`, `if` or `for`, which such files use. Left out when
  the profiles were made read (2026-12-08): Debian's `sh` and `bash`
  read theirs themselves once they are there.
  - *Done when*: a profile that runs another file with `.` has that
    file's variables in the shell, in a case of the `shell` scenario.
- [ ] **PROG-14 The CPU-time clocks tell CPU time**:
  `CLOCK_PROCESS_CPUTIME_ID` and `CLOCK_THREAD_CPUTIME_ID` answer with
  the monotonic clock (`syscall.zig`), though the kernel counts what a
  process has run (`proc.usage`, what `getrusage` tells); and
  `getrusage` tells all of it as user time, none as system time. Found
  when `/test/fork`'s check of a child's CPU time was made to go by the
  kernel's count (2026-12-07): a program that measures itself with
  these clocks measures the time that passed.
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
  `execve` of a set-user-ID or set-group-ID program (VIEW-16) gains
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
  program that was to be dumped goes on as on Linux. Found 2026-12-09,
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
  file, so a program that asks gets no answer). Found with pidfds
  (2026-12-13); when a program asks.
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
  processes the kernel starts, which have no parent. Found with pidfds
  (2026-12-13); when a program meets it.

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

Next free id: HW-16

*Planned* (the first boot on a real machine; decided 2026-12-01)

- [ ] **HW-1 A Realtek RTL8125**: the test machine's own 2.5 GbE card (Linux's
  `r8169` drives it), under the same interface as virtio-net and the
  e1000e (`netdev`), as a binary of its own through the driver
  interface; QEMU does not emulate it, so it is tried on the machine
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
  - Decided 2026-12-08: the research ends with my yes or no
    before any of it is built. Linux's `rtw89` is among its
    largest wireless drivers; the research says how large a driver of
    MyOS's own is, and what the other ways cost (a card whose firmware
    does more, a USB adapter, Linux's driver run behind a layer of its
    kernel's interfaces as FreeBSD's LinuxKPI does).
  - *Needs* HW-2. Generic netlink and its `nl80211` family are this
    task's own (NET-18 has the families nothing plans yet). *Done
    when*: the research is written and its tasks stand here in this
    one's place; at the end of them the test machine joins a WPA2 and
    a WPA3 network with `iwd` unmodified and `apt` works over it.
- [ ] **HW-8 SATA disks (AHCI)** and USB storage (the xHCI driver's bulk
  transfers and the mass-storage class, SCSI's few commands over it):
  NVMe is the only storage driver. Both under the block interface NVMe
  is under, each a binary of its own through the driver interface.
  - Decided 2026-12-07: planned. People's machines have SATA disks,
    and an ISO is written to a USB stick; `myos-install` writes NVMe
    disks only until this is there. (It does not read the stick: the
    image comes from the boot loader's modules in memory, HW-13.)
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
  - Decided 2026-12-10: planned (it was "a whole disk only").
  - It takes in what stood here as PROG-22 (MyOS installed beside
    another system, from Programs' When needed).
  - *Needs* HW-2. *Done when*: on a QEMU disk with a Debian install on
    GRUB, and on one with Limine, MyOS is installed into free space,
    both systems start from the boot loader's menu, and every byte of
    the other system's partitions is as it was; `myos-install` refuses
    space that is in use.

*When needed*

- [ ] **HW-12 Several NVMe controllers, and namespaces past the first**:
  the driver takes the first controller it finds and its namespace 1.
  A second controller is left unused, with a warning (it would have
  started the same driver state again). A machine with two NVMe
  disks sees one, and `myos-install` can only use that one. Each
  controller its own state, its disks `nvme1n1` and on, and each
  active namespace a disk of its own (`nvme0n2`).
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

Next free id: TEST-20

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

*When needed*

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
  5 seconds of dpkg's install (FS-102, 2026-12-10), where every call was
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
  What is left (the timer, scheduler, clock, committer, NVMe, TLB,
  polling, mutex, DHCP, link, flood and locking-model cases are done,
  docs/testing.md, "A case and time"):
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
    the cache ...": counts its own file's object since 2026-12-10, but
    still fails if the cache is at its limit and drops a clean page of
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
  One candidate is closed (2026-12-09, NET-21): a local port taken again
  to the same peer within its TIME-WAIT, which QEMU's user networking
  may answer with a reset; `connect` now walks the range per peer as
  Linux does, so a port comes back to the same peer only after the whole
  range. If it fails again, that is not why.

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
- [ ] **TEST-9 The test image not held whole in memory**: the test
  kernel's image, with its fixtures (the .NET programs most of it), is
  208 MiB that the boot loader puts in memory, so the test machine has
  512 MiB (384 until 2026-12-09, 256 before that) and each fixture
  added takes from every case's room. The fixtures on the test disk, or
  the image as an EROFS volume read from the ISO, so that the machine's
  memory is what the cases need.
- [ ] **TEST-6 CPU and memory usage statistics, scheduler tracing and kernel
  profiling** beyond `/proc/syscalls`, `/proc/lockstat`, `schedstat` and
  the `-Dbench` profiler.

---

## Desktop

Next free id: DESK-34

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

*A first desktop, without a GPU*

- [ ] **DESK-4 The seat and the devices found**: `seatd` and `libudev-zero`,
  unmodified, the devices given to the compositor through its profile,
  and devices coming and going announced as Linux does (a
  `NETLINK_KOBJECT_UEVENT` socket, the `uevent` files; this takes that
  family out of NET-18).
  - To research again (2026-12-07): `libudev-zero` was chosen before
    `apt` owned the tree. Debian's wlroots and libinput bring systemd's
    own `libudev1` as a dependency, a library put in its place is a
    file of nobody's in a tree `dpkg` keeps, and libinput reads
    properties that `udevd` writes. Find out whether Debian has
    `libudev-zero` at all, whether its `udevd` runs with no systemd
    beside it, and what each asks of the kernel; then decide.
  - Changed 2026-12-08: it no longer waits for the profiles (VIEW-1
    comes after the first desktop): the compositor is started as user 0
    with no profile, and is given its devices through one when there
    are profiles.
  - *Done when*: `seatd` runs, a
    program using libseat and libinput opens the display and the input
    devices through it and through no other way, and a device plugged
    in while it runs is seen.
- [ ] **DESK-23 evtest and libinput on the event devices**, unmodified: the
  kernel side is done (`kernel/input/`, in [decisions](decisions.md)):
  Linux's `EVIOC*` requests, reads, `poll`, the `/sys` directories. What
  is left is running Debian's own programs on it: `evtest` from the
  tree `apt` installs, on the `input` scenario's devices (PS/2, virtio,
  and the `usb` scenario's), and `libinput debug-events`, which takes
  only devices udev has tagged (`ID_INPUT`, `ID_INPUT_KEYBOARD` and the
  like), so it waits for the seat's choice between `udevd` and
  `libudev-zero`.
  - *Needs* PROG-1, DESK-4. *Done when*: `evtest` and
    `libinput debug-events`, unmodified, show the keys and movements
    QEMU's monitor injects, the USB keyboard's and mouse's too.
- [ ] **DESK-5 Debian's graphical packages**: the list the desktop needs
  (wlroots, sway or labwc, River, foot, fontconfig and fonts, and what
  they depend on), installed with `apt` (PROG-1) on a running MyOS and
  pinned for CI as the seed is (`tools/seed/`); it becomes the desktop ISO's
  seed (PROG-11). What any of their install scripts needs of the kernel
  is fixed here.
  - Changed 2026-12-07: it was to be fetched by hand as the C library
    was (`tools/add-glibc/`), before Debian's tree came through `apt`.
  - *Needs* PROG-1. *Done when*: `apt install` of the list ends well
    in QEMU, `dpkg --audit` finds nothing, and `foot --version` and
    `sway --version` run.
- [ ] **DESK-6 sway or labwc running** with foot in it, on the KMS core and
  evdev, rendering with pixman. Tested by a scripted Wayland client and
  `screendump`.
  - *Needs* DESK-4, DESK-5. *Done when*: in QEMU the compositor comes
    up, foot opens in it, text typed through the injected keyboard
    shows in the screen dump as the reference has it, and a second
    window can be opened, moved to and closed.
- [ ] **DESK-7 Xwayland** for X11 programs, under Debian's compositors.
  - *Needs* DESK-6. *Done when*: `xterm` and one toolkit program
    (GTK3 on X11) show and take keys under the compositor, in a screen
    dump; what X11 asks that Wayland's programs did not (System V
    shared memory for `MIT-SHM`, there since 2026-12-13; abstract
    sockets) is built or is a task.
- [ ] **DESK-8 D-Bus**, unmodified: the system bus and a session's bus
  (`dbus-daemon` or `dbus-broker`, whichever Debian's packages bring).
  DESK-9, DESK-11 and DESK-13 are spoken over it. It knows who is at the
  other end of a Unix socket by `SO_PEERCRED` and `SCM_CREDENTIALS`
  (NET-19).
  - *Needs* PROG-1. *Done when*: both buses start, `busctl` or
    `dbus-send` lists and calls a service on each, a service is
    started by a call to its name (activation), and a peer's user is
    told right.

*The session and sound*

- [ ] **DESK-9 A session set up at login**: a login step, `XDG_RUNTIME_DIR`
  (`/run/user/<uid>`, made and removed with the session), the
  environment a compositor and its programs expect, and the `logind`
  interface on D-Bus that programs ask (`org.freedesktop.login1`):
  Debian's `elogind` unmodified if it runs, with `seatd` beside it or in
  its place. The login step is also where a session's view is made
  (VIEW-1).
  - *Needs* DESK-8, VIEW-1. *Done when*: a person logs in on
    the console and lands in the compositor with `XDG_RUNTIME_DIR` set
    and theirs alone, `loginctl` shows the session, logging out ends
    its programs and removes the directory, and a second person's
    session cannot read the first's.
- [ ] **DESK-10 A session's services started**: Debian's packages ship systemd
  user units (PipeWire, the portals) and nothing on MyOS reads them.
  Decide what starts them (init reading the units' few keys, a list in
  the session's profile, or D-Bus activation alone) and build it.
  - *Needs* DESK-9. *Done when*: after a login PipeWire and the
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

*The GPU*

- [ ] **DESK-33 Sync files, and a commit's fences**: an atomic commit
  takes no fence today. The plane's `IN_FENCE_FD` is there and takes
  only -1 (`EINVAL` for a descriptor, as Linux answers one that is no
  sync file), and the CRTC's `OUT_FENCE_PTR` is not attached, so a
  compositor that looks for it does without. To do: `sync_file`
  descriptors (`poll`, `SYNC_IOC_MERGE`, `SYNC_IOC_FILE_INFO`), a
  commit that waits for the plane's fence before it shows the
  framebuffer, `OUT_FENCE_PTR` giving one that is signalled when the
  commit is on the screen, and with them a `NONBLOCK` commit that
  returns before it is done, which is when Linux's `EBUSY` for a
  second commit before the first is done begins to exist here.
  - *Needs* nothing. *Done when*: a ring-3 test commits with a fence
    that is signalled later and sees the framebuffer shown only then,
    reads a commit's out-fence, and gets `EBUSY` for a commit made
    while one waits.
- [ ] **DESK-31 `dma-buf` export, PRIME**: a dumb buffer given out as a
  `dma-buf` descriptor (`PRIME_HANDLE_TO_FD`, `PRIME_FD_TO_HANDLE`,
  `DRM_CAP_PRIME`, `mmap` of the descriptor, `DMA_BUF_IOCTL_SYNC`), the
  same buffer behind every handle and descriptor of it, and GEM's
  `FLINK`/`OPEN` left out as Linux's newer drivers leave them. Today
  PRIME is `ENOSYS`, as a Linux driver without it.
  - *Needs* nothing. *Done when*: a buffer exported by one file is
    imported by another and by another process (passed over a Unix
    socket) and both see the same pixels, and closing every handle and
    descriptor frees it.
- [ ] **DESK-14 virtio-gpu, the display**: its 2D side under the KMS core, with
  several outputs, a size that follows QEMU's window, EDID and hotplug.
  - *Needs* nothing. *Done when*: the compositor runs on it with two
    outputs, and follows a window of QEMU's that is resized.
- [ ] **DESK-15 Mesa's CPU renderers for clients** (llvmpipe, lavapipe): GTK4
  programs and Ghostty. Find out whether Ghostty's `dma-buf`s need a
  kernel device (Linux's `udmabuf`).
  - *Needs* DESK-6. *Done when*: a GTK4 program and Ghostty draw
    under the compositor as their reference screens show, and
    `vkcube` and `glmark2` run on the CPU's renderers.
- [ ] **DESK-16 virtio-gpu, the 3D side**: Linux's `virtgpu` uAPI (about a dozen
  ioctls), GEM handles, `dma-buf`, sync objects and `sync_file`s
  (explicit sync first; the implicit side only as far as Mesa needs it),
  so Mesa's virgl, Venus (and Zink on it) and DRM native contexts run
  unmodified. Find out whether CI can test it without a GPU
  (virglrenderer on the host's lavapipe).
  - *Needs* DESK-14, DESK-15, DESK-31. *Done when*: `glmark2` and `vkcube` say
    they render through virgl and Venus, not the CPU, and the
    compositor itself renders with the GPU.
- [ ] **DESK-17 Devices served by processes**: a process given a device's MMIO
  and interrupts, its DMA confined by the IOMMU (VT-d first, which QEMU
  emulates; AMD-Vi), and the ioctls on its device node forwarded to it,
  so programs still see Linux's uAPI. For real GPUs first, and any driver
  after.
  - *Needs* VIEW-1, VIEW-2. *Done when*: a driver for one of QEMU's
    devices runs as a process under QEMU's VT-d, programs use its
    device node as before, a write of its DMA outside what it was
    given is stopped, and killing it leaves the kernel whole.
- [ ] **DESK-18 NVIDIA's GPUs from Turing (RTX 20) on**, as such a process: a thin
  driver over the GSP firmware (as Linux's Nova; Haiku's port of NVIDIA's
  open kernel module is the other reference), Mesa's NVK on top. Needs a
  machine with such a card to test on.
  - Decided 2026-12-08: research first, ending with my yes or no,
    as HW-3: how far Nova and NVK are by then, how large the
    thin driver is, and what a GPU with open documentation and a
    smaller driver (Intel's, AMD's) would cost in its place.
  - *Needs* DESK-17, HW-2. *Done when*: on that machine the
    compositor shows on the card's output and `vkcube` renders through
    NVK.
- [ ] **DESK-19 GPU memory charged to the process** that made it, and a GPU hang
  reset for the context that caused it.
  - *Needs* DESK-16. *Done when*: a program that takes GPU memory
    past its limit is refused and no other is, and one that hangs the
    GPU loses its context while the others go on drawing.

*MyOS's own compositor*

- [ ] **DESK-20 A compositor of MyOS's own in Zig**, the default once it is
  ready: Wayland to programs, `river-window-management-v1` to window
  managers (River's run on it), Xwayland, its rendering tested on the
  host against reference images. It refuses what a program's profile does
  not allow (screen capture, global grabs, virtual input, surfaces over
  everything) and draws a mark no client can on prompts and the chooser.
  - *Needs* DESK-6 (to compare with), VIEW-1, VIEW-2. *Done when*:
    the cases DESK-6, DESK-7 and DESK-15 pass on it in place of
    Debian's, one of River's window managers runs on it, and a program
    whose profile does not allow a screen capture is refused one.
- [ ] **DESK-21 The file chooser as a powerbox**: a trusted chooser that adds the
  chosen file to the program's view, through a right only it holds ("add
  to another process's view").
  - *Needs* DESK-11, DESK-20, VIEW-1. *Done when*: a program whose
    view has none of the person's files opens the one they chose
    through the portal and no other.
- [ ] **DESK-22 A launcher, and a simple editor or file viewer**, as the desktop's
  first programs of MyOS's own.
  - *Needs* DESK-20, DESK-21. *Done when*: the launcher lists what
    `apt` installed (their `.desktop` files) and starts each with its
    profile, and the editor opens and saves a file through the
    chooser.

*When needed*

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
  `uevent` is sent (DESK-4); its number is given again.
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
  `tools/bench/run.sh --save` on an idle machine: the numbers go into
  [development](development.md#measured-against-linux) and the PR, and
  what got worse by more than 10 % is explained or is a task (decided
  2026-12-01).
