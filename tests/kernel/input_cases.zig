//! Krnel test cases of the input devices (`src/kernel/input/evdev.zig`):
//! the PS/2 keyboard and mouse found and reported as event devices, and
//! `/test/evdev` run on them; on the `input` scenario's machine the
//! events the host injects (PS/2 and virtio-input) read by it; and on the
//! `usb` scenario's, the USB keyboard's and mouse's events seen as the
//! others are, and the USB controller's driver killed and started
//! again. Each returns 0, or the number of the first failing check.

const std = @import("std");
const helpers = @import("helpers.zig");
const kernel_root = @import("root");
const evdev = kernel_root.kernel.input.evdev;
const core = evdev.core;
const drivers = kernel_root.drivers;

const KEYBOARD = "AT Translated Set 2 keyboard";

/// The PS/2 keyboard and mouse, as the kernel that is not the test kernel
/// finds them when it starts its first program.
pub fn ps2() void {
    drivers.ps2_mouse.init();
    drivers.ps2_keyboard.init();
}

/// `/test/evdev` on the PS/2 keyboard (events written into it) and the
/// mouse: what a program sees of an event device, its node and its
/// directory in `/sys`.
pub fn program() u32 {
    ps2();
    const kbd = evdev.byName(KEYBOARD) orelse return 1;
    // A second time finds nothing new.
    const n = evdev.deviceCount();
    ps2();
    if (evdev.deviceCount() != n) return 2;
    if (kbd.id.bustype != core.BUS.I8042 or !kbd.dev.caps.key.has(30)) return 3;
    const code = helpers.runProgram("/test/evdev") orelse return 4;
    return if (code == 0) 0 else @intCast(100 + code);
}

/// The `input` scenario: the host injects keys and pointer events into
/// the PS/2 keyboard and mouse and the virtio keyboard and tablet once
/// `/test/evdev injected` has them open and says so; it reads them. The
/// virtio keyboard's driver is killed and started again first
/// (`driverRestart`), so the keys it reads came through the second.
/// Skipped on a machine without the virtio devices.
pub fn injected() u32 {
    // The virtio devices' drivers are processes: their event devices come
    // when they attach.
    _ = kernel_root.kernel.driver_programs.waitInputs(10_000);
    if (evdev.byName("QEMU Virtio Keyboard") == null or evdev.byName("QEMU Virtio Tablet") == null) {
        kernel_root.print("  skipped: no virtio keyboard and tablet\n", .{});
        return 0;
    }
    if (driverRestart()) |check| return check;
    ps2();
    const tablet = evdev.byName("QEMU Virtio Tablet").?;
    // A tablet: absolute axes with their ranges, a button, directly on
    // the screen it is bound to.
    if (!tablet.dev.caps.ev.has(core.EV.ABS) or tablet.dev.caps.absinfo[core.ABS_X].maximum <= 0) return 1;
    if (!tablet.dev.caps.key.has(core.BTN_LEFT)) return 2;
    if (evdev.byName("QEMU Virtio Keyboard").?.id.bustype != core.BUS.VIRTUAL) return 3;
    const code = helpers.runProgramArgs("/test/evdev", &.{ "evdev", "injected" }, &.{}) orelse return 4;
    return if (code == 0) 0 else @intCast(100 + code);
}

/// The virtio keyboard's driver, a process, killed with a key down: the
/// key let go of for the programs, the driver started again and attached
/// to the same event device, which a program had open all along (the
/// keys the host types after it are read by `/test/evdev`). Null when
/// all is as it should be; else the number of the failing check.
fn driverRestart() ?u32 {
    const programs = kernel_root.kernel.driver_programs;
    const r, const input = for (programs.all()) |*one| {
        const g = one.inputs orelse continue;
        if (kernel_root.kernel.pcinput.byName(g, "QEMU Virtio Keyboard")) |i| break .{ one, i };
    } else return 10;
    const d = input.dev;
    const client = evdev.open(d.index) catch return 11;
    defer evdev.close(client);
    // A key down, as from the device.
    evdev.report(d, core.EV.KEY, KEY_B, 1);
    evdev.sync(d);
    if (!d.dev.key.has(KEY_B)) return 12;
    const pid = r.pid.load(.acquire);
    const starts = r.starts.load(.acquire);
    const attaches = input.stats.attaches;
    if (pid == 0) return 13;
    if (kernel_root.kernel.process.signalPid(pid, 9) != .sent) return 14;
    const clock = kernel_root.kernel.clock;
    const until = clock.nanos() + 10 * std.time.ns_per_s;
    while (r.starts.load(.acquire) == starts or !kernel_root.kernel.pcinput.attached(input) or input.stats.attaches == attaches) {
        if (clock.nanos() > until) return 15;
        kernel_root.kernel.timer.sleepTicks(1);
    }
    // The same event device, the key let go of when the driver ended, and
    // the release read by the program that had the device open.
    if (input.dev != d or d.dev.key.has(KEY_B)) return 16;
    if (input.stats.gone == 0) return 17;
    if (!saw(client, core.EV.KEY, KEY_B, 0)) return 18;
    kernel_root.print("  virtio keyboard's driver killed and started again (start {d})\n", .{r.starts.load(.acquire)});
    return null;
}

