//! MyOS kernel entry point.
//!
//! Declares the Limine boot requests, brings up every subsystem in order in
//! `kmain` (CPU tables, memory, ACPI/APIC/timers, PCI, syscalls, the initrd)
//! and finally starts MyOS's `init` (`init_path`) as the first user
//! process, which starts the shell. Also provides the
//! kernel-wide `print`, `halt` and panic handler that other modules reach via
//! `@import("root")`. The test kernel (`kernel-test.elf`) hands control to
//! `tests/kernel/` after boot instead of starting the shell.

const std = @import("std");
const build_options = @import("build_options");

/// The user/kernel ABI shared with user programs: Linux's syscall numbers and error values.
pub const abi = @import("abi");

/// CPU-architecture specific code.
pub const arch = struct {
    /// x86-64: descriptor tables, interrupts, paging, context switching and the syscall entry path.
    pub const x86_64 = struct {
        pub const apic = @import("arch/x86_64/apic.zig");
        pub const context = @import("arch/x86_64/context.zig");
        pub const cpu = @import("arch/x86_64/cpu.zig");
        pub const fpu = @import("arch/x86_64/fpu.zig");
        pub const gdt = @import("arch/x86_64/gdt.zig");
        pub const idt = @import("arch/x86_64/idt.zig");
        pub const ipi = @import("arch/x86_64/ipi.zig");
        pub const meltdown = @import("arch/x86_64/meltdown.zig");
        pub const nospec = @import("arch/x86_64/nospec.zig");
        pub const pat = @import("arch/x86_64/pat.zig");
        pub const percpu = @import("arch/x86_64/percpu.zig");
        pub const smp = @import("arch/x86_64/smp.zig");
        pub const syscall = @import("arch/x86_64/syscall.zig");
        pub const sysret = @import("arch/x86_64/sysret.zig");
        pub const usercopy = @import("arch/x86_64/usercopy.zig");
        pub const vmm = @import("arch/x86_64/vmm.zig");
    };
};

/// Bootloader interface.
pub const boot = struct {
    pub const limine = @import("boot/limine.zig");
};

/// Hardware device drivers.
pub const drivers = struct {
    pub const hpet = @import("drivers/hpet.zig");
    pub const pm_timer = @import("drivers/pm_timer.zig");
    pub const rtc = @import("drivers/rtc.zig");
    pub const pci = @import("drivers/pci.zig");
    pub const ps2_keyboard = @import("drivers/ps2_keyboard.zig");
    pub const serial = @import("drivers/serial.zig");
    pub const iommu = @import("drivers/iommu.zig");
    pub const msi = @import("drivers/msi.zig");
    pub const ps2_mouse = @import("drivers/ps2_mouse.zig");
};

/// Firmware tables provided by the platform.
pub const firmware = struct {
    pub const acpi = @import("firmware/acpi.zig");
    pub const power = @import("firmware/power.zig");
};

