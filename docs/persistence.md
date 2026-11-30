# What a program is promised about its data

This page says what MyOS promises a program about the data it writes:
when it is in memory, when it is on the disk, what a crash can take, and
what happens when the disk fails. It is accurate to the code as of
2026-11-30; what is not yet true is marked **Not yet**. The code is
`src/kernel/pagecache_core.zig` (the cache's rules), `src/kernel/pagecache.zig`
(the kernel's half and the write-back thread), `src/kernel/fs/myfsfs.zig`
(the native filesystem, myfs, mounted: [filesystem.md](filesystem.md)) and
the file-sync calls in `src/kernel/syscall.zig`. The design is decision 3
of [design-beyond-linux.md](design-beyond-linux.md).

## Where the data is

Files a program keeps on a disk are on a **myfs** volume, mounted with
`mount(2)` (type `"myfs"`, read-write). Everything on such a volume, its
files' data and its own tree and free-space map, is read and written
through one page cache: the volume's blocks are the cache's pages of its
partition, one copy of each 4 KiB page in memory, whoever reads or writes
it. A page is *clean* (as on the disk), *dirty* (written, not yet on the
disk), *being written back*, or *failed* (its write-back failed).

The other filesystems keep their files in memory only and lose them at
power-off: the system image, `/tmp`. FAT32 and EROFS volumes are
read-only.

## What `write` returning means

The data is in the cache: every later `read`, by any process, sees it.
It is **not** on the disk yet, and a crash or power failure can lose it.
On myfs a change reaches the disk with the next **commit**, which writes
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
`dirty_background_ratio` and `dirty_ratio`). That puts blocks on the disk
early, but nothing on the disk points to them until the commit's
superblock does, so a crash then finds the last commit as it was.

## What `fsync` returning 0 means

On myfs, `fsync` and `fdatasync` of a file or a directory are a commit of
the whole volume: the new tree and free-space map written into the cache,
the cache's pages of the volume written back and the disk flushed
(NVMe's Flush command when the controller has a volatile write cache),
then the superblock written and flushed. When it returns 0, **everything
done to the volume before it** is on the medium: the file's data and
size, its name, and every other file's changes too. (myfs has no log to
commit one file's changes in: `docs/filesystem.md`, "`fsync`".)

On a file kept in memory (the system image, `/tmp`) `fsync` has nothing
to put anywhere and returns 0.

## What `rename` promises

A `rename` on myfs is one step of one commit: after a crash the new name
is either still the old file or the whole renamed one, never neither and
never both. And commits are whole and in order, so a `rename` is never
on the medium before the writes made before it: "write a temporary file,
then rename it over the old one" leaves either the old file or the whole
new one after a crash, **even without an `fsync` before the `rename`**.
An `fsync` after it (of the file, or of the directory) says when the new
one is there for good.

## What a crash can do

After a crash a myfs volume is exactly its last commit whose superblock
reached the disk whole: everything done before that commit, nothing done
after it, nothing in between. A commit cut short leaves the one before
it (its superblock torn or missing is not valid, and nothing the one
before uses was written over). There is nothing to replay and nothing to
repair: mounting reads the two superblocks and takes the newer valid one,
and frees the files a crash left on the orphan list (below).

So a file written and not synced may be missing after a crash, or be as
it was at a commit the committer made meanwhile; it is never torn below
what a commit saw (a file written in order is a prefix of what was
written).

This is tested the way ALICE tests programs (Pillai et al., OSDI 2014):
the QEMU scenario `persist` records every block write and flush its
first boot makes (`src/kernel/block/recorder.zig`), and
`tools/crash-replay` replays them onto the disk it started from, cut
short at every point a crash could cut them (every subset of the writes
between two flushes, for up to 12; every prefix, with one write missing
or not, for more), and checks each state. For the myfs volume
(`crash-replay --myfs`) the check of each state is `fsck-myfs`'s, the
volume opened, and the promises of the ring-3 program that wrote it
(`tests/kernel/myfs_persist.zig`): a file `fsync`ed is there whole once
its `fsync` returned (the program prints a mark, which the replay
follows); a file replaced by a temporary file renamed over it is always
one whole version, at least the last synced; a file never synced is
missing or a prefix of what was written. The second boot checks the same
promises through the system calls, and `fsck-myfs` checks the volume
after each boot. (About 28 000 crash states of about 440 block writes;
the blocks of the cache's own record, in the disk's first megabyte, are
replayed the same way with their own invariant.)

**Not yet:** a .NET program that saves by writing a temporary file and
renaming it, replayed the same way (the Zig program does it now).

## Files removed while open

A file whose last name is removed (`unlink`, or a `rename` over it) while
it is open stays, nameless, until its last descriptor is closed, as
POSIX has it. On myfs it is put on
the volume's **orphan list** on the medium, so a crash while it is open
does not leak its blocks: the next read-write mount frees what the list
holds. Its room comes back when it is closed.

## What happens when the disk fails

A page whose write-back fails keeps its data in memory, stays *failed*,
is never marked clean, never dropped, and is not tried again behind the
program's back. For a myfs volume, the commit that meets the failure (or
any operation that fails after it began changing the volume) makes the
volume refuse everything after it: from then on **every** `fsync`,
`fdatasync` and `syncfs` of it, of every file and through every
descriptor, returns `EIO`, however often it is asked, and so do reads and
writes, until the volume is unmounted and mounted again, which gives its
last commit. Each failure is counted for the mount (and the cache counts
failed write-backs and flushes for the device).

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

A private mapping (`MAP_PRIVATE`) of a myfs file reads the pages it maps
when it is made, and is then the program's own memory: what the file
says later is not seen through it (POSIX leaves that open), and programs
run from a myfs volume, their libraries mapped so too.

**Not yet:** a shared mapping (`MAP_SHARED`) of a myfs file (`ENODEV`
for one that may write; one that may only read is a private one): it
will map the cache's pages, and `msync` and write-back will find the
pages it dirtied through the page tables' dirty bits. And `fallocate`
makes a myfs file longer (sparse) but reserves no blocks for it.

## Memory

The cache holds at most a quarter of memory. Clean pages are dropped,
the least recently used first, when it is full or when the machine has
less free memory than Linux's low watermark; dirty and failed pages are
never dropped (a full cache of dirty pages writes the oldest back first).
What it holds is in `/proc/meminfo`: `Buffers` (block devices' pages,
myfs volumes' included), `Cached` (files' own pages: none yet), `Dirty`
(failed pages included) and `Writeback`; its clean pages count as
`MemAvailable`.
