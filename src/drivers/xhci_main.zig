//! xHCI as a process: `/usr/lib/myos/drivers/xhci <node>`, which the
//! kernel starts for each USB controller of the xHCI class, with the
//! device's node in `/dev/bus/pci` (`kernel/driver_programs.zig`), and
//! starts again when it ends, as the virtio keyboard's
//! (`virtio_input_main.zig`).
//!
//! The driver (`xhci.zig`, with the boot-protocol keyboards and mice of
//! `hid.zig`) is written against the driver interface, here with system
//! calls behind it (`driver_proc.zig`). Each keyboard and mouse it finds
//! is an input device of the kernel's, kept across the driver's starts.

const std = @import("std");
const proc = @import("driver_proc.zig");
const driver = proc.driver;
const xhci = @import("xhci.zig");
const hid = @import("hid.zig");

/// What this program declares about itself (`e1000e_main.zig`).
export var myos_driver linksection(".myos_driver") = driver.descriptor(xhci.MATCH);

pub const panic = std.debug.FullPanic(proc.onPanic);

/// The controller came up, its devices bound and its thread started.
var up = false;
/// The controller cannot be driven as it is: no start again changes it.
var unusable = false;

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ mov %%rsp, %%rdi
        \\ and $-16, %%rsp
        \\ call xhciMain
        \\ ud2
    );
}

/// The controller brought up, the devices on its ports bound, and its
/// interrupts on with the thread that takes its events.
fn probe(api: *const driver.Api, d: driver.Device, _: driver.Boot) void {
    if (!xhci.probe(api, d)) return;
    hid.bindAll();
    if (!xhci.start()) {
        unusable = true;
        return;
    }
    up = true;
}

fn isUp() bool {
    return up;
}

export fn xhciMain(sp: [*]const usize) callconv(.c) noreturn {
    std.mem.doNotOptimizeAway(&myos_driver);
    proc.serve(sp, "xhci", probe, isUp, &unusable);
}
