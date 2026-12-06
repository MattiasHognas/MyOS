//! xHCI host controller: the USB 3.x controller of QEMU's `qemu-xhci`
//! and of real machines, driven far enough for the boot-protocol HID
//! devices of a keyboard, a mouse and a tablet (`hid.zig`).
//!
//! The controller is a set of registers in a BAR and four kinds of DMA
//! structure: the operational registers, a command ring, an event ring
//! per interrupter, and the device and endpoint contexts of the slots.
//! A driver talks to the controller by putting TRBs (16-byte transfer
//! request blocks) on rings and ringing doorbells; the controller works
//! them and posts events back. This is the smallest thing that works:
//! one controller, the slots of the devices it finds at boot, control
//! transfers on endpoint 0, and interrupt-in endpoints armed one TRB at
//! a time.
//!
//! Rings are pages of TRBs: the last slot of a transfer ring is a link
//! TRB back to the first, so a ring is circular. The controller takes a
//! TRB whose cycle bit matches the ring's cycle state and flips that
//! state as it takes a link; a guest writing a new lap writes the
//! flipped cycle bit, and when it wraps it gives the link TRB the cycle
//! of the lap that ends at it.
//!
//! Interrupts: one MSI-X vector for interrupter 0. Until
//! `enableInterrupts` the driver polls the event ring (that is how the
//! boot-time enumeration works, before the interrupt handler exists);
//! after it, the handler drains the ring, gives endpoint data to
//! `report_handler` and re-arms the endpoint.

const std = @import("std");

const pci = @import("pci.zig");
const msix = @import("msix.zig");
const driver = @import("driver.zig");
const pmm = @import("../kernel/pmm.zig");
const vmm = @import("../arch/x86_64/vmm.zig");
const idt = @import("../arch/x86_64/idt.zig");
const apic = @import("../arch/x86_64/apic.zig");
const clock = @import("../kernel/clock.zig");

const log = std.log.scoped(.xhci);

/// The MSI-X vector of interrupter 0, and its IDT vector.
pub const VECTOR: u8 = 60;

/// The most devices a slot is given to: the boot devices of a test
/// machine, and of a real one with a hub-less keyboard, mouse and
/// tablet. Devices beyond this are left unbound.
const MAX_DEVS: usize = 8;

/// How long a command or a control transfer may take before the driver
/// gives up on it. QEMU answers at once; a slow real device gets a
/// second, which enumeration is well inside of.
const DEADLINE_NS: u64 = std.time.ns_per_s;

/// A TRB as the controller sees it: the type is in bits 10-15 of the
/// control field, the cycle bit in its bit 0.
const Trb = extern struct {
    parameter: u64,
    status: u32,
    control: u32,
};

const TRB_IOC: u32 = 1 << 5; // interrupt on completion
const TRB_IDT: u32 = 1 << 6; // immediate data (the setup packet itself)
const TRB_DIR_IN: u32 = 1 << 16; // data flows in
const TRB_LINK_TC: u32 = 1 << 1; // link: flip the cycle state
const TRB_TYPE_SHIFT: u6 = 10;
const TRB_SLOT_SHIFT: u6 = 24; // the slot id of a command TRB

const TR_DATA: u6 = 3;
const TR_SETUP: u6 = 2;
const TR_STATUS: u6 = 4;
const TR_LINK: u6 = 6;

const CR_ENABLE_SLOT: u6 = 9;
const CR_ADDRESS_DEVICE: u6 = 11;
const CR_CONFIGURE_ENDPOINT: u6 = 12;
const CR_EVALUATE_CONTEXT: u6 = 13;

const ER_TRANSFER: u6 = 32;
const ER_COMMAND_COMPLETE: u6 = 33;

/// Endpoint types of the endpoint context's type field.
const EP_CONTROL: u3 = 4;
const EP_INTR_IN: u3 = 7;

const EP_STATE_RUNNING: u32 = 1;

const SLOT_STATE_DEFAULT: u32 = 1 << 27; // the slot context's state field

/// The register layout of the controller's BAR. The operational
/// registers start at CAPLENGTH, read from the first register; the port
/// registers follow the operational ones, and the runtime registers and
/// the doorbells sit where the capability registers say.
const USBCMD: usize = 0x00;
const USBSTS: usize = 0x04;
const CRCR: usize = 0x18;
const DCBAAP: usize = 0x30;
const PORT_BASE: usize = 0x400;
const PORT_SIZE: usize = 0x10;