/// Architecture-independent kernel core: memory, threads, processes, syscalls and files.
pub const kernel = struct {
    /// Block devices: the interface, the registry, partitions and GPT.
    pub const block = struct {
        pub const device = @import("kernel/block/device.zig");
        pub const disks = @import("kernel/block/disks.zig");
        pub const gpt = @import("kernel/block/gpt.zig");
        pub const partition = @import("kernel/block/partition.zig");
        pub const registry = @import("kernel/block/registry.zig");
        pub const memory = @import("kernel/block/memory.zig");
        pub const table = @import("kernel/block/table.zig");
        pub const recorder = @import("kernel/block/recorder.zig");
        pub const seed = @import("kernel/block/seed.zig");
        pub const devnode = @import("kernel/block/devnode.zig");
        pub const bootfiles = @import("kernel/block/bootfiles.zig");
    };
    /// Device numbers, and the table from them to the drivers.
    pub const devices = @import("kernel/devices.zig");
    /// The page cache, and its core.
    pub const pagecache = @import("kernel/pagecache.zig");
    pub const pagecache_core = @import("kernel/pagecache_core.zig");
    /// The VFS's cache of names, and its core.
    pub const names = @import("kernel/names.zig");
    pub const names_core = @import("kernel/names_core.zig");
    /// The system calls' permission checks.
    pub const permission = @import("kernel/permission.zig");
    pub const tty = @import("kernel/tty.zig");
    pub const clock = @import("kernel/clock.zig");
    pub const calendar = @import("kernel/calendar.zig");
    pub const console = @import("kernel/console.zig");
    pub const elf = @import("kernel/elf.zig");
    pub const elf_image = @import("kernel/elf_image.zig");
    pub const heap = @import("kernel/heap.zig");
    pub const procfs = @import("kernel/procfs.zig");
    pub const kstack = @import("kernel/kstack.zig");
    pub const stack_probe = @import("kernel/stack_probe.zig");
    pub const pmm = @import("kernel/pmm.zig");
    pub const process = @import("kernel/process.zig");
    pub const signal = @import("kernel/signal.zig");
    pub const random = @import("kernel/random.zig");
    pub const flock = @import("kernel/flock.zig");
    pub const stats = @import("kernel/stats.zig");
    pub const profile = @import("kernel/profile.zig");
    pub const vdso = @import("kernel/vdso.zig");
    pub const user_memory = @import("kernel/user_memory.zig");
    pub const memfd = @import("kernel/memfd.zig");
    pub const sync_file = @import("kernel/sync_file.zig");
    pub const fifo = @import("kernel/fifo.zig");
    pub const reclock = @import("kernel/reclock.zig");
    pub const inotify = @import("kernel/inotify.zig");
    pub const timerfd = @import("kernel/timerfd.zig");
    pub const posix_timer = @import("kernel/posix_timer.zig");
    pub const pcidev = @import("kernel/pcidev.zig");
    pub const pcisys = @import("kernel/pcisys.zig");
    pub const pcinet = @import("kernel/pcinet.zig");
    pub const pcblock = @import("kernel/pcblock.zig");
    pub const pcinput = @import("kernel/pcinput.zig");
    pub const pcgpu = @import("kernel/pcgpu.zig");
    pub const pcnode = @import("kernel/pcnode.zig");
    pub const pcradio = @import("kernel/pcradio.zig");
    pub const driver_programs = @import("kernel/driver_programs.zig");
    pub const shm = @import("kernel/shm.zig");
    pub const readiness = @import("kernel/readiness.zig");
    pub const io = @import("kernel/io.zig");
    pub const pipe = @import("kernel/pipe.zig");
    /// The network: devices, the protocol stack, TCP and the rest.
    pub const net = struct {
        pub const netdev = @import("kernel/net/netdev.zig");
        pub const stack = @import("kernel/net/stack.zig");
        pub const packet = @import("kernel/net/packet.zig");
        pub const links = @import("kernel/net/links.zig");
    };
    pub const netlink = @import("kernel/netlink.zig");
    pub const wireless = @import("kernel/wireless.zig");
    pub const wlan = @import("kernel/wlan.zig");
    pub const hwsim = @import("kernel/net/hwsim.zig");
    pub const packet_socket = @import("kernel/packet_socket.zig");
    pub const wifi = @import("wifi");
    pub const random_core = @import("kernel/random_core.zig");
    pub const syscall = @import("kernel/syscall.zig");
    pub const thread = @import("kernel/thread.zig");
    pub const timer = @import("kernel/timer.zig");
    pub const uaccess = @import("kernel/uaccess.zig");
    pub const user_range = @import("kernel/user_range.zig");
    pub const vfs = @import("kernel/vfs.zig");
    pub const view = @import("kernel/view.zig");
    pub const profiles = @import("kernel/profiles.zig");
    pub const profile_table = @import("kernel/profile_table.zig");
    /// The display through Linux's DRM uAPI (`/dev/dri/card0`).
    pub const drm = @import("kernel/drm/drm.zig");
    pub const drm_served = @import("kernel/drm/served.zig");

    /// Locks, wait queues and the timer queue.
    pub const sync = struct {
        pub const mutex = @import("kernel/sync/mutex.zig");
        pub const lock_order = @import("kernel/sync/lock_order.zig");
        pub const raw_spinlock = @import("kernel/sync/raw_spinlock.zig");
        pub const rwlock = @import("kernel/sync/rwlock.zig");
        pub const spinlock = @import("kernel/sync/spinlock.zig");
        pub const timer_queue = @import("kernel/sync/timer_queue.zig");
        pub const wait_queue = @import("kernel/sync/wait_queue.zig");
    };

    /// Debugging aids: assertions, backtraces, symbol lookup and log formatting.
    pub const debug = struct {
        pub const assert = @import("kernel/debug/assert.zig");
        pub const backtrace = @import("kernel/debug/backtrace.zig");
        pub const log_format = @import("kernel/debug/log_format.zig");
        pub const panic = @import("kernel/debug/panic.zig");
        pub const symbols = @import("kernel/debug/symbols.zig");
    };

    /// Filesystem implementations.
    pub const fs = struct {
        pub const tarfs = @import("kernel/fs/tarfs.zig");
        pub const tmpfs = @import("kernel/fs/tmpfs.zig");
        /// `/dev` and `/dev/pts`: device nodes (`devices.zig`).
        pub const devtmpfs = @import("kernel/fs/devtmpfs.zig");
        pub const devpts = @import("kernel/fs/devpts.zig");
        /// `/proc`, `/sys` and `/sys/fs/cgroup` (`procfs.zig`).
        pub const proc = @import("kernel/fs/proc.zig");
        pub const sysfs = @import("kernel/fs/sysfs.zig");
        /// A filesystem laid over others (`overlay.zig`): the system's
        /// writable state over its image.
        pub const overlay = @import("kernel/fs/overlay.zig");
        /// The image and the state on a disk, by the command line.
        pub const sysdisk = @import("kernel/fs/sysdisk.zig");
        /// FAT32 volumes, read (`fat32.zig`) and mounted (`fatfs.zig`).
        pub const fat32 = @import("kernel/fs/fat32.zig");
        pub const fatfs = @import("kernel/fs/fatfs.zig");
        /// EROFS volumes, read (`erofs.zig`) and mounted (`erofsfs.zig`).
        pub const erofs = @import("kernel/fs/erofs.zig");
        pub const erofsfs = @import("kernel/fs/erofsfs.zig");
        /// myfs volumes mounted in the VFS (`myfsfs.zig`; myfs itself is
        /// the module `myfs`).
        pub const myfsfs = @import("kernel/fs/myfsfs.zig");
        /// What the filesystems on block devices share once mounted.
        pub const blockfs = @import("kernel/fs/blockfs.zig");
    };

    /// Input devices as Linux's evdev makes them (`/dev/input/event<n>`).
    pub const input = struct {
        pub const evdev = @import("kernel/input/evdev.zig");
    };
};

