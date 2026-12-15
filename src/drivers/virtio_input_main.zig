//! virtio-input as a process: `/usr/lib/myos/drivers/virtio_input
//! <node>`, which the kernel starts for each virtio keyboard, mouse or
//! tablet, with the device's node in `/dev/bus/pci`
//! (`kernel/driver_programs.zig`), and starts again when it ends, as the
//! network cards' (`virtio_net_main.zig`).
//!
//! The driver (`virtio_input.zig`) is written against the driver
//! interface, here with system calls behind it (`driver_proc.zig`). A
//! device whose DMA would not go through the IOMMU is refused, and the
//! program ends so that it is not started again.

const std = @import("std");
const proc = @import("driver_proc.zig");
const driver = proc.driver;
const virtio_input = @import("virtio_input.zig");

/// What this program declares about itself (`e1000e_main.zig`).
export var myos_driver linksection(".myos_driver") = driver.descriptor(virtio_input.MATCH);

pub const panic = std.debug.FullPanic(proc.onPanic);

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ mov %%rsp, %%rdi
        \\ and $-16, %%rsp
        \\ call virtioInputMain
        \\ ud2
    );
}

export fn virtioInputMain(sp: [*]const usize) callconv(.c) noreturn {
    std.mem.doNotOptimizeAway(&myos_driver);
    proc.serve(sp, "virtio_input", virtio_input.probe, virtio_input.isUp, &virtio_input.unusable);
}
