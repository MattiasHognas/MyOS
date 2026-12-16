//! An interface beside the stack's for `/test/packet`: `test0`, whose
//! every frame sent comes back to it as an answer (the two Ethernet
//! addresses swapped), so that packet sockets, route netlink and the
//! interface `ioctl`s can be tried with no Wi-Fi under them.

const std = @import("std");
const kernel_root = @import("root");
const links = kernel_root.kernel.net.links;
const heap = kernel_root.kernel.heap;

/// Its interface number while it is there (`links.newIndex`).
pub var index: u32 = 0;
pub const MAC: [6]u8 = .{ 0x02, 0x00, 0x00, 0x00, 0x00, 0x40 };

var ctx_byte: u8 = 0;
/// Frames sent through it, and whether it is up.
pub var sent = std.atomic.Value(u32).init(0);
var up = std.atomic.Value(bool).init(false);

fn send(_: *anyopaque, frame: []const u8) links.SendError!void {
    if (frame.len > 1514) return error.TooLong;
    const a = heap.allocator.dupe(u8, frame) catch return error.NoMemory;
    defer heap.allocator.free(a);
    @memcpy(a[0..6], frame[6..12]);
    @memcpy(a[6..12], frame[0..6]);
    _ = sent.fetchAdd(1, .acq_rel);
    links.deliver(index, a);
}

fn setUp(_: *anyopaque, on: bool) bool {
    up.store(on, .release);
    links.setState(index, on, on);
    return true;
}

/// `test0` comes, down.
pub fn plugIn() bool {
    index = links.newIndex();
    var l: links.Link = .{ .index = index, .mac = MAC, .ctx = &ctx_byte, .send = send, .set_up = setUp, .name_len = 5 };
    @memcpy(l.name[0..5], "test0");
    up.store(false, .release);
    return links.add(l);
}

/// `test0` goes; whether a program had brought it up.
pub fn unplug() bool {
    links.remove(index);
    return up.load(.acquire);
}
