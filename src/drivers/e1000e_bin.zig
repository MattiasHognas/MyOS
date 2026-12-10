//! The e1000e as a binary of its own: the single entry point the kernel
//! loads the image at.
//!
//! The kernel reads this image from the initrd before the root is mounted,
//! maps it into a region of its own under the kernel image's W^X rules,
//! applies its `R_X86_64_RELATIVE` relocations and checks the version it
//! was written for (`driver.VERSION`). It then calls the entry point below
//! with the driver interface, the device the PCI core matched and the
//! machine -- and the e1000e (`e1000e.zig`) drives the card through the
//! interface and nothing else.
//!
//! The driver itself is unchanged: it is written against the driver
//! interface (`driver.zig`) and reaches nothing of the kernel but that, so
//! the same source is the binary and -- when linked into the kernel -- the
//! driver the PCI core calls.

const driver = @import("driver.zig");
const e1000e = @import("e1000e.zig");

/// What this binary declares about itself, in `.myos_driver`: the magic,
/// the interface version it was written for, and the card it matches.
/// The kernel reads it from the loaded image to check the version and to
/// bind the card, before it calls `driver_entry` below.
export var myos_driver linksection(".myos_driver") = driver.descriptor(e1000e.MATCH);

/// The single entry point: bring the card up and register it as the
/// kernel's own network device.
export fn driver_entry(api: *const driver.Api, d: driver.Device, boot: driver.Boot) callconv(.c) void {
    e1000e.probe(api, d, boot);
}
