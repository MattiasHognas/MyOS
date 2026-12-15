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
//! - `ioctl(IRQ_ENABLE)`: the device's MSI (or MSI-X entry 0) to the
//!   kernel, and from then on `read` of 8 bytes gives how many interrupts
//!   came since the last read (waiting while none has), and `poll` and
//!   `epoll` say the descriptor is readable while one has;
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
