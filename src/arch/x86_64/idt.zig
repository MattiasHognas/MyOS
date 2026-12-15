//! Interrupt Descriptor Table and the common interrupt entry path.
//!
//! Every one of the 256 vectors gets a small generated stub that pushes the
//! vector number (and a dummy error code where the CPU doesn't push one) and
//! jumps to `isr_common`, which saves all registers and calls
//! `interruptHandler`. Hardware interrupts (vector >= 32) are dispatched to
//! handlers installed with `register`; CPU exceptions are reported and either
//! kill the faulting user process or halt the kernel.
//!
//! Double faults, NMIs, debug exceptions and machine checks run on their own emergency
//! stacks (the IST entries set up in `gdt.zig`), so they can be handled even
//! when the interrupted stack is unusable or is still the user's. Double
//! faults, NMIs and machine checks always halt the kernel; a debug exception in ring 3 kills
//! the process like any other fault, and one in ring 0 halts.
//!
//! GS base: an entry from ring 3 arrives with the user's GS base, so
//! `isr_common` runs `swapgs` when the saved CS says ring 3, and again
//! before returning there (see `percpu.zig`). NMIs, double faults, machine
//! checks and debug exceptions can also interrupt ring 0 code that still (or
//! already) has the user's GS base: the first instruction of `syscall_entry`, or the
//! last ones before `sysretq`/`iretq`. For them the saved CS proves nothing,
//! and with FSGSBASE a program can load any GS base, a kernel-looking one
//! too. So from ring 0 `isr_paranoid` saves the GS base, loads this CPU's
//! own (kept at the top of each of its emergency stacks) and puts the
//! saved one back on the way out, as Linux does.
//!
//! Both decisions are conditional branches, and the CPU may guess one wrong
//! and run on for a while with the wrong GS base: the user's, at an address
//! the program chose, with kernel code loading through it (the SWAPGS form
//! of Spectre v1, CVE-2019-1125). An `lfence` where the two paths meet
//! makes the CPU wait until the branch is decided, whichever way it was
//! guessed. This is where Linux puts it (`FENCE_SWAPGS_KERNEL_ENTRY` at the
//! join in `error_entry` and `paranoid_entry`); Linux leaves it out on CPUs
//! where SMAP holds during speculation and programs cannot set the GS base
//! to a kernel address, MyOS always has it. The conditional `swapgs` on the
//! way out needs none: nothing loads through GS between it and `iretq`.
//! `lfence` is written as bytes, because the kernel is built without SSE2.

const std = @import("std");
const root = @import("root");

const apic = @import("../../arch/x86_64/apic.zig");
const backtrace = @import("../../kernel/debug/backtrace.zig");
const kstack = @import("../../kernel/kstack.zig");
const heap = @import("../../kernel/heap.zig");
const stack_probe = @import("../../kernel/stack_probe.zig");
const percpu = @import("percpu.zig");
const context = @import("context.zig");
const process = @import("../../kernel/process.zig");
const random = @import("../../kernel/random.zig");
const signal = @import("../../kernel/signal.zig");
const user_memory = @import("../../kernel/user_memory.zig");
const thread = @import("../../kernel/thread.zig");
const gdt = @import("gdt.zig");
const ipi = @import("ipi.zig");
const usercopy = @import("usercopy.zig");
const vmm = @import("vmm.zig");

var idt = std.mem.zeroes([256]Entry);
var handlers: [256]?Handler = @splat(null);

/// One 16-byte IDT gate descriptor.
const Entry = extern struct {
    offset_low: u16,
    selector: u16,
    ist: u8,
    /// 0x8E = present | ring 0 | 64-bit interrupt gate.
    type_attr: u8,
    offset_mid: u16,
    offset_high: u32,
    reserved: u32,
};