const USBCMD_RS: u32 = 1 << 0;
const USBCMD_HCRST: u32 = 1 << 1;
const USBCMD_EIE: u32 = 1 << 2; // event interrupt enable
const USBSTS_HCH: u32 = 1 << 0; // host halted

const PORTSC_CCS: u32 = 1 << 0; // current connect status
const PORTSC_SPEED_SHIFT: u5 = 10;

const IMAN_IE: u32 = 1 << 1;
const ERDP_EHB: u32 = 1 << 3; // event handler busy, write-1-to-clear

/// A ring of TRBs: a page of data slots with a link TRB back to the
/// first in its last slot. `enq` is the slot a writer fills next,
/// `cycle` the cycle bit its TRBs carry, and the link TRB carries the
/// cycle of the lap that ends at it (see `advance`).
const Ring = struct {
    phys: u64,
    virt: [*]u8,
    slots: u16, // data slots (the page minus the link)
    enq: u16 = 0,
    cycle: u1 = 1,

    fn trb(r: *const Ring, i: u16) *Trb {
        return @ptrCast(@alignCast(&r.virt[@as(usize, i) * @sizeOf(Trb)]));
    }

    fn link(r: *const Ring) *Trb {
        return r.trb(r.slots);
    }

    /// Lay the ring out: the page is zeroed, so no TRB has a cycle bit
    /// yet; the link TRB points back to the first slot, flips the cycle
    /// state, and carries the first cycle.
    fn init(r: *Ring) void {
        r.link().* = .{
            .parameter = r.phys,
            .status = 0,
            .control = @as(u32, r.cycle) | (@as(u32, TR_LINK) << TRB_TYPE_SHIFT) | TRB_LINK_TC,
        };
    }

    /// Take the next slot. A wrap starts a new lap: the link TRB takes
    /// the cycle of the lap that ends at it, and the new lap's TRBs
    /// carry the flipped cycle.
    fn advance(r: *Ring) void {
        if (r.enq + 1 >= r.slots) {
            r.link().control = (@as(u32, r.cycle)) | (@as(u32, TR_LINK) << TRB_TYPE_SHIFT) | TRB_LINK_TC;
            r.enq = 0;
            r.cycle ^= 1;
        } else r.enq += 1;
    }
};

/// The controller as this driver sees it: one instance, the first xHCI
/// device PCI has.
var present: bool = false;
var ctrl_dev: pci.Device = std.mem.zeroes(pci.Device);
var mmio: [*]u8 = undefined;
var caplen: usize = 0;
var num_ports: u8 = 0;
var num_slots: u8 = 0;
var db_off: usize = 0;
var rts_off: usize = 0;

var dcbaa_phys: u64 = 0;
var dcbaa: [*]u64 = undefined;
var cmd_ring: Ring = .{ .phys = 0, .virt = undefined, .slots = 0 };
var ev_ring: Ring = .{ .phys = 0, .virt = undefined, .slots = 0 };
var ev_deq: u16 = 0; // the slot the guest reads next
var ev_cycle: u1 = 1; // the cycle bit the guest expects there

/// A device the driver has addressed: its slot, the port it sits on and
/// its rings. Endpoint data goes to `report_handler` by slot and
/// endpoint id.
const Dev = struct {
    slot: u8,
    port: u8, // the port register it was found on
    speed: u8,
    ctx_phys: u64, // the device context, the slot's entry in the DCBAA
    ep0: Ring = .{ .phys = 0, .virt = undefined, .slots = 0 },
    eps: [8]Ep = @splat(.{}),
};

/// An endpoint of a device: an interrupt-in endpoint armed with a ring
/// of one-TRB transfers, each into its own report buffer.
const Ep = struct {
    epid: u8 = 0, // 0: none
    ring: Ring = .{ .phys = 0, .virt = undefined, .slots = 0 },
    buffer_phys: u64 = 0,
    buffer: [*]u8 = undefined,
    packet_size: u16 = 0,
};

var devs: [MAX_DEVS]Dev = undefined;
var n_devs: usize = 0;

/// Where endpoint reports go, once there is somewhere to send them.
pub var report_handler: ?*const fn (slot: u8, epid: u8, data: []const u8) void = null;

