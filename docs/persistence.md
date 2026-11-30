# What a program is promised about its data

This page says what MyOS promises a program about the data it writes:
when it is in memory, when it is on the disk, what a crash can take, and
what happens when the disk fails. It is accurate to the code as of
2026-11-30; what is not yet true is marked **Not yet**. The code is
`src/kernel/pagecache_core.zig` (the rules), `src/kernel/pagecache.zig`
(the kernel's half and the write-back thread) and the file-sync calls in
`src/kernel/syscall.zig`. The design is decision 3 of
[design-beyond-linux.md](design-beyond-linux.md).

## Where the data is

Every file and block device on a disk is read and written through one
page cache: one copy of each 4 KiB page in memory, whoever reads or
writes it. A page is *clean* (as on the disk), *dirty* (written, not yet
on the disk), *being written back*, or *failed* (its write-back failed).

**Not yet:** the only objects in the cache today are block devices,
used by the kernel itself. The filesystems a program can open files on
(the system image, `/tmp`) keep their files in memory only and lose them
at power-off; nothing a program writes reaches a disk until the native
filesystem (`todo.md`, 11.5) is mounted.

## What `write` returning means

The data is in the cache: every later `read`, by any process, sees it.
It is **not** on the disk yet, and a crash or power failure can lose it.
It reaches the disk on its own:

- within about 35 seconds (a page dirty for 30 s is written back by the
  next pass of the write-back thread, which makes one every 5 s while
  anything is dirty: Linux's `dirty_expire_centisecs` and
  `dirty_writeback_centisecs`);
- sooner when much is dirty: above 10% of the memory that could hold
  dirty pages the thread is woken at once, and above 20% a writer writes
  back the oldest dirty pages itself before its write goes on (Linux's
  `dirty_background_ratio` and `dirty_ratio`).

Write-back alone does not flush the disk's own cache: only `fsync` and
`sync` do.

## What `fsync` returning 0 means

Everything written to the file before the call is on the medium: its
dirty pages are written back, those already on their way are waited for,
and then the disk is flushed (NVMe's Flush command when the controller
has a volatile write cache); only after the flush has returned does
`fsync` return. `fdatasync` is the same for the data and the size.

**Not yet:** a file's metadata (its size, its name in a directory) is the
filesystem's to commit after the flush; with no filesystem on disk there
is none to commit. Directory `fsync` returns 0 and has nothing to put on
a disk; once the native filesystem is there it will commit the
directory's changes (and a commit is whole, so a directory `fsync` will
never be needed for safety).

## What happens when the disk fails

A page whose write-back fails keeps its data in memory, stays *failed*,
is never marked clean, never dropped, and is not tried again behind the
program's back. From then on **every** `fsync` and `fdatasync` of the
object returns `EIO`, however often it is asked and whichever process
asks, until either the program writes the whole failed page again (its
old contents no longer matter, and the page is an ordinary dirty one
again) or the file is truncated. A flush that fails does the same, until
the file is truncated. Each failure is counted for the device (and, once
there are mounts on disk, for the mount).

This is the opposite of what Linux did until 2018 ("fsyncgate"): it
reported a failed write-back once, marked the pages clean, and a later
`fsync` said all was well. A program that sees `EIO` from `fsync` on
MyOS should treat the data written since its last successful `fsync` as
not saved, as PostgreSQL now does.

`sync()` and `syncfs()` write back and flush everything and return 0;
their errors stay with the objects, for the next `fsync` of each.

## What `rename` promises

**Not yet:** there is no filesystem on disk, so a `rename` is in memory
only. Once the native filesystem is mounted, its commits are whole and
ordered: a `rename` is committed after the writes to the file renamed,
so "write a temporary file, then rename it over the old one" leaves
either the old file or the whole new one after a crash, even without an
`fsync` before the `rename` (`todo.md`, 11.5).

## What a crash can do

After a crash, the disk holds everything that was there at the last
flush that returned, and any part (in blocks, in any order) of what was
written after it. A program that keeps two copies of its state and
`fsync`s after writing each, taking turns, always finds a whole copy at
least as new as the last one whose `fsync` returned.

This is tested the way ALICE tests programs (Pillai et al., OSDI 2014):
the QEMU scenario `persist` records every block write and flush its
first boot makes through the cache (`src/kernel/block/recorder.zig`) and
`tools/crash-replay` replays them onto the disk it started from, cut
short at every point a crash could cut them (every subset of the writes
between two flushes, for up to 12; every prefix, with one write missing
or not, for more), and checks each state. The second boot reads back
what was synced, and checks that what was written without `fsync`, lost
or not, damaged nothing.

**Not yet:** the check is the test's own invariant on raw blocks (a
record in two slots, `tests/kernel/crash_record.zig`); the native
filesystem's `fsck`, and a .NET program that saves by writing a temporary
file and renaming it, take its place once the filesystem is mounted.

## Memory

The cache holds at most a quarter of memory. Clean pages are dropped,
the least recently used first, when it is full or when the machine has
less free memory than Linux's low watermark; dirty and failed pages are
never dropped (a full cache of dirty pages writes the oldest back first).
What it holds is in `/proc/meminfo`: `Buffers` (block devices' pages),
`Cached` (files' pages: none yet), `Dirty` (failed pages included) and
`Writeback`; its clean pages count as `MemAvailable`.

**Not yet:** a shared mapping (`MAP_SHARED`) of a cached file. The files
that can be mapped shared today are in memory and their mappings are
their pages themselves; a cached file's mapping will map the cache's
pages, and `msync` and write-back will find the pages it dirtied through
the page tables' dirty bits.