/// Human-readable names of the 32 CPU exception vectors.
const names = [32][]const u8{
    "Divide error",         "Debug",               "NMI",            "Breakpoint",
    "Overflow",             "Bound range",         "Invalid opcode", "Device not available",
    "Double fault",         "Coprocessor overrun", "Invalid TSS",    "Segment not present",
    "Stack fault",          "General protection",  "Page fault",     "Reserved",
    "x87 FP",               "Alignment check",     "Machine check",  "SIMD FP",
    "Virtualization",       "Control protection",  "Reserved",       "Reserved",
    "Reserved",             "Reserved",            "Reserved",       "Reserved",
    "Hypervisor injection", "VMM communication",   "Security",       "Reserved",
};

/// Operand for `lidt`: size and linear address of the IDT.
const IdtPtr = extern struct {
    limit: u16,
    base: u64 align(1),
};

/// An interrupt handler. Receives the saved register state of the interrupted code.
pub const Handler = *const fn (*Frame) void;

/// Point IDT entry `vec` at the code address `handler` as a ring 0 interrupt
/// gate. `ist` is 0 to stay on the current stack (or switch to `rsp0` when
/// coming from ring 3), or an IST index to always switch to that stack.
fn setGate(vec: usize, handler: usize, ist: u3) void {
    idt[vec] = .{
        .offset_low = @truncate(handler),
        .selector = gdt.KERNEL_CODE,
        .ist = ist,
        .type_attr = 0x8E,
        .offset_mid = @truncate(handler >> 16),
        .offset_high = @truncate(handler >> 32),
        .reserved = 0,
    };
}

/// Generate the entry stub for vector `vec` at compile time.
///
/// The CPU pushes an error code only for some vectors. The stub pushes a dummy
/// 0 for the others, so every `Frame` has the same layout, then pushes the
/// vector number and jumps to `isr_common`.
fn stub(comptime vec: usize) *const fn () callconv(.naked) void {
    const has_err = switch (vec) {
        8, 10...14, 17, 21, 29, 30 => true,
        else => false,
    };
    const common = switch (vec) {
        VECTOR_DEBUG, VECTOR_NMI, VECTOR_DOUBLE_FAULT, VECTOR_MACHINE_CHECK => "isr_paranoid",
        else => "isr_common",
    };
    const code = (if (has_err) "" else "pushq $0\n") ++
        std.fmt.comptimePrint("pushq ${d}\njmp {s}", .{ vec, common });
    return struct {
        fn h() callconv(.naked) void {
            asm volatile (code);
        }
    }.h;
}