// Short names used in this file.
const limine = boot.limine;
const serial = drivers.serial;
const console = kernel.console;
const gdt = arch.x86_64.gdt;
const idt = arch.x86_64.idt;
const pmm = kernel.pmm;
const vmm = arch.x86_64.vmm;
const heap = kernel.heap;
const kstack = kernel.kstack;
const acpi = firmware.acpi;
const apic = arch.x86_64.apic;
const cpu = arch.x86_64.cpu;
const hpet = drivers.hpet;
const pm_timer = drivers.pm_timer;
const keyboard = drivers.ps2_keyboard;
const thread = kernel.thread;
const context = arch.x86_64.context;
const syscall = kernel.syscall;
const process = kernel.process;
const vfs = kernel.vfs;
const tarfs = kernel.fs.tarfs;
const tmpfs = kernel.fs.tmpfs;
const pci = drivers.pci;
const driver_impl = @import("kernel/driver_impl.zig");
const assert = kernel.debug.assert;
const backtrace = kernel.debug.backtrace;
const log_format = kernel.debug.log_format;
const log = std.log.scoped(.boot);

/// Route `std.log` through `logFn`, at the level chosen with `-Dlog-level`.
pub const std_options: std.Options = .{
    .log_level = @field(std.log.Level, @tagName(build_options.log_level)),
    .logFn = logFn,
};

/// Limine request for boot modules (the initrd).
export var module_request linksection(".limine_requests") = limine.ModuleRequest{};
/// Limine base revision tag: the protocol revision (3) this kernel expects.
export var limine_base_revision linksection(".limine_requests") = [3]u64{ 0xf9562b2d5c95a6c8, 0x6a7b384944536bdc, 3 };
/// Limine request for the framebuffer used by the console.
export var fb_request linksection(".limine_requests") = limine.FramebufferRequest{};
/// Limine request for the physical memory map.
export var memmap_request linksection(".limine_requests") = limine.MemmapRequest{};
/// Limine request for the higher-half direct map offset.
export var hhdm_request linksection(".limine_requests") = limine.HhdmRequest{};
/// Limine request for the kernel's physical and virtual load address.
export var kaddr_request linksection(".limine_requests") = limine.KernelAddressRequest{};
/// Limine request for the ACPI RSDP address.
export var rsdp_request linksection(".limine_requests") = limine.RsdpRequest{};
/// Limine request to start the other CPUs and park them (`arch/x86_64/smp.zig`).
export var mp_request linksection(".limine_requests") = limine.MpRequest{};
/// Limine request for the kernel's own ELF file, used to symbolize backtraces.
export var exec_file_request linksection(".limine_requests") = limine.ExecutableFileRequest{};

/// Kernel panic handler, used for `@panic` and safety checks anywhere in the kernel.
/// Messages are formatted in a small buffer (`kernel/debug/panic.zig`), not
/// the 4 KiB one of `std.debug.FullPanic`, to keep stack frames small.
pub const panic = kernel.debug.panic.Handler(kernelPanic);

/// Return the contents of the first boot module whose path ends with `name`,
/// or null if there is none. Panics if Limine did not answer the module request.
fn findModule(name: []const u8) ?[]const u8 {
    const mods = response(&module_request);
    for (mods.modules[0..mods.module_count]) |m| {
        if (std.mem.endsWith(u8, std.mem.span(m.path), name))
            return @as([*]const u8, @ptrFromInt(m.address))[0..m.size];
    }
    return null;
}

