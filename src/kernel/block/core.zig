//! The block layer's parts that have no kernel dependencies, under one
//! name: what the host tests (`tests/host/block_test.zig`,
//! `tests/host/gpt_test.zig`) and `tools/mkgpt` import as `block`. The
//! kernel's half, with the locks and the drivers, is `registry.zig` and
//! `disks.zig`.

/// The interface every block device has.
pub const device = @import("device.zig");
/// A device in memory.
pub const memory = @import("memory.zig");
/// A partition as a device.
pub const partition = @import("partition.zig");
/// The table of devices by name, without its lock.
pub const table = @import("table.zig");
/// GUID Partition Tables, read and written.
pub const gpt = @import("gpt.zig");
/// How the kernel's command line names a partition.
pub const named = @import("named.zig");

pub const Device = device.Device;
pub const Ops = device.Ops;
pub const Error = device.Error;
/// A device that records the writes and flushes done to another.
pub const recorder = @import("recorder.zig");
