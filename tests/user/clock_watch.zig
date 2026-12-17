//! `/test/clock_watch`: the monotonic clock read through the vDSO, as
//! the C libraries read it, while the kernel's case makes the watch over
//! the TSC leave it for the HPET (the case "clocks: the TSC left for the
//! HPET ..."): every reading no earlier than the one before, across the
//! change from the TSC read in ring 3 to the system call, and each
//! between the system call's readings around it now and then. It reads
//! until the vDSO's page says the TSC is not the clock and 300 ms more,
//! 20 s at most. Exits with 0, or with the number of the first failing
//! check.

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;
const AT = abi.AT;

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn ns(t: abi.TimeSpec) u64 {
    return @as(u64, @intCast(t.sec)) * 1_000_000_000 + @as(u64, @intCast(t.nsec));
}

fn syscallNow() u64 {
    var ts: abi.TimeSpec = undefined;
    expect(lib.syscall(Sys.clock_gettime, abi.CLOCK.MONOTONIC, @intFromPtr(&ts), 0) == 0, 1);
    return ns(ts);
}

const ClockFn = *const fn (i32, *abi.TimeSpec) callconv(.c) i32;

fn vdsoNow(c: ClockFn) u64 {
    var ts: abi.TimeSpec = undefined;
    expect(c(abi.CLOCK.MONOTONIC, &ts) == 0, 4);
    expect(ts.nsec >= 0 and ts.nsec < 1_000_000_000, 5);
    return ns(ts);
}

pub fn main() noreturn {
    const base = lib.auxValue(AT.SYSINFO_EHDR) orelse lib.exit(2);
    const addr = lib.vdsoSymbol(base, "__vdso_clock_gettime") orelse lib.exit(3);
    const clock_fn: ClockFn = @ptrFromInt(addr);
    // The page below the image: its second word is 1 while the TSC is the
    // clock (`src/vdso/vdso.zig`'s `VVar`).
    const vvar_tsc: *const volatile u32 = @ptrFromInt(base - 4096 + 4);
    const start = vdsoNow(clock_fn);
    var last = start;
    var left: ?u64 = null; // when the TSC was seen not to be the clock
    var i: u64 = 0;
    while (last - start < 20_000_000_000) : (i += 1) {
        if (left) |at| {
            if (last - at > 300_000_000) break;
        } else if (vvar_tsc.* == 0) left = last;
        if (i % 1024 == 0) {
            // In order with the system call's on either side.
            const a = syscallNow();
            const v = vdsoNow(clock_fn);
            const b = syscallNow();
            expect(a >= last and v >= a and b >= v, 6);
            last = b;
        } else {
            const t = vdsoNow(clock_fn);
            expect(t >= last, 7);
            last = t;
        }
    }
    expect(left != null, 8);
    expect(i > 1000, 9);
    lib.exit(0);
}