/// Ask for the network address with DHCP, on a thread of its own at boot
/// (it waits for the server), and say what came of it.
fn netConfigure() void {
    const stack = kernel.net.stack;
    const log_net = std.log.scoped(.net);
    var line: [112]u8 = undefined;
    // The address is asked for, and then the lease is kept: renewed at its
    // half, from anyone at seven eighths, asked for again when it runs
    // out, renewed at once when the link comes back. With no answer it is
    // asked for again and again, at growing waits (`stack.keepAddress`).
    // The thread sleeps in between (a minute at most, in case the clock
    // was set meanwhile; woken when the link comes back).
    var keeper: stack.Keeper = .{};
    var said_none = false;
    while (true) {
        switch (stack.keepAddress(&keeper, 4000)) {
            .waited => {},
            .address => {
                log_net.info("{s} (from DHCP)", .{stack.describe(&line)});
                said_none = false;
            },
            .no_answer => {
                // (Said once, not at every ask.)
                if (!said_none) log_net.info("no DHCP server answered: no address (the loopback one works); asking again now and then", .{});
                said_none = true;
            },
            .lease => |event| switch (event) {
                .nothing, .no_answer, .renewed => {},
                .refused, .expired => |why| log_net.info("the lease was {s}: {s}", .{
                    @tagName(why),
                    if (stack.card.address != 0) stack.describe(&line) else "no address",
                }),
            },
            .no_card => break,
        }
    }
    kernel.thread.exit();
}

/// Timer interrupt handler, on every CPU: it runs the CPU's timers that
/// are due, and at the CPU's tick lets the scheduler preempt its current
/// thread when the time slice is used up.
fn onTick(f: *idt.Frame) void {
    kernel.profile.sample(f.rip, f.cs & 3 == 3);
    thread.sampleCpuTime(f.cs & 3 == 3); // user or system time, and the CPU-time timers
    if (comptime build_options.is_test) watchdog(f);
    const is_tick = kernel.timer.tick(); // first: a thread a timer wakes can run right away
    kernel.timer.arm(.running); // one-shot: the next one (before a switch, which may idle)
    thread.tick(is_tick);
}

/// In the test kernel: when the test case running now must be done by
/// (`kernel.clock.nanos`), or 0 for no limit. Set by the test runner.
pub var test_deadline: std.atomic.Value(u64) = .init(0);

/// A test case that hangs is reported as a panic, from whichever CPU's
/// timer sees it first, so that the report shows where every CPU was
/// (`otherCpusReport`) instead of the run just timing out; and where this
/// CPU was when its timer came, every kernel thread, and TCP's table
/// (`hangReport`).
fn watchdog(f: *const idt.Frame) void {
    const deadline = test_deadline.load(.monotonic);
    if (deadline == 0 or kernel.clock.nanos() < deadline) return;
    if (test_deadline.cmpxchgStrong(deadline, 0, .acq_rel, .monotonic) != null) return; // another CPU saw it
    watchdog_at = .{ .rip = f.rip, .rbp = f.rbp, .user = f.cs & 3 == 3 };
    @panic("test watchdog: the test case has not finished in time (it hangs)");
}

/// Where the CPU whose timer saw a hang was (`watchdog`), for the report.
var watchdog_at: ?struct { rip: u64, rbp: u64, user: bool } = null;

/// The rest of the report of a test case that hangs: what the timer
/// interrupted on this CPU (a thread that loops is caught in its loop),
/// every kernel thread and where it waits, and TCP's table.
fn hangReport() void {
    const at = watchdog_at orelse return;
    if (at.user) {
        print("this CPU was running a program (at 0x{x})\n", .{at.rip});
    } else {
        print("this CPU was at:\n", .{});
        backtrace.print(.{ .pc = at.rip }, at.rbp);
    }
    kernel.thread.dumpForPanic(print);
    kernel.net.stack.dumpForPanic(print);
}

/// Return the response pointer of the Limine request `req`, panicking if the
/// bootloader did not answer it. The field is read through a volatile pointer
/// because the bootloader writes it behind the compiler's back.
fn response(req: anytype) @typeInfo(@TypeOf(req.response)).optional.child {
    const v: *volatile @TypeOf(req.*) = req;
    return v.response orelse @panic("Limine request not answered");
}

/// The first program, MyOS's `init`: at a path of MyOS's own that no
/// package of Debian's has, so that a tree laid over the image (an `init`
/// of Debian's at `/usr/sbin/init`, which `/sbin/init` is) cannot change
/// what the machine starts. `/sbin/init` is a name for it in the image
/// (`scripts/build.sh`), for anything that names it; the kernel does not
/// go through it.
pub const init_path = "/usr/lib/myos/init";

/// The initrd image. Public so tests can mount other archives and restore it.
pub var initrd_image: []const u8 = &.{};

/// Set while a panic is being reported, so a panic inside the panic handler
/// (e.g. while printing the backtrace) halts instead of recursing.
var panicking = false;

/// Protects the serial port and the framebuffer console, so that messages
/// come out whole. Innermost in the lock order: anything may print.
var console_lock: kernel.sync.spinlock.SpinLock = .{ .rank = .console };
/// Set by a CPU that is going down (`seizeConsole`); never cleared.
var console_seized = false;

