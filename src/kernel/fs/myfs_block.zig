//! What myfs (`fs/myfs/`) imports as `block` in the kernel: the kernel's
//! own block layer, reached through the root, so that myfs's `Device` is
//! the very type the kernel's devices have. (On the host the same name is
//! a module of the block layer's files, `block/core.zig`; in the kernel
//! those files are the kernel's, and a file cannot be in two modules.)

const root = @import("root");

pub const Device = root.kernel.block.device.Device;
pub const Ops = root.kernel.block.device.Ops;
pub const Error = root.kernel.block.device.Error;
