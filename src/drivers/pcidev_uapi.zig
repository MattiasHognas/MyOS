//! A PCI device handed to a process: what its descriptor's calls take
//! and give, shared by the kernel (`kernel/pcidev.zig`) and the drivers
//! that run as processes (`driver_proc.zig`). MyOS's own: Linux has no
//! such device (its VFIO is the nearest), so nothing of Linux's ABI is
//! touched. Imports nothing.
//!
//! The device's node is `/dev/bus/pci/<domain>:<bus>:<dev>.<func>`, a
//! character device of major `MAJOR` whose minor is the bus, device and
//! function. Opening it claims the device for the descriptor (`EBUSY` if
//! another has it); then:
//!
//! - `mmap` at `barOffset(i)`: BAR `i`'s registers, uncached;
//! - `ioctl(DMA_ALLOC)`: memory for DMA, zeroed, whose bus address the
//!   device is told and which `mmap` at its `offset` maps;
//! - `ioctl(IRQ_ENABLE)`: the device's MSI (or an MSI-X entry) to the
//!   kernel, and from then on `read` of 8 bytes gives how many interrupts
//!   came since the last read (waiting while none has), of 16 those of
//!   each MSI-X entry apart, and `poll` and
//!   `epoll` say the descriptor is readable while one has;
//! - `ioctl(NET_ATTACH)`, `ioctl(NET_KICK)`, `ioctl(NET_LINK)`: for a
//!   network card, the kernel's network stack on the other side of
//!   memory the two share (below, "A network card");
//! - `ioctl(INPUT_ATTACH)`, `ioctl(INPUT_KICK)`, `ioctl(INPUT_READY)`: for
//!   the input devices a driver drives, the kernel's input layer on the
//!   other side of memory the two share (below, "An input device");
//! - `ioctl(BLOCK_ATTACH)`, `ioctl(BLOCK_KICK)`, `ioctl(BLOCK_READY)`: for a
//!   disk, the kernel's block device on the other side of memory the two
//!   share (below, "A disk");
//! - `ioctl(GPU_ATTACH)`, `ioctl(GPU_KICK)`, `ioctl(GPU_OUTPUTS)`: for a
//!   display, DRM's card on the other side of memory the two share (below,
//!   "A display");
//! - `ioctl(NODE_ATTACH)`, `ioctl(NODE_KICK)`: a device node of the
//!   driver's own, whose `open`s and `ioctl`s the kernel forwards to it
//!   through memory the two share (below, "A device node");
//! - `ioctl(WIFI_ATTACH)`, `ioctl(WIFI_KICK)`: for a Wi-Fi radio, the
//!   kernel's 802.11 station layer on the other side of memory the two
//!   share (below, "A Wi-Fi radio");
//! - `ioctl(BUS_MASTER)`: the device may answer to memory and do DMA;
//! - `ioctl(CONFIG_READ)`: a word of its configuration space;
//! - `ioctl(FAULTS)`: the IOMMU's faults for it since it was claimed;
//! - `ioctl(PORT)`: a read or write of an I/O-port BAR.
//!
//! The device is given back when the descriptor and every mapping of it
//! are gone, the process's end among the ways: stopped (its DMA and
//! interrupts off), its configuration as it was before the claim, its
//! IOMMU domain and DMA memory freed.

/// The device nodes' major: one of the numbers Linux keeps for local use
/// (`devices.txt`: 240-254 char, "LOCAL/EXPERIMENTAL USE").
pub const MAJOR: u32 = 240;

/// The minor of the device at `bus:dev.func` (segment 0).
pub fn minorOf(bus: u8, dev: u8, func: u8) u32 {
    return (@as(u32, bus) << 8) | (@as(u32, dev) << 3) | func;
}

/// The `mmap` offset of BAR `i` (0-5).
pub fn barOffset(i: u8) u64 {
    return (@as(u64, i) + 1) << REGION_SHIFT;
}

pub const REGION_SHIFT = 40;
/// Where the DMA memory's offsets begin: this and the bus address.
pub const DMA_OFFSET: u64 = 8 << REGION_SHIFT;

/// The memory for DMA a process may pin is charged to its
/// `RLIMIT_MEMLOCK` (8 MiB by default), as Linux's VFIO charges it
/// (`kernel/pcidev.zig`); this many bytes of it are at the low bus
/// addresses, from `DMA_BASE` up, where a device of little reach reaches.
pub const DMA_LOW: u64 = 8 << 20;
/// The first bus address given out. The rest are above it, in the order
/// they are asked for.
pub const DMA_BASE: u64 = 0x10_0000;
/// The most separate allocations of DMA memory one claim makes: a
/// virtio-net card's two queues of 128 buffers, two to a page, and the
/// queues' own pages are 132.
pub const DMA_PAGES = 256;
/// Where the low bus addresses end: `DMA_LOW` and a page between each
/// of `DMA_PAGES` allocations.
pub const DMA_LOW_END: u64 = DMA_BASE + DMA_LOW + DMA_PAGES * 4096;
/// Memory past the low addresses (a limit raised above `DMA_LOW`) is
/// given out from here up, above any DRM node's window (`drmWindow`)
/// and below the IOMMU's end: a device that pins that much reaches 39
/// bits, as GPUs do.
pub const DMA_HIGH_BASE: u64 = 1 << 38;
pub const DMA_BUS_END: u64 = DRM_BUS_END;

/// Where an allocation of `len` bytes goes, the next low address being
/// `low` and the next high one `high`: low while it fits there, else
/// high; null when neither has room.
pub fn dmaPlace(low: u64, high: u64, len: u64) ?u64 {
    if (len <= DMA_LOW_END and low <= DMA_LOW_END - len) return low;
    if (high < DMA_BUS_END and len <= DMA_BUS_END - high) return high;
    return null;
}

/// How a driver program ends when its device cannot be driven as it is
/// (`EX_CONFIG` of `sysexits.h`): whoever started it does not start it
/// again.
pub const DRIVER_UNUSABLE: u8 = 78;

/// What a BAR is.
pub const BAR_MEM: u32 = 1;
pub const BAR_IO: u32 = 2;
pub const BAR_64: u32 = 4;
pub const BAR_PREFETCH: u32 = 8;

pub const Bar = extern struct {
    size: u64,
    flags: u32,
    _pad: u32 = 0,
};

/// `INFO`: the device's ids, its BARs, and how its interrupts come.
pub const Info = extern struct {
    vendor: u16,
    device: u16,
    class: u8,
    subclass: u8,
    progif: u8,
    /// 1 for MSI, 2 for MSI-X, 0 for neither (INTx is not handed out).
    irq: u8,
    /// Where it is: bus, device, function (segment 0).
    bus: u8,
    dev: u8,
    func: u8,
    _pad: [5]u8 = @splat(0),
    bars: [6]Bar,
};

/// `DMA_ALLOC`: `size` bytes asked for (rounded up to pages); the bus
/// address of the first, and the `mmap` offset that maps them.
pub const DmaAlloc = extern struct {
    size: u64,
    iova: u64 = 0,
    offset: u64 = 0,
};

/// `CONFIG_READ`: `size` (1, 2 or 4) bytes at `offset` (below 256).
pub const ConfigRead = extern struct {
    offset: u32,
    size: u32,
    value: u32 = 0,
    _pad: u32 = 0,
};

/// `FAULTS`: how many, and the last's bus address, reason and kind.
pub const Faults = extern struct {
    count: u64 = 0,
    address: u64 = 0,
    reason: u32 = 0,
    write: u32 = 0,
};

/// `PORT`: `size` (1, 2 or 4) bytes at `offset` of the I/O BAR `bar`,
/// read into `value` or (with `write` 1) written from it.
pub const Port = extern struct {
    bar: u32,
    offset: u32,
    size: u32,
    write: u32,
    value: u32 = 0,
    _pad: u32 = 0,
};

/// The type byte of its `ioctl` numbers: unused by Linux's devices, and
/// only ever asked of this device's descriptors.
pub const IOC_TYPE: u32 = 0xE7;

fn ioc(dir: u32, nr: u32, size: u32) u32 {
    return (dir << 30) | (size << 16) | (IOC_TYPE << 8) | nr;
}

const R = 2;
const W = 1;

pub const INFO = ioc(R, 0, @sizeOf(Info));
pub const DMA_ALLOC = ioc(R | W, 1, @sizeOf(DmaAlloc));
pub const IRQ_ENABLE = ioc(0, 2, 0);
pub const BUS_MASTER = ioc(0, 3, 0);
pub const CONFIG_READ = ioc(R | W, 4, @sizeOf(ConfigRead));
pub const FAULTS = ioc(R, 5, @sizeOf(Faults));
pub const PORT = ioc(R | W, 6, @sizeOf(Port));
pub const NET_ATTACH = ioc(R | W, 7, @sizeOf(NetAttach));
pub const NET_KICK = ioc(0, 8, 0);
pub const NET_LINK = ioc(0, 9, 0);

/// `IRQ_ENABLE`'s argument: 0 for MSI where the device has it (MSI-X
/// entry 0 where it has only that), `IRQ_MSIX` for MSI-X entry 0 where
/// it has MSI-X (MSI where it has only that). A driver written for one
/// of the two asks for it. With `IRQ_MSIX`, the entry `n` (below
/// `IRQ_ENTRIES`) is asked for by `n << 8`: each entry is enabled on a
/// vector of its own, and `read` of 16 bytes or more tells each entry's
/// interrupts apart.
pub const IRQ_MSIX: u64 = 1;
/// The MSI-X entries a process may have: a queue's, and a device's
/// own events' (a virtio device's configuration).
pub const IRQ_ENTRIES = 2;