/// Make this CPU's output go out without waiting for the console lock, and
/// stop the lock-order checks. For a CPU that reports a panic or a kernel
/// fault and then halts: it may be the one holding the console lock, or
/// whichever lock the fault happened under, and its report matters more
/// than a tidy log. Interrupts must be off.
///
/// The other CPUs are halted first, so nothing else runs or prints while
/// this one reports. If another CPU got there first, this one is among
/// those it halts: it stops here and reports nothing.
pub fn seizeConsole() void {
    if (!arch.x86_64.ipi.stopOthers()) arch.x86_64.ipi.haltIfStopped();
    console_seized = true;
    console.takeForPanic(); // the report goes over whatever DRM showed
    kernel.sync.spinlock.stopChecking();
}

/// The stack a crash report is printed on: after `seizeConsole` only one
/// CPU reports, so one stack is enough, and the CPU may be on a small
/// emergency stack (`gdt.IST_STACK_SIZE`) or a broken one. Formatting and
/// symbolizing take about 4 KiB in a Debug build.
var crash_stack: [8 * 1024]u8 align(16) = undefined;
var crash_job: *const fn () noreturn = undefined;

/// After `seizeConsole`: carry on with `job` on the crash stack. Whatever
/// it needs from the stack it leaves is to be copied out first.
pub fn onCrashStack(job: *const fn () noreturn) noreturn {
    crash_job = job;
    arch.x86_64.context.runOnStack(@intFromPtr(&crash_stack) + crash_stack.len, &crashEntry);
}

fn crashEntry() callconv(.c) noreturn {
    crash_job();
}

var panic_msg: []const u8 = "";
var panic_ret: usize = 0;
var panic_rbp: usize = 0;

/// Panic handler behind `panic`: print the message and a symbolized
/// backtrace, then halt. In the test kernel, report failure and exit QEMU.
fn kernelPanic(msg: []const u8, ret_addr: ?usize) noreturn {
    _ = cpu.saveAndDisableInterrupts();
    seizeConsole();
    if (panicking) {
        serial.puts("PANIC while panicking\n");
        halt();
    }
    panicking = true;
    panic_msg = msg;
    panic_ret = ret_addr orelse @returnAddress();
    panic_rbp = @frameAddress();
    onCrashStack(&panicReport);
}

/// For a panic: where each other CPU was when it was stopped. A lock held
/// for ever, or a request never answered, is most often another CPU's doing.
fn otherCpusReport() void {
    const percpu = arch.x86_64.percpu;
    const me = if (percpu.currentIfReady()) |c| c.id else return;
    print("this CPU ({d}): {d} timer interrupts\n", .{ me, percpu.get(me).ticks });
    for (0..percpu.count()) |i| {
        if (i == me) continue;
        const at = arch.x86_64.ipi.stoppedAt(i);
        print("CPU {d}: {d} timer interrupts; interrupts {s}; APIC in service 0x{x}, requested 0x{x} (vectors 32-63), timer LVT 0x{x} count {d}, TPR 0x{x}\n", .{
            i, percpu.get(i).ticks, if (at.rflags & (1 << 9) != 0) "on" else "off", at.isr1, at.irr1, at.lvt_timer, at.timer_count, at.tpr,
        });
        if (!at.known) {
            print("CPU {d}: stopped without saying where it was\n", .{i});
        } else if (at.user) {
            print("CPU {d}: was running a program (at 0x{x})\n", .{ i, at.rip });
        } else {
            print("CPU {d} was at:\n", .{i});
            backtrace.print(.{ .pc = at.rip }, at.rbp);
        }
    }
}

fn panicReport() noreturn {
    // On a line of its own: another CPU may have been stopped in the
    // middle of one.
    serial.freshLine();
    print("PANIC: {s}\n", .{panic_msg});
    backtrace.print(.{ .return_address = panic_ret }, panic_rbp);
    otherCpusReport();
    kernel.timer.dumpForPanic(print);
    print("processes:\n", .{});
    kernel.process.dumpForPanic(print);
    if (comptime build_options.is_test) hangReport();
    if (comptime build_options.is_test) serial.puts("MYOS_TEST_FAIL\n");
    halt();
}

/// Format `args` with `fmt` and write the result to the serial port and, once
/// it is initialized, the framebuffer console, as one piece. Output longer
/// than 512 bytes is replaced by `<print overflow>`. Other modules call this
/// as `root.print`.
pub fn print(comptime fmt: []const u8, args: anytype) void {
    // Formatted a little at a time, under the console lock so the message
    // comes out whole: a crash report prints on an emergency stack, and a
    // buffer for the whole line took a good part of it.
    var buf: [96]u8 = undefined;
    var w: std.Io.Writer = .{ .vtable = &.{ .drain = drainToConsole }, .buffer = &buf };
    if (console_seized) {
        w.print(fmt, args) catch {};
        w.flush() catch {};
        return;
    }
    const held = console_lock.acquire();
    defer console_lock.release(held);
    w.print(fmt, args) catch {};
    w.flush() catch {};
}