fn reg32(off: usize) *volatile u32 {
    return @ptrCast(@alignCast(&mmio[off]));
}

fn read32(off: usize) u32 {
    return reg32(off).*;
}

fn write32(off: usize, val: u32) void {
    reg32(off).* = val;
}

fn opOff(off: usize) usize {
    return caplen + off;
}

/// A physical page as a ring: the page, reachable through the kernel's
/// direct map, with its slots and link laid out.
fn newRing() ?Ring {
    const phys = pmm.allocZeroed() orelse return null;
    const virt = pmm.physToVirt(phys);
    var r: Ring = .{
        .phys = phys,
        .virt = virt,
        .slots = @intCast(@divFloor(4096, @sizeOf(Trb)) - 1),
    };
    r.init();
    return r;
}

fn freeRing(r: *Ring) void {
    if (r.phys != 0) pmm.free(r.phys);
    r.* = .{ .phys = 0, .virt = undefined, .slots = 0 };
}

/// The size of the BAR at `idx`, learned by writing all ones and reading
/// it back, and the BAR restored. The read-back's low four bits are the
/// BAR's own flags (memory, 64-bit, prefetchable), not size.
fn barSize(d: pci.Device, idx: u8) u64 {
    const lo = pci.read32(d, 0x10 + idx * 4);
    const hi = pci.read32(d, 0x14 + idx * 4);
    pci.write32(d, 0x10 + idx * 4, 0xFFFF_FFFF);
    pci.write32(d, 0x14 + idx * 4, 0xFFFF_FFFF);
    const size = ~(pci.read32(d, 0x10 + idx * 4) & 0xFFFF_FFF0) + 1;
    pci.write32(d, 0x10 + idx * 4, lo);
    pci.write32(d, 0x14 + idx * 4, hi);
    return size;
}

/// Bring the xHCI controller `d` up: reset it, lay out its rings and
/// run it. Ports are then readable; nothing is enumerated until
/// `hid.start`. True when the controller is running.
pub fn init(d: pci.Device) bool {
    pci.enableBusMaster(d);
    const bar = pci.bar(d, 0);
    const size = barSize(d, 0);
    if (size < 0x4000) {
        log.warn("xHCI BAR0 is {x} bytes: too small", .{size});
        return false;
    }
    mmio = @ptrFromInt(vmm.mapMmio(bar, size));

    caplen = read32(0x00) & 0xFF;
    const hcs1 = read32(0x04);
    num_ports = @truncate(hcs1 >> 24);
    num_slots = @truncate(hcs1);
    db_off = read32(0x14);
    rts_off = read32(0x18);
    if (caplen != 0x40 or num_ports == 0 or num_slots == 0) {
        log.warn("xHCI capabilities odd: caplen {d}, ports {d}, slots {d}", .{ caplen, num_ports, num_slots });
        return false;
    }

    // The device context base address array: a device context pointer
    // per slot, slot 0 unused.
    if ((@as(usize, num_slots) + 1) * 8 > 4096) {
        log.warn("xHCI has {d} slots: too many for one page", .{num_slots});
        return false;
    }
    dcbaa_phys = pmm.allocZeroed() orelse return false;
    dcbaa = @ptrCast(@alignCast(pmm.physToVirt(dcbaa_phys)));

    // The command ring and the event ring, and the event ring's single
    // segment table entry: one segment of the whole ring page.
    cmd_ring = newRing() orelse return false;
    ev_ring = newRing() orelse {
        freeRing(&cmd_ring);
        return false;
    };
    ev_deq = 0;
    ev_cycle = 1;
    const erst_phys = pmm.allocZeroed() orelse {
        freeRing(&cmd_ring);
        freeRing(&ev_ring);
        return false;
    };
    const erst: *Trb = @ptrCast(@alignCast(pmm.physToVirt(erst_phys)));
    erst.* = .{ .parameter = ev_ring.phys, .status = @as(u32, ev_ring.slots) + 1, .control = 0 };

    // Reset the controller, point it at the rings, and run it.
    write32(opOff(USBCMD), USBCMD_HCRST);
    const halted_at = clock.nanos() + DEADLINE_NS;
    while (read32(opOff(USBSTS)) & USBSTS_HCH == 0) {
        if (clock.nanos() > halted_at) {
            log.warn("xHCI did not halt after a reset", .{});
            return false;
        }
    }
    write32(opOff(CRCR), @truncate(cmd_ring.phys));
    write32(opOff(CRCR + 4), @truncate(cmd_ring.phys >> 32));
    write32(opOff(DCBAAP), @truncate(dcbaa_phys));
    write32(opOff(DCBAAP + 4), @truncate(dcbaa_phys >> 32));
    // Interrupter 0: its event ring segment table, and its dequeue
    // pointer at the ring's start.
    const ir = rts_off + 0x20;
    write32(ir + 0x08, 1); // ERSTSZ: one segment
    write32(ir + 0x10, @truncate(erst_phys));
    write32(ir + 0x14, @truncate(erst_phys >> 32));
    write32(ir + 0x18, @truncate(ev_ring.phys));
    write32(ir + 0x1C, 0);
    write32(opOff(USBCMD), USBCMD_RS);
    ctrl_dev = d;
    present = true;
    log.info("{d} ports, {d} slots", .{ num_ports, num_slots });
    return true;
}

