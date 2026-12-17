//! virtio-gpu as a process: `/usr/lib/myos/drivers/virtio_gpu <node>`,
//! which the kernel starts for a virtio-gpu handed to a process, with
//! its node in `/dev/bus/pci` (`kernel/driver_programs.zig`), and starts
//! again when it ends; DRM's card is the kernel's and stays
//! (`kernel/pcgpu.zig`).
//!
//! The driver (`virtio_gpu.zig`) is written against the driver
//! interface, here with system calls behind it (`driver_proc.zig`). A
//! device whose DMA would not go through the IOMMU is refused, and the
//! program ends so that it is not started again.

const std = @import("std");
const proc = @import("driver_proc.zig");
const driver = proc.driver;
const virtio_gpu = @import("virtio_gpu.zig");

/// What this program declares about itself (`e1000e_main.zig`).
export var myos_driver linksection(".myos_driver") = driver.descriptor(virtio_gpu.MATCH);

pub const panic = std.debug.FullPanic(proc.onPanic);

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ mov %%rsp, %%rdi
        \\ and $-16, %%rsp
        \\ call virtioGpuMain
        \\ ud2
    );
}

export fn virtioGpuMain(sp: [*]const usize) callconv(.c) noreturn {
    std.mem.doNotOptimizeAway(&myos_driver);
    // QEMU's device can leave commands unread: told again (`renotify`).
    proc.device_busy = virtio_gpu.deviceBusy;
    proc.serve(sp, "virtio_gpu", virtio_gpu.probe, virtio_gpu.isUp, &virtio_gpu.unusable);
}
