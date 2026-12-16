//! The parts of the NVMe driver that do not touch the hardware: the
//! layout of commands and completions, what the Identify data says,
//! building a command's PRP entries for a buffer, the queues' index
//! arithmetic, the bookkeeping of command IDs, what a completion's
//! status means and whether the command is sent again, and which queue
//! and interrupt each CPU gets. `nvme.zig` (the kernel's driver) and
//! `nvme_driver.zig` (the one that runs as a process) put them to work
//! on a controller; here they are tested on the host
//! (`tests/host/nvme_test.zig`) with a fake completion queue and fake
//! page tables.
//!
//! Everything the controller writes is untrusted: a completion names a
//! command ID that must be one in flight, the Identify data is checked
//! before the block layer is told anything, and every loop over what
//! the controller wrote is bounded by the size of the queue.
//!
//! The facts used, from the NVM Express Base Specification (2.0) and
//! checked against QEMU's `hw/nvme` (11.1): a submission entry is 64
//! bytes and a completion 16 (Figures "Common Command Format" and
//! "Common Completion Queue Entry Layout"); a completion's last word
//! holds the phase tag in bit 0 and the status above it (SC in bits 1-8,
//! SCT 9-11, CRD 12-13, More 14, DNR 15); PRP entries are as in section
//! 4.1.1: PRP1 may start anywhere in a page that is a multiple of four
//! bytes, PRP2 is the second page if the transfer ends there and
//! otherwise the address of a list of the remaining pages, each entry
//! page-aligned (QEMU's `nvme_map_prp` refuses others with "Invalid PRP
//! Offset"); MDTS (byte 77 of Identify Controller) is a power of two in
//! units of CAP.MPSMIN, 0 meaning no limit; VWC (byte 525) bit 0 says
//! there is a volatile write cache to flush.

const std = @import("std");

/// The memory page size the driver programs (CC.MPS = 0) and builds PRP
/// entries for.
pub const PAGE: u64 = 4096;

/// 64-byte submission queue entry.
pub const Sqe = extern struct {
    /// Opcode (bits 0-7) and command ID (bits 16-31).
    cdw0: u32,
    nsid: u32,
    rsvd: u64 = 0,
    mptr: u64 = 0,
    prp1: u64 = 0,
    prp2: u64 = 0,
    cdw10: u32 = 0,
    cdw11: u32 = 0,
    cdw12: u32 = 0,
    cdw13: u32 = 0,
    cdw14: u32 = 0,
    cdw15: u32 = 0,
};

/// 16-byte completion queue entry.
pub const Cqe = extern struct {
    dw0: u32,
    dw1: u32,
    sq_head: u16,
    sq_id: u16,
    cid: u16,
    /// Bit 0 = phase tag, bits 1-15 = status.
    status: u16,
};

comptime {
    std.debug.assert(@sizeOf(Sqe) == 64 and @sizeOf(Cqe) == 16);
}

/// Admin command opcodes.
pub const admin = struct {
    pub const create_sq: u8 = 0x01;
    pub const create_cq: u8 = 0x05;
    pub const identify: u8 = 0x06;
    pub const abort: u8 = 0x08;
    pub const set_features: u8 = 0x09;
};

/// Feature identifiers of Set Features.
pub const feature = struct {
    /// Number of Queues: the I/O submission and completion queues the
    /// host asks for (CDW11, zero-based) and the controller grants (DW0).
    pub const number_of_queues: u8 = 0x07;
};

/// NVM command set opcodes.
pub const io = struct {
    pub const flush: u8 = 0x00;
    pub const write: u8 = 0x01;
    pub const read: u8 = 0x02;
    /// A read's or write's Force Unit Access (bit 30 of CDW12): a write
    /// completes only once its data is on the medium, past any volatile
    /// write cache (NVMe base specification, Write command).
    pub const fua: u32 = 1 << 30;
};

// status

/// What a command's status (the 15 bits above the phase tag) means for
/// the request that sent it.
pub const Outcome = enum {
    ok,
    /// LBA Out of Range: the blocks are not on the namespace.
    out_of_range,
    /// The namespace, or that range of it, cannot be written.
    read_only,
    /// The driver gave up on the command (a timeout, a failed
    /// controller): `DRIVER_ABORTED`.
    aborted,
    /// Anything else: a media error, a data transfer error, a field the
    /// controller did not take.
    io_error,
};