// A network card whose driver is the process.
//
// The kernel's network stack is on the other side: the device's slot
// has a network device of the kernel's (made for it by whoever starts
// the driver, `kernel/driver_programs.zig`), and the process attaches
// to it with `NET_ATTACH`, which gives the card's Ethernet address and
// link and makes the memory the two share, `mmap` at `NET_OFFSET`:
//
// - a header (`NetHeader`, the first page) of four counters and the
//   lengths of the frames in the slots;
// - `NET_SLOTS` buffers of `NET_BUF` bytes for frames to send (the
//   kernel fills them, the process sends them), then as many for frames
//   received (the process fills them, the kernel takes them in).
//
// Each direction is a ring of one producer and one consumer, its two
// counters free-running (they wrap at 2^32; the slot is the counter
// modulo `NET_SLOTS`): the producer fills the slot at its counter,
// writes the length, then the counter; the consumer reads up to the
// producer's counter and then writes its own, which gives the slots
// back. Nothing is passed but copies: the kernel copies a frame to send
// into a slot, and a frame received out of one before the stack looks
// at it, so a process that changes the memory under it changes nothing
// the kernel has checked.
//
// The events: the kernel tells the process of frames to send by ending
// its `read` (with the count of interrupts, which may be 0) when it put
// a frame into a ring the process had emptied; the process tells the
// kernel of frames received with `NET_KICK`, once for as many as it put
// in, and the kernel takes them all in then, on the process's thread.
// `NET_LINK` (argument 1 or 0) says the link came up or went down.

/// The `mmap` offset of the shared memory.
pub const NET_OFFSET: u64 = 9 << REGION_SHIFT;
/// Slots in each direction: twice the e1000e's own ring.
pub const NET_SLOTS: u32 = 128;
/// The bytes of a slot: an Ethernet frame without its checksum, and
/// two to a page, so no buffer crosses a page.
pub const NET_BUF: u32 = 2048;
/// The shortest frame there is: its two addresses and its type.
pub const NET_MIN_FRAME: u32 = 14;
/// The shared memory's size: the header's page and the two rings.
pub const NET_SIZE: u64 = 4096 + 2 * @as(u64, NET_SLOTS) * NET_BUF;

/// Where the frame of slot `i` of the frames to send is in the shared
/// memory.
pub fn netTxBuf(i: u32) u64 {
    return 4096 + @as(u64, i % NET_SLOTS) * NET_BUF;
}

/// Where the frame of slot `i` of the frames received is.
pub fn netRxBuf(i: u32) u64 {
    return 4096 + (@as(u64, NET_SLOTS) + i % NET_SLOTS) * NET_BUF;
}

/// The first page of the shared memory. Each counter has a cache line
/// of its own: the two sides write them from two CPUs.
pub const NetHeader = extern struct {
    /// Frames to send the kernel has put in (the kernel's).
    tx_head: u32 align(64),
    /// Frames to send the process has taken (the process's).
    tx_tail: u32 align(64),
    /// Frames received the process has put in (the process's).
    rx_head: u32 align(64),
    /// Frames received the kernel has taken in (the kernel's).
    rx_tail: u32 align(64),
    /// The length of the frame in each slot, written before the counter.
    tx_len: [NET_SLOTS]u32 align(64),
    rx_len: [NET_SLOTS]u32,
    /// The driver's counters (`driver.NetCounters`), written by the
    /// process only: read by the kernel for its tests and benchmarks, and
    /// never relied on.
    counters: [NET_COUNTERS]u64 align(64),
};

/// The words of the driver's counters in the header.
pub const NET_COUNTERS = 32;

comptime {
    if (@sizeOf(NetHeader) > 4096) @compileError("the header is one page");
}

/// `NET_ATTACH`: the card's Ethernet address and whether its link is up,
/// in; the shared memory's size and `mmap` offset, out.
pub const NetAttach = extern struct {
    mac: [6]u8,
    link: u8,
    _pad: u8 = 0,
    size: u64 = 0,
    offset: u64 = 0,
};

/// How many slots a ring's consumer may take, its producer's counter
/// being `head` and its own `tail`: null when the two cannot be (more
/// than the ring holds: a producer that is wrong, or lying).
pub fn netFilled(head: u32, tail: u32) ?u32 {
    const n = head -% tail;
    return if (n > NET_SLOTS) null else n;
}

/// Whether a producer that put a frame at `head` (the counter before it)
/// is to tell the consumer, whose counter it reads as `tail` after the
/// frame's counter is written: the consumer had taken everything before
/// it, so it may be waiting. Otherwise it has frames still to take and
/// reads the counter again before it waits.
pub fn netMustTell(head: u32, tail: u32) bool {
    return tail == head;
}

// An input device whose driver is the process.
//
// The kernel's input layer is on the other side (`/dev/input/event<N>`):
// the process attaches each device it drives with `INPUT_ATTACH`, whose
// argument points to what the device is (`driver.InputDescription`):
// one for a virtio keyboard, one for each keyboard and mouse behind a USB
// controller, up to `INPUT_DEVICES`. An attach whose description is that
// of an event device the slot already has, with no driver attached to it
// now, takes that one: a driver started again finds its devices where
// they were, and programs that have them open keep them. Any other
// description makes a new event device, kept for as long as the kernel
// runs. Each attach makes memory the two share, `mmap` at the offset it
// gives (`INPUT_OFFSET` for the first of the claim, a page further for
// each after it): a header (`InputHeader`, one page) of two counters and
// `INPUT_SLOTS` events. `INPUT_READY` says the driver has attached every
// device it found at its start: the boot waits for it.
//
// One ring a device, from the process to the kernel, kept as the network
// card's are: the process writes the event at its counter, then the
// counter; the kernel reads up to it and writes its own, which gives the
// slots back. The process tells the kernel with `INPUT_KICK`, once for
// as many as it put in, in all its devices' rings; the kernel takes them
// all in then, on the process's thread, copying each before it looks at
// it, and stamps them with the time the device's last interrupt came (or
// the time of the kick, when none came since the last).

/// The `mmap` offset of the shared memory of the claim's first attach;
/// the `n`th's is `n` pages further (`inputOffset`).
pub const INPUT_OFFSET: u64 = 10 << REGION_SHIFT;
/// The most input devices one claim attaches: a USB controller's
/// keyboards, mice and tablets on its root ports.
pub const INPUT_DEVICES: u32 = 8;

/// The `mmap` offset of the shared memory of the claim's attach `n`.
pub fn inputOffset(n: u32) u64 {
    return INPUT_OFFSET + @as(u64, n) * INPUT_SIZE;
}

/// Which attach of the claim the `mmap` offset `offset` names, or null.
pub fn inputOfOffset(offset: u64) ?u32 {
    if (offset < INPUT_OFFSET or (offset - INPUT_OFFSET) % INPUT_SIZE != 0) return null;
    const n = (offset - INPUT_OFFSET) / INPUT_SIZE;
    return if (n < INPUT_DEVICES) @intCast(n) else null;
}

/// Events in the ring: more than four times a virtio-input device's
/// queue of 64, so a device's burst does not wait for the kernel.
pub const INPUT_SLOTS: u32 = 256;
/// The shared memory's size: the header's page.
pub const INPUT_SIZE: u64 = 4096;

/// An event in the ring: `struct virtio_input_event`'s fields, as
/// Linux's `input_event` takes them.
pub const InputEvent = extern struct {
    type: u16,
    code: u16,
    value: i32,
};

/// The shared page. Each counter has a cache line of its own.
pub const InputHeader = extern struct {
    /// Events the process has put in (the process's).
    head: u32 align(64),
    /// Events the kernel has taken in (the kernel's).
    tail: u32 align(64),
    events: [INPUT_SLOTS]InputEvent align(64),
};

comptime {
    if (@sizeOf(InputHeader) > INPUT_SIZE) @compileError("the input ring is one page");
}

/// `INPUT_ATTACH`: the address of the device's `driver.InputDescription`
/// in the process, in; the shared memory's size and `mmap` offset, and
/// the event device's number, out.
pub const InputAttach = extern struct {
    description: u64,
    size: u64 = 0,
    offset: u64 = 0,
    index: u32 = 0,
    _pad: u32 = 0,
};

pub const INPUT_ATTACH = ioc(R | W, 10, @sizeOf(InputAttach));
pub const INPUT_KICK = ioc(0, 11, 0);
pub const INPUT_READY = ioc(0, 12, 0);

/// How many events the kernel may take, the process's counter being
/// `head` and its own `tail`: null when the two cannot be.
pub fn inputFilled(head: u32, tail: u32) ?u32 {
    const n = head -% tail;
    return if (n > INPUT_SLOTS) null else n;
}