/// Where `print`'s writer sends what it formats: the console lock is held
/// (or the console seized).
fn drainToConsole(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    writeUnlocked(w.buffered());
    w.end = 0;
    var n: usize = 0;
    for (data[0 .. data.len - 1]) |d| {
        writeUnlocked(d);
        n += d.len;
    }
    const last = data[data.len - 1];
    for (0..splat) |_| writeUnlocked(last);
    return n + last.len * splat;
}

fn serialIrq(_: *idt.Frame) void {
    serial.irqHandler();
}

/// Take the console lock, for drawing on the screen apart from `print`
/// (tests). Give it back with `unlockConsole`.
pub fn lockConsole() kernel.sync.spinlock.SpinLock.Held {
    return console_lock.acquire();
}

pub fn unlockConsole(held: kernel.sync.spinlock.SpinLock.Held) void {
    console_lock.release(held);
}

/// Write `s` to the serial port and (once initialized) the console, under
/// the console lock so the whole message comes out in one piece.
pub fn write(s: []const u8) void {
    if (console_seized) return writeUnlocked(s);
    const held = console_lock.acquire();
    defer console_lock.release(held);
    writeUnlocked(s);
}

fn writeUnlocked(s: []const u8) void {
    serial.puts(s);
    if (!console.ready) return;
    for (s) |c| console.putc(c);
    console.flush();
}

/// `std.log` handler: format the message as `level(scope): message` and
/// write it like `print`. Messages above `-Dlog-level` are compiled out.
fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime fmt: []const u8,
    args: anytype,
) void {
    var buf: [512]u8 = undefined;
    write(log_format.format(&buf, level, scope, fmt, args));
}

/// Stop the CPU for good: disable interrupts and halt forever. In the test
/// kernel, exit QEMU with a failure status instead, so a halted test run
/// ends immediately rather than timing out.
pub fn halt() noreturn {
    firmware.power.halt();
}

/// The physical pages of the framebuffer `f`, which the bootloader gives
/// by its address in the direct map at offset `hhdm`.
fn framebufferRange(f: *const limine.Framebuffer, hhdm: u64) vmm.PhysRange {
    const virt = @intFromPtr(f.address);
    if (virt < hhdm) return .{};
    const start = (virt - hhdm) & ~@as(u64, 0xFFF);
    const end = (virt - hhdm + f.pitch * f.height + 0xFFF) & ~@as(u64, 0xFFF);
    return .{ .start = start, .end = end };
}

/// Kernel entry point, jumped to by Limine on the bootloader's stack.
///
/// Brings up the CPU tables, the console and memory management, then moves
/// to a guarded kernel stack and continues in `kmainOnStack`. Never returns.
export fn kmain() callconv(.c) noreturn {
    serial.init();
    gdt.init();
    arch.x86_64.percpu.init(); // after gdt.init: loading GS resets its base
    thread.init();
    idt.init();

    const fb = response(&fb_request);
    console.init(fb.framebuffers[0]);
    print("MyOS {s} booting\n", .{build_options.version});

    const mm = response(&memmap_request);
    const hhdm = response(&hhdm_request).offset;
    pmm.init(mm, hhdm);
    const fb_range = framebufferRange(fb.framebuffers[0], hhdm);
    vmm.init(mm, response(&kaddr_request), hhdm, fb_range);
    arch.x86_64.pat.logFramebuffer(fb_range.start, fb_range.end);
    kernel.drm.init(fb.framebuffers[0]); // the screen as a DRM device, now that it is mapped
    arch.x86_64.usercopy.init(); // SMEP/SMAP: from here on, user memory only through kernel.uaccess
    arch.x86_64.meltdown.init(); // refuses CPUs on which user programs can read kernel memory
    arch.x86_64.fpu.init(); // SSE/AVX for user code, and how their state is saved
    kernel.random.init(); // before anything that wants a secret: canaries, address randomization
    log.info("memory: {d} MiB free", .{pmm.free_pages * pmm.PAGE_SIZE / (1024 * 1024)});

    // The bootloader's stack has no guard page; leave it as early as possible.
    const stack = kstack.alloc() orelse @panic("no memory for the boot thread's stack");
    thread.adoptBootStack(stack);
    context.runOnStack(@intFromPtr(stack.ptr) + stack.len, &kmainOnStack);
}

/// Second half of boot, on the boot thread's own kernel stack.
///
/// Initializes the remaining subsystems (`initRest`), then either runs
/// the kernel test suite (test builds) or starts `/bin/sh` and blocks for
/// good. Never returns.
fn kmainOnStack() callconv(.c) noreturn {
    initRest();
    // The test kernel runs an integration-test scenario (tests/kernel/)
    // instead of the shell: on this stack, with nothing of boot under it
    // (`initRest` has returned), so that its cases have the room a
    // thread's stack has.
    if (comptime build_options.is_test) @import("kernel_tests").run();
    startUserSpace();
}