/// The status the driver puts on a command it gave up on itself. Not a
/// value a controller sends: SCT 7 is vendor specific, SC 0xFF.
pub const DRIVER_ABORTED: u16 = 0x7FF;

/// The status the driver puts on a command in flight when it resets the
/// controller: the controller dropped it, so it is to be sent again (no
/// DNR). SCT 7, SC 0xFE, which no controller sends either.
pub const DRIVER_RESET: u16 = 0x7FE;

/// Command Abort Requested (generic): the controller ended the command
/// because the driver sent an Abort for it.
pub const ABORT_REQUESTED: u16 = 0x007;

/// How many times a command is sent again after a status that allows it
/// before it fails: Linux's default (`nvme_core.max_retries`).
pub const MAX_RETRIES: u8 = 5;

/// What becomes of a command once a status for it is in.
pub const Disposition = enum {
    /// Success: the request is done.
    done,
    /// Send the same command again.
    retry,
    /// The request fails with `outcome(status)`.
    fail,
};

/// What to do with a command that ended with `status` after it had been
/// sent again `retries` times: success is done; the driver's own "given
/// up" fails at once; a status with Do Not Retry fails at once (the
/// controller says it would fail the same way); anything else is sent
/// again, up to `MAX_RETRIES` times. As Linux decides it
/// (`nvme_decide_disposition`), without its multipath and its delay
/// (CRD), which a host that has not enabled ACRE never sees.
pub fn decide(status: u16, retries: u8) Disposition {
    if (outcome(status) == .ok) return .done;
    if (status == DRIVER_ABORTED or doNotRetry(status)) return .fail;
    if (retries >= MAX_RETRIES) return .fail;
    return .retry;
}

// I/O queues

/// The most I/O queue pairs the driver makes: one per CPU up to this many;
/// a machine with more CPUs shares them (`queueForCpu`). Linux makes one
/// per possible CPU; this is never more.
pub const MAX_IO_QUEUES: u16 = 32;

/// The I/O queue pairs to make for `cpus` CPUs when the controller has
/// granted `granted_sq` submission and `granted_cq` completion queues
/// (zero-based, as Set Features Number of Queues returns them): one per
/// CPU, never more than granted or than `MAX_IO_QUEUES`, at least one.
pub fn ioQueueCount(cpus: usize, granted_sq: u16, granted_cq: u16) u16 {
    const granted = @min(@as(usize, granted_sq) + 1, @as(usize, granted_cq) + 1);
    return @intCast(@max(1, @min(cpus, granted, MAX_IO_QUEUES)));
}

/// The CDW11 of Set Features Number of Queues asking for `n` of each.
pub fn queuesWanted(n: u16) u32 {
    const z: u32 = n - 1;
    return z | (z << 16);
}

/// The I/O queue (0-based index; its queue ID is one more) that CPU
/// number `cpu` submits to, of `count`: CPU i to queue i, and round again
/// where there are more CPUs than queues.
pub fn queueForCpu(cpu: u32, count: u16) u16 {
    return @intCast(cpu % count);
}

/// The MSI-X table entry I/O queue `index` interrupts through, in a table
/// of `table_size` entries of which entry 0 is the admin queue's: an
/// entry of its own where there are enough, else shared round-robin by
/// the I/O queues, and with only one entry, the admin queue's.
pub fn vectorEntry(index: u16, table_size: u16) u16 {
    if (table_size < 2) return 0;
    return 1 + index % (table_size - 1);
}

/// The CPU (number) table entry `entry` sends its interrupt to, with
/// `online` CPUs up: entry 0 (the admin queue) to the boot CPU; entry
/// e to CPU e - 1, the home of the first queue that uses it, or the boot
/// CPU if there is no such CPU (one that did not come up).
pub fn entryCpu(entry: u16, online: usize) u32 {
    if (entry == 0 or entry - 1 >= online) return 0;
    return entry - 1;
}

