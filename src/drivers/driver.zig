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

/// The version of the interface this file describes. 2: a word of the
/// device's configuration space (`pci_config_read`), and a network
/// card's counters (`netdev_counters`). 3: input devices
/// (`input_register`, `input_report`). 4: the clock (`clock_ns`), for a
/// driver that waits on its device within a deadline. 5: disks
/// (`block_register`, `block_complete`, `block_ready`, `block_counters`).
/// 6: displays (`gpu_register`, `gpu_complete`, `gpu_outputs`, `gpu_data`,
/// `gpu_counters`).
pub const VERSION: u32 = 6;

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
/// An `extern struct`, like `Device`, so a driver loaded as a binary of
/// its own is handed it through the C calling convention.
pub const Boot = extern struct {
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

    /// `size` (1, 2 or 4) bytes of the device's configuration space at
    /// `offset` (below 256, aligned to its size): where a device says
    /// what it has (its capabilities). Reads only.
    pci_config_read: *const fn (d: Device, offset: u16, size: u8) callconv(.c) u32,
    /// Where the card whose handle came from `netdev_register` keeps its
    /// counters (`NetCounters`), which the kernel reads for its tests and
    /// benchmarks and never relies on: null when it has no such place.
    netdev_counters: *const fn (card: ?*anyopaque) callconv(.c) ?*NetCounters,

    /// An input device (`/dev/input/event<N>`) for what `desc` says it
    /// is: its handle, or null when none could be made. A driver makes
    /// one per device it drives.
    input_register: *const fn (desc: *const InputDescription) callconv(.c) ?*anyopaque,
    /// A value of the input device whose handle came from
    /// `input_register`: an event, or the end of a packet (`EV_SYN`,
    /// `SYN_REPORT`), as Linux's `input_event` takes them.
    input_report: *const fn (dev: ?*anyopaque, type: u16, code: u16, value: i32) callconv(.c) void,

    /// The monotonic clock, in nanoseconds since some moment of the boot:
    /// for deadlines.
    clock_ns: *const fn () callconv(.c) u64,

    /// A disk: what it is (`desc`), and the driver's function that is
    /// handed each request (`BlockRequest`) and says whether it took it
    /// (false: no room now; it is handed again later). The disk's handle,
    /// or null when none could be made (or the disk the kernel has is
    /// another). Only a driver that runs as a process has disks.
    block_register: *const fn (
        desc: *const BlockDescription,
        submit: *const fn (req: *const BlockRequest) callconv(.c) bool,
    ) callconv(.c) ?*anyopaque,
    /// A request of the disk whose handle came from `block_register`
    /// ended, by its tag: with 0, or a block-layer error's code (1 out
    /// of range, 3 an I/O error, 4 read-only, 5 no device).
    block_complete: *const fn (disk: ?*anyopaque, tag: u32, status: u16) callconv(.c) void,
    /// The disk serves requests: the kernel may wait for this.
    block_ready: *const fn (disk: ?*anyopaque) callconv(.c) void,
    /// Where the disk whose handle came from `block_register` keeps its
    /// driver's counters (`BlockCounters`), which the kernel reads for its
    /// tests and benchmarks and never relies on: null when it has no such
    /// place.
    block_counters: *const fn (disk: ?*anyopaque) callconv(.c) ?*BlockCounters,

    /// A display: what it is (`desc`), and the driver's function that is
    /// handed each request (`GpuRequest`) and says whether it took it
    /// (false: no room now; it is handed again later). The display's
    /// handle, or null when none could be made (or the display the kernel
    /// has is another). Only a driver that runs as a process has displays.
    gpu_register: *const fn (
        desc: *const GpuDescription,
        submit: *const fn (req: *const GpuRequest) callconv(.c) bool,
    ) callconv(.c) ?*anyopaque,
    /// A request of the display whose handle came from `gpu_register`
    /// ended, by its tag: with 0 or an error (`pcidev_uapi.zig`'s
    /// `GPU_REFUSED` and those after it), and its answer (`value`).
    gpu_complete: *const fn (gpu: ?*anyopaque, tag: u32, status: u32, value: u64) callconv(.c) void,
    /// What the display's outputs are now (`announce` set for a change the
    /// device told of, which programs are told of in turn).
    gpu_outputs: *const fn (gpu: ?*anyopaque, outputs: *const GpuOutputs) callconv(.c) void,
    /// Where the data of a capability set asked for is written: 4096 bytes.
    gpu_data: *const fn (gpu: ?*anyopaque) callconv(.c) ?[*]u8,
    /// Where the display keeps its driver's counters (`GpuCounters`), which
    /// the kernel reads for its tests and never relies on.
    gpu_counters: *const fn (gpu: ?*anyopaque) callconv(.c) ?*GpuCounters,
};