/// What the PCI core calls when the xHCI controller turns up: bring the
/// controller up. The devices on its ports are enumerated by `hid.start`,
/// once the terminal can take their characters.
pub fn probe(api: *const driver.Api, d: pci.Device, boot: pci.Boot) void {
    _ = api;
    _ = boot;
    _ = init(d);
}

/// True when a controller is up.
pub fn isPresent() bool {
    return present;
}

/// The number of ports of the controller.
pub fn portCount() u8 {
    return num_ports;
}

/// The port status register of port `i`.
pub fn portStatus(i: u8) u32 {
    return read32(opOff(PORT_BASE + PORT_SIZE * @as(usize, i)));
}

fn devOf(slot: u8) ?*Dev {
    for (devs[0..n_devs]) |*dev| {
        if (dev.slot == slot) return dev;
    }
    return null;
}

fn removeDev(slot: u8) void {
    for (devs[0..n_devs], 0..) |*dev, i| {
        if (dev.slot == slot) {
            freeRing(&dev.ep0);
            for (&dev.eps) |*ep| {
                freeRing(&ep.ring);
                if (ep.buffer_phys != 0) pmm.free(ep.buffer_phys);
            }
            if (dev.ctx_phys != 0) pmm.free(dev.ctx_phys);
            dcbaa[@as(usize, slot)] = 0;
            devs[i] = devs[n_devs - 1];
            n_devs -= 1;
            return;
        }
    }
}

/// Post a command TRB on the command ring and ring its doorbell. The
/// completion is taken off the event ring by `waitEvent` (there are no
/// interrupts during enumeration).
fn sendCmd(typ: u6, slot: u8, parameter: u64) void {
    const r = &cmd_ring;
    r.trb(r.enq).* = .{
        .parameter = parameter,
        .status = 0,
        .control = (@as(u32, typ) << TRB_TYPE_SHIFT) |
            (@as(u32, slot) << TRB_SLOT_SHIFT) |
            @as(u32, r.cycle),
    };
    r.advance();
    write32(db_off, 0); // doorbell 0: run the command ring
}

/// Hands the dequeue pointer back to the controller with the busy bit
/// set: that clears the controller's interrupt-pending flag, and if
/// events are left in the ring the controller raises the interrupt
/// again for them.
fn postDeq() void {
    const deq = ev_ring.phys + @as(u64, ev_deq) * @sizeOf(Trb);
    const ir = rts_off + 0x20;
    const lo: u32 = @truncate(deq);
    write32(ir + 0x18, lo | ERDP_EHB);
    write32(ir + 0x1C, @truncate(deq >> 32));
}

/// An event off the event ring: null when the ring is empty (its next
/// slot's cycle bit is not the one the guest expects). The dequeue
/// pointer then goes back to the controller (see postDeq), so events
/// that arrive meanwhile raise the interrupt again.
fn nextEvent() ?Trb {
    const t = ev_ring.trb(ev_deq);
    if ((t.control & 1) != @as(u32, ev_cycle)) return null;
    const trb = t.*;
    ev_deq += 1;
    if (ev_deq >= ev_ring.slots + 1) {
        ev_deq = 0;
        ev_cycle ^= 1;
    }
    postDeq();
    return trb;
}

