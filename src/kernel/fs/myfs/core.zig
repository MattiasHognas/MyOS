//! myfs, MyOS's own filesystem (`docs/persistence.md`): copy-on-write
//! throughout, one B+tree of inodes, directory entries and extents, every
//! block's checksum in its parent, two superblocks taking turns, and a
//! commit that is whole.
//!
//! What the kernel (later) and the host tests and tools (now) import as
//! `myfs`. Nothing outside this directory sees inside the format: what
//! the rest of the system gets is `Volume` (open, make, operations,
//! commit) and `check` (`fsck`). It depends on `std` and the block layer's
//! `Device` only (imported as `block`), so that it builds for the kernel
//! and for the host alike.

/// The on-disk layout, its encoders and its decoders.
pub const format = @import("format.zig");
/// The tree, copied on write.
pub const tree = @import("tree.zig");
/// The free-space map.
pub const space = @import("space.zig");
/// A volume and its operations.
pub const volume = @import("volume.zig");
/// Checking a volume whole.
pub const check = @import("check.zig");
/// The kernel's cache of inodes, one for every mounted volume.
pub const icache = @import("icache.zig");

pub const Volume = volume.Volume;
pub const Error = volume.Error;
pub const OpenError = volume.OpenError;
pub const FileType = format.FileType;
pub const Inode = format.Inode;
pub const Time = format.Time;
pub const ROOT_INO = format.ROOT_INO;
pub const BLOCK = format.BLOCK;