// A disk whose driver is the process.
//
// The disk is the kernel's: a block device (`kernel/pcblock.zig`) made
// for the device's slot by whoever starts the driver, registered at the
// driver's first attach, `BLOCK_ATTACH`, whose argument says what the
// disk is (`BlockAttach`: its block size and count, its largest
// transfer, its model). A later attach, by the driver started again,
// must say the same, or it is refused (`EINVAL`). The attach makes
// memory the two share, `mmap` at `BLOCK_OFFSET` (`BLOCK_SIZE` bytes):
//
// - a header (`BlockHeader`, the first page): four counters, the
//   completion ring and the driver's counters;
// - the submission ring, `BLOCK_SLOTS` entries of 64 bytes
//   (`BlockSqe`), in the four pages after it.
//
// Each ring has one producer and one consumer, its two counters
// free-running as the network card's: the kernel puts requests in the
// submission ring (op, first block, block count, tag, and the bus
// address of the request's pages), the driver takes them; the driver
// puts each request's end in the completion ring (its tag and status),
// the kernel takes them. No data is in the rings: a request's pages
// are mapped in the device's domain at its bus address (`iova`, its
// `bytes` one run of bus addresses from there), readable by the device
// for a write and writable too for a read, for as long as the request
// is the driver's; they are unmapped before the request ends. At most
// `BLOCK_SLOTS` requests are the driver's at once (each has a tag of
// its own), so the submission ring never fills.
//
// The events: the kernel tells the driver of requests by ending its
// `read` when it put a request into a ring the driver had emptied; the
// driver tells the kernel of ends with `BLOCK_KICK`, once for as many
// as it put in, and the kernel ends them all then, on the driver's
// thread. `BLOCK_READY` says the driver has attached and serves
// requests. A tag that is no request the driver has, a status that
// cannot be, a counter that cannot be: the entry is passed over and
// counted, and `BLOCK_KICK` is `EINVAL`.

/// The `mmap` offset of the shared memory.
pub const BLOCK_OFFSET: u64 = 11 << REGION_SHIFT;
/// Requests the driver may have at once, and the entries of each ring.
pub const BLOCK_SLOTS: u32 = 256;
/// The shared memory's size: the header's page and the submission ring.
pub const BLOCK_SIZE: u64 = 4096 + @as(u64, BLOCK_SLOTS) * @sizeOf(BlockSqe);

/// What a request asks.
pub const BLOCK_READ: u8 = 1;
pub const BLOCK_WRITE: u8 = 2;
/// A write on the medium when it ends (Force Unit Access).
pub const BLOCK_WRITE_FUA: u8 = 3;
/// Everything written before it on the medium when it ends: no pages.
pub const BLOCK_FLUSH: u8 = 4;

/// How a request ended (`BlockCqe.status`): the block layer's errors.
pub const BLOCK_OK: u16 = 0;
pub const BLOCK_OUT_OF_RANGE: u16 = 1;
pub const BLOCK_IO: u16 = 3;
pub const BLOCK_READ_ONLY: u16 = 4;
pub const BLOCK_NO_DEVICE: u16 = 5;

/// A request in the submission ring.
pub const BlockSqe = extern struct {
    /// Whose end names it (`BlockCqe.tag`).
    tag: u32,
    op: u8,
    _pad: [3]u8 = @splat(0),
    /// Blocks, from `lba`.
    count: u32,
    /// The bytes of its pages the device moves: `count` blocks.
    bytes: u32,
    lba: u64,
    /// The bus address of its first byte; the rest follow it.
    iova: u64,
    _reserved: [4]u64 = @splat(0),
};

/// A request's end in the completion ring.
pub const BlockCqe = extern struct {
    tag: u32,
    status: u16,
    _pad: u16 = 0,
};

comptime {
    if (@sizeOf(BlockSqe) != 64) @compileError("a submission entry is 64 bytes");
    if (@sizeOf(BlockCqe) != 8) @compileError("a completion entry is one word");
}

/// The first page of the shared memory. Each counter has a cache line of
/// its own.
pub const BlockHeader = extern struct {
    /// Requests the kernel has put in (the kernel's).
    sq_head: u32 align(64),
    /// Requests the driver has taken (the driver's).
    sq_tail: u32 align(64),
    /// Ends the driver has put in (the driver's).
    cq_head: u32 align(64),
    /// Ends the kernel has taken in (the kernel's).
    cq_tail: u32 align(64),
    cq: [BLOCK_SLOTS]BlockCqe align(64),
    /// The driver's own counters, written by it only: for the tests, never
    /// relied on.
    counters: [BLOCK_COUNTERS]u64 align(64),
};

pub const BLOCK_COUNTERS = 32;

comptime {
    if (@sizeOf(BlockHeader) > 4096) @compileError("the block header is one page");
}

/// Where submission entry `i` is in the shared memory.
pub fn blockSqe(i: u32) u64 {
    return 4096 + @as(u64, i % BLOCK_SLOTS) * @sizeOf(BlockSqe);
}

/// `BLOCK_ATTACH`: what the disk is, in; the shared memory's size and
/// `mmap` offset, out.
pub const BlockAttach = extern struct {
    /// Bytes in a block: a power of two from 512 to 4096.
    block_size: u32,
    /// The most blocks one request may have (the device's largest
    /// transfer, a page at least); the kernel asks for no more, and
    /// perhaps fewer.
    max_blocks: u32,
    /// The disk's blocks.
    blocks: u64,
    /// What the disk says it is: printable ASCII, NUL or space after it.
    model: [40]u8 = @splat(0),
    size: u64 = 0,
    offset: u64 = 0,
};

pub const BLOCK_ATTACH = ioc(R | W, 13, @sizeOf(BlockAttach));
pub const BLOCK_KICK = ioc(0, 14, 0);
pub const BLOCK_READY = ioc(0, 15, 0);

/// How many entries a ring's consumer may take, its producer's counter
/// being `head` and its own `tail`: null when the two cannot be.
pub fn blockFilled(head: u32, tail: u32) ?u32 {
    const n = head -% tail;
    return if (n > BLOCK_SLOTS) null else n;
}

/// A request's tag: its slot among those the driver may have, and the
/// slot's generation, which a slot used again changes, so an end of a
/// request that has ended already is told apart from a new one's.
pub fn blockTag(slot: u16, generation: u16) u32 {
    return @as(u32, generation) << 16 | slot;
}

pub fn blockTagSlot(tag: u32) u16 {
    return @truncate(tag);
}

pub fn blockTagGeneration(tag: u32) u16 {
    return @truncate(tag >> 16);
}

/// Whether the geometry an attach says is one the kernel takes.
pub fn blockGeometryValid(a: *const BlockAttach) bool {
    const bs = a.block_size;
    return bs >= 512 and bs <= 4096 and bs & (bs - 1) == 0 and a.blocks != 0 and
        @as(u64, a.max_blocks) * bs >= 4096 and a.blocks <= (@as(u64, 1) << 52) / bs;
}

/// Whether two attaches say the same disk, its largest transfer too: a
/// driver started again finds the disk the kernel has, and the requests
/// made for the last fit it.
pub fn blockSameDisk(a: *const BlockAttach, b: *const BlockAttach) bool {
    if (a.block_size != b.block_size or a.blocks != b.blocks or a.max_blocks != b.max_blocks) return false;
    for (a.model, b.model) |x, y| if (x != y) return false;
    return true;
}

// A display whose driver is the process.
//
// The display is the kernel's: DRM's card (`kernel/drm/drm.zig`) on the
// other side of `kernel/pcgpu.zig`, made for the device at its driver's
// first attach, `GPU_ATTACH`, whose argument says what the device has
// (`GpuAttach`: its outputs, its features, its capability sets): a
// virtio-gpu, whose driver the kernel starts, or any display device
// (PCI class 0x03) whose driver is run by hand; another device's attach
// is `ENODEV`, as is a second display's (there is one). A later
// attach, by the driver started again, must say the same, or it is
// refused (`EINVAL`). The first attach of a driver run by hand is
// `EBUSY` while a program has the firmware's card open (the driver the
// kernel starts takes the card under such a program, as Linux's takes
// `simpledrm`'s); and when that driver is gone and no program holds
// its card, DRM's card is the firmware's again, and the next attach
// may say another display. The same claim may serve a DRM node of the
// device too (`DRM_ATTACH`): their bus addresses do not meet
// (`GPU_BUS_BASE`). The attach makes memory the two share, `mmap` at
// `GPU_OFFSET` (`GPU_SIZE` bytes):
//
// - a header (`GpuHeader`, the first page): four counters, the two rings
//   and the driver's counters;
// - `GPU_SLOTS` requests (`driver.GpuRequest`, `GPU_REQUEST` bytes each),
//   in the pages after it: what the kernel asks, each in a slot of its
//   own until it ends, and what the driver answers (its `value`);
// - a page of data (`gpuData`): a capability set's bytes, written by the
//   driver for the one request that asks for them.
//
// The submission ring holds the tags of requests the kernel put in their
// slots, the completion ring each one's tag and status, as a disk's: one
// producer and one consumer each, counters free-running. A request's
// memory is in the device's domain at the bus addresses it names (`iova`,
// `bytes` from there, one run): a resource's pages for as long as it is,
// a command stream's for as long as its request is the driver's.
//
// The events: the kernel tells the driver of requests by ending its
// `read` when it put one into a ring the driver had emptied; the driver
// tells the kernel of ends with `GPU_KICK`, once for as many as it put
// in, and of its outputs (when it starts, and when the host changes
// them) with `GPU_OUTPUTS`, whose argument points to a
// `driver.GpuOutputs` in the process. A request in its slot is a
// `driver.GpuRequest`.

