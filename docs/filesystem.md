# myfs: MyOS's own filesystem

The format of the disk MyOS keeps its files on, and what its code
promises. Decided in [design-beyond-linux.md](design-beyond-linux.md#4-storage)
(decision 3): a copy-on-write format of MyOS's own, with its tools, that
MyOS is not stuck with. Its name is **myfs**.

**Status: the format, its code and its tools, tested on the host, and
mounted by the kernel.** The code is `src/kernel/fs/myfs/`, with no
dependencies but `std` and the block layer's `Device`; the tools are
`tools/mkfs-myfs` and `tools/fsck-myfs`. The kernel mounts a volume
through the VFS (`mount(2)`, type `"myfs"`) in `src/kernel/fs/myfsfs.zig`,
the only file of the kernel that imports it (as the module `myfs`), on
the page cache; what that promises a program is
[persistence.md](persistence.md).
The code is the format: `format.zig` holds every layout, and where this
page and that file differ, the file is right and this page is to be fixed.

## In one page

- Blocks of **4096 bytes**. Everything is **little-endian**. Every block is
  checked with **CRC-32C**, and the checksum of every block but a
  superblock is kept **in what points to it**, not in the block itself.
- **Two superblocks**, in blocks 0 and 1. The commit of generation `g`
  writes superblock `g % 2`, so they take turns; the valid one with the
  higher generation is the volume, unless a newer one is of a version or
  feature this code does not know: then the volume is refused.
- **One B+tree** holds everything else: inodes, directory entries,
  extents and short links' targets, sorted by key. It is **copied on write**: no block the newest
  commit uses is ever written, so a commit is a new tree whose root the new
  superblock names.
- **File data is copied on write too**: a block written goes to a new
  place, and its checksum into the extent that points to it.
- **Free space** is a bitmap, kept in two copies that take turns with the
  superblocks. A block freed by a commit is not handed out again until that
  commit is on the medium.
- **A commit** writes the new tree and the free-space map, flushes,
  writes the superblock, and flushes (or, where the device has it,
  writes the superblock with Force Unit Access instead of the second
  flush). **Recovery** is reading the two
  superblocks and taking the newer valid one (and freeing what a crash
  left on the orphan list): there is no log to replay and no repair.
- **`fsync` is a commit** of everything changed. Every operation is part
  of a commit, and commits are made in order, so a `rename` is always on
  the medium after the writes made before it.
- **A version and three kinds of feature flags** from the first image, and
  every file has a **mode, an owner and a group**, with **nanosecond
  times**.

## What was learned from whom

Read for this design (the sources are at the end):

- **ZFS** keeps the checksum of a block in the block pointer of its parent
  (`blkptr_t`), with the transaction group the block was born in, so the
  tree is a Merkle tree: a block cannot be torn, stale or misdirected
  without its parent noticing. myfs does the same for tree nodes, the
  free-space map and data. ZFS also does not hand out a freed block until
  two transaction groups later (its deferred frees); myfs waits until the
  commit that freed it is on the medium. Its uberblocks sit in a ring in
  each label and the newest valid one wins, which is myfs's recovery with a
  ring of two.
- **btrfs** keeps the checksum in the node's own header and the child's
  generation in the parent's pointer; its default is CRC-32C. myfs keeps
  the checksum in the parent (as ZFS) and puts the generation, and the
  node's own block number, in the node's header, where the parent's
  checksum covers them. btrfs writes the tree blocks, flushes, then writes
  the superblocks, and unpins freed extents only after that: myfs's commit
  in the same order. btrfs's single key space (an object, a type, an
  offset) for inodes, directory entries and extents in one tree is what
  myfs's tree is; btrfs's inline extents and its log tree for `fsync` are
  what myfs leaves for later (below). btrfs stores names with the same
  hash in one item; myfs gives each its own position instead (as
  bcachefs).
- **bcachefs** keys directory entries by a hash of the name, with linear
  probing for collisions, and uses the hash as the `readdir` cookie; its
  default string hash is SipHash. myfs does the same, with SipHash-2-4 keyed
  per volume. bcachefs also explains why a data checksum is kept with the
  pointer and not with the data: a checksum stored with the data cannot
  tell stale data.
- **littlefs** commits by writing a new copy and switching between two
  blocks by a revision count, which is how myfs's superblocks and free-space
  maps take turns. littlefs's directories are linked lists of metadata
  pairs (a lookup walks the list), which is why myfs takes its commit and not its
  directories.
- **APFS** checksums every object (Fletcher-64 in the object header) and
  finds the newest checkpoint at mount by the largest transaction id with
  a valid checksum; like ext4 and btrfs it has three kinds of feature flags.
- **ext4**'s three kinds of features: an unknown *compatible* one can be
  ignored, an unknown *read-only compatible* one allows reading only, an
  unknown *incompatible* one forbids mounting. myfs's are the same. ext4's
  `EXT4_LINK_MAX` (65000) is myfs's limit on hard links.

## The volume

| Blocks | What |
| --- | --- |
| 0 | Superblock 0 |
| 1 | Superblock 1 |
| 2 .. | Free-space map 0: its index blocks, then its bitmap blocks |
| after it | Free-space map 1, the same size |
| the rest | Tree nodes and file data, handed out by the map |

A device's blocks must divide 4096 (512 to 4096 bytes): the volume is
read and written in whole 4096-byte blocks. A volume is at least 16 blocks
and at most about 8 TiB in version 1 (below).

### The superblock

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

A superblock is valid only if every field is: the magic and checksum, the
version and block size known, no unknown incompatible feature, the volume
on the device, the layout fields what the size gives, the slot and the
generation's parity the block it was read from (a superblock written to
the wrong place is refused), the root inside the handed-out blocks, the
counts possible, and every byte not used zero, so that a later version can
use them.

### The free-space map

A bitmap block is 4096 bytes of bits: bit `i % 8` of byte `i / 8` of
bitmap block `n` is block `n * 32768 + i`, set when the block is used. The
superblocks and both maps are marked used; nothing past the last block is
marked. An index block has a header (`INDX`, its map, its number, a zero
word, the generation that wrote it) and the CRC-32C of up to 1018 bitmap
blocks; the superblock holds the CRC-32C of each index block. So the map is
checked from the superblock down like the tree, and 64 index blocks cover
64 × 1018 × 32768 blocks (about 8 TiB).

Map `r` belongs to superblock `r`. The commit of generation `g` brings map
`g % 2` up to date before it writes superblock `g % 2`: only the bitmap
blocks changed since that map was last written (two commits before, as a
rule), and the index blocks over them. A map whose state is not known (the
other one, after a volume is opened or made) is written whole once. While
superblock `g - 1` is the newest, map `(g - 1) % 2` is never written, so the
newest commit's map is always whole.

### The tree

One B+tree of items, each with a key and a value. A key is the inode
number (8 bytes), the kind (1 byte) and an offset (8 bytes), compared in
that order, so all of one inode's items are together: its inode, then its
directory entries, then its extents, then a link's target.

| Kind | Number | Offset | Value |
| --- | --- | --- | --- |
| Inode | 1 | 0 | The inode (104 bytes) |
| Directory entry | 2 | The name's position (below) | The inode named, its type, the name |
| Extent | 3 | The file block it starts at | Where it is, its length, a checksum per block |
| Orphan | 4 | The orphan's inode number (the key's inode number is 0) | Nothing |
| Link target | 5 | 0 | A symbolic link's target, 1 to 255 bytes ([below](#file-data)) |

A node is one block:

