//! The driver interface: what a driver gets from the kernel, and the
//! only way a driver reaches it.
//!
//! One versioned `extern struct` of C-ABI functions, in a file that
//! imports nothing of the kernel. A driver is written against this
//! struct and nothing else, so the same driver can be linked into the
//! kernel or loaded as a binary of its own later. The kernel builds the
//! instance (`kernel/driver_impl.zig`) and hands a pointer to it to each
//! driver's probe.
//!
//! A driver that needs something the interface does not offer asks for
//! it to be added and `VERSION` raised; a driver checks the version it
//! is given and refuses an interface it was not written for.

/// The version of the interface this file describes.
pub const VERSION: u32 = 1;

/// A PCI device the PCI core found: its bus address and its IDs.
pub const Device = extern struct {
    bus: u8,
    dev: u8,
    func: u8,
    vendor: u16,
    device: u16,
    class: u8,
    subclass: u8,
    progif: u8,
};

/// What the machine is, as a driver's probe is told: the CPUs the
/// bootloader found, for the drivers that size their queues by them.
pub const Boot = struct {
    cpus: usize,
};

/// What a driver matches: a vendor with its device ids, or a class with
/// its subclass and programming interface. A driver declares the match
/// it is found by; the PCI core calls its probe for the devices found
/// that it matches.
pub const Match = union(enum) {
    ids: struct { vendor: u16, ids: []const u16 },
    class: struct { class: u8, subclass: u8, progif: u8 },
};

/// The rank a driver's lock is taken with: the kernel's lock-order
/// table knows every lock's rank and checks they are taken in order.
/// The ranks a driver can ask for; the kernel maps them onto its own.
pub const Rank = enum(u8) {
    /// A lock no other lock of the driver is taken under.
    condition,
    /// A network card's receive queue: held while a frame is given to
    /// the stack, as the kernel's own cards take it.
    net_rx,
};

/// The levels a driver's log lines come at, as `std.log` names them.
pub const Level = enum(u8) {
    err,
    warn,
    info,
    debug,
};

/// The interface: the functions a driver calls, and nothing else. A
/// driver keeps the pointer it is given and calls through it.
pub const Api = extern struct {
    /// The version of the interface the kernel runs: a driver refuses
    /// one it was not written for.
    version: u32,

    /// The physical base address of the device's BAR `idx`.
    pci_bar: *const fn (d: Device, idx: u8) callconv(.c) u64,
    /// Let the device respond to memory and perform DMA.
    pci_bus_master: *const fn (d: Device) callconv(.c) void,
    /// Map `size` bytes of device registers at the physical `phys`: the
    /// pointer the driver reads and writes them through.
    map_registers: *const fn (phys: u64, size: usize) callconv(.c) usize,

    /// The device's MSI-X: its table is found, a vector of the device's
    /// own is given out (not a fixed one), the table's entry `entry` is
    /// routed to that vector, and the table is enabled. `handler` is
    /// called on that vector, with nothing to tell it which. True when
    /// the device has MSI-X and the vector was given.
    msix_setup: *const fn (d: Device, entry: u16, handler: *const fn () callconv(.c) void) callconv(.c) bool,

    /// A page of memory for the device to DMA to or from, zeroed: its
    /// physical address, or 0 when there is none (as the kernel's own
    /// memory keeps it, 0 is no page).
    alloc_page: *const fn () callconv(.c) u64,
    /// The kernel's address of the page at the physical `phys`.
    page_address: *const fn (phys: u64) callconv(.c) usize,

    /// A spinlock of the given rank, kept by the kernel: its handle, or
    /// null when none is left.
    lock_new: *const fn (rank: Rank) callconv(.c) ?*anyopaque,
    /// Take the lock: interrupts are off while it is held. What comes
    /// back goes to `lock_release`.
    lock_acquire: *const fn (l: ?*anyopaque) callconv(.c) u64,
    /// Give the lock back, with what `lock_acquire` returned.
    lock_release: *const fn (l: ?*anyopaque, flags: u64) callconv(.c) void,

    /// A thread running `entry`: its handle, or null when none could be
    /// started.
    thread_spawn: *const fn (entry: *const fn () callconv(.c) void) callconv(.c) ?*anyopaque,
    /// Wake the thread whose handle came from `thread_spawn`.
    thread_wake: *const fn (t: ?*anyopaque) callconv(.c) void,
    /// Wait: interrupts off, block until `check` says true (given `arg`),
    /// then interrupts on again.
    wait_while: *const fn (check: *const fn (?*anyopaque) callconv(.c) bool, arg: ?*anyopaque) callconv(.c) void,
    /// Run another thread of this CPU's when one is waiting, and never
    /// sleep: what a polling thread does when its budget runs out.
    thread_yield: *const fn () callconv(.c) void,

    /// A line of log at a level, already formatted, NUL-terminated.
    log: *const fn (level: Level, msg: [*:0]const u8) callconv(.c) void,

    /// A network device: its name, its Ethernet address (`mac`, 6
    /// bytes), and how to send a frame (true when it was handed to the
    /// device), whether its link is up, and to take what it has
    /// received without waiting for the interrupt. The card's handle,
    /// or null when no slot is left.
    netdev_register: *const fn (
        name: [*:0]const u8,
        mac: [*]const u8,
        send: *const fn (data: [*]const u8, len: usize) callconv(.c) bool,
        link_up: *const fn () callconv(.c) bool,
        poll: *const fn () callconv(.c) void,
    ) callconv(.c) ?*anyopaque,
    /// A frame received on the card whose handle came from
    /// `netdev_register`.
    netdev_deliver: *const fn (card: ?*anyopaque, data: [*]const u8, len: usize) callconv(.c) void,
    /// The card's link went down (`up` false) or came up.
    netdev_link_changed: *const fn (card: ?*anyopaque, up: bool) callconv(.c) void,
};