// Common path for all stubs: switch to the kernel GS base if the interrupt
// came from ring 3 (the saved CS is at 24(%rsp) on entry and before the final
// `add`), wait for that decision (`lfence`, see the top of the file), save registers, call interruptHandler, restore, switch GS back,
// drop the vector and error code, iretq. With SMAP on, RFLAGS.AC is cleared
// (`clac`, written as bytes) so an interrupt that arrives inside a user copy,
// or from a user program that set AC, cannot run the handler (or a thread it
// switches to) with user-memory access allowed. `iretq` restores the old flags.
comptime {
    asm (
        \\.section .text
        \\.global isr_common
        \\isr_common:
        \\  testb $3, 24(%rsp)
        \\  jz 1f
        \\  swapgs
        \\1:
        \\.global isr_common_fence
        \\isr_common_fence:
        \\  .byte 0x0f, 0xae, 0xe8
        \\  push %rax
        \\  push %rbx
        \\  push %rcx
        \\  push %rdx
        \\  push %rsi
        \\  push %rdi
        \\  push %rbp
        \\  push %r8
        \\  push %r9
        \\  push %r10
        \\  push %r11
        \\  push %r12
        \\  push %r13
        \\  push %r14
        \\  push %r15
        \\  cmpb $0, smap_enabled(%rip)
        \\  je 2f
        \\  .byte 0x0f, 0x01, 0xca
        \\2:
        \\  mov %rsp, %rdi
        \\  cld
        \\  call interruptHandler
        \\  pop %r15
        \\  pop %r14
        \\  pop %r13
        \\  pop %r12
        \\  pop %r11
        \\  pop %r10
        \\  pop %r9
        \\  pop %r8
        \\  pop %rbp
        \\  pop %rdi
        \\  pop %rsi
        \\  pop %rdx
        \\  pop %rcx
        \\  pop %rbx
        \\  pop %rax
        \\  testb $3, 24(%rsp)
        \\  jz 3f
        \\  swapgs
        \\3:
        \\  add $16, %rsp
        \\  iretq
        \\
        \\# Debug, NMI, double fault, machine check. From ring 3 the
        \\# thread's kernel stack is unused, so, as Linux does, the frame
        \\# moves there and the common path handles it like any interrupt
        \\# from a program: the emergency stack holds seven words. From
        \\# ring 0 they stay on it, and the GS base may be the user's (at
        \\# the first instruction of `syscall_entry`), which with FSGSBASE
        \\# can be any value: it is saved (R12:R13, callee-saved, so they
        \\# survive the call), this CPU's own is loaded from the word above
        \\# the frame at the top of the stack (`gdt.setIstOwner`; 0 this
        \\# early in boot that there is none: GS is left as it is), and the
        \\# saved one is put back before `iretq`. 184 = 15 registers, then
        \\# vector, error code and the CPU's five words, then the slot.
        \\.global isr_paranoid
        \\isr_paranoid:
        \\  testb $3, 24(%rsp)
        \\  jz 5f
        \\  swapgs
        \\  push %rax
        \\  push %rbx
        \\  mov %gs:8, %rax
        \\  sub $56, %rax
        \\  mov 16(%rsp), %rbx
        \\  mov %rbx, 0(%rax)
        \\  mov 24(%rsp), %rbx
        \\  mov %rbx, 8(%rax)
        \\  mov 32(%rsp), %rbx
        \\  mov %rbx, 16(%rax)
        \\  mov 40(%rsp), %rbx
        \\  mov %rbx, 24(%rax)
        \\  mov 48(%rsp), %rbx
        \\  mov %rbx, 32(%rax)
        \\  mov 56(%rsp), %rbx
        \\  mov %rbx, 40(%rax)
        \\  mov 64(%rsp), %rbx
        \\  mov %rbx, 48(%rax)
        \\  pop %rbx
        \\  xchg (%rsp), %rax
        \\  mov (%rsp), %rsp
        \\  jmp isr_common_fence
        \\5:
        \\  push %rax
        \\  push %rbx
        \\  push %rcx
        \\  push %rdx
        \\  push %rsi
        \\  push %rdi
        \\  push %rbp
        \\  push %r8
        \\  push %r9
        \\  push %r10
        \\  push %r11
        \\  push %r12
        \\  push %r13
        \\  push %r14
        \\  push %r15
        \\  mov $0xC0000101, %ecx
        \\  rdmsr
        \\  mov %eax, %r12d
        \\  mov %edx, %r13d
        \\  mov 184(%rsp), %rax
        \\  test %rax, %rax
        \\  jz 1f
        \\  mov %rax, %rdx
        \\  shr $32, %rdx
        \\  wrmsr
        \\1:
        \\.global isr_paranoid_fence
        \\isr_paranoid_fence:
        \\  .byte 0x0f, 0xae, 0xe8
        \\  cmpb $0, smap_enabled(%rip)
        \\  je 2f
        \\  .byte 0x0f, 0x01, 0xca
        \\2:
        \\  mov %rsp, %rdi
        \\  cld
        \\  call interruptHandler
        \\  mov $0xC0000101, %ecx
        \\  mov %r12d, %eax
        \\  mov %r13d, %edx
        \\  wrmsr
        \\  pop %r15
        \\  pop %r14
        \\  pop %r13
        \\  pop %r12
        \\  pop %r11
        \\  pop %r10
        \\  pop %r9
        \\  pop %r8
        \\  pop %rbp
        \\  pop %rdi
        \\  pop %rsi
        \\  pop %rdx
        \\  pop %rcx
        \\  pop %rbx
        \\  pop %rax
        \\  add $16, %rsp
        \\  iretq
    );
}

/// The IST index vector `vec` runs on: its own emergency stack for double
/// faults, NMIs, debug exceptions and machine checks, 0 (no stack switch) for
/// everything else.
fn istFor(vec: usize) u3 {
    return switch (vec) {
        VECTOR_DOUBLE_FAULT => gdt.IST_DOUBLE_FAULT,
        VECTOR_NMI => gdt.IST_NMI,
        VECTOR_DEBUG => gdt.IST_DEBUG,
        VECTOR_MACHINE_CHECK => gdt.IST_MACHINE_CHECK,
        else => 0,
    };
}