| Offset | Size | Field |
| --- | --- | --- |
| 0 | 4 | Magic: `MYND` |
| 4 | 1 | Level: 0 for a leaf |
| 5 | 1 | Zero |
| 6 | 2 | Number of items or children |
| 8 | 8 | Generation of the commit that wrote it |
| 16 | 8 | Its own block number |
| 24 | 8 | Zero |
| 32 | | A leaf: item headers (key, the value's offset in the block and its size: 21 bytes each), values packed from the end of the block down, in the items' order, nothing between them. An internal node: entries (key, child block, child's CRC-32C: 29 bytes each, at most 140) |

An internal node's entry `i` holds a key `k_i` and its child, all of
whose keys lie in `[k_i, k_{i+1})` (the last up to the node's own upper
bound); keys are strictly increasing in every node. A node read must have
the checksum its parent holds for it, the level its parent says, its own
block number, a generation no later than the superblock's, keys in order
and inside the range its parent gives it, and its values laid out exactly
as above. Every node but the root holds at least one item or child, and an
internal root at least two. A tree is at most eight levels deep (a root of
level 7), which bounds every walk down it; the code's few recursive
functions recurse only that deep.

The tree is changed in memory: a node changed becomes dirty, its old block
is freed (for the next commit), and it gets a new block when the commit
writes it. A leaf over 4064 bytes of items, or an internal node over 140
children, splits in two; a node left under a quarter full is merged with a
neighbour when both fit in one; a root with one child gives way to it.
No item is more than a quarter of a node, so a split always gives two
halves that fit.

### Inodes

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
| 96 | 4 | Flags: bit 0 *opaque*, for a directory only (below); any other bit set is damage |
| 100 | 4 | Zero |

Types: file, directory, symbolic link, FIFO, character and block device,
socket. Inode numbers start at 1 (the root) and are given out in order
from the superblock's counter; one is never given out twice, so 64 bits
never run out. A directory's link count is 2 and its subdirectories (what
`find` relies on), its size is its number of entries, whiteouts among them
(so `rmdir` knows it is empty without looking). A file has at most 65000
links.

### Directories

An entry's value is the inode it names (8 bytes), the type as `d_type`
has it (1 byte), the name's length (1 byte) and the name: 1 to 255 bytes,
anything but a slash or a NUL, never `.` or `..` (those are the kernel's to
make). Its position, the key's offset, is the top 47 bits of
SipHash-2-4 of the name under the volume's key, shifted up 15 bits, plus
the first of the 32768 slots below that is free when the entry is made.
So:

- a lookup hashes the name and reads the entries in its 32768 positions
  (in practice one), comparing names;
- a listing is the entries in the order of their positions, and a
  position (plus one) is the `readdir` cookie: below 2^62, stable while
  others come and go, as `telldir` wants; the kernel reads a batch of
  them in one pass over the tree's leaves (`readDirEach`, `Tree.scan`)
  into a stage under `tree` shared, and hands them to `getdents64`
  once it let go of the lock (`vfs.listGathered`);
- whoever picks names cannot pick ones that collide, because the key is the
  volume's (bcachefs's default name hash is SipHash too), and the 47
  bits make collisions rare without picking.

An entry of the type `DT_WHT` (14) is a *whiteout*: its inode is 0 (any
other is damage), and it names nothing (below).

### Whiteouts, opaque directories and files with no name