/// Wait for an event of a kind, within a second. Events of other kinds
/// (a port change, say) are dropped: during enumeration there is
/// nothing else the driver cares about.
fn waitEvent(typ: u6) ?Trb {
    const until = clock.nanos() + DEADLINE_NS;
    while (clock.nanos() < until) {
        if (nextEvent()) |t| {
            const ty: u6 = @intCast((t.control >> TRB_TYPE_SHIFT) & 0x3F);
            if (ty == typ) return t;
        }
    }
    return null;
}

fn ccodeOf(t: Trb) u8 {
    return @truncate(t.status >> 24); // 1: success
}

/// Enable a slot: the controller gives one back, in the completion.
pub fn enableSlot() error{Failed}!u8 {
    if (!present) return error.Failed;
    sendCmd(CR_ENABLE_SLOT, 0, 0);
    const t = waitEvent(ER_COMMAND_COMPLETE) orelse {
        log.err("enable slot: no completion", .{});
        return error.Failed;
    };
    if (ccodeOf(t) != 1) {
        log.err("enable slot: completion code {d}", .{ccodeOf(t)});
        return error.Failed;
    }
    const slot: u8 = @truncate(t.control >> 24);
    if (slot == 0 or slot > num_slots) return error.Failed;
    return slot;
}

/// Address a device: give it a slot context (its port, its speed, no
/// route: the devices sit on root ports) and an endpoint 0 context with
/// the smallest maximum packet size, until the device descriptor says
/// what its endpoint 0 really takes (`setEp0Mps`).
pub fn addressSlot(slot: u8, port: u8, speed: u8, mps0: u16) error{Failed}!void {
    if (n_devs >= MAX_DEVS) return error.Failed;
    var ep0 = newRing() orelse return error.Failed;
    const ctx = pmm.allocZeroed() orelse {
        freeRing(&ep0);
        return error.Failed;
    };
    const c: [*]u32 = @ptrCast(@alignCast(pmm.physToVirt(ctx)));
    // The input control context: add the slot and endpoint 0 contexts.
    c[0] = 0; // drop flags
    c[1] = 0x3; // add: slot context and endpoint 0 context
    // The slot context at +32.
    c[8] = @as(u32, speed) << 20; // the device's speed; route string 0
    c[9] = (@as(u32, port) + 1) << 16; // the root port number
    c[10] = 0; // tt_info: interrupter 0
    c[11] = SLOT_STATE_DEFAULT; // the slot state
    // The endpoint 0 context at +64.
    c[16] = EP_STATE_RUNNING;
    c[17] = (@as(u32, EP_CONTROL) << 3) | (@as(u32, mps0) << 16);
    const lo: u32 = @truncate(ep0.phys);
    c[18] = lo | 1; // the dequeue pointer and its cycle
    c[19] = @truncate(ep0.phys >> 32);

    const dev_ctx = pmm.allocZeroed() orelse {
        freeRing(&ep0);
        pmm.free(ctx);
        return error.Failed;
    };
    dcbaa[@as(usize, slot)] = dev_ctx;
    devs[n_devs] = .{ .slot = slot, .port = port, .speed = speed, .ctx_phys = dev_ctx, .ep0 = ep0 };
    n_devs += 1;

    sendCmd(CR_ADDRESS_DEVICE, slot, ctx);
    pmm.free(ctx);
    const t = waitEvent(ER_COMMAND_COMPLETE) orelse {
        removeDev(slot);
        return error.Failed;
    };
    if (ccodeOf(t) != 1) {
        removeDev(slot);
        return error.Failed;
    }
}

/// Endpoint 0's real maximum packet size, from the device descriptor:
/// an evaluate-context command that changes the endpoint 0 context.
pub fn setEp0Mps(slot: u8, mps0: u16) error{Failed}!void {
    const dev = devOf(slot) orelse return error.Failed;
    const ctx = pmm.allocZeroed() orelse return error.Failed;
    const c: [*]u32 = @ptrCast(@alignCast(pmm.physToVirt(ctx)));
    c[0] = 0; // drop flags
    c[1] = 0x2; // add the endpoint 0 context only
    // The endpoint 0 context at +64, with the new maximum packet size.
    c[16] = EP_STATE_RUNNING;
    c[17] = (@as(u32, EP_CONTROL) << 3) | (@as(u32, mps0) << 16);
    const lo: u32 = @truncate(dev.ep0.phys);
    c[18] = lo | 1;
    c[19] = @truncate(dev.ep0.phys >> 32);
    sendCmd(CR_EVALUATE_CONTEXT, slot, ctx);
    pmm.free(ctx);
    const t = waitEvent(ER_COMMAND_COMPLETE) orelse return error.Failed;
    if (ccodeOf(t) != 1) return error.Failed;
}