/// Where a display's bus addresses begin in its device's domain (the
/// kernel's pool of command streams, then its resources' window:
/// `kernel/pcgpu.zig`): 8 GiB below the high DMA memory, above every
/// DRM node's window (`drmWindow`), so that one device's driver may
/// serve both on one claim. A device that has a display reaches 38 bits
/// (a virtio-gpu, a GPU).
pub const GPU_BUS_BASE: u64 = DMA_HIGH_BASE - (8 << 30);
/// The pool of command streams: 2 MiB at the display's first bus address.
pub const GPU_POOL_BASE: u64 = GPU_BUS_BASE;
pub const GPU_POOL_PAGES = 512;
/// The resources' window: 4 GiB of bus addresses, as much as a machine's
/// display memory is, up to the high DMA memory.
pub const GPU_WINDOW_BASE: u64 = GPU_BUS_BASE + (4 << 30);
pub const GPU_WINDOW_PAGES: u64 = 1 << 20;
/// The fewest bits of bus address a display's device may reach: where
/// its window ends (`DMA_HIGH_BASE`).
pub const GPU_DMA_BITS_MIN: u32 = 38;
comptime {
    if (GPU_WINDOW_BASE + GPU_WINDOW_PAGES * 4096 != @as(u64, 1) << GPU_DMA_BITS_MIN) @compileError("a display's window ends where its device's reach must");
}

/// Whether a device of PCI class `class` may be given a display at its
/// driver's `GPU_ATTACH` when the kernel made none for it before its
/// driver started: a display controller (class 0x03) only.
pub fn gpuClass(class: u8) bool {
    return class == 0x03;
}

/// The `mmap` offset of the shared memory.
pub const GPU_OFFSET: u64 = 12 << REGION_SHIFT;
/// Requests the kernel may have at once, and the entries of each ring.
pub const GPU_SLOTS: u32 = 256;
/// The bytes of a request's slot.
pub const GPU_REQUEST: u64 = 256;
/// The shared memory's size: the header's page, the slots, the data page.
pub const GPU_SIZE: u64 = 4096 + GPU_SLOTS * GPU_REQUEST + 4096;

/// Where the request of slot `i` is in the shared memory.
pub fn gpuSlot(i: u32) u64 {
    return 4096 + @as(u64, i % GPU_SLOTS) * GPU_REQUEST;
}

/// Where the page of data is in the shared memory.
pub fn gpuData() u64 {
    return 4096 + GPU_SLOTS * GPU_REQUEST;
}

/// A request's end in the completion ring.
pub const GpuCqe = extern struct {
    tag: u32,
    status: u32,
};

/// The first page of the shared memory. Each counter has a cache line of
/// its own.
pub const GpuHeader = extern struct {
    /// Requests the kernel has put in (the kernel's).
    sq_head: u32 align(64),
    /// Requests the driver has taken (the driver's).
    sq_tail: u32 align(64),
    /// Ends the driver has put in (the driver's).
    cq_head: u32 align(64),
    /// Ends the kernel has taken in (the kernel's).
    cq_tail: u32 align(64),
    sq: [GPU_SLOTS]u32 align(64),
    cq: [GPU_SLOTS]GpuCqe align(64),
    /// The driver's own counters (`driver.GpuCounters`), written by it
    /// only: for the tests, never relied on.
    counters: [GPU_COUNTERS]u64 align(64),
};

pub const GPU_COUNTERS = 32;

comptime {
    if (@sizeOf(GpuHeader) > 4096) @compileError("the display's header is one page");
}

/// `GPU_ATTACH`: what the device has, in; the shared memory's size and
/// `mmap` offset, out.
pub const GpuAttach = extern struct {
    /// Its outputs, 1 to `GPU_MAX_OUTPUTS`.
    outputs: u32,
    /// What it does (`GPU_F_*`).
    features: u32,
    /// Its capability sets, `n_capsets` of them.
    n_capsets: u32,
    /// The bits of bus address the device's DMA reaches (Linux's
    /// `dma_set_mask`), `GPU_DMA_BITS_MIN` to 64: the display's bus
    /// addresses (`GPU_BUS_BASE`) are given out whatever the device is,
    /// so one that reaches less is no display (`EINVAL`).
    dma_bits: u32 = 0,
    capsets: [GPU_MAX_CAPSETS]GpuCapset = @splat(.{}),
    size: u64 = 0,
    offset: u64 = 0,
};

pub const GpuCapset = extern struct { id: u32 = 0, max_version: u32 = 0, max_size: u32 = 0, _pad: u32 = 0 };

pub const GPU_MAX_OUTPUTS = 16;
pub const GPU_MAX_CAPSETS = 8;
/// The largest capability set's data: what the page of data holds.
pub const GPU_MAX_CAPSET_SIZE = 4096;

/// What a device does: EDIDs for its outputs, a 3D side, contexts of a
/// chosen capability set, blob resources.
pub const GPU_F_EDID: u32 = 1;
pub const GPU_F_3D: u32 = 2;
pub const GPU_F_CONTEXT_INIT: u32 = 4;
pub const GPU_F_BLOB: u32 = 8;

pub const GPU_ATTACH = ioc(R | W, 16, @sizeOf(GpuAttach));
pub const GPU_KICK = ioc(0, 17, 0);
/// (Its argument is a pointer to a `driver.GpuOutputs`, larger than an
/// `ioctl` number says a size.)
pub const GPU_OUTPUTS = ioc(W, 18, 0);

/// What a request asks (`driver.GpuRequest.op`).
pub const GPU_CREATE_2D: u32 = 1;
pub const GPU_CREATE_3D: u32 = 2;
pub const GPU_CREATE_BLOB: u32 = 3;
/// A resource gone; with `GPU_FLAG_DETACH` its memory detached first.
pub const GPU_DESTROY: u32 = 4;
pub const GPU_SCANOUT: u32 = 5;
pub const GPU_TRANSFER_2D: u32 = 6;
pub const GPU_FLUSH: u32 = 7;
pub const GPU_CTX_CREATE: u32 = 8;
pub const GPU_CTX_DESTROY: u32 = 9;
pub const GPU_CTX_ATTACH: u32 = 10;
pub const GPU_CTX_DETACH: u32 = 11;
/// A box between a resource's memory and the host's; with
/// `GPU_FLAG_TO_HOST` to the host.
pub const GPU_TRANSFER_3D: u32 = 12;
/// A command stream, ended when the host has done what it asks; with
/// `GPU_FLAG_RING` on the context's ring `ring`.
pub const GPU_SUBMIT: u32 = 13;
/// A capability set's data, into the page of data.
pub const GPU_GET_CAPSET: u32 = 14;
/// A blob's memory of the host's shown at `offset` of the host-visible
/// region: its `map_info` in `value`.
pub const GPU_MAP_BLOB: u32 = 15;
/// A mapped blob unmapped and gone.
pub const GPU_UNMAP_BLOB: u32 = 16;
pub const GPU_OP_LAST: u32 = 16;

pub const GPU_FLAG_DETACH: u32 = 1;
pub const GPU_FLAG_TO_HOST: u32 = 2;
pub const GPU_FLAG_RING: u32 = 4;
/// A stream the driver keeps from the device until its context is
/// destroyed, then ends as refused: a context that hangs the GPU, as the
/// kernel's own tests ask for one (a device cannot be made to hang on
/// purpose). Set by the kernel only while such a test runs.
pub const GPU_FLAG_HOLD: u32 = 8;

/// How a request ended (`GpuCqe.status`).
pub const GPU_OK: u32 = 0;
/// The device refused it.
pub const GPU_REFUSED: u32 = 1;
/// The device did not answer, or is given up on.
pub const GPU_NO_DEVICE: u32 = 2;
/// A request the driver does not know.
pub const GPU_UNKNOWN: u32 = 3;

/// How many entries a ring's consumer may take, its producer's counter
/// being `head` and its own `tail`: null when the two cannot be.
pub fn gpuFilled(head: u32, tail: u32) ?u32 {
    const n = head -% tail;
    return if (n > GPU_SLOTS) null else n;
}

/// Whether two attaches say the same device: a driver started again
/// finds the display the kernel has.
pub fn gpuSameDevice(a: *const GpuAttach, b: *const GpuAttach) bool {
    if (a.outputs != b.outputs or a.features != b.features or a.n_capsets != b.n_capsets) return false;
    for (a.capsets[0..@min(a.n_capsets, GPU_MAX_CAPSETS)], b.capsets[0..@min(b.n_capsets, GPU_MAX_CAPSETS)]) |x, y| {
        if (x.id != y.id or x.max_version != y.max_version or x.max_size != y.max_size) return false;
    }
    return true;
}

/// Whether what an attach says is one the kernel takes.
pub fn gpuAttachValid(a: *const GpuAttach) bool {
    if (a.outputs == 0 or a.outputs > GPU_MAX_OUTPUTS or a.n_capsets > GPU_MAX_CAPSETS) return false;
    if (a.dma_bits < GPU_DMA_BITS_MIN or a.dma_bits > 64) return false;
    if (a.features & ~(GPU_F_EDID | GPU_F_3D | GPU_F_CONTEXT_INIT | GPU_F_BLOB) != 0) return false;
    if (a.features & GPU_F_3D == 0 and (a.features & (GPU_F_CONTEXT_INIT | GPU_F_BLOB) != 0 or a.n_capsets != 0)) return false;
    for (a.capsets[0..a.n_capsets]) |c| {
        if (c.max_size == 0 or c.max_size > GPU_MAX_CAPSET_SIZE) return false;
    }
    return true;
}

