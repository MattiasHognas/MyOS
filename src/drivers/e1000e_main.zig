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
//! long as the process lives.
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

pub const panic = std.debug.FullPanic(onPanic);

fn onPanic(msg: []const u8, _: ?usize) noreturn {
    var buf: [160]u8 = undefined;
    const line = std.mem.printSentinel(&buf, "panic: {s}", .{msg}, 0) catch "panic";
    proc.api.log(.err, line.ptr);
    proc.exit(2);
}

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ mov %%rsp, %%rdi
        \\ and $-16, %%rsp
        \\ call e1000eMain
        \\ ud2
    );
}

export fn e1000eMain(sp: [*]const usize) callconv(.c) noreturn {
    // The descriptor kept in the file: the linker would drop a section
    // nothing refers to.
    std.mem.doNotOptimizeAway(&myos_driver);
    proc.name = "e1000e";
    const argc = sp[0];
    const argv: [*]const [*:0]const u8 = @ptrCast(sp + 1);
    if (argc < 2) {
        proc.api.log(.err, "usage: e1000e /dev/bus/pci/<address>");
        proc.exit(1);
    }
    // The last driver's claim may not be given back yet.
    const d = proc.openWaiting(argv[1], 300) orelse {
        proc.api.log(.err, "cannot claim the card");
        proc.exit(1);
    };
    e1000e.probe(&proc.api, d, .{ .cpus = 1 });
    if (!e1000e.isUp()) proc.exit(1);
    proc.run();
}
