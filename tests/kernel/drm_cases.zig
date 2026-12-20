//! Kernel test cases of the display through DRM (`src/kernel/drm`):
//! `/test/drm` and `/test/drm_atomic` drive it from ring 3, and ask the
//! kernel what reached
//! the screen through a call of its own (`screenHook`).

const std = @import("std");
const kernel_root = @import("root");
const drm = kernel_root.kernel.drm;
const console = kernel_root.kernel.console;
const cpu = kernel_root.arch.x86_64.cpu;
const arch_syscall = kernel_root.arch.x86_64.syscall;
const abi = kernel_root.abi;
const helpers = @import("helpers.zig");
const pcgpu = kernel_root.kernel.pcgpu;

const SYS_SCREEN = abi.Sys.PRIVATE_BASE + 0x120;
var before: ?arch_syscall.Handler = null;

/// How many times the screen was asked: the program checked it, not
/// only ran.
var asked: u64 = 0;

/// The call the programs ask the screen by. The first argument says
/// what: 0 the pixel at (second, third); 1 whether DRM has the screen;
/// 2 how many DRM files, buffers, framebuffers and blobs there are (16 bits
/// each, from the lowest); 3 a panic's text drawn over the picture, 1 if
/// it is there and the rest of the picture too (and the picture shown
/// again after); 4 the screen's size, width in the low half; 5 an
/// FNV-1a hash of the screen's row (second); 6 a hash of the whole screen
/// (every fourth row of it); 7 a panic, here and now, with the end held
/// for the host to take a picture of the screen (`power.hold_before_exit`:
/// the scenario `modetest` asks for it from Debian's `perl`, while
/// `modetest` shows its pattern).
fn screenHook(f: *arch_syscall.Frame) void {
    if (f.rax != SYS_SCREEN) return before.?(f);
    _ = @atomicRmw(u64, &asked, .Add, 1, .monotonic);
    f.rax = switch (f.rdi) {
        0 => drm.pixelAt(@truncate(f.rsi), @truncate(f.rdx)),
        1 => @intFromBool(drm.isShowing()),
        2 => blk: {
            const c = drm.counts();
            break :blk c.files | c.gems << 16 | c.fbs << 32 | c.blobs << 48;
        },
        3 => @intFromBool(panicOver()),
        4 => blk: {
            const s = drm.screenSize();
            break :blk s.width | @as(u64, s.height) << 32;
        },
        5 => rowHash(@truncate(f.rsi)),
        6 => screenHash(),
        // virtio-gpu's outputs: 8 the pixel of output (second) at
        // (third's low half, its high half) of the picture it was last
        // given; 9 that picture's size, width in the low half (0: it
        // shows none); 10 how many hotplug events the card has sent.
        8 => drm.outputPixel(@truncate(f.rsi), @truncate(f.rdx), @truncate(f.rdx >> 32)),
        9 => drm.outputSize(@truncate(f.rsi)),
        10 => @atomicLoad(u64, &drm.hotplugs, .acquire),
        // 11 how many buffers' memories that were `dma-buf`s are left.
        11 => kernel_root.kernel.memfd.dmabufsLive(),
        // 12 the display's driver killed, and 1 once the next has
        // attached and made the display again (0 if none did in 5 s).
        12 => @intFromBool(restartDisplay()),
        7 => {
            kernel_root.firmware.power.hold_before_exit = true;
            kernel_root.kernel.debug.panic.panicFmt("forced while DRM shows a picture: {d} DRM files open", .{drm.counts().files});
        },
        else => abi.err(.INVAL),
    };
}

fn rowHash(y: u32) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (0..drm.screenSize().width) |x| {
        const p = drm.pixelAt(@intCast(x), y);
        for (0..4) |i| {
            h ^= @as(u8, @truncate(p >> @intCast(i * 8)));
            h *%= 0x100000001b3;
        }
    }
    return h;
}

