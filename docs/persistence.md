# Persistence: data that outlives a reboot

Everything about the data MyOS keeps on a disk, in one place: first what
a program is promised about it, then how the disk format keeps the
promise, then how the disk's volume lies in the tree.

What is said here is what the code does, and what is not promised is
said where a reader looks for it. Where this page and the code differ,
the code is right; for the on-disk layouts that code is
`src/kernel/fs/myfs/format.zig`.

1. [What a program is promised](#part-one-what-a-program-is-promised)
   - [Where the data is](#where-the-data-is)
   - [What `write` returning means](#what-write-returning-means)
   - [What `fsync` returning 0 means](#what-fsync-returning-0-means)
   - [What `rename` promises](#what-rename-promises)
   - [What a crash can do](#what-a-crash-can-do)
   - [Files removed while open](#files-removed-while-open)
   - [What happens when the disk fails](#what-happens-when-the-disk-fails)
   - [Mappings](#mappings)
   - [Memory](#memory)
   - [FAT32](#fat32)
2. [myfs, the format on the disk](#part-two-myfs-the-format-on-the-disk)
   - [In one page](#in-one-page)
   - [The volume](#the-volume)
   - [Committing and recovering](#committing-and-recovering)
   - [Versions and features](#versions-and-features)
   - [Limits](#limits)
   - [The tools: `mkfs-myfs` and `fsck-myfs`](#the-tools-mkfs-myfs-and-fsck-myfs)
3. [The state volume over the image](#part-three-the-state-volume-over-the-image)
4. [Sources](#sources)

The design is decided in [decisions](decisions.md#the-disk-is-a-copy-on-write-filesystem-of-myoss-own-kept-replaceable): a
copy-on-write format of MyOS's own, with its tools, kept replaceable.
Where the code is:

| What | Where |
| --- | --- |
| The page cache's rules | `src/kernel/pagecache_core.zig` |
| The cache in the kernel, its write-back thread | `src/kernel/pagecache.zig` |
| Files' pages, and files mapped shared | `src/kernel/filemap.zig` |
| myfs: the format, the tree, the free-space map, the volume's operations, the checker | `src/kernel/fs/myfs/` (`format.zig`, `tree.zig`, `space.zig`, `volume.zig`, `check.zig`; no dependencies but `std` and the block layer's `Device`) |
| myfs mounted in the kernel, the committer | `src/kernel/fs/myfsfs.zig`, the only file of the kernel that imports myfs |
| The state laid over the image | `src/kernel/fs/overlay.zig`, `sysdisk.zig`, `subtree.zig` |
| FAT32 | `src/kernel/fs/fat32.zig`, `fatfs.zig` |
| The file-sync calls | `src/kernel/syscall.zig` |
| The tools | `tools/mkfs-myfs`, `tools/fsck-myfs`, `tools/crash-replay` |

How all of it is tested is in
[testing](testing.md#how-the-filesystems-are-tested), and the locks of a
mounted volume in [locking](locking.md#the-locks-of-a-myfs-volume).

## Part one: what a program is promised

### Where the data is

Files a program keeps on a disk are on a **myfs** volume. When the
system boots from its disk, that is the system's state volume, laid over
the read-only image at `/`: everything a program writes anywhere in the
tree goes to it ([part three](#part-three-the-state-volume-over-the-image)).
A myfs volume can also be mounted with `mount(2)` (type `"myfs"`,
read-write unless `MS_RDONLY`).

Changes to one myfs volume take turns: one change at a time. Reads run
in parallel with each other and with a commit
([locking](locking.md#the-locks-of-a-myfs-volume)).

Access times are kept as they were set (`utimensat`); a read does not
change them, as with Linux's `noatime`.

Everything on such a volume is read and written through one page cache:
one copy of each 4 KiB page in memory, whoever reads or writes it. A
file's data are the file's own pages; the volume's tree and free-space
map are pages of its partition. A page is *clean* (as on the disk),
*dirty* (written, not yet on the disk), *being written back*, or
*failed* (its write-back failed).

What is not on a myfs volume:

- `/tmp` keeps its files in memory only and loses them at power-off.
- The system image (the archive in memory, or EROFS on the disk) and
  other EROFS volumes are read-only.
- FAT32 volumes, for exchanging files, can be written, with weaker
  promises: [FAT32](#fat32).

### What `write` returning means

The data is in the cache, in the file's own pages. Every later `read`,
by any process, sees it, and `stat` sees the file's new size and
modification time. It is **not** on the disk yet, and a crash or power
failure can lose it.

It is not in the filesystem yet either: the volume is told when the
pages are written back, which chooses the blocks they go to (delayed
allocation, as Linux's ext4). What `write` does promise is the room. The
blocks the pages will take are kept when it is called, so a full volume
is `ENOSPC` (or a short count) to the `write` that fills it, never an
error found later. myfs keeps two blocks for each page written and not
yet written back, its own and one for the tree, so `statfs` shows those
pages as taken. When the room is not there, what was written is written
back and committed first (which gives back the blocks written over since
the last commit), and the room is counted again before `ENOSPC` is said.

A change reaches the disk with the next **commit**. A commit first
writes back every page written to every file of the volume, then writes
everything changed since the commit before as one whole
([Committing and recovering](#committing-and-recovering)). Commits are
made:

- by `fsync`, `fdatasync` (of a file or of a directory), `sync`,
  `syncfs` and unmounting;
- by the committer thread, 5 seconds after the first change since the
  last commit (ext4's default `commit=5`: no longer than Linux takes);
- at once when much is waiting for one: 8 MiB of blocks (dirty tree
  nodes and data written), so that a writer does not build a commit that
  memory or the volume has no room for.

Between commits the cache may write dirty pages back on its own: a page
dirty for 30 seconds, looked for every 5, or sooner when much is dirty
(Linux's `dirty_expire_centisecs`, `dirty_writeback_centisecs`,
`dirty_background_ratio` and `dirty_ratio`). That puts blocks on the
disk early, but nothing on the disk points to them until the commit's
superblock does, so a crash then finds the last commit as it was. A
`write` that finds the dirty pages above the hard threshold waits for
the write-back thread to write the oldest back, as Linux's writers do.

A page written back grows the file in the volume only over pages the
volume has. If pages below it, past the volume's end of the file, are
written and not yet written back, they are written first. So whatever
order pages are written back in, a commit has a prefix of a file that
was written in order.

The cache writes back in requests of neighbouring pages (up to 512 KiB
each), several in flight at once, and reads what it lacks as one request
of the missing pages, with pages read ahead when a file is read in
sequence. None of this changes a promise:

- A commit waits for every request it started, and for those already on
  their way, before it flushes the disk; only then does it write the
  superblock.
- A request is not atomic (the disk may land any of its blocks), and
  requests in flight together may land in any order. The crash replay
  tries these states too.
- A request that fails is written again a page at a time, so the error
  sticks to the pages that failed and to no others.
- A page read ahead is nobody's until it is whole. A read ahead that
  fails is dropped; whoever reads that page reads it again and gets that
  read's own error, if any.

### What `fsync` returning 0 means

On myfs, `fsync` and `fdatasync` of a file or a directory are a commit
of the whole volume. When one returns 0, **everything done to the volume
before it** is on the medium: the file's data and size, its name, and
every other file's changes too. myfs has no log to commit one file's
changes in ([why](#fsync)).

An `fsync` of a file that the last commit has as it is commits nothing,
as ext4's commits nothing then either: nothing was written to the file
and nothing of it changed since (myfs keeps which inodes changed), so it
is on the medium already, and other files' changes since are not its to
commit. A file renamed is changed (its inode is stamped), so an `fsync`
of it after the `rename` commits the rename. A directory's `fsync`,
`syncfs` and `sync` always commit, or share a commit as below.

Several `fsync`s share a commit, as a journal's group commit does. One
that has to wait for a commit in flight takes the next one that begins
after its own writes: if another `fsync` made that commit while this
one waited, it is on the medium already, and this one returns without
committing what was changed since.

On a file kept in memory (the system image, `/tmp`) `fsync` has nothing
to put anywhere and returns 0.

`sync()` commits every myfs volume and writes back and flushes every
cached object, and returns 0. `syncfs()` does the same and returns 0: it
commits every filesystem, not only the descriptor's, and tells no error.
The errors stay, for the next `fsync` of each file.

### What `rename` promises

A `rename` on myfs is one step of one commit: after a crash the new name
is either still the old file or the whole renamed one, never neither and
never both.

Commits are whole and in order, and a `rename` of a file is never on the
medium before what was written to that file before it. A commit writes
every file's pages back before it commits, and a `rename` of a file with
pages not yet written back waits while a commit is writing back, so it
is in the next one, after its data. So "write a temporary file, then
rename it over the old one" leaves either the old file or the whole new
one after a crash, **even without an `fsync` before the `rename`** (what
ext4 keeps with `auto_da_alloc`). An `fsync` after it, of the file or of
the directory, says when the new one is there for good.

What a commit has, exactly:

- every change to names and metadata made before it;
- every page written to any file before it began to write back.

A page written to another file while the commit writes back may be in
the next commit only, though a `rename` or other change made after that
page is in this one.

### What a crash can do

After a crash a myfs volume is exactly its last commit whose superblock
reached the disk whole: everything done before that commit, nothing done
after it, nothing in between. A commit cut short leaves the one before
it. There is nothing to replay and nothing to repair: mounting reads the
two superblocks, takes the newer valid one, and frees the files a crash
left on the [orphan list](#the-orphan-list).

So a file written and not synced may be missing after a crash, or be as
it was at a commit the committer made meanwhile. It is never torn below
what a commit saw: a file written in order is a prefix of what was
written.

A commit lets changes in while it waits for the device
([Changes while a commit flushes](#changes-while-a-commit-flushes)).
They are the next commit's and change none of the above: a crash finds
the last commit, or the one being made as it was when it began, never a
change made while it flushed. An `fsync` of a file changed then commits
again.

What follows for a program that saves as programs do:

| The program | After a crash |
| --- | --- |
| Writes a file and `fsync`s it | The file is there whole once `fsync` returned |
| Writes a temporary file and renames it over the old one | One whole version, at least the last one synced |
| Writes a file and never syncs | Missing, or a prefix of what was written |
| Appends lines to a log and syncs each | Whole lines from the first, at least those synced |
| Replaces a file keeping a backup (a `link` and a `rename`, as .NET's `File.Replace`) | The file one whole version; the backup missing or the version before, whole |

These are checked in every crash state of a recorded boot, the way ALICE
checks programs (Pillai et al., OSDI 2014), for a ring-3 program and for
a .NET program that saves as .NET programs do
([testing](testing.md#how-the-filesystems-are-tested)).

### Files removed while open

A file whose last name is removed (`unlink`, or a `rename` over it)
while it is open stays, nameless, until its last descriptor is closed,
as POSIX has it. On myfs it is put on the volume's
[orphan list](#the-orphan-list) on the medium, so a crash while it is
open does not leak its blocks: the next read-write mount frees what the
list holds.

Its room comes back when it is closed. The last `close` frees its blocks
before it returns, so a `statfs` after it shows them and a write can use
them, as on Linux. Two cases differ a little:

- A shared mapping that outlives the last descriptor keeps the file. Its
  room is back a moment after the mapping is gone: a mapping's hold on a
  file is given up by a kernel thread, not inside `munmap` as on Linux.
- Pages written and not yet written into the volume when the file goes
  are counted as taken a moment longer, until a kernel thread has
  discarded them.

### What happens when the disk fails

A failure here is one the driver could not get past. The NVMe driver
sends a command again when the controller's status allows it (up to five
times, as Linux does), and aborts a command that takes too long and
resets the controller, sending again what was in flight. A request that
comes through that is a success, and nothing above the driver sees an
error. A request that does not fails once, with one error (`EIO`); a
controller that cannot be brought back fails every request from then on.

A page whose write-back fails keeps its data in memory and stays
*failed*: it is never marked clean, never dropped, and not tried again
behind the program's back.

For a myfs volume, the commit that meets the failure (or any operation
that fails after it began changing the volume) makes the volume refuse
everything after it. From then on **every** `fsync`, `fdatasync` and
`syncfs` of it, of every file and through every descriptor, returns
`EIO`, however often it is asked. So do writes, and reads of what the
cache does not have (what a file's pages have is still read from them).
That lasts until the volume is unmounted and mounted again, which gives
its last commit. Each failure is counted for the mount, and the cache
counts failed write-backs and flushes for the device.

Since `write` puts its bytes in the file's pages only, the failure that
loses them comes after `write` returned. It is told to each open file of
it once, at its `close`, as Linux's `errseq` tells it once to each, and
by every `fsync` after it. The error is `EIO`, or `ENOSPC` for a
write-back that found no room, which the room kept at `write` should
never let happen. The descriptor is closed all the same, as on Linux.

For a block device's cache object used directly, the error sticks until
the program writes the whole failed page again or truncates the object.

This is the opposite of what Linux did until 2018 ("fsyncgate"): it
reported a failed write-back once, marked the pages clean, and a later
`fsync` said all was well. A program that sees `EIO` from `fsync` on
MyOS should treat the data written since its last successful `fsync` as
not saved, as PostgreSQL now does.

### Mappings

**Private mappings.** A private mapping (`MAP_PRIVATE`) of a file on a
disk (myfs, FAT32, EROFS) is filled page by page as the program touches
it, as on Linux. A page not touched costs nothing, and a page is read
when it first is; the fault lets the address-space lock go while the
disk is read, and looks again after (`user_memory.zig`). A page wholly
past the file's end gives `SIGBUS`.

Of a myfs file, and of one in an overlay over myfs (as the installed
Debian's tree is), a page read is the page cache's own page, mapped
read-only, the same in every process that maps the file. A library's
code is in memory once, however many programs use it, and `execve` maps
a program and its dynamic loader the same way. So:

- what `write` puts in the file later is seen in the mapping, as on
  Linux;
- the program's first write to a page gives it a copy of its own, which
  nothing changes after; the file and the other mappings stay as they
  were;
- a file cut short takes the pages past its new end out of the mapping,
  copies too: touching one gives `SIGBUS`, as on Linux;
- `fork` leaves the cache's pages to the child's own faults.

**Not as on Linux:** of a FAT32 or EROFS file, a page read is the
program's own from then on. What the file says later is seen only in
pages not touched yet (POSIX leaves that open), and the page stays
readable after the file is cut short.

**Shared mappings.** A shared mapping (`MAP_SHARED`) of a myfs file maps
the page cache's pages of that file (`src/kernel/filemap.zig`): one
copy, which `read`, `write` and every mapping of the file, in every
process, see at once. A child made by `fork` shares the pages. What a
program writes through it is on the medium:

- **after `msync(MS_SYNC)`** of the range returns 0: the file's dirty
  pages written into the volume, then a commit, as `fsync`;
- **after `fsync` or `fdatasync`** of the file, `syncfs` or `sync`,
  which write a mapped file's dirty pages into the volume before they
  commit;
- **after the mapping is gone and the volume unmounted**: the last hold
  on a file's pages writes them into the volume, and a volume cannot be
  unmounted while a mapping holds one of its files;
- **otherwise within about 35 seconds**: the write-back thread writes
  dirty pages into the volume 30 seconds after they were dirtied (sooner
  above the background threshold), and the committer commits within 5
  seconds of that. The end of a process loses nothing either: its pages
  are dirty in the cache already.

`MS_ASYNC` asks for nothing more, as on Linux since 2.6.19. A write
through a mapping is ordered as a `write` is: every commit writes back
every file's pages first, so it is in the first commit after it. But
nothing tells the committer of it, so with no other change that commit
comes only after the write-back thread has written the page (the 35
seconds above, not the committer's 5). Linux orders a
mapping's writes with nothing; a program that wants them on the disk
calls `msync`.

A write-back that fails (`ENOSPC` too) makes the page failed, and
`msync` and `fsync` say `EIO`. Pages that could not be written when the
last mapping went make the volume refuse everything after, as any failed
write does.

How no write is missed: a page is mapped read-only until the program
writes to it. That write faults, marks the page dirty in the cache, and
only then makes the entry writable. Before a page is written back, every
entry that maps it, in every process that mapped the file, is made
read-only again (with a TLB shootdown), so a write after that faults and
marks it dirty again.

A shared mapping of a FAT32 file that may write is refused (`EACCES`);
one that may only read is a private one. EROFS is read-only: the same.

`fallocate` makes a myfs file longer (sparse) but reserves no blocks for
it, so a later write into that range can still find the volume full.

### Memory

The cache holds at most a quarter of memory. A `write` above the hard
threshold of dirty pages, or into a cache full of them, waits for the
write-back thread.

Clean pages are dropped, the least recently used first, when the cache
is full or when the machine has less free memory than Linux's low
watermark. Dirty and failed pages are never dropped; a full cache of
dirty pages writes the oldest back first. A clean page that programs map
is taken out of their page tables first when nothing else can go, the
least recently used one that was not used since it was last looked at; a
touch after reads it again.

A filesystem's own blocks are not refused for the files' pages: they go
past the quarter by as much as the files hold, while the machine has the
memory.

What the cache holds is in `/proc/meminfo`: `Buffers` (block devices'
pages: the volumes' own structures), `Cached` (files' pages), `Dirty`
(failed pages included) and `Writeback`. Its clean pages count as
`MemAvailable`.

### FAT32

A FAT32 volume (`mount(2)` type `"vfat"`, read-write unless `MS_RDONLY`)
is for exchanging files with other systems, not for a program's own
data. FAT has no journal and no copy-on-write, so it promises less than
myfs. The order of writes is `src/kernel/fs/fat32.zig`'s, with its rules
at the top of the file; the mount, through the same page cache, is
`src/kernel/fs/fatfs.zig`.

A name in a large directory (256 entry slots or more) is found through a
hash table of the directory's names, kept in memory: 4 bytes a name, for
up to 8 directories and 1 MiB a volume together (`INDEXES`,
`INDEX_BYTES` in `fat32.zig`), let go of when memory is short. A
directory without one is read through.

**`write` returning** means the data is in the file's pages in the
cache, as on myfs, and the clusters it grows by are kept (`ENOSPC` to
the `write` that fills the volume). The clusters are chosen, and the
data and the FAT written, when the pages are written back. The file's
new size and first cluster are in memory until the file is committed: by
`fsync`, `fdatasync`, `sync`, `syncfs`, `fsync` of a directory,
unmounting, or the committer thread 5 seconds after the first change
since it last ran, each of which writes the pages back first.

**`fsync` returning 0** means the file's data, its clusters, its size
and its name are on the medium (the volume's writes so far, flushed).

**What a crash can do.** Every change is ordered so that a crash cuts
short only that change:

- a directory entry never points at a free cluster or at data not yet on
  the disk;
- a cluster is never freed while an entry on the disk still points at
  it, so no crash makes two files share a cluster;
- a directory grows only into a cluster already zeroed on the disk.

What a crash can leave:

- a file written since its last commit at its old size, or with more
  clusters than its size (the old contents to `fsck.fat`, which gives
  the old size back);
- a file being made, missing or empty;
- clusters in use by no file, which `fsck.fat` frees. A file removed
  shortly before the crash may leave its clusters so: they are freed
  only after the next flush that anything makes, not a flush for each
  file removed.

The FAT's clean-unmount bit is cleared on the disk before the first
change of a mount, and set again after the last flush of a clean
unmount, so Windows and Linux know to check a volume that was not.

**`rename` is not atomic.** The new name is written (or the replaced
file's entry takes the renamed one's place), flushed, and only then is
the old name removed. A crash between leaves the file under both names,
which `fsck.fat` reports as two files sharing clusters, but never under
neither. "Write a temporary file, rename it over the old one" is **not**
safe on FAT, as it is not on Linux's `vfat`.

**A file removed while open** keeps its clusters until it is closed; a
crash meanwhile leaves them lost (FAT has no list of such files).

**A disk that fails**: the write or flush that fails makes the volume
refuse every change and every `fsync` and `syncfs` after it (`EIO`)
until it is mounted again; reads go on. A write-back of a file that
failed is told to every `close` of it after, too.

## Part two: myfs, the format on the disk

The code is the format: `format.zig` holds every layout, with the checks
a decoder makes. Everything read from a device is untrusted, and
anything that is not exactly what an encoder writes is `error.Corrupt`.
What the format took from ZFS, btrfs, bcachefs, littlefs, APFS and ext4
is in [research](research.md#what-myfs-took-from-other-filesystems);
what was read for it is listed under [Sources](#sources).

### In one page

- Blocks of **4096 bytes**. Everything is **little-endian**. Every block
  is checked with **CRC-32C**, and the checksum of every block but a
  superblock is kept **in what points to it**, not in the block itself.
- **Two superblocks**, in blocks 0 and 1. The commit of generation `g`
  writes superblock `g % 2`, so they take turns. The valid one with the
  higher generation is the volume, unless a newer one is of a version or
  feature this code does not know: then the volume is
  [refused](#versions-and-features).
- **One B+tree** holds everything else: inodes, directory entries,
  extents and short links' targets, sorted by key. It is **copied on
  write**: no block the newest commit uses is ever written, so a commit
  is a new tree whose root the new superblock names.
- **File data is copied on write too**: a block written goes to a new
  place, and its checksum into the extent that points to it.
- **Free space** is a bitmap, kept in two copies that take turns with
  the superblocks. A block freed by a commit is not handed out again
  until that commit is on the medium.
- **A commit** writes the new tree and the free-space map, flushes, and
  writes the superblock. **Recovery** is reading the two superblocks and
  taking the newer valid one: there is no log to replay and no repair.
- **`fsync` is a commit** of everything changed. Every operation is part
  of a commit, and commits are made in order.
- **A version and three kinds of feature flags** from the first image.
  Every file has a **mode, an owner and a group**, with **nanosecond
  times**.

### The volume

| Blocks | What |
| --- | --- |
| 0 | Superblock 0 |
| 1 | Superblock 1 |
| 2 .. | Free-space map 0: its index blocks, then its bitmap blocks |
| after it | Free-space map 1, the same size |
| the rest | Tree nodes and file data, handed out by the map |

A device's block size must divide 4096 (512 to 4096 bytes): the volume
is read and written in whole 4096-byte blocks. [Limits](#limits) has the
sizes.

#### The superblock

4096 bytes, its CRC-32C over the first 4092 in the last 4.

| Offset | Size | Field |
| --- | --- | --- |
| 0 | 8 | Magic: `MyOS-fs` and a NUL |
| 8 | 4 | Version: 1 |
| 12 | 4 | Block size: 4096 |
| 16 | 8 | Compatible features |
| 24 | 8 | Read-only compatible features |
| 32 | 8 | Incompatible features |
| 40 | 8 | Blocks in the volume |
| 48 | 8 | Generation of the commit that wrote it (never 0) |
| 56 | 4 | Its slot: 0 or 1, the block it is in, and `generation % 2` |
| 60 | 1 | The root node's level (at most 7), then 3 bytes of zero |
| 64 | 8 | The root node's block |
| 72 | 4 | The root node's CRC-32C |
| 76 | 4 | Bitmap blocks in each free-space map |
| 80 | 4 | Index blocks in each map, then 4 bytes of zero |
| 88 | 8 | The next inode number to give out |
| 96 | 8 | Inodes in the tree |
| 104 | 8 | Blocks marked used in the map |
| 112 | 16 | The volume's UUID |
| 128 | 16 | The key of the hash of names |
| 144 | 112 | Zero |
| 256 | 4 each | The CRC-32C of each of this slot's index blocks (at most 64 in version 1; room for 959), then zero |
| 4092 | 4 | CRC-32C of bytes 0 to 4091 |

A superblock is valid only if every field is:

- the magic and the checksum are right, the version and block size
  known, and no incompatible feature unknown;
- the volume fits on the device, and the layout fields are what its size
  gives;
- the slot and the generation's parity are the block it was read from (a
  superblock written to the wrong place is refused);
- the root is inside the handed-out blocks, and the counts are possible;
- every byte not used is zero, so that a later version can use them.

#### The free-space map

A bitmap block is 4096 bytes of bits: bit `i % 8` of byte `i / 8` of
bitmap block `n` is block `n * 32768 + i`, set when the block is used.
The superblocks and both maps are marked used; nothing past the last
block is marked.

An index block holds the CRC-32C of up to 1018 bitmap blocks, after a
header of 24 bytes:

| Offset | Size | Field |
| --- | --- | --- |
| 0 | 4 | Magic: `INDX` |
| 4 | 4 | Which map: 0 or 1 |
| 8 | 4 | Its number in the map |
| 12 | 4 | Zero |
| 16 | 8 | Generation of the commit that wrote it |
| 24 | 4 each | The CRC-32C of each bitmap block it covers, then zero |

The superblock holds the CRC-32C of each index block. So the map is
checked from the superblock down like the tree, and 64 index blocks
cover 64 × 1018 × 32768 blocks (about 8 TiB).

A mounted volume holds both maps whole in memory, read at mount: two
bitmaps of a bit per block, 2 × 3.2 MiB for 100 GiB.

Map `r` belongs to superblock `r`. The commit of generation `g` brings
map `g % 2` up to date before it writes superblock `g % 2`: only the
bitmap blocks changed since that map was last written (two commits
before, as a rule), and the index blocks over them. A map whose state is
not known (the other one, after a volume is opened or made) is written
whole once. While superblock `g - 1` is the newest, map `(g - 1) % 2` is
never written, so the newest commit's map is always whole.

#### The tree

One B+tree of items, each with a key and a value. A key is the inode
number (8 bytes), the kind (1 byte) and an offset (8 bytes), compared in
that order, so all of one inode's items are together.

| Kind | Number | Key's offset | Value |
| --- | --- | --- | --- |
| Inode | 1 | 0 | The inode (104 bytes) |
| Directory entry | 2 | The name's position ([Directories](#directories)) | The inode named, its type, the name |
| Extent | 3 | The file block it starts at | Where it is, its length, a checksum per block |
| Orphan | 4 | The orphan's inode number (the key's inode number is 0) | Nothing |
| Link target | 5 | 0 | A symbolic link's target, 1 to 255 bytes ([File data](#file-data)) |

A node is one block:

| Offset | Size | Field |
| --- | --- | --- |
| 0 | 4 | Magic: `MYND` |
| 4 | 1 | Level: 0 for a leaf |
| 5 | 1 | Zero |
| 6 | 2 | Number of items or children |
| 8 | 8 | Generation of the commit that wrote it (never 0) |
| 16 | 8 | Its own block number |
| 24 | 8 | Zero |
| 32 | 4064 | A leaf: item headers of 21 bytes each (the key, the value's offset in the block and its size), and the values packed from the end of the block down, in the items' order, nothing between them. An internal node: entries of 29 bytes each (a key, the child's block, the child's CRC-32C), at most 140 |

An internal node's entry `i` holds a key `k_i` and its child, all of
whose keys lie in `[k_i, k_{i+1})` (the last up to the node's own upper
bound). Keys are strictly increasing in every node.

A node read must have the checksum its parent holds for it, the level
its parent says, its own block number, a generation no later than the
superblock's, keys in order and inside the range its parent gives it,
and its values laid out exactly as above. Every node but the root holds
at least one item or child, and an internal root at least two. A tree is
at most eight levels deep (a root of level 7), which bounds every walk
down it.

The tree is changed in memory. A node changed becomes dirty, its old
block is freed (for the next commit), and it gets a new block when the
commit writes it. A leaf over 4064 bytes of items, or an internal node
over 140 children, splits in two. A node left under a quarter full is
merged with a neighbour when both fit in one, and a root with one child
gives way to it. No item is more than a quarter of a node, so a split
always gives two halves that fit.

#### Inodes

| Offset | Size | Field |
| --- | --- | --- |
| 0 | 4 | Mode: the type (`S_IFMT`, Linux's values) and the permission, set-id and sticky bits |
| 4 | 4 | Owner |
| 8 | 4 | Group |
| 12 | 4 | Links (0 only for a file on the orphan list) |
| 16 | 8 | Size in bytes |
| 24 | 8 | Data blocks it holds (its extents' lengths added up); 0 for a link whose target is in the tree |
| 32 | 8 × 4 | Seconds of the access, modification, change and birth times (signed, since 1970) |
| 64 | 4 × 4 | Their nanoseconds (below 10^9) |
| 80 | 8 | Device number, for a character or block device |
| 88 | 8 | A directory's parent (the root's is itself); 0 for anything else |
| 96 | 4 | Flags: bit 0 *opaque*, for a directory only; any other bit set is damage |
| 100 | 4 | Zero |

Types: file, directory, symbolic link, FIFO, character and block device,
socket. Inode numbers start at 1 (the root) and are given out in order
from the superblock's counter. One is never given out twice, so 64 bits
never run out.

A directory's link count is 2 and its subdirectories (what `find` relies
on). Its size is its number of entries, whiteouts among them, so `rmdir`
knows it is empty without looking.

#### Directories

An entry's value:

| Offset | Size | Field |
| --- | --- | --- |
| 0 | 8 | The inode it names (0 for a whiteout) |
| 8 | 1 | The type as `d_type` has it |
| 9 | 1 | The name's length |
| 10 | 1 to 255 | The name: anything but a slash or a NUL, never `.` or `..` (those are the kernel's to make) |

Its position, the key's offset, is the top 47 bits of SipHash-2-4 of the
name under the volume's key, shifted up 15 bits, plus the first of the
32768 slots below that is free when the entry is made. So:

- a lookup hashes the name and reads the entries in its 32768 positions
  (in practice one), comparing names;
- a listing is the entries in the order of their positions, and a
  position (plus one) is the `readdir` cookie: below 2^62, and stable
  while others come and go, as `telldir` wants;
- whoever picks names cannot pick ones that collide, because the key is
  the volume's, and the 47 bits make collisions rare without picking.

In the kernel a listing reads a batch of entries in one pass over the
tree's leaves (`readDirEach`, `Tree.scan`) into a stage under the tree's
lock, and hands them to `getdents64` once it let go of the lock
(`vfs.listGathered`).

#### Whiteouts, opaque directories and files with no name

For a filesystem laid over others
([part three](#part-three-the-state-volume-over-the-image)), myfs keeps
in its own format what Linux's overlayfs keeps in extended attributes
and character devices 0/0, which myfs does not have:

- A **whiteout** is a directory entry of the type `DT_WHT` (14) with
  inode 0: the name is taken away from the layers below. It is an entry
  like any other (it counts in its directory's size, and has its
  position), so a directory that holds whiteouts is not empty to
  `rmdir`.
- An **opaque** directory has bit 0 of its inode's flags: the layers
  below are not looked into under it.
- A **file with no name** is made on the orphan list (its link count 0),
  written, and linked into place later. A crash before then frees it, as
  it frees any orphan.

The first two are under the incompatible feature `INCOMPAT_WHITEOUTS`,
set in the commit that writes the first of either.

`Volume`'s operations for them (`whiteout`, `rmdirWhiteout`,
`renameWhiteout`, `mkdirOpaque`, `createUnnamed` and `linkUnnamed` in
`volume.zig`, each with what it does in its comment) are each one
operation of myfs's: it checks everything and reserves room for the most
it can need first, then changes the transaction, and is whole or not
there after a crash. A directory that holds whiteouts only counts as
empty to them, and its whiteouts go with it. `link` refuses a file with
no name: only `linkUnnamed` names one.

What the ordinary operations do with a whiteout:

- `lookup` and listings give it as a character device with inode 0
  (`whiteout` set in what they return); a path through it is
  `NotDirectory`.
- `unlink` removes it.
- `create`, `mkdir`, `symlink`, `link` and `rename` onto it replace it,
  the directory's size unchanged. A `mkdir` over one is not opaque: the
  overlay asks for that with `mkdirOpaque`.
- A whiteout can be renamed.

In the kernel, `myfsfs.zig` offers them to the overlay as `vfs.Fs`'s
`whiteout`, `rename_whiteout`, `rmdir_whiteout`, `mkdir_opaque`,
`create_unnamed` and `link_unnamed` (null for every other filesystem).
With them go `mkdir_as` and `symlink_as`: a directory or link made with
a mode, owner and times given, its directory's times left as they were,
which is what the overlay copies up. `link_unnamed` waits at the same
gate as a rename, so the file's pages are written back into the volume
first and a crash never leaves the name on a file without its data.

#### File data

A file's data is in extents: runs of blocks contiguous both in the file
and on the device, at most 64 blocks (256 KiB) long.

| Offset | Size | Field |
| --- | --- | --- |
| 0 | 8 | The first device block |
| 8 | 4 | The length in blocks |
| 12 | 4 | Flags: none in version 1 |
| 16 | 4 each | The CRC-32C of each block |

A block the file does not have (a hole, or anything after its last
extent) reads as zeroes, so a sparse file costs only the blocks it has.
No extent holds a block past the file's size, and in the last block the
bytes past the size are zero, so growing the file again shows zeroes.

Every write goes to a new block. A whole block is just written; a
partial one is read (checked), changed and written. The block replaces
the old one in its extent (which is cut in up to two around it, its old
block freed), and joins the extent before it if it follows that one on
the device too. A file written in order gets extents of 64 blocks, from
a next-fit allocator.

A symbolic link's target is 1 to 4095 bytes, no NUL.

- One of up to 255 bytes is kept in the tree, in an item of its own
  (kind 5, offset 0, the value the target and nothing else) that sorts
  right after the link's inode. The leaf that was read for the inode has
  the target too (or the next leaf, where a leaf ends between the two),
  so `readlink` reads nothing more. Such a link holds no block: its
  inode's block count is 0, which is how the two kinds are told apart.
  The item goes with the link's last name, as a file's extents do.
- A longer target is the link's data, in one block, as a file's is.

The limit is 255, the longest name, so that the item is no larger than
the largest directory entry (ext4 keeps a target of up to 59 bytes in
the inode). Targets in the tree are under the incompatible feature
`INCOMPAT_INLINE_LINKS`. A volume without the feature has every target
in a block; it is read and written as it is, its links stay where they
are, and the first short link made on it sets the feature.

Small files are not kept inside the tree: each has a block of its own.

A block written joins the extent before it only. A file written
backwards gets an extent a block.

### Committing and recovering

The commit of generation `g`:

1. write every dirty tree node to a block the newest commit does not
   use, children before parents, each parent holding its children's new
   blocks and checksums;
2. bring free-space map `g % 2` up to date (bitmap blocks, then index
   blocks);
3. **flush**;
4. write superblock `g % 2`: the new root and its checksum, the map's
   index checksums, the counts, its own checksum;
5. **flush**.

Where the device writes with Force Unit Access (NVMe's FUA bit: a write
that completes only once it is on the medium, past the device's write
cache), steps 4 and 5 are one write: the superblock with FUA
(`Device.writeFua`; through the page cache, `syncDurable`). The flush of
step 5 had only the superblock to put on the medium, and FUA puts it
there as the flush would. It saves one wait for the device's cache, and
is what Linux's filesystems do with their last block (`REQ_FUA`: jbd2's
commit block, btrfs's superblock). A device without it gets the write
and the flush. The format is the same: a disk written either way is read
by both. What an `fsync` that commits costs is `native_fsync_append`
in [development](development.md#where-things-stand).

File data is written before the commit, always to blocks that no commit
on the medium uses. In the kernel that is when a file's pages in the
page cache are written back: every commit writes every file's pages back
into the volume first, so that it has everything written before it
([What `write` returning means](#what-write-returning-means)). The pages
of a file written together then get blocks together.

Until step 4 is on the medium, the newest valid superblock is `g - 1`'s,
and nothing it reaches has been written over: a block that tree `g - 1`
uses is not handed out while it is the newest. A superblock torn by a
crash fails its checksum and is not valid. After step 4, `g` is the
volume. So a crash anywhere leaves the last commit, or the one being
made if its superblock got there whole, and never anything in between.

Opening reads both superblocks and takes the valid one with the higher
generation, then its free-space map (every checksum checked) and the
root directory. If the newest valid superblock's tree or map is damaged,
the volume is refused as damaged: the older commit is not tried in its
place, since its blocks may already be in use again.

#### Changes while a commit flushes

Once steps 1 and 2 are done, the commit has nothing left to do with the
tree in memory: steps 3 to 5 are the device's. So changes are let in
then (`Volume.commitBegin`, `commitFlush`, `commitEnd`). They are the
next transaction's, and only the writing of the tree and the map is
between two changes, not the waits for the device. What keeps that
whole:

- The nodes the commit wrote stay in memory, clean, with their new
  blocks. A change after it copies them again, as any change after a
  commit does, and their blocks are freed for the next commit.
- The blocks the commit uses are not handed out until it is on the
  medium. Its map's bitmap blocks are added to the map of the newest
  commit on the medium (`Space.pin`), so a block is handed out only if
  neither commit uses it. When the commit is there, that map is its own
  (`Space.landed`, from copies of the bitmap blocks it changed, since
  the map in memory has gone on meanwhile).
- The inodes it has stay marked as changed until it is on the medium,
  and those changed meanwhile are the next commit's: two sets.
- The next commit begins only after this one is on the medium.

The writes of a change let in (a file's data) are to blocks no commit on
the medium or on its way there uses, so they may reach the medium
before, between or after the commit's, as the data written before a
commit may. If the memory for the copies of the bitmap blocks cannot be
had, nothing is let in.

#### The orphan list

A file whose last name goes while it is open is not removed (the caller
says which inodes are open: `Volume.keep_open`). Its link count becomes
0 and an item of kind 4 (orphan) is put at key (0, 4, its inode number),
with no value. Inode number 0 is never an inode, so the whole list sorts
before everything else and is found by one search. When the file is
closed for the last time, `releaseOrphan` removes it, its data and its
item. A directory is never an orphan.

Opening a volume read-write frees every file on the list (what a crash
left there: none of them can be open now) and commits that, so a crash
while a nameless file is open leaks nothing. A volume opened read-only
keeps the list as it is.

In the kernel the mount does not free them on its own stack. `myfsfs`
opens the volume with `keep_orphans`, and if the list has anything it
asks the committer, which frees them one at a time on its own stack
(`Volume.nextOrphan`, `releaseOrphan`) and commits, while the mount
waits for it. Freeing a file merges nodes of the tree, which reads their
neighbours, and that is too deep below `mount`. An orphan that cannot be
freed is logged and left on the list for the next mount. Without a
committer (a volume mounted before the threads run) they are freed in
place. The host's tools open without the option and free them in
`Volume.open`.

#### Room, and what fails

An operation first checks everything that can make it fail: the names,
what exists, and room for the most blocks it can need.

- Changing one item can dirty a path from the root and split a node at
  each level, so it needs at most `2 × height + 2` blocks at the commit.
- Removing a range of items needs at most the clean nodes whose ranges
  meet it, and one neighbour per level on each side.
- Operations that do not remove anything also leave a slack of 1/64 of
  the volume free (16 blocks at least, 8192 at most), so that on a full
  volume removing files still works.

So a full volume gives `NoSpace` before anything is changed, and stays
whole.

If something still fails while the transaction is being changed (the
device, damage found on the way, memory), the transaction is no longer
known to be whole. The volume refuses everything after that
(`error.Failed`), and opening it again gives the last commit. A failed
commit does the same: the error sticks
([What happens when the disk fails](#what-happens-when-the-disk-fails)).

#### `fsync`

`fsync` of one file is a whole commit: the dirty tree nodes, the bitmap
blocks changed and their index blocks, a superblock, and the flushes.
For one small file written that is a handful of blocks. With much else
dirty it is all of it, and every file's pages written and not yet in the
volume are written back into it first.

A log (btrfs's log tree, ZFS's intent log) would make it cheaper, but
would have to keep the promise that a `rename` is never on the medium
before the writes before it, which whole commits keep for free, and it
is a second recovery path to get right. Version 1 has none.

An `fsync` of a file the last commit has as it is commits nothing. The
volume keeps a bit for each inode changed since the last commit, at a
hash of its number (`Volume.changedSince`, 4096 bits; a bit two inodes
share costs a commit, never misses one), and the kernel looks for pages
of the file not yet written back. `dpkg` syncs every file it unpacks,
one after another with a rename between, and the first commit has them
all.

Commits are made one at a time (`commit_lock`), and changes go on while
one flushes, into the next. Every `fsync`, `syncfs` and `sync` notes the
generation of the next commit to begin once its pages are written into
the volume (`Volume.nextGeneration`), and when it has `commit_lock`,
commits only if the volume's last commit is older than that. So with
several programs each appending to a file of its own and syncing it,
those that came while a commit flushed wait for it, one of them makes
the next commit for all, and the rest find their writes in it, with
changes made since left for the next. With four such programs an
`fsync` takes about the time of two commits (the one in flight when it
came, and the next), not of four.

### Versions and features

The version is 1, and a different one is refused. Changes come as
feature flags, three 64-bit words, as ext4 has them:

| Word | An unknown bit means |
| --- | --- |
| Incompatible | This code must not open the volume |
| Read-only compatible | It may open the volume only to read |
| Compatible | It may ignore the bit |

**A volume of a newer format is refused.** A superblock whose checksum
is right but whose version, block size or incompatible features this
code does not know is one this code may not open. What happens then
depends on its generation:

- Above that of the valid superblock (or with no valid one): the volume
  is refused, for reading too. A newer MyOS wrote it, it is the volume's
  state, and the one before it may already be written over. The kernel's
  mount fails with `EINVAL` and logs what it does not know (the version,
  the block size, the feature bits). `fsck-myfs` says the same, checks
  nothing, and exits with 4.
- Older than the valid one: it is passed over, as a damaged one is.

A superblock whose checksum is wrong is damage, and the other is used.

The commit that sets an incompatible feature for the first time is
followed at once by a second commit of the same state, so that both
superblocks have the feature and code that does not know it finds no
superblock it may open (in `Volume.commit`, and in the kernel's
committer).

Version 1 defines three features:

| Kind | Bit | Name | What |
| --- | --- | --- | --- |
| Read-only compatible | 0 | `RO_COMPAT_ORPHANS` | The volume may have an orphan list. Code that does not know it can read the volume (an orphan is an inode nothing names) but must not write it: it would neither free the orphans nor keep the list right. Set on every volume made, and on an older one when its first orphan is listed. |
| Incompatible | 0 | `INCOMPAT_WHITEOUTS` | The volume may have whiteouts and opaque directories. Code that does not know them would take a whiteout's entry for damage, or show the layers below an opaque directory. Set in the commit that writes the first of either, never on a volume made. |
| Incompatible | 1 | `INCOMPAT_INLINE_LINKS` | The volume may have links whose targets are in the tree and which hold no block. Code that does not know them would find a link without its data and an item of a kind it takes for damage. Set in the commit that writes the first such link, never on a volume made. |

None of the following is in version 1. What the format leaves room
for:

- **Small files in the tree**, as links' targets are: a new item kind,
  under an incompatible flag.
- **A log for `fsync`**: a log root in the superblock's zero bytes,
  under an incompatible flag.
- **Snapshots**: a tree of roots, each a tree like today's, with the
  superblock naming the tree of roots; under an incompatible flag, and
  offered through an interface of MyOS's own, not used for system
  updates.
- **Clones** (`FICLONE`) and shared extents: reference counts on
  extents, a new item kind and an incompatible flag.
- **Compression**: an extent flag, which version 1 refuses (its flags
  must be 0), under an incompatible flag.
- **Volumes over 8 TiB**: more index checksums in the superblock, which
  has room for 959.

### Limits

| What | Limit |
| --- | --- |
| Block | 4096 bytes; a device's blocks 512 to 4096 bytes |
| Volume | 16 blocks to 64 × 1018 × 32768 blocks (about 8 TiB); `mkfs-myfs` makes up to 1 TiB |
| File | 2^63 − 1 bytes (Linux's `MAX_LFS_FILESIZE`), sparse |
| Extent | 64 blocks (256 KiB) |
| Name | 255 bytes |
| Symbolic link target | 4095 bytes; up to 255 in the tree, longer in a block |
| Hard links | 65000 (ext4's `EXT4_LINK_MAX`) |
| Entries in a directory | As many as the volume holds (32768 with the same 47-bit hash) |
| Inodes | 2^63 − 1 numbers, none given out twice |
| Tree | 8 levels: 140^7 leaves, more than any volume has |
| Times | Seconds as a signed 64-bit number, and nanoseconds |

### The tools: `mkfs-myfs` and `fsck-myfs`

Both are built by `zig build` with the kernel's own myfs code, and take
`--offset` and `--length` for a partition of an image and `--block-size`
for the device's block size (512 by default).

```
zig-out/bin/mkfs-myfs --size 64M --from rootfs/ disk.img
zig-out/bin/mkfs-myfs --offset 1M --length 16M disk.img
zig-out/bin/fsck-myfs disk.img
```

**`mkfs-myfs`** makes a volume with an empty root directory, or one
filled from a directory (`--from`): files, directories and symbolic
links with their permission bits, owned by root; anything else is
skipped and said. It makes the same bytes for the same command line: the
UUID and the hash key come from the size and `--seed`, every file's time
is `--time`, and files are added in the order of their names. `--size`
makes the image, and `--base` makes it as a copy of another image first.

**`fsck-myfs`** checks a volume whole, read-only, with
`src/kernel/fs/myfs/check.zig`, and goes on after damage to find more.
It checks every structure and every rule of the format in part two, from
the superblocks down: the list is the comment at the top of `check.zig`,
and each kind of damage is a `Problem` there with a message of its own,
said once with how often it was found and its first case. Nothing is
repaired: there is no repairing `fsck` for myfs.

| Exit status | Meaning |
| --- | --- |
| 0 | The volume is whole |
| 1 | Damage was found |
| 2 | A command line that is not one |
| 3 | The image cannot be read |
| 4 | The newest superblock is of a version, block size or incompatible feature this checker does not know: not checked |

It also says how many whiteouts, opaque directories and links with their
targets in the tree a volume has, when it has any.

## Part three: the state volume over the image

When the system boots from its disk, its myfs state volume lies over the
whole tree, as Linux's overlayfs lays an upper directory over lower
ones. `dpkg` and `apt` write Debian's tree to the state volume, and the
image stays read-only. The code is `src/kernel/fs/overlay.zig`, whose
comment at the top says how each part works; this is what it comes to.

**Layers.** The overlay is a filesystem of its own: a `vfs.Fs` over an
ordered list of up to 4 layers. The top one is written to (myfs), the
rest are only read (EROFS, or the initrd's archive). `fs/sysdisk.zig`
mounts one at `/`, over the state volume and the image, so `/var`,
`/home`, `/root`, `/etc` and `/usr` are parts of one union. Where the
volume names a userland (Debian's), the top layer is that userland's
tree on the volume, `/var/lib/myos/userlands/<name>`, a directory as a
filesystem of its own (`fs/subtree.zig`), and the volume's `/root` and
`/home` are mounted over it ([architecture](architecture.md#boot)).

**What a path means.** A path is the same path in every layer, walked a
name at a time over the layers that still apply:

- the top layer is asked first, and what it has is the answer;
- a whiteout there is nothing, with no layer below asked;
- a layer stops applying where a layer above has a whiteout or something
  that is no directory at that name;
- every layer below stops applying under an opaque directory;
- under a directory that several layers have, their entries are merged.

Where both the state and the image have a name, the state's is seen, for
ever: a new image does not bring back what was removed or changed.

**Changes** go to the top layer, one at a time. Whatever touches both
layers is one operation of myfs's, whole or not there after a crash
([its operations](#whiteouts-opaque-directories-and-files-with-no-name)):

| The change | What the state gets |
| --- | --- |
| A name the image has is taken away (`unlink`, `rmdir`, the old name of a `rename`) | A whiteout in its place |
| A directory is made where one of the image's was removed | An opaque directory |
| Something is made, removed or renamed in a directory only the image has | That directory, and those above it the state lacks, each made with the image's mode, owner and times (one operation a directory) |
| A directory or symbolic link of the image is given a mode, an owner or times, or a link is renamed | A copy with the image's metadata, and a link's target |
| A file of the image is opened for writing, truncated, given a mode, an owner or times, linked to, or renamed | A copy of the file ([below](#files-copied-up)) |

A name only the state has goes as on myfs, with no whiteout. A directory
is empty, for `rmdir`, when no layer that applies has a name in it that
is not taken away.

**`rename` of a directory** the image has, or has a part of, fails with
`EXDEV`, as overlayfs's does by default (`mv` copies and removes). So
does a directory of the state's alone renamed over a name the image has,
which would have to become opaque in the same step. Nothing kept on the
state points into the image, so a new image cannot break it.

### Files copied up

The file's data, mode, owner and times are copied into a file with no
name (on the orphan list, so a crash frees it), 64 KiB at a time, its
times set after the data. Then one operation of myfs's names it, over a
whiteout if one is there. So only a whole copy is ever named, after a
crash at any point too.

- Opened with `O_TRUNC`, or truncated to 0, only the metadata is copied.
- A rename to a name the state has nothing at is the copy and the rename
  in one: the copy is named at the new name and a whiteout put at the
  old.
- A rename over a file of the state's is two operations: the copy is
  named in place first, and renamed after. The first leaves the file
  where it was.

The VFS asks for the copy before a change (`vfs.prepareWrite`,
`Fs.copy_up`). The overlay marks a file of a lower layer in what it
answers, and the cache of names keeps the mark, so a walk says whether a
file is the image's at no cost.

A file of the image open when it is copied up is followed by its
descriptor, as on Linux since 4.19: reads, `stat` and `fsync` go to the
copy from then on, and `fchmod`, `fchown` and `futimens` through the
descriptor copy the file first. A mapping stays on the file it was made
on, as on Linux. Two names the image gives one file are one open file to
the overlay: a descriptor opened by either follows the first copy-up of
either.

### Listings and numbers

A listing gives the state's entries first, without whiteouts, then each
lower layer's, without the names a layer above has. The position
(`telldir`) says which layer and where in it, so a listing keeps nothing
between calls and a position stays good. A lower layer's own position
must fit in 56 bits: EROFS's does, myfs's does not, so a myfs volume
cannot be a layer below the top (its listing would end early).

The overlay is one device to `stat`, and its inode numbers are Linux's
overlayfs's with `xino`: the state's as they are, a lower layer's with
the layer's index in their top byte. So a file of the image and one of
the state never have the same device and inode, which `tar`, `cp -a`,
`du` and the dynamic loader would take for one file.

- A file's inode number changes when it is copied up, as Linux's does
  across two filesystems: the copy is the state's file.
- A directory keeps the image's number. One merged over the layers has
  the topmost lower layer's number and a link count of 1, as overlayfs
  gives one.
- A listing's entries have the numbers `stat` gives.
- `statfs` gives the state's numbers (what can still be written) with
  overlayfs's type, `0x794c7630`.

How mounts get their device numbers, and files in memory their inode
numbers, is in [architecture](architecture.md#subsystems).

## Sources

- littlefs `DESIGN.md` and `SPEC.md` (github.com/littlefs-project/littlefs).
- The btrfs on-disk format and checksumming documentation
  (btrfs.readthedocs.io), and Linux's `fs/btrfs/transaction.c`,
  `disk-io.c`, `dir-item.h`.
- The bcachefs Principles of Operation, and
  `fs/bcachefs/bcachefs_format.h`, `dirent_format.h`.
- The ZFS On-Disk Specification, and OpenZFS `include/sys/spa.h`,
  `txg.h`, `module/zfs/metaslab.c`, `vdev_label.c`.
- The Apple File System Reference (2020).
- The ext4 superblock documentation
  (docs.kernel.org/filesystems/ext4/super.html).
- Pillai et al., "All File Systems Are Not Created Equal: On the
  Complexity of Crafting Crash-Consistent Applications" (OSDI 2014), for
  the crash replay.