// A device node whose driver is the process.
//
// For a device whose programs speak to it through `ioctl`s the kernel
// does not implement itself (a GPU's own uAPI), the driver asks for a
// character device node of its own with `NODE_ATTACH`, whose argument
// names it (`NodeAttach.name`: `/dev/<name>`). The node is the kernel's
// from the first attach on, for as long as the kernel runs, major
// `NODE_MAJOR`, root's 0600; a later attach, by the driver started again,
// must name it the same (`EINVAL`). The kernel opens and closes it and
// forwards what programs ask of it, as Linux's CUSE does:
//
// - `open` is a request (`NODE_OPEN`) the driver answers: 0, or an error
//   that the `open` fails with;
// - `ioctl` is a request (`NODE_IOCTL`): the argument as its number says
//   (`_IOC_SIZE` bytes, read from the caller if `_IOC_WRITE` is in its
//   direction, zeroes if not) at the start of the request's data. The
//   driver answers `NODE_RETRY` with the ranges of the caller's memory it
//   wants to read too (pointers in the argument), which the kernel reads
//   into the data after the argument, one after the other, each at a
//   multiple of 8 (`nodeLayout`), and asks again; or `NODE_DONE` with the
//   result and, for a result that is no error, the argument to give back
//   (if `_IOC_READ` is in its direction) at the start of the data and
//   the ranges of the caller's memory to write, their bytes after it as
//   above;
// - the last `close` of a file opened is told in the ring of releases,
//   by the file's number, never answered.
//
// The caller's own thread does every copy: the driver sees only what the
// argument and the ranges it named hold, and reaches nothing else of the
// caller's.
//
// The attach makes memory the two share, `mmap` at `NODE_OFFSET`
// (`NODE_SIZE` bytes): a header (`NodeHeader`, the first page) of the
// rings, and `NODE_SLOTS` slots of `NODE_SLOT_SIZE` bytes, each a
// request (`NodeRequest`, the first `NODE_HEADER` bytes) and its data.
// The submission ring holds the tags of the requests the kernel put in
// their slots, the completion ring the tags of those the driver answered
// (its answer in the slot); one producer and one consumer each, counters
// free-running. The events: the kernel tells the driver of requests and
// releases by ending its `read`; the driver tells the kernel of answers
// with `NODE_KICK`.
//
// A driver that ends: the requests it had end with `ENODEV`, and so does
// every call on a file opened before it ended, as on a device unplugged
// in Linux; an `open` waits up to 5 s for the next driver. A driver that
// holds a request more than 10 s is killed.

/// The nodes' major: another of Linux's for local use.
pub const NODE_MAJOR: u32 = 241;

/// The `mmap` offset of the shared memory.
pub const NODE_OFFSET: u64 = 13 << REGION_SHIFT;
/// Requests the kernel may have at once.
pub const NODE_SLOTS: u32 = 16;
/// The bytes of a slot: its request and its data.
pub const NODE_SLOT_SIZE: u64 = 64 << 10;
/// The bytes of a slot before its data.
pub const NODE_HEADER: u64 = 1024;
/// The bytes of a request's data: the argument and the ranges.
pub const NODE_DATA: u64 = NODE_SLOT_SIZE - NODE_HEADER;
/// The most ranges of the caller's memory an answer names.
pub const NODE_RANGES = 16;
/// The most times a request is asked again (`NODE_RETRY`).
pub const NODE_ROUNDS = 8;
/// The entries of the ring of releases.
pub const NODE_RELEASES: u32 = 256;
/// The shared memory's size: the header's page and the slots.
pub const NODE_SIZE: u64 = 4096 + NODE_SLOTS * NODE_SLOT_SIZE;

/// Where the request of slot `i` is in the shared memory.
pub fn nodeSlot(i: u32) u64 {
    return 4096 + @as(u64, i % NODE_SLOTS) * NODE_SLOT_SIZE;
}

/// Where the data of slot `i` is in the shared memory.
pub fn nodeData(i: u32) u64 {
    return nodeSlot(i) + NODE_HEADER;
}

/// The first page of the shared memory. Each counter has a cache line of
/// its own.
pub const NodeHeader = extern struct {
    /// Requests the kernel has put in (the kernel's).
    sq_head: u32 align(64),
    /// Requests the driver has taken (the driver's).
    sq_tail: u32 align(64),
    /// Answers the driver has put in (the driver's).
    cq_head: u32 align(64),
    /// Answers the kernel has taken in (the kernel's).
    cq_tail: u32 align(64),
    sq: [NODE_SLOTS]u32 align(64),
    cq: [NODE_SLOTS]u32 align(64),
    /// Releases the kernel has put in (the kernel's), and those the
    /// driver has taken (the driver's).
    rel_head: u32 align(64),
    rel_tail: u32 align(64),
    /// Releases not told because the ring was full (the kernel's).
    rel_lost: u64 align(64),
    rel: [NODE_RELEASES]u64 align(64),
};

comptime {
    if (@sizeOf(NodeHeader) > 4096) @compileError("the node's header is one page");
    if (@sizeOf(NodeRequest) > NODE_HEADER) @compileError("a node's request is in its slot's header");
}

/// A range of the caller's memory: where, and how many bytes.
pub const NodeRange = extern struct {
    address: u64 = 0,
    len: u64 = 0,
};

/// A request in its slot: what the kernel asks, then what the driver
/// answers.
pub const NodeRequest = extern struct {
    /// The request's tag, as in the rings.
    tag: u32,
    op: u32,
    /// The open file's number, the kernel's, never used twice.
    file: u64,
    /// The `ioctl`'s number; the `open`'s flags.
    cmd: u32,
    flags: u32,
    /// The `ioctl`'s argument as the caller gave it.
    arg: u64,
    /// The bytes of the data the kernel filled, and how many times the
    /// request was asked before (`NODE_RETRY`).
    in_len: u32,
    round: u32,
    /// Who asked: the process and its effective user.
    pid: u32,
    uid: u32,
    /// The driver's: `NODE_DONE` or `NODE_RETRY`, the ranges, and the
    /// result (a negative error number, or what the call returns).
    answer: u32 = 0,
    n_ranges: u32 = 0,
    result: i64 = 0,
    ranges: [NODE_RANGES]NodeRange = @splat(.{}),
    /// A DRM node's alone (below, "A DRM render node"), ignored on any
    /// other. The driver's, in an answer: the caller's GEM handles it
    /// wants named (`NODE_RETRY`), and the buffers it gives the caller
    /// (`NODE_DONE`).
    n_handles: u32 = 0,
    n_gives: u32 = 0,
    handles: [NODE_HANDLES]u32 = @splat(0),
    /// The kernel's, in a request asked again: for each handle the last
    /// answer named, the driver's id of the buffer it is a handle on, 0
    /// where the caller has no such handle or it is on no buffer this
    /// driver made.
    ids: [NODE_HANDLES]u64 = @splat(0),
    gives: [NODE_GIVES]NodeGive = @splat(.{}),
    /// A DRM node's alone: the points of the caller's sync objects the
    /// driver waits for (in an answer `NODE_RETRY`; in the request asked
    /// again, each with its `status`), and those its fences are to be put
    /// in (in an answer `NODE_DONE`).
    n_waits: u32 = 0,
    n_signals: u32 = 0,
    waits: [NODE_SYNCS]NodeWait = @splat(.{}),
    signals: [NODE_SYNCS]NodeSignal = @splat(.{}),
};

/// The most handles one answer has named (`NodeRequest.handles`), and
/// the most buffers one gives.
pub const NODE_HANDLES = 8;
pub const NODE_GIVES = 4;
/// The most sync objects one answer names to wait for, and to signal.
pub const NODE_SYNCS = 8;

/// A point of a caller's sync object the driver waits for: its handle,
/// `NODE_WAIT_EXISTS` to ask only whether the handle is one, and the
/// point (0 for a binary object's fence). In the request asked again,
/// the kernel's: the same, and `status`: 0 once the point is reached
/// (or the handle is one, for `NODE_WAIT_EXISTS`), `-ENOENT` for no such
/// handle, `-EINVAL` for no fence at that point, or the error the
/// point's fence was signalled with.
pub const NodeWait = extern struct {
    handle: u32 = 0,
    flags: u32 = 0,
    point: u64 = 0,
    status: i32 = 0,
    pad: u32 = 0,
};

pub const NODE_WAIT_EXISTS: u32 = 1;

/// A fence of the driver's (`fence`, an id of its own, not 0) put in a
/// caller's sync object: as point `point` of its timeline, or (0) in
/// place of its fence. The kernel makes the fence when an answer first
/// names it; the driver signals it with `DRM_FENCE_SIGNAL`.
pub const NodeSignal = extern struct {
    handle: u32 = 0,
    flags: u32 = 0,
    point: u64 = 0,
    fence: u64 = 0,
};

/// A buffer the driver made (`DRM_BUFFER_NEW`) given to the caller: its
/// handle on it (the one it has, or a new one) written as a `u32` at
/// `handle_at` of the argument, and the offset its file maps it at
/// (`mmap`) as a `u64` at `offset_at`; `NODE_NOWHERE` for either not
/// written.
pub const NodeGive = extern struct {
    id: u64 = 0,
    handle_at: u32 = NODE_NOWHERE,
    offset_at: u32 = NODE_NOWHERE,
};

pub const NODE_NOWHERE: u32 = 0xFFFF_FFFF;

/// What a request asks (`NodeRequest.op`).
pub const NODE_OPEN: u32 = 1;
pub const NODE_IOCTL: u32 = 2;

/// How the driver answers (`NodeRequest.answer`).
pub const NODE_DONE: u32 = 0;
pub const NODE_RETRY: u32 = 1;