const KEY_B = 48;

/// The USB keyboard and mouse as event devices, open before the host
/// injects (`watchUsb`) and read after (`usbSeen`).
pub const UsbWatch = struct {
    keyboard: ?*evdev.Client = null,
    mouse: ?*evdev.Client = null,
};

/// Open the USB keyboard's and mouse's event devices.
pub fn watchUsb() UsbWatch {
    var w: UsbWatch = .{};
    for (0..evdev.deviceCount()) |i| {
        const d = evdev.byIndex(@intCast(i)).?;
        if (d.id.bustype != core.BUS.USB) continue;
        if (w.keyboard == null and d.dev.caps.key.has(30)) w.keyboard = evdev.open(@intCast(i)) catch null;
        if (w.mouse == null and d.dev.caps.rel.has(core.REL_X)) w.mouse = evdev.open(@intCast(i)) catch null;
    }
    return w;
}

/// Whether an event of `typ`, `code` and `value` is in what `c` has.
fn saw(c: *evdev.Client, typ: u16, code: u16, value: i32) bool {
    const d = c.device;
    const held = d.lock.acquire();
    defer d.lock.release(held);
    var i = c.core.tail;
    while (i != c.core.packet_head) : (i = (i + 1) & @as(u32, @intCast(c.core.buffer.len - 1))) {
        const ev = c.core.buffer[i];
        if (ev.type == typ and ev.code == code and ev.value == value) return true;
    }
    return false;
}

/// The keys and the move the host injected, read from the event devices
/// `watchUsb` opened, as from the PS/2 devices: the key's usage before
/// it, the motion.
pub fn usbSeen(w: *const UsbWatch) u32 {
    const kbd = w.keyboard orelse return 1;
    defer evdev.close(kbd);
    const mouse = w.mouse orelse return 2;
    defer evdev.close(mouse);
    if (!saw(kbd, core.EV.MSC, core.MSC_SCAN, 0x70004)) return 3;
    if (!saw(kbd, core.EV.KEY, 30, 1) or !saw(kbd, core.EV.KEY, 30, 0)) return 4;
    if (!saw(kbd, core.EV.KEY, 48, 1) or !saw(kbd, core.EV.KEY, 46, 1)) return 5;
    // (The click goes to whichever of the mouse and the tablet QEMU
    // made its first pointer, and the tablet is no input device yet: only
    // the motion, which the mouse alone takes, is certain to come here.)
    if (!saw(mouse, core.EV.REL, core.REL_X, 5) or !saw(mouse, core.EV.REL, core.REL_Y, 3)) return 6;
    return 0;
}

/// Whether the mouse `watchUsb` opened has had the host's move.
pub fn usbMouseMoved(w: *const UsbWatch) bool {
    const mouse = w.mouse orelse return false;
    return saw(mouse, core.EV.REL, core.REL_X, 5);
}

/// The USB controller's driver, a process, killed with a key of the USB
/// keyboard down: the key let go of for the programs, the driver started
/// again, and the keyboard and the mouse attached again to the same event
/// devices, no new one made; a program had the keyboard open all along.
/// 0 when all is as it should be; else the number of the failing check.
pub fn usbRestart(r: *kernel_root.kernel.driver_programs.Running) u32 {
    const pcinput = kernel_root.kernel.pcinput;
    const g = r.inputs orelse return 1;
    const kbd = pcinput.byName(g, "QEMU QEMU USB Keyboard") orelse return 2;
    const mouse = pcinput.byName(g, "QEMU QEMU USB Mouse") orelse return 3;
    const devices = g.all().len;
    const event_devices = evdev.deviceCount();
    const d = kbd.dev;
    const client = evdev.open(d.index) catch return 4;
    defer evdev.close(client);
    evdev.report(d, core.EV.KEY, KEY_B, 1);
    evdev.sync(d);
    if (!d.dev.key.has(KEY_B)) return 5;
    const pid = r.pid.load(.acquire);
    const starts = r.starts.load(.acquire);
    const attaches = kbd.stats.attaches;
    if (pid == 0) return 6;
    if (kernel_root.kernel.process.signalPid(pid, 9) != .sent) return 7;
    const clock = kernel_root.kernel.clock;
    const until = clock.nanos() + 10 * std.time.ns_per_s;
    while (r.starts.load(.acquire) == starts or !pcinput.ready(g) or kbd.stats.attaches == attaches) {
        if (clock.nanos() > until) return 8;
        kernel_root.kernel.timer.sleepTicks(1);
    }
    // The same event devices, none new; the key let go of when the driver
    // ended, and the release read by the program that had it open.
    if (kbd.dev != d or !pcinput.attached(kbd) or !pcinput.attached(mouse)) return 9;
    if (g.all().len != devices or evdev.deviceCount() != event_devices) return 10;
    if (d.dev.key.has(KEY_B) or kbd.stats.gone == 0) return 11;
    if (!saw(client, core.EV.KEY, KEY_B, 0)) return 12;
    kernel_root.print("  xHCI's driver killed and started again (start {d})\n", .{r.starts.load(.acquire)});
    return 0;
}
