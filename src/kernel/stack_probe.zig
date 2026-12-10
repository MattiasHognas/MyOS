//! Where kernel stacks get deep, measured at every function a kernel
//! stack enters, in a test kernel built with `-Dstack-probe`.
//!
//! The stack fill (`kstack.used`) says how deep a stack ever got, not
//! along which calls. This says that: the kernel's code is compiled with
//! LLVM's coverage instrumentation (`-fsanitize-coverage=func,trace-pc-guard`,
//! `probeKernel` in `build.zig`), which calls `__sanitizer_cov_trace_pc_guard`
//! at the start of every function, after the function's frame is made.
//! The callback below works out how deep the stack is there; when that is
//! past `THRESHOLD` and deeper than the path it is on has been before
//! (`newPath`: a system call, a test case), it hands over to `hit`, which
//! keeps, for each system call (and for the other ways onto a kernel
//! stack), the deepest point seen and the chain of frames there, each
//! with its depth. The test run prints them (`report`).
//!
//! The depth seen is that of the stack pointer in the function, with the
//! callback's return address: what `kstack.used` finds is that plus what
//! the function's callees that are not instrumented (assembly) use.
//!
//! A kernel built this way is slower and its frames are a little larger:
//! it is for finding paths, not for the numbers the suite checks. Nothing
//! of this is in any other kernel (`build_options.stack_probe`).

const std = @import("std");
const build_options = @import("build_options");
const root = @import("root");
const kstack = @import("kstack.zig");
const pmm = @import("pmm.zig");

/// True in a kernel built with `-Dstack-probe`.
pub const enabled = build_options.stack_probe;

const SLOT = (kstack.STACK_PAGES + 1) * pmm.PAGE_SIZE;
const REGION_SIZE = kstack.MAX_STACKS * SLOT;

/// Below this depth the callback returns at once. No probing at all
/// until the test run sets it (at boot the per-CPU state `hit` reads is
/// not there yet).
export var stack_probe_threshold: u64 = std.math.maxInt(u64);
/// A stack slot whose `hit` is running: what `hit` calls itself is not
/// looked at (one byte per slot; a stack is on one CPU at a time).
export var stack_probe_busy: [kstack.MAX_STACKS]u8 = @splat(0);
/// For each stack slot, the deepest point seen on the path it is on now
/// (`newPath` begins one): only a point deeper than that goes to `hit`,
/// so a path calls it once for each new depth it reaches, not at every
/// function past the threshold.
export var stack_probe_mark: [kstack.MAX_STACKS]u16 = @splat(0);

/// How deep (bytes) the probe starts looking, once `arm`ed.
pub const THRESHOLD = 2048;

comptime {
    if (enabled) {
        // depth = slot end - RSP, where slot = (RSP - REGION_START) / SLOT;
        // the division by 5 pages as (pages * 52429) >> 18, exact below
        // 81920 pages. Clobbers only what the C ABI lets a callee clobber.
        std.debug.assert(SLOT == 5 * 4096 and REGION_SIZE / 4096 < 81920);
        asm (std.fmt.comptimePrint(
                \\.pushsection .text.stack_probe, "ax", @progbits
                \\.globl __sanitizer_cov_trace_pc_guard
                \\.type __sanitizer_cov_trace_pc_guard, @function
                \\__sanitizer_cov_trace_pc_guard:
                \\  mov %rsp, %rax
                \\  movabs ${d}, %rcx
                \\  sub %rcx, %rax
                \\  jb 1f
                \\  cmp ${d}, %rax
                \\  jae 1f
                \\  mov %rax, %rdx
                \\  shr $12, %rdx
                \\  imul $52429, %edx, %edx
                \\  shr $18, %edx
                \\  imul ${d}, %rdx, %rcx
                \\  add ${d}, %rcx
                \\  sub %rax, %rcx
                \\  cmp stack_probe_threshold(%rip), %rcx
                \\  jbe 1f
                \\  lea stack_probe_mark(%rip), %rax
                \\  movzwl (%rax,%rdx,2), %eax
                \\  cmp %rax, %rcx
                \\  jbe 1f
                \\  lea stack_probe_busy(%rip), %rax
                \\  cmpb $0, (%rax,%rdx)
                \\  jne 1f
                \\  movb $1, (%rax,%rdx)
                \\  lea stack_probe_mark(%rip), %rax
                \\  mov %cx, (%rax,%rdx,2)
                \\  push %rdx
                \\  mov %rcx, %rdi
                \\  mov 8(%rsp), %rsi
                \\  mov %rbp, %rdx
                \\  call stack_probe_hit
                \\  pop %rdx
                \\  lea stack_probe_busy(%rip), %rax
                \\  movb $0, (%rax,%rdx)
                \\1:
                \\  ret
                \\.size __sanitizer_cov_trace_pc_guard, . - __sanitizer_cov_trace_pc_guard
                \\.globl __sanitizer_cov_trace_pc_guard_init
                \\.type __sanitizer_cov_trace_pc_guard_init, @function
                \\__sanitizer_cov_trace_pc_guard_init:
                \\  ret
                \\.size __sanitizer_cov_trace_pc_guard_init, . - __sanitizer_cov_trace_pc_guard_init
                \\.popsection
            , .{ kstack.REGION_START, REGION_SIZE, SLOT, SLOT }));
    }
}

/// Where the record of a way onto a stack is: a system call by its
/// number, or one of these.
pub const Key = enum(u16) {
    other_syscall = SYSCALLS, // a number past the table (MyOS's own calls)
    from_user, // a fault or interrupt from a program, not in a system call
    test_case, // the test run's own thread (`case` names the case)
    kernel_thread,
    interrupt_stack,
    _,
};
const SYSCALLS = 512;
const KEYS = SYSCALLS + 5;
const FRAMES = 48;