/// One number for what is on the screen, from every fourth row: a
/// commit that was refused, or only tested, left it as it was.
fn screenHash() u64 {
    var h: u64 = 0xcbf29ce484222325;
    var y: u32 = 0;
    while (y < drm.screenSize().height) : (y += 4) {
        h ^= rowHash(y);
        h *%= 0x100000001b3;
    }
    return h;
}

/// The display's driver killed (`driver_programs.killDisplayDriver`),
/// and whether the next attached and made the display again in 5 s.
fn restartDisplay() bool {
    const g = pcgpu.get() orelse return false;
    const before_attaches = pcgpu.attaches(g);
    if (kernel_root.kernel.driver_programs.killDisplayDriver() == 0) return false;
    var tries: usize = 0;
    while (tries < 500) : (tries += 1) {
        if (pcgpu.attaches(g) != before_attaches and pcgpu.isServing(g)) return true;
        kernel_root.kernel.timer.sleepMs(10);
    }
    return false;
}

const PANIC_TEXT = "KERNEL PANIC";

/// What a panic does to the screen while DRM shows a picture
/// (`seizeConsole`): the console takes it, and what it prints is drawn
/// over the picture, on the bottom line; the rest stays as it was. Then
/// the picture is shown again, as if nothing had happened.
fn panicOver() bool {
    if (!drm.isShowing() or !console.ready) return false;
    const s = drm.screenSize();
    const corner = drm.pixelAt(s.width - 1, 0);
    var ok = true;
    {
        const held = kernel_root.lockConsole();
        defer kernel_root.unlockConsole(held);
        console.takeForPanic();
        // To the bottom line, its first cell.
        for ("\r\x1b[999;1H") |c| console.putc(c);
        for (PANIC_TEXT) |c| console.putc(c);
        console.flush();
        const row = console.size().rows - 1;
        for (PANIC_TEXT, 0..) |c, x| ok = ok and console.shows(c, x, row);
        for ("\r") |c| console.putc(c);
    }
    ok = ok and drm.pixelAt(s.width - 1, 0) == corner;
    drm.redraw();
    return ok and !console.isOnScreen() and drm.pixelAt(s.width - 1, 0) == corner;
}

/// Have `/test/drm`'s call answered, or not.
pub fn setScreenCall(on: bool) void {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    if (on and before == null) {
        @atomicStore(u64, &asked, 0, .monotonic);
        before = arch_syscall.setHandler(screenHook);
    } else if (!on) {
        if (before) |h| _ = arch_syscall.setHandler(h);
        before = null;
    }
}

/// After a program that opened the device without drawing: no file of
/// it left, and the console on the screen. 0, or the number of the
/// first check that failed.
pub fn nothingOpen() u32 {
    if (drm.counts().files != 0) return 1;
    if (drm.isShowing()) return 4;
    if (!console.isOnScreen()) return 5;
    return 0;
}

/// After the program: nothing of DRM left, the console on the screen
/// again, and the screen asked about all along. 0, or the number of the
/// first check that failed.
pub fn leftBehind() u32 {
    const c = drm.counts();
    if (c.files != 0) return 1;
    if (c.gems != 0) return 2;
    if (c.fbs != 0) return 3;
    if (c.blobs != 0) return 7;
    if (drm.isShowing()) return 4;
    if (!console.isOnScreen()) return 5;
    if (@atomicLoad(u64, &asked, .monotonic) < 100) return 6;
    return 0;
}