/// The IST index in the IDT gate of `vector` (0 = none).
pub fn gateIst(vector: u8) u3 {
    return @truncate(idt[vector].ist);
}

/// Change the IST index in the IDT gate of `vector`. Only for tests, which
/// use it to enter a spare vector on an emergency stack.
pub fn setGateIst(vector: u8, ist: u3) void {
    idt[vector].ist = ist;
}

const VECTOR_DEBUG = 1;
const VECTOR_NMI = 2;
const VECTOR_BREAKPOINT = 3;
const VECTOR_OVERFLOW = 4;
const VECTOR_DOUBLE_FAULT = 8;
const VECTOR_PAGE_FAULT = 14;
const VECTOR_MACHINE_CHECK = 18;

/// Read CR2, which holds the faulting linear address after a page fault.
fn readCr2() u64 {
    return asm volatile ("mov %%cr2, %[ret]"
        : [ret] "=r" (-> u64),
    );
}

/// Dispatch an interrupt or exception. Called from `isr_common` with the saved frame.
///
/// - Spurious LAPIC interrupts are ignored (no EOI).
/// - Hardware interrupts (vector >= 32) are acknowledged first, then passed to
///   the handler installed with `register`. The handler may switch threads, so
///   the EOI must already have been sent.
/// - Exceptions from ring 3 print the fault details and terminate the current
///   process with exit code 255. NMIs, double faults and machine checks are
///   never the program's doing, so they are kernel faults wherever they hit.
/// - Page faults on user memory inside a user copy (`usercopy.zig`) resume at
///   the copy's error path: the syscall fails, nothing is killed.
/// - Other exceptions from ring 0 print the register state and a symbolized
///   backtrace, then halt, except breakpoints (`int3`), which resume.
/// Where an interrupt found a kernel stack deepest (kernels that measure
/// stack use, `kstack.track_usage`): how deep, and the call chain it
/// interrupted, for a run whose stack peak is too high to say which path
/// it was (`deepestInterrupted`).
pub const Deepest = struct { depth: u64 = 0, rip: u64 = 0, frames: [16]u64 = @splat(0), n: usize = 0 };
var deepest: Deepest = .{};
var deepest_depth: std.atomic.Value(u64) = .init(0);

/// Where an interrupt found a kernel stack deepest so far.
pub fn deepestInterrupted() Deepest {
    return deepest;
}

fn noteDepth(f: *const Frame) void {
    const stack = thread.current().stack orelse return;
    const top = @intFromPtr(stack.ptr) + stack.len;
    if (f.rsp <= @intFromPtr(stack.ptr) or f.rsp > top) return; // on another stack
    const depth = top - f.rsp;
    var seen = deepest_depth.load(.monotonic);
    while (depth > seen) {
        seen = deepest_depth.cmpxchgWeak(seen, depth, .monotonic, .monotonic) orelse {
            // (Two CPUs at once may mix their records: a debugging aid.)
            deepest.depth = depth;
            deepest.rip = f.rip;
            deepest.n = backtrace.capture(f.rbp, &deepest.frames);
            return;
        };
    }
}

/// Run the handler of the device or timer interrupt `f`: on this CPU's
/// interrupt stack if the interrupt came in ring 0 (on top of whatever a
/// thread's kernel stack already held; from ring 3 that stack is empty,
/// and nothing is gained). One that comes while a handler is on the
/// interrupt stack already stays there.
fn runHandler(f: *Frame) void {
    if (handlers[f.vector] == null) {
        root.print("unhandled vector {d}\n", .{f.vector});
        return;
    }
    const c = percpu.current();
    if (f.cs & 3 == 0 and c.irq_stack_top != 0 and !c.on_irq_stack) {
        c.on_irq_stack = true;
        context.callOnStack(c.irq_stack_top, &handlerOnStack, @intFromPtr(f));
        c.on_irq_stack = false;
    } else {
        handlers[f.vector].?(f);
        heap.kickIfShort();
    }
}

