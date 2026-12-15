//! virtio-net as a process: `/usr/lib/myos/drivers/virtio_net <node>`,
//! which the kernel starts for each card it matches, with the card's node
//! in `/dev/bus/pci` (`kernel/driver_programs.zig`), and starts again
//! when it ends, as the e1000e's (`e1000e_main.zig`).
//!
//! The driver (`virtio_net.zig`) is written against the driver interface,
//! here with system calls behind it (`driver_proc.zig`). A device whose
//! DMA would not go through the IOMMU is refused, and the program ends
//! so that it is not started again.

const std = @import("std");
const proc = @import("driver_proc.zig");
const driver = proc.driver;
const virtio_net = @import("virtio_net.zig");

/// What this program declares about itself (`e1000e_main.zig`).
export var myos_driver linksection(".myos_driver") = driver.descriptor(virtio_net.MATCH);

pub const panic = std.debug.FullPanic(proc.onPanic);

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ mov %%rsp, %%rdi
        \\ and $-16, %%rsp
        \\ call virtioNetMain
        \\ ud2
    );
}

export fn virtioNetMain(sp: [*]const usize) callconv(.c) noreturn {
    std.mem.doNotOptimizeAway(&myos_driver);
    proc.serve(sp, "virtio_net", virtio_net.probe, virtio_net.isUp, &virtio_net.unusable);
}
