//! Kernel test cases of the framebuffer: how it is mapped, and how long
//! the console takes to fill and to scroll it.

const std = @import("std");
const kernel_root = @import("root");
const console = kernel_root.kernel.console;
const clock = kernel_root.kernel.clock;
const serial = kernel_root.drivers.serial;

/// Rounds of each measurement.
const ROUNDS = 32;

/// Time `ROUNDS` of each, each under the console lock: a line as wide as
/// the screen printed at its bottom, which scrolls it; a scroll alone;
/// and a fill of the whole screen. The lines differ from each other in
/// every cell (each is the one before moved on by a character), the most
/// a scroll can have to draw. Prints the median and the fastest of each
/// in microseconds, and leaves the screen cleared. A measurement for the
/// record (`docs/development.md`): it checks nothing of the time taken.
pub fn drawTimes() bool {
    if (!console.ready) return true;
    var lines: [ROUNDS]u64 = undefined;
    var scrolls: [ROUNDS]u64 = undefined;
    var fills: [ROUNDS]u64 = undefined;
    // A screen full of lines first, so that every scroll moves text.
    _ = timed(startLine, 0);
    for (0..console.size().rows) |n| _ = timed(printLine, n);
    for (&lines, &scrolls, 0..) |*l, *s, n| {
        l.* = timed(printLine, console.size().rows + n);
        s.* = timed(scroll, 0);
    }
    for (&fills) |*f| f.* = timed(fill, 0);
    std.sort.insertion(u64, &lines, {}, std.sort.asc(u64));
    std.sort.insertion(u64, &scrolls, {}, std.sort.asc(u64));
    std.sort.insertion(u64, &fills, {}, std.sort.asc(u64));
    var buf: [200]u8 = undefined;
    serial.puts(std.fmt.bufPrint(&buf, "  framebuffer of {d} KiB: a line and its scroll {d} us (fastest {d}), a scroll {d} us (fastest {d}), a fill {d} us (fastest {d})\n", .{
        console.pixels().len / 1024,
        lines[ROUNDS / 2] / 1000,
        lines[0] / 1000,
        scrolls[ROUNDS / 2] / 1000,
        scrolls[0] / 1000,
        fills[ROUNDS / 2] / 1000,
        fills[0] / 1000,
    }) catch "");
    return true;
}

/// How long `draw(n)` took, under the console lock, until what it drew
/// was sent on (`console.flush`).
fn timed(draw: *const fn (usize) void, n: usize) u64 {
    const held = kernel_root.lockConsole();
    defer kernel_root.unlockConsole(held);
    const began = clock.nanos();
    draw(n);
    console.flush();
    return clock.nanos() - began;
}

fn startLine(_: usize) void {
    console.putc('\r');
}

/// Print line `n` of the measurement: as many printable characters as
/// the screen is wide, each the one above it moved on by one.
fn printLine(n: usize) void {
    for (0..console.size().cols) |x| console.putc(@intCast(33 + (n + x) % 94));
}

fn scroll(_: usize) void {
    console.scroll();
}

fn fill(_: usize) void {
    console.fill();
}

const vmm = kernel_root.arch.x86_64.vmm;
const pat = kernel_root.arch.x86_64.pat;
const percpu = kernel_root.arch.x86_64.percpu;
const cpu = kernel_root.arch.x86_64.cpu;
const pmm = kernel_root.kernel.pmm;
const thread = kernel_root.kernel.thread;