/// What a disk's driver did, counted from its start, kept where the
/// kernel can read it (`block_counters`). Each driver counts what its
/// device has; a driver whose device has no such thing leaves it 0.
pub const BlockCounters = extern struct {
    /// Commands sent to the device (each send again counted), and the
    /// most in flight at once.
    commands: u64 = 0,
    peak_in_flight: u64 = 0,
    /// Completions taken by the interrupt's handler, and found by the
    /// driver looking without one.
    by_interrupt: u64 = 0,
    by_poll: u64 = 0,
    /// Doorbells rung: one for each batch of commands on a queue.
    doorbells: u64 = 0,
    /// Flushes sent, and writes with Force Unit Access.
    flushes: u64 = 0,
    fua_writes: u64 = 0,
    /// Commands sent again for their status or after a reset, aborts
    /// sent, controller resets, requests failed (each once).
    retries: u64 = 0,
    aborts: u64 = 0,
    resets: u64 = 0,
    failures: u64 = 0,
    /// 1 once the device has been given up on.
    given_up: u64 = 0,
    /// Its queues of commands, and how each command's data is described
    /// to it (1: one descriptor for the whole run of bus addresses).
    queues: u64 = 0,
    one_descriptor: u64 = 0,
    /// Commands sent on each of its first four queues.
    queue_commands: [4]u64 = @splat(0),
    /// What the test kernel's faults did (`test_control`): those not done
    /// yet, the Abort commands sent for a command whose completion was
    /// lost, and the resets that ended it.
    faults_left: u64 = 0,
    lost_aborts: u64 = 0,
    lost_resets: u64 = 0,
    /// The test kernel's requests (`test_control[0]`) the driver has
    /// taken in.
    control_seen: u64 = 0,
    /// The driver's looks before it waits (`driver_proc.zig`'s
    /// `pollBlock`): the time spent in them, and the waits they made
    /// unnecessary.
    poll_ns: u64 = 0,
    poll_found: u64 = 0,
    /// Written by the test kernel only, and read only by a driver built
    /// for the tests (a driver that ships never looks): the faults it is
    /// to make (see `nvme_driver.zig`, "The test kernel's faults").
    test_control: [8]u64 = @splat(0),
};

/// What an input device is, as its driver tells it (`input_register`):
/// Linux's evdev's terms, laid out for the C ABI. The strings end at
/// their first NUL (or fill their array); each bit map has bit `n` in
/// word `n / 64`.
pub const InputDescription = extern struct {
    name: [80]u8 = @splat(0),
    phys: [32]u8 = @splat(0),
    uniq: [80]u8 = @splat(0),
    /// `struct input_id`: bus type, vendor, product, version.
    bustype: u16 = 0,
    vendor: u16 = 0,
    product: u16 = 0,
    version: u16 = 0,
    /// The event types it reports, and the codes of each.
    ev: [1]u64 = @splat(0),
    key: [12]u64 = @splat(0),
    rel: [1]u64 = @splat(0),
    abs: [1]u64 = @splat(0),
    msc: [1]u64 = @splat(0),
    led: [1]u64 = @splat(0),
    snd: [1]u64 = @splat(0),
    ff: [2]u64 = @splat(0),
    sw: [1]u64 = @splat(0),
    /// Its properties (`INPUT_PROP_*`).
    prop: [1]u64 = @splat(0),
    /// Each absolute axis's `struct input_absinfo`: value, minimum,
    /// maximum, fuzz, flat, resolution.
    absinfo: [64][6]i32 = @splat(@splat(0)),

    /// Bit `n` of `words` set.
    pub fn set(words: []u64, n: usize) void {
        if (n / 64 < words.len) words[n / 64] |= @as(u64, 1) << @intCast(n % 64);
    }

    /// Whether bit `n` of `words` is set.
    pub fn has(words: []const u64, n: usize) bool {
        return n / 64 < words.len and words[n / 64] & (@as(u64, 1) << @intCast(n % 64)) != 0;
    }
};

