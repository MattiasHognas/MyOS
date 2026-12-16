| An input device's ring lock | `input_rx` | An input device whose driver is a process: held while the events it told of are taken in (at most 32 at a time) and given to the input layer, whose device lock is a condition lock taken inside it, and while a driver attaches or detaches; the characters a USB keyboard gives the terminal go to it after the lock is let go of | `pcinput.zig` |
# Concurrency and locking

How kernel code stays correct when it can be interrupted, preempted and run
on several CPUs at once: the locks, their order, how a thread sleeps and is
woken, what belongs to a CPU, and the rules for the TLB. Every CPU of the
machine runs threads. The protocols here that are modelled are listed at
[the end](#what-has-been-checked).

## The model in one page

- **Kernel code is preemptible.** A timer interrupt can switch threads in the
  middle of any kernel code that has interrupts on, including a syscall.
- **Turning interrupts off stops only this CPU.** It protects state that
  belongs to the CPU and nothing else; whatever CPUs share is under a lock
  they all take, or is atomic.
- **A spinlock turns interrupts off while it is held**, so its holder is
  never preempted and never interrupted. There is one kind of spinlock; every
  one may be taken from an interrupt handler.
- **Nothing blocks while it holds a spinlock.** Code that has to wait while
  it holds something uses a sleeping lock: a `Mutex` or a `RwLock`
  ([below](#the-sleeping-locks)).
- **Interrupt handlers do not block.** They may take spinlocks and wake
  threads.
- **Each piece of shared state has one lock**, named below. State that
  belongs to a CPU needs no lock, only interrupts off.
- **Locks are taken in one order**, given below. A lock is never taken while
  one further down the list is held.
- **Waiting is always "check and sleep under the lock the waker takes".**
  There is no other way to wait.

## The sleeping locks

A `Mutex` (`sync/mutex.zig`) and a `RwLock` (`sync/rwlock.zig`) are for
code that may sleep while it holds them: it allocates, copies, or reads
the disk. Neither is taken with a spinlock held.

**A sleeping lock spins first while its holder runs**, as Linux's
`mutex.c` and `rwsem.c`
([decisions](decisions.md#sleeping-locks-spin-while-their-holder-runs-and-are-taken-not-handed-over)).
A thread that finds a `Mutex` or a `RwLock` held by a thread on a CPU
waits for it spinning (`mutex.spinStart`, `SPIN_CYCLES`, about 20 µs at
most), not asleep: one spinner a lock (the others sleep at once), none
with interrupts off, and it stops when the holder is off its CPU or
another thread waits for its own (`thread.shouldYield`). `Mutex.unlock`
leaves the mutex free and wakes the waiter at the head of the queue;
whoever comes first takes it, and a woken waiter that loses it waits at
the head again. One that has waited about 1 ms (`HANDOFF_CYCLES`) asks
for it (`handoff`): the next `unlock` makes it the owner before it runs,
and nobody else may take it meanwhile. A `RwLock` keeps handing itself to
those queued (every reader waiting when a writer leaves, else the writer
that waited longest); a spinner comes in only when nobody is queued.

The sleeping locks and their order, outermost first:

| Lock | Where | Held for | Order |
| --- | --- | --- | --- |
| The views' gate | `view.zig`, `gate` | A `pivot_root`, from before it looks at the views of its table's processes until each has its new one and the old root's mounts left; and whatever gives a process a view made from the one it had or copies a mount table (a narrowing, `chroot`, `unshare(CLONE_NEWNS)`, a first mount) | First, with no lock held: before the process-tree lock, the table of mounted volumes' mutex and `dirs_lock`. A walk, `fork` and `exit` do not take it |
| `moves_lock` | `names.zig` | A `rename` of what may be a directory and an `rmdir`, from before the filesystem is asked until the paths of held directories are rewritten (`dirs.moveBegin`); the tries listed below | Before a filesystem's own locks and before `dirs_lock`, never under them |
| The file mappers' mutex | `filemap.zig`, `mappers_lock` | The processes that have mapped each file on a disk, and every visit of them | With no spinlock held, before any address-space lock |
| The table of mounted volumes' mutex (`table_lock`), the list of myfs volumes' (`list_lock`), and the one for mounts of a filesystem in memory (`mounts_lock`) | `fs/blockfs.zig`, `fs/myfsfs.zig`, `fs/tmpfs.zig` | One mount or unmount at a time; the committer's pass over its volumes | Before a volume's own locks |
| The releaser's (`later_mutex`) | `fs/blockfs.zig` | One batch at a time of the holds on files that are given up later (a mapping's): the releaser thread's, and `drainLater`'s before an unmount | With no lock held: an unmount drains before it takes the table of mounted volumes' mutex. A volume's own locks are taken under it |
| `releaser_lock` | `fs/blockfs.zig` | The start of the releaser thread, once, asked by every mount | With no lock held, before the table of mounted volumes' mutex; nothing taken under it but the heap's and the scheduler's |
| A disk's `kick_lock` | `pcblock.zig` | One `BLOCK_KICK` of a disk whose driver is a process at a time, and the lists of what it ends | Taken by the driver's call with no lock held, before the slot's spinlock; the requests are ended after the spinlock is let go, under it |
| myfs's `icache_lock` | `fs/myfsfs.zig` | The cache of inodes all myfs volumes share, made at the first mount and given back at the last unmount, and a volume's number in it | Under the table of mounted volumes' mutex (a mount, an unmount); nothing taken under it but the heap's |
| A volume's own | `fs/blockfs.zig`'s `Mounted.lock`; myfs's five ([below](#the-locks-of-a-myfs-volume)) | A FAT32 or EROFS volume: every call that needs the volume's structures, since reading the disk sleeps (a read of a file's pages that the page cache has takes none). myfs: a mutex for its changes and a reader-writer lock its readers share | After the table of mounts' |
| `dirs_lock` | `names.zig` | The list of held directories (open ones and working directories, `dirs.zig`), their paths, and the tree of them and the directories above them (`dirs.Node`) | With no other lock held but `moves_lock`; none taken under it but the heap's |

What follows from them:

- **A filesystem in memory has a spinlock, not a mutex** (`fs/tmpfs.zig`,
  one for each instance, rank `memory_object`): a page fault of a shared
  mapping of a file there takes it under the address-space lock, and
  nothing done under it sleeps (it allocates and copies within the
  kernel). Only mounting and unmounting one is under a mutex.
- **A `pivot_root` beside a walk and a `fork`.** A child takes its
  parent's view and working directory under the process-tree lock and its
  parent's descriptor-table lock as it joins the list of processes, and a
  walk that began with the root a pivot replaced and found nothing is made
  again; neither takes the gate.
- **Held directories.** `dirs_lock` is taken by `open` and `close` of a
  directory, `chdir`, `fstat` and the changes of a removed directory
  (`dirs.lastOf`, `dirs.changeLast`), and by the VFS after a filesystem
  made a `rename` of a directory or an `rmdir`. The tree of held
  directories is put in and pruned by `open`, `chdir` and `close`, moved
  by a `rename` and marked by an `rmdir`, and read by `getcwd` and `/proc`
  (`dirs.pathOf`) under it. While a path is rewritten, interrupts are off
  and a count is odd, which readers of a path spin on and take no lock for
  (a seqlock: `dirs.seq`); the handles a walk of `..` starts at are read
  with no lock, by the same count. What `stat` said of a directory about
  to be removed is asked of its filesystem with `dirs_lock` let go
  (`dirs.noteLast`).
- **Who else takes `moves_lock`.** A walk of a relative path that was
  turned back four times takes it around its walk; the last try of
  `openat`, `stat`, `chdir`, of the calls that make a name
  (`syscall.madeTries`) and of those that change one
  (`syscall.walkedTries`) around its walk and what it asks the filesystem
  after it (a `rename` of a directory or an `rmdir` made so announces its
  move under it, not taking it again: `dirs.Env.moves_mine`); `fchmod`,
  `fchown` and `futimens` of a directory's descriptor around the look at
  its owner and the change, so the path stays the held directory's; and a
  reader that finds a move in progress takes and releases it to wait,
  holding nothing else.
- **A `write` to a file on a disk** copies into the file's pages with no
  volume's mutex held (myfs keeps room for it with no lock), and its
  pages' write-back takes the volume's lock (myfs: a change,
  `filemap.Fs.write`). So a writer held at the cache's hard threshold
  waits for the write-back thread instead of writing a file's page back
  itself, and a system call that has pages written back (`fsync`,
  `ftruncate`, a commit's write-back of every file) hands them to the
  cache's syncer threads (`pagecache.syncAway`), holding no volume's mutex
  while it waits. A `rename` of a file with pages not yet written back
  waits, its volume's mutex let go, while a commit writes back
  (`renameGate`).
- **A page fault in a mapping of a file on a disk** lets the
  address-space lock go to read the page, and looks again under it after
  (`user_memory.handleFault`, "A page of a file on a disk").
- **A thread of its own gives up what may not be given up in place**
  (`blockfs.releaseLater`): a mapping's hold on a file on a disk, since a
  region goes under the address-space lock or with interrupts off; and the
  mounts a view left when it went (`vfs.reapGone`, its `useReaper`), since
  a view goes with its last process, from the scheduler, where a volume's
  way out (which sleeps) may not run. The view only marks them and wakes
  the thread (`blockfs.reapSoon`: its spinlock and a wake, nothing else),
  as do the last directory held in such a mount and the last file open in
  its volume. The thread holds nothing of the VFS's when it calls
  `reapGone`, which takes the mounters' own locks in `Release`.

## Locks and what they protect

| Lock | Rank | Protects | Where |
| --- | --- | --- | --- |
| Process-tree lock (one, global) | `process_tree` | Parent and child links, descendant counts, reference counts, exit statuses and the threads waiting for them; which process a pidfd's handle refers to (`pidfd.zig`) | `process.zig` |
| A process's address-space lock | `address_space` | Its regions, its `brk` heap, its user page tables, and the taking of its slots for ranges being unmapped (`retiring`; a slot is let go without it, after the flush, see [below](#address-spaces-and-the-tlb)). Taken once per page fault | `user_memory.zig` |
| A process's descriptor-table lock | `descriptor_table` | Its open files and their reference counts; its working directory and which view it has, and those of a thread that has its own (`process.ThreadFs`: which one a thread has is changed by the thread alone under it, and read by others under the process-tree lock and it); its own users and groups and those of each of its threads (a thread reads its own without it, as only it changes them). A second lock of the same rank is the process's signal lock: what each signal does, the signals sent to the process as a whole, and its POSIX timers and their state (`posix_timer.zig`: whatever changes them or sends their signal holds the process-tree lock first; taking the signal holds the signal lock alone and sets the timer again under it) | `syscall.zig`, `process.zig` |
| System V shared memory lock (one, global) | `sysv_shm` | The table of segments and each segment's key, owner, mode, times and attachments; taken under a process's address-space lock as a region of a mapping of a segment comes and goes, and around a memory object's lock to count a segment's pages (`SHM_INFO`); nothing allocated or freed under it | `shm.zig` |
| A memory object's lock | `memory_object` | A memory object's pages (`memfd.zig`), taken in a page fault of a shared mapping, under the address-space lock. Of the same rank: a filesystem in memory's lock, one for each instance (its files, directories and blocks; nothing under it sleeps), the device nodes' (`fs/devtmpfs.zig`) and the list of event devices (`input/evdev.zig`). Never two at once | `memfd.zig`, `fs/tmpfs.zig`, `fs/devtmpfs.zig`, `input/evdev.zig` |
| Page-cache index lock (one, global) | `cached_pages` | The cached pages of every object: the index, each page's state and pins, the clean and dirty lists, the counts, the objects' sticky errors, the pool of requests of many pages (which are free, which done) and the I/O threads' queue of them, the syncers' queue of objects to write back, and the threads waiting for a busy page, a request, write-back work, a request to do or a sync asked of a syncer; released while a request is read, written or flushed (by an I/O thread, which takes it only to find the pages, or by the callback of a request that ended, which puts them in their new states) and while a thread sleeps. Not taken by a read of pages the cache has, nor to tell an object's read-ahead table of it (below) | `pagecache.zig`, `pagecache_core.zig` |
| A group of the page cache's hash chains' lock (64) | `cached_index` | The chains of its group (an object's pages hash in aligned runs of 16 whose chains are side by side in one group), and the pins of their pages: taken inside the cache's lock to change a chain, or alone by a read of cached pages to find and pin a run of them (one page for the kernel's own reads) or to see whether one is there (`has`); an entry leaves its chain only while unpinned, looked at under it. One of them, by its address, is also an object's read-ahead table's (`Cache.lockAhead`, taken alone once a read) | `pagecache_core.zig` |
| A group of the VFS's cache of names' lock (64) | `name_cache` | The chains of its group (putting an entry in, taking one out, the clock hand that evicts), its count and its retired entries; taken with no other lock held, nothing allocated or freed under it. A lookup takes none: it is a read section (interrupts off, its CPU's count of read sections odd), and a removed entry is freed only once every CPU's count has been seen even or changed; the store that takes it out is sequentially consistent, as are a lookup's loads, so `synchronize` never reads a count before that store is seen ([modelled](#what-has-been-checked)). The two words a directory's entry keeps of its permission bits and owner are written under it, in place, and read by a lookup without it: the first word made none, the second written, then the first, and a lookup reads the first, the second and the first again | `names_core.zig`, `names.zig`, `dirattrs.zig` |
| The mount points' writer flag (one) | none: a leaf, a flag spun on with nothing taken or called under it | The one cache line that says which paths are mount points and which slots of the mount table are in use (its filter, the slots' tags, the bits of the slots in use), written by `vfs.mount` and `vfs.unmount` only: a few stores each. A walk takes nothing: it reads the line's words, any of which is right with any other from before or after a change (a mount is in the line before its slot shows it, and out of it after) | `mountpoints.zig`, `vfs.zig` |
| The mount tables' writer flag (one) | none: a leaf, a flag spun on with nothing taken or called under it | Which slots each mount table holds, how many tables hold each, and the word of the slots every table holds (`everywhere`), written by `mount`, `umount2`, a view's first change of its table and a view that goes: a few stores and a pass over 32 counts. A walk takes nothing: it reads `everywhere`, and the caller's table only for a mount outside it, once it holds the slot | `mounttable.zig`, `vfs.zig` |
| The flag of the mounts of one filesystem (one) | none: a flag spun on; under it only the counts of changes of the mounts concerned are closed and opened, nothing is allocated or called | Which slots hold a mount of the same filesystem (`vfs.kin`: a bind and the mount it was made of), written when a bind is made or goes. While it is written, each mount of the group is closed to changes of names (a bit in the slot's count of changes, set only when the count is 0); a change that begins meanwhile gives its count back and spins until the bit is gone, so a change ends in the mounts it began in. A walk takes nothing and reads none of it | `vfs.zig` |
| A group of a myfs volume's chains' lock (64 for its open files, 64 for its files' page-cache objects, one for its cache of paths) | `myfs_lists` | The chains of its group: the `File`s nodes hold, listed by inode; the page-cache objects, by inode, and holding one again from nothing; the paths looked up. Taken under the volume's mutexes, never two at once; a page-cache object's hold given up under it may hand the object to the releaser | `fs/myfsfs.zig` |
| The FIFO table's lock (one) | `fifo_table` | Which named FIFOs are open, by their file; taken before a pipe's lock | `fifo.zig` |
| The epoll registry's lock (one) | `epoll_registry` | Which watches are on which open file; taken by `epoll_ctl`, the close of an open file and of an epoll instance, before the instance's own lock | `epoll.zig` |
| A network card's receive-queue lock | `net_rx` | A card whose driver is a process: held while the frames it told of are taken in (at most the ring's 128), and while a driver attaches or detaches. A change of the link is told to the stack with no lock held | `pcinet.zig` |
| A TCP connection's lock (one per connection) | `net_conn` | Its protocol state and buffers, where its segments go, its socket's callback and the threads waiting for it; taken by the calls on it, by a segment for it and by TCP's thread, with a reference to the connection held; never two at once | `net/stack.zig` |
| Network stack lock (one, global) | `net_stack` | The address, ARP, ICMP, DHCP, reassembly, UDP's ports and sockets with their waiters, the frame buffer `out`; the connection table (slots, the hash of the ends, the TIME-WAIT list, references), the listeners with their accept queues and waiters, the one TCP timer; held to find, add or remove a connection, and inside a connection's lock for its next hop, its listener and its end | `net/stack.zig` |
| A CPU's loopback queue lock | `net_loop` | The datagrams that CPU sent to the machine itself, and who is taking them in; held only to put one in or take one out | `net/stack.zig` |
| A condition's lock | `condition` | A condition some thread waits for, together with the wait queue for it: the keyboard's modifier state, a mutex's owner and its waiters (and a reader-writer lock's, `sync/rwlock.zig`), a futex bucket and its waiters (256 buckets, a lock each; `requeue` takes a second one as `condition_nested`, the one at the lower address first), a pipe's buffer with its readers and writers (one lock per pipe), the terminal's input with its readers, the myfs committer's wake-up (and its rounds, which a writer short of room waits for, and the renames waiting for a commit's write-back), the page cache's syncers' queue of objects to write back with the syncers waiting for one (and each asker waiting for its own, woken alone), every netlink socket's queue of answers and the list of their ports (one lock for all; never held while the network stack is asked), a pseudo-terminal's buffers and the table of them, the Unix-domain sockets, a timerfd, an epoll instance's watches, a DRM file's events, a PCI device handed to a process with its claim (its interrupts, readers and faults, and for a card whose driver is a process the ring of frames to send: its transmit queue; for a disk whose driver is a process, its requests' slots and queue, both rings' counters of the kernel's, the threads waiting for a slot or for a request of theirs to end, and the mapping and unmapping of the requests' pages, under which the IOMMU's and its window's locks are taken; a request is ended with no lock held). The default rank of a `SpinLock` | `ps2_keyboard.zig`, `sync/mutex.zig`, `sync/rwlock.zig`, `futex.zig`, `pipe.zig`, `tty.zig`, `pty.zig`, `unix.zig`, `timerfd.zig`, `epoll.zig`, `drm/drm.zig`, `pcidev.zig`, `pcblock.zig`, `fs/myfsfs.zig`, `pagecache.zig`, `netlink.zig` |
| An object's pollers' lock | `readiness` | The hooks of the threads asleep in `poll` and `epoll_wait` on one object (a pipe, the terminal, an eventfd, an inotify instance, a process's signals, an epoll instance), woken when it reports a change; taken by the object holding its own condition lock. An epoll instance watched by `poll` or another instance is told of a change below it after the lock of the object that changed is let go (`readiness.Later`), so two of these locks are never held together | `readiness.zig` |
| An epoll instance's ready-list lock | `epoll_ready` | The watches of the instance that have something to report; a watched object's change puts a watch on it holding the object's pollers' lock | `epoll.zig` |
| Block-device table lock | `block_registry` | Which block devices there are, by name; held to add or find one, never across I/O | `block/registry.zig` |
| An NVMe queue pair's lock (the admin queue's, and each CPU's I/O queue's) | `nvme_queue` | Its submission and completion queues, the command IDs in flight and the threads waiting for each; taken by a thread submitting a command, by the interrupt handler of the CPU the queue's interrupts go to, which wakes the threads whose commands completed and ends the requests of those nobody waits for (their callbacks called once it is let go), by the driver's watchdog, and by a controller reset, which ends the commands still in flight and empties the queue; never two at once; released while a thread sleeps, and while it sends an Abort for its command or resets the controller. The admin queue's is also the condition lock of the threads waiting for a reset to end | `drivers/nvme.zig` |
| Timer lock | `timer` | A CPU's timer queue (one lock for each CPU's; never two held) | `timer.zig` |
| Scheduler lock (one, global) | `scheduler` | Every CPU's ready queue, every thread's `state`, `link`, `on_cpu` and wake-up permit, the idle CPUs, the zombie list | `thread.zig` |
| Heap lock | `kernel_region` | The kernel heap, and the page tables of the heap's region | `heap.zig` |
| Kernel-stack lock | `kernel_region` | The stack slots, and the page tables of the stack region | `kstack.zig` |
| Device-window lock | `kernel_region` | Where the next device mapping goes, and the page tables of the device window | `vmm.zig` |
| Heap-cache lock | `heap_cache` | One CPU's free heap blocks; taken by that CPU, and by another only when memory runs out | `heap.zig` |
| Page-cache lock | `page_cache` | One CPU's cache of free pages; taken by that CPU, and by another only when memory runs out elsewhere | `pmm.zig` |
| Page-allocator lock | `page_allocator` | The page bitmaps | `pmm.zig` |
| Random-generator lock | `random` | The generator's state | `random.zig` |
| PCI configuration lock | `pci_config` | The configuration ports, address then data, for one access | `drivers/pci.zig` |
| Console lock | `console` | The serial port and the framebuffer console | `main.zig` |

The rank is the lock's place in the lock order (`sync/lock_order.zig`); every
`SpinLock` carries one.

Two points about this table.

**Kernel page tables need no lock of their own.** The heap, the kernel stacks,
the device window and the direct map each occupy their own top-level slot of
the address space, and the tables those slots point at are allocated at
boot. So the top-level table never changes, two regions never touch the same
page table below it, and each region's own lock is enough. A new kernel
region must take a slot and a lock of its own to keep this true.

**A wait queue is protected by its condition's lock, not by a lock of its
own.** The waiter has to hold the condition's lock anyway while it checks the
condition and joins the queue; a second lock would only add an ordering rule.

## Lock order

Outermost first, one line for each rank of `sync/lock_order.zig` (`Rank`),
in its order. Holding a lock, code may take any lock below it and none
above it or of its own rank.

1. `process_tree`: the process-tree lock
2. `address_space`: a process's address-space lock
3. `descriptor_table`: a process's descriptor-table lock, or its signal lock
4. `sysv_shm`: the System V shared memory lock
5. `memory_object`: a memory object's lock (`memfd.zig`; a page fault of a shared mapping takes it), a filesystem in memory's, the device nodes'
6. `cached_pages`: the page cache's lock (`pagecache.zig`; never held across I/O, it may allocate pages and heap blocks; a page fault of a shared mapping of a file on a disk takes it to find the page, `filemap.zig`)
7. `cached_index`: a group of the page cache's hash chains' lock, also taken alone by a read of cached pages
8. `name_cache`: a group of the VFS's cache of names' lock, taken alone
9. `myfs_lists`: a group of a myfs volume's chains' lock, taken under its mutexes and reader-writer lock (`commit_lock`, `change`, `tree`, `objects_lock`, `fifo_lock`, in that order), never two at once
10. `fifo_table`: the FIFO table's lock (`fifo.zig`), before a pipe's
11. `epoll_registry`: the epoll registry's lock (`epoll.zig`: which watches are on which open file), before an epoll instance's own
12. `net_rx`: a network card's receive-queue lock (held while it gives the stack a frame)
13. `net_conn`: a TCP connection's lock (never two of them)
14. `net_stack`: the network stack's lock
15. `net_loop`: a CPU's loopback queue's lock; a connection's or the stack's is held while it sends through the card's transmit queue, a condition lock
16. `input_rx`: an input device's ring lock (`pcinput.zig`), held while it gives the input layer an event
17. `condition`: a condition's lock (including a mutex's internal lock and an epoll instance's)
18. `condition_nested`: a second futex bucket's lock, taken by `requeue` while it holds the first, the one at the lower address first; the IOMMU's lock (`drivers/vtd.zig`, `drivers/amdvi.zig`), taken while a handed-out device's is held; an IOMMU window's lock (`drivers/iommu.zig`, its bus-address bitmap), held alone, never with the IOMMU's
19. `readiness`: an object's pollers' lock (`readiness.zig`)
20. `epoll_ready`: an epoll instance's ready-list lock, taken when a watched object changes, holding the object's pollers' lock
21. `block_registry`: the block-device table's lock (`block/registry.zig`), held only to add or find a device
22. `nvme_queue`: an NVMe queue pair's lock (`drivers/nvme.zig`; never two of them), also taken by the interrupt handler of the queue's CPU and by a reset, one queue at a time; a thread waiting for a command sets a timer and is woken under it
23. `timer`: a CPU's timer lock
24. `scheduler`: the scheduler lock
25. `heap_cache`: a CPU's heap-cache lock (never two of them)
26. `kernel_region`: the heap lock, the kernel-stack lock or the device-window lock (never two of them)
27. `page_cache`: a CPU's cache of free pages' lock (never two of them)
28. `page_allocator`: the page-allocator lock
29. `random`: the random-generator lock
30. `pci_config`: the PCI configuration lock
31. `console`: the console lock

`tests/host/lock_order_test.zig` holds the ranks to this order.

Two locks of the same rank are never held together either: not two
conditions' locks, not two regions' locks.

What follows from the order:

- **The scheduler lock is nearly innermost.** Code that holds it does not
  allocate, free or print, except to panic. So a thread structure and its
  stack are allocated before the lock is taken, and exited threads are freed
  after it is released.
- **Waking takes the scheduler lock**, so a thread may be woken while a
  condition's lock or the timer lock is held, and not while an allocator's
  lock is held.
- **Timer callbacks run with the timer lock released**, so a
  callback may arm or cancel timers and wake threads.
- **The process-tree lock is outermost**, and held for a few lines at a
  time: a new process's memory and its thread are allocated before it is
  taken (`thread.create`), and a process structure is freed after it is
  released.
- **Two TCP connections are never locked together**, and a connection's
  lock is never taken with the stack's held (`net/stack.zig`). A
  connection is found under the stack's lock, a reference to it taken,
  the stack's lock let go, and then the connection's taken; whoever holds
  a connection's lock holds a reference, and a connection leaves the
  tables when it is done but its slot is freed only with the last
  reference. What one connection of ours sends to another goes into the
  sending CPU's loopback queue and is taken in when the sender's lock is
  let go, on that CPU before interrupts come back, so the call returns
  with it taken in. A wait on a connection is under its lock; on a
  listener or a datagram socket under the stack's. The lock order
  enforces the first two rules: a second lock of the same rank, or a
  connection's after the stack's, panics in test builds.
- **The console lock is innermost**, so anything may print. A CPU that
  reports a panic or a kernel fault does not wait for it
  (`root.seizeConsole`): it may be the one holding it. It halts the other
  CPUs first, with a non-maskable interrupt, so that nothing else runs or
  prints while it reports.
- **A request to the other CPUs is outside the order** (`ipi.zig`): it may
  be sent while holding any lock. See [below](#requests-between-cpus).

## Sleeping and waking

The pattern, for every kind of waiting:

```
waiter:  take the condition's lock
         while the condition does not hold:
             join the wait queue; release the lock; block; take the lock again
         release the lock

waker:   take the condition's lock
         make the condition hold; take a thread off the wait queue
         wake that thread
         release the lock
```

**The waker wakes the thread before it releases the condition's lock.** A
waiter with a timeout can leave the wait queue on its own, return and exit.
It needs the condition's lock to leave, so while the waker holds that lock
the thread it took off the queue is still there to be woken. Released
first, the waker could wake a thread that is gone.

`WaitQueue.wait` takes the held lock as its argument and does the middle
line; callers never join a queue and block in two steps of their own.

A wake-up can arrive between the waiter's "release the lock" and "block".
The permit covers that: `wake` on a thread that is not blocked leaves a
permit, and `block` returns at once when it finds one. The permit, the
thread's state and the ready queue all change under the scheduler lock.

**A thread is not runnable until its CPU has left its stack.** When a thread
blocks, it marks itself blocked and then switches stacks. If the scheduler
lock were released between the two, another CPU could wake the thread, a
third could pick it from the ready queue, and two CPUs would run on one
stack. So the scheduler lock is held across the context switch and released
by the thread that is switched to (`finishSwitch` in `thread.zig`). A new
thread's first code releases it too. For the same reason a thread that has
exited goes on the list of threads to free only there, once its CPU has left
its stack.

**A blocked thread can still have a CPU on its stack.** There is no idle
thread: a CPU whose thread blocks and finds nothing else to run halts right
there, with the scheduler lock released. Every thread records whether a CPU
is on its stack (`on_cpu`, changed under the scheduler lock). Waking a
blocked thread that has one just marks it running, and it carries on where
it is; putting it in the ready queue would let a second CPU run on the same
stack. Because the lock covers every switch, "blocked, with a CPU on its
stack, and the lock free" can only mean "idling". The waking CPU sends the
halted one an interrupt, so it does not wait for its next timer tick.

**A CPU with nothing to run says so, and is woken.** It marks itself idle
under the scheduler lock before it halts. Whoever puts a thread in the ready
queue sends one idle CPU an interrupt; an interrupt that arrives between
"release the lock" and the halt ends the halt at once, so the thread is
never left waiting behind a sleeping CPU.

**Two reasons to leave a thread that is not going to run.** A CPU cannot
halt on the stack of a thread that has exited (the thread would never be
freed), and a parked CPU (`thread.setParked`, used by tests) may not go on
running a thread at all. For those two cases each CPU has a thread of its
own to halt in: the context it started in, or one made for it. It is never
in the ready queue and never takes a turn from a ready thread.

**A timer callback and the thread that armed the timer can run at once.**
On one CPU a callback runs to completion inside the timer interrupt before
the waiting thread can run. With several CPUs the callback may still be
running on another CPU when the waiter returns, and `sleepTicks` and
`waitTimeout` keep their timer in the waiter's stack frame: the callback
would write to a dead frame or wake a thread that has exited. Two rules
prevent it, and `timer.WakeTimer` is the one place that implements them:

- `timer.cancel` says whether it removed the timer. If it did not, the
  callback has started, and the caller waits until the callback says it has
  finished before it lets the timer go (`WakeTimer.finish`).
- A callback sets "fired" before it wakes the thread, so the thread's loop
  sees it, and sets "finished" as the last thing it does, after which it
  touches nothing of the waiter's. One flag cannot do both jobs: set before
  the wake, the waiter may leave too early; set after, the waiter may see it
  unset, block again and never be woken.

The wait for "finished" is a short spin, with the condition's lock held if
there is one: the callback takes only the scheduler lock, so it cannot be
waiting for the spinning thread.

**A thread whose process is ending ends too**, wherever it is. The thread
that ends the process marks it, makes every other thread come through the
kernel (a sleeping one is woken, a running one interrupted), and waits
until they have gone before it gives up the process's memory. A thread
looks at the mark where it would return to its program, and in the waits a
program may stay in for as long as it likes (`WaitQueue.waitKillable`, a
futex wait, a sleep). Waits inside the kernel that are over in a moment (a
mutex) are not ended early: their callers could not cope, and need not.

**A page fault may sleep only where the code it interrupted could.** A
page of a mapping of a file on a disk is read with interrupts on and no
lock held, also for a fault inside a user copy; the handler knows it may
by the interrupt flag the faulting code had (a spinlock turns it off).
A copy made with a spinlock held that would need such a page fails as a
bad address (`EFAULT`). No system call copies to or from its program
while it holds a filesystem's mutex: data goes through a buffer of the
kernel's first (`syscall.zig`, `Bounce`). The one copy made deep in a
filesystem, a read's straight from the page cache's pages
(`pagecache_core.Cache.readUser`, with no lock held, the pages pinned),
resolves no fault at all (`uaccess.copyToUserNoFault`, the thread's
`no_fault`): a page of the program's memory that is not there stops it,
and `syscall.readAt` moves that page's part through a buffer, where the
fault is handled at a shallow depth.

**A futex is read under its lock with page faults off.** The comparison
"is the word still what the caller saw" and going to sleep must be one
step against a waker, so the word is read with the futex lock held; a
fault there would want the address-space lock, which ranks before it. The
word is read once without the lock first, to bring the page in.

## Requests and completions

The I/O core is built on completions ([decisions](decisions.md#io-as-completions)): an operation on a pipe, an eventfd, a socket, the terminal,
an epoll instance or the disk is a **request** that ends once, in a
callback (`src/kernel/io_core.zig`, `io.zig`). The wait queues above are
left for what is not I/O: a mutex, a futex, a child's exit, a lock on a
file.

**Types.** `io.Request` holds the callback (`done`), what the request asks
for (`op`, a buffer to fill or bytes to take) and what it ended with
(`result`). An object keeps the requests it has not ended in an
`io.Queue`, under its own lock; the disk's driver keeps them as commands
in flight. `io.Waiter` is a thread's own request, in its stack frame,
whose callback wakes it.

**Lifetime.** `idle`, `queued` (the object has it), `ending` (its callback
runs), `ended`; or, from `queued`, `cancelled` by its submitter. A
request ends or is cancelled, once: in a queue under the object's lock,
alone (a command in flight, a `poll`) by a compare-and-swap from
`queued`. The ender stores `ended` as the last thing it does, so a
submitter that lost the race to cancel waits until then before its frame
goes (`Request.waitOver`; checked as a model, `tests/models/request.zig`,
with the rule switched off failing). The same two marks as
`timer.WakeTimer`'s, for the same reason.

**A call that blocks is submit, then wait.** The call hands the object
its waiter's request and sleeps until it has ended
(`Waiter.wait(queue, lock, deadline, ends)`): the object's lock held, and
no other, as for a wait queue. The object ends it holding that lock and
wakes the thread before it lets the lock go. A request that moves bytes
(a pipe's `read` and `write`, an eventfd's) is ended by the other side
with the bytes moved, so the woken call has its result in hand; a
request that waits for readiness (a socket, the terminal, `epoll_wait`)
ends with the news that something changed, and the call looks again.

**Timeouts, signals, cancel.** A waiter gives up when its deadline comes
(a `WakeTimer`), or a signal comes or its process ends, as the caller
asked (`io.Ends`). It cancels under the object's lock; if the object
ended the request first, the request counts as ended and the call
returns its result (bytes moved by a pipe are never lost to a signal
that came at the same moment: the call returns them, not `EINTR`).

**`poll` and `epoll` on top.** A `poll` call is one request ended by the
first of its objects to change (each object's `readiness.Source` calls
the hooks of its watchers, and a `poll` hook ends the call's request, by
compare-and-swap); an `epoll` watch is a hook whose change puts the watch
on its instance's ready list and ends the requests of the threads in
`epoll_wait` (the instance's queue). The edges are Linux's
(`epoll.zig`).

**The disk.** An NVMe command is a request too: the driver keeps the
request of each command ID, and the interrupt that takes the completion
ends it, after letting the queue's lock go (its callback may take the
page cache's lock, which ranks before the queue's). A status that asks
for the command to be sent again sends it again from there; a command
ended by a controller reset is sent again by the reset once the
controller is back; a command that takes too long is found by the
driver's watchdog, which aborts it and resets the controller. The page
cache's requests of many pages (`pagecache_core.Run`) are started by
the I/O threads and ended by those callbacks, so an I/O thread waits
for none of them: it starts what is queued and takes the next. A request that failed is
handed back to an I/O thread, which tries its pages one at a time on its
own stack.

**Lock order.** A request's queue is under its object's lock, a
condition lock. The disk's callbacks run in the interrupt handler with
no lock held, and take the page cache's lock (`cached_pages`). The page
cache's index has locks of its own (`cached_index`, one per group of
hash chains), taken after
`cached_pages`, or alone by a read of cached pages, which also tells its
object's read-ahead table under one of them alone.

## Per-CPU state

Each CPU has a `PerCpu` structure, reached through GS (`percpu.zig`). It is
touched only by the CPU it belongs to, with interrupts off, without a lock.
In it:

- The running thread and what is left of its time slice.
- The kernel stack pointer for `syscall` entry.
- The CPU's own GDT, TSS and emergency stacks; the TSS holds the kernel
  stack pointer for interrupts from ring 3.
- The loaded address space (`vmm.loadedRoot`) and the count of CR3 loads.
- The spinlocks the CPU holds (see [checks](#checks-in-the-code)).
- Counts of halts and of timer interrupts.

**Code that can be preempted must not hold on to the pointer to its CPU's
structure**: by the time it uses it, the thread may be on another CPU. The
one thing such code needs, the running thread, is read in a single
instruction relative to GS (`thread.current`), and is the caller's own
thread wherever it runs. Everything else is read with interrupts off.

Extended (x87/SSE/AVX) state needs no entry here: it is saved into the
thread whenever a user thread is switched away from, so the registers of a
CPU never hold the only copy of a thread that is not running on it.

Another CPU may read from a `PerCpu` what never changes once the CPU is up
(its number, its tables) and the counts, as statistics.

Each CPU starts in a context of its own, which becomes a thread
(`thread.adoptCpu`) and retires once the CPU is up. From then on the CPU
takes threads from its own ready queue, and from another's when its own is
empty.

**Each CPU keeps its own timers.** A timer is armed on the CPU that arms
it, in that CPU's queue under that queue's lock, and fires in that CPU's
timer interrupt. Every CPU's timer is one-shot (`timer.arm`): set for
its first timer and for its tick, whichever comes first; the tick comes
while it runs threads that share it, for their time slices, and not
while it idles or a kernel thread runs alone on it. An interrupt that
comes for a timer before the tick is not counted as one
(`PerCpu.tick_due`). Kernel time is the clock, so it goes on without
interrupts. A callback may run on its CPU while the thread that armed
the timer runs on another; `timer.cancel` finds the timer's queue
through the timer itself, and on the CPU the timer is on sets that
CPU's timer anew when the timer was the one it was set for. Only the
arming CPU's timer is set when a timer is added: no other CPU is told.

## Address spaces and the TLB

- **User mappings.** Removing a mapping or making it stricter must reach
  every CPU that has that address space loaded. That includes a CPU running
  a kernel thread: a kernel thread keeps whichever address space was loaded
  (`thread.zig`). Each CPU says which address space it has loaded before
  it loads it (`vmm.loadRoot`), and a flush of user addresses goes only to
  the CPUs that have it (`ipi.broadcastTo`). A CPU halted with nothing to
  run is not woken for one (Linux's lazy TLB): it is marked stale and
  flushes when it wakes (`vmm.enterLazy`, `vmm.leaveLazy`).
- **Kernel mappings** are global and the same everywhere, so removing one (a
  freed kernel stack) reaches every CPU.
- **Order.** `vmm.unmap` clears the page-table entry, has every CPU
  concerned flush the address, and only then frees page tables that became
  empty and hands the page to its caller. Until the flush another CPU can
  still reach the page through its TLB, or walk the tables.
- **A page replaced by another: break before make.** Where an entry is to
  point at a different page (a copy-on-write fault copies the page,
  `vmm.breakCow`), the entry is cleared and flushed everywhere first, and
  the new page put in after. Put in over the old entry, another CPU could
  hold both translations for a moment, one in its TLB and one walked
  afresh, and a thread that had written to the new page could read the
  old one (`/test/vmrace` is the test of it).
  Meanwhile a CPU that touches the page faults and waits for the
  address-space lock, which the copying CPU holds.
- **`munmap` flushes after the lock.** Holding the address-space lock
  through a flush would make every other thread's fault and `mmap` wait
  for the answers of every CPU. So `munmap` takes the
  range out of the regions and the page tables under the lock and flushes
  after letting it go, with interrupts off from one to the other. Three
  rules keep that sound (`user_memory.zig`, "Unmapping after the lock"):
  nothing is freed before the flush (the order above); nothing is mapped
  in the range before it, because the range is recorded as being unmapped
  (`UserMemory.retiring`) under the lock and let go only after the flush,
  and no mapping is placed over such a range (one at an address asked for
  waits; checked in the fault handler, which maps only within a region);
  and an `munmap` of an overlapping range waits for it, so that when it
  returns nothing reaches the old pages. A fault in the range meanwhile
  finds no region, as it would a moment later. This is what Linux's
  `munmap` does under its lock taken for reading. With every slot taken,
  an `munmap` flushes under the lock. A device region's hold (a BAR of
  a device handed to a process, a GPU blob's place in the host-visible
  region) is given up only after the flush too: its entries own
  nothing, so the hold is what keeps that memory from being given to
  another program while a CPU can still reach it (as Linux puts a
  mapping's object after `tlb_finish_mmu`).
- **A file's page is writable only while it is dirty.** A shared mapping
  of a file on a disk maps the page cache's pages (`filemap.zig`): read
  only at first (`vmm.FILE_MAP`); a write faults, which marks the page
  dirty in the cache (under the cache's lock, inside the address-space
  lock) and then makes the entry writable. Before the cache writes a page
  back to its file, every process that has mapped the file (its mappers,
  kept under one mutex, `filemap`'s `mappers_lock`, which is taken with no
  spinlock held and before any address-space lock) has the page's
  entries made read-only and flushed from every CPU, under its
  address-space lock, after waiting for its unmaps still flushing (one may
  have taken a writable entry of the page out and not yet flushed it).
  Only then is the page copied. A write after that faults and makes the
  page dirty again, during the write-back too. `mprotect` never makes such
  an entry writable, and `fork` does not copy one (the child, a mapper
  before it runs, faults it in). A file cut short has its mappers' entries
  past the new end taken out, after its size is set, so no fault maps one
  again (the size is looked at under the cache's lock).
- **Tearing down an address space.** It must be loaded on no CPU:
  `vmm.unloadRoot` has every CPU that still has it switch to the kernel's
  own page tables, before anything is freed. Nothing can load it again,
  because its threads are gone.

## Requests between CPUs

One CPU asks the others to do something, and waits until all have, in two
cases: flushing addresses from their TLBs, and letting go of an address
space (`ipi.zig`). The request arrives as an interrupt.

A CPU with interrupts off does not take it. If that CPU is in turn waiting
for the sender (spinning on a spinlock the sender holds, or waiting to send
a request of its own), the two would wait for each other for good. So the
work is not tied to the interrupt: **every loop that waits with interrupts
off looks for a pending request and does it on the spot.** There are two
such loops: waiting for a spinlock, and waiting for the answers to a
request. Several CPUs may send at once, each from a slot of its own, and a
CPU asked by several does each one's request (a bit per sender); a sender
waiting for answers does what others ask of it, so two that ask each other
both go on. This is why a request can be sent while holding any lock, and
why the work a request asks for must be safe anywhere in the kernel: it
touches only the CPU's own TLB and CR3.

Stopping the other CPUs for a crash report is separate and uses a
non-maskable interrupt: it must get through to a CPU that is stuck with
interrupts off, which may be the very thing being reported.

## What interrupt handlers may do

- Take spinlocks, wake threads, arm and cancel timers.
- Not block, not take a mutex, not allocate from the heap in a path that can
  be avoided (the heap lock is a spinlock, so it is safe, but it is slow).
- A handler does not switch threads itself. The timer's tick and the
  request of another CPU ask for a switch, which is made when the handler
  has returned and the CPU is back on the interrupted thread's stack
  (`thread.afterInterrupt`); handlers of interrupts that came in ring 0
  run on the CPU's interrupt stack, not the thread's.
- The interrupt stack has one other user: the heap, for the search of
  the free list and the growth an allocation needs when nothing is ready
  (`heap.zig`, `takeChunkAway` and `growAway`), with interrupts off and
  the heap lock held, so never while a handler is on it (`on_irq_stack`
  says so to both).

## Checks in the code

In builds with assertions (the default, and every test kernel), on one CPU
as on several:

- **Each CPU records the spinlocks it holds**, by rank, in its per-CPU
  structure (`lock_order.Stack`). Taking a lock whose rank is not after
  every lock held panics before the CPU spins on it, naming both; so does
  releasing a lock that is not the innermost. A wrong order is therefore
  found the first time the code runs, not the day two CPUs meet in it.
- **`block`, `yield`, `exit` and the context switch assert the count**:
  none held, or just the scheduler lock at the switch. So is sleeping with
  a spinlock held, and taking a mutex with one.
- **`WaitQueue.wait` asserts that the condition's lock is held** and is
  the only one; `wakeOne`, `wakeAll` and `waiting` that some lock is.
- The "held absurdly long" panic of `SpinLock` stays: with several CPUs it
  is how a deadlock that slipped past the ranks shows itself.

A CPU that is reporting a panic or a kernel fault stops checking: it prints
whatever it holds.

## The locks of a myfs volume

myfs's own code (`src/kernel/fs/myfs/`) takes no lock: its caller
decides who is in it at once. In the kernel (`fs/myfsfs.zig`) a mounted
volume has these locks, outermost first:

| Lock | Kind | Protects |
| --- | --- | --- |
| `commit_lock` | mutex | One commit at a time: held from the commit's first half to its end, across the time it lets changes in |
| `change` | mutex | The transaction: one change at a time (an operation that changes names, inodes, extents or the free-space map, a write-back of a file's pages into the volume) and the commit's two halves in memory (writing the tree and the map; ending it). Also the committer's notes (`noted`), the commits' gate and count, `statfs`'s counts |
| `tree` | reader-writer lock (`sync/rwlock.zig`), sleeping | The tree in memory and the volume's state the operations read. Shared: everything that only reads the volume (a lookup, a listing, a link's target, an inode not in the inode cache, a file's page filled from the disk, read-ahead), and the commit. Exclusive: a change, under `change`; letting old nodes go (`Tree.trim`) |
| `objects_lock` | mutex | Making a file's page-cache object (one at most an inode), and letting one go when there are too many |
| `fifo_lock` | mutex | The numbers of FIFOs' and sockets' names |
| A group of the file chains' (64 groups over 256 chains), of the object chains' (the same), the path cache's (`names_lock`) | spinlocks, rank `myfs_lists` | The `File`s nodes hold, by inode (each listed in its chain); the page-cache objects, by inode; the volume's cache of paths (`blockfs.Names`). Never two at once |
| An open file's | spinlock | The errors it has been told (`File.seen_errors`) |

A thread takes them in that order: `commit_lock`, `change`, then `tree`,
then `objects_lock` or `fifo_lock`, then one spinlock. The committer
takes its list of volumes' mutex (`list_lock`) before a volume's
`commit_lock`; mounting and unmounting take the table of mounts' mutex
before that. `blockfs.Mounted.lock` is not used by myfs.

**Why one change at a time, and no lock per inode.** The tree is one
B+tree, copied on write: every change dirties the path from its leaf to
the root, and may split or merge nodes on it. Two changes at once would
need a lock per node of the tree, taken down from the root and let go as
the change goes (btrfs's way), and a transaction both could join. A lock
per inode (Linux's `i_rwsem`) would serialize the changes to one
directory, but they would still take turns at the tree. So a change
holds `change` and `tree` exclusive from its checks to its last item.
That also makes every check hold until the change is made, and no order
of inode locks is needed: `rename` of two directories takes the same two
locks as any change, and Linux's `lock_rename` rule has nothing to order
here. What runs in parallel is everything that only reads: those take
`tree` shared and run together, also while the committer writes and
flushes.

**Readers of the tree in parallel.** A reader may read a node from the
disk and put it in the tree in memory: into its own buffer, decoded into
a node of its own, and hung on its parent's slot with a compare-and-swap
(two readers that read the same node keep the first; the other frees its
own). Nothing else a reader does changes the tree. The clock nodes are
aged by moves only when a node is read from the disk (`Tree.clock`), and
a node's last use is written only when it changes. Letting nodes go
(`trim`) is a change's, or, after a reader found too many in memory,
done under `change` and `tree` exclusive. What a reader finds (an item's
bytes) holds while it holds `tree`, so it copies it out before it lets
go. The extent a file's page was last found in is remembered by the
file's object (`ExtentHint`), not by the volume.

**The commit beside readers and changes.** The commit holds `change` and
`tree` shared while it writes the tree and the map: readers go on
meanwhile. Then it lets go of both and waits for the device (its flush
and its superblock, milliseconds) holding `commit_lock` only, so that
changes go on too, into the next transaction
([persistence](persistence.md#changes-while-a-commit-flushes)), and
takes `change` again to end it. A caller that waited for `commit_lock`
commits only if no commit begun after its own changes is on the medium
by then ([persistence](persistence.md#fsync)). Writing the dirty nodes changes only
what a reader does not look at (a node's `dirty` and `block`, a child's
pointer on the disk for a child that is in memory), and the nodes stay
in memory after the commit, clean, with their new blocks.

**`stat` without a lock of the volume.** Inodes are kept decoded in an
inode cache (`myfs/icache.zig`): one for every mounted volume, sized by
memory, its slots found by volume and inode number, each with a sequence
count, as Linux's seqlock. myfs tells the kernel of every inode it
writes or removes (`Volume.inode_hook`, called under `tree` exclusive),
and a reader that found one in the tree puts it in while it still holds
`tree` shared. A reader of the cache writes nothing: it reads a slot's
count, copies the slot, and takes the copy if the count is even and has
not moved; else it asks the tree.

A file's size and modification time, while pages written to it are not
yet in the volume, are its page-cache object's, looked up in its chain
under the chain's spinlock before the inode. The VFS asks a file's
metadata by the handle its cache of names kept (`vfs.Fs.file_meta`),
with no node made. So a `stat` of a name the cache of names has takes no
lock of myfs's at all but a spinlock of one object chain.

**Open files.** A node's `File` is listed in its chain under the chain's
spinlock, with `tree` held shared, and unlisted the same way. A change
that asks whether an inode is open (myfs's `KeepOpen`, under `tree`
exclusive) so sees every `File` made before it and none during it. A
last holder that finds its file an orphan frees it under `change` and
`tree` exclusive, if the volume still has it on its orphan list and no
other `File` of it is open.

A file's page-cache object (`filemap.FileObject`) has a `File` of its
own, the hold it has on its file, and that one is an open of the file
only for a mapping (`keepsFile`):

- An object that was never mapped keeps nothing. Whoever reads or writes
  through it has a `File` of their own, and its other holders (the
  volume, which keeps the pages; a commit writing them back; the
  releaser, which the last hold goes through) only write, and a write to
  a freed inode goes nowhere (`FileObject.gone`, set in the change that
  frees it). So the last close of a file removed while open frees its
  blocks itself, and `statfs` shows the room when `close` returns.
- An object that was mapped keeps its file while a region of a mapping
  or a call holds it (a page fault reads the file by the object's
  inode). The hold handed to the releaser is not one of those:
  `filemap.put` marks it in the same word as the count (`LEAVING`), the
  releaser takes mark and hold away in one step, and `filemap.users`
  reads both at once. So on several CPUs a region that goes during the
  question is seen as there or as gone, and the releaser's hold never as
  a user.
- A file a mapping outlives its descriptors on is freed when the
  mapping's hold has gone through the releaser: the object's `File` is
  then the last, and frees the orphan as any last holder does. An
  orphan's pages are not kept by the volume (`unkeep`, at the unlink and
  at every close that finds it still open), so that last hold always
  comes.

**Room for writes.** The room the volume has for pages written and not
yet written back is published after every change and commit
(`room_now`), so a `write` keeps room for its pages without a lock of
the volume (`keepRoom`).

**Changes take turns.** Every change takes the whole tree, and readers
take turns with it; what that costs shows in the columns for four
copies in [development](development.md#where-things-stand), and what would let
changes run in parallel is a task in the
[roadmap](todo.md#storage-and-filesystems).

## System calls and contention

The scalable commutativity rule ([research](research.md)) says: whenever two
calls commute (the result is the same whichever runs first, and nothing
later can tell), they can be implemented so that they share no written
memory, and then they scale. So for every pair of calls there is a question
with a definite answer: must they contend? The calls that exist today:

| Calls | Commute? | Contend today on | Verdict |
| --- | --- | --- | --- |
| `gettid`, with anything | Yes | Nothing | As it should be |
| `read` on different open files | Yes | Nothing for files whose pages the page cache has but a lock of a group of its hash chains, a moment a run of 16 pages, and one for the file's read-ahead table, a moment a call (the offset is the file's own; the descriptor table's lock, a moment, once a call); the cache's lock for a page to read from the disk, and on FAT32 the volume's mutex (on myfs its tree's lock, shared by such readers) | As it should be, while the chains' groups are many beside the CPUs |
| `write` to different files of one volume on a disk | Yes | On myfs a count of the volume's room (kept without a lock, `keepRoom`) and the cache's lock a page; the write-back, later, is a change of the volume (one at a time) | The write-backs take turns while myfs makes one change at a time |
| `stat` of different files of one myfs volume | Yes | Nothing of myfs's for a name the cache of names has (the inode cache and an object chain's lock); nothing of the VFS's: the path is walked once, its mount found by reading the mount table and held on a count of the CPU's own (`vfs.walk`, `vfs.pin`) | As it should be |
| Changes of names in different directories of one myfs volume | Yes | The volume's `change` mutex and its tree's lock: one change at a time (spinning for it, not asleep, while its holder runs; not across a commit's waits for the device) | One change at a time ([roadmap](todo.md#storage-and-filesystems)) |
| `read` twice on one open file | No: each moves the offset | The offset | Cannot be avoided |
| `write` to the console, twice | No: the order shows on the screen | Console lock | Cannot be avoided |
| `read` of the terminal, twice | No: who gets which line | Terminal lock, readers served in the order they asked | Cannot be avoided |
| `open` twice in one process | No: `open` returns the lowest free descriptor, so each sees the other | The descriptor-table lock | Cannot be avoided (POSIX) |
| `open` or `close` in different processes | Yes | Nothing shared, as a rule: each CPU allocates from its own heap and page caches | As it should be |
| `close` of different descriptors in one process | Yes | The descriptor-table lock | A lock per table is enough |
| `sched_yield` on different CPUs | Yes | Nothing when the caller's queue is empty (it returns without the scheduler lock) | As it should be |
| `exit` of unrelated processes | Yes | Process-tree lock, scheduler lock | One lock for the tree |
| `exit` of a child and of its parent | No: who inherits the grandchildren | Process-tree lock | Cannot be avoided |
| `fork` or `execve` in different processes | Yes | All of the above, and for `fork` the parent's address-space lock while its page tables are copied (the pages are shared copy-on-write) | As `exit` |
| Page faults, `mmap` and `munmap` of different ranges in one process | Yes | The address-space lock, for the length of a lookup and a page-table change: `munmap` lets it go before it flushes, a fault takes it once | One lock for each address space ([decisions](decisions.md#user-memory-a-list-of-regions-beside-the-page-tables-under-one-lock)) |

Not system calls, but on every CPU all the time: arming a timer takes the
timer lock, and a thread switch the scheduler lock. Both are global: one
timer queue, kept by CPU 0, and one scheduler lock over a ready queue for
each CPU
([decisions](decisions.md#a-ready-queue-for-each-cpu-under-one-scheduler-lock)).

## What has been checked

These protocols are checked as models: small descriptions of each
protocol's steps, tried in every order the steps can happen
(`tools/modelcheck`, models in `tests/models/`, run by `zig build
check-models`; see [testing](testing.md#model-checks)). For each rule
`tests/models/main.zig` also runs the model with the rule switched off,
which must fail:

| Model | Rule | With it | Without it |
| --- | --- | --- | --- |
| `sleep_wake.zig` | Check the condition and join the queue under the lock the waker takes | No wake-up is lost | A waiter sleeps for good |
| `sleep_wake.zig` | Hold the scheduler lock across the context switch | No thread runs on two CPUs | One does; or, woken "in place" while it is leaving its stack, one is never run again |
| `sleep_wake.zig` | Wake a blocked thread whose CPU idles on its stack in place | It carries on there | Put in the ready queue, it runs on two CPUs |
| `timeout.zig` | "Fired" before the wake and "finished" last | The waiter returns and is not touched afterwards | Unsynchronized, or one flag before the wake: a thread that has gone is woken. One flag after the wake: the waiter sleeps for good |
| `sleep_wake.zig`, `timeout.zig` | Wake before releasing the condition's lock | The woken thread is still there | With timeouts, a thread that has gone is woken. Without timeouts it happens to be safe |
| `mutex.zig` | Look at a mutex's owner and take it under one lock; spinners and arrivals take it free, a woken waiter that loses it waits at the head again and may ask for the hand-over | One owner at a time; every thread gets in every time | Two threads are inside at once; a woken waiter that looks and joins again in two steps sleeps on a free mutex for good |
| `rwlock.zig` | A reader-writer lock: look at its state and take it under one lock, the last reader out hands it to a writer waiting, and a spinner that gives up looks again before it joins a queue | A writer is alone inside; every thread gets in | In two steps a writer is inside with a reader; without the hand-over a writer waits for good; a spinner that joins without looking again sleeps on a free lock for good |
| `request.zig` | A request is marked ended only after its callback, and a submitter that lost the race to cancel waits for that | Ended once or cancelled once, never touched after its submitter returned | Marked ended before the callback: the callback uses a request whose submitter has gone |
| `names_grace.zig` | The cache of names: the store that takes an entry out, the read section's start and `synchronize`'s look at the counts sequentially consistent (an `xchg` and `lock xadd`; modelled with x86's store buffers) | No entry is read after it was freed | A release store taking it out (a plain `mov`) waits in the store buffer while `synchronize` reads an even count, and a lookup begun then reads the entry freed; so does a section begun with a plain store |
| `attrs_kept.zig` | A directory's permission bits and owner kept for the walk (`dirattrs.zig`): a change counts itself in and puts the machine's count up before its filesystem is asked; a walk that keeps what it asked reads the count before it asks and keeps nothing while a change is in progress; the writers of an entry's two words take turns and make the first none before the second is written; a walk reads the first, the second, the first again, then the count | A lookup takes two words one walk wrote; a walk is decided by bits and an owner the directory had while it walked | A first word left in place while the second is written, or not read again, pairs one walk's bits with another's owner, and so do writers that take no turns; a stamp read after the filesystem was asked, or kept while a change is in progress, or a count put up after the change, lets a walk be decided by what a change replaced before the walk began |
| `mount_pin.zig` | A mount held against its unmount: a walk counts itself on its CPU's count and looks at the slot's state again after, the unmount closes the slot and looks at the counts after, each with a locked instruction (`lock xadd`, `lock cmpxchg`; modelled with x86's store buffers) | No filesystem is used after its unmount took it apart; an unmount that finds a hold says `Busy` and the mount stays | A count put up with a plain store waits in the store buffer while the unmount reads 0; so does a slot closed with a plain store while the walk finds it live; a walk that looks only before it counts is unmounted under |
| `pivot.zig` | `pivot_root` for every process of its table (`process.pivotBegin`, `pivotEnd`): a narrowing waits for the pivot (`view.gate`); a child gets the view its parent has as it joins the list of processes; a walk that found nothing by a view that is its process's no more is made again; the old root's mounts leave the table after every process has its view | Every process of the table that had the old root, and a child made meanwhile, have the new one; no walk of a name both roots have finds nothing | A view put in between the pivot's look and its change keeps the old root, and so does a child given the view read when its fork began; a walk not made again, or the mounts taken out first, finds nothing |

A model is not the code: these results say the design holds, and each model
names the functions it describes so that the two can be kept in step, by
hand. The lock order is not modelled but enforced as the kernel runs (see
[checks](#checks-in-the-code)). The per-CPU rules and the TLB rules are
neither; they follow from reading the code.

The code itself is run on several CPUs at once by the whole suite on four
CPUs, and by tests made for it (programs on every CPU, a kernel stress
test, a TLB test, `/test/vmrace`'s threads changing one address space,
`/test/iostress`'s processes on the filesystems; see
[testing](testing.md#tests-and-several-cpus)), under emulation and, where
the host allows it, on real CPUs with KVM.