/// The subsystems in dependency order, the initrd mounted as the root
/// filesystem. A function of its own, not inlined: its locals are not on
/// the stack while the system (or the test suite) runs.
noinline fn initRest() void {
    const hhdm = response(&hhdm_request).offset;

    const exec_file: *volatile @TypeOf(exec_file_request) = &exec_file_request;
    if (exec_file.response) |r| {
        const f = r.executable_file;
        const elf_image = @as([*]const u8, @ptrFromInt(f.address))[0..f.size];
        if (backtrace.init(elf_image)) log.debug("kernel symbols loaded", .{}) else log.warn("kernel ELF has no symbol table", .{});
    } else log.warn("no kernel executable file from bootloader; backtraces will not be symbolized", .{});

    acpi.init(response(&rsdp_request).address, hhdm);
    apic.init();
    hpet.init();
    pm_timer.init(); // for the TSC's rate where there is no HPET
    kernel.clock.init(); // the TSC calibrated, the wall clock from the RTC
    kernel.vdso.init(); // the clock for programs, after the clock itself
    kernel.user_memory.init(); // region lists that hold memory objects
    kernel.stats.initCpu(); // the boot CPU's counters (the others make theirs as they come up)
    kernel.profile.initCpu();

    heap.startKeeper(); // the heap kept ahead of need from here on
    kernel.pagecache.init(); // before the disks: they may be read through it from now on
    initrd_image = findModule("initrd.tar") orelse @panic("no initrd.tar module");
    pci.scan();
    kernel.pcisys.init(); // every device in /sys/bus/pci
    // The machine's drivers: the PCI core calls each probe with the
    // devices found that it matches, so nothing here has to know which
    // drivers the machine has.
    const mp: *volatile @TypeOf(mp_request) = &mp_request;
    // The CPUs the bootloader found (they are started later), for the probes.
    const cpus: usize = if (mp.response) |r| @intCast(r.cpu_count) else 1;
    pci.bind(.{ .cpus = cpus }, &driver_impl.api);
    // The IOMMU's units, and the devices no driver here took that can be
    // handed to a process (`/dev/bus/pci`), their DMA held by the IOMMU.
    drivers.iommu.init();
    kernel.pcidev.init();
    // The driver programs of the initrd (`/usr/lib/myos/drivers`) and the
    // devices each matches among those, the network cards made the
    // kernel's before the stack takes its card; they run once `/dev` is
    // there (below).
    kernel.driver_programs.find(initrd_image);
    kernel.net.stack.start(); // card or no card: the loopback address
    // The interfaces beside the card that have DHCP (a Wi-Fi station's)
    // get their address from the kernel once their link is up. Not in
    // the test kernel: its cases and scenarios ask for it.
    if (comptime !build_options.is_test) kernel.net.stack.dhcp_on_links = true;
    if (kernel.net.netdev.first()) |dev0| {
        kernel.net.stack.init(dev0);
        // The address is asked for once threads run. Not in the test
        // kernel: its cases count threads and memory, and ask themselves.
        if (comptime !build_options.is_test) {
            _ = kernel.thread.spawn(netConfigure, null) catch log.warn("no thread to ask for a network address", .{});
        }
    }

    idt.register(apic.TIMER_VECTOR, onTick);
    apic.timerInit();
    log.info("APIC timer: {s} ({d} ticks/ms in count mode), running at {d} Hz", .{ @tagName(apic.timerMode()), apic.ticks_per_ms, kernel.timer.HZ });
    syscall.init();

    // The other CPUs, now that the boot CPU is set up the way each of them must be.
    arch.x86_64.ipi.init();
    arch.x86_64.smp.init(mp.response);
    kernel.clock.startWatch(); // the TSC watched against the HPET where Linux would watch it
    // Debian's first tree, if the boot loader brought it (`block/seed.zig`).
    if (findModule("seed.tar")) |s| kernel.block.seed.register(s);
    // What the machine was started with, for the installer, and the
    // system's image when the boot loader brought it (`block/bootfiles.zig`).
    if (exec_file.response) |r| kernel.block.bootfiles.register("boot-kernel", @as([*]const u8, @ptrFromInt(r.executable_file.address))[0..r.executable_file.size]);
    kernel.block.bootfiles.register("boot-initrd", initrd_image);
    if (findModule("system.erofs")) |s| kernel.block.bootfiles.register("boot-image", s);

    kernel.names.init(); // paths walked through the cache of names, from the first mount on
    kernel.permission.init(); // and each directory on the way searched by permission
    vfs.mountRoot(tarfs.init(initrd_image));
    // The image cannot be written to; /tmp can, and forgets at power-off.
    vfs.mount("/tmp", tmpfs.init()) catch unreachable; // the second mount
    // The device nodes (after the disks and the seed, which have theirs
    // there), and the pseudo-terminals' in them.
    vfs.mount("/dev", kernel.fs.devtmpfs.get()) catch unreachable;
    vfs.mount("/dev/pts", kernel.fs.devpts.get()) catch unreachable;
    mountShm();
    mountProcAndSys();

    // The terminal: keys from the keyboard and the serial line, what is
    // shown for them on the console.
    kernel.tty.init(write);
    serial.initInput(kernel.tty.input);
    idt.register(apic.IRQ_BASE + 4, serialIrq);
    apic.route(4, apic.IRQ_BASE + 4);
    // The drivers that are processes, each started with its device's node
    // and started again whenever it ends: among them USB's, whose
    // keyboards give the terminal its characters as the PS/2 keyboard does
    // (`kernel/pcinput.zig`).
    kernel.driver_programs.start();
}

