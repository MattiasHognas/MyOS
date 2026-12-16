//! NVMe as a process: `/usr/lib/myos/drivers/nvme <node>`, which the
//! kernel starts for each controller handed to a process, with its node
//! in `/dev/bus/pci` (`kernel/driver_programs.zig`), the kernel's disk
//! for it made first (`kernel/pcblock.zig`), and starts again when it
//! ends.
//!
//! The driver (`nvme_driver.zig`) is written against the driver
//! interface, here with system calls behind it (`driver_proc.zig`): it
//! claims the controller, resets it and brings it up, attaches to the
//! kernel's disk (the block layer on the other side of the rings), and
//! then serves requests on the process's one thread for as long as the
//! process lives (`driver_proc.serve`).
//!
//! The same source is built twice: as it ships (`driver-nvme`), and for
//! the tests (`/test/nvmedrv`, `nvme_options.faults`), with the test
//! kernel's faults (`nvme_driver.zig`, "The test kernel's faults"),
//! which the test kernel starts instead.

const std = @import("std");
const proc = @import("driver_proc.zig");
const driver = proc.driver;
const nvme = @import("nvme_driver.zig");

/// What this program declares about itself: the magic, the interface
/// version it was written for, and the controllers it matches.
export var myos_driver linksection(".myos_driver") = driver.descriptor(nvme.MATCH);

pub const panic = std.debug.FullPanic(proc.onPanic);

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ mov %%rsp, %%rdi
        \\ and $-16, %%rsp
        \\ call nvmeMain
        \\ ud2
    );
}

export fn nvmeMain(sp: [*]const usize) callconv(.c) noreturn {
    // The descriptor kept in the file: the linker would drop a section
    // nothing refers to.
    std.mem.doNotOptimizeAway(&myos_driver);
    proc.block_look = &nvme.lookWanted;
    proc.serve(sp, "nvme", nvme.probe, nvme.isUp, &nvme.unusable);
}
