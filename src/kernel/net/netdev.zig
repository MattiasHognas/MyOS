//! Network devices, whatever the hardware: what the protocols above
//! (`stack.zig`) send through and are given frames by. A device has an Ethernet
//! address, a link state and a way to send a frame; frames it receives go
//! to the one receiver set (the protocol stack, or a test).

const std = @import("std");

pub const SendError = error{ NotReady, TooLong, Busy };

/// A network device: its name, Ethernet address, link and how it sends.
pub const Device = struct {
    name: []const u8,
    mac: [6]u8,
    send: *const fn (frame: []const u8) SendError!void,
    link_up: *const fn () bool,
    /// Take what has been received without waiting for the interrupt.
    poll: *const fn () void,
};

var devices: [4]?Device = @splat(null);

/// What frames received go to: called in the device's interrupt, the frame
/// valid only during the call.
pub var receiver: ?*const fn (dev: *const Device, frame: []const u8) void = null;

/// Add `d` to the devices.
pub fn register(d: Device) void {
    for (&devices) |*slot| {
        if (slot.* == null) {
            slot.* = d;
            return;
        }
    }
}

/// The first device there is.
pub fn first() ?*const Device {
    for (&devices) |*slot| if (slot.*) |*d| return d;
    return null;
}

/// From a driver: `frame` came in on `dev`.
pub fn deliver(dev: *const Device, frame: []const u8) void {
    if (receiver) |r| r(dev, frame);
}

/// Who is told when a device's link goes down or comes up (the stack): on
/// the device's thread, with no lock held.
pub var link_listener: ?*const fn (dev: *const Device, up: bool) void = null;

/// From a driver: `dev`'s link went down (`up` false) or came up.
pub fn linkChanged(dev: *const Device, up: bool) void {
    if (link_listener) |f| f(dev, up);
}