/// `NODE_ATTACH`: the node's name (`/dev/<name>`, ended by a 0 byte), in;
/// the shared memory's size and `mmap` offset, out.
pub const NodeAttach = extern struct {
    name: [32]u8,
    size: u64 = 0,
    offset: u64 = 0,
};

pub const NODE_ATTACH = ioc(R | W, 19, @sizeOf(NodeAttach));
pub const NODE_KICK = ioc(0, 20, 0);

/// The name a `NodeAttach` gives, if the kernel takes it: 1 to 31 of
/// `a-z`, `0-9`, `_` and `-`, not beginning with `-`. One name in `/dev`
/// itself, so no directory of another's is reached.
pub fn nodeName(a: *const NodeAttach) ?[]const u8 {
    var len: usize = 0;
    while (len < a.name.len and a.name[len] != 0) len += 1;
    if (len == a.name.len) return null;
    if (len == 0 or a.name[0] == '-') return null;
    for (a.name[0..len]) |c| switch (c) {
        'a'...'z', '0'...'9', '_', '-' => {},
        else => return null,
    };
    return a.name[0..len];
}

/// The direction of an `ioctl` number, as Linux's `_IOC_DIR`
/// (`NODE_IOC_WRITE`: the caller's argument read; `NODE_IOC_READ`: given
/// back).
pub fn iocDir(cmd: u32) u32 {
    return cmd >> 30;
}

/// The argument's size an `ioctl` number says, as Linux's `_IOC_SIZE`.
pub fn iocSize(cmd: u32) u32 {
    return (cmd >> 16) & 0x3FFF;
}

pub const NODE_IOC_WRITE: u32 = 1;
pub const NODE_IOC_READ: u32 = 2;

/// Where each of `ranges` is in a request's data whose argument has
/// `arg_size` bytes (`at`, as many as `ranges`): the first at the multiple
/// of 8 after the argument, each other at the multiple of 8 after the one
/// before. The data's bytes in all; null if they are more than
/// `NODE_DATA`, or there are more than `NODE_RANGES`.
pub fn nodeLayout(arg_size: u64, ranges: []const NodeRange, at: []u64) ?u64 {
    if (ranges.len > NODE_RANGES or at.len < ranges.len or arg_size > NODE_DATA) return null;
    var end: u64 = arg_size;
    for (ranges, 0..) |r, i| {
        const start = (end + 7) & ~@as(u64, 7);
        if (r.len > NODE_DATA or start > NODE_DATA - r.len) return null;
        at[i] = start;
        end = start + r.len;
    }
    return end;
}

/// The result a driver gave, as the call returns it: a result that no
/// `int` holds, or an error number that is none, is `EIO`'s.
pub fn nodeResult(result: i64) i64 {
    if (result >= 0) return if (result <= 0x7FFF_FFFF) result else -5;
    return if (result >= -4095) result else -5;
}

// A DRM render node whose driver is the process.
//
// A GPU's programs (Mesa's driver for it) open a DRM render node, make
// DRM's own requests of it and the GPU's driver's (from
// `DRM_COMMAND_BASE` on). The driver asks for one with `DRM_ATTACH`: a
// node as above (the same shared memory, rings and requests, and the
// same end when the driver ends), but the kernel's DRM device too,
// `/dev/dri/renderD<n>` (`DRM_MINOR_BASE` and the device's number, of
// major 226, root's 0600), its PCI device and the node in `/sys` as
// Linux lays out a GPU's. DRM's own requests are the kernel's: `VERSION`
// names the driver as its attach does, `GET_CAP`, `GEM_CLOSE` and PRIME
// work on the kernel's GEM handles, the rest of a render node's are
// refused as Linux refuses them. The driver's range is forwarded as any
// node's `ioctl`, with what a GPU's requests need besides:
//
// - **Buffers.** `DRM_BUFFER_NEW` makes one: memory of the kernel's,
//   all of it there at once, mapped in the device's IOMMU domain at a
//   bus address the kernel gives out (`DrmBuffer.iova`) and by the
//   driver at `DrmBuffer.offset`. The driver names it by an id of its
//   own. An answer gives it to the caller (`NodeRequest.gives`): the
//   caller's GEM handle on it and the offset its file maps it at are
//   written into the argument where the driver says, before it is
//   copied back. A handle in a caller's argument is named for the driver
//   by its id (`NodeRequest.handles`, asked with `NODE_RETRY`; the ids in
//   the request asked again). A handle is the kernel's, so PRIME exports
//   and imports it as any DRM buffer, and its memory stays its holders'
//   (handles, mappings, `dma-buf`s) after the driver ends.
// - **A buffer let go of.** When the last GEM handle on a buffer is gone
//   the kernel tells the driver in the ring of releases: an entry with
//   `NODE_RELEASE_BUFFER` set and the buffer's id in the rest. The driver
//   frees it with `DRM_BUFFER_FREE` (its bus addresses unmapped then).
//   Its buffers not freed are freed when it ends. The window of bus
//   addresses they are mapped in is as large as the device's DMA reach
//   (`DrmAttach.dma_bits`) lets it be, up to half of the machine's
//   memory (`drmWindow`).
// - **Buffers in the device's own memory.** `DRM_BUFFER_BAR` makes one
//   of pages of a memory BAR the driver names (a GPU's VRAM), given as
//   the others. It is let go of when its last handle, `dma-buf` and
//   mapping are gone, as Linux holds a GEM object; its `dma-buf` goes
//   back in on this node alone. A program's mapping of it, through a
//   handle or its `dma-buf`, reaches the BAR until the driver frees the
//   buffer or ends: then the kernel takes every such mapping back
//   (Linux's `drm_vma_node_unmap`), so a touch there is `SIGBUS`, and
//   the device is not claimed again before.
// - **Events.** `DRM_EVENT` puts a DRM event (`struct drm_event` and
//   what follows it, `DRM_EVENT_MAX` bytes at most, of a type of the
//   driver's own, from `DRM_EVENT_DRIVER` on) in an open file's queue,
//   which `read` gives and `poll` waits for, as Linux's
//   `drm_send_event`.
// - **Sync objects.** DRM's sync objects are the kernel's, as on Linux:
//   a caller makes, waits for and shares them with DRM's own requests.
//   A request that names some (a submit's waits and signals, in the
//   driver's own layout) is told them as buffers are: an answer
//   `NODE_RETRY` names points to wait for (`NodeRequest.waits`), which
//   the kernel waits for on the caller's thread before it asks again,
//   each with its status; the last answer names, for a result that is
//   no error, a fence of the driver's for each object to signal
//   (`NodeRequest.signals`): the kernel makes the fence when an answer
//   first names its id, and puts it in the object, at a point or in
//   place of its fence (`ENOENT` for the call, and none put in, if a
//   handle is none of the caller's). The driver signals the fence when
//   its device's work is done (`DRM_FENCE_SIGNAL`), with an error if
//   the work was not; the fences of a driver that ends are signalled
//   with `ENODEV`.

/// The minor of the first DRM node a driver serves; the device's number
/// is added (Linux's render nodes are minors 128 to 191).
pub const DRM_MINOR_BASE: u32 = 129;
/// The `mmap` offset of a buffer of the driver's: this and its bus
/// address.
pub const DRM_BUFFER_OFFSET: u64 = 14 << REGION_SHIFT;
/// The bus addresses buffers are mapped at start here, above every one
/// `DMA_ALLOC` gives out (`drmWindow`).
pub const DRM_WINDOW_BASE: u64 = 16 << 20;
/// The window of a device whose DMA reaches less than 32 bits: 16 MiB,
/// below 32 MiB (QEMU's `edu` device reaches 28 bits).
pub const DRM_WINDOW_SIZE: u64 = 16 << 20;
/// The fewest bits of bus address a device's DMA may reach: the small
/// window's end.
pub const DRM_DMA_BITS_MIN: u32 = 25;
/// The bus addresses the IOMMU's tables translate (three levels, 39
/// bits): no window reaches past them.
pub const DRM_BUS_END: u64 = 1 << 39;
/// The most buffers a driver has at once.
pub const DRM_BUFFERS: u32 = 1024;
/// A release that is a buffer's, not a file's.
pub const NODE_RELEASE_BUFFER: u64 = 1 << 63;
/// The most bytes of an event, and the first of the types a driver may
/// give one (Linux's driver-private events are from `0x80000000` on).
pub const DRM_EVENT_MAX: u32 = 32;
pub const DRM_EVENT_DRIVER: u32 = 0x8000_0000;
/// The most fences a driver has made and not signalled at once.
pub const DRM_FENCES: u32 = 1024;

/// `DRM_ATTACH`: the driver's name, what it is and its date, as
/// `DRM_IOCTL_VERSION` gives them (each ended by a 0 byte; the name as a
/// node's, `nodeName`; the others printable), and its version, in; the
/// shared memory's size and `mmap` offset, and the node's minor, out.
pub const DrmAttach = extern struct {
    name: [32]u8,
    desc: [64]u8 = @splat(0),
    date: [16]u8 = @splat(0),
    major: i32 = 0,
    minor: i32 = 0,
    patchlevel: i32 = 0,
    node_minor: u32 = 0,
    size: u64 = 0,
    offset: u64 = 0,
    /// In: the bits of bus address the device's DMA reaches (Linux's
    /// `dma_set_mask`), `DRM_DMA_BITS_MIN` to 64. Out: the bytes of its
    /// window (`drmWindow`), the most its buffers hold at once.
    dma_bits: u32 = 0,
    pad: u32 = 0,
    window: u64 = 0,
};