/// Status Code Type and Status Code of a status.
pub fn statusType(status: u16) u3 {
    return @truncate(status >> 8);
}
/// The Status Code of a status (its meaning depends on the type).
pub fn statusCode(status: u16) u8 {
    return @truncate(status);
}

/// Do Not Retry: the controller says trying again will fail the same way.
pub fn doNotRetry(status: u16) bool {
    return status & (1 << 14) != 0;
}

/// What `status` means (`Outcome`).
pub fn outcome(status: u16) Outcome {
    const code: u11 = @truncate(status); // SCT and SC; CRD, More and DNR do not change what happened
    return switch (code) {
        0x000 => .ok,
        0x080 => .out_of_range, // generic: LBA Out of Range
        0x020 => .read_only, // generic: Namespace is Write Protected
        0x182 => .read_only, // command specific: Write to Read Only Range
        DRIVER_ABORTED => .aborted,
        else => .io_error,
    };
}

// controller state

/// What CSTS says about the controller.
pub const Health = enum { ready, not_ready, fatal, gone };

/// Read the Controller Status register `csts`: all ones when the device
/// no longer answers (taken off the bus), CFS (bit 1) on a fatal error,
/// RDY (bit 0) clear when it has stopped processing commands.
pub fn health(csts: u32) Health {
    if (csts == 0xFFFF_FFFF) return .gone;
    if (csts & 2 != 0) return .fatal;
    if (csts & 1 == 0) return .not_ready;
    return .ready;
}

/// How long CAP.TO (bits 24-31 of CAP, in units of 500 ms) lets the
/// controller take to become ready or stop, in milliseconds; at least
/// 500, so a controller that says 0 still gets some time.
pub fn readyTimeoutMs(cap: u64) u64 {
    const units: u64 = (cap >> 24) & 0xFF;
    return @max(units, 1) * 500;
}

/// Byte offset of a doorbell from the start of the registers: queue
/// `qid`'s submission tail doorbell, or its completion head doorbell,
/// with CAP.DSTRD `dstrd` (section 3.1.4: 0x1000 + (2 qid + c) (4 << DSTRD)).
pub fn doorbellOffset(qid: u16, completion: bool, dstrd: u4) usize {
    const stride = @as(usize, 4) << dstrd;
    return 0x1000 + (2 * @as(usize, qid) + @intFromBool(completion)) * stride;
}

// identify

/// What the driver uses of Identify Controller.
pub const Controller = struct {
    /// The largest transfer of one command, in bytes.
    max_transfer: u32,
    /// There is a volatile write cache, which a flush empties.
    volatile_cache: bool,
    /// Number of namespaces (NN).
    namespaces: u32,
    /// The model number (MN), ASCII padded with spaces, as the
    /// controller gives it (`modelText` trims it).
    model: [40]u8,
    /// It takes Scatter Gather Lists for the NVM command set's data
    /// (SGLS, bytes 536-539, bits 0-1 not 0): a run of bus addresses is
    /// then one descriptor (`sglData`) instead of a list of its pages.
    sgl: bool = false,
};

/// The model number `mn` without the spaces it is padded with, every byte
/// that is not printable ASCII made a '?' in `buf`: what is shown of it.
pub fn modelText(mn: *const [40]u8, buf: *[40]u8) []const u8 {
    for (mn, buf) |c, *o| o.* = if (c >= 0x20 and c < 0x7F) c else '?';
    return std.mem.trim(u8, buf, " ");
}

/// The largest transfer the driver makes in one command: what one page
/// of PRP list can describe (512 entries, after the page PRP1 points at)
/// is at least 2 MiB. Linux allows up to 4 MiB (NVME_MAX_KB_SZ); this is
/// below it.
pub const MAX_TRANSFER: u32 = 512 * PAGE;

pub const IdentifyError = error{
    /// The controller cannot take 64-byte submission or 16-byte
    /// completion entries.
    EntrySize,
    /// It has no namespace.
    NoNamespace,
    /// Namespace 1 is not active (its size is zero).
    Inactive,
    /// The LBA format in use is not one the namespace lists.
    BadFormat,
    /// The format carries metadata with each block (separately or in an
    /// extended block): the driver gives the controller no room for it.
    Metadata,
    /// The block size is not 512 to 4096 bytes.
    BlockSize,
    /// The namespace is larger than 2^64 bytes.
    TooLarge,
};

