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

/// The most memory for DMA one device may have: 8 MiB, Linux's default
/// `RLIMIT_MEMLOCK`, which its VFIO counts pinned memory against.
pub const DMA_MAX: u64 = 8 << 20;
/// The first bus address given out. The rest are above it, in the order
/// they are asked for.
pub const DMA_BASE: u64 = 0x10_0000;
/// The most separate allocations of DMA memory one claim makes: a
/// virtio-net card's two queues of 128 buffers, two to a page, and the
/// queues' own pages are 132.
pub const DMA_PAGES = 256;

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