/// POSIX shared memory's place, `/dev/shm`: a filesystem in memory of its
/// own, mode 1777, `nosuid` and `nodev` as Linux's distributions mount
/// it, there in every boot (with a userland laid over the root too, which
/// keeps the mounts made here) and in every view's table made from the
/// machine's. Not inlined, as `mountProcAndSys`.
noinline fn mountShm() void {
    vfs.mountWith("/dev/shm", tmpfs.initShm(), .{ .nosuid = true, .nodev = true }) catch unreachable;
}

/// What the kernel tells of the processes and the machine, mounted:
/// Linux's proc, sysfs and the one control group's cgroup2 (the sixth to
/// eighth of the ten mounts made at boot). Not inlined: each filesystem is a
/// value of some hundred bytes, which would be in `initRest`'s frame.
noinline fn mountProcAndSys() void {
    vfs.mount("/proc", kernel.fs.proc.get()) catch unreachable;
    vfs.mount("/sys", kernel.fs.sysfs.get()) catch unreachable;
    vfs.mount("/sys/fs/cgroup", kernel.fs.sysfs.getCgroup()) catch unreachable;
}

/// The kernel's command line, as the bootloader's configuration gives it
/// (`cmdline:` in limine.conf); "" if there is none.
pub fn commandLine() []const u8 {
    const exec_file: *volatile @TypeOf(exec_file_request) = &exec_file_request;
    const r = exec_file.response orelse return "";
    return std.mem.span(r.executable_file.string);
}

/// The most arguments init is given, its name included.
pub const INIT_ARGS_MAX = 16;

/// init's arguments: its name, then the words of the command line `line`
/// after `--` (as many as fit in `out`), each a slice of `line`.
pub fn initArgs(line: []const u8, out: *[INIT_ARGS_MAX][]const u8) []const []const u8 {
    out[0] = "init";
    var n: usize = 1;
    var words = std.mem.tokenizeScalar(u8, line, ' ');
    var after = false;
    while (words.next()) |w| {
        if (after) {
            if (n == out.len) break;
            out[n] = w;
            n += 1;
        } else if (std.mem.eql(u8, w, "--")) after = true;
    }
    return out[0..n];
}

/// The end of boot in a kernel that is not the test kernel: the first
/// program, then nothing more for the boot thread.
fn startUserSpace() noreturn {
    // The input devices whose drivers are processes given their event
    // devices first (a moment after their drivers start), so that the
    // first program finds every input device there.
    if (!kernel.driver_programs.waitInputs(3000)) log.warn("an input device's driver did not attach in 3 s", .{});
    // A virtio-gpu's driver made DRM's card of it, so that the first
    // program finds the display it will draw on.
    if (!kernel.driver_programs.waitDisplay(3000)) log.warn("the display's driver did not attach in 3 s", .{});
    drivers.ps2_mouse.init();
    keyboard.init();
    // The disks, whose drivers are processes: each attached and its
    // partitions read before the system's image is looked for on them
    // (up to 10 s: a controller's CAP.TO can be several seconds).
    if (!kernel.driver_programs.waitDisks(10_000)) log.warn("a disk's driver did not attach in 10 s: going on without it", .{});
    // The system's image and state, if the command line names them.
    kernel.fs.sysdisk.useAtBoot(commandLine());
    // The first program, which starts the shell and adopts orphans. It
    // keeps its reference for as long as the kernel runs. Its arguments
    // are the words after `--` on the command line, as Linux gives init
    // them (`seed`, on an image that asks for Debian's tree to be
    // unpacked: `app/bin/init.zig`).
    var argv: [INIT_ARGS_MAX][]const u8 = undefined;
    if (process.spawnPath(init_path, .{ .argv = initArgs(commandLine(), &argv) })) |init| {
        process.setInit(init);
    } else |e| log.err("failed to start " ++ init_path ++ ": {s}", .{@errorName(e)});
    print("Boot complete.\n", .{});
    if (thread.recordStackUsage()) |bytes| log.debug("boot used {d} of {d} bytes of kernel stack", .{ bytes, kstack.STACK_SIZE });
    // The boot thread has nothing left to do. It does not become an idle
    // thread that takes turns with the others: the scheduler has none.
    thread.retire();
}
