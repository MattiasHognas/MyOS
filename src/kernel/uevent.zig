//! The kernel's device events: a device added or removed (by its
//! driver: `input/evdev.zig`) or one a program asked for by writing its
//! `uevent` file in `/sys`, made into Linux's message
//! (`uevent_core.zig`), numbered (`SEQNUM`, from 1 on, one count for the
//! machine) and given to the sockets that listen (`netlink.kernelEvent`).

const std = @import("std");

const heap = @import("heap.zig");
const netlink = @import("netlink.zig");
pub const core = @import("uevent_core.zig");

var seqnum: std.atomic.Value(u64) = .init(0);

/// The number of the last event sent (`/sys/kernel/uevent_seqnum`).
pub fn lastSeqnum() u64 {
    return seqnum.load(.monotonic);
}

pub const Error = error{ OutOfMemory, NoRoom };

/// Send the event `e` (its `seqnum` is given here). From a thread, with
/// no lock held.
pub fn send(e: core.Event) Error!void {
    const buf = try heap.allocator.alloc(u8, core.BUFFER_SIZE);
    defer heap.allocator.free(buf);
    var numbered = e;
    numbered.seqnum = seqnum.fetchAdd(1, .monotonic) + 1;
    const msg = try core.build(buf, numbered);
    netlink.kernelEvent(msg);
}

/// What a write of `text` to the `uevent` file of the device at
/// `devpath` (of `subsystem`, whose `uevent` file reads `device`) asks
/// for, sent (`core.parseWrite`): `error.Invalid` for a text that is
/// none.
pub fn written(text: []const u8, devpath: []const u8, subsystem: []const u8, device: []const u8) (Error || error{Invalid})!void {
    const synth = try heap.allocator.create(core.Synth);
    defer heap.allocator.destroy(synth);
    try core.parseWrite(text, synth);
    try send(.{ .action = synth.action, .devpath = devpath, .subsystem = subsystem, .synth = synth.vars(), .device = device, .seqnum = 0 });
}
