//! The VFS's cache of names (Linux's dentry cache): what each name in each
//! directory of each mounted filesystem was when it was last asked, so
//! that a path is walked in memory, a name at a time, and a filesystem is
//! asked only about a name the cache does not have. The cache itself, with
//! no kernel dependencies (tested on the host); the kernel's environment
//! is `names.zig`, and the walk and the rules of when an entry goes are
//! `vfs.zig`'s.
//!
//! **What an entry is.** A name in a directory: the key is the parent's
//! id and the name's bytes, and the entry has an id of its own, which is
//! the parent of the names below it. A mount has an id too (`vfs.zig`,
//! a new one for every mount), the parent of its root's names. An entry
//! says what the filesystem said the name is: nothing (a negative entry:
//! `lookup` of a missing name answered without the filesystem), a file,
//! a directory, a symbolic link (its target too, up to `MAX_TARGET`
//! bytes), a FIFO or a socket's name (its number), or something the VFS
//! has no node for; and the filesystem's handle for it (`vfs.Fs.what`),
//! with which the VFS asks the filesystem for the file's node without a
//! path walk (`vfs.Fs.node_of`). It holds no reference to anything: no
//! node, no file, no mount, so it never makes a volume busy, and an entry
//! that is no longer right is simply removed.
//!
//! **When an entry goes** (the rules are `vfs.zig`'s, which every change
//! of a name goes through: there is no other way to change one). A change
//! of a name (`create`, `mkdir`, `symlink`, a FIFO made, `link`'s new
//! name, `unlink`, `rmdir`, both names of a `rename`) removes the entry of
//! each name it changes, after the filesystem has changed, whether or not
//! it succeeded (FAT32's `rename` is not atomic). A directory's entry
//! removed takes everything below it along: the names below it are keyed
//! by its id, which nothing finds again (a directory looked up again is a
//! new entry with a new id), so `rename` and `rmdir` of a directory are
//! one removal each, and the orphans below it are evicted as any other
//! entry is. A mount and an unmount change nothing here: a path goes to
//! the filesystem mounted at its longest prefix before the cache is asked
//! (so a path never crosses a mount point inside a walk), and a new mount
//! has a new id. A change of a file's data or metadata is not a change of
//! a name: the cache keeps neither (`stat` asks the node, and a
//! directory's metadata its filesystem).
//!
//! **Changes racing walks.** Each mount has a change count and a number of
//! changes in progress (`vfs.zig`'s slot). A change counts itself in, and
//! the change count up, before it asks the filesystem, and itself out
//! after it has removed the entries. A walk notes the change count when it
//! starts and goes to the filesystem for everything while a change is in
//! progress; what it puts in the cache it puts only if the count is still
//! what it noted, under the lock of the entry's group (`insert`), so an
//! answer the filesystem gave before a change never lands after the
//! change's removal. A node made from a handle (`node_of`) is taken only
//! if no change began meanwhile, so a handle that went stale (its inode
//! freed and given to another file) never gives another file's node.
//!
//! **Views** are not the cache's business: a process's view is checked on
//! every path a walk reaches, the parts a symbolic link leads to included
//! (`vfs.followLinksChecked`, `syscall.zig`'s `Path`), before the VFS is
//! asked what is there; the cache only answers what is at a path, for
//! every process alike, as the filesystem would. A view hides names; it
//! never changes what exists, so an entry is right in every view.
//!
//! **Reading without locks.** The table is an array of hash chains. A
//! lookup (`find`) takes no lock and writes nothing shared (an entry's
//! "used" mark is set only if it is not set yet): it runs as a read
//! section of the environment (`Env.readBegin`, `readEnd`: in the kernel,
//! interrupts off and the CPU's count of read sections up, an odd count
//! while it is in one). Entries are put at the head of a chain with a
//! release store, after they are filled in, and never changed after (but
//! for the mark); an entry is taken out of its chain with its own `next`
//! left as it was, so a lookup standing on it walks on. A removed entry
//! is not freed at once: it waits in its group's list of retired entries
//! until every read section that began before it was removed has ended
//! (`Env.synchronize`: every CPU's count seen even, or changed), a batch
//! at a time. This is read-copy-update with its grace period in its
//! simplest form; the read sections are short and cannot sleep.
//!
//! **Writers** (`insert`, `remove`, eviction) take the lock of the
//! group the chain is in (`GROUPS` groups, the chains spread over them),
//! a spinlock of its own rank, innermost but for the allocators': nothing
//! is allocated or freed under it.
//!
//! **Memory.** An entry is some 56 bytes and its name (and a link's
//! target), from the heap: less than Linux's dentry of 192 for the same
//! name, and there is no inode beside it. The cache holds at most `limit`
//! entries (`names.zig` sets it from the machine's memory, as the page
//! cache's limit is), spread evenly over the groups; a group past its
//! share, or any insert while memory is short (`Env.memoryLow`: below the
//! page cache's low watermark), evicts entries not used since the group's
//! hand last went by (the clock algorithm: a lookup marks an entry used,
//! the hand clears the mark, and takes an entry it finds unmarked). The
//! orphans of removed directories and of unmounted filesystems are never
//! marked again and go first.

const std = @import("std");