/// The largest transfer allowed by MDTS `mdts` (in units of 4 KiB, the
/// minimum page size the driver requires), never above `MAX_TRANSFER`.
pub fn maxTransfer(mdts: u8) u32 {
    if (mdts == 0 or mdts > std.math.log2_int(u64, MAX_TRANSFER / PAGE)) return MAX_TRANSFER;
    return @intCast(PAGE << @intCast(mdts));
}

/// Read Identify Controller data `id`.
pub fn parseController(id: *const [4096]u8) IdentifyError!Controller {
    // SQES (byte 512) and CQES (513): the required (smallest) entry size in
    // bits 0-3, the largest in bits 4-7, as powers of two.
    const sqes = id[512];
    const cqes = id[513];
    if (sqes & 0xF > 6 or sqes >> 4 < 6) return error.EntrySize;
    if (cqes & 0xF > 4 or cqes >> 4 < 4) return error.EntrySize;
    const nn = std.mem.readInt(u32, id[516..520], .little);
    if (nn == 0) return error.NoNamespace;
    return .{
        .max_transfer = maxTransfer(id[77]),
        .volatile_cache = id[525] & 1 != 0,
        .namespaces = nn,
        .model = id[24..64].*,
        .sgl = std.mem.readInt(u32, id[536..540], .little) & 3 != 0,
    };
}

/// What the block layer is told about a namespace.
pub const Namespace = struct {
    /// NSZE: its size in logical blocks.
    blocks: u64,
    block_size: u32,
};

/// Read Identify Namespace data `id`: the LBA format in use (FLBAS bits
/// 0-3, and bits 5-6 above them when there are more than 16 formats),
/// which must be one of the NLBAF + 1 the namespace lists, have no
/// metadata (MS = 0) and blocks of 512 to 4096 bytes (LBADS 9 to 12).
pub fn parseNamespace(id: *const [4096]u8) IdentifyError!Namespace {
    const nsze = std.mem.readInt(u64, id[0..8], .little);
    if (nsze == 0) return error.Inactive;
    const nlbaf: usize = id[25]; // zero-based
    const flbas = id[26];
    const index: usize = (flbas & 0xF) | (@as(usize, (flbas >> 5) & 3) << 4);
    if (index > nlbaf or index >= 64) return error.BadFormat;
    const lbaf = std.mem.readInt(u32, id[128 + index * 4 ..][0..4], .little);
    const ms: u16 = @truncate(lbaf);
    if (ms != 0) return error.Metadata;
    const lbads: u8 = @truncate(lbaf >> 16);
    if (lbads < 9 or lbads > 12) return error.BlockSize;
    const block_size = @as(u32, 1) << @intCast(lbads);
    _ = std.math.mul(u64, nsze, block_size) catch return error.TooLarge;
    return .{ .blocks = nsze, .block_size = block_size };
}

/// The most blocks of `block_size` bytes one command moves.
pub fn maxBlocks(max_transfer: u32, block_size: u32) u32 {
    return @max(max_transfer / block_size, 1);
}

// PRP

/// A command's data pointer.
pub const Prps = struct {
    prp1: u64,
    prp2: u64,
    /// Entries written to the PRP list (0: no list).
    list_entries: usize,
};

pub const PrpError = error{
    /// Nothing to transfer.
    Empty,
    /// The buffer does not start on a multiple of four bytes, which PRP1
    /// requires.
    Misaligned,
    /// A page of the buffer is not mapped.
    Unmapped,
    /// More pages than the list has room for.
    TooLong,
};

/// The number of pages `len` bytes from address `addr` touch.
pub fn pagesSpanned(addr: u64, len: u64) u64 {
    if (len == 0) return 0;
    const first = addr / PAGE;
    const last = (addr + len - 1) / PAGE;
    return last - first + 1;
}

/// True if a list is needed for `len` bytes at `addr`: more than two pages.
pub fn needsList(addr: u64, len: u64) bool {
    return pagesSpanned(addr, len) > 2;
}