/// The window of bus addresses a node's buffers are mapped in, for a
/// device whose DMA reaches `dma_bits` bits on a machine of `ram` bytes:
/// from `DRM_WINDOW_BASE`, 16 MiB for a reach below 32 bits; else half of
/// the machine's memory (what Linux's TTM lets a GPU's buffers take of
/// it), as far as the device and the IOMMU reach and below a display's
/// bus addresses (`GPU_BUS_BASE`, the same device's display may have
/// them), in 2 MiB blocks. Null
/// for a reach below `DRM_DMA_BITS_MIN` or above 64.
pub fn drmWindow(dma_bits: u32, ram: u64) ?struct { base: u64, size: u64 } {
    if (dma_bits < DRM_DMA_BITS_MIN or dma_bits > 64) return null;
    if (dma_bits < 32) return .{ .base = DRM_WINDOW_BASE, .size = DRM_WINDOW_SIZE };
    const reach: u64 = if (dma_bits >= 39) DRM_BUS_END else @as(u64, 1) << @intCast(dma_bits);
    const block: u64 = 2 << 20;
    const size = @min(ram / 2, reach - DRM_WINDOW_BASE, GPU_BUS_BASE - DRM_WINDOW_BASE) / block * block;
    return .{ .base = DRM_WINDOW_BASE, .size = @max(size, DRM_WINDOW_SIZE) };
}

/// `DRM_BUFFER_NEW`: the size (rounded up to pages) and the driver's id
/// (not 0, below `NODE_RELEASE_BUFFER`, none it has), in; its bus address
/// and its `mmap` offset, out.
pub const DrmBuffer = extern struct {
    size: u64,
    id: u64,
    iova: u64 = 0,
    offset: u64 = 0,
};

/// `DRM_BUFFER_BAR`: a buffer in the device's own memory, `size` bytes (a
/// multiple of a page) at `at` (a page's start) of its memory BAR `bar`,
/// named `id` as `DRM_BUFFER_NEW`'s are, in (`drmBarValid`). The kernel
/// maps it into programs, write-combining as Linux maps a GPU's VRAM,
/// and takes those mappings back when the driver frees it or ends.
pub const DrmBarBuffer = extern struct {
    id: u64,
    bar: u32,
    pad: u32 = 0,
    at: u64,
    size: u64,
};

/// `DRM_FENCE_SIGNAL`: the driver's fence `id` signalled, with error `err`
/// (0 for none, or a negative error number: its work was not done).
pub const DrmFence = extern struct {
    id: u64,
    err: i32 = 0,
    pad: u32 = 0,
};

/// `DRM_EVENT`: the open file (`NodeRequest.file`) and the event.
pub const DrmEvent = extern struct {
    file: u64,
    event: [DRM_EVENT_MAX]u8 align(8) = @splat(0),
};

pub const DRM_ATTACH = ioc(R | W, 21, @sizeOf(DrmAttach));
pub const DRM_BUFFER_NEW = ioc(R | W, 22, @sizeOf(DrmBuffer));
/// The argument is the buffer's id (a `u64`).
pub const DRM_BUFFER_FREE = ioc(W, 23, 8);
pub const DRM_EVENT = ioc(W, 24, @sizeOf(DrmEvent));
pub const DRM_FENCE_SIGNAL = ioc(W, 27, @sizeOf(DrmFence));
pub const DRM_BUFFER_BAR = ioc(W, 28, @sizeOf(DrmBarBuffer));

/// The texts of a `DrmAttach`, if the kernel takes them: the name as a
/// node's (`nodeName`), the description and the date printable ASCII,
/// each ended by a 0 byte.
pub fn drmTexts(a: *const DrmAttach) ?struct { name: []const u8, desc: []const u8, date: []const u8 } {
    var as_node: NodeAttach = .{ .name = a.name };
    const name = nodeName(&as_node) orelse return null;
    const desc = printable(&a.desc) orelse return null;
    const date = printable(&a.date) orelse return null;
    return .{ .name = a.name[0..name.len], .desc = a.desc[0..desc], .date = a.date[0..date] };
}

/// The length of the printable text in `bytes`, ended by a 0 byte;
/// null for none such.
fn printable(bytes: []const u8) ?usize {
    const len = for (bytes, 0..) |c, i| {
        if (c == 0) break i;
        if (c < 0x20 or c > 0x7E) return null;
    } else return null;
    return len;
}

/// Whether a fence's signal may be as `f` says: an id that is one (not 0),
/// no padding, and an error of none or an error number.
pub fn drmFenceValid(f: *const DrmFence) bool {
    return f.id != 0 and f.pad == 0 and f.err <= 0 and f.err >= -4095;
}

/// Whether an answer's wait may be as `w` says: a flag known.
pub fn nodeWaitValid(w: *const NodeWait) bool {
    return w.flags & ~NODE_WAIT_EXISTS == 0;
}

/// Whether an answer's signal may be as `s` says: a fence named, no flag.
pub fn nodeSignalValid(s: *const NodeSignal) bool {
    return s.fence != 0 and s.flags == 0;
}

/// Whether a buffer may be made of `size` bytes and named `id`, in a
/// window of `window` bytes.
pub fn drmBufferValid(size: u64, id: u64, window: u64) bool {
    return size != 0 and size <= window and id != 0 and id < NODE_RELEASE_BUFFER;
}

/// Whether a buffer in a BAR may be as `b` says, of a BAR of `bar_size`
/// bytes (0: none, or one of I/O ports): an id as `drmBufferValid`'s, no
/// padding, whole pages wholly inside the BAR.
pub fn drmBarValid(b: *const DrmBarBuffer, bar_size: u64) bool {
    if (b.id == 0 or b.id >= NODE_RELEASE_BUFFER or b.pad != 0 or b.bar >= 6) return false;
    if (b.size == 0 or b.size % 4096 != 0 or b.at % 4096 != 0) return false;
    const span = (bar_size +| 4095) / 4096 * 4096;
    return b.at < span and b.size <= span - b.at;
}

/// The length of the event in `e`, as its header says, if the kernel
/// takes it: 8 bytes (the header) to `DRM_EVENT_MAX`, a multiple of 8,
/// of a type of the driver's own.
pub fn drmEventLength(e: *const DrmEvent) ?u32 {
    const kind = le32(e.event[0..4]);
    const len = le32(e.event[4..8]);
    if (kind < DRM_EVENT_DRIVER or len < 8 or len > DRM_EVENT_MAX or len % 8 != 0) return null;
    return len;
}

/// Whether a give may write `bytes` bytes at `at` of an argument of
/// `size` bytes whose direction is `dir` (`iocDir`): within it, aligned
/// to what it writes, and given back to the caller. `NODE_NOWHERE`, for
/// nothing written, always may.
pub fn drmGiveAt(at: u32, bytes: u32, size: u32, dir: u32) bool {
    if (at == NODE_NOWHERE) return true;
    if (dir & NODE_IOC_READ == 0) return false;
    return at % bytes == 0 and at <= size and bytes <= size - at;
}

fn le32(b: *const [4]u8) u32 {
    return @as(u32, b[0]) | @as(u32, b[1]) << 8 | @as(u32, b[2]) << 16 | @as(u32, b[3]) << 24;
}

// A Wi-Fi radio whose driver is the process.
//
// The kernel's 802.11 station layer is on the other side (`wlan0`, and
// `nl80211` above it): the device's slot is made a radio by whoever may
// start its driver (`kernel/driver_programs.zig`), and the process
// attaches to it with `WIFI_ATTACH`, which gives the radio's address,
// its bands and whether it scans by itself, and makes the memory the two
// share, `mmap` at `WIFI_OFFSET`: a header (`WifiHeader`, the first page)
// of four counters and an entry for each slot, then `WIFI_SLOTS` pages
// for what the kernel asks (frames to send, a channel to go to, a scan),
// then as many for what the process tells (frames heard, a scan's end).
// The radio's interface comes with the attach and goes with the claim.
//
// The rings are kept as a network card's are (above): one producer and
// one consumer each, free-running counters, the entry and the page
// written before the counter, everything copied by the kernel before it
// looks at it. The kernel tells the process by ending its `read` when it
// put an entry into a ring the process had emptied; the process tells
// the kernel with `WIFI_KICK`, and the kernel takes everything in then,
// on the process's thread.

/// The `mmap` offset of the shared memory.
pub const WIFI_OFFSET: u64 = 15 << REGION_SHIFT;
/// Entries in each direction (a card's own receive ring is as long).
pub const WIFI_SLOTS: u32 = 64;
/// The bytes of a slot: a page, so no frame crosses one.
pub const WIFI_BUF: u32 = 4096;
/// The shortest frame heard that is taken: an acknowledgement's header.
pub const WIFI_MIN_FRAME: u32 = 10;
pub const WIFI_SIZE: u64 = 4096 + 2 * @as(u64, WIFI_SLOTS) * WIFI_BUF;

