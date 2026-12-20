//! The order spinlocks are taken in, and the record of which ones a CPU holds.
//!
//! Every spinlock has a rank (`docs/locking.md`, "Lock order"). A CPU may
//! take a lock only if its rank is higher than that of every lock it
//! already holds, so two CPUs can never wait for each other's locks. Each
//! CPU keeps the ranks of the locks it holds in a `Stack`; `spinlock.zig`
//! updates it and panics when the order is broken.
//!
//! Only the bookkeeping: no kernel dependencies, tested on the host.

/// What a lock protects, outermost first. Holding a lock, code may take
/// any lock further down the list and none further up or on the same line.
pub const Rank = enum(u8) {
    /// Parent and child links, descendant counts, reference counts and exit
    /// statuses of processes.
    process_tree = 1,
    /// One process's user page tables.
    address_space,
    /// One process's open files.
    descriptor_table,
    /// The System V shared memory segments (`shm.zig`): taken under the
    /// address-space lock as a mapping of one comes and goes, before a
    /// segment's memory object's lock.
    sysv_shm,
    /// A memory object's (`memfd.zig`): taken in a page fault, under the
    /// address-space lock.
    memory_object,
    /// The page cache (`pagecache.zig`): its index, its pages' states and
    /// the threads waiting for a busy page; never held across I/O. Pages
    /// and entries are allocated under it.
    cached_pages,
    /// A group of the page cache's hash chains (`pagecache_core.zig`, "The
    /// index"): taken inside the cache's lock to change a chain, or alone
    /// by a read of cached pages to find and pin a page.
    cached_index,
    /// A group of the VFS's cache of names (`names_core.zig`): taken
    /// with no other lock held, by a walk putting in what a filesystem
    /// said, a change removing an entry, and eviction; nothing is
    /// allocated or freed under it. Lookups take no lock.
    name_cache,
    /// A group of a myfs volume's chains (`fs/myfsfs.zig`): its open files
    /// and its files' page-cache objects by inode, its cache of paths.
    /// Taken under the volume's mutexes and reader-writer lock, never two
    /// at once; a page-cache object let go of under it may be handed to
    /// the releaser (a condition lock).
    myfs_lists,
    /// The FIFO table (`fifo.zig`): taken before a pipe's lock.
    fifo_table,
    /// Which epoll watches are on which open file (`epoll.zig`): taken by
    /// `epoll_ctl`, the close of an open file and of an epoll instance,
    /// before the instance's own lock.
    epoll_registry,
    /// A network card's receive queue (`pcinet.zig`): held while it
    /// gives a frame to the stack.
    net_rx,
    /// One TCP connection (`net/stack.zig`): its protocol state and
    /// buffers, its wait queue. Never two at once; a segment from one to
    /// another goes through a loopback queue.
    net_conn,
    /// The network stack's tables and the rest of its state
    /// (`net/stack.zig`): taken with a frame in hand, and inside a
    /// connection's lock to find, add or remove one.
    net_stack,
    /// One CPU's loopback queue (`net/stack.zig`): held only to put a
    /// datagram in or take one out. The card's transmit queue is a
    /// condition lock, after it.
    net_loop,
    /// An input device's ring whose driver is a process (`pcinput.zig`):
    /// held while the events it told of are given to the input layer,
    /// whose device lock (a condition lock) is taken inside it.
    input_rx,
    /// A condition some thread waits for, with the wait queue for it: the
    /// keyboard buffer, a mutex's owner. The default.
    condition,
    /// A second condition lock taken while one is held, in an order the
    /// caller keeps (by address): the second futex bucket of a `requeue`.
    condition_nested,
    /// The pollers' wait queue (`readiness.zig`), which objects tell of
    /// changes holding their own condition lock.
    readiness,
    /// An epoll instance's ready list, which a watched object's change
    /// puts a watch on holding the object's `readiness` lock.
    epoll_ready,
    /// The links of the fences' chains and the sync objects' fences
    /// (`drm/fence.zig`): held for one step of a walk along a chain, or
    /// to change a link or a sync object's fence; nothing is taken,
    /// allocated or freed under it. Innermost of what a fence's state is
    /// looked at under, a poller's lock and an epoll instance's among them.
    fence,
    /// The table of block devices (`block/registry.zig`): held only to
    /// add a device or look one up, taking nothing inside.
    block_registry,
    /// The ready queue and every thread's scheduling state. A CPU's timer
    /// is armed under it when a thread gets the CPU (`thread.switchToNext`),
    /// so the timer lock is taken here, below it.
    scheduler,
    /// The timer queue and the tick count.
    timer,
    /// One CPU's cache of free heap blocks (`heap.zig`). Never two at once.
    heap_cache,
    /// A region of kernel address space and its page tables: the heap, the
    /// kernel stacks, the device window. Never two of them at once.
    kernel_region,
    /// One CPU's cache of free pages (`pmm.zig`). Never two at once.
    page_cache,
    /// The page bitmaps.
    page_allocator,
    /// The random generator's state.
    random,
    /// The PCI configuration ports (`pci.zig`): one access, the address
    /// then the data; nothing is taken under it.
    pci_config,
    /// The serial port and the framebuffer console. Innermost, so anything
    /// may print.
    console,
};

/// The locks one CPU holds, in the order it took them.
pub const Stack = extern struct {
    /// Ranks of the locks held, innermost last.
    ranks: [capacity]u8 = @splat(0),
    len: u32 = 0,

    /// More than the deepest nesting the lock order allows for.
    pub const capacity = 32;

    pub const PushError = error{
        /// The lock's rank is not higher than that of the innermost lock held.
        OutOfOrder,
        /// More locks than `capacity`.
        TooDeep,
    };

    /// Record that a lock of `rank` is about to be taken. On error nothing
    /// is recorded.
    pub fn push(self: *Stack, rank: Rank) PushError!void {
        // (The innermost rank read here, not through `innermost`: every lock
        // taken comes through this, on top of the deepest stacks too.)
        if (self.len > 0 and @backingInt(rank) <= self.ranks[self.len - 1]) return error.OutOfOrder;
        if (self.len == capacity) return error.TooDeep;
        self.ranks[self.len] = @backingInt(rank);
        self.len += 1;
    }

    /// Record that the innermost lock, which must be of `rank`, was
    /// released. Fails, changing nothing, if the innermost lock is another
    /// one: locks are released in the opposite order they were taken in.
    pub fn pop(self: *Stack, rank: Rank) error{NotInnermost}!void {
        const inner = self.innermost() orelse return error.NotInnermost;
        if (inner != rank) return error.NotInnermost;
        self.len -= 1;
    }

    /// The rank of the lock taken last, or null if none is held.
    pub fn innermost(self: *const Stack) ?Rank {
        if (self.len == 0) return null;
        return @fromBackingInt(@intCast(self.ranks[self.len - 1]));
    }

    /// Number of locks held.
    pub fn count(self: *const Stack) usize {
        return self.len;
    }

    /// True if a lock of `rank` is held.
    pub fn holds(self: *const Stack, rank: Rank) bool {
        for (self.ranks[0..self.len]) |r| {
            if (r == @backingInt(rank)) return true;
        }
        return false;
    }
};