fn handlerOnStack(frame: usize) callconv(.c) void {
    const f: *Frame = @ptrFromInt(frame);
    // How deep the thread's stack was, looked at here, on the interrupt
    // stack: on the thread's, the call chain it keeps would be on top of
    // the deepest paths it is there to find.
    if (comptime kstack.track_usage) noteDepth(f);
    handlers[f.vector].?(f);
    // The heap's thread woken, if the heap is short of what it keeps
    // ahead of need: from here, where the waking costs the interrupted
    // thread's stack nothing, since an allocation cannot do it itself
    // (`heap.kickIfShort`).
    heap.kickIfShort();
}

/// (The entry from `isr_common`: a frame of its own for hardware
/// interrupts and one for exceptions, so that what one needs is not on
/// the stack under the other. An interrupt or a page fault in ring 0 comes
/// on top of whatever the thread's stack holds, the deepest paths too.)
export fn interruptHandler(f: *Frame) callconv(.c) void {
    if (f.vector == apic.SPURIOUS) return; // spurious: no EOI
    if (f.cs & 3 == 3) stack_probe.newPath(null); // `-Dstack-probe` only
    if (f.vector >= 32) hardwareInterrupt(f) else exception(f);
}

/// A device's or the timer's interrupt, or one from another CPU.
fn hardwareInterrupt(f: *Frame) void {
    apic.eoi(); // BEFORE the switch of threads the handler may ask for
    random.interruptTiming(f.vector, f.rip);
    runHandler(f);
    // Back on the thread's stack: the switch a handler asked for.
    thread.afterInterrupt();
    // On the way back to a program whose process is ending: not there.
    // A signal for it is delivered now.
    if (f.cs & 3 == 3) {
        process.dieIfKilled();
        signal.atInterruptReturn(f);
    }
}

/// An exception (vectors 0 to 31). A page fault on a user address may be
/// the first touch of memory the program has every right to: then it gets
/// the page and carries on. That goes for a fault from ring 3, and for one
/// inside a user copy in a system call (reading into a buffer nothing was
/// written to yet). Everything else is `unhandled`'s, in a frame that is
/// not under the fault's handling (the deepest paths of a system call
/// fault in their copies to user memory).
fn exception(f: *Frame) void {
    // The faulting address, read once: a fault that sleeps (a page of a
    // file read from a disk) may find CR2 another fault's when it is done.
    const cr2 = if (f.vector == VECTOR_PAGE_FAULT) readCr2() else 0;
    var outcome: UserFault = .bad;
    if (f.vector == VECTOR_PAGE_FAULT and (f.cs & 3 == 3 or usercopy.inCopy(f.rip)) and !thread.current().no_fault) {
        outcome = userPageFault(f, cr2);
        if (outcome == .handled) return;
    }
    unhandled(f, cr2, outcome);
}

const UserFault = enum { handled, bad, out_of_memory, past_end };

/// A page fault on user memory (`exception`): `handled` if the program, or
/// the copy that faulted, may go on.
fn userPageFault(f: *Frame, cr2: u64) UserFault {
    const p = thread.current().process orelse return .bad;
    const access: user_memory.Access = .{
        .write = f.error_code & 2 != 0,
        .exec = f.error_code & 16 != 0,
        .present = f.error_code & 1 != 0,
        // Interrupts on where it faulted: no spinlock held there,
        // so the fault may sleep (read a page of a file on a disk).
        .may_sleep = f.rflags & (1 << 9) != 0,
    };
    user_memory.handleFault(p, cr2, access) catch |e| return switch (e) {
        error.OutOfMemory => .out_of_memory,
        // A page of a file's mapping past its end, or one that could not
        // be read: `SIGBUS`, as on Linux.
        error.PastEnd => .past_end,
        else => .bad,
    };
    // The fault may have slept, with interrupts on: a kill or a signal
    // that came meanwhile interrupted the kernel, not the program, and is
    // taken now, on the way back to it, as after any interrupt (else a
    // thread that then only reads what it has would never come through
    // the kernel again).
    if (f.cs & 3 == 3) {
        process.dieIfKilled();
        // On the way back to the program, as from a system call: what the
        // fault took of the heap's stock is put back from here, where the
        // stack is shallow (a program may fault in a file's pages for
        // long without making a call).
        if (heap.isShort()) heap.keepAhead();
        signal.atInterruptReturn(f);
    }
    return .handled;
}

