//! xHCI host controller: the USB 3.x controller of QEMU's `qemu-xhci`
//! and of real machines, driven far enough for the boot-protocol HID
//! devices of a keyboard, a mouse and a tablet (`hid.zig`). It is written
//! against the driver interface (`driver.zig`) and reaches nothing of the
//! kernel but that; it runs as a process (`xhci_main.zig`, the
//! interface's calls system calls, `driver_proc.zig`), never in the
//! kernel's ring.
//!
//! The controller is a set of registers in a BAR and four kinds of DMA
//! structure: the operational registers, a command ring, an event ring
//! per interrupter, and the device and endpoint contexts of the slots.
//! A driver talks to the controller by putting TRBs (16-byte transfer
//! request blocks) on rings and ringing doorbells; the controller works
//! them and posts events back. This is the smallest thing that works:
//! one controller, the slots of the devices it finds at its start,
//! control transfers on endpoint 0, and interrupt-in endpoints armed one
//! TRB at a time. Every structure is in memory the interface gives for
//! DMA, which the IOMMU holds the controller to.
//!
//! Rings are pages of TRBs: the last slot of a transfer ring is a link
//! TRB back to the first, so a ring is circular. The controller takes a
//! TRB whose cycle bit matches the ring's cycle state and flips that
//! state as it takes a link; a guest writing a new lap writes the
//! flipped cycle bit, and when it wraps it gives the link TRB the cycle
//! of the lap that ends at it.
//!
//! Interrupts: MSI-X entry 0, for interrupter 0. While the devices are
//! enumerated the driver looks at the event ring itself, within a
//! deadline; after, its thread waits for the interrupt, drains the ring,
//! gives endpoint data to `report_handler` and re-arms the endpoint.

const std = @import("std");
const driver = @import("driver.zig");

/// The interface the driver's probe is handed.
pub var api: *const driver.Api = undefined;

/// What a driver program declares it matches: USB's xHCI class.
pub const MATCH: driver.Match = .{ .class = .{ .class = 0x0c, .subclass = 0x03, .progif = 0x30 } };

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
const TRB_TYPE_SHIFT: u5 = 10;
const TRB_SLOT_SHIFT: u5 = 24; // the slot id of a command TRB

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
const CONFIG: usize = 0x38;
const PORT_BASE: usize = 0x400;
const PORT_SIZE: usize = 0x10;