/// The display through virtio-gpu (`/test/drm_virtio`), on a machine
/// with one of two outputs (the `virtio_gpu` scenario, whose host
/// resizes the outputs when the program asks: `tools/vnc-resize`).
/// Skipped on a machine without one. 0, or the number of the first
/// check that failed (100 and on: the program's).
pub fn virtioGpu() u32 {
    const g = pcgpu.get() orelse {
        kernel_root.print("  skipped: no virtio-gpu\n", .{});
        return 0;
    };
    // Its driver, a process, has made it DRM's card with its outputs.
    if (!kernel_root.kernel.driver_programs.waitDisplay(5000)) return 8;
    setScreenCall(true);
    defer setScreenCall(false);
    const code = helpers.runProgram("/test/drm_virtio") orelse return 1;
    if (code != 0) return @intCast(100 + code);
    const c = drm.counts();
    if (c.files != 0 or c.gems != 0 or c.fbs != 0 or c.blobs != 0) return 2;
    // Nothing shown once the program has gone: its framebuffers went
    // with it, and the outputs are off.
    for (0..2) |h| {
        if (drm.outputSize(@intCast(h)) != 0) return 3;
    }
    if (g.stats.errors != 0) return 4;
    // Each of its dumb buffers was a resource of the device's, and none
    // is left.
    if (g.stats.resources != 0) return 5;
    if (g.stats.resources_made < 6) return 6;
    // Its driver was killed while it showed pictures, and the next made
    // them again.
    if (g.stats.attaches < 2 or g.stats.remade == 0) return 7;
    return 0;
}

/// virtio-gpu's 3D side (`/test/drm_virgl`), on a machine whose
/// virtio-gpu has one (the `virgl` scenario): the program's checks, the
/// device having refused no command, and no resource, buffer or file
/// left once it has gone.
pub fn virgl() u32 {
    const gpu = pcgpu.get() orelse null;
    if (gpu != null and !kernel_root.kernel.driver_programs.waitDisplay(5000)) return 10;
    if (gpu == null or !gpu.?.has_3d) {
        kernel_root.print("  skipped: no virtio-gpu with a 3D side\n", .{});
        return 0;
    }
    const s = &gpu.?.stats;
    setScreenCall(true);
    defer setScreenCall(false);
    // Its context that hangs: held back by the driver, reset after 2 s.
    pcgpu.hang_test.on = true;
    pcgpu.hang_test.ns = 2 * std.time.ns_per_s;
    defer {
        pcgpu.hang_test.on = false;
        pcgpu.hang_test.ns = pcgpu.gpu_watch.TIMEOUT_NS;
    }
    const code = helpers.runProgram("/test/drm_virgl") orelse return 1;
    if (code != 0) return @intCast(100 + code);
    const c = drm.counts();
    if (c.files != 0 or c.gems != 0 or c.fbs != 0) return 2;
    // A mapped blob is unmapped by the driver's thread once nothing holds
    // it: a moment after the program has gone.
    var tries: usize = 0;
    while (@atomicLoad(u64, &s.mapped, .acquire) != 0 and tries < 200) : (tries += 1) kernel_root.kernel.timer.sleepMs(10);
    if (s.mapped != 0) return 8;
    if (gpu.?.host_visible and s.unmapped == 0) return 9;
    if (s.errors != 0) return 3;
    if (s.resources != 0) return 4;
    if (s.contexts != 0) return 5;
    // Every stream went with a fence, and every fence is gone with the
    // files and buffers that held it.
    if (s.submitted == 0) return 6;
    // Its driver was killed and the next served it.
    if (s.attaches < 2) return 11;
    if (kernel_root.kernel.sync_file.live.load(.acquire) != 0) return 7;
    // And every sync object is gone with the files that held it, and no
    // eventfd is still told of one.
    if (drm.syncobj.live.load(.acquire) != 0 or drm.syncobj.eventfdsWaiting() != 0) return 15;
    // One context was reset for hanging the GPU, the driver ended its
    // streams as it destroyed it, and nothing else was reset.
    if (s.resets != 1 or s.reset_kills != 0) return 12;
    if (gpu.?.abandoned != 0 or gpu.?.abandoned_pages != 0 or gpu.?.watched != 0) return 13;
    // What was charged to each process is let go of with its buffers.
    if (drm.accountsLive() != 0) return 14;
    return 0;
}