/// An exception that is not a page the program may have
/// (`userPageFault`'s `outcome` for one it was asked about).
noinline fn unhandled(f: *Frame, cr2: u64, outcome: UserFault) void {
    if (f.vector == VECTOR_NMI) // another CPU is reporting a crash: say where this one was
        ipi.haltIfStoppedAt(.{ .rip = f.rip, .rbp = f.rbp, .user = f.cs & 3 == 3, .rflags = f.rflags });
    const name = names[f.vector];
    const from_user = (f.cs & 3) == 3;
    const kernel_fatal = switch (f.vector) {
        VECTOR_NMI, VECTOR_DOUBLE_FAULT, VECTOR_MACHINE_CHECK => true,
        else => false,
    };
    const out_of_memory = outcome == .out_of_memory;
    const past_end = outcome == .past_end;
    if (from_user and !kernel_fatal and !out_of_memory) {
        // A program that handles the signal for this fault is told, and
        // goes on in its handler.
        if (signal.fault(f.vector, f.error_code, cr2, f.rip, past_end)) {
            signal.atInterruptReturn(f);
            return;
        }
    }
    if (from_user and !kernel_fatal) killForFault(f, name, cr2, out_of_memory, past_end); // kill the process, keep the kernel
    if (f.vector == VECTOR_DEBUG) {
        if (handlers[VECTOR_DEBUG]) |h| return h(f); // a test is watching ring 0 debug traps
    }
    if (f.vector == VECTOR_PAGE_FAULT) {
        if (usercopy.fixup(f.rip, cr2)) |resume_at| { // bad user pointer in a syscall
            f.rip = resume_at;
            return;
        }
        if (!from_user and spuriousKernelFault(cr2, f.error_code)) return;
    }
    reportKernelFault(f, name, from_user);
    if (f.vector == VECTOR_BREAKPOINT) return; // breakpoint: resume after int3
    root.halt();
}

/// Whether a page fault in ring 0 on a kernel address was spurious: the
/// page tables allow the access now, and the fault came from a translation
/// this CPU had looked up before they did (a CPU may walk the tables for
/// an access ahead of time, and hold on to what it found, so a page just
/// mapped by another CPU can fault once). Then the address is flushed
/// here and the access made again, as Linux does (`spurious_kernel_fault`).
/// Faults the page tables explain are reported as before.
pub fn spuriousKernelFault(addr: u64, error_code: u64) bool {
    if (addr < vmm.KERNEL_BASE) return false;
    if (error_code & (1 << 3) != 0) return false; // a reserved bit set: never spurious
    const write = error_code & 2 != 0;
    const exec = error_code & 16 != 0;
    if (!vmm.permits(vmm.loadedRoot(), addr, write, exec)) return false;
    vmm.flushLocal(addr & ~@as(u64, 0xFFF), 1);
    spurious_faults += 1;
    return true;
}

/// Spurious kernel page faults since boot (`spuriousKernelFault`).
pub var spurious_faults: usize = 0;

/// The end of a process whose program faulted and does not handle it.
/// Kept out of `interruptHandler`, as is the report below, so that the
/// handler's own stack frame stays small: it runs on the emergency stacks.
noinline fn killForFault(f: *const Frame, name: []const u8, cr2: u64, out_of_memory: bool, past_end: bool) noreturn {
    const p = thread.current().process.?;
    if (out_of_memory) root.print("\n*** thread {d} ({s}): no memory for the page it touched: it has {d} pages of the {d} it may have, the machine has {d} free\n", .{ thread.id(), p.name, p.pages, p.limits.max_pages, @import("../../kernel/pmm.zig").free_pages });
    if (past_end) root.print("\n*** thread {d} ({s}): a page of a file's mapping past its end (or not readable)\n", .{ thread.id(), p.name });
    root.print("\n*** thread {d} ({s}): {s} in user mode (vector {d}, error 0x{x}), killed\n", .{ thread.id(), p.name, name, f.vector, f.error_code });
    root.print("RIP=0x{x} RSP=0x{x} RFLAGS=0x{x}\n", .{ f.rip, f.rsp, f.rflags });
    if (f.vector == VECTOR_PAGE_FAULT) root.print("CR2=0x{x} (faulting address)\n", .{cr2});
    process.exitForFault(if (past_end) signal.SIG.BUS else signal.forVector(f.vector)); // exit status 255; wait4 says which signal
}

