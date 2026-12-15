//! The e1000e as a process: `/usr/lib/myos/drivers/e1000e <node>`, which
//! the kernel starts for each card it matches, with the card's node in
//! `/dev/bus/pci` (`kernel/driver_programs.zig`), and starts again when
//! it ends.
//!
//! The driver (`e1000e.zig`) is the same source the kernel once loaded
//! into its own ring: written against the driver interface, here with
//! system calls behind it (`driver_proc.zig`). It claims the card, brings
//! it up, attaches to the kernel's card for it (the network stack on the
//! other side), and then runs its thread on the process's own for as
//! long as the process lives (`driver_proc.serve`).
//!
//! What it is, for the kernel to find the cards it drives, is the
//! descriptor in `.myos_driver`, as for any driver program.

const std = @import("std");
const proc = @import("driver_proc.zig");
const driver = proc.driver;
const e1000e = @import("e1000e.zig");

/// What this program declares about itself: the magic, the interface
/// version it was written for, and the cards it matches. The kernel
/// reads it from the program's file before it starts it.
export var myos_driver linksection(".myos_driver") = driver.descriptor(e1000e.MATCH);

pub const panic = std.debug.FullPanic(proc.onPanic);

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ mov %%rsp, %%rdi
        \\ and $-16, %%rsp
        \\ call e1000eMain
        \\ ud2
    );
}

/// The device's problems are all ones a start again may mend.
const never: bool = false;

export fn e1000eMain(sp: [*]const usize) callconv(.c) noreturn {
    // The descriptor kept in the file: the linker would drop a section
    // nothing refers to.
    std.mem.doNotOptimizeAway(&myos_driver);
    proc.serve(sp, "e1000e", e1000e.probe, e1000e.isUp, &never);
}