/// The deepest point seen for one key: its depth, the function it was in,
/// and the chain of callers, with the depth of each one's frame.
pub const Record = struct {
    depth: u32 = 0,
    n: u8 = 0,
    pc: u64 = 0,
    /// The test case it was in, for `Key.test_case`.
    case: []const u8 = "",
    /// Return addresses, innermost first, and the depth of the frame
    /// pointer of the function each returns into.
    ret: [FRAMES]u64 = @splat(0),
    at: [FRAMES]u32 = @splat(0),
};

pub var records: [KEYS]Record = @splat(.{});

/// The test case running, for `Key.test_case` records.
var case_now: []const u8 = "";
/// The thread that runs the test cases.
var runner: ?*const anyopaque = null;

/// Start probing, from the thread that runs the test cases (the per-CPU
/// state must be there).
pub fn arm() void {
    if (!enabled) return;
    runner = root.kernel.thread.current();
    @atomicStore(u64, &stack_probe_threshold, THRESHOLD, .monotonic);
}

/// Stop probing.
pub fn disarm() void {
    if (enabled) @atomicStore(u64, &stack_probe_threshold, std.math.maxInt(u64), .monotonic);
}

/// The stack this is called on begins a new path (a system call, a test
/// case named `case`): its deepest point so far is forgotten.
pub inline fn newPath(case: ?[]const u8) void {
    if (enabled) newPathHere(case);
}

noinline fn newPathHere(case: ?[]const u8) void {
    const at = @frameAddress();
    if (at < kstack.REGION_START or at >= kstack.REGION_START + REGION_SIZE) return;
    if (case) |c| case_now = c;
    @atomicStore(u16, &stack_probe_mark[(at - kstack.REGION_START) / SLOT], 0, .monotonic);
}

fn keyNow() usize {
    const percpu = root.arch.x86_64.percpu;
    if (percpu.current().on_irq_stack) return @backingInt(Key.interrupt_stack);
    const t = root.kernel.thread.current();
    if (t.process == null) return @backingInt(if (@as(*const anyopaque, t) == runner) Key.test_case else Key.kernel_thread);
    const n = t.syscall_now;
    if (n == root.kernel.thread.NO_SYSCALL) return @backingInt(Key.from_user);
    return if (n < SYSCALLS) n else @backingInt(Key.other_syscall);
}

export fn stack_probe_hit(depth: u64, pc: u64, rbp: u64) callconv(.c) void {
    const r = &records[keyNow()];
    if (depth <= r.depth) return;
    // (Two CPUs in one system call at once may mix a record: a measuring aid.)
    r.depth = @intCast(depth);
    r.pc = pc;
    r.case = case_now;
    // The slot of this stack: frames above it are on another stack.
    const low = kstack.REGION_START + (rbp -% kstack.REGION_START) / SLOT * SLOT + pmm.PAGE_SIZE;
    const top = low - pmm.PAGE_SIZE + SLOT;
    var fp = rbp;
    var n: usize = 0;
    while (n < FRAMES and fp >= low and fp + 16 <= top and fp % 8 == 0) {
        const frame: *const [2]u64 = @ptrFromInt(fp);
        if (frame[1] == 0) break;
        r.ret[n] = frame[1];
        r.at[n] = @intCast(top - fp);
        n += 1;
        if (frame[0] <= fp) break;
        fp = frame[0];
    }
    r.n = @intCast(n);
}

/// Print the deepest `count` records, deepest first, each with its chain:
/// for each frame how deep it reaches, its size (to the frame below it)
/// and its function.
pub fn report(count: usize) void {
    if (!enabled) return;
    disarm();
    var shown: [KEYS]bool = @splat(false);
    root.print("MYOS_STACK_PROBE deepest system calls and paths (bytes):\n", .{});
    for (0..count) |_| {
        var best: ?usize = null;
        for (&records, 0..) |*r, k| {
            if (shown[k] or r.depth == 0) continue;
            if (best == null or r.depth > records[best.?].depth) best = k;
        }
        const k = best orelse break;
        shown[k] = true;
        const r = &records[k];
        const name: []const u8 = if (k < SYSCALLS)
            root.kernel.stats.syscallName(k) orelse "?"
        else switch (@as(Key, @fromBackingInt(@intCast(k)))) {
            .other_syscall => "(a call of MyOS's own)",
            .from_user => "(a fault or interrupt from a program)",
            .test_case => r.case,
            .kernel_thread => "(a kernel thread)",
            .interrupt_stack => "(an interrupt stack)",
            _ => "?",
        };
        root.print("probe: {d} bytes: {s}\n", .{ r.depth, name });
        printAt(r.pc, r.depth, if (r.n > 0) r.at[0] else 0, false);
        for (0..r.n) |i| {
            const below: u32 = if (i + 1 < r.n) r.at[i + 1] else 0;
            printAt(r.ret[i], r.at[i], below, true);
        }
    }
}

/// One frame of a chain: how deep it reaches, its size, its function.
fn printAt(addr: u64, depth: u32, above: u32, is_return: bool) void {
    const backtrace = root.kernel.debug.backtrace;
    const lookup = if (is_return and addr > 0) addr - 1 else addr;
    const size: u32 = if (depth > above) depth - above else 0;
    if (backtrace.symbolize(lookup)) |s| {
        root.print("  {d:>6} {d:>5}  {s}\n", .{ depth, size, s.name });
    } else root.print("  {d:>6} {d:>5}  0x{x}\n", .{ depth, size, addr });
}