/// A control transfer on endpoint 0: the setup packet, and for a read
/// the buffer the data comes in (its length is the transfer's result).
/// The data TRB of a read carries the interrupt-on-completion bit, so
/// the event says how much of the buffer the device took.
pub fn ctrl(slot: u8, setup: [8]u8, data: ?[]u8) error{Failed}!usize {
    const dev = devOf(slot) orelse return error.Failed;
    const r = &dev.ep0;
    const in = (setup[0] & 0x80) != 0;

    const setup_trb = r.trb(r.enq);
    setup_trb.* = .{
        .parameter = std.mem.readInt(u64, &setup, .little),
        .status = 8,
        .control = (@as(u32, TR_SETUP) << TRB_TYPE_SHIFT) | @as(u32, r.cycle) | TRB_IDT,
    };
    r.advance();

    if (data) |d| {
        // The buffer's physical address comes from the page tables, not
        // from the direct map's offset: a caller's buffer can be on a
        // kernel stack, which is mapped in its own region.
        const virt: u64 = @intFromPtr(d.ptr);
        if (virt % pmm.PAGE_SIZE + d.len > pmm.PAGE_SIZE) return error.Failed;
        const buf_phys = vmm.translate(vmm.kernel_root, virt) orelse return error.Failed;
        const t = r.trb(r.enq);
        t.* = .{
            .parameter = buf_phys,
            .status = @intCast(d.len),
            .control = (@as(u32, TR_DATA) << TRB_TYPE_SHIFT) | @as(u32, r.cycle),
        };
        if (in) t.control |= TRB_DIR_IN | TRB_IOC;
        r.advance();
    }

    const status_trb = r.trb(r.enq);
    status_trb.* = .{
        .parameter = 0,
        .status = 0,
        .control = (@as(u32, TR_STATUS) << TRB_TYPE_SHIFT) | @as(u32, r.cycle),
    };
    if (!in) status_trb.control |= TRB_IOC; // an out transfer's event comes at the status
    r.advance();

    write32(db_off + 4 * @as(usize, slot), 1); // endpoint 0's doorbell

    const t = waitEvent(ER_TRANSFER) orelse {
        log.err("ctrl: no event (slot {d})", .{slot});
        return error.Failed;
    };
    const ccode = ccodeOf(t);
    if (ccode != 1 and ccode != 13) { // 13: a short packet, which is normal
        log.err("ctrl: slot {d}, ccode {d}, len {d}", .{ slot, ccode, t.status & 0xFFFF });
        return error.Failed;
    }
    if (data) |d| {
        if (in) {
            // The event's length is what the data TRB's buffer did not
            // take: the transfer is the difference.
            const left: usize = @intCast(t.status & 0xFFFF);
            return d.len - @min(left, d.len);
        }
    }
    return 0;
}

/// Configure an endpoint: give the device an endpoint context for an
/// interrupt-in endpoint of its own, with a ring of one-TRB transfers
/// into a report buffer, and arm the first one.
pub fn configEp(slot: u8, epid: u8, mps: u16, interval: u8) error{Failed}!void {
    const dev = devOf(slot) orelse return error.Failed;
    var ring = newRing() orelse return error.Failed;
    const buffer = pmm.allocZeroed() orelse {
        freeRing(&ring);
        return error.Failed;
    };
    const ctx = pmm.allocZeroed() orelse {
        freeRing(&ring);
        pmm.free(buffer);
        return error.Failed;
    };
    const c: [*]u32 = @ptrCast(@alignCast(pmm.physToVirt(ctx)));
    c[0] = 0; // drop flags
    // Add this endpoint's context, and the slot context with it (the
    // controller checks the slot flag is set and the endpoint 0 flag is
    // not: a configure never adds endpoint 0).
    c[1] = 1 | (@as(u32, 1) << @intCast(epid));
    // The endpoint context at +32*(epid+1).
    const e = c[8 * (epid + 1) ..][0..4];
    e[0] = EP_STATE_RUNNING | (@as(u32, interval) << 16);
    e[1] = (@as(u32, EP_INTR_IN) << 3) | (@as(u32, mps) << 16);
    const lo: u32 = @truncate(ring.phys);
    e[2] = lo | 1;
    e[3] = @truncate(ring.phys >> 32);

    var found = false;
    for (&dev.eps) |*ep| {
        if (ep.epid == 0) {
            ep.* = .{
                .epid = epid,
                .ring = ring,
                .buffer_phys = buffer,
                .buffer = @ptrCast(@alignCast(pmm.physToVirt(buffer))),
                .packet_size = mps,
            };
            found = true;
            break;
        }
    }
    if (!found) {
        freeRing(&ring);
        pmm.free(buffer);
        pmm.free(ctx);
        return error.Failed;
    }
    sendCmd(CR_CONFIGURE_ENDPOINT, slot, ctx);
    pmm.free(ctx);
    const t = waitEvent(ER_COMMAND_COMPLETE) orelse return error.Failed;
    if (ccodeOf(t) != 1) return error.Failed;
    armEp(slot, epid);
}