var crash_frame: Frame = undefined;
var crash_name: []const u8 = "";
var crash_from_user = false;

/// The report of a fault in the kernel.
noinline fn reportKernelFault(f: *const Frame, name: []const u8, from_user: bool) void {
    // A kernel fault. Unless it is a breakpoint, this CPU halts after the
    // report, and it may hold the console lock or any other: print
    // regardless, on the crash stack.
    if (f.vector != VECTOR_BREAKPOINT) {
        root.seizeConsole();
        crash_frame = f.*;
        crash_name = name;
        crash_from_user = from_user;
        root.onCrashStack(&reportOnCrashStack);
    }
    printKernelFault(f, name, from_user);
}

fn reportOnCrashStack() noreturn {
    printKernelFault(&crash_frame, crash_name, crash_from_user);
    root.halt();
}

fn printKernelFault(f: *const Frame, name: []const u8, from_user: bool) void {
    root.print("\n*** {s} (vector {d}, error 0x{x})\n", .{ name, f.vector, f.error_code });
    root.print("RIP=0x{x} CS=0x{x} RFLAGS=0x{x}\n", .{ f.rip, f.cs, f.rflags });
    root.print("RSP=0x{x} RAX=0x{x} RBX=0x{x}\n", .{ f.rsp, f.rax, f.rbx });
    switch (f.vector) {
        VECTOR_PAGE_FAULT => {
            const addr = readCr2();
            root.print("CR2=0x{x} (faulting address)\n", .{addr});
            if (!from_user and kstack.isGuard(addr)) root.print("CR2 is in a kernel stack guard page: kernel stack overflow\n", .{});
        },
        VECTOR_DOUBLE_FAULT => reportDoubleFault(f),
        else => {},
    }
    if (!from_user) backtrace.print(.{ .pc = f.rip }, f.rbp);
    // Measured builds say how much of an emergency stack the way here took
    // (the report itself is on the crash stack): what their size is
    // decided by.
    if (gdt.istPeak()) |peak| root.print("emergency stacks: deepest use {d} of {d} bytes\n", .{ peak, gdt.IST_STACK_SIZE });
}

/// Extra diagnostics for a double fault: the CPU could not deliver an
/// exception, nearly always because the kernel stack it had to push the
/// exception frame on is not writable. CR2 still holds the address of the
/// page fault that failed (if it was one): in a stack guard page, it was a
/// kernel stack overflow. Comparing the interrupted RSP with the current
/// thread's stack tells an overflow from a wild stack pointer too.
fn reportDoubleFault(f: *const Frame) void {
    const addr = readCr2();
    root.print("CR2=0x{x} (last page-fault address)\n", .{addr});
    if (kstack.isGuard(addr)) root.print("CR2 is in a kernel stack guard page: kernel stack overflow\n", .{});
    const t = thread.current();
    const stack = t.stack orelse return; // early boot, still on the bootloader's stack
    const low = @intFromPtr(stack.ptr);
    const high = low + stack.len;
    const verdict = if (f.rsp >= low and f.rsp <= high)
        "RSP is inside it"
    else if (f.rsp < low and low - f.rsp <= stack.len)
        "RSP is below it: stack overflow"
    else
        "RSP is outside it: corrupt stack pointer";
    root.print("thread {d} kernel stack 0x{x}-0x{x}; {s}\n", .{ t.id, low, high, verdict });
}

