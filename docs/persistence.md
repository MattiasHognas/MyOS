# What a program is promised about its data

This page says what MyOS promises a program about the data it writes:
when it is in memory, when it is on the disk, what a crash can take, and
what happens when the disk fails. It is accurate to the code as of
2026-12-01; what is not yet true is marked **Not yet**. The code is
`src/kernel/pagecache_core.zig` (the cache's rules), `src/kernel/pagecache.zig`
(the kernel's half and the write-back thread), `src/kernel/fs/myfsfs.zig`
(the native filesystem, myfs, mounted: [filesystem.md](filesystem.md)),
`src/kernel/filemap.zig` (files mapped shared) and the file-sync calls in
`src/kernel/syscall.zig`. The design is decision 3
of [design-beyond-linux.md](design-beyond-linux.md).

## Where the data is

Files a program keeps on a disk are on a **myfs** volume: the system's
state, when the system boots from its disk (`/home`, `/root`, `/var`, and
what is written in `/etc`: [architecture](architecture.md)), or one
mounted with `mount(2)` (type `"myfs"`, read-write). Everything on such a
volume is read and written through one page cache, one copy of each
4 KiB page in memory whoever reads or writes it: a file's data as the
file's own pages, the volume's tree and free-space map as the pages of
its partition. A page is *clean* (as on the disk), *dirty* (written, not yet on the
disk), *being written back*, or *failed* (its write-back failed).

`/tmp` keeps its files in memory only and loses them at power-off. The
system image (the archive in memory, or EROFS on the disk) and other
EROFS volumes are read-only. FAT32
volumes (for exchanging files) can be written, with weaker promises: see
"FAT32" at the end.

## What `write` returning means

The data is in the cache, in the file's own pages: every later `read`,
by any process, sees it, and `stat` sees the file's new size and
modification time. It is **not** on the disk yet, and a crash or power
failure can lose it. It is not in the filesystem yet either: the volume
is told when the pages are written back (Linux's delayed allocation,
since 2026-12-01), which chooses the blocks they go to. What `write`
does promise is the room: the blocks the pages will take are kept when
it is called, so a full volume is `ENOSPC` (or a short count) to the
`write` that fills it, never an error found later. (myfs keeps two
blocks for each page written and not yet written back, its own and one
for the tree; when that is not there, what was written is written back
and committed, which gives back the blocks written over since the last
commit, and the room is counted again before `ENOSPC` is said; so
`statfs` shows the pages not yet written back as taken.)

On myfs a change reaches the disk with the next **commit**, which first
writes back every page written to every file of the volume, then writes
everything changed since the one before as one whole (below). Commits
are made:

- by `fsync`, `fdatasync` (of a file or of a directory), `sync`,
  `syncfs` and unmounting;
- by themselves, 5 seconds after the first change since the last commit
  (ext4's default `commit=5`: no longer than Linux takes);
- at once when much is waiting for one: 8 MiB of blocks (dirty tree
  nodes and data written), so that a writer does not build a commit that
  memory or the volume has no room for.

Between commits the cache may write dirty pages back on its own (within
about 35 seconds, or sooner when much is dirty: Linux's
`dirty_expire_centisecs`, `dirty_writeback_centisecs`,
`dirty_background_ratio` and `dirty_ratio`). A file's page written back
goes into the volume's transaction in memory, and the volume's pages
then to the disk; that puts blocks on the disk early, but nothing on
the disk points to them until the commit's superblock does, so a crash
then finds the last commit as it was. A `write` that finds the dirty
pages above the hard threshold waits for the write-back thread to
write the oldest back (as Linux's writers have since 3.2).

A page written back grows the file in the volume only over pages the
volume has: if pages below it that are past the volume's end of the
file are written and not yet written back (one written again while it
was being written back comes after the pages written after it), they
are written first. So whatever order pages are written back in, a
commit has a prefix of a file written in order.

The cache writes back in requests of neighbouring pages (up to 512 KiB
each), several in flight at once, and reads what it lacks as one
request of the missing pages after it, with pages read ahead when a
file is read in sequence. None of this changes a promise. A commit's
`sync` waits for every request it started, and for those already on
their way, before it flushes the disk; only then does it write the
superblock. A request is not atomic (the disk may land any of its
blocks), and requests in flight together may land in any order; the
replay below tries these states too. A request that fails is written
again a page at a time, so the error sticks to the pages that failed
and to no others. A page read ahead is nobody's until it is whole. A
read ahead that fails is dropped, and whoever reads that page reads it
again and gets that read's own error, if any.

## What `fsync` returning 0 means

On myfs, `fsync` and `fdatasync` of a file or a directory are a commit of
the whole volume: every file's pages written and not yet in the volume
written back into it, the new tree and free-space map written into the cache,
the cache's pages of the volume written back and the disk flushed
(NVMe's Flush command when the controller has a volatile write cache),
then the superblock written with Force Unit Access (NVMe's FUA bit: the
write completes only once it is on the medium), which is where the
second flush was; a disk without it gets a write and a flush. When it returns 0, **everything
done to the volume before it** is on the medium: the file's data and
size, its name, and every other file's changes too. (myfs has no log to
commit one file's changes in: `docs/filesystem.md`, "`fsync`".)

But an `fsync` of a file that the last commit has as it is (nothing
written to it, nothing of it changed since: myfs keeps which inodes
changed) commits nothing, as ext4's commits nothing then either: the
file is on the medium already, and other files' changes since are not
its to commit. A file renamed is changed (its inode is stamped), so an
`fsync` of it after the `rename` commits the rename. A directory's
`fsync`, `syncfs` and `sync` always commit
([decisions](decisions.md), "An `fsync` of a file the last commit has
as it is commits nothing").

On a file kept in memory (the system image, `/tmp`) `fsync` has nothing
to put anywhere and returns 0.

## What `rename` promises

A `rename` on myfs is one step of one commit: after a crash the new name
is either still the old file or the whole renamed one, never neither and
never both. And commits are whole and in order, and a `rename` of a file
is never on the medium before what was written to that file before it:
a commit writes every file's pages back before it commits, and a
`rename` of a file with pages not yet written back waits while a commit
is writing back, so it is in the next one, after its data. So "write a
temporary file, then rename it over the old one" leaves either the old
file or the whole new one after a crash, **even without an `fsync`
before the `rename`** (what ext4 keeps with `auto_da_alloc`). An `fsync`
after it (of the file, or of the directory) says when the new one is
there for good.

What is ordered, restated for the writing side (2026-12-01): a commit
has every change to names and metadata made before it, and every page
written to any file before it began to write back; a page written to
another file while it writes back may be in the next commit only,
though a `rename` or other change made after it is in this one. (The
promises the crash replay checks, below, are these; before, when
`write` put its bytes in the volume at once, a commit had every write
made before it took the volume's lock.)

## What a crash can do

After a crash a myfs volume is exactly its last commit whose superblock
reached the disk whole: everything done before that commit, nothing done
after it, nothing in between. A commit cut short leaves the one before
it (its superblock torn or missing is not valid, and nothing the one
before uses was written over). There is nothing to replay and nothing to
repair: mounting reads the two superblocks and takes the newer valid one,
and frees the files a crash left on the orphan list (below; the
committer does it, on its own stack, while the mount waits).

So a file written and not synced may be missing after a crash, or be as
it was at a commit the committer made meanwhile; it is never torn below
what a commit saw (a file written in order is a prefix of what was
written: the write-back grows a file only over pages it has, above).

This is tested the way ALICE tests programs (Pillai et al., OSDI 2014):
the QEMU scenario `persist` records every block write and flush its
first boot makes (`src/kernel/block/recorder.zig`), and
`tools/crash-replay` replays them onto the disk it started from, cut
short at every point a crash could cut them (every subset of the writes
between two flushes, for up to 12; every prefix, with one write missing
or not, for more; and, by the requests the record marks, every subset
of whole requests (for up to 12) and every request torn from its other
end, with the rest of the stretch there or not; a write with Force Unit
Access is marked in the record, and from its end only it is durable,
the writes before it that no flush followed still there or not), and checks each state. For the myfs volume
(`crash-replay --myfs`) the check of each state is `fsck-myfs`'s, the
volume opened, and the promises of the ring-3 program that wrote it
(`tests/kernel/myfs_persist.zig`): a file `fsync`ed is there whole once
its `fsync` returned (the program prints a mark, which the replay
follows); a file replaced by a temporary file renamed over it is always
one whole version, at least the last synced; a file never synced is
missing or a prefix of what was written. A second program in the same
record is a .NET one (`tests/fixtures/src/dotnet-persist`, where the
fixtures are built), which saves as .NET programs do: its settings to a
temporary file, `FileStream.Flush(true)` (an `fsync`), then `File.Move`
over the old file, or `File.Replace` with a backup (a `link` and a
`rename`); and a log appended to and synced a line at a time. .NET has
no call that syncs a directory, so a save is known to be on the disk
once something after it was synced (on myfs any `fsync` is a commit of
everything before it): the settings are always missing or one whole
version, at least the last save marked; the backup is missing or the
version before, whole; the log is whole lines from the first, at least
those marked. The second boot checks the same
promises through the system calls, and `fsck-myfs` checks the volume
after each boot. (About 24 000 crash states of about 720 block writes
since the writing side, 2026-12-01: written back together, a file's
pages take fewer blocks of the tree than when each `write` went into
the volume, which gave about 51 000 of about 930; the blocks of the
cache's own record, in the disk's first megabyte, are replayed the
same way with their own invariant.) The promises are those of before
the writing side, unchanged in `tests/kernel/myfs_persist.zig`.

A commit lets changes in while it waits for the device (2026-12-10,
FS-2: [filesystem](filesystem.md#committing-and-recovering)): they are
the next commit's, and change none of the above. A crash finds the last
commit, or the one being made as it was when it began, never a change
made while it flushed; an `fsync` of a file changed then commits again.
The persist scenario makes such changes on purpose (a file written
again, another made and written, both into the volume, and a rename,
all while an `fsync`'s commit flushes), so their writes are in the
record between that commit's tree and its superblock, and the replay
checks every state of them (2026-12-10: about 45 000 crash states of
about 1480 block writes, none inconsistent).

## Files removed while open

A file whose last name is removed (`unlink`, or a `rename` over it) while
it is open stays, nameless, until its last descriptor is closed, as
POSIX has it. On myfs it is put on
the volume's **orphan list** on the medium, so a crash while it is open
does not leak its blocks: the next read-write mount frees what the list
holds. Its room comes back when it is closed: the last `close` frees its
blocks before it returns, so a `statfs` after it shows them and a write
can use them, as on Linux. A shared mapping that outlives the last
descriptor keeps the file; its room is back a moment after the mapping
is gone (a mapping's hold on a file is given up by a kernel thread, not
inside `munmap`; on Linux inside it). Pages written and not yet written
into the volume when the file goes are counted as taken a moment longer
(`docs/todo.md`, FS-98).

## What happens when the disk fails

A failure here is one the driver could not get past. The NVMe driver
sends a command again when the controller's status allows it (up to five
times, as Linux does), and aborts a command that takes too long and
resets the controller, sending again what was in flight; a request that
comes through that is a success, and nothing above the driver sees an
error. A request that does not fails once, with one error (`EIO`); a
controller that cannot be brought back fails every request from then on.

A page whose write-back fails keeps its data in memory, stays *failed*,
is never marked clean, never dropped, and is not tried again behind the
program's back. For a myfs volume, the commit that meets the failure (or
any operation that fails after it began changing the volume) makes the
volume refuse everything after it: from then on **every** `fsync`,
`fdatasync` and `syncfs` of it, of every file and through every
descriptor, returns `EIO`, however often it is asked, and so do writes
and reads of what the cache does not have (what a file's pages have is
still read from them), until the volume is unmounted and mounted again,
which gives its last commit. Each failure is counted for the mount (and
the cache counts failed write-backs and flushes for the device).

Since `write` puts its bytes in the file's pages only, the failure that
loses them comes after `write` returned. It is told to each open file
of it once at its `close` (`EIO`, or `ENOSPC` for a write-back that
found no room, which the room kept at `write` should never let happen;
the descriptor is closed all the same, as on Linux), as Linux's
`errseq` tells it once to each, besides every `fsync` after it.

For a block device's cache object used directly, the error sticks until
the program writes the whole failed page again or truncates the object.

This is the opposite of what Linux did until 2018 ("fsyncgate"): it
reported a failed write-back once, marked the pages clean, and a later
`fsync` said all was well. A program that sees `EIO` from `fsync` on
MyOS should treat the data written since its last successful `fsync` as
not saved, as PostgreSQL now does.

`sync()` commits every myfs volume and writes back and flushes every
cached object, and returns 0; `syncfs()` does the same (not only the
descriptor's filesystem: **not yet**) and returns 0. Their errors stay,
for the next `fsync` of each.

## Mappings

A private mapping (`MAP_PRIVATE`) of a file on a disk (myfs, FAT32,
EROFS) is filled page by page as the program touches it, as on Linux: a
page not touched costs nothing, and a page is read when it first is
(the fault lets the address-space lock go while the disk is read, and
looks again after: `user_memory.zig`, "A page of a file on a disk"). A
page wholly past the file's end gives `SIGBUS`.

Of a **myfs** file (and one of an overlay over myfs, as the installed
Debian's tree is), a page read is the page cache's own page, mapped
read-only, the same in every process that maps the file (a library's
code is in memory once, however many programs use it; `execve` maps a
program and its dynamic loader the same way): what `write` puts in the
file later is seen there, as on Linux. The program's first write to
the page gives it a copy of its own, which nothing changes after; the
file and the other mappings stay as they were. A file cut short takes
the pages past its new end out of the mapping, copies too: touching one
gives `SIGBUS`, as on Linux. `fork` leaves the cache's pages to the
child's own faults (Linux does the same with a file's pages not
written). **Not as on Linux:** of a FAT32 or EROFS file, a page read is
the program's own from then on (what the file says later is seen only in
pages not touched yet; POSIX leaves that open), and it stays readable
after the file is cut short (IO-18).

A shared mapping (`MAP_SHARED`) of a **myfs** file maps the page cache's
pages of that file (`src/kernel/filemap.zig`): one copy, which `read`,
`write` and every mapping of the file, in every process, see at once.
What a program writes through it is on the medium:

- **after `msync(MS_SYNC)`** of the range returns 0: the file's dirty
  pages written into the volume, then a commit (as `fsync`);
- **after `fsync` or `fdatasync`** of the file, `syncfs` or `sync`, which
  write a mapped file's dirty pages into the volume before they commit;
- **after the mapping is gone and the volume unmounted**: the last hold
  on a file's pages writes them into the volume, and a volume cannot be
  unmounted while a mapping holds one of its files;
- **otherwise within about 35 seconds**: the write-back thread writes
  dirty pages into the volume (30 s after they were dirtied, sooner above
  the background threshold), and the committer commits within 5 seconds
  of that. The end of a process loses nothing either: its pages are
  dirty in the cache already.

`MS_ASYNC` asks for nothing more (as on Linux since 2.6.19). A write
through a mapping is ordered as a `write` is (since the writing side,
2026-12-01): every commit writes back every file's pages first, so it
is in the first commit after it; but nothing tells the committer of it,
so with no other change, that commit comes after the write-back thread
has written the page (the 35 seconds above). Linux orders a mapping's
writes with nothing; a program that wants them on the disk calls
`msync`. A write-back that fails (`ENOSPC` too)
makes the page failed and `msync` and `fsync` say `EIO`; pages that could
not be written when the last mapping went make the volume refuse
everything after, as any failed write does.

How no write is missed: a page is mapped read-only until the program
writes to it; that write faults, marks the page dirty in the cache, and
only then makes the entry writable. Before a page is written back, every
entry that maps it, in every process that mapped the file, is made
read-only again (with a TLB shootdown, and after unmaps still flushing),
so a write after that faults and marks it dirty again. A file cut short
under a mapping takes the mapped pages past the new end away from every
mapping: touching one gives `SIGBUS`, as on Linux. A child made by `fork`
shares the pages.

A shared mapping of a FAT32 file that may write is refused (`EACCES`;
**not yet**); one that may only read is a private one. EROFS is
read-only: the same. And `fallocate` makes a myfs file longer (sparse)
but reserves no blocks for it.

## Memory

The cache holds at most a quarter of memory. A `write` above the hard
threshold of dirty pages, or into a cache full of them, waits for the
write-back thread. Clean pages are dropped,
the least recently used first, when it is full or when the machine has
less free memory than Linux's low watermark; dirty and failed pages are
never dropped (a full cache of dirty pages writes the oldest back first).
A clean page that programs map is taken out of their page tables first,
the least recently used one that was not used since it was last looked
at, when nothing else can go; a touch after reads it again. A
filesystem's own blocks are not refused for the files' pages: they go
past the quarter by as much as the files hold, while the machine has the
memory. What it holds is in `/proc/meminfo`:
`Buffers` (block devices' pages: the volumes' own structures),
`Cached` (files' pages), `Dirty` (failed pages included) and
`Writeback`; its clean pages count as `MemAvailable`.

## FAT32

A FAT32 volume (`mount(2)` type `"vfat"`, read-write unless `MS_RDONLY`)
is for exchanging files with other systems, not for a program's own data
(decision 3). FAT has no journal and no copy-on-write, so it promises
less than myfs, and says so here. The code is `src/kernel/fs/fat32.zig`
(the order of writes, its rules at the top of the file) and
`src/kernel/fs/fatfs.zig` (the mount, through the same page cache).

- **`write` returning** means the data is in the file's pages in the
  cache, as on myfs, and the clusters it grows by are kept (`ENOSPC` to
  the `write` that fills the volume). The clusters are chosen, and the
  data and the FAT written, when the pages are written back; the file's
  new size and first cluster are in memory until the file is committed:
  by `fsync`, `fdatasync`, `sync`, `syncfs`, `fsync` of a directory,
  unmounting, or the committer thread 5 seconds after the first change
  since it last ran, each of which writes the pages back first.
- **`fsync` returning 0** means the file's data, its clusters, its size
  and its name are on the medium (the volume's writes so far, flushed).
- **What a crash can do.** Every change is ordered so that a crash cuts
  short only that change: a directory entry never points at a free
  cluster or at data not yet on the disk; a cluster is never freed while
  an entry on the disk still points at it, so no crash makes two files
  share a cluster; a directory grows only into a cluster already zeroed
  on the disk. What a crash can leave: a file written since its last
  commit at its old size, or with more clusters than its size (the old
  contents to `fsck.fat`, which gives the old size back); a file being
  made, missing or empty; clusters in use by no file (lost: `fsck.fat`
  frees them; nothing else is touched: a file removed shortly before the
  crash may leave its clusters so, as its clusters are freed only after
  the next flush that anything makes, not a flush for each file
  removed). The FAT's clean-unmount bit is
  cleared on the disk before the first change of a mount, and set again
  after the last flush of a clean unmount, so Windows and Linux know to
  check a volume that was not.
- **`rename` is not atomic.** The new name is written (or the replaced
  file's entry takes the renamed one's place), flushed, and only then is
  the old name removed: a crash between leaves the file under both names,
  which `fsck.fat` reports as two files sharing clusters, but never under
  neither. "Write a temporary file, rename it over the old one" is
  **not** safe on FAT, as it is not on Linux's `vfat`.
- **A file removed while open** keeps its clusters until it is closed; a
  crash meanwhile leaves them lost (FAT has no list of such files).
- **A disk that fails**: the write or flush that fails makes the volume
  refuse every change and every `fsync` and `syncfs` after it (`EIO`)
  until it is mounted again; reads go on. A write-back of a file that
  failed is told to every `close` of it after, too.

The order of writes is `fat32.zig`'s alone, whenever it is asked to
write (at `write` before 2026-12-01, at write-back since): its six rules
hold as they did, and so do the crash states below.
This is tested on the host (`tests/host/fat32_write_test.zig`): every
crash state of a file grown and cut short, files and directories made,
a file removed, one renamed over another, a directory moved and one
grown, files removed and their clusters taken by a file written after,
replayed as `tools/crash-replay` replays the QEMU runs, and each
checked for the promises above (about 2500 states); with any one of the
flushes the rules need taken away, the replay refuses states. Linux's
`fsck.fat` checks what MyOS wrote, on the host and on the disk every
QEMU scenario leaves behind.