/// What a network card's driver did, counted from its start, kept where
/// the kernel can read it (`netdev_counters`). Each driver counts what
/// its device has; a driver whose device has no such thing leaves it 0.
pub const NetCounters = extern struct {
    /// Interrupts its handler was run for.
    interrupts: u64 = 0,
    /// Frames taken from the device's receive ring.
    frames: u64 = 0,
    /// Rounds of at most its budget of frames, and those that used all
    /// of it (more was waiting); the most frames one round took.
    rounds: u64 = 0,
    budget_spent: u64 = 0,
    most_in_round: u64 = 0,
    /// The receive queue's interrupt turned off (the driver's thread
    /// given the queue) and on again (the ring empty): equal when the
    /// thread is idle.
    irq_off: u64 = 0,
    irq_on: u64 = 0,
    /// Frames found in the ring just after the interrupt came back on.
    rearmed_busy: u64 = 0,
    /// Times the link went down or came up.
    link_changes: u64 = 0,
    /// Frames sent, and refused for a full ring.
    sent: u64 = 0,
    send_busy: u64 = 0,
};

/// Magic in the first field of a driver descriptor: `MYOS`, little
/// endian. A driver loaded as a binary of its own begins with it, and
/// the kernel refuses an image that does not carry it.
pub const DESCRIPTOR_MAGIC: u32 = 0x534F_594D;

/// Most device ids a driver's descriptor names: a driver matches at most
/// this many device ids of its vendor. `descriptor` cuts a longer match
/// to the first of them.
pub const MAX_DEVICE_IDS: usize = 8;

/// Which kind of match a descriptor carries.
pub const MatchKind = enum(u32) {
    /// A vendor with its device ids.
    ids,
    /// A class with its subclass and programming interface.
    class,
};

/// What a driver loaded as a binary of its own declares about itself, in
/// a section of its own (`.myos_driver`): the magic that says it is one,
/// the interface version it was written for, and the match the PCI core
/// binds it by. The kernel reads this from the loaded image before it
/// calls the entry point, and refuses an image it does not run.
///
/// An `extern struct` with the match flattened into fields the C ABI
/// lays out: `Match`'s tagged union and slice have no guaranteed
/// in-memory representation, so they cannot cross into a loaded image.
/// `descriptor` builds one from a driver's `Match`.
pub const Descriptor = extern struct {
    /// `DESCRIPTOR_MAGIC`: the first thing the kernel checks.
    magic: u32,
    /// The interface version this driver was written for (`VERSION`).
    version: u32,
    /// Which of `vendor`/`ids` or `class`/`subclass`/`progif` the match
    /// below uses.
    kind: MatchKind,
    /// For an ids match: the vendor the device ids belong to.
    vendor: u16,
    /// For an ids match: how many of `ids` are device ids.
    n_ids: u16,
    /// For an ids match: the device ids, `n_ids` of them.
    ids: [MAX_DEVICE_IDS]u16,
    /// For a class match: the class code.
    class: u8,
    /// For a class match: the subclass code.
    subclass: u8,
    /// For a class match: the programming interface.
    progif: u8,
};

/// The descriptor a driver's match and this interface's version make, for
/// the driver to export in `.myos_driver`. A match naming more than
/// `MAX_DEVICE_IDS` device ids is cut to the first of them.
pub fn descriptor(m: Match) Descriptor {
    var d: Descriptor = .{
        .magic = DESCRIPTOR_MAGIC,
        .version = VERSION,
        .kind = .ids,
        .vendor = 0,
        .n_ids = 0,
        .ids = undefined,
        .class = 0,
        .subclass = 0,
        .progif = 0,
    };
    var i: usize = 0;
    while (i < MAX_DEVICE_IDS) : (i += 1) d.ids[i] = 0;
    switch (m) {
        .ids => |by_ids| {
            d.kind = .ids;
            d.vendor = by_ids.vendor;
            d.n_ids = @intCast(@min(by_ids.ids.len, MAX_DEVICE_IDS));
            for (by_ids.ids[0..d.n_ids], 0..) |id, k| d.ids[k] = id;
        },
        .class => |by_class| {
            d.kind = .class;
            d.class = by_class.class;
            d.subclass = by_class.subclass;
            d.progif = by_class.progif;
        },
    }
    return d;
}

/// What a disk is, as its driver tells it (`block_register`).
pub const BlockDescription = extern struct {
    /// Bytes in a block: a power of two from 512 to 4096.
    block_size: u32,
    /// The most blocks one request may have (a page at least).
    max_blocks: u32,
    /// Its blocks.
    blocks: u64,
    /// What it says it is: printable ASCII, NUL after it.
    model: [40]u8 = @splat(0),
};