/// The framebuffer is mapped write-combining, and every CPU can do it:
/// each page of it in the kernel's direct map (the only mapping it has)
/// has an entry that chooses the PAT's write-combining entry, with the
/// PAT bit read where the page's size puts it; ordinary memory beside it
/// does not; the PAT MSR holds the kernel's table, write-combining in that
/// entry, on every CPU, read on the CPU itself and as it was read when the
/// CPU came up. Without a PAT, the framebuffer is write-back and nothing
/// was written. Returns 0, or the number of the first failing check.
pub fn writeCombining() u32 {
    const fb = vmm.framebuffer;
    if (fb.start == fb.end) return if (console.ready) 1 else 0;
    if (!pat.on) {
        if (pat.cpuHas()) return 2; // the kernel has no reason to do without
        return checkPages(fb, 0);
    }
    if (pat.core.entryOf(pat.core.MSR_VALUE, pat.core.WC_INDEX) != .wc) return 3;
    const pages = checkPages(fb, pat.core.WC_INDEX);
    if (pages != 0) return pages;
    // The console draws through that mapping.
    const shown = @intFromPtr(console.pixels().ptr);
    if (vmm.translate(vmm.kernel_root, shown) != fb.start + shown % 4096) return 4;
    // Ordinary memory in the direct map stays write-back.
    const page = pmm.alloc() orelse return 5;
    defer pmm.free(page);
    const e = vmm.leafEntry(vmm.kernel_root, @intFromPtr(pmm.physToVirt(page))) orelse return 6;
    if (pat.typeOf(e, e & vmm.HUGE != 0) != .wb) return 7;

    const mine = thread.affinityOf(thread.current());
    defer {
        thread.setAffinity(thread.current(), mine);
        thread.moveIfNotAllowed();
    }
    for (0..percpu.count()) |i| {
        const c = percpu.get(i);
        if (c.setup.pat != pat.core.MSR_VALUE) return 10 + @as(u32, @intCast(i));
        thread.setAffinity(thread.current(), @as(u64, 1) << @intCast(i));
        thread.moveIfNotAllowed();
        const flags = cpu.saveAndDisableInterrupts();
        defer cpu.restoreInterrupts(flags);
        if (percpu.current().id != i) return 30 + @as(u32, @intCast(i));
        const now = cpu.rdmsr(pat.MSR_PAT);
        if (now != pat.core.MSR_VALUE or pat.core.entryOf(now, pat.core.WC_INDEX) != .wc) return 50 + @as(u32, @intCast(i));
    }
    return 0;
}

/// Every page of `fb` in the direct map chooses PAT entry `index`.
fn checkPages(fb: vmm.PhysRange, index: u3) u32 {
    const hhdm = @intFromPtr(pmm.physToVirt(0));
    var p = fb.start;
    while (p < fb.end) : (p += 4096) {
        const e = vmm.leafEntry(vmm.kernel_root, hhdm + p) orelse return 20;
        const huge = e & vmm.HUGE != 0;
        if (pat.core.indexOf(e, huge) != index) return 21;
        if (vmm.translate(vmm.kernel_root, hhdm + p) != p) return 22;
    }
    return 0;
}

/// A scroll draws the screen from the console's cells: after more lines
/// than the screen has rows, of different lengths, with spaces, and with
/// a line erased on the way, every cell shows on the screen, pixel for
/// pixel, what was printed there. Returns 0, or the number of the first
/// failing check.
pub fn scrollShowsText() u32 {
    if (!console.ready) return 0;
    const held = kernel_root.lockConsole();
    defer kernel_root.unlockConsole(held);
    const size = console.size();
    const lines = size.rows + 7;
    console.fill();
    for ("\x1b[H") |c| console.putc(c);
    for (0..lines) |k| {
        for (0..lineLength(k, size.cols)) |x| console.putc(charAt(k, x));
        // One line erased from its tenth character on, before its end.
        if (k == lines - 3) for ("\r\x1b[10C\x1b[K") |c| console.putc(c);
        console.putc('\n');
    }
    console.flush();
    // The cursor is on the empty line after the last, at the bottom: the
    // rows above it show the lines before.
    for (0..size.rows) |r| {
        const k = lines - (size.rows - 1) + r;
        for (0..size.cols) |x| {
            var want: u8 = 0;
            if (k < lines and x < lineLength(k, size.cols)) want = charAt(k, x);
            if (k == lines - 3 and x >= 10) want = 0;
            if (!console.shows(want, x, r)) return 1;
        }
    }
    return 0;
}

fn lineLength(k: usize, cols: usize) usize {
    return (k * 37 + 5) % cols;
}

fn charAt(k: usize, x: usize) u8 {
    if ((x + k) % 7 == 0) return ' ';
    return @intCast(33 + (k * 5 + x) % 94);
}