/// Build the PRP entries for `len` bytes at virtual address `virt`.
/// `pages.phys(v)` gives the physical address of virtual address `v`, or
/// null if it is not mapped. The first entry is the buffer's own first
/// byte; each later page's physical page goes into PRP2 (a second page)
/// or into `list`, whose physical address is `list_phys` (more). Every
/// page of the buffer is looked up, so a buffer that is not physically
/// contiguous is fine.
pub fn buildPrps(virt: u64, len: u64, pages: anytype, list: []u64, list_phys: u64) PrpError!Prps {
    if (len == 0) return error.Empty;
    if (virt % 4 != 0) return error.Misaligned;
    const n = pagesSpanned(virt, len);
    const first = pages.phys(virt) orelse return error.Unmapped;
    if (n == 1) return .{ .prp1 = first, .prp2 = 0, .list_entries = 0 };
    const second_virt = std.mem.alignBackward(u64, virt, PAGE) + PAGE;
    if (n == 2) {
        const second = pages.phys(second_virt) orelse return error.Unmapped;
        return .{ .prp1 = first, .prp2 = second & ~(PAGE - 1), .list_entries = 0 };
    }
    if (n - 1 > list.len) return error.TooLong;
    for (0..n - 1) |i| {
        const p = pages.phys(second_virt + i * PAGE) orelse return error.Unmapped;
        list[i] = p & ~(PAGE - 1);
    }
    return .{ .prp1 = first, .prp2 = list_phys, .list_entries = n - 1 };
}

/// PSDT (CDW0 bits 14-15) 01b: the command's data is described by an SGL
/// whose first descriptor is in the command (DPTR), not by PRP entries.
pub const PSDT_SGL: u32 = 1 << 14;

/// A command's data pointer (PRP1, PRP2 places) as one SGL Data Block
/// descriptor (section 4.3.2: the address in bytes 0-7, the length in
/// 8-11, the identifier in byte 15, type 0 and subtype 0): `len` bytes
/// from the bus address `addr`, one run.
pub fn sglData(addr: u64, len: u32) Prps {
    return .{ .prp1 = addr, .prp2 = len, .list_entries = 0 };
}

/// The PRP entries for `len` bytes from the bus address `addr`, which is
/// one run of bus addresses (the device's view of a request mapped by
/// the IOMMU): PRP1 the first byte, PRP2 the second page or the address
/// `list_addr` of a list of the pages after the first, written into
/// `list`. `error.TooLong` if the list has no room for them.
pub fn runPrps(addr: u64, len: u64, list: []u64, list_addr: u64) PrpError!Prps {
    if (len == 0) return error.Empty;
    if (addr % 4 != 0) return error.Misaligned;
    const n = pagesSpanned(addr, len);
    const second = std.mem.alignBackward(u64, addr, PAGE) + PAGE;
    if (n == 1) return .{ .prp1 = addr, .prp2 = 0, .list_entries = 0 };
    if (n == 2) return .{ .prp1 = addr, .prp2 = second, .list_entries = 0 };
    if (n - 1 > list.len) return error.TooLong;
    for (0..n - 1) |i| list[i] = second + i * PAGE;
    return .{ .prp1 = addr, .prp2 = list_addr, .list_entries = n - 1 };
}

// queues

/// The driver's end of a submission queue of `size` entries: where the
/// next command goes. The controller is told the new tail through the
/// queue's doorbell.
pub const SqCursor = struct {
    tail: u16 = 0,
    size: u16,

    /// The entry for the next command; moves the tail past it.
    pub fn push(c: *SqCursor) u16 {
        const at = c.tail;
        c.tail = if (at + 1 == c.size) 0 else at + 1;
        return at;
    }
};

/// The driver's end of a completion queue of `size` entries: the entry
/// it looks at next, and the phase tag a new entry there carries (1 on
/// the first pass, flipped each time the queue wraps around).
pub const CqCursor = struct {
    head: u16 = 0,
    phase: u1 = 1,
    size: u16,

    /// Past the entry at `head`: the next, and the phase flipped on a wrap.
    pub fn advance(c: *CqCursor) void {
        c.head += 1;
        if (c.head == c.size) {
            c.head = 0;
            c.phase ^= 1;
        }
    }
};