/// What a request of a disk asks (`BlockRequest.op`).
pub const BlockOp = enum(u8) {
    read = 1,
    write = 2,
    /// A write on the medium when it ends.
    write_fua = 3,
    /// Everything written before on the medium when it ends; no data.
    flush = 4,
    _,
};

/// A request handed to a disk's driver: `count` blocks from `lba`, its
/// data at the bus addresses `iova` to `iova + bytes` (one run; for a
/// read the device writes there, for a write it reads), ended with
/// `block_complete` and its `tag`.
pub const BlockRequest = extern struct {
    tag: u32,
    op: BlockOp,
    _pad: [3]u8 = @splat(0),
    count: u32,
    bytes: u32,
    lba: u64,
    iova: u64,
};

/// What a display is, as its driver tells it (`gpu_register`).
pub const GpuDescription = extern struct {
    /// Its outputs, 1 to 16.
    outputs: u32,
    /// What it does: EDIDs (1), a 3D side (2), contexts of a chosen
    /// capability set (4), blob resources (8).
    features: u32,
    /// Its capability sets, `n_capsets` of them.
    n_capsets: u32,
    /// The bits of bus address the device's DMA reaches (Linux's
    /// `dma_set_mask`): 38 at least, where the display's bus addresses
    /// end, to 64.
    dma_bits: u32 = 0,
    capsets: [8]GpuCapset = @splat(.{}),
};

pub const GpuCapset = extern struct { id: u32 = 0, max_version: u32 = 0, max_size: u32 = 0, _pad: u32 = 0 };

/// What each output of a display is now (`gpu_outputs`): whether the
/// host shows it, the size it gives it, and its EDID's bytes.
pub const GpuOutputs = extern struct {
    announce: u32 = 0,
    n: u32 = 0,
    outputs: [16]GpuOutput = @splat(.{}),
};

pub const GpuOutput = extern struct {
    enabled: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    edid_len: u32 = 0,
    edid: [1024]u8 = @splat(0),
};

/// A request handed to a display's driver (`pcidev_uapi.zig`'s `GPU_*`
/// say what each asks and which fields it uses), ended with
/// `gpu_complete` and its `tag`. Memory it names is at the bus addresses
/// `iova` to `iova + bytes`, one run.
pub const GpuRequest = extern struct {
    tag: u32 = 0,
    op: u32 = 0,
    resource: u32 = 0,
    ctx: u32 = 0,
    flags: u32 = 0,
    head: u32 = 0,
    ring: u32 = 0,
    format: u32 = 0,
    /// A rectangle (`x`, `y`, `w`, `h`), or a box with `z` and `d`.
    x: u32 = 0,
    y: u32 = 0,
    w: u32 = 0,
    h: u32 = 0,
    z: u32 = 0,
    d: u32 = 0,
    /// A 3D resource's: Gallium's terms.
    target: u32 = 0,
    bind: u32 = 0,
    depth: u32 = 0,
    array_size: u32 = 0,
    last_level: u32 = 0,
    nr_samples: u32 = 0,
    res_flags: u32 = 0,
    /// A 3D transfer's.
    level: u32 = 0,
    stride: u32 = 0,
    layer_stride: u32 = 0,
    /// A capability set asked for.
    capset: u32 = 0,
    version: u32 = 0,
    /// A blob's.
    blob_mem: u32 = 0,
    blob_flags: u32 = 0,
    offset: u64 = 0,
    iova: u64 = 0,
    bytes: u64 = 0,
    blob_id: u64 = 0,
    size: u64 = 0,
    /// The answer, where one has one (a mapped blob's `map_info`).
    value: u64 = 0,
    /// A context's name, for the host's logs: `name_len` bytes.
    name_len: u32 = 0,
    _pad: u32 = 0,
    name: [64]u8 = @splat(0),
};

/// What a display's driver did, counted from its start, kept where the
/// kernel can read it (`gpu_counters`), for the tests and never relied on.
pub const GpuCounters = extern struct {
    /// Commands sent to the device, those it refused, and the most in
    /// flight at once.
    commands: u64 = 0,
    refused: u64 = 0,
    peak_in_flight: u64 = 0,
    /// Command streams sent with a fence, and the fences answered.
    submitted: u64 = 0,
    fences: u64 = 0,
    /// Changes of the outputs the device told of.
    config_changes: u64 = 0,
    /// Answers taken in, and the queue's interrupts (fewer: the driver
    /// takes answers as it looks too).
    answers: u64 = 0,
    interrupts: u64 = 0,
    /// Times the device was told of the queue again, a command unanswered.
    renotified: u64 = 0,
};