For a filesystem laid over others (`fs/overlay.zig`, "The state over the
whole tree" at the end), myfs keeps what Linux's overlayfs keeps in
extended attributes and character devices 0/0, which myfs does not
have, in its own format:

- A **whiteout** is a directory entry of the type `DT_WHT` with inode 0:
  the name is taken away from the layers below. It is an entry like any
  other (it counts in its directory's size, and has its position), so a
  directory that holds whiteouts is not empty to `rmdir`.
- An **opaque** directory has bit 0 of its inode's flags: the layers below
  are not looked into under it.
- A **file with no name** is made on the orphan list (its link count 0),
  written, and linked into place later; a crash before then frees it, as
  it frees any orphan.

The first two are under the incompatible feature `INCOMPAT_WHITEOUTS`,
set in the commit that writes the first of either (not on a volume made,
so that a volume without them opens with code that does not know the
feature).

`Volume`'s operations for them, each one of myfs's operations (it checks
everything and reserves room for the most it can need first, then changes
the transaction; whole or not there after a crash):

| Operation | What |
| --- | --- |
| `whiteout(dir, name)` | A whiteout at the name, in place of what was there: a file or a link (its last name gone, it goes onto the orphan list if open), an empty directory, or a directory that holds whiteouts only (they go with it). Over a whiteout, nothing changes. |
| `rmdirWhiteout(dir, name)` | `rmdir`, a whiteout left in its place; a directory that holds whiteouts only counts as empty. |
| `renameWhiteout(old_dir, old, new_dir, new)` | `rename` (over what is at `new`, as `rename` replaces), a whiteout left at `old`: Linux's `RENAME_WHITEOUT`. |
| `mkdirOpaque(dir, name, ...)` | A directory with the opaque flag, where nothing is or over a whiteout. |
| `createUnnamed(mode, uid, gid)` | A file with no name, on the orphan list. |
| `linkUnnamed(ino, dir, name, .{ .whiteout_at })` | That file named (where nothing is, or over a whiteout) and off the orphan list, and with `whiteout_at` a whiteout put at a second name in the same operation (by `whiteout`'s rules; not the same name, nor the directory linked into). Only a file made by `createUnnamed` can be: `link` refuses a file with no name. |

The ordinary operations and a whiteout: `lookup` and listings give it as
a character device with inode 0 (`whiteout` set in what they return), and
`stat` of inode 0 is `NotFound`; a path through it is `NotDirectory`.
`unlink` removes it; `create`, `mkdir`, `symlink`, `link` and `rename`
onto it replace it (the directory's size unchanged), and a whiteout can be
renamed. A `mkdir` over one is not opaque: the overlay asks for that with
`mkdirOpaque`.

In the kernel, `myfsfs.zig` offers them as `vfs.Fs`'s `whiteout`,
`rename_whiteout`, `rmdir_whiteout`, `mkdir_opaque`, `create_unnamed`
and `link_unnamed` (null for every other filesystem), for the overlay to
call, and `mkdir_as` and `symlink_as`: a directory or link made with a
mode, owner and times given, its directory's times left as they were
(what the overlay copies up), and `set_times`, a file's, directory's or
link's times by path (`utimensat`, which the VFS calls too); nothing in
the VFS calls the others. Its `what` says a whiteout is a
`.other` (a device: no node, not listed by the VFS) with `whiteout` set,
and an opaque directory a directory with `opaque_dir` set. The file of
`create_unnamed` is an orphan's node, freed by its last release unless
`link_unnamed` named it, which waits at the same gate as a rename (the
file's pages written back into the volume first, so a crash never leaves
the name on a file without its data).

### File data

A file's data is in extents: runs of blocks contiguous both in the file
and on the device, at most 64 blocks (256 KiB) long. The value is the first
device block (8 bytes), the length (4), flags (4: none in version 1) and
the CRC-32C of each block (4 each). A block the file does not have (a hole,
or anything after its last extent) reads as zeroes, so a sparse file costs
only the blocks it has; no extent holds a block past the file's size, and
in the last block the bytes past the size are zero (so growing the file
again shows zeroes).

Every write goes to a new block. A whole block is just written; a partial
one is read (checked), changed and written. The block replaces the old one
in its extent (which is cut in up to two around it, its old block freed),
and joins the extent before it if it follows that one on the device too:
a file written in order gets extents of 64 blocks, from a next-fit
allocator.

A symbolic link's target is 1 to 4095 bytes, no NUL. One of up to 255
bytes is kept in the tree, in an item of its own (kind 5, offset 0, the
value the target and nothing else) that sorts right after the link's
inode: the leaf that was read for the inode has the target too (or, where
a leaf ends between the two, the next one does), so `readlink` reads
nothing more. Such a link holds no block: its inode's block count is 0,
which is how a link with its target in the tree is told from one with its
target in a block (a target is never empty, so a link in a block holds
one). The item goes with the link's last name, as a file's extents do. A
longer target is the link's data, in one block, as a file's is. 255, the
longest name, so that the item is no larger than the largest directory
entry and a leaf holds no fewer items than it could before; ext4 keeps a
target of up to 59 bytes in the inode.

Targets in the tree are under the incompatible feature
`INCOMPAT_INLINE_LINKS` ([below](#versions-and-features)). A volume from
before it has every target in a block; it is read and written as it is,
its links stay where they are, and the first short link made on it sets
the feature. Small files are not kept inside the tree.

## Committing and recovering

The commit of generation `g`:

1. write every dirty tree node to a block the newest commit does not use,
   children before parents, each parent holding its children's new blocks
   and checksums;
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
step 5 had only the superblock to put on the medium, since nothing else
is written after step 3, and FUA puts it there as the flush would; a
crash before the write completes finds the superblock there, torn or
not there, as before. A device without it gets the write and the flush.
What this saves is one wait for the device's cache: an `fsync` of a
little appended was a write of the data and the tree, a flush, the
superblock, a flush (1.14 ms in QEMU over NVMe), and is now the same
with the last two one request (0.72 ms, where ext4's is 0.67-0.74 ms:
it journals, flushes and writes its commit block with FUA). It is what
Linux's file systems do with their last block (`REQ_FUA`: jbd2's commit
block, btrfs's superblock). The format is the same: a disk written
either way is read by both.

File data is written as it comes, before the commit, always to blocks
that no commit on the medium uses. (In the kernel, "as it comes" is when
a file's pages in the page cache are written back: a `write` goes into
the pages only, and every commit writes every file's pages back into the
volume first, so that it has everything written before it: delayed
allocation, `myfsfs.zig` and [persistence](persistence.md). The pages of
a file written together then get blocks together, where writes of two
files in turns gave each every other block.) Until step 4 is on the medium, the
newest valid superblock is `g - 1`'s, and nothing it reaches has been
written over: a block that tree `g - 1` uses is not handed out while it is
the newest. A superblock torn by a crash fails its checksum and is not
valid. After step 4, `g` is the volume. So a crash anywhere leaves the
last commit, or the one being made if its superblock got there whole, and
never anything in between.

**Changes while a commit flushes.** Once steps 1 and 2 are done, the
commit has nothing left to do with the tree in memory: steps 3 to 5 are
the device's. So changes are let in then (`Volume.commitBegin`,
`commitFlush`, `commitEnd`; in the kernel the commit lets go of
`change` for them): they are the next transaction's, and only the
writing of the tree and the map is between two changes, not the two
waits for the device. What keeps that whole:
- the nodes the commit wrote stay in memory, clean, with their new
  blocks, and a change after it copies them again, as any change after
  a commit does (their blocks freed for the next commit);
- the blocks the commit uses are not handed out until it is on the
  medium: its map's bitmap blocks are added to the map of the newest
  commit on the medium (`Space.pin`), so a block is handed out only if
  neither commit uses it, and when the commit is there, that map is
  its own (`Space.landed`, from copies of the bitmap blocks it changed:
  the map in memory has gone on meanwhile). A block it uses that a
  change frees meanwhile is the next commit's to give back, as any;
- the inodes it has stay changed (`changedSince`) until it is on the
  medium, and those changed meanwhile are the next commit's: two sets,
  the commit's and the new one;
- the next commit begins only after this one is on the medium: its map
  is the one the newest commit on the medium names until then.

The writes of a change let in (a file's data) are to blocks no commit
on the medium or on its way there uses, so they may reach the medium
before, between or after the commit's, as the data written before a
commit may. If the memory for the copies of the bitmap blocks cannot be
had, nothing is let in, as before.

Opening reads both superblocks and takes the valid one with the higher
generation, then its free-space map (every checksum checked) and the root
directory. If the newest valid superblock's tree or map is damaged, the
volume is refused as damaged: the older commit is not tried in its place,
since its blocks may already be in use again.

### The orphan list

A file whose last name goes while it is open (the caller says which inodes
are open: `Volume.keep_open`) is not removed: its link count becomes 0 and
an item of kind 4 (orphan) is put at key (0, 4, its inode number), with
no value. Inode number 0 is never an inode, so the whole list sorts before
everything else and is found by one search. When the file is closed for
the last time, `releaseOrphan` removes it, its data and its item. Opening
a volume read-write frees every file on the list (what a crash left
there: none of them can be open now) and commits that, so a crash while a
nameless file is open leaks nothing. A volume opened read-only keeps the
list as it is. A directory is never an orphan.

In the kernel the mount does not free them under itself: `myfsfs` opens
the volume with `keep_orphans`, and if the list has anything it asks the
committer, which frees them one at a time on its own stack
(`Volume.nextOrphan`, `releaseOrphan`, each under `change` as any other
change) while the mount waits for it, and commits. Freeing a file merges
nodes of the tree, which reads their neighbours: under `mount` that was
the deepest path of the kernel stack there was. The mount returns when
the list has been gone through, as before; an orphan that cannot be
freed is logged and left on the list for the next mount, where it was a
mount refused. Without a committer (a volume mounted before the threads
run) they are freed in place. The host's tools open without the option
and free them in `Volume.open`.

An operation first checks everything that can make it fail: the names,
what exists, and room for the most blocks it can need. Changing one item
can dirty a path from the root and split a node at each level, so it needs
at most `2 × height + 2` blocks at the commit; removing a range of items
needs at most the clean nodes whose ranges meet it, and one neighbour per
level on each side. Operations that do not remove anything also leave a
slack of 1/64 of the volume (16 blocks at least, 8192 at most) free, so
that on a full volume removing files still works. So a full volume gives
`NoSpace` before anything is changed, and stays whole. If something still
fails while the transaction is being changed (the device, damage found on
the way, memory), the transaction is no longer known to be whole: the
volume refuses everything after that, and opening it again gives the last
commit. A failed commit does the same: the error sticks.

### `fsync`

`fsync` of one file is a whole commit: the dirty tree nodes, the bitmap
blocks changed and their index blocks, a superblock, and two flushes
(one, and the superblock with Force Unit Access, on NVMe). For
one small file written that is a handful of blocks; with much else dirty,
it is all of it, and every file's pages written and not yet in the
volume are written back into it first. A log (btrfs's log tree, ZFS's intent log) would make it
cheaper, but would have to keep the promise that a `rename` is never on the
medium before the writes before it, which whole commits keep for free, and
it is a second recovery path to get right. Version 1 has none; an
incompatible feature can add one (below).

An `fsync` of a file the last commit has as it is commits nothing: the
volume keeps a bit for each inode changed since the last commit, at a
hash of its number (`Volume.changedSince`, 4096 bits; a bit two inodes
share costs a commit, never misses one), and the kernel looks for pages
of the file not yet written back. dpkg syncs every file it unpacks, one
after another with a rename between, and the first commit has them all
([decisions](decisions.md), FS-102).

## Locking in the kernel

myfs's own code (`fs/myfs/`) takes no lock: its caller decides who is in
it at once. In the kernel (`fs/myfsfs.zig`) a mounted volume has these
locks, outermost first (decided 2026-12-01):

| Lock | Kind | Protects |
| --- | --- | --- |
| `commit_lock` | mutex | One commit at a time: held from the commit's first half to its end, across the time it lets changes in |
| `change` | mutex | The transaction: one change at a time (an operation that changes names, inodes, extents or the free-space map, a write-back of a file's pages into the volume) and the commit's two halves in memory (writing the tree and the map; ending it). Also the committer's notes (`noted`), the commits' gate and count, `statfs`'s counts |
| `tree` | reader-writer lock (`sync/rwlock.zig`), sleeping | The tree in memory and the volume's state the operations read. Shared: everything that only reads the volume (a lookup, a listing, a link's target, an inode not in the inode cache, a file's page filled from the disk, read-ahead), and the commit. Exclusive: a change, under `change`; letting old nodes go (`Tree.trim`) |
| `objects` | mutex | Making a file's page-cache object (one at most an inode), and letting one go when there are too many |
| `fifos` | mutex | The numbers of FIFOs' and sockets' names |
| A group of the file chains' (64), of the object chains' (64), the path cache's | spinlocks, rank `myfs_lists` | The `File`s nodes hold, by inode (each listed in its chain); the page-cache objects, by inode; the volume's cache of paths (`blockfs.Names`). Never two at once |
| An open file's | spinlock | The errors it has been told (`File.seen_errors`) |

A thread takes them in that order: `commit_lock`, `change`, then `tree`, then `objects`
or `fifos`, then one spinlock. The committer takes its list of volumes'
mutex before a volume's `commit_lock`; mounting and unmounting take the table
of mounts' mutex before that.

**Why one change at a time, and no lock per inode.** The tree is one
B+tree, copied on write: every change dirties the path from its leaf to
the root, and may split or merge nodes on it. Two changes at once would
need a lock per node of the tree, taken down from the root and let go
as the change goes (btrfs's way), and a transaction both could join; a
lock per inode (Linux's `i_rwsem`) would serialize the changes to one
directory, but they would still take turns at the tree. So a change
holds `change` and `tree` exclusive from its checks to its last item,
which also makes every check hold until the change is made, and no order
of inode locks is needed (`rename` of two directories takes the same two
locks as any change; Linux's `lock_rename` rule has nothing to order
here). What runs in parallel is everything that only reads: those take
`tree` shared and run together, also while the committer writes and
flushes. Changes in parallel are a task of their own (FS-106,
[roadmap](todo.md#storage-and-filesystems)), planned below.

**What changes taking turns costs, and the plan for changes in
parallel** (2026-12-10, FS-2; [development](development.md) has the
numbers). Making small files with 4 threads, each file was three
changes (the file made, its mode set by the VFS after it, its pages
written back), each holding `change` about 1.5 µs; but a thread that
found `change` held waited 7.4 µs on average: the kernel's mutex handed
itself to the thread that had waited longest, which was asleep and had
to be woken while the mutex was idle. The commit's two flushes were the
smaller part (since they let changes in, none). Done since then, each
measured: a file made with its mode and owner in the same change
(`vfs.Fs.create_as`: `open` with `O_CREAT` is one change, not two); the
kernel's mutex and reader-writer lock spin while their holder runs and
are taken by whoever comes to them free, as Linux's are
([locking](locking.md)). Measured before the reader-writer lock spun,
with 4 threads: the readers of the tree (a walk to the name, before the
change) slept 91 000 times in a run of the benchmark waiting for its
writers, about 10 000 cycles each, and a change waited for readers to
leave the tree 27 000 times; what is left is that every change takes
the whole tree, and readers take turns with it. What would make
changes go in parallel, in the order of the plan (FS-106), each step
measured:
1. **Readers that take no lock** (as Linux's lookups walk the dentries
   under RCU, `LOOKUP_RCU`): a copy-on-write tree is where that fits. A
   reader takes the root once and walks down from it; a change never
   writes a node a reader can reach, but makes the nodes it changes
   anew (the path from the leaf up) and publishes the new root with one
   release store; the nodes it replaced are freed only after a grace
   period, when every read section that began before the store has
   ended. What it needs:
   - nodes never written in place once published: today a node made
     dirty in a transaction is changed in place by the next change of
     it; that becomes a copy in memory (the block on the disk is still
     given only at the commit, so a node copied twice in a transaction
     costs memory and a copy, not a block);
   - the grace period: the cache of names has one already
     (`names_core.zig`, "Reading without locks": a CPU's count of read
     sections, `synchronize`), whose read sections cannot sleep, so a
     reader that needs a node from the disk leaves its read section and
     walks again the locked way (`tree` shared), as Linux drops from
     RCU-walk to ref-walk; the replaced nodes go in a list freed a batch
     at a time, as the cache of names retires its entries;
   - the nodes kept in memory (`Tree.trim`) and the page cache's blocks
     of tree nodes: a node trimmed or a page dropped while a reader may
     stand on it waits for the grace period too.
   That takes away the readers' waits and the change's waits for
   readers, not only shortens them.
2. Room and counts without the transaction's lock: the free-space map
   behind a lock of its own (blocks handed out and freed are a few
   instructions), the counters (`next_ino`, `inodes`, `written`, the
   tree's `dirty`) atomic, the bits of the changed inodes set
   atomically, the room an operation may need taken from a counter
   (`reserve`) and given back at its end.
3. The tree's state a change keeps per change, not per tree: the path
   down (`Tree.path`) and the scratch buffers (`Volume.buf`, `buf2`)
   in the change's own memory.
4. A lock per node of the tree for changes, taken from the root down as
   btrfs's are (`btrfs_search_slot`): let go of a level above once the
   node below is held, exclusive on the leaf; a change that splits or
   merges walks again with each node on the way exclusive. With step 1
   the readers take none of them.
5. A lock per inode for what POSIX makes one step: a directory's for
   the names in it (made, removed, its size and positions); `rename`
   takes two in the order of their inode numbers, and a volume-wide
   one first if the directories differ (Linux's `s_vfs_rename_mutex`,
   which keeps a directory from being moved below itself meanwhile).
6. `change` becomes a reader-writer lock: changes take it shared, the
   commit exclusive while it writes the tree and the map (as now), then
   lets them in.
Step 1 stands alone and is first; steps 2 to 6 go together before
changes run in parallel, and the host's model check of the volume's
operations (`tests/host`) is to run them from several threads. A
transaction that a change of one directory joins (the other way the
task named) would need the same steps 2 to 4, since two directories'
items share leaves and every leaf shares the root.

**Readers of the tree in parallel.** A reader may read a node from the
disk and put it in the tree in memory: into its own buffer, decoded
into a node of its own, and hung on its parent's slot with a
compare-and-swap (two readers that read the same node keep the first;
the other frees its own). Nothing else a reader does changes the tree:
the clock nodes are aged by moves only when a node is read from the
disk (`Tree.clock`), and a node's last use is written only when it
changes; letting nodes go (`trim`) is a change's, or, after a reader
found too many in memory, done under `change` and `tree` exclusive. What
a reader finds (an item's bytes) holds while it holds `tree`, so it
copies it out before it lets go. The extent a file's page was last
found in is remembered by the file's object (`ExtentHint`), not by the
volume, and a block read for a file's page says which block it was
read from in its result.

**The commit beside readers and changes.** The commit holds `change`
and `tree` shared while it writes the tree and the map: readers go on
meanwhile. Then it lets go of both and waits for the device (its flush
and its superblock, milliseconds) holding `commit_lock` only, so that
changes go on too, into the next transaction (["Committing and
recovering"](#committing-and-recovering)), and takes `change` again to
end it. Writing the dirty nodes changes only what a
reader does not look at (a node's `dirty` and `block`, a child's
pointer on the disk for a child that is in memory), and the nodes stay
in memory after the commit, clean, with their new blocks (they were all
let go before: the next reader read the tree again from the cache's
pages).

**`stat` without a lock of the volume.** Inodes are kept decoded in an
inode cache (`myfs/icache.zig`, one for every mounted volume, sized by
memory: slots by volume and inode number, each with a sequence count, as
Linux's seqlock): myfs tells the kernel of every inode it
writes or removes (`Volume.inode_hook`, called under `tree` exclusive),
and a reader that found one in the tree puts it in while it still holds
`tree` shared. A reader of the cache writes nothing: it reads a slot's
count, copies the slot, and takes the copy if the count is even and has
not moved; else it asks the tree. A file's size and modification time
while pages written to it are not yet in the volume are its page-cache
object's, looked up in its chain under the chain's spinlock, before the
inode (an object let go of after its write-back leaves the inode with
the size it had). The VFS asks a file's metadata by the handle its
cache of names kept (`vfs.Fs.file_meta`), with no node made: so a
`stat` of a name the cache of names has takes no lock of myfs's at all
but a spinlock of one object chain.

**Open files.** A node's `File` is listed in its chain under the chain's
spinlock, with `tree` held shared, and unlisted the same way; a change
that asks whether an inode is open (myfs's `KeepOpen`, under `tree`
exclusive) so sees every `File` made before it and none during it. A
last holder that finds its file an orphan frees it under `change` and
`tree` exclusive, if the volume still has it on its orphan list and
no other `File` of it is open.

A file's page-cache object (`filemap.FileObject`) has a `File` of its
own, the hold it has on its file, and that one is an open of the file
only for a mapping (`keepsFile`). An object that was never mapped keeps
nothing: whoever reads or writes through it has a `File` of their own,
and its other holders (the volume, which keeps the pages; a commit
writing them back; the releaser, which the last hold goes through) only
write, and a write to a freed inode goes nowhere (`FileObject.gone`,
set in the change that frees it). So the last close of a file removed
while open frees its blocks itself, whatever the releaser has still to
do, and `statfs` shows the room when `close` returns. An object that was
mapped keeps its file while a region of a mapping or a call holds it
(a page fault reads the file by the object's inode). The hold handed to
the releaser is not one of those: `filemap.put` marks it in the same
word as the count (`LEAVING`), the releaser takes mark and hold away in
one step, and `filemap.users` reads both at once, so on several CPUs a
region that goes during the question is seen as there or as gone, and
the releaser's hold never as a user. A file a mapping outlives its
descriptors on is freed when the mapping's hold has gone through the
releaser: the object's `File` is then the last, and frees the orphan
as any last holder does. An orphan's pages are not kept by the volume
(`unkeep`, at the unlink and at every close that finds it still open),
so that last hold always comes.

**Room for writes.** The room the volume has for pages written and not
yet written back is published after every change and commit
(`Volume.room_now`), so a `write` keeps room for its pages without a
lock of the volume.

## Limits

| What | Limit |
| --- | --- |
| Block | 4096 bytes; a device's blocks 512 to 4096 bytes |
| Volume | 16 blocks to 64 × 1018 × 32768 blocks (about 8 TiB) |
| File | 2^63 − 1 bytes (Linux's `MAX_LFS_FILESIZE`), sparse |
| Name | 255 bytes |
| Symbolic link target | 4095 bytes; up to 255 in the tree, longer in a block |
| Hard links | 65000 |
| Entries in a directory | As many as the volume holds (32768 with the same 47-bit hash) |
| Inodes | 2^63 − 1 numbers, none given out twice |
| Tree | 8 levels: 140^7 leaves, more than any volume has |
| Times | Seconds as a signed 64-bit number, and nanoseconds |

## Versions and features

The version is 1, and a different one is refused. Changes come as feature
flags, three 64-bit words, as ext4 has them: an unknown bit in
**incompatible** makes the volume one this code must not open; in
**read-only compatible**, one it may open only to read; in **compatible**,
one it may ignore.

A superblock whose checksum is right but whose version, block size or
incompatible features this code does not know refuses the volume if its
generation is above that of the valid superblock (decided 2026-12-14):
a newer MyOS wrote it, it is the volume's state, and the one before it
may already be written over. The kernel's mount then fails with
`EINVAL` and logs what it does not know (version, block size, the
feature bits); `fsck-myfs` says the same and exits with 4. Such a
superblock older than the valid one is passed over, as a damaged one
is, and one whose checksum is wrong is damage: the other is used. The
commit that sets an incompatible feature for the first time is followed
at once by a second commit of the same state, so that both superblocks
have the feature (in `Volume.commit`, and in the kernel's committer).

Version 1 defines three:

| Kind | Bit | Name | What |
| --- | --- | --- | --- |
| Read-only compatible | 0 | `RO_COMPAT_ORPHANS` | The volume may have an orphan list (above). Code that does not know it can read the volume (an orphan is an inode nothing names) but must not write it: it would neither free the orphans nor keep the list right. Set on every volume made, and on an older one when its first orphan is listed. |
| Incompatible | 0 | `INCOMPAT_WHITEOUTS` | The volume may have whiteouts (entries of the type `DT_WHT`, inode 0) and opaque directories (inode flag bit 0). Code that does not know them would take a whiteout's entry for damage, or show the layers below an opaque directory, so it must not open the volume. Set in the commit that writes the first of either, never on a volume made. |
| Incompatible | 1 | `INCOMPAT_INLINE_LINKS` | The volume may have links whose targets are in the tree (items of kind 5) and which hold no block. Code that does not know them would find a link without its data and an item of a kind it takes for damage, so it must not open the volume. Set in the commit that writes the first such link (any link of up to 255 bytes made by code that knows the feature), never on a volume made; a volume without it has every target in a block, and is read and written by this code as it is. |

What the format leaves room for:

- **Small files in the tree**, as links' targets are: a new item kind,
  under an incompatible flag.
- **A log for `fsync`**: a log root in the superblock's zero bytes, under
  an incompatible flag.
- **Snapshots**: a tree of roots, each a tree like today's, with the
  superblock naming the tree of roots; under an incompatible flag, and
  offered through an interface of MyOS's own (decision 3), not used for
  system updates.
- **Clones** (`FICLONE`) and shared extents: reference counts on extents, a
  new item kind and an incompatible flag.
- **Compression**: an extent flag, which version 1 refuses (its flags must
  be 0), under an incompatible flag.
- **Volumes over 8 TiB**: more index checksums in the superblock, which
  has room for 959.

## Checking: `fsck-myfs`

`src/kernel/fs/myfs/check.zig` checks a volume whole, read-only, and
goes on after damage to find more. It checks both superblocks (the newest
used; the other, if valid, of the same volume and older; one not valid is
said, since a crash while it was written leaves it so); the free-space map
(every index and bitmap checksum, nothing past the end, the fixed blocks
marked, the count); every tree node (checksum, header, level, keys in
order and in range, layout, not empty); every item; the orphan list (every
entry a nameless file, every nameless file listed: one not listed would
never be freed); every block reached
exactly once and the map marking exactly the blocks reached; inodes
(numbers below the next one, the count, link counts against the entries
naming them, directories named once, their parents, reachable from the
root, their link counts and sizes, whiteouts counted in the sizes; the
flags known, the opaque one on directories only); entries (hash, target
there and of the type said, no name twice; a whiteout's inode 0); the
feature `INCOMPAT_WHITEOUTS` set if there is a whiteout or an opaque
directory; extents (valid, in order, not overlapping,
within the size, the block count, every data block's checksum, zeroes past
the end); links (a target all in its block or in the tree, never both and
never neither; one in the tree its link's size, at most 255 bytes, no
NUL, at offset 0, a link's and nothing else's, and the feature
`INCOMPAT_INLINE_LINKS` set if there is one). Each kind of damage has a
message of its own. `fsck-myfs` says how many whiteouts and opaque
directories a volume has, and how many links with their targets in the
tree, when it has any.

```
zig build                                    # zig-out/bin/mkfs-myfs, fsck-myfs
zig-out/bin/mkfs-myfs --size 64M --from rootfs/ disk.img
zig-out/bin/fsck-myfs disk.img               # 0: clean, 1: damage, 2: usage, 3: cannot read, 4: a newer format
zig-out/bin/mkfs-myfs --offset 1M --length 16M disk.img    # in a partition
```

`mkfs-myfs` makes the same bytes for the same command line (the UUID and
the hash key come from the size and `--seed`, every file's time is
`--time`, files are added in the order of their names), copies files,
directories and symbolic links with their permission bits (owned by root),
and skips anything else. A volume the kernel makes will have a random UUID
and key.

## How it is tested

On the host (`tests/host/myfs_test.zig`, `myfs_damage_test.zig`, in
`zig build test-host`):

- **Against a model.** A seeded random sequence of operations (files,
  directories, both kinds of links, writes at random places with holes,
  truncation, removal, renames over what is there, modes, owners, times) is
  applied to a volume on a disk in memory and to a model of a POSIX
  filesystem; their results must agree, error for error, and after every
  commit and every reopen the volume is compared with the model (names,
  types, metadata, contents, hard links as one inode) and checked whole.
  Seeds 1 to 6 with 400 operations each, and seed 99 on a volume often
  full. With the operations for a layer among them too (whiteouts over
  what is there, `rmdir` and `rename` leaving one, opaque directories,
  files with no name made, written and linked over a whiteout with one
  put at a second name, the model holding whiteouts as entries): seeds 31
  to 34, and seed 98 on a volume often full; a file with no name left at
  a reopen must be gone.
- **The crash property.** Every write and flush is recorded. At each flush
  of each commit, the disk is rebuilt as a crash there can leave it: the
  state of the last flush with each prefix of the writes since (each also
  with its last write torn, a random part of its 512-byte sectors through),
  and with subsets of them (all of them up to 8 writes, 12 random ones
  above), since a device may persist any of its unflushed writes. Each
  state is checked whole, opened, and must be the last commit, or the one
  being made exactly when its superblock got there whole. Seeds 11 to 13,
  120 operations each: about 2300 crash states over about 60 commits; and
  seeds 21 and 22 with the operations for a layer, each of them in a
  commit swept. Seeds 41 to 43 the same on a disk that writes with Force
  Unit Access: there the states are swept at each flush and at each
  write with it too (the writes since the last flush there or not, and
  it there, torn or not), and after it only that write is durable. A
  commit that left out its first flush is caught there.
- **Damage**, field by field, with the checksums made right again where
  the point is that the field's own check finds it: each superblock field,
  the free-space map, each node header field, layout, key order and range,
  a pointer's checksum, entries, inodes, extents and data. Opening refuses,
  an operation gives `Corrupt`, and the check names the damage.
- **A mutation loop**, seed 7, 300 rounds of random bytes changed in used
  blocks (half with checksums made right again), opened, walked, changed,
  committed and checked: nothing crashes, hangs or asks the device for a
  block outside it.
- **Limits**: a full volume, names of 255 bytes, 3000 entries in one
  directory, 300 directories deep, a file of 1000 extents, sparse files to
  the largest size, failing and read-only devices, unknown features, and
  `mkfs-myfs`'s same bytes for the same command line.
- **A newer format**: a newest superblock of an unknown version, block
  size or incompatible feature (in either slot) refuses the volume, for
  reading too, and the check reports it and is not clean (`fsck-myfs`'s
  status 4); the same superblock older than the valid one, or with its
  checksum wrong, is passed over. The commit that first sets each
  incompatible feature, whole or in two halves, is followed by a second,
  and both superblocks have it.
- **The orphan list**: files open when their last name goes (by `unlink`
  and by a `rename` over them) are read and written on, listed on the
  medium and checked clean, freed when closed, kept by a read-only open
  and freed by a read-write one; a list that names a file with names, or
  a nameless file not listed, is found. And the names' hash, written out
  for the kernel's stack, is the standard library's SipHash-2-4 for every
  length of name.
- **Whiteouts, opaque directories, files with no name**: each operation,
  what the ordinary ones do with a whiteout, what they refuse, the
  feature not set before the first and set after it, and a file never
  named freed by a reopen; and the check: a volume with them clean and
  counted, and a whiteout with an inode or of another type, a directory's
  size wrong with a whiteout in it, the opaque flag on a file, an unknown
  inode flag and the feature missing each found, an unknown incompatible
  feature beside it refused.
- **Links' targets in the tree**: targets of 1, 7 and 255 bytes are in
  the tree and hold no block, one of 256 is in a block; once a link's
  inode was read from the medium, its target asks the device for nothing
  where it is in the tree, and for one block where it is not. A link
  changed between the two by `unlink` and `symlink` again, back and
  forth, leaves neither item nor block behind. A second name, a rename
  over it, a whiteout over it, new times and owner, and its last name
  gone while it is open. The feature: not set on a volume made nor by a
  long link, set in the commit of the first short one; a volume as one
  from before the feature has them (every target in a block, made by
  the volume with its targets kept out of the tree) checks clean, reads,
  takes changes with the feature still off, and gets it with its first
  short link, the old links staying in their blocks. Damage: a NUL in
  the item, a size that is not its length, blocks beside it, the item on
  a file, at another offset, gone (the link then reads as `Corrupt`),
  the feature missing. Among the random operations against the model and
  in every crash state, a link in eight has a target too long for the
  tree and a quarter of the rest are made in blocks as an older volume's.
  `mkfs-myfs` writes the same bytes as the volume's own calls do.
- **Readers in parallel**: three threads look up names, read inodes,
  file blocks and listings of a directory of 1500 files, with the tree
  read in from nothing, while a fourth makes and removes files beside
  them and commits with the readers still in (the kernel's locks, as
  spinning ones); every reader finds every file whole, and the volume is
  clean after. With the readers not marked as in parallel (each may let
  nodes go, one buffer for all) it fails.
- **In QEMU** (`tests/kernel/myfs_cases.zig`, `tests/user/tmp.zig`,
  `myfs.zig`, `myfs_persist.zig`): a volume on a disk in memory and on the
  test disk's NVMe partition, through the VFS and the system calls (the
  same ring-3 program as `/tmp`'s, and one for what only a disk has),
  committed by its timer, on a disk that fails, from four threads at
  once, and with readers (`stat` by handle and by node, reads) on two
  CPUs while two others make and remove files, move directories in
  opposite directions and commit; links read after a mount with nothing
  asked of the disk for a target in the tree and a block for one that
  is not, each kind changed for the other, across mounts; across a reboot, with every crash state of the first boot's
  writes replayed and checked (`persistence.md`), the layer's operations
  among them (`tests/kernel/myfs_persist.zig`: each step whole or not
  there); and `fsck-myfs` on the disk every scenario leaves behind.

## Not yet

Each of these is a task in the [roadmap](todo.md#storage-and-filesystems).

- Changes take turns (`myfsfs.zig`, "Locking in the kernel" above):
  one change or commit at a time, though reads run in parallel with
  each other and with the commit. A tree locked by node, or a
  transaction that several changes join, is later.
- `fallocate` that reserves blocks (today it makes a file longer, sparse).
- Access times are kept as they were set, not changed by reads (as with
  `noatime`).
- The free-space maps are held whole in memory (two bitmaps of a bit per
  block: 2 × 3.2 MiB for 100 GiB); reading them as they are needed, through
  the page cache, is later.
- An extent joins only the one before it; one written before its
  neighbour on the right is not merged with it.
- Small files in the tree, a log for `fsync`, snapshots, clones,
  compression (above).
- A repairing `fsck`.

## Sources

littlefs `DESIGN.md` and `SPEC.md` (github.com/littlefs-project/littlefs);
the btrfs on-disk format and checksumming documentation
(btrfs.readthedocs.io) and Linux's `fs/btrfs/transaction.c`, `disk-io.c`,
`dir-item.h`; the bcachefs Principles of Operation and
`fs/bcachefs/bcachefs_format.h`, `dirent_format.h`; the ZFS On-Disk
Specification, and OpenZFS `include/sys/spa.h`, `txg.h`,
`module/zfs/metaslab.c`, `vdev_label.c`; the Apple File System Reference
(2020); the ext4 superblock documentation (docs.kernel.org/filesystems/ext4/super.html).

## The state over the whole tree

The state volume lies over the whole tree, as Linux's overlayfs lays an
upper directory over lower ones, so that `dpkg` and `apt` write Debian's
tree to the state volume and the image stays read-only. Worked out and
decided on 2026-12-07; built since FS-5, FS-34 and FS-35, under its own
heading below.

**Where.** A filesystem type of its own, `fs/overlay.zig`: a `vfs.Fs`
over an ordered list of layers (up to 4), the top one writable (myfs; a
filesystem in memory later), the rest read-only (EROFS, or the initrd's
tar). `fs/sysdisk.zig` mounts one, at `/`, over the state volume and the
image; `/var`, `/home`, `/root`, `/etc` and `/usr` are parts of one
union. Where the volume names a userland (Debian's), its top layer is
that userland's tree on the volume, `/var/lib/myos/userlands/<name>`, a
directory as a filesystem of its own (`fs/subtree.zig`), and the
volume's `/root` and `/home` are mounted over it
([architecture](architecture.md#boot)). The VFS's walk and its cache of names are as they were: the
overlay answers `Fs.what` with the merged result, so a name only the
image has is asked of two layers once and is one look in the cache
after. The list of layers is a list (not "the lower one"), and a
read-only layer may hold whiteouts too, so that a third layer with the
top one in memory (PROG-11) is an addition, not a change. The overlay's
changes take turns at a lock of its own (the kernel's `Mutex`), as a
change reads several layers before it writes the top.

**A path's meaning.** A path is walked a name at a time over the layers
that still apply: a layer stops applying where a layer above has a
whiteout or something that is no directory at that name, and every layer
below stops applying under an opaque directory. The top layer is asked
first: what it has is the answer, and a whiteout there is nothing, with
no layer below asked. A handle of the overlay's is the layer's own with
the layer's index above it (from bit 38: the two fit the 40 bits the
cache's id of a directory is made from), so the cache keeps it and a
file is found again by it on the layer that has it. A directory has one
handle for as long as it is there, so that a walk from a directory a
process holds starts at it: the topmost read-only layer's of it, if
such a layer has it, whether the state has a copy or not, and the
state's own for a directory the state alone has (`lasting`).

**Whiteouts and opaque directories.** A name of the image taken away is
a whiteout of the state's (`unlink`, `rmdir`, and `rename` from it), and
a directory made where one of the image's was removed is opaque (myfs's,
above). A name only the state has goes as on myfs, with no whiteout. The
overlay goes by `Fs.what`'s `whiteout` and `opaque_dir`; to the VFS a
whiteout is nothing there. A directory is empty, for `rmdir`, when no
layer that applies has a name in it that is not taken away.

**Directories copied up.** Something made, removed or renamed in a
directory only the image has first makes that directory, and those above
it the state lacks, on the state, with the image's mode, owner and times
(`Fs.mkdir_as`: one operation of myfs's, which leaves the times of the
directory it is made in as they were, as overlayfs's copy-up does). A
directory or symbolic link of the image given a mode or an owner is
copied up so (`Fs.symlink_as` for a link, with its target), and a link
of the image renamed or given times too. Files: below.

**One operation each.** Whatever touches both layers is one operation of
myfs's, whole or not there after a crash: unlink with a whiteout
(`whiteout`), rename with a whiteout at the old name, rmdir with a
whiteout, mkdir over a whiteout with the opaque flag, a directory or
link made with what it copies. A chain of directories copied up is one
operation a directory, each whole.

**Listings.** The state's entries first, without whiteouts; then each
lower layer's, without the names a layer above has (each asked of the
layers above by name). The position (`telldir`) says which layer and
where in it, so a listing keeps nothing between calls and a position
stays good. A lower layer's own position must fit in 56 bits: EROFS's (a byte offset)
does, myfs's (62 bits) does not, so a myfs below the top is not yet a
layer the system can have (a task under *When needed*). A
`getdents64` call lists in batches (`Fs.list`): the directory is found
over the layers once for all the entries that fit a batch, not once an
entry, and each layer is listed as a batch too (a userland's tree joins
its path once; myfs and EROFS find the directory once a stage of
entries read under their lock, `vfs.Gathered`). The names a layer above
has are asked of it only where the directory is merged over several
layers, and the room for the path they are asked by is taken from the
heap only for a batch that comes to such a name, or to a subdirectory
(whose number is found over the layers): none for the state's own files
in a userland's `/usr/bin`.

**Which layers apply under a directory** (`reach`: a walk from the root
asking each layer about each directory on the way, for whiteouts, opaque
directories and what is no directory) is kept for the 32 directories
asked about lately (`Reached`, 4.75 KiB in the overlay, nothing taken or
given back), for as long as nothing changes: a count of the overlay's
changes, odd while one is under way, says whether what was kept is still
good, and every change goes through the overlay. Where it says the state
does not apply (a directory of the image alone), the state is not asked
at all. Linux's overlayfs keeps the same with each directory's dentry.

**A change in a directory of the state alone** (one the overlay knows by
the state's own handle: no layer below has a part of it, now or after)
goes by that handle, as on myfs mounted alone: what is at the name is
asked of the state in that directory (`Fs.what_in`), and the state is
changed by the directory and the name the caller found, with no path
walked on any layer (`spotOf`, `findAt`). So for everything there: a
file or a directory made, renamed, linked or taken away, or given a
mode, an owner or times; the directory is the one the caller found,
wherever it was renamed to meanwhile. A directory made, removed or
renamed there lets go of all that is kept of which layers apply
(`Memo`), whose paths are not known for it. A change in a directory
merged with the image's finds the directory's path by its handle: the
overlay keeps it with the handle it gave (`Kept`), the same for as
long as the directory is there, since such a directory is never
renamed. No change is given a path (`vfs.Name`): a directory moved
below itself, which the overlay cannot see in a directory it knows by
the handle alone, the VFS refuses with `EINVAL` before it asks any
filesystem, as Linux does.

**`rename`.** A directory the image has, or has a part of, fails with
`EXDEV`, as overlayfs's does by default (`mv` copies and removes), and
so does a directory of the state's alone renamed over a name the image
has (shown or taken away), which would have to become opaque. Nothing
kept on the state points into the image, so a new image cannot break
it. `dpkg` renames no directory in an ordinary unpack.

Decided 2026-12-07:

- Where both have a name, the state's is seen, for ever: a new image
  (FS-3) does not bring back what was removed or changed. A way to give
  one path back to the image can come with FS-3.
- `/var`, `/home` and `/root` are ordinary merged directories; the
  build (`scripts/build.sh`) fails if the image's are not empty.
- MyOS's `init` is started from a path no package of Debian's has
  (`/usr/lib/myos/init`; `/sbin/init` is a link to it in the image), and
  the image's links (`/bin`, `/sbin`, `/lib`, `/lib64` to `usr/bin`,
  `usr/sbin`, `usr/lib`, `usr/lib64`) are as Debian 13's, so that
  Debian's tree over them changes nothing that boots. The `image`
  scenario puts another program at `/usr/sbin/init` on the state and
  boots again.

**Files copied up.** A file of the image is copied to the state when it
is opened for writing (`O_WRONLY`, `O_RDWR`), truncated, given a mode,
an owner or times, linked to, or renamed: its data, mode, owner and
times, into a file with no name (myfs's `create_unnamed`: on the orphan
list, so a crash frees it), a chunk of 64 KiB at a time through the
heap, its times set after the data; then one operation of myfs's
(`link_unnamed`) names it, over a whiteout if one is there. Opened with
`O_TRUNC`, or truncated to 0, only the metadata is copied. A rename to a
name the state has nothing at (or a whiteout) is the copy and the rename
in one: `link_unnamed` names the copy at the new name and puts a
whiteout at the old; over a file of the state's, the copy is named in
place first and renamed after (`rename_whiteout`), two operations, the
first of which leaves the file where it was. So only a whole copy is
ever named, after a crash at any point too.

The VFS's side: the overlay's `what` marks a file of a lower layer
(`What.lower`), and the cache of names keeps the mark, so a walk says
whether a file is the image's at no cost (a file of the state opened
for writing costs nothing more). `vfs.prepareWrite` copies a file so
marked (`Fs.copy_up`) as a change of the name, between `beginChange`
and `endChange`, so that the cache lets go of the image's handle; `open`
for writing, `truncate`, `chmod`, `chown`, `utimensat` and `link` (of
the old name) call it. `rename` and the overlay's own `set_mode`,
`set_owner` and `set_times` copy too, for a caller that is not the VFS.
`utimensat` sets times by path (`Fs.set_times`: myfs's, and the
overlay's), so a directory's and, with `AT_SYMLINK_NOFOLLOW`, a link's
own are set too (`dpkg` sets a link's).

Decided 2026-12-07: a file of the image open when it is copied up is
followed by its descriptor, as on Linux since 4.19. Every node the
overlay hands out for a file of a lower layer is of a record of its own
(`Follow`: one a file open, found by the layer and the inode number,
under a lock of its own beside the one the changes take turns at),
which holds the image's node and, once the file is copied, the copy's:
reads, `stat`, `fsync` go to the copy from then on, and `fchmod`,
`fchown` and `futimens` through it copy the file first (by the path it
was opened by; one whose name was taken away meanwhile is not copied,
`EROFS`). A mapping is made on the node the record holds when it is
made (`vfs.Ops.now`, `vfs.nodeNow`), and stays on that file, as on
Linux. Two names the image gives one file are one record: a descriptor
opened by either follows the first copy-up of either (Linux breaks such
links on copy-up as well, without its `index` feature).

**What `stat` says.** The overlay is one device, as every mount is (a
device number to each, below), and its numbers are Linux's overlayfs's
with `xino`: the state's inode numbers as they are, a lower layer's with
the layer's index in their top byte (`overlay.inoIn`; a layer's own
numbers stay below 2^56: EROFS's are a node's place), so that a file of
the image and one of the state never have the same device and inode,
which `tar`, `cp -a`, `du` and the dynamic loader would take for one
file. Decided 2026-12-07: a file's inode number changes when it is copied
up, as Linux's does across two filesystems (the copy is the state's
file); a directory keeps the image's: a directory merged over the layers
has the topmost lower layer's number (the one it was copied from) and a
link count of 1, as overlayfs gives one, whose subdirectories are not
counted over the layers. A listing's entries have the numbers `stat`
gives (`d_ino`; a subdirectory of a merged directory is asked of the
layers for its own, one look more an entry that is a directory).
`statfs` gives the state's numbers (what can still be written) with
overlayfs's type, `0x794c7630`. What `stat` says of a link, a FIFO or a
directory of the state is asked of the state by the handle the walk
found (`Fs.meta_at`), with no path walked, where that handle is the
state's own (a directory of the state alone stays so); a directory merged
with the image's, the root, and what the image has, by the path.

**A device for each mount.** Every mount of the VFS is an anonymous
device (major 0, as Linux gives a filesystem with no device of its own),
minor 32 and up by its place in the mount table (`vfs.devOfSlot`); the
VFS writes it into the nodes and metadata it hands out (`Node.dev`,
`Meta.dev`), so that `fstat` of an open file says its mount's too. The
kernel's own filesystems have fixed ones below, wherever they are
mounted (`Fs.dev`: `/proc` 0:20, `/sys` 0:21, `/sys/fs/cgroup` 0:22,
`/dev` 0:23, `/dev/pts` 0:24, devpts's usual one). A mount point's device is not its parent's, which is what `find
-xdev` and `mountpoint` go by. What a filesystem numbers not (a
directory, link or FIFO in memory) is numbered by a
hash of its path, the same in `stat` and in a listing, kept below 2^56.
`/proc/mounts` and `/proc/self/mountinfo` are made from the process's
mount table (`vfs.eachMountIn`: each mount's type, device and parent),
the kernel's own among them: a view's own table once a process in it
mounted or unmounted, else the one it was made in, or the machine's
(`mounttable.zig`, [decisions](decisions.md)); `/proc`'s files and directories are numbered by their
handles (`procfs_core.Handle`).

**A directory mounted at another place** (`mount` with `MS_BIND`,
`vfs.bind`) is a mount of its own in the caller's table: its filesystem
is the filesystem of the mount the directory is in, or that directory
of it (`subtree.zig`), held as an open directory is, so the bind shows
it wherever it is renamed to and nothing once it is removed. It has
the device of the mount it was made of, as on Linux (`stat` of a file
says the same through either), its own flags (`MS_REMOUNT | MS_BIND`
changes them), and `mountinfo` says the directory it shows (the fourth
field, a bind's root). The mount it was made of is kept while it is,
out of its table too. A name changed through one mount of a
filesystem is forgotten in the others (each mount has its own names in
the cache; `vfs.kinEnd`). `MS_MOVE` (`vfs.moveMount`) makes such a mount
of all of the moved one at the new place and takes the old one out of
the table; the directories held through it follow. What is not there:
a file on a file, a mount over a mount point (VIEW-42, VIEW-43 in the
[todo](todo.md)).

**Inode numbers that are no addresses.** No inode number is where a
file is in the kernel's memory: `stat` and `getdents64` show it to every
program, and an address of the kernel's would undo its randomization
(KASLR). A filesystem on a disk has its own numbers. A file of `/tmp` is
numbered when it is made, in order from 2 per mount, as Linux's tmpfs
(`ramfs.File.ino`; every name of it has the one number, kept for its
life and not given again). A file of the image (`tarfs.zig`) is
numbered by the 512-byte block of the archive its data starts at
(`tar.inoOf`): it needs no memory, is the same however the file is
found, and stays far below 2^56, as a lower layer's numbers must. A
memory file (`memfd_create`, a shared anonymous mapping's) takes the
next of a counter for files of no mount (`vfs.nextIno`, one atomic add
when it is made, as Linux's `get_next_ino`); an open text of `/proc`
has the number `stat` of its path gives. `vfs.inoOf` is `Node.ino` and
nothing else, so that a node made without a number says 0, which
`/test/inodes` looks for, instead of an address; `stat` and open pay
nothing for any of this (a field read). Pipes, sockets and the
anonymous files (`eventfd`, `epoll`, `signalfd`, `inotify`) say 0, as
they did.


**Tested** on the host (`tests/host/overlay_test.zig`) with an EROFS
image made in memory under a myfs volume on a disk in memory: seeded
random operations (files made, written and removed, directories made
and removed, renames over what is there, both kinds of link, modes,
owners), on names the image has among others, are applied to the
overlay and to a model of one plain tree with the overlay's rules, and
agree error for error; every 25 operations the two are compared whole,
and the volume is committed, checked and opened again; the image's
bytes never change; seeds 1 to 4, 300 operations each, by the paths
alone, and seeds 5 to 8 with each name given as a walk finds it (the
handles of its directory and of what is there: in a directory of the
state alone, the change by the handle). Files of the
image are written, truncated, given modes, owners and times, linked to
and renamed among the operations (each a copy-up the first time), and a
few are held open over 25 operations and read what the model says their
file holds, wherever its name went; a file's modification time is
compared where the model knows it (the image's, kept by a copy). Cases
besides: a file of the image copied up with its data in several pieces,
mode, owner and times, by each change that copies; a node open before
the copy reading what was written after, a mapping's node the image's,
and `fchmod`, `fchown` and `futimens` through an open node; a crash
state after each step of a copy-up (made, each piece written, its times,
named) opened under an overlay of its own, which shows the image's file
or the whole copy; the VFS's walk and cache of names keeping the mark;
names taken away, made again and renamed over; directories copied up
with the image's metadata, removed and made again, and refused a rename;
a listing's positions (`telldir` and `seekdir` in the state's entries
and the image's), a merged directory of thousands of names listed in
pieces with names made and taken away between them (each there
throughout listed once, none twice), and the heap asked for room only
where an entry needs it; handles, and what `stat` says by one; changes
in a directory of the state
alone (inside the image's, an opaque one, one renamed or removed after
the name was found) asking the state by the handle only, counted, and
the image nothing; three layers, with a whiteout and an
opaque directory in the middle one, and each layer's inode numbers told
apart; and the whole tree walked, each name listed with the number
`stat` gives it and none twice, a directory's number kept when it is
copied up. In QEMU, `image_cases.overlayCase` lays a myfs in memory over
the initrd (a file of it written under an open node and a mapping's, one
given a mode; its device and its layers' numbers checked too), and the
`image` scenario does the same on the disk across a restart, with copies
of every kind (`testing.md`). `/test/inodes` walks the whole tree from `/` (`/proc`,
`/sys` and `/dev` with it): no two names of files with one name each, or
of directories, with one device and inode; every listed number the one
`lstat` gives (`.` and `..` too); each mount point a device of its own,
as `/proc/self/mountinfo` says. And busybox's `tar`, `cp -a` and `du`
take two names of one file for one, and its `find -xdev` stays on its
device (`tests/compat/busybox.sh`).