/// What an entry from the kernel asks (`WifiEntry.kind`): send the frame
/// in its page on the channel the radio is on; go to channel `freq`; scan
/// as the `WifiScan` in its page says (a radio that scans by itself);
/// stop the scan; the station's network is now as the `WifiLink` in its
/// page says (for a radio whose firmware keeps the BSS: its BSSID,
/// whether it is associated, and then the rates and timing of the BSS).
pub const WIFI_TX_FRAME: u16 = 1;
pub const WIFI_TX_CHANNEL: u16 = 2;
pub const WIFI_TX_SCAN: u16 = 3;
pub const WIFI_TX_SCAN_ABORT: u16 = 4;
pub const WIFI_TX_LINK: u16 = 5;
/// What an entry from the process tells: a frame heard on `freq` with
/// `signal` dBm, the frame in its page; the scan ended (`flags` has
/// `WIFI_SCAN_ABORTED` when it was stopped); how the frames sent went
/// since the last such entry (`freq`: those the peer acknowledged,
/// `signal`: those given up, each at most `WIFI_STATUS_MAX`; a radio
/// that cannot tell sends none); the radio could not follow the network
/// last told with `WIFI_TX_LINK` (its card did not take it): the station
/// leaves the network it is joining or has, and the `WIFI_TX_LINK` that
/// tells so is where the radio begins anew. The radio goes back to the
/// channel it was on before the scan by itself.
pub const WIFI_RX_FRAME: u16 = 1;
pub const WIFI_RX_SCAN_DONE: u16 = 2;
pub const WIFI_RX_TX_STATUS: u16 = 3;
pub const WIFI_RX_LINK_FAILED: u16 = 4;
pub const WIFI_SCAN_ABORTED: u16 = 1;
/// The most frames one `WIFI_RX_TX_STATUS` entry tells of, each way.
pub const WIFI_STATUS_MAX: u32 = 4096;

/// An entry of either ring.
pub const WifiEntry = extern struct {
    kind: u16 = 0,
    flags: u16 = 0,
    len: u32 = 0,
    freq: u32 = 0,
    signal: i32 = 0,
};

pub const WifiHeader = extern struct {
    /// What the kernel has put in, and the process taken.
    tx_head: u32 align(64),
    tx_tail: u32 align(64),
    /// What the process has put in, and the kernel taken in.
    rx_head: u32 align(64),
    rx_tail: u32 align(64),
    tx: [WIFI_SLOTS]WifiEntry align(64),
    rx: [WIFI_SLOTS]WifiEntry,
    /// The driver's own counters: written by the process, read by the
    /// tests only.
    counters: [32]u64 align(64),
};

comptime {
    if (@sizeOf(WifiHeader) > 4096) @compileError("the header is one page");
}

/// Where slot `i` of the kernel's ring is in the shared memory.
pub fn wifiTxBuf(i: u32) u64 {
    return 4096 + @as(u64, i % WIFI_SLOTS) * WIFI_BUF;
}

/// Where slot `i` of the process's ring is.
pub fn wifiRxBuf(i: u32) u64 {
    return 4096 + (@as(u64, WIFI_SLOTS) + i % WIFI_SLOTS) * WIFI_BUF;
}

/// How many entries a ring's consumer may take: null when the counters
/// cannot be.
pub fn wifiFilled(head: u32, tail: u32) ?u32 {
    const n = head -% tail;
    return if (n > WIFI_SLOTS) null else n;
}

/// The radio scans by itself (its firmware): the kernel asks for a whole
/// scan with `WIFI_TX_SCAN` rather than visiting the channels itself.
pub const WIFI_F_SCAN: u8 = 1;
/// The bands it has (`WifiAttach.bands`), a bit per `nl80211_band`.
pub const WIFI_BAND_2GHZ: u32 = 1 << 0;
pub const WIFI_BAND_5GHZ: u32 = 1 << 1;

/// The version of what the two sides say to each other through the
/// shared memory (the entries' kinds and what their pages hold:
/// `WifiScan`, `WifiLink`), counted up with each change a side built
/// before it would misread. 1: `WifiLink` with the association's rates,
/// slot time, beacon interval and DTIM period, and
/// `WIFI_RX_LINK_FAILED`. A process built before there was a version
/// says 0 here (the byte was the high half of its flags, which had none
/// set there).
pub const WIFI_VERSION: u8 = 1;

/// `WIFI_ATTACH`: the radio's address, what it does, the version its
/// driver was built for (`WIFI_VERSION`) and its bands, in; the shared
/// memory's size and `mmap` offset and the radio's wiphy number, out. A
/// driver of another version is refused with `EPROTONOSUPPORT`, the
/// kernel's version written back in its place.
pub const WifiAttach = extern struct {
    mac: [6]u8,
    flags: u8 = 0,
    version: u8 = WIFI_VERSION,
    bands: u32 = WIFI_BAND_2GHZ,
    wiphy: u32 = 0,
    size: u64 = 0,
    offset: u64 = 0,
};

/// Whether what an attach says is one the kernel takes: an address that
/// is one station's (not a group's, not zero), its flags and bands known,
/// a band at least.
/// Whether an attach is of the version this side was built for.
pub fn wifiVersionOk(a: *const WifiAttach) bool {
    return a.version == WIFI_VERSION;
}

pub fn wifiAttachValid(a: *const WifiAttach) bool {
    if ((a.mac[0] & 1) != 0 or (a.mac[0] | a.mac[1] | a.mac[2] | a.mac[3] | a.mac[4] | a.mac[5]) == 0) return false;
    if (a.flags & ~WIFI_F_SCAN != 0) return false;
    return a.bands != 0 and a.bands & ~(WIFI_BAND_2GHZ | WIFI_BAND_5GHZ) == 0;
}

pub const WIFI_SCAN_FREQS = 64;
pub const WIFI_SCAN_SSIDS = 4;
pub const WIFI_SCAN_IE = 256;

/// A scan as the kernel asks it (`WIFI_TX_SCAN`'s page): the channels,
/// the SSIDs to probe for (none: listen only), the elements to add to the
/// probes, the BSSID probed for. A channel where the rules forbid sending
/// first is in `passive` (a bit per channel): listened on only.
pub const WifiScan = extern struct {
    n_freqs: u16 = 0,
    n_ssids: u8 = 0,
    _pad: u8 = 0,
    ie_len: u16 = 0,
    bssid: [6]u8 = @splat(0xFF),
    passive: u64 = 0,
    freqs: [WIFI_SCAN_FREQS]u32 = @splat(0),
    ssid_len: [WIFI_SCAN_SSIDS]u8 = @splat(0),
    ssids: [WIFI_SCAN_SSIDS][32]u8 = @splat(@splat(0)),
    ie: [WIFI_SCAN_IE]u8 = @splat(0),

    /// Whether it is one that can be (for the driver, which takes it from
    /// memory the kernel writes, as the kernel takes what the driver
    /// writes: checked before it is used).
    pub fn valid(s: *const WifiScan) bool {
        if (s.n_freqs == 0 or s.n_freqs > WIFI_SCAN_FREQS or s.n_ssids > WIFI_SCAN_SSIDS or s.ie_len > WIFI_SCAN_IE) return false;
        for (s.ssid_len[0..s.n_ssids]) |l| if (l > 32) return false;
        return true;
    }

    pub fn ssid(s: *const WifiScan, k: usize) []const u8 {
        return s.ssids[k][0..s.ssid_len[k]];
    }

    pub fn isPassive(s: *const WifiScan, k: usize) bool {
        return s.n_ssids == 0 or s.passive & (@as(u64, 1) << @intCast(k)) != 0;
    }
};

comptime {
    if (@sizeOf(WifiScan) > WIFI_BUF) @compileError("a scan is one slot");
}

/// The station's network (`WIFI_TX_LINK`'s page): its BSSID (zero while
/// it has none: not joining, or left), whether it is associated (1) and
/// its association ID then, the BSS's channel. While associated also:
/// the rates the station and the access point share (a bit each, as
/// mac80211 numbers the 2.4 GHz band's: 0 to 3 are 1, 2, 5.5 and
/// 11 Mb/s, 4 to 11 are 6 to 54 Mb/s; at least one), whether the BSS
/// uses the short slot time, and its beacon interval in TUs and DTIM
/// period once a beacon gave them (0 until then). Told on each change,
/// the BSSID before the first frame to it.
pub const WifiLink = extern struct {
    bssid: [6]u8 = @splat(0),
    aid: u16 = 0,
    assoc: u8 = 0,
    flags: u8 = 0,
    dtim_period: u8 = 0,
    _pad: u8 = 0,
    freq: u32 = 0,
    rates: u16 = 0,
    beacon_int: u16 = 0,

    /// What a station's network can be: associated only with a BSSID, an
    /// AID as 802.11 has them (1 to 2007) and rates only while
    /// associated, no flag there is not.
    pub fn valid(l: *const WifiLink) bool {
        var zero = true;
        for (l.bssid) |b| zero = zero and b == 0;
        if (l.assoc > 1 or l._pad != 0 or l.flags & ~WIFI_LINK_SHORT_SLOT != 0 or l.rates & ~WIFI_RATES_ALL != 0) return false;
        if (l.assoc == 1) return !zero and l.aid >= 1 and l.aid <= 2007 and l.rates != 0;
        return l.aid == 0 and l.rates == 0 and l.flags == 0 and l.beacon_int == 0 and l.dtim_period == 0;
    }
};

/// `WifiLink.flags`: the BSS uses the short slot time (9 us).
pub const WIFI_LINK_SHORT_SLOT: u8 = 1;
/// `WifiLink.rates`: 802.11b's four, and 802.11a/g's eight.
pub const WIFI_RATES_CCK: u16 = 0x000F;
pub const WIFI_RATES_OFDM: u16 = 0x0FF0;
pub const WIFI_RATES_ALL: u16 = WIFI_RATES_CCK | WIFI_RATES_OFDM;

pub const WIFI_ATTACH = ioc(R | W, 25, @sizeOf(WifiAttach));
pub const WIFI_KICK = ioc(0, 26, 0);