const USBCMD_RS: u32 = 1 << 0;
const USBCMD_HCRST: u32 = 1 << 1;
const USBCMD_EIE: u32 = 1 << 2; // event interrupt enable
const USBSTS_HCH: u32 = 1 << 0; // host halted
const USBSTS_CNR: u32 = 1 << 11; // controller not ready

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

    fn trb(r: *const Ring, i: u16) *volatile Trb {
        return @ptrCast(@alignCast(&r.virt[@as(usize, i) * @sizeOf(Trb)]));
    }

    fn link(r: *const Ring) *volatile Trb {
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

/// The controller as this driver sees it.
var present: bool = false;
var ctrl_dev: driver.Device = undefined;
var mmio: [*]volatile u8 = undefined;
var caplen: usize = 0;
var num_ports: u8 = 0;
var num_slots: u8 = 0;
var db_off: usize = 0;
var rts_off: usize = 0;

var dcbaa: [*]volatile u64 = undefined;
var cmd_ring: Ring = .{ .phys = 0, .virt = undefined, .slots = 0 };
var ev_ring: Ring = .{ .phys = 0, .virt = undefined, .slots = 0 };
var ev_deq: u16 = 0; // the slot the driver reads next
var ev_cycle: u1 = 1; // the cycle bit the driver expects there

/// A page for the input contexts of commands, one command at a time;
/// and one for the data of control transfers.
var input_ctx: u64 = 0;
var ctrl_buf: u64 = 0;

/// A device the driver has addressed: its slot, the port it sits on and
/// its rings. Endpoint data goes to `report_handler` by slot and
/// endpoint id.
const Dev = struct {
    slot: u8,
    port: u8, // the port register it was found on
    speed: u8,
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

/// Where endpoint reports go.
pub var report_handler: ?*const fn (slot: u8, epid: u8, data: []const u8) void = null;

/// The thread that takes the controller's events, once started.
var worker: ?*anyopaque = null;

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

/// A line of log through the interface, formatted here.
pub fn logf(level: driver.Level, comptime fmt: []const u8, args: anytype) void {
    var buf: [160]u8 = undefined;
    const msg = std.fmt.bufPrintSentinel(&buf, fmt, args, 0) catch
        std.fmt.bufPrintSentinel(&buf, "(message too long)", .{}, 0) catch unreachable;
    api.log(level, msg.ptr);
}

/// A page for DMA, zeroed: its bus address and the driver's address of
/// it. Null when none is left.
fn page() ?struct { phys: u64, virt: [*]u8 } {
    const phys = api.alloc_page();
    if (phys == 0) return null;
    const virt = api.page_address(phys);
    if (virt == 0) return null;
    return .{ .phys = phys, .virt = @ptrFromInt(virt) };
}

/// A page as a ring, with its slots and link laid out.
fn newRing() ?Ring {
    const p = page() orelse return null;
    var r: Ring = .{
        .phys = p.phys,
        .virt = p.virt,
        .slots = @intCast(@divFloor(4096, @sizeOf(Trb)) - 1),
    };
    r.init();
    return r;
}

/// Wait, within the deadline, for `done` to say true of the register at
/// `off`. False when the deadline passed.
fn waitReg(off: usize, comptime done: fn (u32) bool) bool {
    const until = api.clock_ns() + DEADLINE_NS;
    while (!done(read32(off))) {
        if (api.clock_ns() > until) return false;
        api.thread_yield();
    }
    return true;
}

fn halted(v: u32) bool {
    return v & USBSTS_HCH != 0;
}

fn resetDone(v: u32) bool {
    return v & USBCMD_HCRST == 0;
}

fn ready(v: u32) bool {
    return v & USBSTS_CNR == 0;
}

/// Bring the controller `d` up: stop it, reset it, lay out its rings and
/// run it. Ports are then readable. True when the controller is running.
fn init(d: driver.Device) bool {
    api.pci_bus_master(d);
    const bar = api.pci_bar(d, 0);
    if (bar == 0) {
        logf(.warn, "BAR0 is not memory", .{});
        return false;
    }
    // The capability registers say where the rest is; then all of it.
    const caps: [*]volatile u8 = @ptrFromInt(api.map_registers(bar, 0x20));
    if (@intFromPtr(caps) == 0) return false;
    mmio = caps;
    caplen = read32(0x00) & 0xFF;
    const hcs1 = read32(0x04);
    num_ports = @truncate(hcs1 >> 24);
    num_slots = @truncate(hcs1);
    db_off = read32(0x14) & ~@as(usize, 3);
    rts_off = read32(0x18) & ~@as(usize, 0x1F);
    if (caplen < 0x20 or num_ports == 0 or num_slots == 0) {
        logf(.warn, "capabilities odd: caplen {d}, ports {d}, slots {d}", .{ caplen, num_ports, num_slots });
        return false;
    }
    // The device context base address array: a device context pointer
    // per slot, slot 0 unused; and no more slots than devices here.
    if (num_slots > MAX_DEVS) num_slots = MAX_DEVS;
    const span = @max(
        caplen + PORT_BASE + PORT_SIZE * @as(usize, num_ports),
        db_off + 4 * (@as(usize, num_slots) + 1),
        rts_off + 0x40,
    );
    const all = api.map_registers(bar, span);
    if (all == 0) return false;
    mmio = @ptrFromInt(all);

    const dcbaa_page = page() orelse return false;
    dcbaa = @ptrCast(@alignCast(dcbaa_page.virt));

    // The command ring and the event ring, and the event ring's single
    // segment table entry: one segment of the whole ring page.
    cmd_ring = newRing() orelse return false;
    ev_ring = newRing() orelse return false;
    ev_deq = 0;
    ev_cycle = 1;
    const erst = page() orelse return false;
    const erst_entry: *volatile Trb = @ptrCast(@alignCast(erst.virt));
    erst_entry.* = .{ .parameter = ev_ring.phys, .status = @as(u32, ev_ring.slots) + 1, .control = 0 };
    input_ctx = (page() orelse return false).phys;
    ctrl_buf = (page() orelse return false).phys;

    // Stop the controller (a driver before this one may have left it
    // running), reset it, point it at the rings, and run it.
    write32(opOff(USBCMD), 0);
    if (!waitReg(opOff(USBSTS), halted)) {
        logf(.warn, "the controller did not halt", .{});
        return false;
    }
    write32(opOff(USBCMD), USBCMD_HCRST);
    if (!waitReg(opOff(USBCMD), resetDone) or !waitReg(opOff(USBSTS), ready)) {
        logf(.warn, "the controller did not come out of its reset", .{});
        return false;
    }
    write32(opOff(CONFIG), num_slots);
    write32(opOff(CRCR), @as(u32, @truncate(cmd_ring.phys)) | 1);
    write32(opOff(CRCR + 4), @truncate(cmd_ring.phys >> 32));
    write32(opOff(DCBAAP), @truncate(dcbaa_page.phys));
    write32(opOff(DCBAAP + 4), @truncate(dcbaa_page.phys >> 32));
    // Interrupter 0: its event ring segment table, and its dequeue
    // pointer at the ring's start.
    const ir = rts_off + 0x20;
    write32(ir + 0x08, 1); // ERSTSZ: one segment
    write32(ir + 0x18, @truncate(ev_ring.phys));
    write32(ir + 0x1C, @truncate(ev_ring.phys >> 32));
    deq_hi = @truncate(ev_ring.phys >> 32);
    write32(ir + 0x10, @truncate(erst.phys));
    write32(ir + 0x14, @truncate(erst.phys >> 32));
    write32(opOff(USBCMD), USBCMD_RS);
    ctrl_dev = d;
    present = true;
    logf(.info, "{d} ports, {d} slots", .{ num_ports, num_slots });
    return true;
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

/// A device left unbound: its slot's context forgotten (its pages stay
/// the claim's, given back with it).
fn removeDev(slot: u8) void {
    for (devs[0..n_devs], 0..) |*dev, i| {
        if (dev.slot == slot) {
            dcbaa[@as(usize, slot)] = 0;
            devs[i] = devs[n_devs - 1];
            n_devs -= 1;
            return;
        }
    }
}

/// Post a command TRB on the command ring and ring its doorbell. The
/// completion is taken off the event ring by `waitEvent`.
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

/// The upper half of the dequeue pointer the controller has: the ring is
/// one page, so it changes only once, at the start.
var deq_hi: u32 = 0;

/// Hands the dequeue pointer back to the controller with the busy bit
/// set: that clears the controller's interrupt-pending flag, and if
/// events are left in the ring the controller raises the interrupt
/// again for them. The upper half is written only when it changes: each
/// write of a register is a trip to the device (a VM exit in a virtual
/// machine), on the path of every key.
fn postDeq() void {
    const deq = ev_ring.phys + @as(u64, ev_deq) * @sizeOf(Trb);
    const ir = rts_off + 0x20;
    const lo: u32 = @truncate(deq);
    const hi: u32 = @truncate(deq >> 32);
    if (hi != deq_hi) {
        write32(ir + 0x1C, hi);
        deq_hi = hi;
    }
    write32(ir + 0x18, lo | ERDP_EHB);
}

/// Whether the event ring has an event the driver has not taken.
fn eventWaiting() bool {
    return (ev_ring.trb(ev_deq).control & 1) == @as(u32, ev_cycle);
}

/// An event off the event ring: null when the ring is empty (its next
/// slot's cycle bit is not the one the driver expects).
fn nextEvent() ?Trb {
    if (!eventWaiting()) return null;
    const trb = ev_ring.trb(ev_deq).*;
    ev_deq += 1;
    if (ev_deq >= ev_ring.slots + 1) {
        ev_deq = 0;
        ev_cycle ^= 1;
    }
    return trb;
}

/// Wait for an event of a kind, within the deadline: a command's
/// completion, or (`typ` `ER_TRANSFER`) a transfer on endpoint 0 of
/// `slot`. A report of a device bound already, which may come while the
/// next is bound (a key pressed meanwhile, or while a driver started
/// again binds its devices), is taken as the thread takes it, so its
/// endpoint is armed again; other events (a port change, say) are
/// dropped: during enumeration nothing else is cared about.
fn waitEvent(typ: u6, slot: u8) ?Trb {
    const until = api.clock_ns() + DEADLINE_NS;
    while (api.clock_ns() < until) {
        if (nextEvent()) |t| {
            postDeq();
            const ty: u6 = @intCast((t.control >> TRB_TYPE_SHIFT) & 0x3F);
            if (ty == ER_TRANSFER and endpointOf(t) != 1) {
                transferDone(t);
                continue;
            }
            if (ty == typ and (ty != ER_TRANSFER or slotOf(t) == slot)) return t;
            continue;
        }
        api.thread_yield();
    }
    return null;
}

fn ccodeOf(t: Trb) u8 {
    return @truncate(t.status >> 24); // 1: success
}

fn inputContext() [*]volatile u32 {
    const p: [*]u8 = @ptrFromInt(api.page_address(input_ctx));
    @memset(p[0..4096], 0);
    return @ptrCast(@alignCast(p));
}

/// Enable a slot: the controller gives one back, in the completion.
pub fn enableSlot() error{Failed}!u8 {
    if (!present) return error.Failed;
    sendCmd(CR_ENABLE_SLOT, 0, 0);
    const t = waitEvent(ER_COMMAND_COMPLETE, 0) orelse {
        logf(.err, "enable slot: no completion", .{});
        return error.Failed;
    };
    if (ccodeOf(t) != 1) {
        logf(.err, "enable slot: completion code {d}", .{ccodeOf(t)});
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
    const ep0 = newRing() orelse return error.Failed;
    const dev_ctx = page() orelse return error.Failed;
    const c = inputContext();
    // The input control context: add the slot and endpoint 0 contexts.
    c[1] = 0x3;
    // The slot context at +32.
    c[8] = (@as(u32, speed) << 20) | (@as(u32, 1) << 27); // the speed, one context entry
    c[9] = (@as(u32, port) + 1) << 16; // the root port number
    c[10] = 0; // tt_info: interrupter 0
    c[11] = SLOT_STATE_DEFAULT;
    // The endpoint 0 context at +64.
    c[16] = EP_STATE_RUNNING;
    c[17] = (@as(u32, 3) << 1) | (@as(u32, EP_CONTROL) << 3) | (@as(u32, mps0) << 16); // three errors allowed
    const lo: u32 = @truncate(ep0.phys);
    c[18] = lo | 1; // the dequeue pointer and its cycle
    c[19] = @truncate(ep0.phys >> 32);
    c[20] = 8; // the average TRB length of a control endpoint

    dcbaa[@as(usize, slot)] = dev_ctx.phys;
    devs[n_devs] = .{ .slot = slot, .port = port, .speed = speed, .ep0 = ep0 };
    n_devs += 1;

    sendCmd(CR_ADDRESS_DEVICE, slot, input_ctx);
    const t = waitEvent(ER_COMMAND_COMPLETE, 0) orelse {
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
    const c = inputContext();
    c[1] = 0x2; // add the endpoint 0 context only
    // The endpoint 0 context at +64, with the new maximum packet size.
    c[16] = EP_STATE_RUNNING;
    c[17] = (@as(u32, 3) << 1) | (@as(u32, EP_CONTROL) << 3) | (@as(u32, mps0) << 16);
    const lo: u32 = @truncate(dev.ep0.phys);
    c[18] = lo | 1;
    c[19] = @truncate(dev.ep0.phys >> 32);
    c[20] = 8;
    sendCmd(CR_EVALUATE_CONTEXT, slot, input_ctx);
    const t = waitEvent(ER_COMMAND_COMPLETE, 0) orelse return error.Failed;
    if (ccodeOf(t) != 1) return error.Failed;
}

/// A control transfer on endpoint 0: the setup packet, and for a read
/// the buffer the data comes in (its length is the transfer's result),
/// at most a page. The data goes through the driver's page for control
/// transfers. The data TRB of a read carries the interrupt-on-completion
/// bit, so the event says how much of the buffer the device took.
pub fn ctrl(slot: u8, setup: [8]u8, data: ?[]u8) error{Failed}!usize {
    const dev = devOf(slot) orelse return error.Failed;
    const r = &dev.ep0;
    const in = (setup[0] & 0x80) != 0;
    const buf: [*]u8 = @ptrFromInt(api.page_address(ctrl_buf));

    const setup_trb = r.trb(r.enq);
    setup_trb.* = .{
        .parameter = std.mem.readInt(u64, &setup, .little),
        .status = 8,
        .control = (@as(u32, TR_SETUP) << TRB_TYPE_SHIFT) | @as(u32, r.cycle) | TRB_IDT |
            (if (data != null) (if (in) @as(u32, 3) << 16 else @as(u32, 2) << 16) else 0), // the transfer type
    };
    r.advance();

    if (data) |d| {
        if (d.len > 4096) return error.Failed;
        if (!in) @memcpy(buf[0..d.len], d);
        const t = r.trb(r.enq);
        t.* = .{
            .parameter = ctrl_buf,
            .status = @intCast(d.len),
            .control = (@as(u32, TR_DATA) << TRB_TYPE_SHIFT) | @as(u32, r.cycle) |
                (if (in) TRB_DIR_IN | TRB_IOC else 0),
        };
        r.advance();
    }

    const status_trb = r.trb(r.enq);
    status_trb.* = .{
        .parameter = 0,
        .status = 0,
        // The status stage goes the other way of the data, in when none.
        .control = (@as(u32, TR_STATUS) << TRB_TYPE_SHIFT) | @as(u32, r.cycle) |
            (if (data != null and in) 0 else TRB_DIR_IN) |
            (if (in and data != null) 0 else TRB_IOC), // an out transfer's event comes at the status
    };
    r.advance();

    write32(db_off + 4 * @as(usize, slot), 1); // endpoint 0's doorbell

    const t = waitEvent(ER_TRANSFER, slot) orelse {
        logf(.err, "ctrl: no event (slot {d})", .{slot});
        return error.Failed;
    };
    const ccode = ccodeOf(t);
    if (ccode != 1 and ccode != 13) { // 13: a short packet, which is normal
        logf(.err, "ctrl: slot {d}, ccode {d}, len {d}", .{ slot, ccode, t.status & 0xFFFFFF });
        return error.Failed;
    }
    if (data) |d| {
        if (in) {
            // The event's length is what the data TRB's buffer did not
            // take: the transfer is the difference.
            const left: usize = @intCast(t.status & 0xFFFFFF);
            const got = d.len - @min(left, d.len);
            @memcpy(d[0..got], buf[0..got]);
            return got;
        }
    }
    return 0;
}

/// Configure an endpoint: give the device an endpoint context for an
/// interrupt-in endpoint of its own, with a ring of one-TRB transfers
/// into a report buffer, and arm the first one.
pub fn configEp(slot: u8, epid: u8, mps: u16, interval: u8) error{Failed}!void {
    const dev = devOf(slot) orelse return error.Failed;
    if (epid < 2 or epid > 31) return error.Failed;
    const ep = for (&dev.eps) |*ep| {
        if (ep.epid == 0) break ep;
    } else return error.Failed;
    const ring = newRing() orelse return error.Failed;
    const buffer = page() orelse return error.Failed;
    const c = inputContext();
    // Add this endpoint's context, and the slot context with it (the
    // controller checks the slot flag is set and the endpoint 0 flag is
    // not: a configure never adds endpoint 0).
    c[1] = 1 | (@as(u32, 1) << @intCast(epid));
    // The slot context: as many context entries as this endpoint needs.
    c[8] = (@as(u32, dev.speed) << 20) | (@as(u32, epid) << 27);
    c[9] = (@as(u32, dev.port) + 1) << 16;
    // The endpoint context at +32*(epid+1).
    const e = c[8 * (@as(usize, epid) + 1) ..][0..5];
    e[0] = EP_STATE_RUNNING | (@as(u32, interval) << 16);
    e[1] = (@as(u32, 3) << 1) | (@as(u32, EP_INTR_IN) << 3) | (@as(u32, mps) << 16);
    const lo: u32 = @truncate(ring.phys);
    e[2] = lo | 1;
    e[3] = @truncate(ring.phys >> 32);
    e[4] = @as(u32, mps) | (@as(u32, mps) << 16); // the average TRB length, the most an interval carries

    ep.* = .{
        .epid = epid,
        .ring = ring,
        .buffer_phys = buffer.phys,
        .buffer = buffer.virt,
        .packet_size = mps,
    };
    sendCmd(CR_CONFIGURE_ENDPOINT, slot, input_ctx);
    const t = waitEvent(ER_COMMAND_COMPLETE, 0) orelse {
        ep.epid = 0;
        return error.Failed;
    };
    if (ccodeOf(t) != 1) {
        ep.epid = 0;
        return error.Failed;
    }
    armEp(dev, ep);
}

/// Put a report request on an endpoint's ring and ring its doorbell.
fn armEp(dev: *Dev, ep: *Ep) void {
    const r = &ep.ring;
    r.trb(r.enq).* = .{
        .parameter = ep.buffer_phys,
        .status = ep.packet_size,
        .control = (@as(u32, TR_DATA) << TRB_TYPE_SHIFT) |
            @as(u32, r.cycle) | TRB_IOC | TRB_DIR_IN,
    };
    r.advance();
    write32(db_off + 4 * @as(usize, dev.slot), ep.epid);
}

/// The events the controller posted, taken: endpoint data given to the
/// report handler and the endpoints whose reports were taken re-armed.
/// The dequeue pointer then goes back with the busy bit set, as Linux's
/// xhci_handle_event does: that clears the controller's interrupt-pending
/// flag even when the drain found nothing to take (an interrupt that
/// arrived for an event already handled, say), and without that the
/// controller would hold back every interrupt after it. Events that
/// arrived meanwhile raise the interrupt again.
fn drain() void {
    while (nextEvent()) |t| {
        const typ: u6 = @intCast((t.control >> TRB_TYPE_SHIFT) & 0x3F);
        if (typ == ER_TRANSFER) transferDone(t);
    }
    postDeq();
}

fn slotOf(t: Trb) u8 {
    return @truncate(t.control >> 24);
}

fn endpointOf(t: Trb) u8 {
    return @truncate((t.control >> 16) & 0x1F);
}

/// A transfer on an interrupt endpoint ended: its data to the report
/// handler, and the endpoint armed again.
fn transferDone(t: Trb) void {
    const slot = slotOf(t);
    const epid = endpointOf(t);
    const dev = devOf(slot) orelse return;
    for (&dev.eps) |*ep| {
        if (ep.epid != epid) continue;
        const ccode = ccodeOf(t);
        if (ccode == 1 or ccode == 13) if (report_handler) |h| {
            const left: usize = @intCast(t.status & 0xFFFFFF);
            const taken = ep.packet_size - @min(left, ep.packet_size);
            h(slot, epid, ep.buffer[0..taken]);
        };
        armEp(dev, ep);
    }
}

/// The interrupt: the thread's wait ends with it (in a process, the wait
/// itself is what the interrupt ends).
fn onInterrupt() callconv(.c) void {
    if (worker) |w| api.thread_wake(w);
}

fn waiting(_: ?*anyopaque) callconv(.c) bool {
    return eventWaiting();
}

/// The driver's thread: the controller's events taken, then the wait for
/// more.
fn work() callconv(.c) void {
    while (true) {
        api.wait_while(waiting, null);
        drain();
    }
}

/// Turn the controller's interrupts on: MSI-X entry 0, interrupter 0's
/// interrupt enabled, and the command register's event interrupt enable;
/// then the thread that takes the events. False if there is none.
pub fn start() bool {
    if (!api.msix_setup(ctrl_dev, 0, onInterrupt)) {
        logf(.warn, "no MSI-X", .{});
        return false;
    }
    const ir = rts_off + 0x20;
    write32(opOff(USBCMD), read32(opOff(USBCMD)) | USBCMD_EIE);
    write32(ir + 0x00, IMAN_IE);
    // Enumeration took the events off the ring itself, without the
    // controller ever raising: hand the dequeue pointer back with the
    // busy bit set, so the next event raises the interrupt.
    postDeq();
    worker = api.thread_spawn(work) orelse return false;
    return true;
}

/// Bring the controller `d` up: false when it cannot be used.
pub fn probe(api_: *const driver.Api, d: driver.Device) bool {
    api = api_;
    if (api.version != driver.VERSION) {
        logf(.err, "driver interface version {d}, the driver was written for {d}: not using it", .{ api.version, driver.VERSION });
        return false;
    }
    return init(d);
}
