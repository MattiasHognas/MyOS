//! `reboot`: restart the machine (Linux's `reboot` syscall, `RESTART`).
//! The kernel syncs and unmounts the filesystems and gives back the
//! network's lease before it ends the machine.

const u = @import("util");

pub fn main() u8 {
    // The magic numbers and the command as Linux's `reboot` takes them.
    const rc = u.sys4(.reboot, 0xfee1dead, 672274793, 0x01234567, 0);
    if (u.isErr(rc)) {
        u.print(2, "reboot: {s}\n", .{u.message(u.errnoOf(rc))});
        return 1;
    }
    return 0; // never reached: the machine ends at the call
}