/// Install `h` as the handler for hardware interrupt `vector` (32-255).
/// Vector 1 is accepted too: its handler gets debug exceptions raised in
/// ring 0, which otherwise halt the kernel (tests use this).
///
/// The handler runs with interrupts disabled after the EOI has been sent, so it
/// may switch threads (e.g. the timer handler calling `thread.tick`).
pub fn register(vector: u8, h: Handler) void {
    handlers[vector] = h;
}

/// Install or remove (null) the handler for `vector`; see `register`.
pub fn setHandler(vector: u8, h: ?Handler) void {
    handlers[vector] = h;
}

/// A vector of its own for a device's interrupts, with `h` installed on
/// it: the first at or above 64 that has no handler (the kernel's fixed
/// vectors, the timer's, the IPIs' and the cards', are below it). Taken
/// with a compare-and-swap, so two callers never get the same one; never
/// given back. Null when none is left.
pub fn claimVector(h: Handler) ?u8 {
    for (64..256) |v| {
        if (@cmpxchgStrong(?Handler, &handlers[v], null, h, .acq_rel, .monotonic) == null) return @intCast(v);
    }
    return null;
}

/// The handler installed for hardware interrupt `vector`, if any. Tests use
/// it to wrap a handler and put it back.
pub fn registered(vector: u8) ?Handler {
    return handlers[vector];
}

/// The stack as `isr_common` leaves it, lowest address first: the registers it
/// saved, then the vector and error code from the stub, then the interrupt
/// frame pushed by the CPU.
pub const Frame = extern struct {
    r15: u64,
    r14: u64,
    r13: u64,
    r12: u64,
    r11: u64,
    r10: u64,
    r9: u64,
    r8: u64,
    rbp: u64,
    rdi: u64,
    rsi: u64,
    rdx: u64,
    rcx: u64,
    rbx: u64,
    rax: u64,
    /// Pushed by the stub.
    vector: u64,
    /// Pushed by the CPU, or a dummy 0 pushed by the stub.
    error_code: u64,
    /// Pushed by the CPU from here on.
    rip: u64,
    cs: u64,
    rflags: u64,
    rsp: u64,
    ss: u64,
};

/// Fill all 256 IDT entries with their stubs and load the IDT with `lidt`.
/// Requires `gdt.init` to have run, since the gates use the kernel code
/// selector and the emergency stacks in the TSS.
pub fn init() void {
    // A table built at compile time and a runtime loop: an `inline for` here
    // gives every iteration its own stack slots in Debug builds (over 4 KiB).
    const stubs = comptime blk: {
        @setEvalBranchQuota(100_000); // 256 stubs, each formatting its vector number
        var table: [256]*const fn () callconv(.naked) void = undefined;
        for (&table, 0..) |*entry, i| entry.* = stub(i);
        break :blk table;
    };
    for (stubs, 0..) |entry, i| setGate(i, @intFromPtr(entry), istFor(i));
    // `int3` and `into` may be used from user mode, as on Linux: a
    // breakpoint is a SIGTRAP for the program (a debugger's, or a
    // runtime's own), not a protection fault. Every other gate stays
    // closed to `int n` from ring 3.
    idt[VECTOR_BREAKPOINT].type_attr = 0xEE; // present | ring 3 | 64-bit interrupt gate
    idt[VECTOR_OVERFLOW].type_attr = 0xEE;
    load();
}

/// Addresses of the speculation barriers after the conditional `swapgs` in
/// `isr_common` and `isr_paranoid`, for tests.
extern const isr_common_fence: [3]u8;
extern const isr_paranoid_fence: [3]u8;
/// Where the two barriers are.
pub fn swapgsFences() [2]*const [3]u8 {
    return .{ &isr_common_fence, &isr_paranoid_fence };
}

/// Make the IDT this CPU's, with `lidt`. Every CPU uses the same table; the
/// stacks its gates name are looked up in the CPU's own TSS.
pub fn load() void {
    const ptr = IdtPtr{ .limit = @sizeOf(@TypeOf(idt)) - 1, .base = @intFromPtr(&idt) };
    asm volatile ("lidt (%[p])"
        :
        : [p] "r" (&ptr),
        : .{ .memory = true });
}