/// The commands in flight on a queue, by command ID, for `n` of them (at
/// most 64, so a set of them fits in a `u64`). A command ID is taken when
/// a command is submitted, finished when its completion arrives (or the
/// driver gives up on it), and released by the thread that waited for it
/// once it has read the status, so no completion can be mistaken for
/// that of a later command with the same ID.
pub fn Slots(comptime n: u16) type {
    comptime std.debug.assert(n > 0 and n <= 64);
    return struct {
        const Self = @This();
        pub const count = n;
        /// A slot's state: free, its command in flight, or finished.
        pub const State = enum(u8) { free, busy, done };

        state: [n]State = @splat(.free),
        status: [n]u16 = @splat(0),
        /// What each completion said in its DW0 (Set Features grants, Abort).
        result: [n]u32 = @splat(0),
        in_use: u16 = 0,

        /// A free command ID, now busy; null if all are taken.
        pub fn take(s: *Self) ?u16 {
            for (&s.state, 0..) |*st, i| {
                if (st.* == .free) {
                    st.* = .busy;
                    s.in_use += 1;
                    return @intCast(i);
                }
            }
            return null;
        }

        /// The completion for `cid` arrived with `status`. False, changing
        /// nothing, if no command with that ID is in flight: a controller
        /// that completes what it was not given, or twice.
        pub fn finish(s: *Self, cid: u16, status: u16) bool {
            return s.finishWith(cid, status, 0);
        }

        /// `finish`, keeping the completion's DW0 `result` too.
        pub fn finishWith(s: *Self, cid: u16, status: u16, result: u32) bool {
            if (cid >= n or s.state[cid] != .busy) return false;
            s.state[cid] = .done;
            s.status[cid] = status;
            s.result[cid] = result;
            return true;
        }

        /// Make a finished command busy again, as if its completion had
        /// never come: the test kernel's lost completion (`nvme.zig`).
        pub fn reopen(s: *Self, cid: u16) void {
            std.debug.assert(s.state[cid] == .done);
            s.state[cid] = .busy;
        }

        /// Whether command `cid` has finished.
        pub fn isDone(s: *const Self, cid: u16) bool {
            return s.state[cid] == .done;
        }

        /// Give back a command ID whose completion has been read.
        pub fn release(s: *Self, cid: u16) void {
            std.debug.assert(s.state[cid] == .done);
            s.state[cid] = .free;
            s.in_use -= 1;
        }

        /// Finish every command in flight with `status`; returns them.
        pub fn finishAll(s: *Self, status: u16) u64 {
            var set: u64 = 0;
            for (&s.state, 0..) |*st, i| {
                if (st.* == .busy) {
                    st.* = .done;
                    s.status[i] = status;
                    set |= @as(u64, 1) << @intCast(i);
                }
            }
            return set;
        }
    };
}

/// What `reap` found.
pub const Reaped = struct {
    /// The command IDs that completed.
    completed: u64 = 0,
    /// Entries consumed (the completion doorbell is to be told).
    consumed: u16 = 0,
    /// An entry named a command that is not in flight, or another
    /// submission queue: the controller is not to be trusted any more.
    bad: bool = false,
};

/// Take the new entries of completion queue `cq` (of `cursor.size`
/// entries) for submission queue `sq_id`, finishing their commands in
/// `slots`. Stops at the first entry not yet written, at a bad one, and
/// after one pass around the queue at most: what a controller writes
/// cannot keep this going.
pub fn reap(cq: []volatile Cqe, cursor: *CqCursor, slots: anytype, sq_id: u16) Reaped {
    var r: Reaped = .{};
    while (r.consumed < cursor.size) {
        const e = &cq[cursor.head];
        // The phase tag first: the rest of the entry is only read once it
        // says the entry is new.
        const status = e.status;
        if (status & 1 != cursor.phase) break;
        const cid = e.cid;
        if (e.sq_id != sq_id or !slots.finishWith(cid, status >> 1, e.dw0)) {
            r.bad = true;
            break;
        }
        r.completed |= @as(u64, 1) << @intCast(cid);
        r.consumed += 1;
        cursor.advance();
    }
    return r;
}