/// Put a report request on an endpoint's ring and ring its doorbell.
fn armEp(slot: u8, epid: u8) void {
    const dev = devOf(slot) orelse return;
    for (&dev.eps) |*ep| {
        if (ep.epid != epid) continue;
        const r = &ep.ring;
        r.trb(r.enq).* = .{
            .parameter = ep.buffer_phys,
            .status = ep.packet_size,
            .control = (@as(u32, TR_DATA) << TRB_TYPE_SHIFT) |
                @as(u32, r.cycle) | TRB_IOC | TRB_DIR_IN,
        };
        r.advance();
        write32(db_off + 4 * @as(usize, slot), epid);
        return;
    }
}

/// The interrupt handler: drain the event ring, give endpoint data to
/// the report handler, and re-arm the endpoints whose reports were
/// taken. The dequeue pointer then goes back with the busy bit set,
/// as Linux's xhci_handle_event does: that clears the controller's
/// interrupt-pending flag even when the drain found nothing to take --
/// an interrupt that arrived for an event already handled, say -- and
/// without that the controller would suppress every interrupt after
/// it. Events that arrived meanwhile raise the interrupt again.
fn onInterrupt(_: *idt.Frame) void {
    while (nextEvent()) |t| {
        const typ: u6 = @intCast((t.control >> TRB_TYPE_SHIFT) & 0x3F);
        const slot: u8 = @truncate(t.control >> 24);
        const epid: u8 = @truncate((t.control >> 16) & 0xFF);
        if (typ != ER_TRANSFER) continue;
        const dev = devOf(slot) orelse continue;
        for (&dev.eps) |*ep| {
            if (ep.epid != epid) continue;
            if (report_handler) |h| {
                const left: usize = @intCast(t.status & 0xFFFF);
                const taken = ep.packet_size - @min(left, ep.packet_size);
                h(slot, epid, ep.buffer[0..taken]);
            }
            armEp(slot, epid);
        }
    }
    postDeq();
}

/// Turn the controller's interrupts on: the MSI-X vector of interrupter
/// 0, its interrupt mask cleared, and the command register's event
/// interrupt enable. Events posted before this raise the interrupt as
/// soon as the mask is cleared.
pub fn enableInterrupts() void {
    if (!present) return;
    idt.register(VECTOR, onInterrupt);
    if (msix.find(ctrl_dev)) |t| {
        msix.route(t, 0, VECTOR, apic.id());
        msix.enable(t);
    } else {
        log.warn("xHCI has no MSI-X: no interrupts, only polling", .{});
        return;
    }
    const ir = rts_off + 0x20;
    write32(opOff(USBCMD), read32(opOff(USBCMD)) | USBCMD_EIE);
    write32(ir + 0x00, IMAN_IE);
    // Enumeration polled the event ring without the controller ever
    // raising: its last event left the busy bit (EHB) in ERDP set, and
    // with it set the controller suppresses every interrupt it would
    // raise from here on -- the handler that clears EHB never runs, so
    // nothing ever would. Hand the dequeue pointer back with the busy
    // bit set to clear it; any event still queued raises at once.
    postDeq();
    log.info("xHCI: interrupts on (vector {d})", .{VECTOR});
}
