//! In-kernel integration tests, run inside QEMU by the test kernel.
//!
//! `kmain` calls `run` in the test kernel. The tests reach the kernel through
//! `@import("root")` (see `helpers.zig`), so they use the kernel's own module
//! instances. `run` picks the scenario the host asked for: the test cases
//! below, or a deliberate panic or fault. Results are logged to serial as
//! `[PASS]`/`[FAIL]` lines followed by `MYOS_TEST_PASS` or `MYOS_TEST_FAIL`,
//! then QEMU is exited.

const std = @import("std");
/// The longest a test case may take before it counts as hung (`watchdog`).
const WATCHDOG_NS: u64 = 90 * std.time.ns_per_s;
const root = @import("root");
const pmm = root.kernel.pmm;
const process = root.kernel.process;
const serial = root.drivers.serial;
const assert = root.kernel.debug.assert;
const panicFmt = root.kernel.debug.panic.panicFmt;

const qemu_exit = @import("qemu_exit");

const fw_cfg = @import("fw_cfg.zig");
const helpers = @import("helpers.zig");
const myfs_cases = @import("myfs_cases.zig");
const walk_cases = @import("walk_cases.zig");
const image_cases = @import("image_cases.zig");
const fat_cases = @import("fat_cases.zig");
const crash_record = @import("crash_record.zig");
const fb_cases = @import("fb_cases.zig");
const input_cases = @import("input_cases.zig");
const drm_cases = @import("drm_cases.zig");
const wifi_cases = @import("wifi_cases.zig");
const link_cases = @import("link_cases.zig");
const iommu_cases = @import("iommu_cases.zig");
const pcblock_cases = @import("pcblock_cases.zig");
const pcnode_cases = @import("pcnode_cases.zig");
const drmnode_cases = @import("drmnode_cases.zig");
const pcradio_cases = @import("pcradio_cases.zig");
const nvme_proc_cases = @import("nvme_proc_cases.zig");

const log = std.log.scoped(.tests);

/// x86-64 page-table entry bits, for checking `ElfProbe.pte`.
const PTE_PRESENT: u64 = 1 << 0;
const PTE_WRITABLE: u64 = 1 << 1;
const PTE_USER: u64 = 1 << 2;
const PTE_NX: u64 = 1 << 63;

const TestError = error{ Failed, OutOfMemory };

/// Turn a boolean condition into `error.Failed`.
fn check(ok: bool) TestError!void {
    if (!ok) return error.Failed;
}

/// Allocating a page returns an aligned, non-zero, usable page, taken from
/// the allocator. Counted as the pages this CPU took (`pmm.takenHere`),
/// with interrupts off: the free count is every CPU's, and the heap's
/// keeper or a thread being freed on another CPU moves it meanwhile.
fn pageAccounting() TestError!void {
    const irq = helpers.interruptsOff();
    defer helpers.interruptsBack(irq);
    const before = pmm.takenHere();
    const page = pmm.alloc() orelse
        return error.OutOfMemory;

    try check(page != 0 and page % 4096 == 0);
    try check(pmm.takenHere() == before +% 1 and pmm.isAllocated(page));
    try check(helpers.pageRw(page));
    pmm.free(page);
    try check(pmm.takenHere() == before and !pmm.isAllocated(page));
}

/// Consecutive allocations return distinct pages and are all accounted for
/// (as `pageAccounting` counts them).
fn multiplePages() TestError!void {
    const irq = helpers.interruptsOff();
    defer helpers.interruptsBack(irq);
    const before = pmm.takenHere();

    var pages: [8]u64 = undefined;
    var used: usize = 0;

    defer {
        for (pages[0..used]) |page| {
            pmm.free(page);
        }
    }

    while (used < pages.len) {
        const p = pmm.alloc() orelse
            return error.OutOfMemory;

        for (pages[0..used]) |other| {
            try check(p != other);
        }

        try check(p != 0 and p % 4096 == 0);
        pages[used] = p;
        used += 1;
    }

    try check(pmm.takenHere() == before +% pages.len);
}

/// Frees of addresses that are not allocated pages are refused and change nothing.
fn pmmBadFrees() TestError!void {
    const failed = helpers.pmmRejectsBadFrees();
    if (failed != 0) report("PMM free check", failed);
    try check(failed == 0);
    try check(pmm.consistent());
}

/// The allocator's critical sections keep other threads out, shown by
/// holding a thread inside one for longer than a time slice.
fn pmmLock() TestError!void {
    const failed = helpers.pmmLockHolds();
    if (failed != 0) report("PMM lock check", failed);
    try check(failed == 0);
}

/// Mapping over an existing mapping is an error, for both page sizes.
fn vmmMapConflicts() TestError!void {
    const failed = helpers.vmmMapConflicts();
    if (failed != 0) report("map conflict check", failed);
    try check(failed == 0);
}

/// Unmapping removes the translation and frees page tables that became empty.
fn vmmUnmap() TestError!void {
    const failed = helpers.vmmUnmap();
    if (failed != 0) report("unmap check", failed);
    try check(failed == 0);
}

/// An unmapped or remapped page is never reached through a stale TLB entry.
fn vmmTlbFlush() TestError!void {
    const failed = helpers.vmmTlbFlush();
    if (failed != 0) report("TLB check", failed);
    try check(failed == 0);
}

/// With physical memory used up, every allocation fails with an error,
/// half-built page tables are taken down again, and nothing is lost.
fn memoryExhaustion() TestError!void {
    const failed = helpers.memoryExhaustion();
    if (failed != 0) report("memory exhaustion check", failed);
    try check(failed == 0);
    try expectProgram("/test/hello"); // the kernel is fine afterwards
}

/// True if `e` is `error.TooLarge`.
fn tooLarge(e: ?anyerror) bool {
    return if (e) |err| err == error.TooLarge else false;
}

/// Starting a process fails cleanly at every single allocation it makes,
/// and so do allocating a kernel stack and growing the heap.
fn spawnAllocationFailures() TestError!void {
    try expectProgram("/test/hello"); // warm up: the heap may grow
    var failures: usize = 0;
    const failed = helpers.spawnAllocationFailures(&failures);
    if (failed != 0) {
        report("allocation failure check", failed);
        report("after failing allocation number", failures);
    }
    try check(failed == 0);
    try check(pmm.consistent());
    const stack_failed = helpers.kstackAllocationFailures();
    if (stack_failed != 0) report("kernel stack allocation failure check", stack_failed);
    try check(stack_failed == 0);
    const heap_failed = helpers.heapGrowthFailures();
    if (heap_failed != 0) report("heap growth failure check", heap_failed);
    try check(heap_failed == 0);
}

/// Per-process limits: a program larger than its memory limit is not
/// started, descriptors stop at the limit, and a chain of processes stops
/// at the descendant limit; in each case with an error, not a crash, and
/// with nothing left behind.
fn processLimits() TestError!void {
    try expectProgram("/test/hello"); // warm up: the heap may grow
    const before = helpers.footprint();

    // Memory: 4 pages are the stack alone, so no program fits; with room
    // for one page of program, a real one still does not.
    try check(tooLarge(helpers.spawnError("/test/hello", .{ .max_pages = 4 })));
    try check(tooLarge(helpers.spawnError("/test/hello", .{ .max_pages = 0 })));
    try check(tooLarge(helpers.spawnError("/test/hello", .{ .max_pages = 5 })));
    try check(helpers.runProgramLimited("/test/hello", .{ .max_pages = 4096 }) == 0);
    // The charge is everything the process takes: program, stack, page
    // tables and kernel stack. It is what the allocator really handed out,
    // and the limit is exact: that many pages are enough, one less is not.
    // (With the stack at a fixed address: at a random one it sometimes
    // crosses into another page table, which is one page more.)
    helpers.randomize_layout = false;
    defer helpers.randomize_layout = true;
    const charged = helpers.chargedPages("/test/hello") orelse return error.Failed;
    try check(charged > 4 + 4 + 7); // more than the two stacks and the smallest set of page tables
    try check(helpers.runProgramLimited("/test/hello", .{ .max_pages = charged }) == 0);
    try check(tooLarge(helpers.spawnError("/test/hello", .{ .max_pages = charged - 1 })));
    // Too little even for the stacks: refused before anything is allocated.
    try check(tooLarge(helpers.spawnError("/test/hello", .{ .max_pages = 8 })));

    // Open files: as many as the limit says less the three that are open
    // already, none at 3; by default more than a hundred, with a table
    // that grows as they are opened, up to 1024 and not one more.
    try check(helpers.runProgramLimited("/test/open_count", .{ .max_files = 16 }) == 13);
    try check(helpers.runProgram("/test/open_count") == 201);
    try check(helpers.runProgramArgs("/test/open_count", &.{ "open_count", "all" }, &.{}) == 0);
    try check(helpers.runProgramLimited("/test/open_count", .{ .max_files = 5 }) == 2);
    try check(helpers.runProgramLimited("/test/open_count", .{ .max_files = 3 }) == 0);
    try check(helpers.runProgramLimited("/test/open_count", .{ .max_files = 0 }) == 0);
    try check(helpers.runProgramLimited("/test/open_count", .{ .max_files = 100_000 }) == 201); // no more than the default for it
    try check(helpers.runProgramLimitedArgs("/test/open_count", &.{ "open_count", "all" }, .{ .max_files = 100_000 }) == 0);

    // Descendants: the chain stops exactly at the limit, with EAGAIN (100
    // plus the depth reached; see tests/user/recurse.zig).
    inline for (.{ 0, 1, 5, 12 }) |limit| {
        const code = helpers.runProgramLimited("/test/recurse", .{ .max_descendants = limit }) orelse return error.Failed;
        if (code != 100 + limit) report("/test/recurse exit status", code);
        try check(code == 100 + limit);
    }
    // The counts were given back: the same limit works again.
    try check(helpers.runProgramLimited("/test/recurse", .{ .max_descendants = 5 }) == 105);
    // A child that has exited no longer counts: eight in a row with a limit of one.
    try check(helpers.runProgramLimited("/test/run_many", .{ .max_descendants = 1 }) == 8);
    try check(helpers.runProgramLimited("/test/run_many", .{ .max_descendants = 0 }) == 0);

    helpers.quiesce(); // the processes that nobody waited for
    const after = helpers.footprint();
    try check(after.eql(before));
    try check(pmm.consistent());
}

/// A program that starts itself again and again until memory runs out gets
/// `ENOMEM` from `run`; every process in the chain exits normally, the
/// kernel keeps working and no memory is lost.
fn recursionUntilOutOfMemory() TestError!void {
    try expectProgram("/test/hello"); // warm up: the heap may grow
    const before = helpers.footprint();
    // Leave 4 MiB, so the chain is dozens of processes rather than thousands.
    if (helpers.drainMemory(1024) != 1024) return error.Failed;
    // Counted with what the heap and the kept stacks hold (`pagesBeside`):
    // the heap's keeper grows the heap from these pages while the chain
    // runs, and the chain's last stacks are kept for the next threads.
    const drained = helpers.pagesBeside();
    const code = helpers.runProgram("/test/recurse");
    helpers.quiesce(); // the chain's last threads
    const low_water = helpers.pagesBeside();
    helpers.releaseDrained();
    const status = code orelse return error.Failed;
    // 200 + depth: stopped by ENOMEM, at least a few processes deep.
    if (status < 203 or status > 290) report("/test/recurse exit status", status);
    try check(status >= 203 and status <= 290);
    if (low_water != drained) report("pages not back after the chain:", drained -% low_water);
    try check(low_water == drained); // every process of the chain is gone again
    const after = helpers.footprint();
    if (!after.eql(before)) report("pages lost:", before.pages -% after.pages);
    try check(after.eql(before));
    try check(pmm.consistent());
    try expectProgram("/test/hello");
}

/// Run `checks` and report the number of the first one that failed.
fn expectChecks(comptime what: []const u8, failed: u32) TestError!void {
    if (failed != 0) report(what ++ " check", failed);
    try check(failed == 0);
}

/// Spinlocks turn interrupts off and restore them, nest, and exclude.
fn spinlocks() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("spinlock", helpers.spinlockChecks());
}

/// What the locking model promises, as far as one CPU can show it.
fn lockingModel() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("locking model", helpers.lockingModelChecks());
}

/// Several waiters on one queue, woken in order; conditions rechecked;
/// wake-ups with nobody waiting are not kept; waits with a timeout.
fn waitQueues() TestError!void {
    try expectChecks("wait queue", helpers.waitQueueChecks());
}

/// Timers fire on their tick, in order; cancelling; sleeping.
fn idleWithPreemptRequest() TestError!void {
    try expectChecks("idle with a switch request", helpers.idleWithPreemptRequest());
}

/// flock waiters woken by their own file's locks only.
fn flockWakesOwnWaiters() TestError!void {
    try expectChecks("flock waiters", helpers.flockWakesOwnWaiters());
}

/// The network stack: a ping of the gateway.
fn networkPing() TestError!void {
    try networkCardsReady();
    try expectChecks("network ping", helpers.networkPing());
}

/// The card under a flood from the host: NAPI's budget, its interrupt off
/// and on again, other threads of its CPU running; a TCP stream whole.
fn networkRxFlood() TestError!void {
    try expectChecks("receive flood", helpers.networkRxFlood());
    try expectChecks("receive stream", helpers.networkRxStream());
    try check(helpers.networkTcpSettled());
}

/// The card's link down and up: the stack told, a datagram and a TCP
/// connection through it, the lease renewed.
fn networkLinkChange() TestError!void {
    try expectChecks("link change", helpers.networkLinkChange());
    try check(helpers.networkTcpSettled());
}

/// Every card whose driver is a process has it attached, its link up:
/// waited for, as the kernel starts the drivers as it boots.
fn networkCardsReady() TestError!void {
    if (!root.kernel.driver_programs.waitCards(10_000)) {
        root.print("  a card's driver did not attach with its link up in 10 s\n", .{});
        return error.Failed;
    }
}

/// A card whose driver is a process: the driver killed under a TCP
/// transfer, started again, the connection going on.
fn networkDriverRestart() TestError!void {
    try expectChecks("network card's driver started again", helpers.networkDriverRestart());
}

/// TCP with the host: out and back through an echo server, a refusal, a
/// connection from the host accepted and answered.
fn networkTcp() TestError!void {
    try networkCardsReady();
    try expectChecks("network TCP", helpers.networkTcp());
    try check(helpers.networkTcpSettled()); // nothing left open
}

/// SYN cookies: a flood of SYNs is answered with cookies past the limit
/// of half-open connections, nothing is kept for them, and a connection
/// still opens through a cookie.
fn tcpSynCookies() TestError!void {
    try expectChecks("SYN cookies", helpers.tcpSynCookies());
}

/// Connections made and closed: TIME-WAIT ended by a new SYN of the same
/// two ends, and given up oldest first when the table is full.
fn tcpTimeWait() TestError!void {
    try expectChecks("TIME-WAIT", helpers.tcpTimeWait());
}

/// TCP and UDP from several threads on every CPU at once, the lock
/// order checked all the while (a connection's lock, the stack's, a
/// loopback queue's): no two connections are ever locked together.
fn tcpConcurrency() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("TCP from every CPU", helpers.tcpConcurrency());
}

/// A connection to a port nobody listens on any more, from a port chosen
/// for it: refused, not connected to itself.
fn tcpNoSelfConnect() TestError!void {
    try expectChecks("TCP self-connect", helpers.tcpNoSelfConnect());
}

/// The connection table's hash: connections that share a bucket.
fn tcpHashChains() TestError!void {
    try expectChecks("TCP hash chains", helpers.tcpHashChains());
}

/// Which of the listeners that share a port a connection goes to, with
/// the key and the ends the same every time.
fn tcpSharedPortPick() TestError!void {
    try expectChecks("TCP shared port", helpers.tcpSharedPortPick());
    try check(helpers.networkTcpSettled());
}

/// A TCP connection follows its next hop: ARP's new answers, a gratuitous
/// ARP, an entry pushed out of the cache, a new gateway.
fn tcpNextHop() TestError!void {
    try expectChecks("TCP next hop", helpers.networkNextHop());
    try check(helpers.networkTcpSettled()); // nothing left open
}

/// Sockets from ring 3: TCP over the loopback address, between a program
/// and its child; then the same program through the card, to the host's
/// echo server (if the script started one).
fn socketsProgram() TestError!void {
    helpers.useQemuAddress(); // for the host part
    // TIME-WAIT is a minute: a connection closed here would be freed in
    // the middle of a later case, which counts memory. A moment, here.
    root.kernel.net.stack.tcp_config.time_wait = 200;
    root.kernel.net.stack.tcp_config.fin_timeout = 2000; // (and a peer that never ends its side)
    defer root.kernel.net.stack.tcp_config = .{};
    _ = helpers.runProgram("/test/sockets"); // warm up: the heap may grow
    if (!helpers.networkTcpSettled()) report("connections left after the first run", root.kernel.net.stack.tcpCount());
    try check(helpers.networkTcpSettled());
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/sockets") orelse return error.Failed;
    if (code != 0) report("/test/sockets failed check", code);
    try check(code == 0);
    var text: [16]u8 = undefined;
    if (helpers.tcpEchoPort(&text)) |port| {
        const status = helpers.runProgramArgs("/test/sockets", &.{ "sockets", port }, &.{}) orelse return error.Failed;
        if (status != 0) report("/test/sockets with the host failed check", status);
        try check(status == 0);
    }
    // Every connection closed and gone, its buffers with it.
    try check(helpers.networkTcpSettled());
    try expectFootprint(memory);
}

/// `/test/sockets` while TCP's thread is busy taking in loopback queues
/// (`helpers.socketsWhileTcpPoked`).
fn socketsTcpPoked() TestError!void {
    root.kernel.net.stack.tcp_config.time_wait = 200;
    root.kernel.net.stack.tcp_config.fin_timeout = 2000; // (and a peer that never ends its side)
    defer root.kernel.net.stack.tcp_config = .{};
    const code = helpers.socketsWhileTcpPoked(5);
    if (code != 0) report("/test/sockets with TCP's thread busy failed check", code);
    try check(code == 0);
    try check(helpers.networkTcpSettled());
}

/// `SO_REUSEPORT` from ring 3: listeners sharing a port, connections
/// spread over them and none lost when one closes; and a connection
/// shared by three processes, one closing it while the others wait in it.
fn reusePortProgram() TestError!void {
    // (TIME-WAIT shortened, as for `/test/sockets`.)
    root.kernel.net.stack.tcp_config.time_wait = 200;
    root.kernel.net.stack.tcp_config.fin_timeout = 2000; // (and a peer that never ends its side)
    defer root.kernel.net.stack.tcp_config = .{};
    _ = helpers.runProgram("/test/reuseport"); // warm up: the heap may grow
    try check(helpers.networkTcpSettled());
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/reuseport") orelse return error.Failed;
    if (code != 0) report("/test/reuseport failed check", code);
    try check(code == 0);
    try check(helpers.networkTcpSettled());
    try expectFootprint(memory);
}

/// A web server written in Go (`net/http`), unmodified, reached from the
/// host: the fixture listens on port 8080, tells the test's peer so over
/// a connection it makes itself, and the peer fetches two pages through
/// the port QEMU forwards (the script checks what it got).
fn goHttpServer() TestError!void {
    helpers.useQemuAddress();
    if (!helpers.haveFixtures(&.{"go-httpd-static"})) return;
    var text: [16]u8 = undefined;
    const port = helpers.tcpEchoPort(&text) orelse {
        root.print("  skipped: no peer on the host\n", .{});
        return;
    };
    root.kernel.net.stack.tcp_config.time_wait = 200; // as in `socketsProgram`
    root.kernel.net.stack.tcp_config.fin_timeout = 2000; // (and a peer that never ends its side)
    defer root.kernel.net.stack.tcp_config = .{};
    helpers.traceUnknownSyscalls(true); // anything it asks for that is missing shows in the log
    defer helpers.traceUnknownSyscalls(false);
    // Twice: the second time the heap has grown, and nothing may be left.
    _ = helpers.runProgramArgs("/fixtures/go-httpd-static", &.{ "httpd", port }, &.{});
    try check(helpers.networkTcpSettled());
    const memory = helpers.footprint();
    // (It first looks at the machine's interfaces: `net.Interfaces`, over
    // route netlink.)
    const code = helpers.runProgramArgs("/fixtures/go-httpd-static", &.{ "httpd", port }, &.{"INTERFACES=lo=127.0.0.1/8 eth0=10.0.2.15/24"}) orelse return error.Failed;
    if (code != 0) report("go httpd exit status", code);
    try check(code == 0);
    try check(helpers.networkTcpSettled());
    try expectFootprint(memory);
}

/// An ASP.NET Core API on Kestrel, unmodified, reached from the host.
/// As `goHttpServer`, with the .NET runtime:
/// the peer fetches `/api/hello/host` (JSON) and `/quit`.
fn aspNetServer() TestError!void {
    helpers.useQemuAddress();
    if (!helpers.haveFixtures(&.{"dotnet-webapi/webapi"})) return;
    if (!helpers.fileExists("/lib64/ld-linux-x86-64.so.2")) {
        root.print("  skipped: the image has no C library (scripts/fetch-sysroot.sh)\n", .{});
        return;
    }
    var text: [16]u8 = undefined;
    const port = helpers.tcpEchoPort(&text) orelse {
        root.print("  skipped: no peer on the host\n", .{});
        return;
    };
    root.kernel.net.stack.tcp_config.time_wait = 200; // as in `socketsProgram`
    root.kernel.net.stack.tcp_config.fin_timeout = 2000; // (and a peer that never ends its side)
    defer root.kernel.net.stack.tcp_config = .{};
    helpers.traceUnknownSyscalls(true);
    defer helpers.traceUnknownSyscalls(false);
    const path = "/fixtures/dotnet-webapi/webapi";
    const free_before = @atomicLoad(usize, &pmm.free_pages, .monotonic);
    @atomicStore(usize, &pmm.least_free, free_before, .monotonic);
    const code = helpers.runProgramArgs(path, &.{ path, port }, &.{ "TMPDIR=/tmp", "HOME=/tmp", "Logging__LogLevel__Default=Warning" }) orelse return error.Failed;
    // How near the machine came to having no memory: the largest program
    // of the tests, on the tests' small machine.
    root.print("  memory: {d} MiB free before, {d} MiB at the least\n", .{ free_before / 256, @atomicLoad(usize, &pmm.least_free, .monotonic) / 256 });
    if (code != 0) report("ASP.NET Core API exit status", code);
    try check(code == 0);
    try check(helpers.networkTcpSettled());
}

/// The network as a grant: a process narrows what of the network it may
/// use, and what is outside is refused, for it and its children.
fn networkGrant() TestError!void {
    helpers.useQemuAddress();
    root.kernel.net.stack.tcp_config.time_wait = 200; // as in `socketsProgram`
    root.kernel.net.stack.tcp_config.fin_timeout = 2000; // (and a peer that never ends its side)
    defer root.kernel.net.stack.tcp_config = .{};
    _ = helpers.runProgram("/test/netgrant"); // warm up: the heap may grow
    try check(helpers.networkTcpSettled());
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/netgrant") orelse return error.Failed;
    if (code != 0) report("/test/netgrant failed check", code);
    try check(code == 0);
    try check(helpers.networkTcpSettled());
    try expectFootprint(memory); // the grants went with their processes
}

/// Route netlink from ring 3 (`/test/netlink`): what `getifaddrs` and `ip`
/// ask, the errors, changes to the address and the default route that
/// sockets follow, and who may not make them. The machine is as it was
/// after, and the sockets' memory is given back.
fn netlinkProgram() TestError!void {
    helpers.useQemuAddress();
    const stack = root.kernel.net.stack;
    _ = helpers.runProgram("/test/netlink"); // warm up: the heap may grow
    helpers.useQemuAddress();
    try check(helpers.networkTcpSettled());
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/netlink") orelse return error.Failed;
    if (code != 0) report("/test/netlink failed check", code);
    const kept = stack.card.address == root.kernel.net.packet.ip(10, 0, 2, 15) and stack.card.gateway == root.kernel.net.packet.ip(10, 0, 2, 2);
    helpers.useQemuAddress();
    try check(code == 0);
    try check(kept);
    try check(helpers.networkTcpSettled());
    try expectFootprint(memory);
}

/// Wi-Fi's `nl80211` from ring 3 (`/test/nl80211`): the family through
/// the controller, the wiphy dump split, interfaces made and taken away,
/// a scan of the test's radio and what it found, errors with extended ack.
/// The radio comes before and goes after; the memory is given back.
fn nl80211Program() TestError!void {
    // (A warm-up first: the heap may grow.)
    const warm = wifi_cases.plugIn() orelse return error.Failed;
    _ = helpers.runProgram("/test/nl80211");
    try check(wifi_cases.unplug(warm));
    const memory = helpers.footprint();
    const scans = wifi_cases.scansMade();
    const idx = wifi_cases.plugIn() orelse return error.Failed;
    const code = helpers.runProgram("/test/nl80211") orelse return error.Failed;
    if (code != 0) report("/test/nl80211 failed check", code);
    const gone = wifi_cases.unplug(idx);
    try check(code == 0);
    try check(gone);
    try check(wifi_cases.scansMade() == scans + 1);
    try expectFootprint(memory);
}

/// Joining Wi-Fi networks from ring 3 (`/test/wifi_join`): the station
/// layer on the virtual radio pair's first radio (`wlan0`), the test's
/// access point on the second through `hwsim0`, in a process of its own.
/// WPA2 (PSK), WPA3 (SAE through a group turned down, hash-to-element
/// and an anti-clogging token; management frames protected: BIP, forged
/// and unprotected deauthentications, SA Query both ways), and WPA2 with
/// another passphrase, which the AP turns down. No frame lost on the
/// air; the memory is given back.
fn wifiJoinProgram() TestError!void {
    try check(interfaceNumbersOwn());
    // `eth0` with an address of its own while `wlan0` carries IP beside it.
    const set = helpers.cardAddressed();
    defer if (set) root.kernel.net.stack.setAddress(0, 0, 0);
    // (A warm-up first: the heap may grow, the air's threads start.)
    inline for (.{ "wpa2", "wpa3", "wrong" }) |m| _ = joinOnce(m);
    const memory = helpers.footprint();
    const lost = root.kernel.hwsim.stats.lost;
    inline for (.{ "wpa2", "wpa3", "wrong" }) |m| try check(joinOnce(m));
    try check(root.kernel.hwsim.stats.lost == lost);
    // The connections over wlan0 gone, none left waiting (TIME_WAIT).
    try check(helpers.networkTcpSettled());
    try expectFootprint(memory);
}

/// `wlan0` and `hwsim0` plugged and unplugged 48 times: each time each
/// has a number of its own, none another's, and no number is given
/// twice (two interfaces with one number take each other's frames).
fn interfaceNumbersOwn() bool {
    const kernel = root.kernel;
    var last: u32 = 0;
    for (0..48) |_| {
        const idx = kernel.wlan.plugVirtual() orelse return false;
        const wlan0 = kernel.wireless.firstInterface(idx);
        const ok = kernel.hwsim.plugMonitor(.{ 0x02, 0x00, 0x00, 0x00, 0x01, 0x00 }, 2412);
        const hwsim0 = kernel.hwsim.monitorIndex();
        if (ok) kernel.hwsim.unplugMonitor();
        _ = kernel.wlan.unplug();
        if (!ok or wlan0 == hwsim0 or wlan0 <= last or hwsim0 <= wlan0) {
            report("interface numbers: wlan0", wlan0);
            report("interface numbers: hwsim0", hwsim0);
            return false;
        }
        last = hwsim0;
    }
    return true;
}

/// The kernel's DHCP on an interface beside the card (`/test/wifi_join
/// kernel`): once the station's port opens, wlan0's keeper (a thread of
/// the stack's) gets its address from the AP's DHCP server, with a
/// default route of metric 600 behind eth0's; renews its short lease;
/// leaves an address set by hand alone and asks again when it is taken
/// away; gives the lease back as wlan0 is brought down; and ends with the
/// interface. eth0's own lease, from QEMU's server, is not touched. No
/// keeper is left, and the memory is given back.
fn wifiKernelDhcp() TestError!void {
    const stack = root.kernel.net.stack;
    _ = root.kernel.driver_programs.waitCards(10_000);
    try check(stack.configure(3000));
    defer stack.clearAddress();
    const card = stack.card_dhcp.lease orelse return error.Failed;
    const card_address = stack.card.address;
    stack.dhcp_on_links = true;
    defer stack.dhcp_on_links = false;
    // (A warm-up first: the heap may grow, the air's threads start.)
    _ = joinOnce("kernel");
    try check(keepersGone());
    const memory = helpers.footprint();
    try check(joinOnce("kernel"));
    try check(keepersGone());
    const now = stack.card_dhcp.lease orelse return error.Failed;
    try check(stack.card.address == card_address and now.start_ms == card.start_ms and now.server == card.server);
    try check(helpers.networkTcpSettled());
    try expectFootprint(memory);
}

/// Whether the keepers of the interfaces beside the card have all ended
/// (within two seconds of their interfaces going).
fn keepersGone() bool {
    var waited: usize = 0;
    while (root.kernel.net.stack.keepersRunning() != 0) : (waited += 1) {
        if (waited == 200) return false;
        root.kernel.timer.sleepMs(10);
    }
    return true;
}

/// One run of `/test/wifi_join` with `mode`: whether it passed.
fn joinOnce(comptime mode: []const u8) bool {
    const air = root.kernel.hwsim.stats;
    const packets = root.kernel.packet_socket.stats;
    const wiphy = root.kernel.wlan.plugVirtual() orelse return false;
    if (!root.kernel.hwsim.plugMonitor(.{ 0x02, 0x00, 0x00, 0x00, 0x01, 0x00 }, 2412)) {
        _ = root.kernel.wlan.unplug();
        return false;
    }
    const code = helpers.runProgramArgs("/test/wifi_join", &.{ "wifi_join", mode }, &.{});
    if (code == 26) joinScanReport(wiphy, air);
    // With WPA3, what the station layer did with the AP's frames: the
    // forged and the replayed broadcast deauthentications and the
    // unprotected one dropped, that one told; the AP's SA Query answered;
    // the deauthentication under BIP and the SA Query's answer taken.
    const pmf_ok = if (comptime std.mem.eql(u8, mode, "wpa3")) blk: {
        const c = root.kernel.wlan.counters() orelse break :blk false;
        break :blk c.rx_unprot_mgmt == 1 and c.sa_query_answered == 1 and c.rx_dropped == 3 and c.rx_protected_mgmt >= 3;
    } else true;
    if (code == 0 and !pmf_ok) report("/test/wifi_join " ++ mode ++ ": the station layer's counters of protected management frames", 0);
    if (code != 0) joinFailureReport(air, packets);
    root.kernel.hwsim.unplugMonitor();
    const gone = root.kernel.wlan.unplug();
    if (code != 0) report("/test/wifi_join " ++ mode ++ " failed check", code orelse 999);
    return code == 0 and pmf_ok and gone;
}

/// A join that failed: what the station layer counted (its drops and
/// the line of the last), the air in this run and its last frames, the
/// packet sockets' deliveries, and the kernel's DHCP keepers.
fn joinFailureReport(air: @TypeOf(root.kernel.hwsim.stats), packets: @TypeOf(root.kernel.packet_socket.stats)) void {
    const k = root.kernel;
    var buf: [400]u8 = undefined;
    if (k.wlan.counters()) |c| {
        serial.puts(std.fmt.bufPrint(&buf, "  wifi_join station: rx {d} tx {d}, data frames {d} ({d} passed over), dropped {d} (last at station.zig:{d}), protected management frames {d}, unprotected told {d}, SA Queries answered {d}\n", .{
            c.rx_packets, c.tx_packets, c.rx_data, c.rx_data_ignored, c.rx_dropped, c.last_drop_line, c.rx_protected_mgmt, c.rx_unprot_mgmt, c.sa_query_answered,
        }) catch "");
    }
    const a = k.hwsim.stats;
    serial.puts(std.fmt.bufPrint(&buf, "  wifi_join air: carried {d} (by the station {d}, by the AP {d}), heard {d}, not heard {d}, lost {d}; the last frames:\n", .{
        a.sent - air.sent, a.from[0] - air.from[0], a.from[1] - air.from[1], a.heard - air.heard, a.unheard - air.unheard, a.lost - air.lost,
    }) catch "");
    const text = struct {
        var lines: [root.kernel.hwsim.RECENT * 90]u8 = undefined;
    };
    serial.puts(k.hwsim.recentText(&text.lines));
    const p = k.packet_socket.stats;
    serial.puts(std.fmt.bufPrint(&buf, "  wifi_join packet sockets: frames {d}, wanted by none {d}, copies queued {d}, queue full {d}, no copy {d}; the last on interface {d}, type {x:0>4}\n", .{
        p.frames - packets.frames, p.unwanted - packets.unwanted, p.queued - packets.queued, p.full - packets.full, p.missed - packets.missed, p.last_index, p.last_ethertype,
    }) catch "");
    serial.puts(std.fmt.bufPrint(&buf, "  wifi_join DHCP: keepers running {d}, on links beside the card {}\n", .{ k.net.stack.keepersRunning(), k.net.stack.dhcp_on_links }) catch "");
}

/// The network not found by a scan: what the station's scans did, the
/// channel as the regulatory domain left it, and the air.
fn joinScanReport(wiphy: u32, before: @TypeOf(root.kernel.hwsim.stats)) void {
    const hwsim = root.kernel.hwsim;
    const a = hwsim.stats;
    var buf: [480]u8 = undefined;
    const s = root.kernel.wlan.scanStats() orelse return;
    const ch = root.kernel.wireless.channel(wiphy, 2412);
    serial.puts(std.fmt.bufPrint(&buf, "  wifi_join scans: {d} scans, {d} channels ({d} active, {d} passive, {d} passed over), {d} probes sent, {d} results, {d} refused, {d} heard late, {d} frames heard in all; 2412 MHz flags {x} power {d} (last {x}); radios on {d} and {d} MHz, the station's {s}listening; in this run the air carried {d} (by the station {d}, by the AP {d}), heard {d}, not heard {d}, lost {d}\n", .{
        s.scans,                              s.channels,                     s.active,     s.passive,        s.skipped,        s.probes,                                         s.results,            s.refused,                  s.late,                     s.heard,
        if (ch) |c| c.flags else 0xFFFF_FFFF, if (ch) |c| c.max_power else 0, s.last_flags, hwsim.channel(0), hwsim.channel(1), if (root.kernel.wlan.listening()) "" else "not ", a.sent - before.sent, a.from[0] - before.from[0], a.from[1] - before.from[1], a.heard - before.heard,
        a.unheard - before.unheard,           a.lost - before.lost,
    }) catch "  wifi_join scans: (no room)\n");
}

/// Packet sockets and an interface beside the stack's from ring 3
/// (`/test/packet`), on `test0`, which answers every frame sent through
/// it: the interface through `ioctl` and route netlink, brought up;
/// frames sent and taken by raw and datagram sockets. And IPv4's raw sockets of
/// protocol 255 and of ICMP over the loopback. The interface comes before and goes after; the memory is given back.
fn packetProgram() TestError!void {
    // (A warm-up first: the heap may grow.)
    try check(link_cases.plugIn());
    // (A second with its number: refused.)
    try check(!root.kernel.net.links.add(.{ .index = link_cases.index, .mac = @splat(0), .ctx = undefined, .send = undefined, .set_up = undefined }));
    _ = helpers.runProgram("/test/packet");
    _ = link_cases.unplug();
    const memory = helpers.footprint();
    const sent = link_cases.sent.load(.acquire);
    try check(link_cases.plugIn());
    const code = helpers.runProgram("/test/packet") orelse return error.Failed;
    if (code != 0) report("/test/packet failed check", code);
    const was_up = link_cases.unplug();
    try check(code == 0);
    try check(was_up);
    try check(link_cases.sent.load(.acquire) == sent + 3);
    try expectFootprint(memory);
}

/// The keepalive times and `listen`'s backlog from ring 3, and keepalive
/// itself against the host: a quiet connection is probed and stays; one
/// whose peer falls silent is given up after the probes it was told.
fn socketOptions() TestError!void {
    root.kernel.net.stack.tcp_config.time_wait = 200; // as in `socketsProgram`
    root.kernel.net.stack.tcp_config.fin_timeout = 2000; // (and a peer that never ends its side)
    defer root.kernel.net.stack.tcp_config = .{};
    _ = helpers.runProgram("/test/sockopts"); // warm up: the heap may grow
    try check(helpers.networkTcpSettled());
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/sockopts") orelse return error.Failed;
    if (code != 0) report("/test/sockopts failed check", code);
    try check(code == 0);
    try check(helpers.networkTcpSettled());
    try expectChecks("keepalive", helpers.networkKeepalive());
    try expectFootprint(memory);
}

/// `SO_LINGER` from ring 3: a reset with no time, a close that waits for
/// what was sent to be taken, one whose time runs out first, and an end
/// of the process that does not wait; nothing left behind.
fn socketLinger() TestError!void {
    root.kernel.net.stack.tcp_config.time_wait = 200; // as in `socketsProgram`
    root.kernel.net.stack.tcp_config.fin_timeout = 2000; // (and a peer that never ends its side)
    defer root.kernel.net.stack.tcp_config = .{};
    _ = helpers.runProgram("/test/linger"); // warm up: the heap may grow
    try check(helpers.networkTcpSettled());
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/linger") orelse return error.Failed;
    if (code != 0) report("/test/linger failed check", code);
    try check(code == 0);
    try check(helpers.networkTcpSettled());
    try expectFootprint(memory);
}

/// `SO_RCVTIMEO` and `SO_SNDTIMEO`: calls that wait give up after their
/// time, on UDP, TCP and Unix-domain sockets; nothing left behind.
fn socketTimeouts() TestError!void {
    root.kernel.net.stack.tcp_config.time_wait = 200; // as in `socketsProgram`
    root.kernel.net.stack.tcp_config.fin_timeout = 2000; // (and a peer that never ends its side)
    defer root.kernel.net.stack.tcp_config = .{};
    // A peer that is not there, for `connect`'s timeout.
    root.kernel.net.stack.tcp_lose_to = root.kernel.net.packet.ip(127, 0, 0, 9);
    defer root.kernel.net.stack.tcp_lose_to = 0;
    _ = helpers.runProgram("/test/timeouts"); // warm up: the heap may grow
    try check(helpers.networkTcpSettled());
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/timeouts") orelse return error.Failed;
    if (code != 0) report("/test/timeouts failed check", code);
    try check(code == 0);
    try check(helpers.networkTcpSettled());
    try expectFootprint(memory);
}

/// Messages in pieces (`sendmsg`, `recvmsg`), several in one call
/// (`sendmmsg`, `recvmmsg`) and what there is to read (`FIONREAD`), on
/// UDP, TCP and Unix-domain sockets; nothing left behind.
fn socketMessages() TestError!void {
    root.kernel.net.stack.tcp_config.time_wait = 200; // as in `socketsProgram`
    root.kernel.net.stack.tcp_config.fin_timeout = 2000; // (and a peer that never ends its side)
    defer root.kernel.net.stack.tcp_config = .{};
    _ = helpers.runProgram("/test/messages"); // warm up: the heap may grow
    try check(helpers.networkTcpSettled());
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/messages") orelse return error.Failed;
    if (code != 0) report("/test/messages failed check", code);
    try check(code == 0);
    try check(helpers.networkTcpSettled());
    try expectFootprint(memory);
}

/// UDP to a closed port: ICMP "port unreachable", limited in rate, and
/// `ECONNREFUSED` for a connected socket.
fn networkUdpRefused() TestError!void {
    try expectChecks("UDP refused", helpers.networkUdpRefused());
}

/// UDP datagrams longer than a frame: whole over loopback, in fragments
/// to the host and back, put back together whatever their order. After
/// `/test/sockets`, whose datagrams the host's echo counts first.
fn networkUdpLarge() TestError!void {
    _ = helpers.networkUdpLarge(); // warm up: the heap may grow
    const memory = helpers.footprint();
    try expectChecks("UDP large", helpers.networkUdpLarge());
    try expectFootprint(memory); // every buffer given back
}

/// The machine's interfaces as unmodified C programs see them: musl's and
/// glibc's `getifaddrs` (route netlink's dumps of links and addresses,
/// each library asking and reading in its own way) and `if_nameindex`.
/// The fixture checks what it is given: the loopback interface and the
/// card, up, with their addresses, numbers and link-level entries; and
/// with no address on the card, the loopback one alone.
fn interfacesSeen() TestError!void {
    helpers.useQemuAddress();
    defer helpers.useQemuAddress();
    const want = [_][]const u8{ "ifaddrs", "lo=127.0.0.1/8", "lo=up", "lo=packet", "lo#1", "eth0=10.0.2.15/24", "eth0=up", "eth0=packet", "eth0#2" };
    if (helpers.haveFixtures(&.{"musl-ifaddrs-static"})) {
        const code = helpers.runProgramArgs("/fixtures/musl-ifaddrs-static", &want, &.{}) orelse return error.Failed;
        if (code != 0) report("getifaddrs (musl) exit status", code);
        try check(code == 0);
        root.kernel.net.stack.clearAddress();
        const bare = helpers.runProgramArgs("/fixtures/musl-ifaddrs-static", &.{ "ifaddrs", "lo=127.0.0.1/8", "eth0=packet" }, &.{}) orelse return error.Failed;
        try check(bare == 0);
        try check(helpers.runProgramArgs("/fixtures/musl-ifaddrs-static", &.{ "ifaddrs", "eth0=10.0.2.15/24" }, &.{}) == 2);
        helpers.useQemuAddress();
    }
    if (helpers.haveFixtures(&.{"glibc-ifaddrs-dynamic"})) {
        if (!helpers.fileExists("/lib64/ld-linux-x86-64.so.2")) {
            root.print("  skipped for glibc: the image has no C library (scripts/fetch-sysroot.sh)\n", .{});
            return;
        }
        helpers.traceUnknownSyscalls(true);
        defer helpers.traceUnknownSyscalls(false);
        const code = helpers.runProgramArgs("/fixtures/glibc-ifaddrs-dynamic", &want, &.{}) orelse return error.Failed;
        if (code != 0) report("getifaddrs (glibc) exit status", code);
        try check(code == 0);
    }
}

/// Names looked up by unmodified programs: the C library's resolver reads
/// `/etc/resolv.conf`, which the kernel makes from the network's
/// configuration, and asks the name server there over UDP. By musl's
/// resolver (`sendto`, `recvfrom`, `poll`) and by glibc's (`sendmmsg`,
/// `recvmsg`, `FIONREAD`). The name server is `/test/dns`, on the
/// loopback address: nothing outside the machine is asked.
fn nameLookup() TestError!void {
    // The file's text: the name server the network was told of, or none.
    {
        const procfs = root.kernel.procfs;
        const named = procfs.resolvConf(&.{0x0A00_0203}) catch return error.Failed;
        defer root.kernel.heap.allocator.free(named);
        try check(std.mem.endsWith(u8, named, "\nnameserver 10.0.2.3\n"));
        const none = procfs.resolvConf(&.{}) catch return error.Failed;
        defer root.kernel.heap.allocator.free(none);
        try check(std.mem.indexOf(u8, none, "nameserver") == null and none[0] == '#');
    }
    if (helpers.haveFixtures(&.{"musl-resolve-static"})) {
        try expectChecks("name lookup (musl)", helpers.resolveNames("/fixtures/musl-resolve-static"));
    }
    if (helpers.haveFixtures(&.{"glibc-resolve-dynamic"})) {
        if (!helpers.fileExists("/lib64/ld-linux-x86-64.so.2")) {
            root.print("  skipped for glibc: the image has no C library (scripts/fetch-sysroot.sh)\n", .{});
            return;
        }
        helpers.traceUnknownSyscalls(true);
        defer helpers.traceUnknownSyscalls(false);
        try expectChecks("name lookup (glibc)", helpers.resolveNames("/fixtures/glibc-resolve-dynamic"));
    }
    try check(helpers.networkTcpSettled());
    // And the system's own programs, with their own small resolver.
    try expectChecks("name lookup (ping, nc)", helpers.resolveByOwnPrograms());
    try check(helpers.networkTcpSettled());
}

/// Unix-domain sockets: pairs, a listener at a path and at an abstract
/// name, datagrams, `epoll`; nothing left behind (their buffers, the
/// names in `/tmp`).
fn unixSockets() TestError!void {
    _ = helpers.runProgram("/test/unix"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/unix") orelse return error.Failed;
    if (code != 0) report("/test/unix failed check", code);
    try check(code == 0);
    try expectFootprint(memory);
}

/// The address from a DHCP server.
fn networkDhcp() TestError!void {
    try expectChecks("network DHCP", helpers.networkDhcp());
}

/// The DHCP lease renewed, rebound, run out and given back.
fn networkDhcpLease() TestError!void {
    try expectChecks("network DHCP lease", helpers.networkDhcpLease());
}

/// No address until one is given; loopback works without.
fn networkNoAddress() TestError!void {
    try networkCardsReady();
    try expectChecks("network without an address", helpers.networkNoAddress());
}

/// The network card sends and receives a frame.
fn networkCard() TestError!void {
    try networkCardsReady();
    try expectChecks("network card", helpers.networkArp());
}

/// Waiters woken only by the objects they watch.
fn readinessPerObject() TestError!void {
    try expectChecks("readiness per object", helpers.readinessPerObject());
}

/// Requests ended, timed out and cancelled; a pipe's bytes handed over.
fn ioRequests() TestError!void {
    try expectChecks("I/O requests", helpers.ioRequests());
}

/// `EPOLLEXCLUSIVE`'s routing among an object's hooks, and the `Later` list.
fn readinessExclusive() TestError!void {
    try expectChecks("exclusive hooks", helpers.readinessExclusive());
}

/// One thread alone on a CPU: no tick there; two: slices again.
fn tickWhenAlone() TestError!void {
    try expectChecks("tick when alone", helpers.tickWhenAlone());
}

fn wakesWhilePolling() TestError!void {
    var interrupts: u64 = 0;
    var halts: u64 = 0;
    const failed = helpers.wakesWhilePolling(&interrupts, &halts);
    if (failed != 0) {
        report("wake interrupts to the polling CPUs", interrupts);
        report("halts of the polling CPUs, and work found in their last look", halts);
    }
    try expectChecks("wakes while polling", failed);
}

/// A halted CPU asked to switch for a thread runs it with its timer set
/// for running (`helpers.preemptWhileHalted`).
fn preemptWhileHalted() TestError!void {
    try expectChecks("switch asked of a halted CPU", helpers.preemptWhileHalted());
}

/// A timer fires on the CPU it was armed on, by that CPU's interrupt set
/// for it, and one cancelled costs no interrupt (`helpers.timerOnItsCpu`).
fn timerOnItsCpu() TestError!void {
    try expectChecks("a timer on its own CPU", helpers.timerOnItsCpu());
}

/// A mutex held across an I/O reaches the next holder in microseconds.
fn mutexHandOver() TestError!void {
    var median: u64 = 0;
    const failed = helpers.mutexHandOver(&median);
    if (failed != 0) report("median mutex hand-over (ns)", median);
    try expectChecks("mutex hand-over", failed);
}

fn timers() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("timer", helpers.timerChecks());
}

/// A mutex excludes while its holder is preempted, yields and sleeps; its
/// waiters are not starved; it spins as Linux's does.
fn mutexes() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("mutex", helpers.mutexChecks());
}

/// The reader-writer lock: exclusion on several CPUs, and how it spins.
fn rwlocks() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("rwlock", helpers.rwlockChecks());
}

/// Programs waiting for a key each get one, in the order they waited.
fn keyboardReaders() TestError!void {
    try expectChecks("keyboard reader", helpers.keyboardReaders());
}

/// A process's exit status outlives it; its resources do not.
fn processWaiting() TestError!void {
    _ = helpers.runProgram("/test/open_count"); // warm up: the heap may grow
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("process wait", helpers.processWaiting());
}

/// A child whose parent exits first is handed to its grandparent.
fn orphanedChild() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("orphan", helpers.orphanedChild());
}

/// Hundreds of processes started and ended in every way leave nothing behind.
fn lifecycleStress() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("lifecycle stress warm-up", helpers.lifecycleStress(1));
    try expectChecks("lifecycle stress", helpers.lifecycleStress(40));
}

/// The random-number generator is seeded, balanced, does not repeat, and
/// takes in the timing of interrupts.
fn randomNumbers() TestError!void {
    try expectChecks("random", helpers.randomChecks());
}

/// Freed heap blocks and pages are poisoned; pages for users are zeroed.
fn poisonAndZero() TestError!void {
    try expectChecks("poison and zero", helpers.poisonAndZero());
}

/// Poisoning a large heap block costs a bounded amount, at its free and
/// at its next allocation.
fn poisonBounded() TestError!void {
    try expectChecks("bounded poison", helpers.poisonBounded());
}

/// The kernel holds exactly the memory it held at `before`: free pages,
/// heap bytes in use, kernel stacks. Says what differs if not.
fn expectFootprint(before: helpers.Footprint) TestError!void {
    if (helpers.nvme_target.proc_disk != null) return expectKernelFootprint(before);
    const now = helpers.footprint();
    if (now.eql(before)) return;
    root.print("  memory not as before: pages {d} -> {d}, heap bytes {d} -> {d}, kernel stacks {d} -> {d}\n", .{
        before.pages,      now.pages,
        before.heap_bytes, now.heap_bytes,
        before.stacks,     now.stacks,
    });
    root.print("  threads made {d} -> {d}, freed {d} -> {d}; processes {d} -> {d}\n", .{
        before.threads_made,  now.threads_made,
        before.threads_freed, now.threads_freed,
        before.processes,     now.processes,
    });
    return error.Failed;
}

/// As `expectFootprint`, for the cases on a disk whose driver is a
/// process: the heap and the kernel stacks as before (waited for up to
/// 2 s, while threads that ended are freed), but not the free pages,
/// which the driver's own memory moves (its stack reaching a page it had
/// not, a new process after a kill).
fn expectKernelFootprint(before: helpers.Footprint) TestError!void {
    var now = helpers.footprint();
    var waited: usize = 0;
    while (now.heap_bytes != before.heap_bytes or now.stacks != before.stacks) : (waited += 1) {
        if (waited >= 200) {
            root.print("  kernel memory not as before: heap bytes {d} -> {d}, kernel stacks {d} -> {d}; threads made {d} -> {d}, freed {d} -> {d}; processes {d} -> {d}\n", .{ before.heap_bytes, now.heap_bytes, before.stacks, now.stacks, before.threads_made, now.threads_made, before.threads_freed, now.threads_freed, before.processes, now.processes });
            return error.Failed;
        }
        root.kernel.timer.sleepMs(10);
        now = helpers.footprint();
    }
}

/// A new process finds only zeroes in memory it has not written, even
/// when every free page was full of something else beforehand.
fn userMemoryIsZeroed() TestError!void {
    helpers.dirtyFreeMemory();
    const code = helpers.runProgram("/test/zero_pages") orelse return error.Failed;
    if (code != 0) report("/test/zero_pages found leftovers in area", code);
    try check(code == 0);
    // The same with the stack at its fixed address, which reuses other pages.
    helpers.dirtyFreeMemory();
    helpers.randomize_layout = false;
    defer helpers.randomize_layout = true;
    try check(helpers.runProgram("/test/zero_pages") == 0);
}

/// Index clamping without a branch, and the same for user addresses in the copy routines.
fn speculationGuards() TestError!void {
    try expectChecks("speculation guard", helpers.speculationGuards());
}

/// A ready thread never waits behind an idle CPU; with nothing ready, the CPU sleeps.
fn idleOnlyWhenNothingIsReady() TestError!void {
    try expectChecks("idle", helpers.idleChecks());
}

/// Kernel mappings are global, user mappings are not.
fn globalMappings() TestError!void {
    try expectChecks("global mapping", helpers.globalMappings());
}

/// Unmapping a kernel address flushes its global TLB entry.
fn kernelTlbFlush() TestError!void {
    try expectChecks("kernel TLB", helpers.kernelTlbFlush());
}

/// A kernel thread keeps the loaded address space; teardown switches away first.
fn kernelThreadAddressSpace() TestError!void {
    try expectChecks("kernel thread address space", helpers.kernelThreadAddressSpace());
}

/// Kernel code, constants and relocated tables are read-only under every address.
fn kernelWriteProtection() TestError!void {
    try expectChecks("kernel write protection", helpers.kernelWriteProtection());
}

/// Only the test kernel can replace the syscall handler.
fn syscallHandlerReplaceable() TestError!void {
    try check(helpers.syscallHandlerReplaceable());
}

/// Integration-test scenario "relro": write to a table of function pointers
/// that the bootloader relocated. It is read-only once the kernel runs.
noinline fn scenarioRelro() void {
    helpers.writeRelocatedTable();
    @panic("relro scenario: the write to a relocated table was not caught");
}

/// Integration-test scenario "text_alias": write to kernel code through the
/// direct map of physical memory. It is read-only there too.
noinline fn scenarioTextAlias() void {
    helpers.writeTextThroughDirectMap();
    @panic("text_alias scenario: the write to kernel code was not caught");
}

/// The CPU is not one that lets programs read kernel memory (Meltdown).
fn meltdownDecision() TestError!void {
    try expectChecks("Meltdown", helpers.meltdownDecision());
}

/// Every process gets its stack at a different random address.
fn stackRandomization() TestError!void {
    try expectChecks("stack randomization", helpers.stackRandomization());
}

/// The kernel works at the address the bootloader chose for it.
fn kernelRelocation() TestError!void {
    try expectChecks("kernel relocation", helpers.kernelRelocation());
}

/// Write to freed heap memory: the next allocation must panic.
noinline fn scenarioUseAfterFree() void {
    helpers.writeAfterFree();
    serial.puts("use after free was not caught\n");
}

/// The kernel heap can allocate, fill and free a block.
fn heapTest() TestError!void {
    try check(helpers.heapRoundtrip());
}

/// Creating and destroying an address space does not leak pages.
fn addressSpaceTest() TestError!void {
    try check(helpers.addressSpaceRoundtrip());
}

/// Heap usage counters follow allocations, shrinks and frees.
fn heapStats() TestError!void {
    try check(helpers.heapStats());
}

/// A mapped page translates back to its physical address; unmapped pages don't.
fn vmmMapTranslate() TestError!void {
    try check(helpers.vmmMapTranslate());
}

/// The kernel's own functions are symbolized from its ELF symbol table.
fn symbolizeKnownFunctions() TestError!void {
    const name = helpers.symbolize(@intFromPtr(&symbolTarget)) orelse return error.Failed;
    try check(std.mem.endsWith(u8, name, "symbolTarget"));
    const run_name = helpers.symbolize(@intFromPtr(&run) + 1) orelse return error.Failed;
    try check(std.mem.endsWith(u8, run_name, "run"));
    try check(helpers.symbolize(0) == null);
}

/// Target for the symbolization test; never called.
noinline fn symbolTarget() callconv(.c) void {
    asm volatile ("");
}

/// Backtraces follow the frame chain through named functions.
fn backtraceThroughFrames() TestError!void {
    try backtraceOuter();
}

/// Outer frame of the backtrace test.
noinline fn backtraceOuter() TestError!void {
    try backtraceInner();
    asm volatile (""); // keep this from being a tail call
}

/// Inner frame of the backtrace test: capture and check the chain.
noinline fn backtraceInner() TestError!void {
    var frames: [16]u64 = undefined;
    const n = helpers.captureBacktrace(&frames);
    try check(n >= 3);
    const inner = helpers.symbolize(frames[0] - 1) orelse return error.Failed;
    const outer = helpers.symbolize(frames[1] - 1) orelse return error.Failed;
    try check(std.mem.endsWith(u8, inner, "backtraceInner"));
    try check(std.mem.endsWith(u8, outer, "backtraceOuter"));
    asm volatile ("");
}

/// The host passed the scenario name through QEMU's fw_cfg device.
fn fwCfgScenario() TestError!void {
    var buf: [32]u8 = undefined;
    const scenario = fw_cfg.readFile("opt/myos/scenario", &buf) orelse return error.Failed;
    const want = if (expect_fxsave) "tests_fxsave" else if (expect_cpus > 1) "tests_smp" else if (expect_hpet_off) "hpet_off" else "tests";
    try check(std.mem.eql(u8, scenario, want));
    try check(fw_cfg.readFile("opt/myos/does-not-exist", &buf) == null);
}

/// How long the console takes to fill and to scroll the screen
/// (`fb_cases.drawTimes`): printed for the record, not checked.
fn framebufferDrawTimes() TestError!void {
    try check(fb_cases.drawTimes());
}

/// The framebuffer mapped write-combining on every CPU
/// (`fb_cases.writeCombining`).
fn framebufferWriteCombining() TestError!void {
    try expectChecks("framebuffer write-combining", fb_cases.writeCombining());
}

/// A scroll draws the screen from the console's cells (`fb_cases.scrollShowsText`).
fn consoleScrollRedraws() TestError!void {
    try expectChecks("console scroll", fb_cases.scrollShowsText());
}

/// The display through DRM from ring 3 (`/test/drm`): the modetest
/// sequence with the pixels checked on the screen, DRM master, a
/// panic drawn over the picture, a master killed; nothing left behind
/// and the console on the screen again (`drm_cases`).
fn drmDisplay() TestError!void {
    drm_cases.setScreenCall(true);
    defer drm_cases.setScreenCall(false);
    _ = helpers.runProgram("/test/drm"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/drm") orelse return error.Failed;
    if (code != 0) report("/test/drm failed check", code);
    try check(code == 0);
    try expectChecks("DRM left behind", drm_cases.leftBehind());
    try expectFootprint(memory);
}

/// Dumb buffers as `dma-buf`s and back from ring 3 (`/test/drm_prime`), as
/// wlroots' dumb allocator and DRM backend pass them: exported by a file
/// the master authenticated, imported by the master and shown, the pixels
/// checked on the screen; nothing left behind.
fn drmPrime() TestError!void {
    drm_cases.setScreenCall(true);
    defer drm_cases.setScreenCall(false);
    _ = helpers.runProgram("/test/drm_prime"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/drm_prime") orelse return error.Failed;
    if (code != 0) report("/test/drm_prime failed check", code);
    try check(code == 0);
    try expectChecks("DRM left behind", drm_cases.leftBehind());
    try expectFootprint(memory);
}

/// Atomic mode setting from ring 3 (`/test/drm_atomic`): a compositor's
/// and modetest's commits with the pixels checked on the screen after
/// each, refused and only tested commits changing nothing, the legacy
/// calls on the same state, a master killed; nothing left behind, blobs
/// neither.
fn drmAtomic() TestError!void {
    drm_cases.setScreenCall(true);
    defer drm_cases.setScreenCall(false);
    _ = helpers.runProgram("/test/drm_atomic"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/drm_atomic") orelse return error.Failed;
    if (code != 0) report("/test/drm_atomic failed check", code);
    try check(code == 0);
    try expectChecks("DRM left behind", drm_cases.leftBehind());
    try expectFootprint(memory);
}

// ELF loading

/// Scratch buffer for ELF images built by the tests (kept off the stack).
var elf_buf: [0x3000]u8 align(8) = undefined;

// One page of scratch space for tests that read a whole page or sector run.
// Static, not a local: a 4 KiB stack frame would not fit the frame limit
// (scripts/check-frames.sh). The tests run one at a time.
var page_buf: [4096]u8 = undefined;

/// Options for `buildElf`. Defaults give a valid executable with one
/// read+execute segment of 16 bytes (0xAA) at 0x400000 and 0x2000 bytes of memory.
const ElfSpec = struct {
    class: u8 = 2,
    data: u8 = 1,
    typ: u16 = 2,
    machine: u16 = 0x3E,
    version: u32 = 1,
    entry: u64 = 0x40_0000,
    phoff: u64 = 64,
    ehsize: u16 = 64,
    phentsize: u16 = 56,
    phnum: u16 = 1,
    /// Fields of the first program header.
    flags: u32 = 5, // R + X
    offset: u64 = 0x1000,
    vaddr: u64 = 0x40_0000,
    filesz: u64 = 16,
    memsz: u64 = 0x2000,
    /// Optional second segment: 16 bytes of file data and one page of
    /// memory at this address (set `phnum` to 2 as well).
    second_vaddr: ?u64 = null,
    second_type: u32 = 1, // PT_LOAD
    second_flags: u32 = 6, // R + W
    /// A `PT_INTERP` header as the second one instead (set `phnum` to 2
    /// as well), naming this path.
    interp: ?[]const u8 = null,
    /// Length of the returned image.
    len: usize = 0x1010,
};

/// Build an ELF64 image in `elf_buf` from `spec`.
fn buildElf(spec: ElfSpec) []const u8 {
    const b = &elf_buf;
    @memset(b, 0);
    @memcpy(b[0..4], "\x7fELF");
    b[4] = spec.class;
    b[5] = spec.data;
    b[6] = 1;
    std.mem.writeInt(u16, b[16..18], spec.typ, .little);
    std.mem.writeInt(u16, b[18..20], spec.machine, .little);
    std.mem.writeInt(u32, b[20..24], spec.version, .little);
    std.mem.writeInt(u64, b[24..32], spec.entry, .little);
    std.mem.writeInt(u64, b[32..40], spec.phoff, .little);
    std.mem.writeInt(u16, b[52..54], spec.ehsize, .little);
    std.mem.writeInt(u16, b[54..56], spec.phentsize, .little);
    std.mem.writeInt(u16, b[56..58], spec.phnum, .little);

    const ph = b[64..120];
    std.mem.writeInt(u32, ph[0..4], 1, .little); // PT_LOAD
    std.mem.writeInt(u32, ph[4..8], spec.flags, .little);
    std.mem.writeInt(u64, ph[8..16], spec.offset, .little);
    std.mem.writeInt(u64, ph[16..24], spec.vaddr, .little);
    std.mem.writeInt(u64, ph[32..40], spec.filesz, .little);
    std.mem.writeInt(u64, ph[40..48], spec.memsz, .little);
    if (spec.second_vaddr) |v| {
        const ph2 = b[120..176];
        std.mem.writeInt(u32, ph2[0..4], spec.second_type, .little);
        std.mem.writeInt(u32, ph2[4..8], spec.second_flags, .little);
        std.mem.writeInt(u64, ph2[8..16], 0x1000, .little);
        std.mem.writeInt(u64, ph2[16..24], v, .little);
        std.mem.writeInt(u64, ph2[32..40], 16, .little);
        std.mem.writeInt(u64, ph2[40..48], 0x1000, .little);
    }
    @memset(b[0x1000..0x1010], 0xAA);
    if (spec.interp) |path| {
        const ph2 = b[120..176];
        std.mem.writeInt(u32, ph2[0..4], 3, .little); // PT_INTERP
        std.mem.writeInt(u32, ph2[4..8], 4, .little);
        std.mem.writeInt(u64, ph2[8..16], 0x1010, .little);
        std.mem.writeInt(u64, ph2[16..24], spec.vaddr + 0x10, .little);
        std.mem.writeInt(u64, ph2[32..40], path.len + 1, .little);
        std.mem.writeInt(u64, ph2[40..48], path.len + 1, .little);
        @memcpy(b[0x1010..][0..path.len], path);
        return b[0 .. 0x1010 + path.len + 1];
    }
    return b[0..spec.len];
}

/// A valid image loads: entry point, contents, zeroed .bss, and no leaked pages.
fn elfLoadValid() TestError!void {
    const irq = helpers.interruptsOff(); // (as `pageAccounting` counts pages)
    defer helpers.interruptsBack(irq);
    const before = pmm.takenHere();
    var out: [32]u8 = undefined;

    const p = helpers.elfProbe(buildElf(.{}), 0x40_0000, &out) orelse return error.Failed;
    try check(p.entry == 0x40_0000);
    try check(std.mem.allEqual(u8, out[0..16], 0xAA)); // file contents
    try check(std.mem.allEqual(u8, out[16..32], 0)); // .bss tail of the first page

    _ = helpers.elfProbe(buildElf(.{}), 0x40_1000, &out) orelse return error.Failed;
    try check(std.mem.allEqual(u8, &out, 0)); // second page: all .bss

    // The lowest and the highest place a program may be loaded.
    const low = helpers.image_limits.min_addr;
    const bottom = helpers.elfProbe(buildElf(.{ .vaddr = low, .entry = low }), low, &out) orelse return error.Failed;
    try check(bottom.pte & PTE_PRESENT != 0);
    const high = helpers.image_limits.max_addr - 0x2000;
    const top = helpers.elfProbe(buildElf(.{ .vaddr = high, .entry = high }), high + 0x1000, &out) orelse return error.Failed;
    try check(top.pte & PTE_PRESENT != 0);

    try check(pmm.takenHere() == before);
}

/// A segment that does not start on a page boundary: its data lands at the
/// right offset in the page, everything around it is zero, and only the
/// pages it touches are mapped.
fn elfLoadUnaligned() TestError!void {
    const irq = helpers.interruptsOff(); // (as `pageAccounting` counts pages)
    defer helpers.interruptsBack(irq);
    const before = pmm.takenHere();
    var out: [32]u8 = undefined;

    // 8 bytes of data at 0x400004. The file has 0xAA in the four bytes before
    // them too; those belong to no segment and must not show up.
    const spec: ElfSpec = .{ .offset = 0x1004, .vaddr = 0x40_0004, .filesz = 8, .memsz = 0x1800, .entry = 0x40_0004 };
    const first = helpers.elfProbe(buildElf(spec), 0x40_0000, &out) orelse return error.Failed;
    try check(first.entry == 0x40_0004 and first.pte & PTE_PRESENT != 0);
    try check(std.mem.allEqual(u8, out[0..4], 0)); // before the segment
    try check(std.mem.allEqual(u8, out[4..12], 0xAA)); // its data
    try check(std.mem.allEqual(u8, out[12..32], 0)); // .bss

    // 0x400004 + 0x1800 ends in the second page; the third is not mapped.
    const second = helpers.elfProbe(buildElf(spec), 0x40_1000, &out) orelse return error.Failed;
    try check(second.pte & PTE_PRESENT != 0 and std.mem.allEqual(u8, &out, 0));
    const third = helpers.elfProbe(buildElf(spec), 0x40_2000, &out) orelse return error.Failed;
    try check(third.pte == 0);

    // 16 bytes of data across a page boundary: 8 at the end of one page, 8 at
    // the start of the next, followed by .bss.
    const image = buildElf(.{ .offset = 0x1FF8, .vaddr = 0x40_0FF8, .filesz = 16, .memsz = 0x20, .entry = 0x40_0FF8, .len = 0x2008 });
    @memset(elf_buf[0x1FF8..0x2000], 0xCC);
    @memset(elf_buf[0x2000..0x2008], 0xDD);
    _ = helpers.elfProbe(image, 0x40_0FF8, &out) orelse return error.Failed;
    try check(std.mem.allEqual(u8, out[0..8], 0xCC)); // elfProbe copies up to the end of the page
    _ = helpers.elfProbe(image, 0x40_0FF0, &out) orelse return error.Failed;
    try check(std.mem.allEqual(u8, out[0..8], 0)); // just before the segment
    _ = helpers.elfProbe(image, 0x40_1000, &out) orelse return error.Failed;
    try check(std.mem.allEqual(u8, out[0..8], 0xDD) and std.mem.allEqual(u8, out[8..32], 0));

    try check(pmm.takenHere() == before);
}

/// Segment flags become page permissions: user, writable only if W, NX unless X.
fn elfLoadPermissions() TestError!void {
    var out: [8]u8 = undefined;
    const rx = helpers.elfProbe(buildElf(.{ .flags = 5 }), 0x40_0000, &out) orelse return error.Failed;
    try check(rx.pte & PTE_PRESENT != 0 and rx.pte & PTE_USER != 0);
    try check(rx.pte & PTE_WRITABLE == 0 and rx.pte & PTE_NX == 0);

    // Execute-only is not possible on x86-64: the page is readable anyway.
    const x = helpers.elfProbe(buildElf(.{ .flags = 1 }), 0x40_0000, &out) orelse return error.Failed;
    try check(x.pte & PTE_USER != 0 and x.pte & PTE_WRITABLE == 0 and x.pte & PTE_NX == 0);

    // The entry point needs an executable segment, so the others are tested on a second one.
    const rw = helpers.elfProbe(buildElf(.{ .phnum = 2, .second_vaddr = 0x50_0000, .second_flags = 6 }), 0x50_0000, &out) orelse return error.Failed;
    try check(rw.pte & PTE_USER != 0 and rw.pte & PTE_WRITABLE != 0 and rw.pte & PTE_NX != 0);

    const r = helpers.elfProbe(buildElf(.{ .phnum = 2, .second_vaddr = 0x50_0000, .second_flags = 4 }), 0x50_0000, &out) orelse return error.Failed;
    try check(r.pte & PTE_USER != 0 and r.pte & PTE_WRITABLE == 0 and r.pte & PTE_NX != 0);
}

/// The real /test/hello: every PT_LOAD segment from its program headers is
/// mapped for user mode with exactly the permissions its flags ask for
/// (writable only if W, non-executable unless X), and page 0 stays unmapped.
fn elfLoadHelloPermissions() TestError!void {
    const hdr = &page_buf;
    const n = helpers.readFileAt("/test/hello", 0, hdr) orelse return error.Failed;
    try check(n >= 64);
    const phoff = std.mem.readInt(u64, hdr[32..40], .little);
    const phnum = std.mem.readInt(u16, hdr[56..58], .little);
    try check(phoff + @as(u64, phnum) * 56 <= n);

    var out: [8]u8 = undefined;
    var loads: usize = 0;
    var executable: usize = 0;
    for (0..phnum) |i| {
        const ph = hdr[@intCast(phoff + i * 56)..][0..56];
        if (std.mem.readInt(u32, ph[0..4], .little) != 1) continue; // PT_LOAD only
        const flags = std.mem.readInt(u32, ph[4..8], .little);
        const vaddr = std.mem.readInt(u64, ph[16..24], .little);
        const p = helpers.elfProbePath("/test/hello", vaddr, &out) orelse return error.Failed;
        try check(p.pte & PTE_PRESENT != 0 and p.pte & PTE_USER != 0);
        try check((p.pte & PTE_WRITABLE != 0) == (flags & 2 != 0));
        try check((p.pte & PTE_NX == 0) == (flags & 1 != 0));
        loads += 1;
        if (flags & 1 != 0) executable += 1;
    }
    try check(loads >= 2 and executable >= 1);

    const zero = helpers.elfProbePath("/test/hello", 0, &out) orelse return error.Failed;
    try check(zero.pte == 0);
}

/// Malformed or unsupported images are rejected without leaking pages. The
/// host tests check each rule and its error; this checks the loader as a
/// whole refuses them.
fn elfRejectMalformed() TestError!void {
    const irq = helpers.interruptsOff(); // (as `pageAccounting` counts pages)
    defer helpers.interruptsBack(irq);
    const before = pmm.takenHere();
    var out: [8]u8 = undefined;
    const limit = helpers.image_limits.max_addr;
    const bad = [_]ElfSpec{
        .{ .len = 63 }, // shorter than the ELF header
        .{ .class = 1 }, // 32-bit
        .{ .data = 2 }, // big endian
        .{ .machine = 3 }, // i386
        .{ .typ = 1 }, // ET_REL: an object file
        .{ .typ = 4 }, // ET_CORE
        .{ .version = 2 }, // unknown ELF version
        .{ .ehsize = 52 }, // wrong ELF header size
        .{ .phentsize = 64 }, // wrong program header size
        .{ .phnum = 0 }, // nothing to load
        .{ .phoff = 0x2FFF }, // program header table past the end of the file
        .{ .phnum = 200 }, // program header table runs past the end
        .{ .vaddr = 0xFFFF_8000_0000_0000 }, // kernel half
        .{ .vaddr = 0x7FFF_FFFF_F000 }, // ends past the user half
        .{ .vaddr = 0x7FFF_FFFF_E000 }, // fits, but covers the last user page (never mapped: sysret)
        .{ .vaddr = 0x7FFF_FFFF_F000, .memsz = 0x1000 }, // exactly the last user page
        .{ .entry = 0x7FFF_FFFF_F000 }, // entry point in the last user page
        .{ .vaddr = 0x7FFF_FFFE_C000, .entry = 0x7FFF_FFFE_C000 }, // on top of the user stack
        .{ .vaddr = limit - 0x1000, .entry = limit - 0x1000 }, // ends inside the region reserved for the stack
        .{ .vaddr = 0, .entry = 0 }, // page zero
        .{ .vaddr = 0xF000, .entry = 0xF000 }, // below the lowest loadable address
        .{ .vaddr = 0xFFFF_FFFF_FFFF_F000 }, // vaddr + memsz wraps around
        .{ .vaddr = 0x40_0100 }, // not congruent with the file offset
        .{ .filesz = 0x3000 }, // filesz > memsz
        .{ .offset = 0x1000, .filesz = 0x100 }, // file data past the end of the image
        .{ .flags = 7 }, // writable and executable
        .{ .flags = 4 }, // entry point in a segment that is not executable
        .{ .entry = 0x40_2000 }, // entry point just past the segment
        .{ .entry = 0xFFFF_FFFF_8000_0000 }, // entry point in the kernel
        .{ .phnum = 2, .second_vaddr = 0x40_1000 }, // second segment on a page of the first
        .{ .phnum = 2, .second_vaddr = 0x50_0000, .second_flags = 7 }, // second segment writable and executable
        .{ .phnum = 2, .second_vaddr = 0x50_0000, .second_type = 3 }, // PT_INTERP that names no path
        .{ .memsz = 1 << 40 }, // a terabyte of .bss
        .{ .memsz = helpers.image_limits.max_bytes + 1 }, // one byte over the memory limit
    };
    for (bad) |spec| try check(helpers.elfProbe(buildElf(spec), 0x40_0000, &out) == null);
    try check(pmm.takenHere() == before);
}

/// A program that cannot be loaded leaves nothing behind in `process.spawn`:
/// no pages, no page tables and no heap memory.
fn elfSpawnRollback() TestError!void {
    // The first segment is fine, the second is not.
    try check(helpers.spawnFailsCleanly(buildElf(.{ .phnum = 2, .second_vaddr = 0xFFFF_8000_0000_0000 })));
    try check(helpers.spawnFailsCleanly(buildElf(.{ .phnum = 2, .second_vaddr = 0x40_0123 })));
    try check(helpers.spawnFailsCleanly(buildElf(.{ .phnum = 2, .second_vaddr = 0x40_1000 })));
    try check(helpers.spawnFailsCleanly(buildElf(.{ .machine = 3 })));
    try check(helpers.spawnFailsCleanly("not an ELF"));
    // A program whose interpreter is missing, is no program, or is linked
    // for the addresses the program itself is at.
    try check(helpers.spawnFailsCleanly(buildElf(.{ .phnum = 2, .interp = "/lib/ld-does-not-exist.so.1" })));
    try check(helpers.spawnFailsCleanly(buildElf(.{ .phnum = 2, .interp = "/etc/motd" })));
    // (A real program as the interpreter, if the image has the fixtures.)
    if (helpers.fileExists("/fixtures/musl-hello-static")) {
        try check(helpers.spawnFailsCleanly(buildElf(.{ .phnum = 2, .interp = "/fixtures/musl-hello-static", .vaddr = 0x100_0000, .entry = 0x100_0000 })));
    }

    // An image within the limit that needs more pages than are free is
    // refused before anything is allocated (skipped on a machine with more
    // free memory than the limit). A sixteenth more than are free, not one
    // page: `pmm.free_pages` is every CPU's, and another freeing two pages
    // meanwhile (a thread's stack, the heap's keeper giving some back) made
    // one more than were free one that fits.
    const free_now: u64 = pmm.free_pages;
    const want = (free_now + free_now / 16 + 1) * pmm.PAGE_SIZE;
    if (want <= helpers.image_limits.max_bytes) {
        try check(helpers.spawnFailsCleanly(buildElf(.{ .memsz = want })));
        const no_memory = helpers.elfLoadError(buildElf(.{ .memsz = want })) orelse return error.Failed;
        try check(no_memory == error.OutOfMemory);
    }
    const too_large = helpers.elfLoadError(buildElf(.{ .memsz = 1 << 40 })) orelse return error.Failed;
    try check(too_large == error.TooLarge);
    try check(helpers.elfLoadError(buildElf(.{})) == null);
}

// User mode: syscalls, isolation, process lifecycle

/// Syscall buffer and descriptor validation, checked from ring 3.
fn userSyscalls() TestError!void {
    // (With 16 descriptors: it fills the table to see what happens then.)
    const code = helpers.runProgramLimited("/test/syscalls", .{ .max_files = 16 }) orelse return error.Failed;
    if (code != 0) {
        var buf: [64]u8 = undefined;
        serial.puts(std.fmt.bufPrint(&buf, "  /test/syscalls failed check {d}\n", .{code}) catch "");
    }
    try check(code == 0);
}

/// Bad user pointers (unmapped, partly mapped, read-only) fail the syscall
/// and nothing else, checked from ring 3; no memory is leaked.
fn userPointers() TestError!void {
    _ = helpers.runProgram("/test/user_pointers"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/user_pointers") orelse return error.Failed;
    if (code != 0) {
        var buf: [64]u8 = undefined;
        serial.puts(std.fmt.bufPrint(&buf, "  /test/user_pointers failed check {d}\n", .{code}) catch "");
    }
    try check(code == 0);
    try expectFootprint(memory);
}

/// `copyFromUser`/`copyToUser` against mapped, unmapped, partly mapped and
/// read-only pages, kernel pointers and overflowing ranges.
fn userCopy() TestError!void {
    const failed = helpers.userCopyChecks();
    if (failed != 0) {
        var buf: [64]u8 = undefined;
        serial.puts(std.fmt.bufPrint(&buf, "  user copy failed check {d}\n", .{failed}) catch "");
    }
    try check(failed == 0);
}

/// Ring 0 write protection, UMIP, SMEP and SMAP are on (QEMU's `-cpu max` has them all).
fn userProtectionOn() TestError!void {
    try check(helpers.userProtectionOn());
}

/// RFLAGS.AC is cleared on interrupt entry and masked on syscall entry.
fn acClearedOnKernelEntry() TestError!void {
    const failed = helpers.acClearedOnKernelEntry();
    if (failed != 0) {
        var buf: [64]u8 = undefined;
        serial.puts(std.fmt.bufPrint(&buf, "  AC check {d} failed\n", .{failed}) catch "");
    }
    try check(failed == 0);
}

/// Print `<what> <number>` as a detail line under a failing test.
fn report(comptime what: []const u8, number: u64) void {
    var buf: [96]u8 = undefined;
    serial.puts(std.fmt.bufPrint(&buf, "  " ++ what ++ " {d}\n", .{number}) catch "");
}

/// `check`, saying on which line of this file it failed.
fn checkAt(src: std.builtin.SourceLocation, ok: bool) TestError!void {
    if (!ok) {
        report("failed at tests/kernel/main.zig line", src.line);
        return error.Failed;
    }
}

/// Run `/test/<name>` and require exit status 0, reporting the status otherwise.
fn expectProgram(comptime path: []const u8) TestError!void {
    const code = helpers.runProgram(path) orelse return error.Failed;
    if (code != 0) report(path ++ " failed check", code);
    try check(code == 0);
}

/// A syscall returns every register except RAX, RCX and R11 unchanged, with
/// the flags and the stack pointer, whatever the call did.
fn syscallRegisters() TestError!void {
    try expectProgram("/test/syscall_abi");
}

/// Interrupts are on during a syscall and off on the way in and out; the
/// kernel stack, the GS base and the address space are the calling
/// process's at every syscall and every timer interrupt, including timer
/// interrupts that preempt a syscall halfway. Two processes making long
/// syscalls run until the timer has hit both ring 3 and a running syscall.
fn kernelEntryInvariants() TestError!void {
    helpers.installProbes(.noncanonical_rip);
    defer helpers.removeProbes();
    // The timer is to interrupt the programs: each runs alone on a CPU,
    // which would otherwise take no tick (`timer.no_tick_when_alone`).
    @atomicStore(bool, &root.kernel.timer.no_tick_when_alone, false, .seq_cst);
    defer @atomicStore(bool, &root.kernel.timer.no_tick_when_alone, true, .seq_cst);
    // The programs run until the timer has hit both places three times,
    // counted in ticks (they ask the probes: `tests/user/preempt.zig`), so
    // a busy host makes the run longer, never too short; each gives up
    // (exit status 8 or 9) only after 30 s of its clock without them.
    const ran = helpers.runPairExpect("/test/preempt", 0);
    const seen = helpers.probes;
    if (seen.violation != 0) report("kernel entry invariant", seen.violation);
    try check(seen.violation == 0);
    try check(ran);
    try check(seen.syscalls > 0);
    if (seen.syscall_ticks < 3) report("timer interrupts inside syscalls:", seen.syscall_ticks);
    try check(seen.syscall_ticks >= 3 and seen.user_ticks >= 3);
}

/// The exit path of a syscall validates the state it returns to: `iretq`
/// when `sysretq` cannot restore it, no privileged flags, and a process
/// whose state cannot be returned to at all is killed, with nothing leaked.
fn syscallReturnStates() TestError!void {
    // Without the probe the test numbers are unknown syscalls.
    try check(helpers.runProgram("/test/bad_return") == 90);
    var irets: usize = 0; // the programs' own returns through iretq (`runProgramIrets`)
    var via_iret: usize = 0;
    const memory = helpers.footprint();
    defer helpers.removeProbes();
    inline for (.{ .noncanonical_rip, .kernel_rip, .kernel_cs, .kernel_ss }) |state| {
        helpers.installProbes(state);
        const ran = helpers.runProgramIrets("/test/bad_return") orelse return error.Failed;
        const code = ran.code;
        irets += ran.irets;
        if (code != 255) report("/test/bad_return (" ++ @tagName(state) ++ ") exit status", code);
        try check(code == 255);
        try check(helpers.probes.violation == 0);
        via_iret += helpers.probes.via_iret;
    }
    helpers.removeProbes();
    // Exactly the returns with RF set went through iretq; all others (the
    // one with privileged flags included) used sysretq.
    try check(via_iret == 16 and irets == via_iret);
    try expectProgram("/test/hello"); // the kernel is fine
    try expectFootprint(memory);
}

/// The stack a CPU enters the kernel on from ring 3 is its running
/// thread's, also for the boot thread on the boot CPU before the first
/// switch there. (It was set by a switch only: a boot thread that had not
/// yet waited for anything ran with none, which the "GS base" case found
/// now and then, depending on what the host gave each CPU.)
fn kernelStackFromBoot() TestError!void {
    try expectChecks("kernel stack", helpers.kernelStackIsCurrent());
}

/// The kernel's GS base never reaches ring 3, and is back after every entry.
fn gsBaseSwitching() TestError!void {
    var failed = helpers.gsBases();
    if (failed != 0) report("GS base check", failed);
    try check(failed == 0);
    try check(helpers.runProgram("/test/gs_base") == 255); // faults on a user address
    failed = helpers.gsBases();
    if (failed != 0) report("GS base check after a process", failed);
    try check(failed == 0);
}

/// A debug exception that hits ring 0 code running with the user's GS base
/// (as at the first instruction of `syscall_entry`) is handled on its own
/// stack with the kernel's GS base.
/// New processes: `fork`, `vfork`, `clone` without `CLONE_THREAD`, and
/// `wait4` collecting them, from ring 3; nothing left behind.
fn forkWait() TestError!void {
    _ = helpers.runProgram("/test/fork"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const processes = helpers.processCount();
    const code = helpers.runProgram("/test/fork") orelse return error.Failed;
    if (code != 0) report("/test/fork failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/fork"));
    try check(helpers.processCount() == processes);
    try expectFootprint(memory);
}

/// 2 MiB pages for anonymous memory from ring 3: given, split for part of
/// one unmapped, protected, given back or moved, copied by fork; their
/// memory back afterwards.
fn hugePages() TestError!void {
    _ = helpers.runProgram("/test/hugepages"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/hugepages") orelse return error.Failed;
    if (code != 0) report("/test/hugepages failed check", code);
    try check(code == 0);
    try expectFootprint(memory);
}

/// Memory files and shared mappings from ring 3 (two mappings of one
/// file, code run from one written through the other, `fork`, seals),
/// two copies at once; nothing left behind.
fn memoryFiles() TestError!void {
    _ = helpers.runProgram("/test/memfd"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/memfd") orelse return error.Failed;
    if (code != 0) report("/test/memfd failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/memfd"));
    try expectFootprint(memory);
}

/// inotify from ring 3 (a directory's and a file's watches, renames,
/// removal, a read that waits), two copies at once; no instance left.
fn fileWatches() TestError!void {
    _ = helpers.runProgram("/test/inotify"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/inotify") orelse return error.Failed;
    if (code != 0) report("/test/inotify failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/inotify"));
    try check(root.kernel.inotify.count() == 0);
    try expectFootprint(memory);
}

/// Futexes in shared memory between processes and robust mutexes from
/// ring 3, two copies at once; nothing left behind.
fn sharedFutexes() TestError!void {
    _ = helpers.runProgram("/test/robust"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/robust") orelse return error.Failed;
    if (code != 0) report("/test/robust failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/robust"));
    try expectFootprint(memory);
}

/// `PR_SET_PDEATHSIG` from ring 3: a child gets the signal it asked for
/// when its parent ends, not inherited, cleared by a change of identity;
/// two copies at once; nothing left behind.
fn parentDeathSignal() TestError!void {
    _ = helpers.runProgram("/test/pdeathsig"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/pdeathsig") orelse return error.Failed;
    if (code != 0) report("/test/pdeathsig failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/pdeathsig"));
    try check(orphanGetsDeathSignal());
    try expectFootprint(memory);
}

/// `/test/pdeathsig orphan`: a process with no parent (started here)
/// ends after its child asked for `SIGKILL`; the child, which goes to
/// nobody, must get it and be gone. One still there after two seconds
/// did not get it: killed here, so that it is not left running.
fn orphanGetsDeathSignal() bool {
    const proc = root.kernel.process;
    const p = proc.spawnPath("/test/pdeathsig", .{ .argv = &.{ "pdeathsig", "orphan" } }) catch return false;
    const first = p.pid;
    const code = helpers.waitUntilGone(p);
    if (code != 0) report("/test/pdeathsig orphan failed check", code);
    const deadline = helpers.nanos() + 2 * std.time.ns_per_s;
    while (true) {
        const left = leftChild(first) orelse return code == 0;
        if (helpers.nanos() >= deadline) {
            report("pdeathsig: the orphan's child lives on, pid", left);
            _ = proc.signalPid(left, 9);
            return false;
        }
        root.kernel.thread.yield();
    }
}

/// A live process of `/test/pdeathsig` with an ID above `after`.
fn leftChild(after: u64) ?u64 {
    const proc = root.kernel.process;
    var pid = after;
    while (proc.pidAfter(pid)) |next| : (pid = next) {
        const held = proc.tree_lock.acquire();
        defer proc.tree_lock.release(held);
        const q = proc.byPidLocked(next) orelse continue;
        if (q.exit_code == null and std.mem.endsWith(u8, q.name, "pdeathsig")) return next;
    }
    return null;
}

/// `PR_SET_CHILD_SUBREAPER` from ring 3: what a process leaves when it
/// ends is adopted by the nearest ancestor that asked, the one passed
/// over stops counting it; two copies at once; nothing left behind.
fn childSubreaper() TestError!void {
    _ = helpers.runProgram("/test/subreaper"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/subreaper") orelse return error.Failed;
    if (code != 0) report("/test/subreaper failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/subreaper"));
    try expectFootprint(memory);
}

/// FIFOs from ring 3 (made in `/tmp`, opened end by end with and without
/// waiting, a wait ended by a signal), two copies at once; no FIFO's
/// pipe and nothing else left behind.
fn namedPipes() TestError!void {
    _ = helpers.runProgram("/test/fifo"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/fifo") orelse return error.Failed;
    if (code != 0) report("/test/fifo failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/fifo"));
    try check(root.kernel.fifo.count() == 0);
    try expectFootprint(memory);
}

/// Restartable sequences from ring 3 (the CPU kept in the area, a
/// critical section aborted by a signal, a forked child's registration),
/// two copies at once; nothing left behind.
fn restartableSequences() TestError!void {
    _ = helpers.runProgram("/test/rseq"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/rseq") orelse return error.Failed;
    if (code != 0) report("/test/rseq failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/rseq"));
    try expectFootprint(memory);
}

/// Users and groups from ring 3, two copies at once.
fn identities() TestError!void {
    _ = helpers.runProgram("/test/ids"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/ids") orelse return error.Failed;
    if (code != 0) report("/test/ids failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/ids"));
    try expectFootprint(memory);
}

/// Linux's credentials from ring 3 (`cred.zig`), two copies at once;
/// nothing left behind (the 65536 groups among it).
fn credentials() TestError!void {
    _ = helpers.runProgram("/test/creds"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/creds") orelse return error.Failed;
    if (code != 0) report("/test/creds failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/creds"));
    try expectFootprint(memory);
}

/// Who is at the other end of a Unix-domain socket and who sent a
/// message, from ring 3 (`unix.zig`), two copies at once; nothing left
/// behind (the groups' lists the sockets held among it).
fn peerCredentials() TestError!void {
    _ = helpers.runProgram("/test/peercreds"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/peercreds") orelse return error.Failed;
    if (code != 0) report("/test/peercreds failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/peercreds"));
    try expectFootprint(memory);
}

/// Unix-domain `SOCK_SEQPACKET` sockets from ring 3 (`unix.zig`); nothing
/// left behind.
fn seqpacketProgram() TestError!void {
    _ = helpers.runProgram("/test/seqpacket"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/seqpacket") orelse return error.Failed;
    if (code != 0) report("/test/seqpacket failed check", code);
    try check(code == 0);
    try expectFootprint(memory);
}

/// Device events from ring 3 (`netlink.zig`, `uevent.zig`): the kernel's
/// for writes to the card's `uevent` file, programs' to group 2 and to a
/// port, who may send, filters, views. One copy: the kernel's events go
/// to every listener. Nothing left behind.
fn ueventProgram() TestError!void {
    _ = helpers.runProgram("/test/uevent"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/uevent") orelse return error.Failed;
    if (code != 0) report("/test/uevent failed check", code);
    try check(code == 0);
    try expectFootprint(memory);
}

/// Linux's capabilities from ring 3 (`cred.zig`), two copies at once;
/// nothing left behind.
fn capabilities() TestError!void {
    _ = helpers.runProgram("/test/caps"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/caps") orelse return error.Failed;
    if (code != 0) report("/test/caps failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/caps"));
    try expectFootprint(memory);
}

/// Profiles applied by the kernel at `execve`, from ring 3
/// (`/test/profiles`): a person's default, a program's files and network
/// whoever starts it, the network taken away, a person's keys neither
/// read nor sent, a script's own profile or its interpreter's, a running
/// program keeping the profile it started with, who may load and the
/// loader leaving out a wrong file; nothing left behind.
fn profilesProgram() TestError!void {
    // TIME-WAIT for a moment only, as in `socketsProgram`: its loopback
    // connections are gone before the next case looks.
    root.kernel.net.stack.tcp_config.time_wait = 200;
    root.kernel.net.stack.tcp_config.fin_timeout = 2000;
    defer root.kernel.net.stack.tcp_config = .{};
    defer root.kernel.profiles.unload();
    _ = helpers.runProgram("/test/profiles"); // warm up: the heap may grow
    root.kernel.profiles.unload();
    try check(helpers.networkTcpSettled());
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/profiles") orelse return error.Failed;
    if (code != 0) report("/test/profiles failed check", code);
    try check(code == 0);
    root.kernel.profiles.unload();
    try check(helpers.networkTcpSettled()); // every connection closed and gone
    try expectFootprint(memory);
}

/// A session at login, from ring 3 (`/test/login`): the loginuid and
/// sessionid rules, then MyOS's `login` on pseudo-terminals with accounts
/// and a table of profiles of the test's own; nothing left behind.
fn loginProgram() TestError!void {
    defer root.kernel.profiles.unload();
    // Warm up: the heap may grow, and the first mount that can outlive
    // its table starts the releaser (`blockfs.startReleaser`), made once
    // and kept; runs after the first add nothing.
    const first = helpers.runProgram("/test/login") orelse return error.Failed;
    root.kernel.profiles.unload();
    if (first != 0) report("/test/login failed check", first);
    try check(first == 0);
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/login") orelse return error.Failed;
    if (code != 0) report("/test/login failed check", code);
    try check(code == 0);
    root.kernel.profiles.unload();
    try expectFootprint(memory);
}

/// The ready profiles run what they are for as it runs without them:
/// the fixtures' self-contained .NET program in "dotnet-app", the Go
/// program in "go-server" and a C program in "command", each with a
/// profile file that uses one, loaded by the loader and applied at the
/// `execve` `/test/profiles exec` makes; the exit statuses their own
/// cases expect.
fn readyProfiles() TestError!void {
    if (!helpers.haveFixtures(&.{ "dotnet-hello-app/hello", "go-hello-static", "musl-hello-static" })) return;
    if (!helpers.fileExists("/lib64/ld-linux-x86-64.so.2")) {
        root.print("  skipped: the image has no C library (scripts/fetch-sysroot.sh)\n", .{});
        return;
    }
    defer root.kernel.profiles.unload();
    const setup = helpers.runProgramArgs("/test/profiles", &.{ "/test/profiles", "ready-setup" }, &.{}) orelse return error.Failed;
    if (setup != 0) report("/test/profiles ready-setup failed check", setup);
    try check(setup == 0);
    defer _ = helpers.runProgramArgs("/test/profiles", &.{ "/test/profiles", "ready-done" }, &.{});
    const dotnet = helpers.runProgramArgs("/test/profiles", &.{ "/test/profiles", "exec", "/fixtures/dotnet-hello-app/hello", "self", "contained" }, &.{"GREETING=hi dotnet jit"}) orelse return error.Failed;
    if (dotnet != 2) report("dotnet-app: dotnet self-contained exit status", dotnet);
    try check(dotnet == 2);
    const go = helpers.runProgramArgs("/test/profiles", &.{ "/test/profiles", "exec", "/fixtures/go-hello-static", "from", "MyOS" }, &.{"GREETING=hi go"}) orelse return error.Failed;
    if (go != 3) report("go-server: go hello exit status", go);
    try check(go == 3);
    const c = helpers.runProgramArgs("/test/profiles", &.{ "/test/profiles", "exec", "/fixtures/musl-hello-static" }, &.{}) orelse return error.Failed;
    if (c != 1) report("command: musl hello exit status", c);
    try check(c == 1);
}

/// Set-user-ID and set-group-ID programs from ring 3 (`cred.exec`): the
/// IDs and capabilities they give, where they give nothing (`no_new_privs`,
/// a `nosuid` mount, a script, a view), and what clears the bits; two
/// copies at once; nothing left behind.
fn setidPrograms() TestError!void {
    _ = helpers.runProgram("/test/setid"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/setid") orelse return error.Failed;
    if (code != 0) report("/test/setid failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/setid"));
    try expectFootprint(memory);
}

/// A view narrowed by another thread between `execve`'s asking it about a
/// set-user-ID program's IDs and its ending the other threads
/// (`process.force_exec_race` puts the narrowing there): one that leaves
/// the owner out runs the program as its caller, built again (not
/// secure); one that still lists it runs it as the owner
/// (`/test/setid race-out`, `race-kept`).
fn setidRacedNarrowing() TestError!void {
    defer process.force_exec_race.store(0, .release);
    for ([_][]const u8{ "race-out", "race-kept" }) |mode| {
        process.force_exec_race.store(1, .release);
        const code = helpers.runProgramArgs("/test/setid", &.{ "/test/setid", mode }, &.{}) orelse return error.Failed;
        if (code != 0) report("/test/setid race failed check", code);
        try check(code == 0);
        // The narrowing fell into the window.
        try check(process.force_exec_race.load(.acquire) == 3);
    }
}

/// Who may read, write, run and search what, from ring 3, at `/tmp`
/// (`permission.zig`): the owner's, group's and others' bits, the
/// walk's search permission, making and removing in a directory, the
/// sticky bit, `execve`, `access` by the real IDs, capabilities kept or
/// dropped; two copies at once; nothing left behind.
fn permissions() TestError!void {
    _ = helpers.runProgram("/test/perms"); // warm up: the heap may grow
    _ = helpers.runPair("/test/perms");
    root.kernel.fs.tmpfs.reserve(256) catch return error.Failed;
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/perms") orelse return error.Failed;
    if (code != 0) report("/test/perms failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/perms"));
    try check(helpers.tmpBlocksUsed() == 0);
    root.kernel.fs.tmpfs.reserve(256) catch return error.Failed;
    try expectFootprint(memory);
}

/// Descriptors of a name only (`O_PATH`) from ring 3 (`/test/opath`):
/// nothing opened by one (a file, a FIFO, a device: the display has no
/// open file left and none was its master), what works on one and what
/// is `EBADF`, a link itself with `O_NOFOLLOW`, and no way around a
/// permission, a right or a view; nothing left behind.
fn pathDescriptors() TestError!void {
    _ = helpers.runProgram("/test/opath"); // warm up: the heap may grow
    root.kernel.fs.tmpfs.reserve(256) catch return error.Failed;
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/opath") orelse return error.Failed;
    if (code != 0) report("/test/opath failed check", code);
    try check(code == 0);
    try check(root.kernel.drm.counts().files == 0);
    try check(helpers.tmpBlocksUsed() == 0);
    root.kernel.fs.tmpfs.reserve(256) catch return error.Failed;
    try expectFootprint(memory);
}

/// `RLIMIT_FSIZE` from ring 3 (`/test/fsize`): a write cut at the limit,
/// then `EFBIG` and `SIGXFSZ` (caught, ignored and by default the end),
/// from every call that writes or grows a file; nothing of it for a pipe,
/// a socket or a device; nothing left behind in `/tmp`.
fn fileSizeLimit() TestError!void {
    const code = helpers.runProgram("/test/fsize") orelse return error.Failed;
    if (code != 0) report("/test/fsize failed check", code);
    try check(code == 0);
    try check(helpers.tmpBlocksUsed() == 0);
}

/// `/test/perms` on the myfs partition mounted at /mnt: the same rules
/// where the owners and bits are kept on a disk.
fn myfsPermissions() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try check(myfs_cases.onThread(myfs_cases.mountNvme) == 0);
    const code = helpers.runProgramArgs("/test/perms", &.{ "/test/perms", "/mnt" }, &.{}) orelse 255;
    try check(myfs_cases.onThread(myfs_cases.unmountMnt) == 0);
    if (code != 0) report("/test/perms /mnt failed check", code);
    try check(code == 0);
}

/// What a path a program gives comes to, from ring 3, at `/tmp`
/// (`vfs.walkGiven`): `.`, `..` and doubled slashes, `..` after a link
/// and across a mount point, a path that ends in `/.` after a link, the
/// errors of path_resolution(7), a view not left by `..`, and the path
/// of a file and of a working directory told plain; two copies at once;
/// nothing left behind.
fn pathsAsGiven() TestError!void {
    _ = helpers.runProgram("/test/paths"); // warm up: the heap may grow
    _ = helpers.runPair("/test/paths");
    root.kernel.fs.tmpfs.reserve(256) catch return error.Failed;
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/paths") orelse return error.Failed;
    if (code != 0) report("/test/paths failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/paths"));
    try check(helpers.tmpBlocksUsed() == 0);
    root.kernel.fs.tmpfs.reserve(256) catch return error.Failed;
    try expectFootprint(memory);
}

/// `/test/paths` on the myfs partition mounted at /mnt: the same paths
/// through a filesystem on a disk.
fn myfsPathsAsGiven() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try check(myfs_cases.onThread(myfs_cases.mountNvme) == 0);
    const code = helpers.runProgramArgs("/test/paths", &.{ "/test/paths", "/mnt" }, &.{}) orelse 255;
    try check(myfs_cases.onThread(myfs_cases.unmountMnt) == 0);
    if (code != 0) report("/test/paths /mnt failed check", code);
    try check(code == 0);
}

/// Identities bound to views from ring 3, two copies at once; nothing
/// left behind.
fn viewIdentities() TestError!void {
    _ = helpers.runProgram("/test/viewids"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/viewids") orelse return error.Failed;
    if (code != 0) report("/test/viewids failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/viewids"));
    try expectFootprint(memory);
}

/// Rights on descriptors from ring 3, two copies at once.
fn rights() TestError!void {
    _ = helpers.runProgram("/test/rights"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/rights") orelse return error.Failed;
    if (code != 0) report("/test/rights failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/rights"));
    try expectFootprint(memory);
}

/// Rights taken back from ring 3 (`revoke.zig`): an open file revoked
/// in every copy, calls waiting in it ended, `EVIOCREVOKE` and DRM
/// master as Linux has them; nothing left behind, DRM's state too.
fn revoked() TestError!void {
    input_cases.ps2(); // the keyboard it revokes, as the kernel finds it
    _ = helpers.runProgram("/test/revoke"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/revoke") orelse return error.Failed;
    if (code != 0) report("/test/revoke failed check", code);
    try check(code == 0);
    try expectChecks("DRM left behind", drm_cases.nothingOpen());
    try expectFootprint(memory);
}

/// Views from ring 3, two copies at once; nothing left behind.
fn views() TestError!void {
    _ = helpers.runProgram("/test/view"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/view") orelse return error.Failed;
    if (code != 0) report("/test/view failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/view"));
    try expectFootprint(memory);
}

/// A root of its own from ring 3 (`chroot`, `pivot_root`,
/// `myos_view_move`), two copies at once; nothing left behind, the
/// mounts they made (the new root's, the old root's at `put_old`) taken
/// apart once their processes ended.
fn viewMoves() TestError!void {
    const slots = root.kernel.vfs.slotsInUse();
    _ = helpers.runProgram("/test/moves"); // warm up: the heap may grow
    try mountsGone(slots);
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/moves") orelse return error.Failed;
    if (code != 0) report("/test/moves failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/moves"));
    try mountsGone(slots);
    try expectFootprint(memory);
}

/// Views and abstract Unix-domain names from ring 3, two copies at once;
/// nothing left behind (a socket lets go of the view it was bound in).
fn viewAbstractNames() TestError!void {
    _ = helpers.runProgram("/test/abstract"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/abstract") orelse return error.Failed;
    if (code != 0) report("/test/abstract failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/abstract"));
    try expectFootprint(memory);
}

/// Advisory file locks from ring 3, two copies at once; none left behind.
fn fileLocks() TestError!void {
    _ = helpers.runProgram("/test/flock"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/flock") orelse return error.Failed;
    if (code != 0) report("/test/flock failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/flock"));
    try check(root.kernel.flock.count() == 0);
    try check(root.kernel.reclock.count() == 0);
    try expectFootprint(memory);
}

/// Real-time signals queued with their values, `rt_sigtimedwait`,
/// `signalfd`, from ring 3; nothing left behind.
fn queuedSignals() TestError!void {
    _ = helpers.runProgram("/test/sigqueue"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/sigqueue") orelse return error.Failed;
    if (code != 0) report("/test/sigqueue failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/sigqueue"));
    try expectFootprint(memory);
}

/// pidfds from ring 3: a child waited for and signalled through its
/// descriptor and no later one, `CLONE_PIDFD`; nothing left behind (the
/// handles go with their processes and descriptors).
fn pidfds() TestError!void {
    _ = helpers.runProgram("/test/pidfd"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/pidfd") orelse return error.Failed;
    if (code != 0) report("/test/pidfd failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/pidfd"));
    try expectFootprint(memory);
}

/// Every system call from ring 3 with arguments whose result Linux
/// documents: mostly the error numbers.
fn documentedErrors() TestError!void {
    const code = helpers.runProgram("/test/errors") orelse return error.Failed;
    if (code != 0) report("/test/errors failed row", code);
    try check(code == 0);
}

/// Job control from ring 3: stopping and continuing children, what
/// `wait4` and `SIGCHLD` say of it, the terminal's background rules.
/// Not run in pairs: the terminal's foreground group is one for all.
fn jobControl() TestError!void {
    _ = helpers.runProgram("/test/jobs"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const processes = helpers.processCount();
    const code = helpers.runProgram("/test/jobs") orelse return error.Failed;
    if (code != 0) report("/test/jobs failed check", code);
    try check(code == 0);
    try check(helpers.processCount() == processes);
    try expectFootprint(memory);
}

/// The APIC timer: in TSC-deadline mode where the CPU has it and the TSC
/// is the clock, in count mode otherwise (`apic.timerOneShot`); either way
/// a sleep of a few ticks takes them, not less, and the timer interrupt
/// that ends it is set for its deadline, not a tick later. (How late that
/// interrupt then comes is the host's: a virtual CPU held up for 15 ms
/// made a sleep of 3 ticks take 4.5 by the clock.) And the timer comes
/// when it was set for by the clock, a tenth either way at worst
/// (`helpers.timerAgainstClock`). A timer a month away is set, not an
/// overflow. Run in the FXSAVE scenario too, whose
/// CPU has no TSC-deadline mode.
fn apicTimerMode() TestError!void {
    const apic = root.arch.x86_64.apic;
    const clock = root.kernel.clock;
    const timer = root.kernel.timer;
    const want: @TypeOf(apic.timerMode()) = if (apic.hasTscDeadline() and clock.tscHz() != 0) .tsc_deadline else .count;
    if (apic.timerMode() != want) report("APIC timer mode, 0 TSC deadline, 1 count:", @backingInt(apic.timerMode()));
    try check(apic.timerMode() == want);
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    for (0..5) |_| {
        const seen = helpers.sleepSeen(3);
        // From somewhere in a tick: more than two.
        if (seen.took_ns <= 2 * timer.NS_PER_TICK) report("ns a sleep of 3 ticks took", seen.took_ns);
        if (!seen.onTime()) report("ns after its deadline the interrupt that ended a sleep was set for", seen.came_for_ns - seen.due_ns);
        try check(seen.took_ns > 2 * timer.NS_PER_TICK and seen.onTime());
    }
    // A timer a month away and more, as a program's wait with a timeout
    // of `INT_MAX` milliseconds sets one: the count mode's count is the
    // most its 32 bits hold, not an overflow; and the timer set so, then
    // set again for the next tick, still comes.
    try check(apic.oneShotCount(100_000, std.math.maxInt(u64)) == std.math.maxInt(u32));
    try check(apic.oneShotCount(100_000, 2_147_483_647 * std.time.ns_per_ms) == std.math.maxInt(u32));
    try check(apic.oneShotCount(100_000, 1) == 1);
    try check(apic.oneShotCount(100_000, 1_000_000) == 100_000);
    {
        const flags = root.arch.x86_64.cpu.saveAndDisableInterrupts();
        apic.timerOneShot(std.math.maxInt(u64) / 2);
        timer.arm(.running);
        root.arch.x86_64.cpu.restoreInterrupts(flags);
    }
    const after = helpers.sleepSeen(3);
    try check(after.took_ns > 2 * timer.NS_PER_TICK and after.onTime());
    // And the timer against the clock, which what the kernel says it set
    // its timer for (`onTime`) cannot show: a rate measured wrong, or a
    // timer set in the wrong unit, comes early or late every time.
    var rate: helpers.TimerRate = .{};
    const off = helpers.timerAgainstClock(&rate);
    if (off != 0) reportTimerRate(rate);
    try check(off == 0);
}

/// Pseudo-terminals from ring 3 (`/test/pty`): typing on the master and
/// reading on the slave, the controlling terminal, Ctrl+C, the hang-up,
/// a shell driven through one. Nothing is left behind.
fn pseudoTerminals() TestError!void {
    _ = helpers.runProgram("/test/pty"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const processes = helpers.processCount();
    const code = helpers.runProgram("/test/pty") orelse return error.Failed;
    if (code != 0) report("/test/pty failed check", code);
    try check(code == 0);
    try check(helpers.processCount() == processes);
    try expectFootprint(memory);
}

/// The clocks: in the kernel, the monotonic clock against the HPET and in
/// step on every CPU; from ring 3, sleeps and the wall clock.
fn clocks() TestError!void {
    const failed = helpers.clockChecks();
    reportClockCheck(failed);
    try check(failed == 0);
    const code = helpers.runProgram("/test/clock") orelse return error.Failed;
    if (code != 0) report("/test/clock failed check", code);
    try check(code == 0);
}

/// kvmclock, under KVM, whatever the monotonic clock is: in the kernel as
/// the clock is checked (where KVM does not say the CPUs' TSCs are in
/// step it is the clock, and `clocks` checks it then too). Nothing to
/// check elsewhere.
fn kvmclock() TestError!void {
    const failed = helpers.kvmclockChecks();
    reportClockCheck(failed);
    try check(failed == 0);
}

/// The watch over the TSC, where it runs (QEMU's `-cpu max` without KVM:
/// a TSC the CPU does not say is invariant). Half a second into a program
/// that reads the clock through the vDSO (`/test/clock_watch`), the TSC
/// as the watch reads it is made to run a fifth fast, as a TSC that
/// parted from the HPET would: the watch leaves the TSC for the HPET at
/// its next look that counts, while the program runs (it reads until it
/// sees that in the vDSO's page), and the program sees
/// the time go on without a step back, from the vDSO and from the system
/// call; the vDSO says the TSC is not the clock from then on. The TSC is
/// made the clock again after, for the cases that follow. Nothing to
/// check where the TSC is not watched.
fn tscWatch() TestError!void {
    const clock = root.kernel.clock;
    if (!clock.watching()) return;
    tsc_watch_skewed.store(false, .release);
    _ = root.kernel.thread.spawn(skewTscLater, null) catch return error.Failed;
    const before = clock.nanos();
    const code = helpers.runProgram("/test/clock_watch");
    const after = clock.nanos();
    var waited: u32 = 0;
    while (!tsc_watch_skewed.load(.acquire) and waited < 5000) : (waited += 10) root.kernel.timer.sleepMs(10);
    const left = clock.testLeftAt();
    const tsc_after = clock.usingTsc();
    const vdso_tsc = clock.vdsoState().tsc;
    clock.testRestoreTsc();
    if (code) |c| {
        if (c != 0) report("/test/clock_watch failed check", c);
    }
    try check(code == 0);
    if (tsc_after or vdso_tsc) report("the TSC still the clock after the watch's look (1: in the vDSO)", @intFromBool(vdso_tsc));
    try check(!tsc_after and !vdso_tsc);
    if (left <= before or left >= after) report("the TSC left at ns, after the program's start by", left -% before);
    try check(left > before and left < after);
}

var tsc_watch_skewed = std.atomic.Value(bool).init(false);

fn skewTscLater() void {
    root.kernel.timer.sleepMs(500);
    root.kernel.clock.testSkewWatch();
    tsc_watch_skewed.store(true, .release);
}

/// What a failing check of `helpers.clockChecks` saw.
fn reportClockCheck(failed: u32) void {
    if (failed != 0) report("clock check", failed);
    if (failed == 1) {
        const seen = helpers.clock_check_seen;
        report("clock ns over the sleep", seen.dc);
        report("HPET ns over the sleep", seen.dh);
        report("ns the clock and HPET readings could be apart", seen.gaps);
    }
    if (failed == 3) {
        const seen = helpers.clock_check_seen;
        report("clock readings that went back", seen.backwards);
        report("clock went back at most ns", seen.back_ns);
        report("  read on CPU", seen.back_cpu);
        report("  after a later time read on CPU", seen.ahead_cpu);
    }
}

/// `execve`: arguments, environment, descriptors and signal actions across
/// it; failures that keep the program; `vfork` with it; scripts; a
/// process with several threads. Nothing left behind.
fn execProgram() TestError!void {
    _ = helpers.runProgram("/test/exec"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const processes = helpers.processCount();
    const code = helpers.runProgram("/test/exec") orelse return error.Failed;
    if (code != 0) report("/test/exec failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/exec"));
    try check(helpers.processCount() == processes);
    try expectFootprint(memory);
}

/// Programs that set their own FS and GS base (`wrfsbase`, `wrgsbase`):
/// kept across switches and reported by `arch_prctl`; and a kernel-looking
/// GS base at a debug exception in the syscall entry does not fool the
/// kernel. Where the CPU has no FSGSBASE, there is nothing to run.
fn fsgsbase() TestError!void {
    const code = helpers.runProgram("/test/fsgsbase") orelse return error.Failed;
    if (code == 1) return; // not offered here
    if (code != 0) report("/test/fsgsbase failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/fsgsbase"));
    // The trap kills it (or there is none); the kernel carries on.
    const trapped = helpers.runProgramArgs("/test/fsgsbase", &.{ "fsgsbase", "kernel_gs" }, &.{}) orelse return error.Failed;
    if (trapped != 0 and trapped != 255 and trapped != 128 + 5) report("/test/fsgsbase kernel_gs exit status", trapped);
    try check(trapped == 0 or trapped == 255 or trapped == 128 + 5);
}

fn debugTrapEntry() TestError!void {
    const failed = helpers.debugTrapEntry();
    if (failed != 0) report("debug trap check", failed);
    try check(failed == 0);
}

/// True in the `tests_fxsave` scenario, where QEMU hides XSAVE from the kernel.
var expect_fxsave = false;
/// True in the `hpet_off` scenario, where the machine has no HPET at all.
var expect_hpet_off = false;
/// CPUs the scenario's machine has.
var expect_cpus: usize = 1;

/// Every CPU of the machine is up, with state of its own, set up alike.
fn cpus() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    const failed = helpers.cpuChecks(expect_cpus);
    if (failed == 9 or failed == 10) {
        // A sleep of ten ticks that was shorter, or ended by an interrupt
        // set for later than its deadline: how long, and by whose timer
        // interrupt it ended.
        const seen = helpers.cpu_sleep_seen;
        report("the sleep of 10 ticks took (ticks)", seen.ticks);
        report("and by the clock (ms)", seen.ms);
        report("ended by the timer interrupt of CPU", seen.fired_on);
        report("which was set for this long after its deadline (us)", seen.set_late_us);
        report("the sleeper woke on CPU", seen.woke_on);
        report("the timers count per ms", seen.apic_per_ms);
    }
    if (failed == 11) reportTimerRate(helpers.cpu_timer_rate);
    try expectChecks("CPU", failed);
}

/// What `helpers.timerAgainstClock` saw, for a failed check of it.
fn reportTimerRate(rate: helpers.TimerRate) void {
    report("the timer set for (us)", helpers.TIMER_ASK_NS / 1000);
    report("samples", rate.samples);
    report("its interrupt seen pending at the soonest after (us)", rate.shortest_ns / 1000);
    report("and last seen not pending at the soonest after (us)", rate.best_ns / 1000);
    report("the timers count per ms", root.arch.x86_64.apic.ticks_per_ms);
}

/// What a Linux program relies on at startup and in its first calls: the
/// initial stack, the FS and GS base (kept apart for two programs running
/// at once), `writev`, `ioctl`, `set_tid_address`, `exit_group`.
fn linuxStartup() TestError!void {
    const code = helpers.runProgramArgs("/test/linux_abi", &.{ "abi", "x y", "" }, &.{"A=1"}) orelse return error.Failed;
    if (code != 0) report("/test/linux_abi failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/linux_abi"));
    // Arguments that do not fit are refused, and nothing is started.
    const memory = helpers.footprint();
    try check(helpers.argumentsTooLong());
    try expectFootprint(memory);
}

/// Memory on demand: `mmap`, `munmap`, `mprotect`, `madvise`, `brk`, a
/// multi-gigabyte reservation committed piece by piece, a stack that
/// grows; faults that kill only the program; and nothing left behind.
fn userMemory() TestError!void {
    helpers.setLateFaultCall(true); // a fault for a page that went meanwhile
    defer helpers.setLateFaultCall(false);
    _ = helpers.runProgram("/test/vm"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/vm") orelse return error.Failed;
    if (code != 0) report("/test/vm failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/vm")); // two address spaces at once
    try check(helpers.runProgramArgs("/test/vm", &.{ "vm", "deep" }, &.{}) == 0);
    // What a program is killed for.
    inline for (.{ "none", "readonly", "unmapped", "stack", "pasteof", "filereadonly" }) |mode| {
        const status = helpers.runProgramArgs("/test/vm", &.{ "vm", mode }, &.{}) orelse return error.Failed;
        if (status != 255) report("/test/vm " ++ mode ++ " exit status", status);
        try check(status == 255);
    }
    // A process that uses up its memory limit is the only casualty: it
    // asks for 1 GiB and may have 16 MiB.
    const oom = helpers.runProgramLimitedArgs("/test/vm", &.{ "vm", "oom" }, .{ .max_pages = 4096 }) orelse return error.Failed;
    if (oom != 255) report("/test/vm oom exit status", oom);
    try check(oom == 255);
    try check(helpers.runProgram("/test/hello") == 0); // the kernel is fine
    try expectFootprint(memory);
    try check(pmm.consistent());
}

/// A C program built for Linux and linked against musl, with nothing of
/// MyOS in it, runs: it finds its arguments and environment, prints them
/// through its own `printf`, and exits with its number of arguments. The
/// host script checks what it printed.
fn muslHello() TestError!void {
    if (!helpers.haveFixtures(&.{"musl-hello-static"})) return;
    const memory = helpers.footprint();
    const code = helpers.runProgramArgs(
        "/fixtures/musl-hello-static",
        &.{ "musl-hello", "one", "two words" },
        &.{ "GREETING=hi", "EMPTY=" },
    ) orelse return error.Failed;
    if (code != 3) report("musl hello exit status", code);
    try check(code == 3);
    // With no arguments given it gets its path as the only one.
    try check(helpers.runProgram("/fixtures/musl-hello-static") == 1);
    try expectFootprint(memory);
}

/// Position-independent programs built for Linux run (a C program and a
/// Rust program, each a static PIE that relocates itself), at an address
/// that is different every time unless the layout is fixed.
fn positionIndependent() TestError!void {
    if (!helpers.haveFixtures(&.{"musl-hello-static-pie"})) return;
    const memory = helpers.footprint();
    const c = helpers.runProgramArgs("/fixtures/musl-hello-static-pie", &.{ "musl-hello-pie", "one", "two words" }, &.{"GREETING=hi pie"}) orelse return error.Failed;
    if (c != 3) report("musl static-pie exit status", c);
    try check(c == 3);
    if (helpers.haveFixtures(&.{"rust-hello-static-pie"})) {
        const r = helpers.runProgramArgs("/fixtures/rust-hello-static-pie", &.{ "rust-hello-pie", "from", "MyOS" }, &.{"GREETING=hi rust pie"}) orelse return error.Failed;
        if (r != 3) report("rust static-pie exit status", r);
        try check(r == 3);
    }

    // Where it is put: the same place with the layout fixed, another one
    // each time otherwise, always on a page boundary within the range.
    const path = "/fixtures/musl-hello-static-pie";
    const fixed = helpers.entryOf(path, false) orelse return error.Failed;
    try check(helpers.entryOf(path, false) == fixed);
    try check(fixed >= helpers.PIE_BASE and fixed - helpers.PIE_BASE < 0x10_0000);
    var seen: [4]u64 = undefined;
    for (&seen, 0..) |*s, i| {
        s.* = helpers.entryOf(path, true) orelse return error.Failed;
        try check(s.* >= fixed and (s.* - fixed) % 4096 == 0);
        try check((s.* - fixed) / 4096 < helpers.PIE_RANDOM_PAGES);
        for (seen[0..i]) |other| try check(other != s.*);
    }
    try expectFootprint(memory);
}

/// A program that names an interpreter is not run itself: the
/// interpreter is loaded beside it and started. Here the "interpreter"
/// is a C program that prints its arguments and exits with their number,
/// first as a position-independent one, then as one for fixed addresses;
/// the program that names it is never run, but its headers are mapped, as
/// a real program's are: a C library reads them (`AT_PHDR`).
fn elfInterpreter() TestError!void {
    if (!helpers.haveFixtures(&.{ "musl-hello-static", "musl-hello-static-pie" })) return;
    _ = helpers.runImage(buildElf(.{ .offset = 0, .filesz = 0x1000, .phnum = 2, .interp = "/fixtures/musl-hello-static-pie" })); // warm up
    const memory = helpers.footprint();
    try check(helpers.runImage(buildElf(.{ .offset = 0, .filesz = 0x1000, .phnum = 2, .interp = "/fixtures/musl-hello-static-pie" })) == 1);
    try check(helpers.runImage(buildElf(.{ .offset = 0, .filesz = 0x1000, .phnum = 2, .interp = "/fixtures/musl-hello-static" })) == 1);
    // And a position-independent program with an interpreter.
    try check(helpers.runImage(buildElf(.{ .typ = 3, .vaddr = 0, .entry = 0, .offset = 0, .filesz = 0x1000, .phnum = 2, .interp = "/fixtures/musl-hello-static-pie" })) == 1);
    try expectFootprint(memory);
}

/// A dynamically linked C program runs: the kernel loads the dynamic
/// loader the program names, and the loader maps the C library from its
/// file and starts the program. The loader and the library are glibc's
/// (`scripts/fetch-sysroot.sh`); an image built without them has nothing
/// to load the program with, and the test says so.
fn dynamicHello() TestError!void {
    if (!helpers.haveFixtures(&.{"glibc-hello-dynamic"})) return;
    const path = "/fixtures/glibc-hello-dynamic";
    if (!helpers.fileExists("/lib64/ld-linux-x86-64.so.2")) {
        root.print("  skipped: the image has no C library (scripts/fetch-sysroot.sh)\n", .{});
        return;
    }
    _ = helpers.runProgram(path); // warm up: the heap may grow
    const memory = helpers.footprint();
    helpers.traceUnknownSyscalls(true);
    defer helpers.traceUnknownSyscalls(false);
    const code = helpers.runProgramArgs(path, &.{ "hello-dynamic", "linked", "at run time" }, &.{"GREETING=hi dynamic"}) orelse return error.Failed;
    if (code != 3) report("dynamically linked hello exit status", code);
    try check(code == 3);
    try check(helpers.runPairExpect(path, 1)); // two at once
    try expectFootprint(memory);
}

/// A .NET program published the ordinary way for Linux, ahead of time
/// (`dotnet publish -r linux-x64 -p:PublishAot=true`): dynamically
/// linked against glibc, position independent. Nothing of MyOS went into
/// building it.
fn dotnetAot() TestError!void {
    if (!helpers.haveFixtures(&.{"dotnet-hello-aot"})) return;
    const path = "/fixtures/dotnet-hello-aot";
    if (!helpers.fileExists("/lib64/ld-linux-x86-64.so.2")) {
        root.print("  skipped: the image has no C library (scripts/fetch-sysroot.sh)\n", .{});
        return;
    }
    _ = helpers.runProgramArgs(path, &.{"dotnet-hello-aot"}, &.{}); // warm up: the heap may grow
    const memory = helpers.footprint();
    helpers.traceUnknownSyscalls(true);
    defer helpers.traceUnknownSyscalls(false);
    const code = helpers.runProgramArgs(path, &.{ "dotnet-hello-aot", "stock", "build" }, &.{"GREETING=hi dotnet aot"}) orelse return error.Failed;
    if (code != 2) report("dotnet aot exit status", code);
    try check(code == 2);
    try check(helpers.runPairExpect(path, 0)); // two runtimes at once
    try expectFootprint(memory);
}

/// A .NET program as `dotnet publish -r linux-x64 --self-contained`
/// leaves it: a folder with a small host program, the runtime with its
/// JIT compiler as shared libraries, and the program as an assembly.
///
/// The host finds its own file through `/proc/self/exe` and the folder it
/// is in, loads `libhostfxr.so`, `libhostpolicy.so` and `libcoreclr.so`
/// from it; the runtime maps the assemblies, compiles the program's code
/// with `libclrjit.so` into memory it then runs, and collects garbage
/// with eight managed threads running.
fn dotnetSelfContained() TestError!void {
    if (!helpers.haveFixtures(&.{"dotnet-hello-app/hello"})) return;
    const path = "/fixtures/dotnet-hello-app/hello";
    if (!helpers.fileExists("/lib64/ld-linux-x86-64.so.2")) {
        root.print("  skipped: the image has no C library (scripts/fetch-sysroot.sh)\n", .{});
        return;
    }
    _ = helpers.runProgramArgs(path, &.{path}, &.{}); // warm up: the heap may grow
    const memory = helpers.footprint();
    helpers.traceUnknownSyscalls(true);
    defer helpers.traceUnknownSyscalls(false);
    const code = helpers.runProgramArgs(path, &.{ path, "self", "contained" }, &.{"GREETING=hi dotnet jit"}) orelse return error.Failed;
    if (code != 2) report("dotnet self-contained exit status", code);
    try check(code == 2);
    try check(helpers.runPairExpect(path, 0)); // two runtimes at once
    try expectFootprint(memory); // code heaps, mapped assemblies, threads: all gone
}

/// The .NET runtime's diagnostics port: a real server at the other end of
/// a Unix-domain socket. `/test/dotnetdiag` starts the self-contained
/// fixture told to wait for a diagnostics client, finds its socket in
/// `/tmp`, asks it who it is and tells it to go on, as `dotnet-counters`
/// would; then the program runs.
fn dotnetDiagnostics() TestError!void {
    if (!helpers.haveFixtures(&.{"dotnet-hello-app/hello"})) return;
    if (!helpers.fileExists("/lib64/ld-linux-x86-64.so.2")) {
        root.print("  skipped: the image has no C library (scripts/fetch-sysroot.sh)\n", .{});
        return;
    }
    const args = [_][]const u8{ "dotnetdiag", "/fixtures/dotnet-hello-app/hello" };
    _ = helpers.runProgramArgs("/test/dotnetdiag", &args, &.{}); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgramArgs("/test/dotnetdiag", &args, &.{}) orelse return error.Failed;
    if (code != 0) report("/test/dotnetdiag failed check", code);
    try check(code == 0);
    try expectFootprint(memory); // the socket's name in /tmp and its buffers went with the runtime
}

/// A .NET app rather than a hello-world (`tests/fixtures/src/dotnet-realapp`):
/// the generic host with its configuration in `/tmp`, reloaded when the
/// file changes; a `FileSystemWatcher`; `File.Copy`; a named `Mutex` (a
/// file of `/tmp` mapped shared, a robust futex in it) held while a child
/// it starts with `Process.Start` tries for it; the console in raw mode.
/// It checks itself: exit 0, and the host script finds its last line.
fn dotnetRealApp() TestError!void {
    if (!helpers.haveFixtures(&.{"dotnet-realapp/realapp"})) return;
    const path = "/fixtures/dotnet-realapp/realapp";
    if (!helpers.fileExists("/lib64/ld-linux-x86-64.so.2")) {
        root.print("  skipped: the image has no C library (scripts/fetch-sysroot.sh)\n", .{});
        return;
    }
    helpers.traceUnknownSyscalls(true);
    defer helpers.traceUnknownSyscalls(false);
    // A home that can be written: the test image's cannot (it is the
    // archive in memory), and the runtime keeps per-user state there.
    const code = helpers.runProgramArgs(path, &.{path}, &.{ "TMPDIR=/tmp", "HOME=/tmp" }) orelse return error.Failed;
    if (code != 0) report("dotnet real app: checks that failed", code);
    try check(code == 0);
    // Its file watchers went with it.
    if (root.kernel.inotify.count() != 0) report("inotify instances left", root.kernel.inotify.count());
    try check(root.kernel.inotify.count() == 0);
}

/// Real programs from Debian, unchanged (`tests/fixtures/debian`), run by
/// a script of checks in busybox's shell (`tests/compat/<script>.sh`),
/// which prints a line for each failing check and exits with how many
/// failed. Every call the kernel does not know is logged meanwhile (and
/// fails the run: `test-qemu.sh`).
fn compatScript(script: []const u8, needs: []const []const u8) TestError!void {
    for (needs) |path| {
        if (!helpers.fileExists(path)) {
            root.print("  skipped: the image has no {s} (tests/fixtures/debian)\n", .{path});
            return;
        }
    }
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/test/compat/{s}.sh", .{script}) catch return error.Failed;
    helpers.traceUnknownSyscalls(true);
    defer helpers.traceUnknownSyscalls(false);
    const processes = helpers.processCount();
    const code = helpers.runProgramArgs("/usr/bin/busybox", &.{ "sh", path }, &.{"TMPDIR=/tmp"}) orelse return error.Failed;
    if (code != 0) report("compatibility checks that failed", code);
    try check(code == 0);
    try check(helpers.processCount() == processes);
}

/// The real-time interval timers (`alarm`, `setitimer`, `getitimer`) and
/// the `SIGALRM` they send: one shot and repeating, cancelled, a sleep a
/// signal ends with `EINTR`, and what `fork` and `execve` do with the
/// alarm (`/test/itimer`).
fn itimers() TestError!void {
    try expectProgram("/test/itimer");
}

/// CPU time counted and told (`/test/cputime`): the two CPU-time clocks
/// against a busy loop and a sleep, another thread's and a process's
/// clock by ID, user and system time apart in `getrusage`, `times` and
/// `/proc/self/stat`, a child's after `wait4`, `ITIMER_VIRTUAL` and
/// `ITIMER_PROF`, and `RLIMIT_CPU` (`SIGXCPU`, then `SIGKILL`).
fn cpuTime() TestError!void {
    try expectProgram("/test/cputime");
}

/// Timers at their time, not at the next tick (`/test/hrtimer`): the
/// timer slack, sleeps of 200 µs to 15 ms, `poll`, `epoll_wait` and futex
/// timeouts of 1 ms, a timerfd every 2 ms, `setitimer` at 1 ms, sleeps on
/// several CPUs in order, and no interrupt for a timer cancelled.
fn hrtimers() TestError!void {
    try expectProgram("/test/hrtimer");
}

/// POSIX timers (`/test/posixtimer`): what is refused, IDs, one shot and
/// repeating on each clock, overruns, `SIGEV_NONE`, `SIGEV_THREAD_ID`,
/// CPU-time clocks, signals taken back, deletion while firing on several
/// CPUs, a process ending with timers firing, `fork`, `execve`,
/// `RLIMIT_SIGPENDING`, `/proc/self/timers`. No kernel timer of one left,
/// nor a process, nor memory.
fn posixTimers() TestError!void {
    _ = helpers.runProgram("/test/posixtimer"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const processes = helpers.processCount();
    const code = helpers.runProgram("/test/posixtimer") orelse return error.Failed;
    if (code != 0) report("/test/posixtimer failed check", code);
    try checkAt(@src(), code == 0);
    try checkAt(@src(), root.kernel.posix_timer.pendingKernelTimers() == 0);
    try checkAt(@src(), helpers.processCount() == processes);
    try expectFootprint(memory);
}

/// POSIX timers through the C libraries' own `timer_create`: a handler
/// with `SI_TIMER`, and `SIGEV_THREAD`, which glibc and musl each do
/// with a thread that waits for a signal of their own.
fn posixTimersC() TestError!void {
    var ran = false;
    if (helpers.haveFixtures(&.{"musl-posix-timers-static"})) {
        const code = helpers.runProgramArgs("/fixtures/musl-posix-timers-static", &.{"posix-timers"}, &.{}) orelse return error.Failed;
        if (code != 0) report("posix-timers (musl) exit status", code);
        try check(code == 0);
        ran = true;
    }
    if (helpers.haveFixtures(&.{"glibc-posix-timers-dynamic"})) {
        if (!helpers.fileExists("/lib64/ld-linux-x86-64.so.2")) {
            root.print("  skipped for glibc: the image has no C library (scripts/fetch-sysroot.sh)\n", .{});
        } else {
            helpers.traceUnknownSyscalls(true);
            defer helpers.traceUnknownSyscalls(false);
            const code = helpers.runProgramArgs("/fixtures/glibc-posix-timers-dynamic", &.{"posix-timers"}, &.{}) orelse return error.Failed;
            if (code != 0) report("posix-timers (glibc) exit status", code);
            try check(code == 0);
            ran = true;
        }
    }
    if (ran) try check(root.kernel.posix_timer.pendingKernelTimers() == 0);
}

/// What real programs found missing, each on its own (`/test/compat_abi`):
/// descriptor arguments read as `int`s, `/dev/zero`, `close_range`, a
/// blocked `SIGCHLD` kept for a signalfd with how the child ended.
fn compatAbi() TestError!void {
    try expectProgram("/test/compat_abi");
}

/// busybox's applets (`tests/compat/busybox.sh`): files, text, archives,
/// the shell, processes and signals, the network on the loopback.
fn compatBusybox() TestError!void {
    // TIME-WAIT is a minute: the httpd and nc checks leave connections in
    // it, and a later case's settled check would find them. A moment,
    // here, as in `socketsProgram`.
    root.kernel.net.stack.tcp_config.time_wait = 200;
    defer root.kernel.net.stack.tcp_config = .{};
    try compatScript("busybox", &.{"/usr/bin/busybox"});
}

/// Debian's `script` and tmux on the pseudo-terminals
/// (`tests/compat/terminals.sh`): a command's output recorded, a tmux
/// session with two windows, keys sent and the screen read back, a client
/// attached and detached.
fn compatTerminals() TestError!void {
    try compatScript("terminals", &.{ "/usr/bin/busybox", "/usr/bin/script", "/usr/bin/tmux", "/lib64/ld-linux-x86-64.so.2" });
}

/// The C, Rust and Go programs built the way a developer builds them, with
/// no flags: `gcc hello.c`, `cargo build --release`, `go build`. The first
/// two are linked against glibc. A toolchain built for newer CPUs (some
/// distributions') marks the C one as needing an x86-64-v4 CPU (AVX-512);
/// where the CPU has none, glibc's loader then refuses it, as on Linux.
fn plainBuilds() TestError!void {
    if (!helpers.haveFixtures(&.{ "c-hello-gcc", "go-hello-plain", "rust-hello-cargo" })) return;
    if (!helpers.fileExists("/lib64/ld-linux-x86-64.so.2")) {
        root.print("  skipped: the image has no C library (scripts/fetch-sysroot.sh)\n", .{});
        return;
    }
    _ = helpers.runProgram("/fixtures/rust-hello-cargo"); // warm up: the heap may grow
    const memory = helpers.footprint();
    helpers.traceUnknownSyscalls(true);
    defer helpers.traceUnknownSyscalls(false);
    const args = [_][]const u8{ "hello", "built", "plainly" };
    for ([_][]const u8{ "/fixtures/rust-hello-cargo", "/fixtures/go-hello-plain" }) |path| {
        const code = helpers.runProgramArgs(path, &args, &.{}) orelse return error.Failed;
        if (code != 3) report("plain build exit status", code);
        try check(code == 3);
    }
    const c = helpers.runProgramArgs("/fixtures/c-hello-gcc", &args, &.{}) orelse return error.Failed;
    // Whether it asks for x86-64-v4 depends on the machine it was built
    // on: where the CPU has that, it must run; where not, it runs or is
    // refused by glibc's loader (status 127), as on Linux.
    if (c == 127 and !helpers.cpuHasX86_64V4()) {
        root.print("  the gcc build asks for x86-64-v4 and this CPU is not: refused, as on Linux\n", .{});
    } else {
        if (c != 3) report("gcc build exit status", c);
        try check(c == 3);
    }
    try expectFootprint(memory);
}

/// Threads and futexes through the raw calls: a lock made of a futex,
/// each thread's own FS base, join through the exit announcement, wake
/// counts, timeouts, requeue; and the ways a threaded process ends.
fn threadsAndFutexes() TestError!void {
    _ = helpers.runProgram("/test/threads"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/threads") orelse return error.Failed;
    if (code != 0) report("/test/threads failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/threads"));
    // A thread ends the process while another sleeps for good; a thread's
    // fault kills them all; the last thread's status is the process's.
    inline for (.{ .{ "exitgroup", 7 }, .{ "fault", 255 }, .{ "mainexits", 5 } }) |mode| {
        const status = helpers.runProgramArgs("/test/threads", &.{ "threads", mode[0] }, &.{}) orelse return error.Failed;
        if (status != mode[1]) report("/test/threads " ++ mode[0] ++ " exit status", status);
        try check(status == mode[1]);
    }
    try expectFootprint(memory); // every thread, stack and futex waiter is gone
}

/// One address space changed by several threads at once (`/test/vmrace`):
/// faults racing `munmap` and `mmap` of the same range and of the ranges
/// beside it, `mprotect` with writers, mappings given addresses another
/// thread has just unmapped, `fork` meanwhile. The kernel's own checks
/// (the lock order, and that nothing is mapped over a range still being
/// flushed) run throughout; two copies at once; nothing left behind.
fn addressSpaceRaces() TestError!void {
    _ = helpers.runProgram("/test/vmrace"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/vmrace") orelse return error.Failed;
    if (code != 0) report("/test/vmrace failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/vmrace"));
    try expectFootprint(memory);
}

/// A device's memory, which only its mapping's hold keeps a process's
/// (a GPU blob's place, a claimed device's BAR), is given up only once
/// no CPU can reach it through the mapping any more: `/test/vmrace
/// device` reads a fake device's mapping on three threads while the
/// main thread unmaps it in each way, and the memory becomes another
/// program's as the last hold goes; every hold went after the page
/// tables had let go of the mapping.
fn deviceHoldAfterFlush() TestError!void {
    try check(helpers.setFakeDeviceCall(true));
    defer _ = helpers.setFakeDeviceCall(false);
    const code = helpers.runProgramArgs("/test/vmrace", &.{ "/test/vmrace", "device" }, &.{}) orelse return error.Failed;
    if (code != 0) report("/test/vmrace device failed check", code);
    const early = helpers.fake_early.load(.acquire);
    if (early != 0) report("device holds given up before the flush", early);
    try check(code == 0);
    try check(early == 0);
    try check(helpers.fake_releases.load(.acquire) >= 28); // 4 rounds of each: 1, 1 and 5 mappings
}

/// Descriptors that are more than files: the standard streams, `dup`,
/// pipes with their waiting and their ends; and a process that ends with
/// a thread asleep in a pipe takes the thread and the pipe with it.
fn descriptorsAndPipes() TestError!void {
    // (With 16 descriptors: it fills the table to see what happens then.)
    _ = helpers.runProgramLimited("/test/pipes", .{ .max_files = 16 }); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgramLimited("/test/pipes", .{ .max_files = 16 }) orelse return error.Failed;
    if (code != 0) report("/test/pipes failed check", code);
    try check(code == 0);
    try check(helpers.runPairLimited("/test/pipes", .{ .max_files = 16 }));
    const status = helpers.runProgramArgs("/test/pipes", &.{ "pipes", "blocked" }, &.{}) orelse return error.Failed;
    if (status != 9) report("/test/pipes blocked exit status", status);
    try check(status == 9);
    // Writing to a pipe nobody reads: SIGPIPE, which ends it by default.
    try check(helpers.runProgramArgs("/test/pipes", &.{ "pipes", "sigpipe" }, &.{}) == 128 + 13);
    try expectFootprint(memory); // open files and pipes are all gone
}

/// What a program finds besides plain files: directories, `/proc` about
/// itself, `/dev/null` and the random device, a descriptor table that
/// grows, a filesystem that says it is read-only; and the scheduling
/// calls a runtime makes.
fn filesAndProc() TestError!void {
    _ = helpers.runProgram("/test/files"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/files") orelse return error.Failed;
    if (code != 0) report("/test/files failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/files"));
    try expectFootprint(memory); // generated files and grown tables are freed
}

/// What `stat` says of every name of the tree (`/test/inodes`): no two
/// files with one device and inode number, a listing's numbers the ones
/// `stat` gives, each mount a device of its own as `mountinfo` says.
fn inodeNumbers() TestError!void {
    const code = helpers.runProgram("/test/inodes") orelse return error.Failed;
    if (code != 0) report("/test/inodes failed check", code);
    try check(code == 0);
}

/// A node of a PCI device that cannot be handed to a process
/// (`/test/pcidev none`).
fn pcidevNone() TestError!void {
    const code = helpers.runProgramArgs("/test/pcidev", &.{ "/test/pcidev", "none" }, &.{}) orelse return error.Failed;
    if (code != 0) report("/test/pcidev none failed check", code);
    try check(code == 0);
}

/// The `userdriver` scenario's: QEMU's `edu` device behind VT-d, driven
/// by `/test/pcidev` from ring 3 (what it checks is said there). Around
/// it: the device's configuration header and MSI as they were before
/// (the command register, the BARs, the interrupt line), the device not
/// claimed after, its IOMMU domain given back, and the faults its DMA
/// outside its memory made seen here too. Skipped where there is no such
/// device (every other scenario).
fn userDriver() TestError!void {
    const pcidev = root.kernel.pcidev;
    const pci = root.drivers.pci;
    const slot = for (pcidev.all()) |*s| {
        if (s.dev.vendor == 0x1234 and s.dev.device == 0x11e8) break s;
    } else {
        root.print("  skipped: no edu device behind an IOMMU\n", .{});
        return;
    };
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    var before: [16]u32 = undefined;
    for (&before, 0..) |*w, i| w.* = pci.read32(slot.dev, @intCast(i * 4));
    const msi_cap = root.drivers.msi.find(slot.dev) orelse return error.Failed;
    const msi_before = pci.read16(slot.dev, msi_cap + 2);
    const faults_before = slot.faults;
    const domains_before = root.drivers.iommu.domainsInUse();
    const path = slot.path[0..slot.path_len];
    // Under QEMU's `amd-iommu` the program allows for its telling
    // neither a fault's address nor its kind (`qemu_amd` there). Only
    // the host's scenario says so, through fw_cfg, which only QEMU has:
    // on a real machine every check is made.
    var said: [8]u8 = undefined;
    const amd = root.drivers.iommu.vendor() == .amdvi and fw_cfg.readFile("opt/myos/qemu-amd-iommu", &said) != null;
    const args: []const []const u8 = if (amd) &.{ "/test/pcidev", path, "qemu-amd" } else &.{ "/test/pcidev", path };
    const code = helpers.runProgramArgs("/test/pcidev", args, &.{}) orelse return error.Failed;
    if (code != 0) report("/test/pcidev failed check", code);
    try check(code == 0);
    try check(slot.claim == null);
    try check(pci.read16(slot.dev, 0x04) == @as(u16, @truncate(before[1])));
    for (before[2..], 2..) |w, i| try check(pci.read32(slot.dev, @intCast(i * 4)) == w);
    try check(pci.read16(slot.dev, msi_cap + 2) == msi_before);
    try check(slot.faults >= faults_before + 2);
    try check(root.drivers.iommu.domainsInUse() == domains_before);
}

/// The `userdriver` scenarios' too: a second display device (QEMU's
/// `bochs-display`, not the one whose BAR holds the firmware's
/// framebuffer) claimed by `/test/pcidev display`, a driver nobody but
/// the test started. Its `GPU_ATTACH` is `EBUSY` while a program has the
/// firmware's card open, which stays the firmware's; then it is given a
/// display, and DRM's card is that device's until the driver is gone
/// and nothing holds the card: then it is the firmware's again, and the
/// next driver may say another display (two outputs). A card held open
/// past its driver stays the device's until it is closed. A display
/// whose driver the kernel started takes the card under a program that
/// has the firmware's open, as Linux's driver takes `simpledrm`'s. The
/// edu device's attach is `ENODEV`: it is no display.
fn handRunDisplay() TestError!void {
    const pcidev = root.kernel.pcidev;
    const pcgpu = root.kernel.pcgpu;
    const drm = root.kernel.drm;
    const slot = for (pcidev.all()) |*s| {
        if (s.dev.class == 0x03 and s.gpu == null and pcgpu.get() == null) break s;
    } else {
        root.print("  skipped: no second display device behind an IOMMU\n", .{});
        return;
    };
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    const domains_before = root.drivers.iommu.domainsInUse();
    const path = slot.path[0..slot.path_len];
    for (pcidev.all()) |*s| {
        if (s.dev.vendor != 0x1234 or s.dev.device != 0x11e8) continue;
        const code = helpers.runProgramArgs("/test/pcidev", &.{ "/test/pcidev", "display", s.path[0..s.path_len], "none" }, &.{}) orelse return error.Failed;
        if (code != 0) report("/test/pcidev display (edu) failed check", code);
        try check(code == 0);
        try check(s.gpu == null);
    }
    if (drm.isPresent()) {
        try check(drm.isFirmware());
        const f = drm.open(0) catch return error.Failed;
        const code = helpers.runProgramArgs("/test/pcidev", &.{ "/test/pcidev", "display", path, "busy" }, &.{}) orelse return error.Failed;
        drm.close(f);
        if (code != 0) report("/test/pcidev display (busy) failed check", code);
        try check(code == 0);
        try check(drm.isFirmware());
        // Opened again after the refused switch.
        const again = drm.open(0) catch return error.Failed;
        drm.close(again);
    }
    // Given its display; the card the firmware's again once it is gone;
    // then said anew with two outputs; then held open past the driver.
    var attaches: u64 = 0;
    for ([_][]const u8{ "ok", "two", "held" }) |how| {
        const code = helpers.runProgramArgs("/test/pcidev", &.{ "/test/pcidev", "display", path, how }, &.{}) orelse return error.Failed;
        if (code != 0) report("/test/pcidev display failed check", code);
        try check(code == 0);
        const g = pcgpu.get() orelse return error.Failed;
        try check(slot.gpu == g);
        attaches += 1;
        try check(pcgpu.attaches(g) == attaches);
        try check(waitFirmwareCard());
        if (drm.isPresent()) {
            const after = drm.open(0) catch return error.Failed;
            drm.close(after);
        }
    }
    const g = pcgpu.get() orelse return error.Failed;
    if (drm.isPresent()) {
        // As the driver the kernel started: under the open card.
        pcgpu.testing.handRun(g, false);
        const f = drm.open(0) catch return error.Failed;
        const code = helpers.runProgramArgs("/test/pcidev", &.{ "/test/pcidev", "display", path, "taken" }, &.{}) orelse return error.Failed;
        const taken = !drm.isFirmware();
        drm.close(f);
        pcgpu.testing.handRun(g, true);
        if (code != 0) report("/test/pcidev display (taken) failed check", code);
        try check(code == 0);
        try check(taken);
        try check(pcgpu.attaches(g) == attaches + 1);
        try check(waitFirmwareCard());
    }
    try check(slot.claim == null);
    try check(root.drivers.iommu.domainsInUse() == domains_before);
}

/// DRM's card the firmware's again, waited for up to 5 s (the kernel's
/// thread gives it back).
fn waitFirmwareCard() bool {
    var tries: usize = 0;
    while (!root.kernel.drm.isFirmware() and tries < 500) : (tries += 1) root.kernel.timer.sleepMs(10);
    return root.kernel.drm.isFirmware();
}

/// The `userdriver` scenarios' too: the edu device claimed by the
/// kernel, its DMA through mappings made and taken down one request at
/// a time (`iommu_cases.zig`), then given back as it was. Skipped where
/// there is no such device.
fn iommuZeroCopy() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    const domains_before = root.drivers.iommu.domainsInUse();
    const failed = iommu_cases.zeroCopy() orelse {
        root.print("  skipped: no edu device behind an IOMMU\n", .{});
        return;
    };
    try expectChecks("IOMMU mappings", failed);
    try check(root.drivers.iommu.domainsInUse() == domains_before);
}

/// The `userdriver` scenarios' too: a disk whose driver is a process,
/// `/test/blockdrv` on the edu device (`pcblock_cases.zig`). Skipped
/// where there is no such device.
fn processDisk() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    const domains_before = root.drivers.iommu.domainsInUse();
    const failed = pcblock_cases.run() orelse {
        root.print("  skipped: no edu device behind an IOMMU\n", .{});
        return;
    };
    try expectChecks("disk of a driver process", failed);
    try check(root.drivers.iommu.domainsInUse() == domains_before);
}

/// The `userdriver` scenarios' too: a node whose `ioctl`s the kernel
/// forwards to the edu device's driver process (`pcnode_cases.zig`).
/// Skipped where there is no such device.
fn processNode() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    const domains_before = root.drivers.iommu.domainsInUse();
    const failed = pcnode_cases.run() orelse {
        root.print("  skipped: no edu device behind an IOMMU\n", .{});
        return;
    };
    try expectChecks("node of a driver process", failed);
    try check(root.drivers.iommu.domainsInUse() == domains_before);
}

/// The `userdriver` scenarios' too: a DRM render node whose driver's
/// requests the edu device's driver process serves (`drmnode_cases.zig`).
/// Skipped where there is no such device.
fn processDrmNode() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    const domains_before = root.drivers.iommu.domainsInUse();
    const failed = drmnode_cases.run() orelse {
        root.print("  skipped: no edu device behind an IOMMU\n", .{});
        return;
    };
    try expectChecks("DRM node of a driver process", failed);
    try check(root.drivers.iommu.domainsInUse() == domains_before);
}

/// The `userdriver` scenarios' too: a Wi-Fi radio whose driver is a
/// process, `/test/wifi_radio` on the edu device (`pcradio_cases.zig`),
/// joined by `/test/wifi_join radio`. Skipped where there is no such
/// device.
fn processRadio() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    const domains_before = root.drivers.iommu.domainsInUse();
    const failed = pcradio_cases.run() orelse {
        root.print("  skipped: no edu device behind an IOMMU\n", .{});
        return;
    };
    if (pcradio_cases.join_failed != 0) report("/test/wifi_join radio failed check", pcradio_cases.join_failed);
    try expectChecks("radio of a driver process", failed);
    try check(root.drivers.iommu.domainsInUse() == domains_before);
}

/// Devices as nodes of the tree (`/test/devnodes`): `/dev`'s nodes, a
/// node opening the device of its number wherever it is made and
/// whatever it is named, `mknod`'s rules, `/dev` mounted again.
fn deviceNodes() TestError!void {
    const code = helpers.runProgram("/test/devnodes") orelse return error.Failed;
    if (code != 0) report("/test/devnodes failed check", code);
    try check(code == 0);
}

/// `/proc` and `/sys` as filesystems (`/test/procmount`): mounted at boot
/// with Linux's types, devices and magic, `/proc/self` a link, listings,
/// mounted again in `/tmp`, a `chroot` with `/proc`, `/sys`, `/dev` and
/// `/dev/pts` mounted in it beside the boot's (what a Debian tree's
/// `dpkg` wants), `/proc/self/exe` opened and run from a view that hides
/// it.
fn procMounts() TestError!void {
    const code = helpers.runProgram("/test/procmount") orelse return error.Failed;
    if (code != 0) report("/test/procmount failed check", code);
    try check(code == 0);
}

/// A mount table for each view (`/test/viewmounts`): two views mounting
/// at one place at once, each seeing its own, the process outside
/// neither; a held working directory's mount `EBUSY`; twenty mounts in
/// one view; the machine's mount unmounted in a view alone; a view that
/// never mounted seeing the machine's later mount; a volume a view left
/// mounted closed when the view ends; a mount's own flags. Then, with no
/// call made (the kernel's thread takes them apart, waited for a second
/// at most), no slot of the table is left taken by what the views left
/// mounted, and no volume is left open.
fn viewMounts() TestError!void {
    const vfs = root.kernel.vfs;
    const timer = root.kernel.timer;
    const volumes = helpers.erofsfs.mountedCount;
    const before = vfs.slotsInUse();
    const open_before = volumes();
    const code = helpers.runProgram("/test/viewmounts") orelse return error.Failed;
    if (code != 0) report("/test/viewmounts failed check", code);
    try check(code == 0);
    var waited: usize = 0;
    while ((vfs.slotsInUse() != before or volumes() != open_before) and waited < 1000) : (waited += 10) timer.sleepMs(10);
    if (vfs.slotsInUse() != before) report("mount slots left by views", vfs.slotsInUse() - before);
    try check(vfs.slotsInUse() == before);
    try check(volumes() == open_before);
    try check(!vfs.goneWaiting());
}

/// Binds, remounts, moves, `unshare(CLONE_NEWNS)`, `pivot_root`,
/// `chroot` and `mount -t tmpfs` (`/test/binds`): the calls `unshare -m`
/// and `mount` of util-linux make, and `bwrap`'s whole sequence, each in
/// a process with a mount table of its own, seen by no other. The
/// processes end with their mounts mounted (binds, one of them detached
/// under a working directory; filesystems in memory with files in them;
/// a base a second `pivot_root` left behind): with no call made (the
/// kernel's thread takes them apart, waited for a second at most), no
/// slot of the table is left taken, none waits, no directory is left
/// held, no filesystem in memory is left, and the memory is what it was.
fn bindMounts() TestError!void {
    const vfs = root.kernel.vfs;
    const tmpfs = root.kernel.fs.tmpfs;
    const before = vfs.slotsInUse();
    const held_before = vfs.dirs.count();
    try check(tmpfs.mountedCount() == 0);
    // Warm up: the heap may grow, and the thread that takes mounts apart
    // is made with the first of them.
    const first = helpers.runProgram("/test/binds") orelse return error.Failed;
    if (first != 0) report("/test/binds failed check", first);
    try check(first == 0);
    try mountsGone(before);
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/binds") orelse return error.Failed;
    if (code != 0) report("/test/binds failed check", code);
    try check(code == 0);
    try mountsGone(before);
    try check(vfs.dirs.count() == held_before);
    try expectFootprint(memory);
    // Once more with the releaser not taking apart the mounts of the
    // ended processes, as on a busy machine where it has not run yet: each
    // mount that needs their room takes them apart itself.
    const blockfs = root.kernel.fs.blockfs;
    blockfs.releaserReaps(false);
    const late = helpers.runProgram("/test/binds") orelse {
        blockfs.releaserReaps(true);
        return error.Failed;
    };
    blockfs.releaserReaps(true);
    if (late != 0) report("/test/binds, its mounts left to take apart, failed check", late);
    _ = vfs.reapGone();
    try check(late == 0);
    try mountsGone(before);
}

/// A mount table, a root, a working directory and a creation mask of one
/// thread's own (`/test/threadfs`): `unshare` with `CLONE_NEWNS` and
/// `CLONE_FS` by one thread of several, both ways, the threads it makes
/// after, `fork` and `execve` from it, a view narrowed beside it, and the
/// errors. Its processes end with their threads' mounts mounted: no slot
/// of the table is left taken, no directory is left held (a thread's
/// working directory goes with it), and the memory is what it was (so
/// does what a thread saw the filesystem by).
fn threadFs() TestError!void {
    const vfs = root.kernel.vfs;
    const before = vfs.slotsInUse();
    const held_before = vfs.dirs.count();
    const first = helpers.runProgram("/test/threadfs") orelse return error.Failed;
    if (first != 0) report("/test/threadfs failed check", first);
    try check(first == 0);
    try mountsGone(before);
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/threadfs") orelse return error.Failed;
    if (code != 0) report("/test/threadfs failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/threadfs"));
    try mountsGone(before);
    try check(vfs.dirs.count() == held_before);
    try expectFootprint(memory);
}

/// `pivot_root` for every process of the mount table (`/test/pivots`):
/// processes and threads that share a table, one pivots, and each that
/// had the old root has the new one; a root of its own and a table of
/// its own are kept; the machine's table is not pivoted; and rounds of a
/// pivot beside walks, `fork`, a narrowing and exits in the other
/// processes of the table. Its processes end with their mounts mounted
/// (the new root, the old one at `put_old`, `/proc` in the tree): no
/// slot of the table is left taken, no directory is left held (a working
/// directory a pivot took out of a process), and the memory is what it
/// was (so are the views a pivot made and those it left).
fn pivotShared() TestError!void {
    const vfs = root.kernel.vfs;
    const before = vfs.slotsInUse();
    const held_before = vfs.dirs.count();
    const first = helpers.runProgram("/test/pivots") orelse return error.Failed;
    if (first != 0) report("/test/pivots failed check", first);
    try check(first == 0);
    try mountsGone(before);
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/pivots") orelse return error.Failed;
    if (code != 0) report("/test/pivots failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/pivots"));
    try mountsGone(before);
    try check(vfs.dirs.count() == held_before);
    try expectFootprint(memory);
}

var tables_stop: std.atomic.Value(bool) = .init(false);
var tables_done: std.atomic.Value(bool) = .init(false);
var tables_rounds: std.atomic.Value(usize) = .init(0);

/// `tablesWritten`'s other thread: a table of mounts made and let go of,
/// over and over, with interrupts on.
fn tablesWriter() void {
    const vfs = root.kernel.vfs;
    const none: vfs.mounttable.Table = .{};
    while (!tables_stop.load(.acquire)) {
        var own: vfs.mounttable.Table = .{};
        _ = vfs.copyTable(&none, &own);
        vfs.dropTable(&own);
        _ = tables_rounds.fetchAdd(1, .monotonic);
    }
    tables_done.store(true, .release);
}

/// The tables of mounts are changed one change at a time, by a flag that
/// is spun for, and a process that ends lets go of its table with
/// interrupts off: so a thread is never put aside in the middle of a
/// change (`mounttable.Tables.quiet`), or the one that ends would spin
/// for ever on the CPU the other waits for. One thread makes tables and
/// lets go of them without end; this one sleeps a tick, which puts the
/// other aside wherever it is when the sleep ends, and then makes and
/// lets go of one itself with interrupts off, as an ending process does.
/// On a machine with one CPU the other thread is not running then, and
/// must have left no change half made: looked at first, so that a kernel
/// that leaves one fails here and does not hang.
fn tablesWritten() TestError!void {
    const vfs = root.kernel.vfs;
    const cpu = root.arch.x86_64.cpu;
    const timer = root.kernel.timer;
    const one_cpu = root.arch.x86_64.percpu.count() < 2;
    tables_stop.store(false, .release);
    tables_done.store(false, .release);
    tables_rounds.store(0, .release);
    _ = root.kernel.thread.spawn(tablesWriter, null) catch return error.Failed;
    const none: vfs.mounttable.Table = .{};
    var left_taken: u64 = 0;
    for (0..50) |_| {
        timer.sleepMs(1);
        const flags = cpu.saveAndDisableInterrupts();
        defer cpu.restoreInterrupts(flags);
        if (one_cpu and vfs.writersBusy()) {
            left_taken += 1;
            continue;
        }
        var own: vfs.mounttable.Table = .{};
        _ = vfs.copyTable(&none, &own);
        vfs.dropTable(&own);
    }
    tables_stop.store(true, .release);
    var waited: usize = 0;
    while (!tables_done.load(.acquire) and waited < 5000) : (waited += 10) timer.sleepMs(10);
    helpers.quiesce();
    if (left_taken != 0) report("times a thread was put aside in the middle of a change of the tables of mounts", left_taken);
    try check(tables_done.load(.acquire));
    try check(tables_rounds.load(.monotonic) != 0);
    try check(left_taken == 0);
}

/// The mounts of views that ended are taken apart (waited for, a second
/// at most): `before` slots of the table are taken as before them, none
/// waits, and no filesystem in memory of a `mount -t tmpfs` is left.
fn mountsGone(before: usize) TestError!void {
    const vfs = root.kernel.vfs;
    const tmpfs = root.kernel.fs.tmpfs;
    const timer = root.kernel.timer;
    var waited: usize = 0;
    while ((vfs.slotsInUse() != before or vfs.goneWaiting() or tmpfs.mountedCount() != 0) and waited < 1000) : (waited += 10) timer.sleepMs(10);
    if (vfs.slotsInUse() != before) report("mount slots left by views", vfs.slotsInUse() -% before);
    if (tmpfs.mountedCount() != 0) report("filesystems in memory left by views", tmpfs.mountedCount());
    try check(vfs.slotsInUse() == before);
    try check(!vfs.goneWaiting());
    try check(tmpfs.mountedCount() == 0);
}

/// `select`, `pselect6` and `ppoll` from ring 3: the sets and what is
/// written back, the waits, their signal masks. Two copies at once;
/// nothing left behind.
fn selectProgram() TestError!void {
    _ = helpers.runProgram("/test/select"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const processes = helpers.processCount();
    const code = helpers.runProgram("/test/select") orelse return error.Failed;
    if (code != 0) report("/test/select failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/select"));
    try check(helpers.processCount() == processes);
    try expectFootprint(memory);
}

/// `timerfd` from ring 3: once and repeating, relative and absolute, on
/// each clock, through `poll`, `select` and `epoll`, across `fork` and
/// `dup`. Two copies at once; no timer left, nor a kernel timer of one.
fn timerfdProgram() TestError!void {
    _ = helpers.runProgram("/test/timerfd"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const processes = helpers.processCount();
    const code = helpers.runProgram("/test/timerfd") orelse return error.Failed;
    if (code != 0) report("/test/timerfd failed check", code);
    try checkAt(@src(), code == 0);
    try checkAt(@src(), helpers.runPair("/test/timerfd"));
    try checkAt(@src(), root.kernel.timerfd.pendingTimers() == 0);
    try checkAt(@src(), helpers.processCount() == processes);
    try expectFootprint(memory);
}

/// System V shared memory from ring 3: two processes share a segment,
/// which goes when it was removed and the last one let go. Two copies
/// at once; every segment gone after, and its memory.
fn sysvShmProgram() TestError!void {
    const segments = root.kernel.shm.count();
    _ = helpers.runProgram("/test/shm"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/shm") orelse return error.Failed;
    if (code != 0) report("/test/shm failed check", code);
    try checkAt(@src(), code == 0);
    try checkAt(@src(), helpers.runPair("/test/shm"));
    try checkAt(@src(), root.kernel.shm.count() == segments);
    try expectFootprint(memory);
}

/// POSIX shared memory in `/dev/shm` from ring 3 (a name made, sized,
/// mapped shared by two processes, removed; the sticky bit; a view with
/// its own mount table), and `/proc/cmdline`, `pid_max` and `tainted`.
/// The program is given the kernel's command line to compare with; every
/// file it made is gone after, and its memory.
fn devShmProgram() TestError!void {
    const argv = [_][]const u8{ "devshm", root.commandLine() };
    _ = helpers.runProgramArgs("/test/devshm", &argv, &.{}); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgramArgs("/test/devshm", &argv, &.{}) orelse return error.Failed;
    if (code != 0) report("/test/devshm failed check", code);
    try checkAt(@src(), code == 0);
    try expectFootprint(memory);
    // The same through each C library's `shm_open` and `shm_unlink`.
    if (helpers.haveFixtures(&.{"musl-shm-open-static"})) {
        const musl = helpers.runProgram("/fixtures/musl-shm-open-static") orelse return error.Failed;
        if (musl != 0) report("shm_open (musl) exit status", musl);
        try checkAt(@src(), musl == 0);
    }
    if (helpers.haveFixtures(&.{"glibc-shm-open-dynamic"})) {
        if (!helpers.fileExists("/lib64/ld-linux-x86-64.so.2")) {
            root.print("  skipped for glibc: the image has no C library (scripts/fetch-sysroot.sh)\n", .{});
            return;
        }
        const glibc = helpers.runProgram("/fixtures/glibc-shm-open-dynamic") orelse return error.Failed;
        if (glibc != 0) report("shm_open (glibc) exit status", glibc);
        try checkAt(@src(), glibc == 0);
    }
}

/// What `poll` and `epoll` report, as Linux does: hang-ups, `POLLRDHUP` and
/// errors of pipes and sockets, edges, one-shot watches, taking fewer than
/// are ready, instances watching instances; two copies at once; nothing
/// left behind.
fn readinessReports() TestError!void {
    // TIME-WAIT for a moment only, as in `socketsProgram`.
    root.kernel.net.stack.tcp_config.time_wait = 200;
    root.kernel.net.stack.tcp_config.fin_timeout = 2000; // (and a peer that never ends its side)
    defer root.kernel.net.stack.tcp_config = .{};
    // (A warm-up: the heap may grow. What it says is said, so that a
    // failure in it is not only seen as what it left behind.)
    if (helpers.runProgram("/test/readiness")) |c| if (c != 0) report("/test/readiness (first run) failed check", c);
    try check(helpers.networkTcpSettled());
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/readiness") orelse return error.Failed;
    if (code != 0) report("/test/readiness failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/readiness"));
    try check(helpers.networkTcpSettled()); // every connection closed and gone
    try expectFootprint(memory);
}

/// Who is woken, counted from ring 3: of worker processes watching one
/// listener with `EPOLLEXCLUSIVE`, one for each connection, and the
/// connection not lost when it is slow or ends; of processes waiting on
/// pipes of their own, only the one whose pipe is written to. Two copies
/// at once; nothing left behind.
fn wakeups() TestError!void {
    root.kernel.net.stack.tcp_config.time_wait = 200; // as in `socketsProgram`
    root.kernel.net.stack.tcp_config.fin_timeout = 2000; // (and a peer that never ends its side)
    defer root.kernel.net.stack.tcp_config = .{};
    if (helpers.runProgram("/test/wakeups")) |c| if (c != 0) report("/test/wakeups (first run) failed check", c); // warm up, as above
    try check(helpers.networkTcpSettled());
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/wakeups") orelse return error.Failed;
    if (code != 0) report("/test/wakeups failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/wakeups"));
    try check(helpers.networkTcpSettled());
    try expectFootprint(memory);
}

/// `eventfd` and `epoll`: a counter, a set of descriptors waited on
/// together with a timeout, woken by another thread.
fn eventLoop() TestError!void {
    _ = helpers.runProgram("/test/epoll"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/epoll") orelse return error.Failed;
    if (code != 0) report("/test/epoll failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/epoll"));
    try expectFootprint(memory);
}

/// A page fault from a stale translation of a kernel page that has just
/// been made writable is let through, not reported as a crash.
fn spuriousKernelFault() TestError!void {
    var faults: usize = 0;
    const failed = helpers.spuriousKernelFault(&faults);
    if (failed != 0) report("spurious fault check", failed);
    try check(failed == 0);
}

/// A woken thread runs soon even when every CPU is busy: within a few
/// ticks, not after a time slice (`thread.preemptForWoken`).
/// A thread woken right after a third took the CPU from a busy one for
/// a moment does not wait a slice (`helpers.wokenAfterThird`).
fn wokenAfterThird() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    const stalls = helpers.third_stalls;
    const result = helpers.wokenAfterThird();
    // Tries made again because CPU 0 was stopped in them (the host's doing).
    if (helpers.third_stalls != stalls) report("woken after a third thread: tries made again, CPU 0 stopped", helpers.third_stalls - stalls);
    try expectChecks("woken after a third thread", result);
}

/// A thread woken while a third had the CPU from a busy one whose slice
/// ran out does not wait out the busy one's next slice
/// (`helpers.wokenAtSliceEnd`).
fn wokenAtSliceEnd() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    const stalls = helpers.end_stalls;
    const result = helpers.wokenAtSliceEnd();
    // Tries made again because CPU 0 was stopped in them (the host's doing).
    if (helpers.end_stalls != stalls) report("woken at a slice's end: tries made again, CPU 0 stopped", helpers.end_stalls - stalls);
    try expectChecks("woken at a slice's end", result);
}

/// The preempt window a woken thread takes a busy CPU from (`thread.preemptWindowNs`):
/// Linux's EEVDF slice minimum (0.75 ms) times 1 + log2 of the CPUs, and
/// shorter than a tick, so a wake does not wait one for its CPU.
fn preemptWindow() TestError!void {
    const percpu = root.arch.x86_64.percpu;
    var n: u64 = @max(percpu.count(), 1);
    var scale: u64 = 1; // 1 + log2 of the CPUs
    while (n > 1) : (n >>= 1) scale += 1;
    const window = root.kernel.thread.preemptWindowNs();
    try check(window == 750_000 * scale);
    try check(window < root.kernel.timer.NS_PER_TICK);
}

fn wakeLatency() TestError!void {
    const seen = helpers.wakeLatency() orelse return error.Failed;
    if (seen.worst > 1) report("ticks of its CPU from a wake-up to running", seen.worst);
    try check(seen.worst <= 1); // at once, or at the next (a slice is 5)
    // Woken while the CPU's thread had had no tick yet (a third had had
    // the CPU meanwhile, or a host held the CPU up and its first tick
    // came in the interrupt of the wake): its first, then the woken one's
    // turn (`thread.preemptForWoken`).
    if (seen.fresh != 0) report("wakes that found the CPU's thread without a tick yet", seen.fresh);
    if (seen.worst_fresh > 2) report("ticks of its CPU from such a wake-up to running", seen.worst_fresh);
    try check(seen.worst_fresh <= 2);
}

/// Signals: handlers with their arguments, a context they may change and
/// that comes back, masks, faults that become signals, the alternate
/// stack, EINTR and SA_RESTART, rt_sigsuspend; and the ways a signal ends
/// a program.
var switches_at_load: usize = 0;

fn switchAtLoad() void {
    if (switches_at_load == 0) return;
    switches_at_load -= 1;
    root.kernel.thread.yield();
}

fn signals() TestError!void {
    _ = helpers.runProgram("/test/signals"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/signals") orelse return error.Failed;
    if (code != 0) report("/test/signals failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/signals"));
    // And with the thread switched away from each time it has put an FP
    // state in its save area and not loaded it yet (after the handler, and
    // before it): what it put there is what it gets, not the registers'.
    // (The first hundred times: each gives the program's other
    // process, which spins, a time slice.)
    switches_at_load = 100;
    root.kernel.signal.before_load = &switchAtLoad;
    const switched = helpers.runProgram("/test/signals");
    root.kernel.signal.before_load = null;
    if (switched != 0) report("/test/signals, switched at each load, failed check", switched orelse 999);
    try check(switched == 0);
    inline for (.{ .{ "term", 128 + 15 }, .{ "kill", 128 + 9 }, .{ "resethand", 128 + 10 }, .{ "norestorer", 255 }, .{ "fault", 255 } }) |mode| {
        const status = helpers.runProgramArgs("/test/signals", &.{ "signals", mode[0] }, &.{}) orelse return error.Failed;
        if (status != mode[1]) report("/test/signals " ++ mode[0] ++ " exit status", status);
        try check(status == mode[1]);
    }
    try expectFootprint(memory);
}

/// The terminal: lines edited and handed over whole, Ctrl+D, keys without
/// line editing, its settings and size; Ctrl+C ends the foreground
/// program.
fn terminal() TestError!void {
    const memory = helpers.footprint();
    try expectChecks("terminal", helpers.terminalSession());
    try expectFootprint(memory);
}

/// A filesystem that can be written, at `/tmp`: files, directories,
/// renames, a program copied there and run, from two processes at once;
/// and nothing of it left when they are done.
fn writableFiles() TestError!void {
    // Warmed up as it is run, two at once too. `/tmp`'s table of entries
    // keeps the room it grows to, and how far it grows depends on how the
    // two copies happen to overlap: room for more than they make at once,
    // first, so that the table does not grow while it is measured. The
    // table gives its room back with its last entry (`ramfs`'s `trim`),
    // and the case's own files are its last when it ends, so the room is
    // kept again after the run: what is compared is what the case left,
    // not the room the filesystem holds. Without it, the case fails when
    // it runs with the cases before it filtered out (2026-12-02).
    _ = helpers.runProgram("/test/tmp");
    _ = helpers.runPair("/test/tmp");
    root.kernel.fs.tmpfs.reserve(256) catch return error.Failed;
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/tmp") orelse return error.Failed;
    if (code != 0) report("/test/tmp failed check", code);
    try check(code == 0);
    try check(helpers.runPair("/test/tmp"));
    try check(helpers.tmpBlocksUsed() == 0);
    root.kernel.fs.tmpfs.reserve(256) catch return error.Failed;
    try expectFootprint(memory);
}

/// A multi-threaded C program built for Linux against musl runs: eight
/// pthreads with a mutex, a condition variable, a barrier, thread-local
/// storage, a timed wait and joins. It checks its own numbers and says
/// so; the host script checks what it printed.
fn muslThreads() TestError!void {
    if (!helpers.haveFixtures(&.{"musl-threads-static"})) return;
    _ = helpers.runProgram("/fixtures/musl-threads-static"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgram("/fixtures/musl-threads-static") orelse return error.Failed;
    if (code != 0) report("musl threads exit status", code);
    try check(code == 0);
    try check(helpers.runPair("/fixtures/musl-threads-static")); // two processes of eight threads
    try expectFootprint(memory);
}

/// A Rust program built for Linux against musl runs with its standard
/// library: arguments, the environment, heap allocation, formatted
/// output. The host script checks what it printed.
fn rustHello() TestError!void {
    if (!helpers.haveFixtures(&.{"rust-hello-static"})) return;
    _ = helpers.runProgram("/fixtures/rust-hello-static"); // warm up: the heap may grow
    const memory = helpers.footprint();
    const code = helpers.runProgramArgs(
        "/fixtures/rust-hello-static",
        &.{ "rust-hello", "from", "MyOS" },
        &.{"GREETING=hi rust"},
    ) orelse return error.Failed;
    if (code != 3) report("rust hello exit status", code);
    try check(code == 3);
    try check(helpers.runPairExpect("/fixtures/rust-hello-static", 1)); // two at once
    try expectFootprint(memory);
}

/// A Go program built for Linux runs: its runtime's threads, its heap
/// reservation and its signal setup, then goroutines, a channel and a
/// garbage collection. The host script checks what it printed.
fn goHello() TestError!void {
    if (!helpers.haveFixtures(&.{"go-hello-static"})) return;
    _ = helpers.runProgram("/fixtures/go-hello-static"); // warm up: the heap may grow
    const memory = helpers.footprint();
    helpers.traceUnknownSyscalls(true); // anything it asks for that is missing shows in the log
    defer helpers.traceUnknownSyscalls(false);
    const code = helpers.runProgramArgs("/fixtures/go-hello-static", &.{ "go-hello", "from", "MyOS" }, &.{"GREETING=hi go"}) orelse return error.Failed;
    if (code != 3) report("go hello exit status", code);
    try check(code == 3);
    try check(helpers.runPairExpect("/fixtures/go-hello-static", 1)); // two runtimes at once
    try expectFootprint(memory); // its threads, its reservations, all gone
}

/// A .NET program compiled ahead of time for Linux (Native AOT, linked
/// statically against musl) runs: the runtime starts, managed threads
/// allocate, the garbage collector stops them and collects. The host
/// script checks what it printed.
fn dotnetHello() TestError!void {
    if (!helpers.haveFixtures(&.{"dotnet-hello-static"})) return;
    _ = helpers.runProgramArgs("/fixtures/dotnet-hello-static", &.{"dotnet-hello"}, &.{}); // warm up: the heap may grow
    const memory = helpers.footprint();
    helpers.traceUnknownSyscalls(true);
    defer helpers.traceUnknownSyscalls(false);
    const code = helpers.runProgramArgs("/fixtures/dotnet-hello-static", &.{ "dotnet-hello", "from", "MyOS" }, &.{"GREETING=hi dotnet"}) orelse return error.Failed;
    if (code != 2) report("dotnet hello exit status", code);
    try check(code == 2); // .NET's `args` leaves the program's name out
    try check(helpers.runPairExpect("/fixtures/dotnet-hello-static", 0)); // two runtimes at once
    try expectFootprint(memory); // its threads, its heap, its pipe: all gone
}

/// Programs run, are preempted, crash and are torn down on every CPU at once.
fn parallelPrograms() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    var first: usize = 0;
    const failed = helpers.parallelPrograms(&first);
    if (first != 0) report("parallel programs: wrong exit status from program number", first);
    try expectChecks("parallel programs", failed);
}

/// Allocators, locks, wait queues and timers used from every CPU at once.
fn kernelStress() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("kernel stress", helpers.kernelStress());
}

/// A kernel mapping that is removed is gone from every CPU's TLB.
fn tlbShootdown() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("TLB shootdown", helpers.tlbShootdown());
}

/// The CPU cannot run on past the conditional `swapgs` on a wrong guess.
fn swapgsFences() TestError!void {
    try expectChecks("swapgs fence", helpers.swapgsFences());
}

/// SSE is on, with XSAVE (or FXSAVE where the scenario says so) sized from CPUID.
fn extendedStateSetup() TestError!void {
    const failed = helpers.extendedStateSetup(!expect_fxsave);
    if (failed != 0) report("extended state check", failed);
    try check(failed == 0);
}

/// x87, SSE and AVX registers survive switches between two processes that
/// both use all of them, by `sched_yield` and by timer preemption; the save
/// areas are freed with their threads.
fn extendedStateSwitching() TestError!void {
    _ = helpers.runPair("/test/fpu"); // warm up: the heap may grow
    const memory = helpers.footprint();
    helpers.installProbes(.noncanonical_rip);
    defer helpers.removeProbes();
    // Ticks wanted, as in `kernelEntryInvariants`.
    @atomicStore(bool, &root.kernel.timer.no_tick_when_alone, false, .seq_cst);
    defer @atomicStore(bool, &root.kernel.timer.no_tick_when_alone, true, .seq_cst);
    // 10 timer interrupts in ring 3 are two full time slices: at least one
    // of them ended with the timer switching to the other process.
    var runs: usize = 0;
    while (runs < 10) : (runs += 1) {
        try check(helpers.runPair("/test/fpu"));
        if (helpers.probes.user_ticks >= 10) break;
    }
    if (helpers.probes.user_ticks < 10) report("timer interrupts in ring 3:", helpers.probes.user_ticks);
    try check(helpers.probes.user_ticks >= 10 and helpers.probes.violation == 0);
    helpers.removeProbes();
    try expectFootprint(memory);
}

/// A new process gets clean x87, SSE and AVX registers, not the previous
/// program's (`/test/fpu` has just filled them all).
fn extendedStateClean() TestError!void {
    try check(helpers.runPair("/test/fpu"));
    try expectProgram("/test/fpu_clean");
}

/// 20 000 random syscalls from ring 3: the process is not killed, the
/// kernel keeps working and no memory is lost.
fn syscallFuzz() TestError!void {
    try expectProgram("/test/fuzz"); // also the warm-up: the heap may grow
    const memory = helpers.footprint();
    try expectProgram("/test/fuzz");
    try expectFootprint(memory);
    try expectProgram("/test/hello");
}

/// A new process starts with all general-purpose registers zeroed.
fn userEntryRegisters() TestError!void {
    try check(helpers.runProgram("/test/entry_regs") == 0);
}

/// Two preemptible threads allocating and freeing pages never share a page.
fn pmmConcurrentStress() TestError!void {
    try check(helpers.pmmConcurrentStress());
}

/// Ring 3 cannot read kernel memory, run privileged instructions, write its
/// own code, or read the kernel's descriptor-table addresses: each attempt kills only that process (exit code 255).
fn userIsolation() TestError!void {
    try check(helpers.runProgram("/test/kernel_read") == 255);
    try check(helpers.runProgram("/test/privileged") == 255);
    try check(helpers.runProgram("/test/write_text") == 255);
    try check(helpers.runProgram("/test/umip") == 255); // sgdt
}

/// Ordinary CPU exceptions in ring 3 (divide error, invalid opcode) kill only
/// the faulting process: the next program runs normally and nothing leaks.
/// The host script checks the diagnostics these print.
fn userFaults() TestError!void {
    _ = helpers.runProgram("/test/div_zero"); // warm up: the heap may grow
    const memory = helpers.footprint();
    try check(helpers.runProgram("/test/div_zero") == 255);
    try check(helpers.runProgram("/test/invalid_opcode") == 255);
    // Single-stepping into a syscall: the trap arrives in ring 3, after the
    // syscall has returned through iretq, never in the kernel. (Its own
    // returns counted: every process's are moved by others' too.)
    const stepped = helpers.runProgramIrets("/test/single_step") orelse return error.Failed;
    try check(stepped.code == 255);
    try check(stepped.irets == 1);
    try check(helpers.runProgram("/test/hello") == 0);
    try expectFootprint(memory);
}

/// Double faults, NMIs and debug exceptions have their own stacks, and the CPU switches to them.
fn emergencyStacks() TestError!void {
    const failed = helpers.emergencyStacks();
    if (failed != 0) {
        var buf: [64]u8 = undefined;
        serial.puts(std.fmt.bufPrint(&buf, "  emergency stack check {d} failed\n", .{failed}) catch "");
    }
    try check(failed == 0);
}

/// Kernel stacks come from the guarded allocator and are fully released.
fn kernelStacks() TestError!void {
    const failed = helpers.kernelStacks();
    if (failed != 0) {
        var buf: [64]u8 = undefined;
        serial.puts(std.fmt.bufPrint(&buf, "  kernel stack check {d} failed\n", .{failed}) catch "");
    }
    try check(failed == 0);
}

/// How deep an allocation goes that has to grow the heap, against one
/// that does not (`helpers.allocDepth`), for a small block and for a
/// large one: `reportStackPeaks` adds the larger difference to the
/// suite's peak, as the worst case of it, and holds that against the
/// limit too. The growth itself is on the CPU's interrupt stack
/// (`heap.zig`, `growAway`), so what is left of the difference is the way
/// to a new slab. Nothing is checked where stack use is not measured.
fn allocGrowthDepth() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    if (!root.kernel.kstack.track_usage) return;
    const plain = myfs_cases.onThread(helpers.allocDepth);
    var growing = myfs_cases.onThread(helpers.allocDepthGrowing);
    // (Another CPU may have taken the growth asked for: once more.)
    if (growing == 0) growing = myfs_cases.onThread(helpers.allocDepthGrowing);
    const large = myfs_cases.onThread(helpers.allocDepthLarge);
    var large_growing = myfs_cases.onThread(helpers.allocDepthLargeGrowing);
    if (large_growing == 0) large_growing = myfs_cases.onThread(helpers.allocDepthLargeGrowing);
    var buf: [128]u8 = undefined;
    serial.puts(std.fmt.bufPrint(&buf, "MYOS_ALLOC_DEPTH ordinary={d} growing={d} large={d} large_growing={d}\n", .{ plain, growing, large, large_growing }) catch "");
    try check(plain != 0 and growing > plain and growing < helpers.STACK_WARN_BYTES);
    try check(large != 0 and large_growing != 0 and large_growing < helpers.STACK_WARN_BYTES);
}

/// The heap kept ahead of need: its stock of slabs driven under the low
/// mark and filled again by its thread and by the call the way back to
/// user mode makes, with nothing grown under an allocation
/// (`helpers.heapKeptAhead`).
fn heapKeptAhead() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    const failed = helpers.heapKeptAhead();
    if (failed != 0) {
        var buf: [64]u8 = undefined;
        serial.puts(std.fmt.bufPrint(&buf, "  kept-ahead check {d} failed\n", .{failed}) catch "");
    }
    try check(failed == 0);
}

/// The stack high-water mark measures what threads really use.
fn stackUsage() TestError!void {
    const failed = helpers.stackUsage();
    if (failed != 0) {
        var buf: [64]u8 = undefined;
        serial.puts(std.fmt.bufPrint(&buf, "  stack usage check {d} failed\n", .{failed}) catch "");
    }
    try check(failed == 0);
}

/// Spawn, run, wait and exit: exit codes reach the parent, and a finished or
/// crashed process leaves no pages or heap memory behind.
fn processLifecycle() TestError!void {
    try check(helpers.runProgram("/test/hello") == 0);
    try check(helpers.runProgram("/does/not/exist") == null);

    // The first runs above may have grown the heap; measure from here.
    const memory = helpers.footprint();
    try check(helpers.runProgram("/test/hello") == 0);
    try check(helpers.runProgram("/test/kernel_read") == 255);
    try expectFootprint(memory);
}

/// Kernel threads take turns in FIFO order and are reaped after exiting.
fn schedulerRoundRobin() TestError!void {
    try check(helpers.schedulerRoundRobin());
}

/// The time a thread has had its CPU, counted while it runs on another
/// CPU: a reading of the clock taken before that thread's slice began
/// gives no time, not a wrapped one (which, added up, overflowed and
/// stopped the kernel in `getrusage`); and the totals of a process whose
/// threads are running are sums that make sense.
fn runTimeAcrossCpus() TestError!void {
    const stats = root.kernel.stats;
    try check(stats.cyclesSince(1000, 400) == 600);
    try check(stats.cyclesSince(400, 1000) == 0); // the slice began after the reading
    try check(stats.cyclesSince(7, 7) == 0);
    try check(stats.cyclesSince(0, std.math.maxInt(u64)) == 0);
    try check(stats.runSoFar(5000, true, 400, 1000) == 5600);
    try check(stats.runSoFar(5000, true, 1001, 1000) == 5000); // what stopped the kernel
    try check(stats.runSoFar(5000, false, 400, 1000) == 5000); // not on a CPU
    try check(stats.runSoFar(5000, true, 0, 1000) == 5000); // no slice yet
    try check(stats.runSoFar(std.math.maxInt(u64), true, 1, 1000) == std.math.maxInt(u64));
    try expectChecks("run time across CPUs", helpers.runTimeWhileRunning());
}

/// A wake that arrives before block is not lost.
fn wakeBeforeBlock() TestError!void {
    try check(helpers.wakeBeforeBlock());
}

// tarfs with malformed archives

/// Scratch buffer for tar archives built by the tests.
var tar_buf: [8 * 512]u8 = undefined;

/// One archive member for `buildTar`.
const TarMember = struct {
    name: []const u8,
    data: []const u8 = "",
    typ: u8 = '0',
    /// Overrides the size field (written verbatim) instead of `data.len`.
    size_field: ?[]const u8 = null,
};

/// Build a ustar archive in `tar_buf` from `members`, followed by the
/// two-block end marker unless `end_marker` is false.
fn buildTar(members: []const TarMember, end_marker: bool) []const u8 {
    @memset(&tar_buf, 0);
    var off: usize = 0;
    for (members) |m| {
        const h = tar_buf[off..][0..512];
        @memcpy(h[0..m.name.len], m.name);
        @memcpy(h[100..107], "0000644");
        if (m.size_field) |sf| {
            @memcpy(h[124..][0..sf.len], sf);
        } else {
            _ = std.fmt.bufPrint(h[124..135], "{o:0>11}", .{m.data.len}) catch unreachable;
        }
        h[156] = m.typ;
        @memcpy(h[257..263], "ustar\x00");
        off += 512;
        @memcpy(tar_buf[off..][0..m.data.len], m.data);
        off += std.mem.alignForward(usize, m.data.len, 512);
    }
    if (end_marker) off += 1024;
    return tar_buf[0..off];
}

/// Read `path` from `image` into a buffer and compare it with `want` (null = not found).
fn expectTarFile(image: []const u8, path: []const u8, want: ?[]const u8) TestError!void {
    var buf: [64]u8 = undefined;
    const n = helpers.tarfsRead(image, path, 0, &buf);
    if (want) |w| {
        try check(n != null and std.mem.eql(u8, buf[0..n.?], w));
    } else try check(n == null);
}

/// Normal archives: several files, path normalization, directories ignored.
fn tarfsLookup() TestError!void {
    const img = buildTar(&.{
        .{ .name = "./etc/", .typ = '5' },
        .{ .name = "./etc/a", .data = "alpha" },
        .{ .name = "b", .data = "bravo!" },
        .{ .name = "empty" },
    }, true);
    try expectTarFile(img, "/etc/a", "alpha");
    try expectTarFile(img, "etc/a", "alpha");
    try expectTarFile(img, "/b", "bravo!");
    try expectTarFile(img, "/empty", "");
    try expectTarFile(img, "/etc", null); // directories are not files
    try expectTarFile(img, "/", null);
    try expectTarFile(img, "", null);
    try expectTarFile(img, "/etc/a/x", null);
}

/// Offsets at, past and inside the file; short buffers get partial reads.
fn tarfsBoundaries() TestError!void {
    const img = buildTar(&.{.{ .name = "f", .data = "0123456789" }}, true);
    var buf: [4]u8 = undefined;
    try check(helpers.tarfsRead(img, "/f", 0, &buf) == 4 and std.mem.eql(u8, &buf, "0123"));
    try check(helpers.tarfsRead(img, "/f", 8, &buf) == 2 and std.mem.eql(u8, buf[0..2], "89"));
    try check(helpers.tarfsRead(img, "/f", 10, &buf) == 0);
    try check(helpers.tarfsRead(img, "/f", 1 << 40, &buf) == 0);
    try check(helpers.tarfsRead(img, "/f", 0, buf[0..0]) == 0);
}

/// Malformed archives: missing end marker, truncated data, short or garbage
/// headers and names without a terminator never read out of bounds.
fn tarfsMalformed() TestError!void {
    // No end marker: the files are still found.
    try expectTarFile(buildTar(&.{.{ .name = "a", .data = "x" }}, false), "/a", "x");

    // Data runs past the end of the archive: that entry and everything after
    // it are ignored, earlier entries still work.
    const truncated = buildTar(&.{
        .{ .name = "ok", .data = "fine" },
        .{ .name = "big", .size_field = "00000077777" },
        .{ .name = "after", .data = "never" },
    }, false);
    try expectTarFile(truncated, "/ok", "fine");
    try expectTarFile(truncated, "/big", null);
    try expectTarFile(truncated, "/after", null);

    // Archive shorter than one header.
    try expectTarFile(buildTar(&.{.{ .name = "a", .data = "x" }}, false)[0..100], "/a", null);
    try expectTarFile("", "/a", null);

    // Non-octal size field: parsed as size 0.
    try expectTarFile(buildTar(&.{.{ .name = "z", .size_field = "zzzz" }}, true), "/z", "");

    // A 100-byte name without a NUL terminator.
    const long_name: [100]u8 = @splat('n');
    try expectTarFile(buildTar(&.{.{ .name = &long_name, .data = "long" }}, true), "/" ++ long_name, "long");

    // Unknown entry types (e.g. symlinks) are not files.
    try expectTarFile(buildTar(&.{.{ .name = "link", .typ = '2' }}, true), "/link", null);

    // The real initrd is mounted again afterwards.
    try check(helpers.hasFile("/etc/motd"));
}

/// The NVMe disk's first sector holds the marker `scripts/test-qemu.sh`
/// writes at the start of the test disk, in the boot code area of the
/// protective MBR that `tools/mkgpt` made the disk with; the next sector
/// is the GPT header.
fn nvmeRead() TestError!void {
    const marker = "Hello from the NVMe test disk!";
    const d = helpers.blockDevice("nvme0n1") orelse return error.Failed;
    const first = page_buf[0..512];
    @memset(first, 0xAA);
    d.read(0, 1, first) catch return error.Failed;
    try check(std.mem.startsWith(u8, first, marker));
    try check(std.mem.allEqual(u8, first[marker.len..446], 0));
    try check(first[446 + 4] == 0xEE and first[510] == 0x55 and first[511] == 0xAA);
    const second = page_buf[512..1024];
    d.read(1, 1, second) catch return error.Failed;
    try check(std.mem.startsWith(u8, second, "EFI PART"));
    // Reading past the end of the disk fails instead of returning data.
    try check(d.read(1 << 40, 1, second) == error.OutOfRange);
}

/// Room for 16 sectors: more than the NVMe driver moves in one command,
/// so a read of all of it is cut in three by the block device's adapter.
var block_buf: [16 * 512]u8 = undefined;

/// The test disk's layout (build.zig makes it with `tools/mkgpt`): 96 MiB,
/// partition 1 from block 2048 to 6143, partition 2 from 6144 to 112639,
/// partition 3 from 112640 to 131038, partition 4 from 131072 to 196574
/// (the last usable block), the first and last block of each marked; then
/// `tools/mkfat` makes the second a FAT32 volume, whose boot sector takes
/// its first block (its last is in a cluster no file uses, and keeps the
/// mark), `tools/mkerofs` the third an EROFS volume, which leaves its
/// first 1024 bytes alone and ends well before its last block: both marks
/// stay; and `tools/mkfs-myfs` the fourth a myfs volume, whose superblock
/// 0 takes its first block (its last 7 are past the volume: the last mark
/// stays).
const test_disk_blocks = 196608;
const part1_first = 2048;
const part1_last = 6143;
const part2_first = 6144;
const part2_last = 112639;
const part3_first = 112640;
const part3_last = 131038;
const part4_first = 131072;
const part4_last = 196574;

/// The line `tools/mkgpt --mark` writes at the start of a partition's
/// first or last block.
fn mark(buf: []u8, number: usize, last: bool) []const u8 {
    return std.fmt.bufPrint(buf, "mkgpt: the {s} block of partition {d}\n", .{ if (last) "last" else "first", number }) catch unreachable;
}

/// Whether `b` is the boot sector `tools/mkfat` writes.
fn isFatBootSector(b: []const u8) bool {
    return std.mem.eql(u8, b[3..11], "MSWIN4.1") and std.mem.eql(u8, b[82..90], "FAT32   ") and b[510] == 0x55 and b[511] == 0xAA;
}

/// The NVMe disk as the block device `nvme0n1`: its geometry, reads of
/// one block and of many that agree, and requests the layer refuses
/// before the driver sees them.
fn blockDeviceNvme() TestError!void {
    const d = helpers.blockDevice("nvme0n1") orelse return error.Failed;
    try check(d.block_size == 512 and d.blocks == test_disk_blocks);
    try check(helpers.blockDevice("nvme9n9") == null);
    var text: [64]u8 = undefined;

    // Sixteen blocks across the end of the first partition, read at
    // once and one at a time.
    const base = part1_last - 7;
    @memset(&block_buf, 0xAA);
    d.read(base, 16, &block_buf) catch return error.Failed;
    for (0..16) |i| {
        d.read(base + i, 1, page_buf[0..512]) catch return error.Failed;
        try check(std.mem.eql(u8, page_buf[0..512], block_buf[i * 512 ..][0..512]));
    }
    try check(std.mem.startsWith(u8, block_buf[7 * 512 ..], mark(&text, 1, true)));
    try check(isFatBootSector(block_buf[8 * 512 ..][0..512]));
    d.read(0, 1, block_buf[0..512]) catch return error.Failed;
    try check(std.mem.startsWith(u8, &block_buf, "Hello from the NVMe test disk!"));
    d.read(d.blocks - 1, 1, block_buf[0..512]) catch return error.Failed; // the backup GPT header
    try check(std.mem.startsWith(u8, &block_buf, "EFI PART"));

    // Refused: past the end, overflowing, empty, a wrong buffer.
    try check(d.read(d.blocks - 1, 2, block_buf[0..1024]) == error.OutOfRange);
    try check(d.read(d.blocks, 1, block_buf[0..512]) == error.OutOfRange);
    try check(d.read(std.math.maxInt(u64), 1, block_buf[0..512]) == error.OutOfRange);
    try check(d.read(0, 0, block_buf[0..0]) == error.OutOfRange);
    try check(d.read(0, 2, block_buf[0..512]) == error.BadBuffer);
    try check(d.read(0, 1, block_buf[0..513]) == error.BadBuffer);
    d.flush() catch return error.Failed;
}

/// The test disk's GPT, found at boot: its three partitions are devices
/// of their own, each a window of the disk that nothing reaches out of.
fn blockDeviceGpt() TestError!void {
    var names: [256]u8 = undefined;
    // (Registered when its driver attached: after the disks the kernel
    // has from boot, the seed's and the boot files'.)
    try check(std.mem.indexOf(u8, helpers.blockDeviceNames(&names), "nvme0n1 nvme0n1p1 nvme0n1p2 nvme0n1p3 nvme0n1p4") != null);
    const disk = helpers.blockDevice("nvme0n1") orelse return error.Failed;
    const one = helpers.blockDevice("nvme0n1p1") orelse return error.Failed;
    const two = helpers.blockDevice("nvme0n1p2") orelse return error.Failed;
    const three = helpers.blockDevice("nvme0n1p3") orelse return error.Failed;
    const four = helpers.blockDevice("nvme0n1p4") orelse return error.Failed;
    try check(helpers.blockDevice("nvme0n1p5") == null);
    try check(four.blocks == part4_last - part4_first + 1 and four.block_size == 512);
    try check(one.blocks == part1_last - part1_first + 1 and two.blocks == part2_last - part2_first + 1);
    try check(three.blocks == part3_last - part3_first + 1);
    try check(one.block_size == 512 and two.block_size == 512 and three.block_size == 512);

    var text: [64]u8 = undefined;
    const b = block_buf[0..512];
    one.read(0, 1, b) catch return error.Failed;
    try check(std.mem.startsWith(u8, b, mark(&text, 1, false)));
    one.read(one.blocks - 1, 1, b) catch return error.Failed;
    try check(std.mem.startsWith(u8, b, mark(&text, 1, true)));
    two.read(0, 1, b) catch return error.Failed;
    try check(isFatBootSector(b)); // the FAT32 volume on it
    two.read(two.blocks - 1, 1, b) catch return error.Failed;
    try check(std.mem.startsWith(u8, b, mark(&text, 2, true)));
    // The third: its marks, and the EROFS superblock at byte 1024.
    three.read(0, 1, b) catch return error.Failed;
    try check(std.mem.startsWith(u8, b, mark(&text, 3, false)));
    three.read(three.blocks - 1, 1, b) catch return error.Failed;
    try check(std.mem.startsWith(u8, b, mark(&text, 3, true)));
    three.read(2, 1, b) catch return error.Failed;
    try check(std.mem.readInt(u32, b[0..4], .little) == helpers.erofs.MAGIC);
    disk.read(part3_first + 2, 1, page_buf[0..512]) catch return error.Failed;
    try check(std.mem.eql(u8, b, page_buf[0..512]));
    try check(three.read(three.blocks, 1, b) == error.OutOfRange);
    // The fourth: its last mark, and myfs's superblock 0 at its start.
    four.read(four.blocks - 1, 1, b) catch return error.Failed;
    try check(std.mem.startsWith(u8, b, mark(&text, 4, true)));
    four.read(0, 1, b) catch return error.Failed;
    try check(std.mem.eql(u8, b[0..8], "MyOS-fs\x00"));
    // The same block through the disk.
    disk.read(part1_first, 1, page_buf[0..512]) catch return error.Failed;
    one.read(0, 1, b) catch return error.Failed;
    try check(std.mem.eql(u8, b, page_buf[0..512]));
    // A read across the end of the first partition is refused, not
    // continued into the second.
    try check(one.read(one.blocks - 1, 2, block_buf[0..1024]) == error.OutOfRange);
    try check(one.read(one.blocks, 1, b) == error.OutOfRange);
    try check(two.read(two.blocks, 1, b) == error.OutOfRange);
    // Multi-block reads through a partition agree with the disk's.
    one.read(one.blocks - 16, 16, &block_buf) catch return error.Failed;
    for (0..16) |i| {
        disk.read(part1_first + one.blocks - 16 + i, 1, page_buf[0..512]) catch return error.Failed;
        try check(std.mem.eql(u8, page_buf[0..512], block_buf[i * 512 ..][0..512]));
    }
}

/// Blocks of the test disk no other case reads: near the end of the second
/// partition, in clusters of its FAT32 volume that no file uses (its files
/// are at the start). `nvmeWrites` uses the first 2101 of them,
/// `nvmeParallel` the 2048 from `parallel_first`.
const scratch_first = part2_last - 6000;
const parallel_first = scratch_first + 2200;

/// Read-only kernel memory, which the controller must never be asked to
/// write into: at its start (straight to its pages) and one byte in
/// (through the bounce page), both looked up in the page tables.
const read_only_block: [1024]u8 align(8) = @splat(0x5A);

/// The marks `tools/mkgpt --mark` left, and the FAT32 boot sector that
/// took the place of the second partition's first, are still where they were.
fn marksIntact() TestError!void {
    const target = helpers.nvme_target;
    const one = helpers.blockDevice(target.name("p1")) orelse return error.Failed;
    const two = helpers.blockDevice(target.name("p2")) orelse return error.Failed;
    const three = helpers.blockDevice(target.name("p3")) orelse return error.Failed;
    var text: [64]u8 = undefined;
    const b = page_buf[0..512];
    for ([_]*const helpers.BlockDevice{ one, two, three }, 1..) |p, number| {
        p.read(0, 1, b) catch return error.Failed;
        // The second partition's first block is its FAT32 volume's boot sector.
        try check(if (number == 2) isFatBootSector(b) else std.mem.startsWith(u8, b, mark(&text, number, false)));
        p.read(p.blocks - 1, 1, b) catch return error.Failed;
        try check(std.mem.startsWith(u8, b, mark(&text, number, true)));
    }
    // The fourth's first block is its myfs volume's superblock 0.
    const four = helpers.blockDevice(target.name("p4")) orelse return error.Failed;
    four.read(four.blocks - 1, 1, b) catch return error.Failed;
    try check(std.mem.startsWith(u8, b, mark(&text, 4, true)));
}

/// Write a pattern to `count` blocks at `lba` of `dev` and read it back,
/// then put back what was there and check that too. `saved` and `data`
/// have room for the blocks.
fn writeAndRestore(dev: *const helpers.BlockDevice, lba: u64, count: u32, seed: u64, saved: []u8, data: []u8) TestError!void {
    const n = @as(usize, count) * 512;
    dev.read(lba, count, saved[0..n]) catch return error.Failed;
    helpers.diskPattern(data[0..n], lba, seed);
    dev.write(lba, count, data[0..n]) catch return error.Failed;
    @memset(data[0..n], 0xEE);
    dev.read(lba, count, data[0..n]) catch return error.Failed;
    try check(helpers.isDiskPattern(data[0..n], lba, seed));
    dev.write(lba, count, saved[0..n]) catch return error.Failed;
    dev.read(lba, count, data[0..n]) catch return error.Failed;
    try check(std.mem.eql(u8, data[0..n], saved[0..n]));
}

/// Eight threads write and read the NVMe disk at once, each its own
/// blocks with its own patterns: from several CPUs where there are
/// several, with several commands in flight at once.
fn nvmeParallel() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("NVMe from several threads", helpers.nvmeParallel(parallel_first));
    try marksIntact();
}

/// A status the controller may be asked again after (no Do Not Retry) is
/// sent again and the request succeeds, with no error for its caller;
/// one with Do Not Retry fails the request at once, with one error; so
/// does one that keeps coming after the retries allowed. A request of two
/// commands whose second fails gets one error. Through the block layer,
/// with the completions' statuses changed by the test kernel's faults.
fn nvmeStatusRetry() TestError!void {
    const nvme = helpers.nvme_target;
    const d = helpers.blockDevice(nvme.name("")) orelse return error.Failed;
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    const memory = helpers.footprint();
    {
        const media_error = 0x281; // unrecovered read error, may be retried
        const dnr = 0x4000;
        const lba = scratch_first + 40;
        const b = block_buf[0 .. 8 * 512];
        helpers.diskPattern(b, lba, 77);
        d.write(lba, 8, b) catch return error.Failed;
        var retries = nvme.retries();
        const failures = nvme.failures();

        // Twice a status that allows another try: the third succeeds.
        try checkAt(@src(), nvme.injectFault(.fail, lba, 2, media_error));
        @memset(b, 0xEE);
        d.read(lba, 8, b) catch return error.Failed;
        try checkAt(@src(), helpers.isDiskPattern(b, lba, 77));
        try checkAt(@src(), nvme.faultsLeft() == 0);
        try checkAt(@src(), nvme.retries() == retries + 2);
        try checkAt(@src(), nvme.failures() == failures);
        // A write the same.
        try checkAt(@src(), nvme.injectFault(.fail, lba, 1, 0x280)); // write fault
        helpers.diskPattern(b, lba, 78);
        d.write(lba, 8, b) catch return error.Failed;
        try checkAt(@src(), nvme.faultsLeft() == 0);
        try checkAt(@src(), nvme.retries() == retries + 3);
        @memset(b, 0xEE);
        d.read(lba, 8, b) catch return error.Failed;
        try checkAt(@src(), helpers.isDiskPattern(b, lba, 78));

        // Do Not Retry: one error at once, nothing sent again.
        retries = nvme.retries();
        try checkAt(@src(), nvme.injectFault(.fail, lba, 1, media_error | dnr));
        try checkAt(@src(), d.read(lba, 8, b) == error.Io);
        try checkAt(@src(), nvme.faultsLeft() == 0);
        try checkAt(@src(), nvme.retries() == retries);
        try checkAt(@src(), nvme.failures() == failures + 1);
        // The next request is not affected.
        d.read(lba, 8, b) catch return error.Failed;
        try checkAt(@src(), helpers.isDiskPattern(b, lba, 78));

        // A status that keeps coming: sent again five times, then one error.
        try checkAt(@src(), nvme.injectFault(.fail, lba, 6, media_error));
        try checkAt(@src(), d.read(lba, 8, b) == error.Io);
        try checkAt(@src(), nvme.faultsLeft() == 0);
        try checkAt(@src(), nvme.retries() == retries + 5);
        try checkAt(@src(), nvme.failures() == failures + 2);

        // A request the adapter cuts in two commands, the second failing:
        // one error for the request.
        const big = helpers.allocBytes(1100 * 512) orelse return error.Failed;
        defer helpers.freeBytes(big);
        try checkAt(@src(), nvme.injectFault(.fail, scratch_first + nvme.pieceBlocks(), 1, media_error | dnr));
        try checkAt(@src(), d.read(scratch_first, 1100, big) == error.Io);
        try checkAt(@src(), nvme.faultsLeft() == 0);
        try checkAt(@src(), nvme.failures() == failures + 3);
        d.read(scratch_first, 1100, big) catch return error.Failed;
        try checkAt(@src(), !nvme.failed());
    }
    try expectFootprint(memory);
}

/// A completion lost (taken off the queue and forgotten, by the test
/// kernel): the command times out, is aborted (QEMU cannot abort one it
/// has done), times out again, and the controller is reset; the command
/// is sent again and the request succeeds, for a write and for a read,
/// with what was written read back.
fn nvmeLostCompletion() TestError!void {
    const nvme = helpers.nvme_target;
    const d = helpers.blockDevice(nvme.name("")) orelse return error.Failed;
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    const memory = helpers.footprint();
    {
        try checkAt(@src(), nvme.setTimeout(100));
        defer _ = nvme.setTimeout(30_000);
        const lba = scratch_first + 60;
        const b = block_buf[0 .. 8 * 512];
        const resets = nvme.resets();
        const aborts = nvme.aborts();
        // The lost commands' own aborts and resets, exactly; the totals at
        // least as many: a command sent again after a reset may itself
        // take longer than 100 ms on a loaded host (`nvme.lost_aborts`).
        const lost_resets = nvme.lostResets();
        const lost_aborts = nvme.lostAborts();
        const failures = nvme.failures();
        for ([_]u64{ 81, 82 }, 1..) |seed, round| {
            helpers.diskPattern(b, lba, seed);
            try checkAt(@src(), nvme.injectFault(.lose, lba, 1, 0));
            var began = root.kernel.clock.nanos();
            d.write(lba, 8, b) catch return error.Failed;
            var took = root.kernel.clock.nanos() - began;
            if (took < 200 * std.time.ns_per_ms or took > 5 * std.time.ns_per_s) {
                report("the lost write took (ms):", took / std.time.ns_per_ms);
                return error.Failed;
            }
            try checkAt(@src(), nvme.faultsLeft() == 0);
            @memset(b, 0xEE);
            try checkAt(@src(), nvme.injectFault(.lose, lba, 1, 0));
            began = root.kernel.clock.nanos();
            d.read(lba, 8, b) catch return error.Failed;
            took = root.kernel.clock.nanos() - began;
            if (took < 200 * std.time.ns_per_ms or took > 5 * std.time.ns_per_s) {
                report("the lost read took (ms):", took / std.time.ns_per_ms);
                return error.Failed;
            }
            try checkAt(@src(), helpers.isDiskPattern(b, lba, seed));
            try checkAt(@src(), nvme.lostResets() == lost_resets + 2 * round);
            try checkAt(@src(), nvme.lostAborts() == lost_aborts + 2 * round);
            try checkAt(@src(), nvme.resets() >= resets + 2 * round);
            try checkAt(@src(), nvme.aborts() >= aborts + 2 * round);
        }
        try checkAt(@src(), nvme.failures() == failures);
        try checkAt(@src(), !nvme.failed() and nvme.busMastering());
        try marksIntact();
    }
    try expectFootprint(memory);
}

/// Requests nobody waits for (`startPages`: the page cache's, started
/// by an I/O thread): a status that allows another try is sent again from
/// the interrupt; a lost completion is found by the watchdog, the command
/// aborted, then the controller reset and the command sent again by the
/// reset; the reader waiting for the page gets it whole each time.
fn nvmeStartedRecovery() TestError!void {
    const nvme = helpers.nvme_target;
    const cache = root.kernel.pagecache;
    const d = helpers.blockDevice(nvme.name("")) orelse return error.Failed;
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    const memory = helpers.footprint();
    {
        const o = cache.openDevice(d) orelse return error.Failed;
        try checkAt(@src(), nvme.setTimeout(100));
        defer _ = nvme.setTimeout(30_000);
        // A page of the scratch blocks, its first block a page's.
        const page: u64 = (scratch_first + 4000 + 7) / 8;
        const lba = page * 8;
        const b = page_buf[0..];
        for ([_]u64{ 91, 92 }) |seed| {
            helpers.diskPattern(b, lba, seed);
            d.write(lba, 8, b) catch return error.Failed;
            _ = cache.forget(o, page, 1);
            const retries = nvme.retries();
            const resets = nvme.resets();
            const aborts = nvme.aborts();
            const lost_aborts = nvme.lostAborts();
            const lost_resets = nvme.lostResets();
            const started = cache.stats().started;
            if (seed == 91) {
                try checkAt(@src(), nvme.injectFault(.fail, lba, 1, 0x281)); // unrecovered read error, may be retried
            } else try checkAt(@src(), nvme.injectFault(.lose, lba, 1, 0));
            const began = root.kernel.clock.nanos();
            cache.prefetch(o, page, 1);
            @memset(b, 0xEE);
            _ = cache.read(o, page * 4096, b) catch return error.Failed;
            const took = root.kernel.clock.nanos() - began;
            try checkAt(@src(), helpers.isDiskPattern(b, lba, seed));
            try checkAt(@src(), nvme.faultsLeft() == 0);
            try checkAt(@src(), cache.stats().started > started);
            // (What the driver did beyond the fault is the host's if a
            // command sent again took longer than 100 ms: then it was
            // aborted first, and every reset follows an abort.)
            const more_aborts = nvme.aborts() - aborts;
            const more_resets = nvme.resets() - resets;
            if (seed == 91) {
                // Sent again for its status, whatever else happened; and
                // nothing lost: the lost command's own counts, which the
                // host's timing does not move, stay as they were.
                try checkAt(@src(), nvme.retries() >= retries + 1);
                try checkAt(@src(), nvme.lostAborts() == lost_aborts and nvme.lostResets() == lost_resets);
                if (more_aborts == 0) {
                    try checkAt(@src(), nvme.retries() == retries + 1);
                    try checkAt(@src(), more_resets == 0);
                } else try checkAt(@src(), more_resets <= more_aborts);
            } else {
                // Its time up: an abort; up again: the reset, which sent it
                // again. Counted for the lost command itself.
                if (took < 200 * std.time.ns_per_ms or took > 5 * std.time.ns_per_s) {
                    report("the lost read took (ms):", took / std.time.ns_per_ms);
                    return error.Failed;
                }
                try checkAt(@src(), nvme.lostAborts() == lost_aborts + 1);
                try checkAt(@src(), nvme.lostResets() == lost_resets + 1);
                try checkAt(@src(), more_aborts >= 1 and more_resets >= 1 and more_resets <= more_aborts);
            }
        }
        try checkAt(@src(), !nvme.failed() and nvme.busMastering());
        _ = cache.dropAll();
        try marksIntact();
    }
    try expectFootprint(memory);
}

/// The controller reset while eight threads have commands in flight:
/// theirs are sent again, and every one reads back what it wrote
/// (`helpers.nvmeResetUnderLoad`).
fn nvmeResetUnderLoad() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("NVMe reset under load", helpers.nvmeResetUnderLoad(parallel_first));
    try marksIntact();
}

/// A command the controller never sees (its doorbell held back) times
/// out, is aborted, times out again, and the controller is reset: each
/// time it is sent again it never starts either, so after the retries
/// allowed the request fails, with one error; the controller is live and
/// the next request succeeds.
fn nvmeNeverCompletes() TestError!void {
    const nvme = helpers.nvme_target;
    const d = helpers.blockDevice(nvme.name("")) orelse return error.Failed;
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    const memory = helpers.footprint();
    {
        try checkAt(@src(), nvme.setTimeout(50));
        defer _ = nvme.setTimeout(30_000);
        const resets = nvme.resets();
        const failures = nvme.failures();
        try checkAt(@src(), nvme.hold(true));
        defer _ = nvme.hold(false);
        const began = root.kernel.clock.nanos();
        try checkAt(@src(), d.read(scratch_first, 3, block_buf[0 .. 3 * 512]) == error.Io);
        const took = root.kernel.clock.nanos() - began;
        // Six tries, each two timeouts long.
        if (took < 600 * std.time.ns_per_ms or took > 10 * std.time.ns_per_s) {
            report("the request took (ms):", took / std.time.ns_per_ms);
            return error.Failed;
        }
        try checkAt(@src(), nvme.resets() == resets + 6);
        try checkAt(@src(), nvme.failures() == failures + 1);
        try checkAt(@src(), nvme.hold(false));
        try checkAt(@src(), !nvme.failed() and nvme.busMastering());
        d.read(1, 1, block_buf[0..512]) catch return error.Failed;
        try checkAt(@src(), std.mem.startsWith(u8, block_buf[0..512], "EFI PART"));
    }
    try expectFootprint(memory);
}

/// The page cache on a disk in memory: reads and writes through it,
/// `sync` on the medium before it returns, errors that stick
/// (`helpers.pageCacheBasics`).
fn pageCacheBasics() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("page cache", helpers.pageCacheBasics());
}

/// Write-back by the thread's timer, by the background threshold, and by
/// the writer itself at the hard threshold.
fn pageCacheWriteback() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("page cache write-back", helpers.pageCacheWriteback());
}

/// A sync asked of a syncer wakes the thread that asked and no other.
fn pageCacheSyncAway() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("page cache sync by a syncer", helpers.pageCacheSyncAway());
}

/// A bounded cache and a machine short of memory: clean pages go, dirty
/// ones are written back first, nothing is lost.
fn pageCachePressure() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("page cache under pressure", helpers.pageCachePressure());
}

/// Eight threads on one cached disk at once, from several CPUs.
fn pageCacheParallel() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("page cache from several threads", helpers.pageCacheParallel());
}

/// The page cache on the NVMe disk: `sync` ends with the controller's
/// Flush; the GPT's marks are still there.
fn pageCacheNvme() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("page cache on NVMe", helpers.pageCacheNvme());
    try marksIntact();
}

/// The page cache's requests of many pages on the NVMe disk: a write of
/// neighbours, read-ahead, readers' commands in flight together.
fn pageCacheNvmeRuns() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("page cache's requests on NVMe", helpers.pageCacheNvmeRuns());
    try marksIntact();
}

/// A command the controller never sees (its doorbell held back) times
/// out, is aborted and times out again, and the reset that follows fails
/// (the test kernel's `fail_reinit`): the controller is given up on, and
/// the disk fails every request; then the driver is killed, and the next
/// resets the controller and serves the disk again.
fn nvmeTimeout() TestError!void {
    const nvme = helpers.nvme_target;
    const d = helpers.blockDevice(nvme.name("")) orelse return error.Failed;
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    const memory = helpers.footprint();
    {
        try checkAt(@src(), nvme.setTimeout(150));
        defer _ = nvme.setTimeout(30_000);
        try checkAt(@src(), nvme.hold(true));
        defer _ = nvme.hold(false);
        try checkAt(@src(), nvme.failReinit(true));
        defer _ = nvme.failReinit(false);
        try check(!nvme.failed() and nvme.busMastering());
        const began = root.kernel.clock.nanos();
        try check(d.read(scratch_first, 3, block_buf[0 .. 3 * 512]) == error.NoDevice);
        const took = root.kernel.clock.nanos() - began;
        if (took < 300 * std.time.ns_per_ms or took > 5 * std.time.ns_per_s) { // two timeouts
            report("the timeout took (ms):", took / std.time.ns_per_ms);
            return error.Failed;
        }
        // (The driver disables the controller; its bus mastering is the
        // kernel's, off when the claim ends.)
        try check(nvme.failed());
        try checkAt(@src(), nvme.hold(false));
        try check(d.read(0, 1, block_buf[0..512]) == error.NoDevice);
        try check(d.write(scratch_first, 1, block_buf[0..512]) == error.NoDevice);
        try check(d.flush() == error.NoDevice);
        // The driver killed: the next resets the controller and serves
        // the disk again (and its claim, the pages the given-up one
        // held, are gone with it).
        try check(nvme_proc_cases.killDriver(nvme.disk().?));
        try check(!nvme.failed());
        d.read(1, 1, block_buf[0..512]) catch return error.Failed;
        try check(std.mem.startsWith(u8, block_buf[0..512], "EFI PART"));
        try marksIntact();
    }
    try expectFootprint(memory);
}

// The NVMe disk whose driver is a process (`nvme_proc_cases.zig`): the
// cases above run on it too (`nvme_target.zig`), and its own.

/// Case `f` on the disk whose driver is a process, once its driver
/// serves it; skipped on a machine without one.
fn onProcessDisk(comptime f: fn () TestError!void) fn () TestError!void {
    return struct {
        fn run() TestError!void {
            _ = root.kernel.driver_programs.waitDisks(10_000);
            const d = nvme_proc_cases.disk() orelse {
                root.print("  skipped: no NVMe disk whose driver is a process\n", .{});
                return;
            };
            try check(root.kernel.pcblock.waitReady(d, 20_000));
            helpers.nvme_target.proc_disk = d;
            defer helpers.nvme_target.proc_disk = null;
            try check(helpers.nvme_target.clear());
            try f();
        }
    }.run;
}

/// NVMe writes through the block layer, read back: runs of one block to
/// past a request's largest (512 KiB, so cut in requests), from buffers at the start of a page, in its middle, in its
/// last block and at an odd address; Force Unit Access; the ends of the
/// disk and of each partition, put back; past the end refused; flush;
/// completions by interrupt. Nothing is left allocated, and the GPT's
/// marks are still there.
fn nvmeWrites() TestError!void {
    const nvme = helpers.nvme_target;
    const d = helpers.blockDevice(nvme.name("")) orelse return error.Failed;
    const one = helpers.blockDevice(nvme.name("p1")) orelse return error.Failed;
    const two = helpers.blockDevice(nvme.name("p2")) orelse return error.Failed;
    try check(nvme.pieceBlocks() == 1024);
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    // The completions by interrupt (a driver process would look first).
    try check(nvme.byInterruptOnly(true));
    defer _ = nvme.byInterruptOnly(false);
    const memory = helpers.footprint();
    {
        const most = 2100;
        const len = most * 512 + 2 * 4096;
        const wbuf = helpers.allocBytes(len) orelse return error.Failed;
        defer helpers.freeBytes(wbuf);
        const rbuf = helpers.allocBytes(len) orelse return error.Failed;
        defer helpers.freeBytes(rbuf);
        const w_page = std.mem.alignForward(usize, @intFromPtr(wbuf.ptr), 4096) - @intFromPtr(wbuf.ptr);
        const r_page = std.mem.alignForward(usize, @intFromPtr(rbuf.ptr), 4096) - @intFromPtr(rbuf.ptr);
        const by_interrupt = nvme.byInterrupt();
        const commands = nvme.commands();

        helpers.diskPattern(page_buf[0..512], scratch_first + most, 99);
        d.write(scratch_first + most, 1, page_buf[0..512]) catch return error.Failed;
        const sizes = [_]u32{ 1, 7, 8, 9, 16, 17, 24, 255, 511, 512, 513, 1024, 1025, most };
        const offsets = [_]usize{ 0, 512, 4096 - 512, 4, 1 };
        var seed: u64 = 2000;
        for (sizes) |n| for (offsets) |off| {
            seed += 1;
            const w = wbuf[w_page + off ..][0 .. n * 512];
            helpers.diskPattern(w, scratch_first, seed);
            d.write(scratch_first, n, w) catch return error.Failed;
            const r = rbuf[r_page + (off * 3) % 4096 ..][0 .. n * 512];
            @memset(r, 0xEE);
            d.read(scratch_first, n, r) catch return error.Failed;
            if (!helpers.isDiskPattern(r, scratch_first, seed)) {
                report("blocks written and read back differ; blocks:", n);
                report("  buffer offset:", off);
                return error.Failed;
            }
        };
        d.read(scratch_first + most, 1, page_buf[0..512]) catch return error.Failed;
        try check(helpers.isDiskPattern(page_buf[0..512], scratch_first + most, 99));

        {
            try check(d.hasFua());
            const fua0 = nvme.fuaWrites();
            const flush0 = nvme.flushes();
            const w = wbuf[w_page..][0 .. 8 * 512];
            helpers.diskPattern(w, scratch_first, 77);
            d.writeFua(scratch_first, 8, w) catch return error.Failed;
            const r = rbuf[r_page..][0 .. 8 * 512];
            d.read(scratch_first, 8, r) catch return error.Failed;
            try check(helpers.isDiskPattern(r, scratch_first, 77));
            try check(nvme.flushes() == flush0);
            d.flush() catch return error.Failed;
            const cached = nvme.flushes() != flush0;
            try check(nvme.fuaWrites() == fua0 + (if (cached) @as(u64, 1) else 0));
        }

        const saved = rbuf[r_page..][0 .. 17 * 512];
        const data = wbuf[w_page..][0 .. 17 * 512];
        try writeAndRestore(d, 0, 1, 1, saved, data);
        try writeAndRestore(d, d.blocks - 1, 1, 2, saved, data);
        try writeAndRestore(d, d.blocks - 17, 17, 3, saved, data);
        try writeAndRestore(one, 0, 1, 4, saved, data);
        try writeAndRestore(one, one.blocks - 1, 1, 5, saved, data);
        try writeAndRestore(two, 0, 1, 6, saved, data);
        try writeAndRestore(two, two.blocks - 17, 17, 7, saved, data);
        helpers.diskPattern(data[0..512], 5, 8);
        one.write(5, 1, data[0..512]) catch return error.Failed;
        d.read(part1_first + 5, 1, saved[0..512]) catch return error.Failed;
        try check(helpers.isDiskPattern(saved[0..512], 5, 8));

        try check(d.write(d.blocks, 1, data[0..512]) == error.OutOfRange);
        try check(d.write(d.blocks - 1, 2, data[0..1024]) == error.OutOfRange);
        try check(one.write(one.blocks - 1, 2, data[0..1024]) == error.OutOfRange);
        try check(two.write(two.blocks, 1, data[0..512]) == error.OutOfRange);
        try marksIntact();

        const flushes = nvme.flushes();
        d.flush() catch return error.Failed;
        two.flush() catch return error.Failed;
        try check(nvme.flushes() == flushes + 2);

        // The completions came by interrupt (the driver also looks at
        // its queues on its way back to waiting, and may take some
        // there first).
        const by_irq = nvme.byInterrupt() - by_interrupt;
        const sent = nvme.commands() - commands;
        if (by_irq == 0 or sent < 200) {
            report("completions by interrupt:", by_irq);
            report("commands:", sent);
            return error.Failed;
        }
    }
    try expectFootprint(memory);
}

/// 256 requests of 64 pages at once (`nvme_proc_cases.many`).
fn procMany() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("NVMe driver process: many large requests", nvme_proc_cases.many(helpers.nvme_target.proc_disk.?));
}

/// A myfs volume written while its driver is killed again and again
/// (`nvme_proc_cases.killedUnderWrites`).
fn procKilledUnderWrites() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    // (The first myfs volume mounted starts the threads that are kept:
    // the committer, the releaser. Mounted once before, so that they
    // are there before memory is looked at.)
    root.kernel.fs.myfsfs.mount("nvme1n1p4", "/mnt", false) catch return error.Failed;
    root.kernel.fs.myfsfs.unmount("/mnt") catch return error.Failed;
    const memory = helpers.footprint();
    try expectChecks("NVMe driver process: killed under writes", nvme_proc_cases.killedUnderWrites(helpers.nvme_target.proc_disk.?));
    _ = root.kernel.pagecache.dropAll();
    try expectFootprint(memory);
}

/// A disk in memory, partitioned and added as a driver adds one: its
/// partitions are registered, are written through into the right blocks
/// and no further, and the registry refuses what it must. Nothing is
/// left allocated.
/// The byte at `offset` of `data/pattern.bin` on the test disk's FAT32
/// volume (`tools/mkfat --pattern`, `patternByte`).
fn patternByte(offset: u64) u8 {
    const x = offset *% 0x9E37_79B1;
    return @truncate((x >> 24) ^ (offset >> 9));
}

var fat_buf: [307200]u8 = undefined;
var fat_names: [512]u8 = undefined;

/// The FAT32 volume on the test disk's second partition (`tools/mkfat`,
/// from `tests/fixtures/fat`), mounted at /mnt through NVMe and read
/// through the VFS: files of every kind of name, a file of 600 clusters
/// in pieces of every size, listings, busy while a file is held; then
/// unmounted, with the kernel's memory as it was.
fn fatVolume() TestError!void {
    const fatfs = helpers.fatfs;
    const vfs = helpers.Vfs;
    // Once first: the heap's caches grow to what a mount takes.
    fatfs.mount("nvme0n1p2", "/mnt", true) catch return error.Failed;
    fatfs.unmount("/mnt") catch return error.Failed;
    const memory = helpers.footprint();

    fatfs.mount("nvme0n1p2", "/mnt", true) catch return error.Failed;
    try check(fatfs.mountedCount() == 1);
    // Refused: the device again, the directory again, no FAT32, no device.
    try check(fatfs.mount("nvme0n1p2", "/media", true) == error.Busy);
    try check(fatfs.mount("nvme0n1p1", "/mnt", true) == error.Busy);
    try check(fatfs.mount("nvme0n1p1", "/media", true) == error.Unrecognized);
    try check(fatfs.mount("nvme0n1p3", "/media", true) == error.Unrecognized); // EROFS
    try check(fatfs.mount("nvme9n9", "/media", true) == error.NoDevice);
    try check(fatfs.unmount("/media") == error.NotMounted);

    const small = page_buf[0..512];
    try check(std.mem.eql(u8, helpers.vfsContents("/mnt/README.TXT", small, 256) orelse "", "Hello from a FAT32 volume.\n"));
    try check(std.mem.eql(u8, helpers.vfsContents("/mnt/notes.txt", small, 256) orelse "", "lower case, kept short\n"));
    try check(std.mem.eql(u8, helpers.vfsContents("/mnt/a file with a LONG name.txt", small, 256) orelse "", "long names work\n"));
    try check(std.mem.eql(u8, helpers.vfsContents("/mnt/Ünïcödé ñame.txt", small, 256) orelse "", "non-ASCII names work\n"));
    try check(std.mem.eql(u8, helpers.vfsContents("/mnt/docs/guide/deep/nested file.md", small, 256) orelse "", "three levels down\n"));
    try check(std.mem.eql(u8, helpers.vfsContents("/mnt/empty.dat", small, 256) orelse "x", ""));
    try check(vfs.lookup("/mnt/docs") == null and vfs.isDirectory("/mnt/docs/guide") and !vfs.isDirectory("/mnt/README.TXT"));
    for ([_]usize{ 256, 4096, 5000, fat_buf.len }) |piece| {
        @memset(&fat_buf, 0);
        const data = helpers.vfsContents("/mnt/data/pattern.bin", &fat_buf, piece) orelse return error.Failed;
        try check(data.len == fat_buf.len);
        for (data, 0..) |b, i| if (b != patternByte(i)) return error.Failed;
    }
    try check(std.mem.eql(u8, helpers.vfsListing("/mnt", &fat_names), "A file with a long name.txt|MixedCase.Txt|README.TXT|docs|empty.dat|notes.txt|Ünïcödé ñame.txt|data"));
    try check(std.mem.eql(u8, helpers.vfsListing("/mnt/docs/guide", &fat_names), "deep"));
    // The node holds the volume: not unmounted while it is held.
    const node = vfs.lookup("/mnt/data/pattern.bin") orelse return error.Failed;
    try check(vfs.inoOf(&node) != 0 and vfs.inoOf(&node) != node.ctx);
    try check(fatfs.unmount("/mnt") == error.Busy);
    try check(helpers.vfsContents("/mnt/README.TXT", small, 256) != null); // still there
    var piece: [16]u8 = undefined;
    try check((vfs.readChecked(&node, 300_000, &piece) catch 0) == 16 and piece[0] == patternByte(300_000));
    try check(vfs.write(&node, 0, "x") == error.ReadOnly);
    if (vfs.create("/mnt/new")) |made| {
        vfs.release(&made);
        return error.Failed;
    } else |e| try check(e == error.ReadOnly);
    vfs.release(&node);
    fatfs.unmount("/mnt") catch return error.Failed;
    try check(fatfs.mountedCount() == 0);
    try check(vfs.lookup("/mnt/README.TXT") == null and vfs.isDirectory("/mnt"));
    try check(std.mem.eql(u8, helpers.vfsListing("/mnt", &fat_names), ""));
    try expectFootprint(memory);
}

/// `/test/fat` mounts the volume with `mount(2)`, walks it with the
/// ordinary calls and unmounts it; the kernel's memory is as it was.
fn fatProgram() TestError!void {
    _ = helpers.runProgram("/test/fat"); // warmed up
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/fat") orelse return error.Failed;
    if (code != 0) report("/test/fat failed check", code);
    try check(code == 0);
    try check(helpers.fatfs.mountedCount() == 0);
    try expectFootprint(memory);
}

/// FAT32 written on a disk in memory through the VFS (`fat_cases.memory`).
/// Run twice: the first mount starts the committer thread and grows the
/// heap's caches, which stay.
fn fatWriteMemory() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    _ = myfs_cases.onThread(fat_cases.memory);
    try expectChecks("FAT32 written in memory", myfs_cases.onThread(fat_cases.memory));
}

/// The committer writes entries and syncs by itself, after its time.
fn fatWriteCommitter() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("FAT32 committer", myfs_cases.onThread(fat_cases.committer));
}

/// A disk that fails: the volume refuses every change and sync after it.
fn fatWriteFailing() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("FAT32 on a failing disk", myfs_cases.onThread(fat_cases.failing));
}

/// The test disk's FAT32 partition through NVMe, written and read again.
fn fatWriteNvme() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("FAT32 written on NVMe", myfs_cases.onThread(fat_cases.nvme));
    try marksIntact();
}

/// `/test/fatwrite`: the test disk's FAT32 volume written with the
/// ordinary calls (ring 3); the kernel's memory as it was after.
fn fatWriteProgram() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    const warm = helpers.runProgram("/test/fatwrite") orelse return error.Failed; // warmed up
    if (warm != 0) {
        report("/test/fatwrite (the first run) failed check", warm);
        _ = myfs_cases.onThread(myfs_cases.unmountMnt); // what it may have left
    }
    _ = helpers.page_cache.dropAll();
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/fatwrite") orelse return error.Failed;
    if (code != 0) {
        report("/test/fatwrite failed check", code);
        _ = myfs_cases.onThread(myfs_cases.unmountMnt); // for the cases after it
    }
    try check(code == 0);
    try check(helpers.page_cache.dropAll() == 0);
    try expectFootprint(memory);
}

/// 2026-01-01 00:00 UTC, in nanoseconds: the time `tools/mkerofs` gives
/// everything on the test disk's EROFS volume.
const MKEROFS_TIME_NS: i64 = 1_767_225_600 * std.time.ns_per_s;

/// The EROFS volume on the test disk's third partition (`tools/mkerofs`,
/// from `tests/fixtures/erofs`), mounted at /mnt through NVMe and read
/// through the VFS: files of every kind of name, a file of 75 blocks in
/// pieces of every size, a program, listings with links, modes, owners
/// and times of files and directories, symbolic links; busy while a file
/// is held; then unmounted, with the kernel's memory as it was.
fn erofsVolume() TestError!void {
    const erofsfs = helpers.erofsfs;
    const fatfs = helpers.fatfs;
    const vfs = helpers.Vfs;
    // Once first: the heap's caches grow to what a mount takes.
    erofsfs.mount("nvme0n1p3", "/mnt") catch return error.Failed;
    fatfs.unmount("/mnt") catch return error.Failed;
    const memory = helpers.footprint();

    erofsfs.mount("nvme0n1p3", "/mnt") catch return error.Failed;
    // Unmounted on a failure too (unless a node is still held), so that
    // the cases after this one find /mnt as it was.
    errdefer fatfs.unmount("/mnt") catch {};
    try checkAt(@src(), fatfs.mountedCount() == 1);
    // Refused: the device again (as either format), the directory again,
    // no EROFS there, no device.
    try checkAt(@src(), erofsfs.mount("nvme0n1p3", "/media") == error.Busy);
    try checkAt(@src(), fatfs.mount("nvme0n1p3", "/media", true) == error.Busy);
    try checkAt(@src(), erofsfs.mount("nvme0n1p2", "/mnt") == error.Busy);
    try checkAt(@src(), erofsfs.mount("nvme0n1p2", "/media") == error.Unrecognized); // FAT32
    try checkAt(@src(), erofsfs.mount("nvme0n1p1", "/media") == error.Unrecognized);
    try checkAt(@src(), erofsfs.mount("nvme9n9", "/media") == error.NoDevice);

    const small = page_buf[0..512];
    try checkAt(@src(), std.mem.eql(u8, helpers.vfsContents("/mnt/README.txt", small, 256) orelse "", "Hello from an EROFS volume.\n"));
    try checkAt(@src(), std.mem.eql(u8, helpers.vfsContents("/mnt/a file with a rather long name that goes on and on.txt", small, 256) orelse "", "long names work\n"));
    try checkAt(@src(), std.mem.eql(u8, helpers.vfsContents("/mnt/Ünïcödé ñame.txt", small, 256) orelse "", "non-ASCII names work\n"));
    try checkAt(@src(), std.mem.eql(u8, helpers.vfsContents("/mnt/docs/guide/deep/nested file.md", small, 256) orelse "", "three levels down\n"));
    try checkAt(@src(), std.mem.eql(u8, helpers.vfsContents("/mnt/empty.dat", small, 256) orelse "x", ""));
    try checkAt(@src(), helpers.vfsContents("/mnt/readme.txt", small, 256) == null); // names as they are
    try checkAt(@src(), vfs.lookup("/mnt/docs") == null and vfs.isDirectory("/mnt/docs/guide") and !vfs.isDirectory("/mnt/README.txt"));
    for ([_]usize{ 256, 4096, 5000, fat_buf.len }) |piece| {
        @memset(&fat_buf, 0);
        const data = helpers.vfsContents("/mnt/data/pattern.bin", &fat_buf, piece) orelse return error.Failed;
        try checkAt(@src(), data.len == fat_buf.len);
        for (data, 0..) |b, i| if (b != patternByte(i)) return error.Failed;
    }
    // Read through the cache (`erofsfs.zig`): the file's pages are the
    // cache's now, as the file's own, and reading it again, and listing
    // its directory again, asks the volume for nothing. Counted as the
    // volume's pages asked to be read (`erofsfs.pagesAsked`), not as the
    // cache's reads (`stats().reads`): those count a read when it ends,
    // of any object, and the first read above leaves the device's
    // read-ahead past the file's end in flight (32 pages, nobody waits
    // for them), which a busy host lets end inside this window. Only
    // pages of this volume evicted under pressure meanwhile would have the
    // volume asked again (`erofsfs.pagesEvicted`: its own, not the cache's
    // evictions of any object).
    {
        const cache = root.kernel.pagecache;
        const node = vfs.lookup("/mnt/data/pattern.bin") orelse return error.Failed;
        defer vfs.release(&node);
        const before = cache.stats();
        const asked = erofsfs.pagesAsked(&node);
        const evicted = erofsfs.pagesEvicted(&node);
        try checkAt(@src(), before.file_pages >= fat_buf.len / 4096);
        const data = helpers.vfsContents("/mnt/data/pattern.bin", &fat_buf, 3000) orelse return error.Failed;
        try checkAt(@src(), data.len == fat_buf.len and data[70_000] == patternByte(70_000));
        _ = helpers.vfsListing("/mnt/data", &fat_names);
        _ = helpers.vfsListing("/mnt/data", &fat_names);
        const now = erofsfs.pagesAsked(&node);
        if (now != asked) report("pages asked of the volume again:", now - asked);
        try checkAt(@src(), now == asked or erofsfs.pagesEvicted(&node) != evicted);
    }
    // The program (a megabyte, in a debug build): its start and its end.
    const hello = vfs.lookup("/mnt/bin/hello") orelse return error.Failed;
    const head = vfs.readChecked(&hello, 0, small) catch 0;
    const elf = std.mem.startsWith(u8, small, "\x7fELF");
    const tail = vfs.readChecked(&hello, hello.size - 100, small) catch 0;
    vfs.release(&hello);
    try checkAt(@src(), hello.size > 1000 and head == 512 and elf and tail == 100);
    try checkAt(@src(), std.mem.eql(u8, helpers.vfsListing("/mnt", &fat_names), "README.txt|a file with a rather long name that goes on and on.txt|bin|data|docs|empty.dat|etc|link-to-readme|motd|usr|Ünïcödé ñame.txt"));
    try checkAt(@src(), std.mem.eql(u8, helpers.vfsListing("/mnt/docs", &fat_names), "guide|up"));
    // Symbolic links, as they are stored.
    var target: [64]u8 = undefined;
    try checkAt(@src(), vfs.readLink("/mnt/link-to-readme", &target) == 10 and std.mem.eql(u8, target[0..10], "README.txt"));
    try checkAt(@src(), vfs.readLink("/mnt/motd", &target) == 9 and std.mem.eql(u8, target[0..9], "/etc/motd"));
    try checkAt(@src(), vfs.readLink("/mnt/README.txt", &target) == null and vfs.isLink("/mnt/docs/up"));
    // Modes, owners, times, of directories too.
    var m: vfs.Meta = undefined;
    try checkAt(@src(), vfs.metaAt("/mnt/docs", &m) and m.mode == 0o755 and m.nlink == 3 and m.mtime == MKEROFS_TIME_NS and m.ino != 0);
    try checkAt(@src(), vfs.modeOf("/mnt/etc") == 0o755);
    try checkAt(@src(), vfs.metaAt("/mnt", &m) and m.nlink == 7);
    const secret = vfs.lookup("/mnt/etc/secret") orelse return error.Failed;
    // Let go of on a failure too, so that the volume can be unmounted.
    var holding_secret = true;
    errdefer if (holding_secret) vfs.release(&secret);
    const sm = vfs.metaOf(&secret) orelse return error.Failed;
    try checkAt(@src(), sm.mode == 0o600 and sm.uid == 1000 and sm.gid == 1000 and sm.mtime == MKEROFS_TIME_NS and sm.nlink == 1);
    try checkAt(@src(), std.mem.eql(u32, &(vfs.ownerOf("/mnt/etc/secret") orelse return error.Failed), &[2]u32{ 1000, 1000 }));
    // The node holds the volume: not unmounted while it is held.
    const node = vfs.lookup("/mnt/data/pattern.bin") orelse return error.Failed;
    var holding_node = true;
    errdefer if (holding_node) vfs.release(&node);
    const again = vfs.lookup("/mnt/data/pattern.bin") orelse return error.Failed;
    try checkAt(@src(), vfs.inoOf(&node) != 0 and vfs.inoOf(&node) == vfs.inoOf(&again) and vfs.inoOf(&node) != vfs.inoOf(&secret));
    vfs.release(&again);
    try checkAt(@src(), fatfs.unmount("/mnt") == error.Busy);
    try checkAt(@src(), helpers.vfsContents("/mnt/README.txt", small, 256) != null); // still there
    var piece: [16]u8 = undefined;
    try checkAt(@src(), (vfs.readChecked(&node, 300_000, &piece) catch 0) == 16 and piece[0] == patternByte(300_000));
    try checkAt(@src(), vfs.write(&node, 0, "x") == error.ReadOnly);
    if (vfs.create("/mnt/new")) |made| {
        vfs.release(&made);
        return error.Failed;
    } else |e| try checkAt(@src(), e == error.ReadOnly);
    try checkAt(@src(), vfs.mkdir("/mnt/dir") == error.ReadOnly);
    vfs.release(&node);
    holding_node = false;
    vfs.release(&secret);
    holding_secret = false;
    fatfs.unmount("/mnt") catch return error.Failed;
    try checkAt(@src(), fatfs.mountedCount() == 0);
    try checkAt(@src(), vfs.lookup("/mnt/README.txt") == null and vfs.isDirectory("/mnt"));
    try checkAt(@src(), std.mem.eql(u8, helpers.vfsListing("/mnt", &fat_names), ""));
    try expectFootprint(memory);
}

/// The byte at `offset` of `mkerofs --text` (`textByte` of
/// `tools/mkerofs/image.zig`).
fn textByte(offset: u64) u8 {
    const words = "the quick brown fox jumps over the lazy dog; ";
    const line = offset / 64;
    const col = offset % 64;
    if (col == 63) return '\n';
    if (col == 7) return ' ';
    if (col < 7) {
        var d = line;
        for (0..6 - col) |_| d /= 10;
        return '0' + @as(u8, @intCast(d % 10));
    }
    return words[@intCast((col + line) % words.len)];
}

/// Whether the file at `path` is `size` bytes of what `want` gives, read
/// through the VFS in pieces of `piece` bytes (from `start` on).
fn compressedMatches(path: []const u8, size: u64, piece: usize, start: u64, want: *const fn (u64) u8) TestError!bool {
    const vfs = helpers.Vfs;
    const node = vfs.lookup(path) orelse return false;
    defer vfs.release(&node);
    if (node.size != size) return false;
    var at: u64 = start;
    while (at < size) {
        const len: usize = @intCast(@min(size - at, piece));
        const n = vfs.readChecked(&node, at, fat_buf[0..len]) catch return false;
        if (n != len) return false;
        for (fat_buf[0..n], 0..) |b, i| if (b != want(at + i)) return false;
        at += n;
    }
    return true;
}

fn zeroByte(_: u64) u8 {
    return 0;
}

fn patternByteAt(offset: u64) u8 {
    return patternByte(offset);
}

/// Compressed files of the test disk's EROFS volume (`data/z/full` and
/// `data/z/compact`, made by `tools/mkerofs` with LZ4: text, zeros, the
/// pattern stored as it is, a small text inline) read through the VFS and
/// the page cache, in pieces of several sizes, from the start and from
/// the middle; a pcluster made damaged on the disk is `error.Io` to a
/// read, and with it put back the file reads again; the kernel's memory
/// is as it was.
fn erofsCompressed() TestError!void {
    const erofsfs = helpers.erofsfs;
    const fatfs = helpers.fatfs;
    erofsfs.mount("nvme0n1p3", "/mnt") catch return error.Failed;
    fatfs.unmount("/mnt") catch return error.Failed;
    _ = helpers.page_cache.dropAll();
    const memory = helpers.footprint();

    erofsfs.mount("nvme0n1p3", "/mnt") catch return error.Failed;
    var mounted = true;
    errdefer if (mounted) fatfs.unmount("/mnt") catch {};
    for ([_][]const u8{ "full", "compact" }) |form| {
        var p: [64]u8 = undefined;
        const files = [_]struct { name: []const u8, size: u64, want: *const fn (u64) u8 }{
            .{ .name = "text.txt", .size = 1 << 20, .want = textByte },
            .{ .name = "zeros.bin", .size = 2 << 20, .want = zeroByte },
            .{ .name = "pattern.bin", .size = 307200, .want = patternByteAt },
            .{ .name = "small.txt", .size = 3000, .want = textByte },
        };
        for (files) |f| {
            const path = std.fmt.bufPrint(&p, "/mnt/data/z/{s}/{s}", .{ form, f.name }) catch return error.Failed;
            // From the middle first (the extent decoded from its start),
            // then whole in pages, then in odd pieces from the cache.
            try checkAt(@src(), try compressedMatches(path, f.size, 4093, f.size / 2 + 17, f.want));
            try checkAt(@src(), try compressedMatches(path, f.size, 4096, 0, f.want));
            try checkAt(@src(), try compressedMatches(path, f.size, 100_000, 0, f.want));
        }
    }
    fatfs.unmount("/mnt") catch return error.Failed;
    mounted = false;
    _ = helpers.page_cache.dropAll();

    try erofsDamaged();

    // Put back: it reads again.
    erofsfs.mount("nvme0n1p3", "/mnt") catch return error.Failed;
    mounted = true;
    try checkAt(@src(), try compressedMatches("/mnt/data/z/full/text.txt", 1 << 20, 4096, 0, textByte));
    fatfs.unmount("/mnt") catch return error.Failed;
    mounted = false;
    _ = helpers.page_cache.dropAll();
    try expectFootprint(memory);
}

/// `erofsCompressed`'s damage: the first pcluster of
/// `data/z/full/text.txt` filled with 0xFF on the disk is `error.Io` to a
/// read, the other form's file reads as ever, and the pcluster is put
/// back. A function of its own: what it holds (a volume opened beside
/// the mount, the bytes kept) is let go before the caller looks at the
/// kernel's memory, and is not on the stack under the caller's reads.
noinline fn erofsDamaged() TestError!void {
    const erofsfs = helpers.erofsfs;
    const fatfs = helpers.fatfs;
    const vfs = helpers.Vfs;
    var mounted = false;
    errdefer if (mounted) fatfs.unmount("/mnt") catch {};
    // Damage: the first pcluster of data/z/full/text.txt (where lcluster
    // 0's index, in the full form, says) filled with 0xFF on the disk.
    const dev = helpers.blockDevice("nvme0n1p3") orelse return error.Failed;
    try checkAt(@src(), dev.block_size == 512); // the test disk's NVMe namespace
    const at = try firstPcluster(dev);
    // (Not in `fat_buf`: `compressedMatches` reads into that.)
    const saved = root.kernel.heap.allocator.alloc(u8, 8192) catch return error.Failed;
    defer root.kernel.heap.allocator.free(saved);
    dev.read(at / 512, 8, saved[0..4096]) catch return error.Failed;
    try checkAt(@src(), !std.mem.allEqual(u8, saved[0..4096], 0));
    const ff = saved[4096..8192];
    @memset(ff, 0xFF);
    dev.write(at / 512, 8, ff) catch return error.Failed;
    var restored = false;
    defer if (!restored) dev.write(at / 512, 8, saved[0..4096]) catch {};

    erofsfs.mount("nvme0n1p3", "/mnt") catch return error.Failed;
    mounted = true;
    {
        const node = vfs.lookup("/mnt/data/z/full/text.txt") orelse return error.Failed;
        defer vfs.release(&node);
        var piece: [100]u8 = undefined;
        try checkAt(@src(), vfs.readChecked(&node, 10, &piece) == error.Io);
        // The other form's file is not touched.
        try checkAt(@src(), try compressedMatches("/mnt/data/z/compact/text.txt", 1 << 20, 65536, 0, textByte));
    }
    fatfs.unmount("/mnt") catch return error.Failed;
    mounted = false;
    _ = helpers.page_cache.dropAll();
    dev.write(at / 512, 8, saved[0..4096]) catch return error.Failed;
    restored = true;
}

/// Where on the test disk's EROFS volume the first pcluster of
/// `data/z/full/text.txt` is (what lcluster 0's index, in the full form,
/// says), in bytes. A function of its own: the volume opened to find it
/// and the inode are let go before anything is read through the mount.
noinline fn firstPcluster(dev: *const helpers.BlockDevice) TestError!u64 {
    const erofs = helpers.erofs;
    const vol = root.kernel.heap.allocator.create(erofs.Volume) catch return error.Failed;
    defer root.kernel.heap.allocator.destroy(vol);
    vol.open(.{ .ctx = dev, .block_size = dev.block_size, .blocks = dev.blocks, .read = diskReadFn }) catch return error.Failed;
    var ino: erofs.Inode = undefined;
    vol.lookupInto("/data/z/full/text.txt", &ino) catch return error.Failed;
    try checkAt(@src(), ino.layout == .compressed_full);
    const index0 = std.mem.alignForward(u64, ino.data_at, 8) + 16;
    var sector: [512]u8 = undefined;
    dev.read(index0 / 512, 1, &sector) catch return error.Failed;
    if (index0 % 512 + 8 > 512) return error.Failed; // mkerofs keeps it in one sector here
    const blkaddr = std.mem.readInt(u32, sector[@intCast(index0 % 512 + 4)..][0..4], .little);
    return @as(u64, blkaddr) * vol.block_size;
}

fn diskReadFn(ctx: *const anyopaque, lba: u64, count: u32, buf: []u8) error{Io}!void {
    const dev: *const helpers.BlockDevice = @ptrCast(@alignCast(ctx));
    dev.read(lba, count, buf) catch return error.Io;
}

/// `/test/erofs` mounts the volume with `mount(2)`, walks it with the
/// ordinary calls, runs a program from it and unmounts it; the kernel's
/// memory is as it was.
fn erofsProgram() TestError!void {
    _ = helpers.runProgram("/test/erofs"); // warmed up
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/erofs") orelse return error.Failed;
    if (code != 0) report("/test/erofs failed check", code);
    try check(code == 0);
    try check(helpers.erofsfs.mountedCount() == 0);
    try expectFootprint(memory);
}

/// Two processes reading 4 KiB blocks of one EROFS file at once
/// (`/test/erofs readers`, 64 reads each) ask the disk for one read a
/// block, plus the few of the mount and the lookup. Read in 256-byte
/// pieces, each taking the volume's mutex, they were handed it in turn
/// and every piece read the other's block over again: up to 16 reads of
/// the disk a block (`erofsfs.zig`; 2.8 ms a read with two threads in
/// `tools/bench`, against 90 µs with one).
fn erofsReaders() TestError!void {
    const nvme = helpers.nvme_target;
    const before = nvme.byInterrupt() + nvme.byWaiter();
    const code = helpers.runProgramArgs("/test/erofs", &.{ "/test/erofs", "readers" }, &.{}) orelse return error.Failed;
    const after = nvme.byInterrupt() + nvme.byWaiter();
    if (code != 0) report("/test/erofs readers failed check", code);
    try check(code == 0);
    const commands = after - before;
    if (commands > 2 * 64 + 64) report("disk reads for 128 reads of a 4 KiB block", commands);
    try check(commands <= 2 * 64 + 64);
    try check(helpers.erofsfs.mountedCount() == 0);
}

/// myfs on a disk in memory through the VFS (`myfs_cases.memory`). Run
/// twice: the first mount starts the committer thread and grows the
/// heap's caches, which stay.
fn myfsMemory() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    _ = myfs_cases.onThread(myfs_cases.memory);
    try expectChecks("myfs in memory", myfs_cases.onThread(myfs_cases.memory));
}

/// A myfs volume laid over the root as an overlay
/// (`image_cases.overlayCase`), and the partitions the command line names
/// (`image_cases.labels`). The first twice: the heap's caches.
fn systemImage() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    _ = myfs_cases.onThread(image_cases.overlayCase);
    try expectChecks("a state laid over the root", myfs_cases.onThread(image_cases.overlayCase));
    try expectChecks("partitions by label", myfs_cases.onThread(image_cases.labels));
}

/// What the overlay keeps of which layers apply under a directory, while
/// other CPUs ask it and this one changes directories under it
/// (`image_cases.keptUnderChanges`).
fn overlayKept() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("what the overlay keeps, under changes", myfs_cases.onThread(image_cases.keptUnderChanges));
}

/// The deepest calls into a filesystem, on a volume read cold through the
/// overlay (`image_cases.coldCase`): the suite's stack peak covers them.
fn systemImageCold() TestError!void {
    if (!helpers.haveFixtures(&.{"musl-hello-static-pie"})) return;
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    image_cases.cold_program = buildElf(.{ .offset = 0, .filesz = 0x1000, .phnum = 2, .interp = image_cases.COLD_INTERP });
    try expectChecks("calls through the overlay, read cold", myfs_cases.onThread(image_cases.coldCase));
    try expectChecks("the same, the overlay's top a directory of the volume", myfs_cases.onThread(image_cases.coldTreeCase));
}

/// A file that is read keeps its pages in the cache
/// (`myfs_cases.cachedReads`). Twice, as `myfsMemory`.
fn myfsCachedReads() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    _ = myfs_cases.onThread(myfs_cases.cachedReads);
    try expectChecks("myfs cached reads", myfs_cases.onThread(myfs_cases.cachedReads));
}

/// A short link's target is in the volume's tree, a long one's in a
/// block (`myfs_cases.linkTargets`). Twice, as `myfsMemory`.
fn myfsLinkTargets() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    _ = myfs_cases.onThread(myfs_cases.linkTargets);
    try expectChecks("myfs link targets", myfs_cases.onThread(myfs_cases.linkTargets));
}

/// The committer commits by itself, after its time and when much waits.
fn myfsCommitter() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("myfs committer", myfs_cases.onThread(myfs_cases.committer));
}

/// `fsync` on a disk with Force Unit Access: one flush, then the
/// superblock written with it (`myfs_cases.fuaCommit`).
fn myfsFuaCommit() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("myfs fua commit", myfs_cases.onThread(myfs_cases.fuaCommit));
}

/// A commit lets changes in while it flushes (`myfs_cases.commitLetsIn`).
fn myfsCommitLetsIn() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("myfs commit lets changes in", myfs_cases.onThread(myfs_cases.commitLetsIn));
}

/// Several `fsync`s waiting for a commit share the next one
/// (`myfs_cases.groupCommit`).
fn myfsGroupCommit() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("myfs group commit", myfs_cases.onThread(myfs_cases.groupCommit));
}

/// What a crash left on the orphan list is freed by the next mount, by
/// the committer (`myfs_cases.crashOrphans`).
fn myfsCrashOrphans() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("myfs orphans of a crash", myfs_cases.onThread(myfs_cases.crashOrphans));
}

/// A file unlinked while open gives its room back at its last close
/// (`myfs_cases.roomAtClose`).
fn myfsRoomAtClose() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("myfs room at the last close", myfs_cases.onThread(myfs_cases.roomAtClose));
}

/// A disk that fails: the error sticks, to every `fsync`, and the last
/// commit is what mounts again.
fn myfsFailing() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("myfs on a failing disk", myfs_cases.onThread(myfs_cases.failing));
}

/// The writing side: delayed allocation (`myfs_cases.delayed`).
fn myfsDelayed() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("myfs written into the pages", myfs_cases.onThread(myfs_cases.delayed));
}

/// Four threads on several CPUs, in directories of their own and in one
/// they share.
fn myfsParallel() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("myfs from several threads", myfs_cases.onThread(myfs_cases.parallel));
}

/// Paths walked once, through links and mounts and under a view
/// (`walk_cases.walks`).
fn pathWalks() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("path walk", myfs_cases.onThread(walk_cases.walks));
}

/// A filesystem mounted and unmounted while other CPUs walk into it
/// (`walk_cases.mountsUnderWalks`).
fn pathWalkMounts() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("mounts under walks", myfs_cases.onThread(walk_cases.mountsUnderWalks));
}

/// Directories held while they are renamed and removed, read from other
/// CPUs meanwhile (`walk_cases.heldDirs`).
fn heldDirectories() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("held directories", myfs_cases.onThread(walk_cases.heldDirs));
}

/// What `stat` says by the handle a walk found, and a rename of a
/// directory's parent not losing it (`walk_cases.walkedMeta`).
fn walkedMeta() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("walked meta", myfs_cases.onThread(walk_cases.walkedMeta));
}

/// A file made with its mode and owner in `/tmp` has them, and leaves
/// what is kept of directories' bits right (`walk_cases.madeOwned`).
fn madeOwned() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("a file made with its owner", myfs_cases.onThread(walk_cases.madeOwned));
}

/// An open directory and a working directory as objects, and the links
/// of `/proc` that lead to one (`/test/dirobj`): on `/tmp`, then on a
/// myfs volume and on an overlay over it (`image_cases.dirObjects`), on
/// FAT32 (`fat_cases.dirObjects`); and
/// the directories of an overlay over an EROFS volume, whose handles
/// last, walked from by the object (`image_cases.overlayHeld`).
/// `/proc` has no process that has ended and is not to be waited for, or
/// was, though its record is kept a while by whoever holds it.
fn endedProcessNotShown() TestError!void {
    try check(helpers.endedProcessNotShown());
}

fn directoryObjects() TestError!void {
    const code = helpers.runProgram("/test/dirobj") orelse return error.Failed;
    if (code != 0) report("/test/dirobj failed check", code);
    try check(code == 0);
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("directories as objects on myfs and an overlay", myfs_cases.onThread(image_cases.dirObjects));
    try expectChecks("directories as objects on FAT32", myfs_cases.onThread(fat_cases.dirObjects));
    try expectChecks("directories held in an overlay over an EROFS volume", myfs_cases.onThread(image_cases.overlayHeld));
}

/// The last try of `openat`, with the moves of directories held off
/// (`syscall.openAtAgain`), made of a file opened and one made from the
/// working directory, every try before it turned back
/// (`syscall.force_locked_opens`): each opens or makes what it is to,
/// in the directory it is to (`/test/dirobj locked`).
fn openLockedTry() TestError!void {
    const vfs = helpers.Vfs;
    const sys = root.kernel.syscall;
    vfs.mkdir("/tmp/locked") catch return error.Failed;
    defer vfs.rmdir("/tmp/locked") catch {};
    {
        const f = vfs.create("/tmp/locked/f") catch return error.Failed;
        defer vfs.release(&f);
        _ = vfs.write(&f, 0, "data") catch return error.Failed;
    }
    defer vfs.unlink("/tmp/locked/f") catch {};
    defer vfs.unlink("/tmp/locked/g") catch {};
    const before = sys.locked_opens.load(.monotonic);
    sys.force_locked_opens.store(2, .monotonic);
    defer sys.force_locked_opens.store(0, .monotonic);
    const code = helpers.runProgramArgs("/test/dirobj", &.{ "/test/dirobj", "locked", "/tmp/locked" }, &.{}) orelse return error.Failed;
    if (code != 0) report("/test/dirobj locked failed check", code);
    try check(code == 0);
    try check(sys.force_locked_opens.load(.monotonic) == 0);
    try check(sys.locked_opens.load(.monotonic) - before == 2);
    try check(vfs.kindOf("/tmp/locked/g").kind == .file);
}

/// What only an owner may do and Debian's protections, from ring 3
/// (`/test/protect`): `O_NOATIME`, hard links and links in sticky
/// directories, `/proc/<pid>`'s owners, `maps`, `environ` and links of
/// another process, interpreters refused
/// by permission; at `/tmp` and on the myfs partition at /mnt; nothing
/// left behind.
fn protections() TestError!void {
    _ = helpers.runProgram("/test/protect"); // warm up: the heap may grow
    root.kernel.fs.tmpfs.reserve(256) catch return error.Failed;
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/protect") orelse return error.Failed;
    if (code != 0) report("/test/protect failed check", code);
    try check(code == 0);
    try check(helpers.tmpBlocksUsed() == 0);
    root.kernel.fs.tmpfs.reserve(256) catch return error.Failed;
    try expectFootprint(memory);
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try check(myfs_cases.onThread(myfs_cases.mountNvme) == 0);
    const on_disk = helpers.runProgramArgs("/test/protect", &.{ "/test/protect", "/mnt" }, &.{}) orelse 255;
    try check(myfs_cases.onThread(myfs_cases.unmountMnt) == 0);
    if (on_disk != 0) report("/test/protect /mnt failed check", on_disk);
    try check(on_disk == 0);
}

/// An `open` with `O_CREAT` that finds the file made by another between
/// its look and its making (`syscall.force_lost_creates`) opens it with
/// what any open of it asks: its bits for user 1000 (`EACCES`), and
/// `O_NOATIME` only for its owner (`EPERM`) (`/test/protect race`).
fn lostCreateChecked() TestError!void {
    const vfs = helpers.Vfs;
    const sys = root.kernel.syscall;
    vfs.mkdir("/tmp/race") catch return error.Failed;
    defer vfs.rmdir("/tmp/race") catch {};
    vfs.setMode("/tmp/race", 0o777) catch return error.Failed;
    for ([_]struct { []const u8, u16 }{ .{ "/tmp/race/readable", 0o644 }, .{ "/tmp/race/everyones", 0o666 } }) |made| {
        const f = vfs.create(made[0]) catch return error.Failed;
        vfs.release(&f);
        vfs.setMode(made[0], made[1]) catch return error.Failed;
    }
    defer vfs.unlink("/tmp/race/readable") catch {};
    defer vfs.unlink("/tmp/race/everyones") catch {};
    sys.force_lost_creates.store(3, .monotonic);
    defer sys.force_lost_creates.store(0, .monotonic);
    const code = helpers.runProgramArgs("/test/protect", &.{ "/test/protect", "race", "/tmp/race" }, &.{}) orelse return error.Failed;
    if (code != 0) report("/test/protect race failed check", code);
    try check(code == 0);
    try check(sys.force_lost_creates.load(.monotonic) == 0);
    // Still user 0's, as made.
    const owner = vfs.ownerOf("/tmp/race/everyones") orelse return error.Failed;
    try check(owner[0] == 0);
}

/// The mount table filled beside the boot's mounts, walked and emptied
/// again (`walk_cases.fullTable`); the kernel's memory is as it was.
fn mountTableFull() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    // Once first: the heap's caches grow to what the walks take.
    try expectChecks("the mount table full", myfs_cases.onThread(walk_cases.fullTable));
    const memory = helpers.footprint();
    try expectChecks("the mount table full, again", myfs_cases.onThread(walk_cases.fullTable));
    try expectFootprint(memory);
}

/// Readers and changes of one volume at once, on several CPUs
/// (`myfs_cases.readersAndChanges`).
fn myfsReadersAndChanges() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("myfs readers and changes", myfs_cases.onThread(myfs_cases.readersAndChanges));
}

/// A file made is in the cache of names at once (`myfs_cases.madeKept`).
fn myfsMadeKept() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("myfs file made kept", myfs_cases.onThread(myfs_cases.madeKept));
}

/// A file in pieces on the disk is read ahead by its extents, or by its
/// chain on FAT32 (`myfs_cases.readAheadByFile`, `readAheadByFileFat`).
fn myfsReadAhead() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("myfs read-ahead by file", myfs_cases.onThread(myfs_cases.readAheadByFile));
    try expectChecks("FAT32 read-ahead by file", myfs_cases.onThread(myfs_cases.readAheadByFileFat));
    try marksIntact();
}

/// The test disk's myfs partition through NVMe; the GPT's marks stay.
fn myfsNvme() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("myfs on NVMe", myfs_cases.onThread(myfs_cases.nvme));
    try marksIntact();
}

/// `/test/flock` on the myfs partition mounted at /mnt, where every open
/// of a file has a node of its own: two opens of one file, by one name
/// and from inside a chroot, are still one file to `flock` and to
/// record locks; none left behind.
fn myfsLockProgram() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try check(myfs_cases.onThread(myfs_cases.mountNvme) == 0);
    const code = helpers.runProgramArgs("/test/flock", &.{ "/test/flock", "/mnt" }, &.{}) orelse 255;
    try check(myfs_cases.onThread(myfs_cases.unmountMnt) == 0);
    if (code != 0) report("/test/flock /mnt failed check", code);
    try check(code == 0);
    try check(root.kernel.flock.count() == 0);
    try check(root.kernel.reclock.count() == 0);
}

/// `/test/flock` in a directory of an overlay whose top is a directory
/// of a myfs volume, as a userland tree laid over the root is
/// (`image_cases.overlayLocks`): two opens of one file through the
/// overlay, and one from inside a chroot to its directory, are one file
/// to `flock` and to record locks; none left behind.
fn overlayLockProgram() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("flock and record locks through the overlay", myfs_cases.onThread(image_cases.overlayLocks));
    try check(root.kernel.flock.count() == 0);
    try check(root.kernel.reclock.count() == 0);
}

/// `/test/tmp`, the body every writable filesystem runs, on the myfs
/// partition mounted at /mnt: what `/tmp` does, a myfs volume does the
/// same; the kernel's memory as it was after.
fn myfsTmpProgram() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try check(myfs_cases.onThread(myfs_cases.mountNvme) == 0);
    _ = helpers.runProgramArgs("/test/tmp", &.{ "/test/tmp", "/mnt" }, &.{}); // warmed up
    try check(myfs_cases.onThread(myfs_cases.unmountMnt) == 0);
    _ = helpers.page_cache.dropAll();
    const memory = helpers.footprint();
    try check(myfs_cases.onThread(myfs_cases.mountNvme) == 0);
    const code = helpers.runProgramArgs("/test/tmp", &.{ "/test/tmp", "/mnt" }, &.{}) orelse 255;
    try check(myfs_cases.onThread(myfs_cases.unmountMnt) == 0);
    if (code != 0) report("/test/tmp /mnt failed check", code);
    try check(code == 0);
    try check(helpers.page_cache.dropAll() == 0);
    try expectFootprint(memory);
}

/// `/test/mapreclaim`: a file of 160 pages mapped shared, read and written
/// through the mapping with the page cache bounded to 48 pages: the cache
/// takes pages back out of the mapping to make room, and nothing written
/// is lost.
fn mappedReclaim() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try check(myfs_cases.onThread(myfs_cases.mountNvme) == 0);
    const saved = helpers.page_cache.limits();
    var bounded = saved;
    bounded.max_pages = 48;
    helpers.page_cache.setLimits(bounded);
    const before = helpers.page_cache.stats();
    const code = helpers.runProgram("/test/mapreclaim") orelse 255;
    const after = helpers.page_cache.stats();
    helpers.page_cache.setLimits(saved);
    try check(myfs_cases.onThread(myfs_cases.unmountMnt) == 0);
    if (code != 0) report("/test/mapreclaim failed check", code);
    try check(code == 0);
    // Taken out of the mapping, not only dropped once it was unmapped.
    if (after.unmapped < before.unmapped + 100) report("mapped pages taken back", after.unmapped - before.unmapped);
    try check(after.unmapped >= before.unmapped + 100);
    try check(helpers.page_cache.dropAll() == 0);
}

/// `/test/mapreclaim private`: the same file mapped private, read twice
/// and every eighth page written, with the cache bounded to 48 pages: the
/// cache's pages are taken back out of the mapping (they are its until
/// written: `filemap.zig`, "Private mappings"), the copies stay the
/// program's. Before, every page touched was a copy, and nothing was
/// taken back.
fn mappedReclaimPrivate() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try check(myfs_cases.onThread(myfs_cases.mountNvme) == 0);
    const saved = helpers.page_cache.limits();
    var bounded = saved;
    bounded.max_pages = 48;
    helpers.page_cache.setLimits(bounded);
    const before = helpers.page_cache.stats();
    const code = helpers.runProgramArgs("/test/mapreclaim", &.{ "/test/mapreclaim", "private" }, &.{}) orelse 255;
    const after = helpers.page_cache.stats();
    helpers.page_cache.setLimits(saved);
    try check(myfs_cases.onThread(myfs_cases.unmountMnt) == 0);
    if (code != 0) report("/test/mapreclaim private failed check", code);
    try check(code == 0);
    if (after.unmapped < before.unmapped + 100) report("mapped pages taken back", after.unmapped - before.unmapped);
    try check(after.unmapped >= before.unmapped + 100);
    try check(helpers.page_cache.dropAll() == 0);
}

/// `/test/iostress` on the filesystem at `dir`: 0, or its failing check.
fn ioStressAt(comptime dir: []const u8) u64 {
    return helpers.runProgramArgs("/test/iostress", &.{ "/test/iostress", dir }, &.{}) orelse 255;
}

/// File I/O from every CPU at once (`tests/user/iostress.zig`): eight
/// processes writing, reading back, renaming, mapping, cutting short and
/// removing files, in directories of their own and in one they share, on
/// `/tmp`, on the myfs volume and on the FAT32 volume; each filesystem
/// whole after (the volumes unmount, nothing of the cache is left, the
/// kernel's memory as it was after a first pass).
fn ioStress() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    var memory: helpers.Footprint = undefined;
    for (0..2) |pass| {
        const tmp = ioStressAt("/tmp");
        if (tmp != 0) report("/test/iostress /tmp failed check", tmp);
        try check(tmp == 0);
        try check(myfs_cases.onThread(myfs_cases.mountNvme) == 0);
        const myfs = ioStressAt("/mnt");
        try check(myfs_cases.onThread(myfs_cases.unmountMnt) == 0);
        if (myfs != 0) report("/test/iostress on myfs failed check", myfs);
        try check(myfs == 0);
        try check(myfs_cases.onThread(fat_cases.mountMnt) == 0);
        const fat = ioStressAt("/mnt");
        try check(myfs_cases.onThread(fat_cases.unmountMnt) == 0);
        if (fat != 0) report("/test/iostress on FAT32 failed check", fat);
        try check(fat == 0);
        try check(helpers.page_cache.dropAll() == 0);
        if (pass == 0) memory = helpers.footprint() else try expectFootprint(memory);
    }
    // And with TCP connections over the loopback between the processes.
    // (TIME-WAIT is a minute: a moment here, as for `/test/sockets`.)
    root.kernel.net.stack.tcp_config.time_wait = 200;
    root.kernel.net.stack.tcp_config.fin_timeout = 2000; // (and a peer that never ends its side)
    defer root.kernel.net.stack.tcp_config = .{};
    const tcp = helpers.runProgramArgs("/test/iostress", &.{ "/test/iostress", "/tmp", "tcp" }, &.{}) orelse 255;
    if (tcp != 0) report("/test/iostress /tmp tcp failed check", tcp);
    try check(tcp == 0);
    try check(helpers.networkTcpSettled());
    try marksIntact();
}

/// `/test/myfs`: what only a disk has, through `mount(2)` and the
/// ordinary calls (ring 3).
fn myfsProgram() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    const warm = helpers.runProgram("/test/myfs") orelse return error.Failed; // warmed up
    if (warm != 0) {
        report("/test/myfs (the first run) failed check", warm);
        _ = myfs_cases.onThread(myfs_cases.unmountMnt); // what it may have left
    }
    _ = helpers.page_cache.dropAll();
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/myfs") orelse return error.Failed;
    if (code != 0) report("/test/myfs failed check", code);
    try check(code == 0);
    try check(helpers.page_cache.dropAll() == 0);
    try expectFootprint(memory);
}

/// `/test/filemap`: mappings of files on the myfs volume, private ones
/// filled as touched and shared ones through the page cache, from ring 3;
/// the kernel's memory as it was after (the page cache dropped).
fn filemapProgram() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    const warm = helpers.runProgram("/test/filemap") orelse return error.Failed; // warmed up
    if (warm != 0) {
        report("/test/filemap (the first run) failed check", warm);
        _ = myfs_cases.onThread(myfs_cases.unmountMnt); // what it may have left
    }
    _ = helpers.page_cache.dropAll();
    const memory = helpers.footprint();
    const code = helpers.runProgram("/test/filemap") orelse return error.Failed;
    if (code != 0) report("/test/filemap failed check", code);
    try check(code == 0);
    try check(helpers.page_cache.dropAll() == 0);
    try expectFootprint(memory);
}

fn blockDeviceMemory() TestError!void {
    // The disk is made (and its table read) before the footprint is
    // taken: a device stays registered for good (the registry never
    // removes one), and with it its node and its partitions' in `/dev`,
    // as Linux's devtmpfs keeps one while its device is there; their
    // names are on the heap. What is done with the disk after holds
    // nothing more.
    const disk = helpers.memoryDisk() orelse return error.Failed;
    const memory = helpers.footprint();
    {
        const a = helpers.blockDevice("ram0p1") orelse return error.Failed;
        const b = helpers.blockDevice("ram0p2") orelse return error.Failed;
        try check(helpers.blockDevice("ram0p3") == null);
        try check(disk.blocks == 256 and a.blocks == 60 and b.blocks == 123);
        var names: [256]u8 = undefined;
        try check(std.mem.indexOf(u8, helpers.blockDeviceNames(&names), "ram0 ram0p1 ram0p2") != null);
        // Each has its node, of its own number.
        try check(helpers.isNodeOf("/dev/ram0", disk) and helpers.isNodeOf("/dev/ram0p1", a) and helpers.isNodeOf("/dev/ram0p2", b));
        try check(!helpers.isNodeOf("/dev/ram0p1", b) and !helpers.hasFile("/dev/ram0p3"));

        // A write to the last block of "a" lands in disk block 99; one
        // across its end is refused and changes nothing.
        const bytes = helpers.memoryDiskBytes();
        const before100 = bytes[100 * 512];
        const data = block_buf[0..1024];
        @memset(data, 0x5A);
        a.write(a.blocks - 1, 1, data[0..512]) catch return error.Failed;
        try check(std.mem.allEqual(u8, bytes[99 * 512 ..][0..512], 0x5A));
        try check(a.write(a.blocks - 1, 2, data) == error.OutOfRange);
        try check(bytes[100 * 512] == before100);
        // Through "b" and back through the disk.
        @memset(data[0..512], 0xC3);
        b.write(0, 1, data[0..512]) catch return error.Failed;
        disk.read(100, 1, page_buf[0..512]) catch return error.Failed;
        try check(std.mem.allEqual(u8, page_buf[0..512], 0xC3));
        b.flush() catch return error.Failed;
        try check(b.read(b.blocks, 1, page_buf[0..512]) == error.OutOfRange);
        try check(b.read(0, 1, page_buf[0..511]) == error.BadBuffer);

        // A name taken, a name that is no name, a block size the layer
        // does not take: refused, and nothing registered.
        var dup = disk.*;
        try check(helpers.registerBlockDevice(dup) == error.Exists);
        dup.name = "ram/1";
        try check(helpers.registerBlockDevice(dup) == error.BadName);
        dup.name = "ram9";
        dup.block_size = 1000;
        try check(helpers.registerBlockDevice(dup) == error.BadGeometry);
        try check(helpers.blockDevice("ram9") == null);
    }
    try expectFootprint(memory);
}

/// Known initrd files are found and missing ones are not.
fn vfsLookup() TestError!void {
    try check(helpers.hasFile("/etc/motd"));
    try check(helpers.hasFile("/bin/sh"));
    try check(!helpers.hasFile("/does-not-exist"));
}

/// `/etc/motd` has the expected size and contents.
fn vfsContents() TestError!void {
    const size = helpers.fileSize("/etc/motd") orelse
        return error.Failed;

    try check(size == "Welcome to MyOS!\n".len);

    var buf: [64]u8 = undefined;
    const n = helpers.readFileAt(
        "/etc/motd",
        0,
        &buf,
    ) orelse return error.Failed;

    try check(n == size);
    try check(std.mem.eql(
        u8,
        buf[0..n],
        "Welcome to MyOS!\n",
    ));
}

/// Reads honour the offset and return 0 at or past end of file.
fn vfsOffsets() TestError!void {
    var buf: [8]u8 = undefined;

    const n = helpers.readFileAt(
        "/etc/motd",
        8,
        &buf,
    ) orelse return error.Failed;

    try check(n == 8);
    try check(std.mem.eql(
        u8,
        buf[0..n],
        "to MyOS!",
    ));

    const end = helpers.fileSize("/etc/motd") orelse
        return error.Failed;

    try check(
        (helpers.readFileAt("/etc/motd", end, &buf) orelse
            return error.Failed) == 0,
    );

    try check(
        (helpers.readFileAt("/etc/motd", end + 10, &buf) orelse
            return error.Failed) == 0,
    );
}

/// Size and read queries for a missing file return null.
fn missingFile() TestError!void {
    var buf: [32]u8 = undefined;

    try check(
        helpers.readFileAt("/missing", 0, &buf) == null,
    );
    try check(helpers.fileSize("/missing") == null);
}

/// Integration-test scenario "shell": the system as it boots for a user,
/// `init` and the shell, with every CPU taking threads; the host types a
/// session over the serial line (`scripts/test-qemu.sh`). `init` restarts
/// the shell once, then ends with the second shell's status, which ends
/// the run. (`init` is started by its own path, as the kernel starts it:
/// the "image" scenario boots with another program at `/usr/sbin/init`
/// on the state, `image_cases.zig`.) The test disk's myfs partition is
/// the state over the whole tree, as on a machine with a disk: `/etc` and
/// `/root` can be written, and the session puts variables in
/// `/etc/environment` and `/root/.profile` for the second shell to have.
fn scenarioShell() noreturn {
    shellOnTestDisk(false);
}

/// Integration-test scenario "userland_cut": "shell" on the disk the
/// "userland" scenario's first boot left, as after a removal of the
/// userland's tree that the power cut off once the tree had its other
/// name and before anything of it was deleted (`userland remove debian`,
/// `app/bin/userland.zig`): the tree renamed to `debian.removing` here,
/// before `init` starts, which has the removal finished before the
/// shell.
fn scenarioUserlandCut() noreturn {
    shellOnTestDisk(true);
}

fn shellOnTestDisk(cut_removal: bool) noreturn {
    {
        const irq = helpers.enableInterrupts();
        defer helpers.restoreInterrupts(irq);
        if (!root.kernel.fs.sysdisk.use("state=LABEL=four").state)
            panicFmt("shell scenario: the test disk's state partition cannot be laid over the root", .{});
        if (cut_removal) {
            const tree = root.kernel.fs.sysdisk.USERLANDS ++ "/debian";
            root.kernel.vfs.rename(tree, tree ++ ".removing") catch |e|
                panicFmt("userland_cut scenario: {s}: {s}", .{ tree, @errorName(e) });
            serial.puts("MYOS_USERLAND_CUT\n");
        }
    }
    _ = helpers.setOthersParked(false);
    const init = process.spawnPath(root.init_path, .{ .argv = &.{ "init", "--restarts", "1" } }) catch |e|
        panicFmt("shell scenario: cannot start {s}: {s}", .{ root.init_path, @errorName(e) });
    process.setInit(init);
    const code = process.wait(init);
    // What the session wrote is on the disk before the machine ends, as
    // after a `reboot`: the scenario's second boot finds it.
    {
        const irq = helpers.enableInterrupts();
        defer helpers.restoreInterrupts(irq);
        _ = root.kernel.vfs.syncAll();
        _ = root.kernel.pagecache.syncAll();
    }
    var line: [64]u8 = undefined;
    serial.puts(std.fmt.bufPrint(&line, "MYOS_SHELL_DONE status={d}\n", .{code}) catch unreachable);
    qemu_exit.exit(if (code == 0) 0 else 1);
}

/// Integration-test scenario "userland": "shell" with an address from
/// QEMU's DHCP server first, as a machine booted for a user has one (the
/// test kernel asks for none by itself), so the session can reach the
/// host: `userland install debian` against a copy of an archive the host
/// serves (`scripts/test-qemu.sh`).
fn scenarioUserland() noreturn {
    if (!addressFromDhcp(1, 3000))
        panicFmt("userland scenario: no address from QEMU's DHCP server", .{});
    scenarioShell();
}

/// An address asked of QEMU's DHCP server, as the kernel asks for one at
/// boot (`netConfigure` in src/main.zig; the test kernel leaves that to
/// its cases and to the scenarios that need the network): up to `tries`
/// times, each waited for `ms` milliseconds, once the card's driver,
/// a process the kernel starts as it boots, has attached it with its link
/// up. Whether one was given.
fn addressFromDhcp(tries: usize, ms: u64) bool {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    if (!root.kernel.driver_programs.waitCards(10_000)) return false;
    var tried: usize = 0;
    while (tried < tries) : (tried += 1) {
        if (root.kernel.net.stack.configure(ms)) return true;
    }
    return false;
}

/// Integration-test scenario "seed": the first boot of a machine with an
/// empty state volume and Debian's first tree beside the image (the boot
/// module `seed.tar`, `/dev/seed`; `scripts/test-qemu.sh` boots an image
/// made with one and a disk of its own). The image's own command line
/// (`scripts/build.sh`: `userland=debian -- seed`) is what is used (its
/// image partition is not on that disk, and is left out): the userland
/// tree `debian` is made on the state volume and laid over the whole
/// tree, `init` is given `seed` and unpacks the seed into it before the
/// shell (`app/bin/seed.zig`) and gives its memory back, and the host
/// types a session in Debian's shell (`dash`). The boots after it, with
/// the disk the first left, are the same image with command lines of
/// their own (`SeedBoot`): "seed_plain" without the image's words, so
/// the volume, which names no userland yet, has its root laid over the
/// image, `init` unpacks nothing, and the shell is MyOS's own, with
/// Debian's tree seen where it is on the volume; it ends by naming the
/// tree with the volume's link (`sysdisk.USERLAND_LINK`), as an install
/// does. "seed_linked" then has no `userland=` but `-- seed`: the tree
/// the link names is laid over the root, and `seed` finds it unpacked
/// and does nothing. "apt" is the first boot's command line again, on a
/// disk a first boot left (`seed` finds the tree unpacked), with the
/// network asked for an address as the kernel does at boot, for
/// Debian's `apt` to fetch with (the scenario `apt`). "userland_install"
/// and "userland_installed" are the two boots of a Debian installed from
/// the prompt (the scenarios `userland` and `debian`), on the image
/// without a seed, both with the network: the first as "seed_plain" but
/// for the link, which `userland install debian` makes itself; the
/// second with the same command line, where the link it made has the
/// tree laid over the root. "userland_install" is also the boot after
/// `userland remove debian` was asked under that Debian: the link names
/// a tree marked to be removed, which is not laid over the root (the
/// check below that no userland is), and `init` has it removed before
/// the shell. "userland_alone" is a boot of the installed Debian with
/// `userland=none` on its command line, as the installed disk's second
/// boot entry has it: the link names a tree not marked, and still none is
/// laid over the root, so the shell is MyOS's own, from where the tree
/// can be removed. "modetest" is "apt" with the test kernel's call about
/// the screen answered (`drm_cases`), by which the session there has a
/// panic forced while Debian's `modetest` shows its pattern (the
/// scenario `modetest`). "desktop" is "apt" for the scenario `desktop`:
/// sway and foot on the display, with the network for `apt`. `init`
/// starts the shell once, and its status ends the run.
const SeedBoot = enum { first, plain, linked, apt, install, installed, alone, modetest, desktop };

/// For `scenarioSeed`: init started with its arguments as the kernel gives
/// them (`initArgs`), with `--restarts 0` after its name.
noinline fn seedInit(cmdline: []const u8) *process.Process {
    var words: [root.INIT_ARGS_MAX][]const u8 = undefined;
    const given = root.initArgs(cmdline, &words);
    var argv: [root.INIT_ARGS_MAX + 2][]const u8 = undefined;
    argv[0] = "init";
    argv[1] = "--restarts";
    argv[2] = "0";
    for (given[1..], 3..) |w, i| argv[i] = w;
    return process.spawnPath(root.init_path, .{ .argv = argv[0 .. given.len + 2] }) catch |e|
        panicFmt("seed scenario: cannot start {s}: {s}", .{ root.init_path, @errorName(e) });
}

fn scenarioSeed(boot: SeedBoot) noreturn {
    const seed = root.kernel.block.seed;
    const sysdisk = root.kernel.fs.sysdisk;
    const cmdline = switch (boot) {
        .first, .apt, .modetest, .desktop => root.commandLine(),
        .plain, .install, .installed => "state=LABEL=state",
        .linked => "state=LABEL=state -- seed",
        .alone => "state=LABEL=state userland=none",
    };
    {
        const irq = helpers.enableInterrupts();
        defer helpers.restoreInterrupts(irq);
        // As the kernel's own boot does: the input drivers' devices
        // attached first, and their lines written before the ones the
        // host looks for here.
        if (!root.kernel.driver_programs.waitInputs(3000)) log.warn("an input device's driver did not attach in 3 s", .{});
        if (!root.kernel.driver_programs.waitDisplay(3000)) log.warn("the display's driver did not attach in 3 s", .{});
        const used = sysdisk.use(cmdline);
        if (!used.state)
            panicFmt("seed scenario: the disk's state partition cannot be laid over the root ({s})", .{cmdline});
        const none = boot == .plain or boot == .install or boot == .alone;
        if (used.userland == none)
            panicFmt("seed scenario: a userland {s} laid over the root ({s})", .{ if (none) "was" else "was not", cmdline });
    }
    var line: [96]u8 = undefined;
    serial.puts(std.fmt.bufPrint(&line, "MYOS_SEED_HELD before={d}\n", .{@intFromBool(seed.held())}) catch unreachable);
    root.kernel.stack_probe.arm(); // `-Dstack-probe` only
    _ = helpers.setOthersParked(false);
    if (boot == .modetest) drm_cases.setScreenCall(true);
    if (boot == .apt or boot == .install or boot == .installed or boot == .modetest or boot == .desktop) {
        // The network: apt fetches from the archive. What it came to is
        // said, and the host's checks say what is wrong without one.
        _ = addressFromDhcp(5, 4000);
        var text: [112]u8 = undefined;
        serial.puts("MYOS_APT_NET ");
        serial.puts(root.kernel.net.stack.describe(&text));
        serial.puts("\n");
        // What a program asked for and did not get, when the host asks
        // for it (`opt/myos/trace`: "unknown", "errors"): how to find
        // what a new program still needs.
        var trace_buf: [32]u8 = undefined;
        if (fw_cfg.readFile("opt/myos/trace", &trace_buf)) |what| {
            if (std.mem.indexOf(u8, what, "unknown") != null) helpers.traceUnknownSyscalls(true);
            if (std.mem.indexOf(u8, what, "errors") != null) helpers.traceFailingSyscalls(true);
        }
    }
    // The virtual radio pair when the host asks for it (`opt/myos/wifi`),
    // as Linux's `modprobe mac80211_hwsim` gives it: `wlan0` for Debian's
    // wpa_supplicant, and `hwsim0` for the test's access point
    // (`/test/wifi_ap`) on the other radio.
    var wifi_buf: [8]u8 = undefined;
    if (fw_cfg.readFile("opt/myos/wifi", &wifi_buf) != null) plugRadioPair();
    // (Started from a function of its own: this frame, with all the
    // scenario keeps, is not under the lookup of init's program, which
    // is read cold through the overlay.)
    const init = seedInit(cmdline);
    process.setInit(init);
    const code = process.wait(init);
    {
        const irq = helpers.enableInterrupts();
        defer helpers.restoreInterrupts(irq);
        if (boot == .plain) {
            // The volume's root is the top layer now: the link is made on it.
            if (root.kernel.vfs.symlink(sysdisk.USERLAND_LINK, "userlands/debian")) |_| {
                serial.puts("MYOS_SEED_LINKED\n");
            } else |e| panicFmt("seed scenario: {s}: {s}", .{ sysdisk.USERLAND_LINK, @errorName(e) });
        }
        _ = root.kernel.vfs.syncAll();
        _ = root.kernel.pagecache.syncAll();
    }
    serial.puts(std.fmt.bufPrint(&line, "MYOS_SEED_DONE status={d} held={d}\n", .{ code, @intFromBool(seed.held()) }) catch unreachable);
    // The deepest any kernel stack got, held to the suites' limit.
    const too_deep = reportStackPeaks();
    qemu_exit.exit(if (code == 0 and too_deep == 0) 0 else 1);
}

/// The station on the virtual pair's first radio (`wlan0`) and the second
/// radio as `hwsim0`, with the address and channel of the test's access
/// point; said on the serial line. wlan0 gets its address from the
/// kernel once a supplicant has joined, as on a machine booted for real
/// (`stack.dhcp_on_links`).
noinline fn plugRadioPair() void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    root.kernel.net.stack.dhcp_on_links = true;
    const wiphy = root.kernel.wlan.plugVirtual();
    const monitor = wiphy != null and root.kernel.hwsim.plugMonitor(.{ 0x02, 0x00, 0x00, 0x00, 0x01, 0x00 }, 2412);
    serial.puts(if (monitor) "MYOS_WIFI_RADIOS wlan0 hwsim0\n" else "MYOS_WIFI_RADIOS none\n");
}

/// Integration-test scenario "system": the system as a kernel that is not
/// the test kernel starts it: the root and the state its command line
/// names (`fs/sysdisk.zig`), then `init`, which starts the shell once; the
/// host types a session. What `scripts/test-qemu.sh`'s "install"
/// scenario boots: the ISO MyOS is installed from (its root the image in
/// memory, `root=boot-image`), then the disk it was installed onto
/// (`root=LABEL=root-a state=LABEL=state`, from the disk's own
/// `limine.conf`).
fn scenarioSystem() noreturn {
    const line = root.commandLine();
    var text: [160]u8 = undefined;
    serial.puts(std.fmt.bufPrint(&text, "MYOS_SYSTEM_CMDLINE {s}\n", .{line[0..@min(line.len, 120)]}) catch unreachable);
    {
        const irq = helpers.enableInterrupts();
        defer helpers.restoreInterrupts(irq);
        const used = root.kernel.fs.sysdisk.use(line);
        serial.puts(std.fmt.bufPrint(&text, "MYOS_SYSTEM_USED root={d} state={d}\n", .{ @intFromBool(used.root), @intFromBool(used.state) }) catch unreachable);
    }
    _ = helpers.setOthersParked(false);
    const init = process.spawnPath(root.init_path, .{ .argv = &.{ "init", "--restarts", "0" } }) catch |e|
        panicFmt("system scenario: cannot start {s}: {s}", .{ root.init_path, @errorName(e) });
    process.setInit(init);
    const code = process.wait(init);
    {
        const irq = helpers.enableInterrupts();
        defer helpers.restoreInterrupts(irq);
        _ = root.kernel.vfs.syncAll();
        _ = root.kernel.pagecache.syncAll();
    }
    serial.puts(std.fmt.bufPrint(&text, "MYOS_SYSTEM_DONE status={d}\n", .{code}) catch unreachable);
    qemu_exit.exit(if (code == 0) 0 else 1);
}

/// The scenarios that end the machine with a command: the command asks
/// the kernel to end it, and the machine ends at the syscall -- QEMU ends
/// it too (with -no-reboot a reset request ends the machine instead of
/// restarting it). Being back here means it did not: the scenario says
/// so, and the run fails as a panic.
fn machineEndScenario(path: []const u8, arg0: []const u8, what: []const u8) noreturn {
    _ = helpers.setOthersParked(false);
    const cmd = process.spawnPath(path, .{ .argv = &.{arg0} }) catch |e|
        panicFmt("{s} scenario: cannot start {s}: {s}", .{ what, path, @errorName(e) });
    // The command asks the kernel to end the machine, and the machine
    // ends at the syscall: being back here means it did not.
    const code = process.wait(cmd);
    panicFmt("{s} scenario: the command ended with {d} instead of ending the machine", .{ what, code });
}

/// Integration-test scenario "reboot": the reboot command ends the
/// machine (and the filesystems are synced and unmounted before it).
fn scenarioReboot() noreturn {
    machineEndScenario("/usr/bin/reboot", "reboot", "reboot");
}

/// Integration-test scenario "poweroff": the poweroff command ends the
/// machine through ACPI's S5.
fn scenarioPowerOff() noreturn {
    machineEndScenario("/usr/bin/poweroff", "poweroff", "poweroff");
}

/// Integration-test scenario "halt": HALT has no command of its own, so
/// the scenario reaches the path the reboot command's syscall takes.
fn scenarioHalt() noreturn {
    root.kernel.syscall.rebootCommand(root.abi.REBOOT.CMD_HALT);
}

/// Scenario "bench" (`tools/bench/run.sh`): run `/usr/bin/bench` with every
/// CPU taking threads, as a program a user starts, and end the run. Not a
/// test: the numbers are for the host to compare with Linux's. `only`
/// limits it to the benchmarks whose name has it in.
fn scenarioBench(only: []const u8) noreturn {
    _ = helpers.setOthersParked(false);
    // A card whose driver is a process: attached, its link up.
    if (!root.kernel.driver_programs.waitCards(10_000)) serial.puts("bench,error,a card's driver did not attach in 10 s\n");
    // With a card and a peer on the host (`run.sh` starts one), the
    // address QEMU's network has for us, and the peer's port for the
    // benchmark of receiving.
    var port_buf: [16]u8 = undefined;
    const port: [:0]const u8 = if (root.kernel.net.netdev.first() != null) helpers.tcpEchoPort(&port_buf) orelse "" else "";
    if (port.len != 0) helpers.useQemuAddress();
    const p = process.spawnPath("/usr/bin/bench", .{ .argv = &.{ "bench", only, port } }) catch |e|
        panicFmt("bench scenario: cannot start /usr/bin/bench: {s}", .{@errorName(e)});
    var code = process.wait(p);
    // The overlay's benchmarks (`overlay_*`): the disk's volumes are free
    // again, and `mount` makes no overlay, so it is laid here and the
    // program run once more for them alone.
    if (code == 0 and image_cases.benchOverlay()) {
        const again = process.spawnPath("/usr/bin/bench", .{ .argv = &.{ "bench", only, "", "overlay" } }) catch |e|
            panicFmt("bench scenario: cannot start /usr/bin/bench again: {s}", .{@errorName(e)});
        code = process.wait(again);
        // The listings from the disk through it: the program makes one
        // run and asks, with its status 3, to be started again over an
        // overlay laid afresh (a bound on the rounds, whatever it says).
        var rounds: usize = 0;
        while (code == 0 or code == 3) : (rounds += 1) {
            if (rounds == 64 or !image_cases.benchRelay()) {
                serial.puts("bench,error,the overlay was not laid again for its runs from the disk\n");
                code = 1;
                break;
            }
            const cold = process.spawnPath("/usr/bin/bench", .{ .argv = &.{ "bench", only, "", "overlay-cold" } }) catch |e|
                panicFmt("bench scenario: cannot start /usr/bin/bench for the cold runs: {s}", .{@errorName(e)});
            code = process.wait(cold);
            if (code == 0) break;
        }
    }
    var line: [256]u8 = undefined;
    for (root.kernel.pcinet.all()) |*c| {
        const s = c.stats;
        serial.puts(std.fmt.bufPrint(&line, "bench,note,{s}: {d} frames sent through its driver process, told {d} times; {d} received in {d} kicks; ring full {d}\n", .{ c.name[0..c.name_len], s.sent, s.tx_told, s.received, s.kicks, s.send_full }) catch unreachable);
        // What the driver says it did (since its last start).
        if (root.kernel.pcinet.counters(c)) |k| serial.puts(std.fmt.bufPrint(&line, "bench,note,{s}'s driver: {d} frames received, {d} interrupts, {d} rounds, {d} with the budget used, interrupt off {d} times\n", .{ c.name[0..c.name_len], k.frames, k.interrupts, k.rounds, k.budget_spent, k.irq_off }) catch unreachable);
    }
    blockNotes(&line);
    const loop = root.kernel.net.stack.loop_stats;
    serial.puts(std.fmt.bufPrint(&line, "bench,note,loopback: {d} system calls waited for another CPU's taking-in, {d} us in all, the longest {d} us; {d} datagrams taken in\n", .{ loop.settled, loop.settle_ns / 1000, loop.settle_longest_ns / 1000, root.kernel.net.stack.stats.received }) catch unreachable);
    serial.puts(std.fmt.bufPrint(&line, "MYOS_BENCH_DONE status={d}\n", .{code}) catch unreachable);
    qemu_exit.exit(if (code == 0) 0 else 1);
}

/// The bench notes of each disk whose driver is a process: where its
/// requests' time went (a function of its own, for `scenarioBench`'s
/// frame).
noinline fn blockNotes(line: *[256]u8) void {
    for (root.kernel.pcblock.all()) |*d| {
        const s = d.stats;
        const per = @max(s.timed, 1);
        serial.puts(std.fmt.bufPrint(line, "bench,note,{s}: {d} requests through its driver process, {d} ns to the ring, {d} ns there to the kick, {d} kicks, told {d} times; {d} unmappings, {d} ns each\n", .{ d.nameOf(), s.timed, s.queue_ns / per, s.driver_ns / per, s.kicks, s.told, s.unmaps, s.unmap_ns / @max(s.unmaps, 1) }) catch unreachable);
        serial.puts(std.fmt.bufPrint(line, "bench,note,{s}: {d} requests copied through the pool (up to {d} pages), {d} us copying out; {d} batches told to the IOMMU, {d} ns each; {d} kicks ended by the kernel's thread\n", .{ d.nameOf(), s.pooled, d.pool_max, s.copy_ns / 1000, s.tells, s.tell_ns / @max(s.tells, 1), s.deferred }) catch unreachable);
        if (root.kernel.pcblock.driverCounters(d)) |k| {
            serial.puts(std.fmt.bufPrint(line, "bench,note,{s}'s driver: {d} commands, {d} doorbells, {d} completions by interrupt, {d} by a look, {d} at once at most\n", .{ d.nameOf(), k.commands, k.doorbells, k.by_interrupt, k.by_poll, k.peak_in_flight }) catch unreachable);
            serial.puts(std.fmt.bufPrint(line, "bench,note,{s}'s driver: {d} us looking before a wait ({d} ns a request), {d} waits saved by it\n", .{ d.nameOf(), k.poll_ns / 1000, k.poll_ns / @max(k.commands, 1), k.poll_found }) catch unreachable);
        }
        // Its wake-ups: the interrupt to the driver's read of it (of
        // which ready but not running), and that read to its kick.
        if (d.claim) |c| serial.puts(std.fmt.bufPrint(line, "bench,note,{s}: {d} wake-ups, {d} ns from the interrupt to the driver's read ({d} ns of it ready, not running), {d} ns from there to the kick\n", .{ d.nameOf(), c.wakes, c.wake_ns / @max(c.wakes, 1), c.ready_ns / @max(c.wakes, 1), s.read_kick_ns / @max(s.read_kicks, 1) }) catch unreachable);
    }
}

/// Integration-test scenario "panic": fail a subsystem assertion two calls
/// deep, so the panic output must contain a symbolized backtrace through
/// these functions.
noinline fn scenarioPanic() void {
    scenarioPanicInner(true);
}

/// Inner frame of `scenarioPanic`.
noinline fn scenarioPanicInner(fail: bool) void {
    assert.check(.scenario, !fail, "deliberate test panic", .{});
}

/// Integration-test scenario "fault": write to an unmapped kernel address, so
/// the page-fault report must show CR2 and a symbolized backtrace.
noinline fn scenarioFault() void {
    const p: *volatile u64 = @ptrFromInt(0xFFFF_B000_0000_0000);
    p.* = 0xDEAD;
}

/// Integration-test scenario "smap": read a user page from kernel code
/// outside a user copy. With SMAP on this must page-fault; if the read goes
/// through, the panic makes the scenario fail.
noinline fn scenarioSmap() void {
    if (!helpers.enterUserPageSpace()) @panic("smap scenario: out of memory");
    const p: *const volatile u8 = @ptrFromInt(helpers.USER_PAGE);
    const byte = p.*;
    panicFmt("SMAP not enforced: the kernel read 0x{x} from user memory", .{byte});
}

/// Integration-test scenario "smep": call code in a user page from ring 0.
/// With SMEP on the instruction fetch must page-fault; if the `ret` there
/// runs, the panic makes the scenario fail.
noinline fn scenarioSmep() void {
    if (!helpers.enterUserPageSpace()) @panic("smep scenario: out of memory");
    const user_code: *const fn () callconv(.c) void = @ptrFromInt(helpers.USER_PAGE);
    user_code();
    @panic("SMEP not enforced: the kernel executed user memory");
}

/// Integration-test scenario "double_fault": a kernel thread loses its stack
/// (RSP points at unmapped memory) and then faults. Without the emergency
/// stack this is a triple fault, i.e. a silent reset; with it, the kernel
/// must print a double-fault report.
noinline fn scenarioDoubleFault() void {
    helpers.doubleFaultInThread();
    @panic("double_fault scenario: no double fault was raised");
}

/// Integration-test scenario "stack_overflow": a kernel thread recurses until
/// its stack is used up. It must hit the guard page and be reported as a
/// kernel stack overflow, instead of overwriting other memory.
noinline fn scenarioStackOverflow() void {
    helpers.overflowStackInThread();
    @panic("stack_overflow scenario: the overflow was not caught");
}

/// Integration-test scenario "panic_smp": panic while every CPU is busy
/// printing. The CPU that panics must halt the others first, so its report
/// comes out whole and nothing is printed after it.
noinline fn scenarioPanicSmp() void {
    const irq = helpers.enableInterrupts();
    _ = helpers.startChatter() orelse @panic("panic_smp scenario: out of memory");
    helpers.restoreInterrupts(irq);
    scenarioPanicInner(true);
}

/// Integration-test scenario "lock_order": take two spinlocks in the wrong
/// order. The kernel must panic on the spot, naming both, on one CPU as on
/// several: a wrong order that is only noticed when it deadlocks is noticed
/// too late.
noinline fn scenarioLockOrder() void {
    helpers.takeLocksOutOfOrder();
    @panic("lock_order scenario: the wrong order was not caught");
}

/// Integration-test scenario "sleep_with_lock": sleep while holding a
/// spinlock. Interrupts are off and no other CPU could take the lock for as
/// long as the thread sleeps, so the kernel must refuse.
noinline fn scenarioSleepWithLock() void {
    helpers.sleepHoldingSpinlock();
    @panic("sleep_with_lock scenario: the sleep was not caught");
}

/// Where the persistence scenarios keep their blocks: between the GPT's
/// entries (blocks 2 to 33) and the first partition (2048). 24 of them:
/// more than two pages, so the write goes through a PRP list.
const persist_lba = 100;
const persist_blocks = 24;

/// Integration-test scenario "persist", first boot ("persist_write"):
/// write a pattern made from a random token to the NVMe disk, flush, say
/// the token and end. The host boots "persist_read" on the same disk.
fn scenarioPersistWrite() noreturn {
    const d = helpers.blockDevice("nvme0n1") orelse panicFmt("persist: no NVMe disk", .{});
    const token = root.kernel.random.int(u64) | 1;
    const data = helpers.allocBytes(persist_blocks * 512) orelse panicFmt("persist: no memory", .{});
    helpers.diskPattern(data, persist_lba, token);
    d.write(persist_lba, persist_blocks, data) catch |e| panicFmt("persist: write failed: {s}", .{@errorName(e)});
    d.flush() catch |e| panicFmt("persist: flush failed: {s}", .{@errorName(e)});
    var line: [64]u8 = undefined;
    serial.puts(std.fmt.bufPrint(&line, "MYOS_PERSIST_WROTE {x:0>16}\n", .{token}) catch unreachable);
    persistThroughCache(d, token);
    {
        const irq = helpers.enableInterrupts();
        defer helpers.restoreInterrupts(irq);
        myfs_cases.persistWrite();
    }
    qemu_exit.exit(0);
}

/// The blocks the cache part of the "persist" scenario writes: a pattern
/// synced, and one page after it written without a sync.
const cached_lba = 256;
const cached_blocks = 32;
const unsynced_lba = cached_lba + cached_blocks;
/// The records' generations: the last one synced, and one more not.
const record_synced = 6;

/// Print each block written and each flush, for `tools/crash-replay`: a
/// write as `R <blocks>` and then its blocks, a request's lines together
/// (the page cache's I/O threads record at once).
fn recordEvent(_: *anyopaque, event: root.kernel.block.recorder.Event) void {
    helpers.printRecord("MYOS_REC", event);
}

var persist_recorder: root.kernel.block.recorder.Recorder = undefined;
var persist_recorded: helpers.BlockDevice = undefined;

/// The first boot, through the page cache, on a recording of the disk:
/// a record in two slots taking turns, each generation synced
/// (`crash_record.zig`), and a pattern synced; then a seventh generation
/// and a page of another pattern written without a sync, and the boot
/// ends at once: they may be lost, but must not damage what was synced.
/// The host replays the record at every crash point (`tools/crash-replay`).
fn persistThroughCache(disk: *const helpers.BlockDevice, token: u64) void {
    const pc = helpers.page_cache;
    var dummy: u8 = 0;
    persist_recorder = .{ .inner = disk, .sink = recordEvent, .sink_ctx = &dummy };
    persist_recorded = persist_recorder.device("nvme0n1rec");
    const o = pc.openDevice(&persist_recorded) orelse panicFmt("persist: no cache object", .{});
    // Nothing written back behind the test's back: only by `sync`.
    var l = pc.limits();
    l.expire_ticks = 1 << 40;
    l.period_ticks = 1 << 30;
    l.background_pages = 1 << 20;
    l.hard_pages = 1 << 20;
    pc.setLimits(l);
    serial.puts("MYOS_REC BEGIN\n");
    var rec: [crash_record.RECORD]u8 = undefined;
    for (1..record_synced + 1) |gen| {
        crash_record.encode(gen, &rec);
        _ = pc.write(o, crash_record.SLOT_LBA[crash_record.slotOf(gen)] * 512, &rec) catch |e| panicFmt("persist: cached write failed: {s}", .{@errorName(e)});
        pc.sync(o) catch |e| panicFmt("persist: sync failed: {s}", .{@errorName(e)});
    }
    const data = helpers.allocBytes(cached_blocks * 512) orelse panicFmt("persist: no memory", .{});
    helpers.diskPattern(data, cached_lba, token);
    _ = pc.write(o, cached_lba * 512, data) catch |e| panicFmt("persist: cached write failed: {s}", .{@errorName(e)});
    pc.sync(o) catch |e| panicFmt("persist: sync failed: {s}", .{@errorName(e)});
    // Not synced.
    crash_record.encode(record_synced + 1, &rec);
    _ = pc.write(o, crash_record.SLOT_LBA[crash_record.slotOf(record_synced + 1)] * 512, &rec) catch |e| panicFmt("persist: cached write failed: {s}", .{@errorName(e)});
    helpers.diskPattern(data[0 .. 8 * 512], unsynced_lba, token +% 1);
    _ = pc.write(o, unsynced_lba * 512, data[0 .. 8 * 512]) catch |e| panicFmt("persist: cached write failed: {s}", .{@errorName(e)});
    serial.puts("MYOS_REC END\n");
    var line: [64]u8 = undefined;
    serial.puts(std.fmt.bufPrint(&line, "MYOS_PERSIST_CACHE_WROTE {d}\n", .{record_synced}) catch unreachable);
}

/// The second boot's half of `persistThroughCache`, read through the
/// cache: the synced pattern whole, each unsynced block either as it was
/// (zeroes) or as written, and the newest record the last synced one or
/// the one after.
fn persistReadThroughCache(disk: *const helpers.BlockDevice, token: u64) void {
    const pc = helpers.page_cache;
    const o = pc.openDevice(disk) orelse panicFmt("persist: no cache object", .{});
    const data = helpers.allocBytes(cached_blocks * 512) orelse panicFmt("persist: no memory", .{});
    _ = pc.read(o, cached_lba * 512, data) catch |e| panicFmt("persist: cached read failed: {s}", .{@errorName(e)});
    if (!helpers.isDiskPattern(data, cached_lba, token)) return serial.puts("MYOS_PERSIST_CACHE_READ bad synced pattern\n");
    _ = pc.read(o, unsynced_lba * 512, data[0 .. 8 * 512]) catch |e| panicFmt("persist: cached read failed: {s}", .{@errorName(e)});
    for (0..8) |i| {
        const b = data[i * 512 ..][0..512];
        if (!std.mem.allEqual(u8, b, 0) and !helpers.isDiskPattern(b, unsynced_lba + i, token +% 1))
            return serial.puts("MYOS_PERSIST_CACHE_READ bad unsynced block\n");
    }
    // The records, from the start of the disk to past the second slot.
    const image = helpers.allocBytes((crash_record.SLOT_LBA[1] + 2) * 512) orelse panicFmt("persist: no memory", .{});
    _ = pc.read(o, 0, image) catch |e| panicFmt("persist: cached read failed: {s}", .{@errorName(e)});
    const gen = crash_record.newest(image) orelse return serial.puts("MYOS_PERSIST_CACHE_READ no record\n");
    if (gen != record_synced and gen != record_synced + 1) return serial.puts("MYOS_PERSIST_CACHE_READ wrong record\n");
    var line: [64]u8 = undefined;
    serial.puts(std.fmt.bufPrint(&line, "MYOS_PERSIST_CACHE_READ ok {d}\n", .{gen}) catch unreachable);
}

/// Integration-test scenario "persist", second boot ("persist_read"):
/// read the blocks back and say the token they were written with, if
/// they are all as `scenarioPersistWrite` wrote them.
fn scenarioPersistRead() noreturn {
    const d = helpers.blockDevice("nvme0n1") orelse panicFmt("persist: no NVMe disk", .{});
    const data = helpers.allocBytes(persist_blocks * 512) orelse panicFmt("persist: no memory", .{});
    d.read(persist_lba, persist_blocks, data) catch |e| panicFmt("persist: read failed: {s}", .{@errorName(e)});
    const token = std.mem.readInt(u64, data[8..16], .little);
    var line: [64]u8 = undefined;
    if (helpers.isDiskPattern(data, persist_lba, token)) {
        serial.puts(std.fmt.bufPrint(&line, "MYOS_PERSIST_READ {x:0>16}\n", .{token}) catch unreachable);
        persistReadThroughCache(d, token);
    } else serial.puts("MYOS_PERSIST_READ none\n");
    {
        const irq = helpers.enableInterrupts();
        defer helpers.restoreInterrupts(irq);
        myfs_cases.persistRead();
    }
    qemu_exit.exit(0);
}

/// Integration-test scenario "image" (`image_cases.zig`): the disk's EROFS
/// partition as the root and its myfs partition as the system's state,
/// in two boots on one disk ("image_first", "image_second").
fn scenarioImage(is_first: bool) noreturn {
    {
        const irq = helpers.enableInterrupts();
        defer helpers.restoreInterrupts(irq);
        if (is_first) image_cases.first() else image_cases.second();
    }
    qemu_exit.exit(0);
}

/// Entry point of the test kernel, called by `kmain` after boot: run the
/// scenario the host passed through fw_cfg (`opt/myos/scenario`, default
/// "tests"). Never returns; every scenario ends by exiting QEMU.
pub fn run() noreturn {
    // (What the host asked for is looked at in a frame of its own, which
    // is not under the cases.)
    pickScenario();
    runCases();
}

/// Run the scenario the host asked for, if it is not the test suite
/// (none of those returns); for the suite, what kind of run it is.
noinline fn pickScenario() void {
    var buf: [32]u8 = undefined;
    const scenario = fw_cfg.readFile("opt/myos/scenario", &buf) orelse "tests";
    log.info("test scenario: {s}", .{scenario});
    // The disks, whose drivers are processes, attached and their
    // partitions read before any scenario looks for them (up to 10 s: a
    // controller's CAP.TO can be several seconds), as at every boot.
    if (!root.kernel.driver_programs.waitDisks(10_000)) log.warn("a disk's driver did not attach in 10 s: going on without it", .{});
    // Where the kernel was loaded this time. The host script compares the
    // boots of one run: with KASLR they must not all be the same.
    var slide_line: [64]u8 = undefined;
    serial.puts(std.fmt.bufPrint(&slide_line, "MYOS_KERNEL_SLIDE 0x{x}\n", .{helpers.kernelSlide()}) catch unreachable);
    if (std.mem.eql(u8, scenario, "panic")) scenarioPanic();
    if (std.mem.eql(u8, scenario, "fault")) scenarioFault();
    if (std.mem.eql(u8, scenario, "smap")) scenarioSmap();
    if (std.mem.eql(u8, scenario, "smep")) scenarioSmep();
    if (std.mem.eql(u8, scenario, "double_fault")) scenarioDoubleFault();
    if (std.mem.eql(u8, scenario, "stack_overflow")) scenarioStackOverflow();
    if (std.mem.eql(u8, scenario, "use_after_free")) scenarioUseAfterFree();
    if (std.mem.eql(u8, scenario, "relro")) scenarioRelro();
    if (std.mem.eql(u8, scenario, "text_alias")) scenarioTextAlias();
    if (std.mem.eql(u8, scenario, "panic_smp")) scenarioPanicSmp();
    if (std.mem.eql(u8, scenario, "lock_order")) scenarioLockOrder();
    if (std.mem.eql(u8, scenario, "sleep_with_lock")) scenarioSleepWithLock();
    if (std.mem.eql(u8, scenario, "shell")) scenarioShell();
    if (std.mem.eql(u8, scenario, "userland")) scenarioUserland();
    if (std.mem.eql(u8, scenario, "userland_cut")) scenarioUserlandCut();
    if (std.mem.eql(u8, scenario, "seed")) scenarioSeed(.first);
    if (std.mem.eql(u8, scenario, "seed_plain")) scenarioSeed(.plain);
    if (std.mem.eql(u8, scenario, "seed_linked")) scenarioSeed(.linked);
    if (std.mem.eql(u8, scenario, "apt")) scenarioSeed(.apt);
    if (std.mem.eql(u8, scenario, "modetest")) scenarioSeed(.modetest);
    if (std.mem.eql(u8, scenario, "desktop")) scenarioSeed(.desktop);
    if (std.mem.eql(u8, scenario, "userland_install")) scenarioSeed(.install);
    if (std.mem.eql(u8, scenario, "userland_installed")) scenarioSeed(.installed);
    if (std.mem.eql(u8, scenario, "userland_alone")) scenarioSeed(.alone);
    if (std.mem.eql(u8, scenario, "system")) scenarioSystem();
    if (std.mem.eql(u8, scenario, "reboot")) scenarioReboot();
    if (std.mem.eql(u8, scenario, "poweroff")) scenarioPowerOff();
    if (std.mem.eql(u8, scenario, "halt")) scenarioHalt();
    if (std.mem.eql(u8, scenario, "persist_write")) scenarioPersistWrite();
    if (std.mem.eql(u8, scenario, "persist_read")) scenarioPersistRead();
    if (std.mem.eql(u8, scenario, "image_first")) scenarioImage(true);
    if (std.mem.eql(u8, scenario, "image_second")) scenarioImage(false);
    // "bench", or "bench:<name>" for only the benchmarks named so.
    if (std.mem.eql(u8, scenario, "bench")) scenarioBench("");
    if (std.mem.startsWith(u8, scenario, "bench:")) scenarioBench(scenario["bench:".len..]);
    expect_fxsave = std.mem.eql(u8, scenario, "tests_fxsave");
    expect_hpet_off = std.mem.eql(u8, scenario, "hpet_off");
    const smp_run = std.mem.eql(u8, scenario, "tests_smp");
    expect_cpus = if (smp_run) 4 else 1; // as `scripts/test-qemu.sh` starts QEMU
    if (!std.mem.eql(u8, scenario, "tests") and !expect_fxsave and !smp_run and
        !std.mem.eql(u8, scenario, "hpet_off") and !std.mem.eql(u8, scenario, "usb") and
        !std.mem.eql(u8, scenario, "input") and
        !std.mem.eql(u8, scenario, "virtio_gpu") and !std.mem.eql(u8, scenario, "virgl") and
        !std.mem.eql(u8, scenario, "e1000e") and !std.mem.eql(u8, scenario, "userdriver") and
        !std.mem.eql(u8, scenario, "nvme_proc"))
        panicFmt("unknown test scenario '{s}'", .{scenario});
}

/// Whether the host asked that a disk whose driver is a process copy no
/// request through its pool, every request's pages mapped instead
/// (`opt/myos/block_zero_copy`, `tools/bench/run.sh`'s
/// BENCH_BLOCK_ZERO_COPY=1): asked at each attach.
pub fn blockZeroCopy() bool {
    var buf: [8]u8 = undefined;
    return fw_cfg.readFile("opt/myos/block_zero_copy", &buf) != null;
}

/// Run one test case and return whether it passed. Unless the case must
/// be `alone`, it runs with every CPU taking threads; the other CPUs are
/// parked again before the next case. A function of its own, not part of
/// the loop in `runCases`: unrolled over every case, its locals would make
/// that function's stack frame larger than a page.
noinline fn runCase(func: *const fn () TestError!void, alone: bool) bool {
    if (!alone) _ = helpers.setOthersParked(false);
    helpers.beginCase();
    const ok = if (func()) |_| true else |_| false;
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    helpers.quiesce(); // the next case starts with this one's threads gone
    if (!alone and !helpers.setOthersParked(true)) @panic("tests: the other CPUs did not park");
    return ok;
}

/// For `reportStackPeaks` (in a frame of its own).
/// True if it is past the warning level. Nothing is said, and nothing is
/// too deep, in a run that did not measure the allocations (a run of
/// some cases only).
noinline fn sayPeakGrowing(peak: usize) bool {
    const extra = helpers.allocDepthExtra();
    if (extra == 0) return false;
    var line: [96]u8 = undefined;
    serial.puts(std.fmt.bufPrint(&line, "MYOS_STACK_PEAK_GROWING bytes={d} of={d} limit={d}\n", .{ peak + extra, helpers.STACK_SIZE, helpers.STACK_WARN_BYTES }) catch unreachable);
    const over = peak + extra > helpers.STACK_WARN_BYTES;
    serial.puts(if (over) "[FAIL] kernel stack usage below the warning level had the deepest allocation grown the heap\n" else "[PASS] kernel stack usage below the warning level had the deepest allocation grown the heap\n");
    return over;
}

/// Print the deepest use of any kernel stack and of any emergency stack in
/// this run, and return how many of them were past their warning level
/// (each counts as a failed check). Not part of `runCases`, whose stack
/// frame is large enough.
noinline fn reportStackPeaks() usize {
    var too_deep: usize = 0;
    root.kernel.stack_probe.report(24); // `-Dstack-probe` only
    // The deepest any kernel stack got in this run (every thread that exited,
    // and this one). Past the warning level the run fails: the stack is too
    // tight, even though nothing overflowed.
    const peak = helpers.stackPeak();
    var peak_line: [96]u8 = undefined;
    serial.puts(std.fmt.bufPrint(&peak_line, "MYOS_STACK_PEAK bytes={d} of={d} limit={d}\n", .{ peak, helpers.STACK_SIZE, helpers.STACK_WARN_BYTES }) catch unreachable);
    // What it would have been had the allocation at the deepest point
    // been one that grows the heap (`allocGrowthDepth`; not every deepest
    // point is an allocation, so at most this). Held against the limit as
    // the peak is: which of the two an allocation is depends on what ran
    // before it, and must not decide whether a stack is deep enough.
    if (sayPeakGrowing(peak)) too_deep += 1;
    // Why: the chain of calls where a stack was found deepest at an
    // allocation or a wait (a little above the peak itself, which is
    // somewhere below such a place).
    {
        const d = root.kernel.kstack.deepest;
        var line: [96]u8 = undefined;
        serial.puts(std.fmt.bufPrint(&line, "deepest at an allocation or a wait: {d} bytes, at:\n", .{d.depth}) catch unreachable);
        for (d.frames[0..d.n], 0..) |ret, i| root.kernel.debug.backtrace.printFrame(i, ret, true);
    }
    if (peak > helpers.STACK_WARN_BYTES) {
        too_deep += 1;
        // Most often an interrupt on top of the deepest path: where one
        // found a stack deepest.
        const d = root.arch.x86_64.idt.deepestInterrupted();
        var line: [96]u8 = undefined;
        serial.puts(std.fmt.bufPrint(&line, "deepest an interrupt found a stack: {d} bytes, at:\n", .{d.depth}) catch unreachable);
        root.kernel.debug.backtrace.printFrame(0, d.rip, false);
        for (d.frames[0..d.n], 1..) |ret, i| root.kernel.debug.backtrace.printFrame(i, ret, true);
        serial.puts("[FAIL] kernel stack usage below the warning level\n");
    } else serial.puts("[PASS] kernel stack usage below the warning level\n");

    // The same for the stacks the interrupts' handlers run on.
    if (root.kernel.thread.interruptStackPeak()) |irq_peak| {
        var irq_line: [96]u8 = undefined;
        serial.puts(std.fmt.bufPrint(&irq_line, "MYOS_IRQ_STACK_PEAK bytes={d} of={d} limit={d}\n", .{ irq_peak, helpers.STACK_SIZE, helpers.STACK_WARN_BYTES }) catch unreachable);
        if (irq_peak > helpers.STACK_WARN_BYTES) {
            too_deep += 1;
            serial.puts("[FAIL] interrupt stack usage below the warning level\n");
        } else serial.puts("[PASS] interrupt stack usage below the warning level\n");
    }

    if (helpers.istPeak()) |ist_peak| {
        var ist_line: [96]u8 = undefined;
        serial.puts(std.fmt.bufPrint(&ist_line, "MYOS_IST_PEAK bytes={d} of={d}\n", .{ ist_peak, helpers.IST_STACK_SIZE }) catch unreachable);
        // Past three quarters the run fails: too tight, though nothing overflowed.
        if (ist_peak > helpers.IST_STACK_SIZE / 4 * 3) {
            too_deep += 1;
            serial.puts("[FAIL] emergency stack usage below the warning level\n");
        } else serial.puts("[PASS] emergency stack usage below the warning level\n");
    }

    return too_deep;
}

/// Which cases to run, and how many times each: from `opt/myos/cases`
/// (`MYOS_TEST_CASES` of `scripts/test-qemu.sh`), "PART" or "PART*N":
/// the cases whose name has PART in it, each N times in a row. Every
/// case once when the host says nothing.
const CaseFilter = struct { part: ?[]const u8 = null, repeat: usize = 1 };

fn caseFilter(buf: []u8) CaseFilter {
    const text = fw_cfg.readFile("opt/myos/cases", buf) orelse return .{};
    if (text.len == 0) return .{};
    if (std.mem.lastIndexOfScalar(u8, text, '*')) |star| {
        const n = std.fmt.parseInt(usize, text[star + 1 ..], 10) catch panicFmt("MYOS_TEST_CASES: '{s}' is not PART*N", .{text});
        return .{ .part = text[0..star], .repeat = @max(n, 1) };
    }
    return .{ .part = text };
}

/// Whether a case runs under the filter: its name has one of the filter's
/// parts, the parts separated by `;` (a scenario asks for the cases of a
/// kind: the `e1000e` one, the network cases through the real card).
fn caseMatches(filter: ?[]const u8, name: []const u8) bool {
    const part = filter orelse return true;
    var it = std.mem.splitScalar(u8, part, ';');
    while (it.next()) |one| {
        if (one.len != 0 and std.mem.indexOf(u8, name, one) != null) return true;
    }
    return false;
}

/// The `usb` scenario: the machine's xHCI controller, whose driver is a
/// process, and the boot-protocol keyboard, mouse and tablet on it. The
/// host injects pointer events and keys when it sees the marker below;
/// the case checks the keyboard's characters reach the terminal and its
/// keys and the mouse's move the event devices (the tablet's report is
/// the driver's line in the log, which the scenario checks). Then the
/// driver is killed and started again, and the keys the host sends after
/// that, timed by `/test/evdev`, reach the event device and the terminal.
fn usbInput() TestError!void {
    const programs = root.kernel.driver_programs;
    const tty = root.kernel.tty;
    const clock = root.kernel.clock;
    const timer = root.kernel.timer;
    // Only the `usb` scenario's machine has a controller and the
    // boot-protocol devices on it; every other scenario skips this case.
    const r = for (programs.all()) |*one| {
        if (std.mem.eql(u8, one.name, "xhci")) break one;
    } else {
        root.print("  skipped: no xHCI controller\n", .{});
        return;
    };
    try check(programs.waitInputs(10_000));
    try check(root.kernel.pcinput.ready(r.inputs.?));

    // A raw terminal, so the injected keys come through as they are.
    tty.reset();
    var attrs = tty.getAttributes();
    attrs.lflag &= ~@as(u32, root.abi.TERMIOS.ICANON | root.abi.TERMIOS.ECHO);
    tty.setAttributes(attrs, true);

    // The keyboard and the mouse as event devices too, open before the
    // host injects.
    const watch = input_cases.watchUsb();
    // The host moves the tablet when it sees the marker, then types a, b
    // and c, then clicks and moves the mouse.
    serial.puts("MYOS_USB_KEYS\n");
    var buf: [3]u8 = undefined;
    var got: usize = 0;
    const until_keys = clock.nanos() + 20 * std.time.ns_per_s;
    while (clock.nanos() < until_keys) {
        if (tty.available() != 0 and got < buf.len) {
            const res = tty.read(buf[got .. got + 1], true);
            if (res == .bytes and res.bytes == 1) got += 1;
        }
        // The keys, then the mouse: wait for its move too, or the case
        // would go on before it arrives.
        if (got >= buf.len and input_cases.usbMouseMoved(&watch)) break;
        // Sleep rather than spin: threads block with interrupts off and
        // the CPU takes a device interrupt only while it idles, so a
        // spinning thread would sit on the pending interrupt until the
        // case ended. Sleeping lets the CPU idle and deliver it.
        timer.sleepTicks(1);
    }
    try check(got == buf.len and std.mem.eql(u8, &buf, "abc"));
    try expectChecks("usb as input devices", input_cases.usbSeen(&watch));
    // The driver killed and started again: the devices are the same.
    try expectChecks("usb driver restart", input_cases.usbRestart(r));
    // How long the USB keyboard's keys take to reach a program, through
    // the driver started again; each press is a 'c' on the terminal too.
    tty.reset();
    tty.setAttributes(attrs, true);
    const code = helpers.runProgramArgs("/test/evdev", &.{ "evdev", "usb-latency" }, &.{}) orelse return error.Failed;
    try expectChecks("usb keys' latency", @intCast(code));
    var cs: usize = 0;
    while (tty.available() != 0) {
        var one: [1]u8 = undefined;
        const res = tty.read(&one, true);
        if (res != .bytes or res.bytes != 1) break;
        if (one[0] == 'c') cs += 1;
    }
    try check(cs == 20);
}

/// The PS/2 keyboard and mouse as event devices (`input_cases.program`).
fn inputDevices() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("input devices", input_cases.program());
}

/// The host's injected events read from the event devices
/// (`input_cases.injected`): the `input` scenario only.
fn inputInjected() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("injected input", input_cases.injected());
}

/// The display through virtio-gpu from ring 3 (`drm_cases.virtioGpu`): the
/// `virtio_gpu` scenario only.
fn drmVirtioGpu() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("virtio-gpu", drm_cases.virtioGpu());
}

/// virtio-gpu's 3D side from ring 3 (`drm_cases.virgl`): the `virgl` scenario
/// only.
fn drmVirgl() TestError!void {
    const irq = helpers.enableInterrupts();
    defer helpers.restoreInterrupts(irq);
    try expectChecks("virgl", drm_cases.virgl());
}

/// Run every test case, log the results and exit QEMU with 0 if all passed, 1 otherwise.
fn runCases() noreturn {
    // The heap fills what it keeps ahead of need when its thread first
    // runs (`heap.startKeeper`), taking pages: the first cases count the
    // free pages before and after, so that is let finish first.
    {
        var waited: u32 = 0;
        while (root.kernel.heap.isShort() and waited < 200) : (waited += 1) root.kernel.timer.sleepTicks(1);
    }
    serial.puts("MYOS_TEST_BEGIN\n");
    root.kernel.stack_probe.arm(); // `-Dstack-probe` only

    var passed: usize = 0;
    var failed: usize = 0;

    const cases = .{
        // First, before anything makes this thread wait: see the case.
        .{ .name = "the CPU's kernel stack is its running thread's, from boot on", .func = kernelStackFromBoot },
        .{
            .name = "PMM page accounting and read/write",
            .func = pageAccounting,
        },
        .{
            .name = "PMM distinct pages",
            .func = multiplePages,
        },
        .{ .name = "PMM rejects misaligned, unmanaged and double frees", .func = pmmBadFrees },
        .{
            .name = "kernel heap roundtrip",
            .func = heapTest,
        },
        .{
            .name = "kernel heap usage statistics",
            .func = heapStats,
        },
        .{
            .name = "VMM address-space create/destroy",
            .func = addressSpaceTest,
        },
        .{
            .name = "VMM map and translate",
            .func = vmmMapTranslate,
        },
        .{ .name = "VMM refuses to replace a mapping", .func = vmmMapConflicts },
        .{ .name = "VMM unmap frees empty page tables", .func = vmmUnmap },
        .{ .name = "VMM unmap and remap flush the TLB", .func = vmmTlbFlush },
        .{ .name = "kernel mappings are global, user mappings are not", .func = globalMappings },
        .{ .name = "VMM unmap flushes a global kernel mapping from the TLB", .func = kernelTlbFlush },
        .{ .name = "kernel code, constants and relocated tables are read-only, also in the direct map", .func = kernelWriteProtection },
        .{
            .name = "NVMe sector reads",
            .func = nvmeRead,
        },
        .{ .name = "block device: the NVMe disk", .func = blockDeviceNvme },
        .{ .name = "block device: GPT partitions of the NVMe disk", .func = blockDeviceGpt },
        .{ .name = "FAT32: the test disk's volume mounted at /mnt and read through the VFS", .func = fatVolume },
        .{ .name = "FAT32: mount(2), the ordinary calls on the volume, EROFS, umount2 (ring 3)", .func = fatProgram },
        .{ .name = "FAT32 written: a volume on a disk in memory through the VFS, held files removed and replaced, EPERM for what FAT cannot hold, mounted read-only again", .func = fatWriteMemory },
        .{ .name = "FAT32 written: the committer writes entries and syncs after its time", .func = fatWriteCommitter },
        .{ .name = "FAT32 written: a failing disk: every change and sync after it fails", .func = fatWriteFailing },
        .{ .name = "FAT32 written: the test disk's volume through NVMe, written, unmounted, read again, removed", .func = fatWriteNvme },
        .{ .name = "FAT32 written: mount(2) read-write, files and directories made, written, truncated, renamed, removed, fsync, statfs (ring 3)", .func = fatWriteProgram },
        .{ .name = "EROFS: the test disk's volume mounted at /mnt and read through the VFS", .func = erofsVolume },
        .{ .name = "EROFS: files compressed with LZ4 (full and compact indexes) read through the page cache; a damaged pcluster is an I/O error", .func = erofsCompressed },
        .{ .name = "EROFS: mount(2), the ordinary calls on the volume, a program run from it, umount2 (ring 3)", .func = erofsProgram },
        .{ .name = "EROFS: two processes reading 4 KiB blocks at once ask the disk for one read a block (ring 3)", .func = erofsReaders },
        .{ .name = "myfs: a volume on a disk in memory mounted at /mnt, used through the VFS, an orphan, files made with their mode and owner in one change, unmounted and mounted read-only", .func = myfsMemory },
        .{ .name = "system image: a directory laid over a read-only one, partitions by label, the command line's words", .func = systemImage },
        .{ .name = "system image: which layers apply under a directory, kept by the overlay across changes of files, while other CPUs ask it and directories under them are made, taken away, made again opaque and renamed", .func = overlayKept },
        .{ .name = "system image: execve of a program with an interpreter and of a script, statx, statfs, openat, an openat that makes a file and a faccessat of a path in a page of a file mapped private, faulted in, through the overlay into a myfs volume and into a directory of one, read cold (ring 3)", .func = systemImageCold },
        .{ .name = "myfs: a file that is read has its pages in the cache: read once, not kept twice, written through, cut, removed", .func = myfsCachedReads },
        .{ .name = "myfs: a link's target of up to 255 bytes is read with its inode, nothing asked of the disk; a longer one from its block; each changed for the other, across mounts", .func = myfsLinkTargets },
        .{ .name = "myfs: the committer commits after its time and when much is waiting", .func = myfsCommitter },
        .{ .name = "myfs: fsync on a disk with Force Unit Access is one flush and the superblock written with it after the flush", .func = myfsFuaCommit },
        .{ .name = "myfs: a commit lets changes in once it has written the tree, and they are the next commit's", .func = myfsCommitLetsIn },
        .{ .name = "myfs: fsyncs that wait for a commit share the next one, and each file is on the medium", .func = myfsGroupCommit },
        .{ .name = "myfs: files left open and nameless by a crash are freed by the next mount, read cold, on the committer's stack", .func = myfsCrashOrphans },
        .{ .name = "myfs: files unlinked while open give their room back at the last close, to statfs and to a write, whether the descriptor only looked the file up or read it", .func = myfsRoomAtClose },
        .{ .name = "myfs: a failing disk: the error sticks to every fsync, and the last commit mounts again", .func = myfsFailing },
        .{ .name = "myfs: a write goes into the file's pages only: size and time before write-back, ENOSPC to the write that fills the volume, errors told at close", .func = myfsDelayed },
        .{ .name = "myfs: four threads on several CPUs, in directories of their own and one they share", .func = myfsParallel },
        .{ .name = "myfs: readers and changes at once on several CPUs: stat, lookups and reads beside creates, removes, directories renamed both ways and commits", .func = myfsReadersAndChanges },
        .{ .name = "myfs: a file made by a walk is in the cache of names at once, and its stat while written says the size; every change after is seen", .func = myfsMadeKept },
        .{ .name = "myfs: the test disk's volume through NVMe, written, unmounted, read again", .func = myfsNvme },
        .{ .name = "myfs, FAT32: a file in pieces is read ahead by its extents or its chain, as far as the file goes", .func = myfsReadAhead },
        .{ .name = "myfs: /test/tmp, the body every writable filesystem runs, on the volume at /mnt (ring 3)", .func = myfsTmpProgram },
        .{ .name = "myfs: permissions as Linux's where owners and bits are kept on a disk, the volume at /mnt (ring 3)", .func = myfsPermissions },
        .{ .name = "myfs: a path as a program gives it, the volume at /mnt (ring 3)", .func = myfsPathsAsGiven },
        .{ .name = "myfs: flock and record locks know a file by two opens of it, from a chroot too (ring 3)", .func = myfsLockProgram },
        .{ .name = "overlay: flock and record locks know a file by two opens of it through the overlay, from a chroot too (ring 3)", .func = overlayLockProgram },
        .{ .name = "file mappings: a mapped file larger than the page cache may be, its pages taken back out of the mapping (ring 3)", .func = mappedReclaim },
        .{ .name = "file mappings: a private mapping larger than the page cache may be, the cache's pages taken back out of it, the copies kept (ring 3)", .func = mappedReclaimPrivate },
        .{ .name = "I/O stress: eight processes on every CPU writing, reading, renaming, mapping and removing files on /tmp, myfs and FAT32 (ring 3)", .func = ioStress },
        .{ .name = "myfs: mount(2), fsync, many files, deep paths, a sparse file, open files renamed over and removed, ENOSPC, read-only (ring 3)", .func = myfsProgram },
        .{ .name = "file mappings on myfs: private ones filled as touched, shared ones through the page cache, msync, fsync, fork, SIGBUS past a cut, threads (ring 3)", .func = filemapProgram },
        .{ .name = "block device: a partitioned disk in memory", .func = blockDeviceMemory },
        .{ .name = "NVMe writes read back: sizes past a request's largest, page offsets, FUA, the ends of the disk and partitions, flush, completions by interrupt", .func = nvmeWrites },
        .{ .name = "NVMe from several threads at once: own blocks, own patterns, several commands in flight", .func = nvmeParallel },
        .{ .name = "NVMe: a status that allows it is sent again; Do Not Retry, or too many tries, is one error", .func = nvmeStatusRetry },
        .{ .name = "NVMe: a lost completion times out, is aborted, the controller reset and the command sent again", .func = nvmeLostCompletion },
        .{ .name = "NVMe: requests nobody waits for: sent again from the interrupt, a lost one aborted and the controller reset by the watchdog, the reader given its page", .func = nvmeStartedRecovery },
        .{ .name = "NVMe: the controller reset while eight threads have commands in flight; all sent again, nothing lost", .func = nvmeResetUnderLoad },
        .{ .name = "NVMe: a command that never starts fails after the retries, with one error; the controller stays", .func = nvmeNeverCompletes },
        .{ .name = "page cache: reads and writes through it, sync on the medium, errors that stick", .func = pageCacheBasics },
        .{ .name = "page cache: write-back by the timer, the background threshold and the writer at the hard one", .func = pageCacheWriteback },
        .{ .name = "page cache: a sync done by a syncer wakes the thread that asked for it, no other", .func = pageCacheSyncAway },
        .{ .name = "page cache: bounded, short of memory, nothing written is lost", .func = pageCachePressure },
        .{ .name = "page cache: eight threads at once on several CPUs", .func = pageCacheParallel },
        .{ .name = "page cache: on the NVMe disk, sync ends with a flush", .func = pageCacheNvme },
        .{ .name = "page cache: on the NVMe disk, neighbours written as one command, reads read ahead, readers' commands in flight together", .func = pageCacheNvmeRuns },
        .{
            .name = "VFS lookup",
            .func = vfsLookup,
        },
        .{
            .name = "VFS file contents",
            .func = vfsContents,
        },
        .{
            .name = "VFS offset and EOF",
            .func = vfsOffsets,
        },
        .{
            .name = "VFS missing file",
            .func = missingFile,
        },
        .{ .name = "ELF load valid image", .func = elfLoadValid },
        .{ .name = "ELF segment not on a page boundary", .func = elfLoadUnaligned },
        .{ .name = "ELF segment permissions", .func = elfLoadPermissions },
        .{ .name = "ELF /test/hello permissions", .func = elfLoadHelloPermissions },
        .{ .name = "ELF reject malformed images", .func = elfRejectMalformed },
        .{ .name = "ELF spawn rollback", .func = elfSpawnRollback },
        .{ .name = "syscall buffer and fd validation (ring 3)", .func = userSyscalls },
        .{ .name = "user copy routines (bad, partial and read-only ranges)", .func = userCopy },
        .{ .name = "bad user pointers in syscalls (ring 3)", .func = userPointers },
        .{ .name = "UMIP, SMEP, SMAP and ring 0 write protection enabled", .func = userProtectionOn },
        .{ .name = "RFLAGS.AC cleared on interrupt and syscall entry", .func = acClearedOnKernelEntry },
        .{ .name = "registers cleared on entry to user mode", .func = userEntryRegisters },
        .{ .name = "syscalls preserve registers, flags and the stack pointer (ring 3)", .func = syscallRegisters },
        .{ .name = "kernel state at syscalls and timer interrupts, preemption mid-syscall", .func = kernelEntryInvariants, .fxsave = true },
        .{ .name = "syscall return states (iretq fallback, bad states killed)", .func = syscallReturnStates },
        .{ .name = "GS base switched on every entry and exit", .func = gsBaseSwitching },
        .{ .name = "debug exception with the user GS base in ring 0", .func = debugTrapEntry },
        .{ .name = "FS and GS base set by the program itself (FSGSBASE)", .func = fsgsbase },
        .{ .name = "fork, vfork, clone of a process, wait4 (ring 3)", .func = forkWait, .fxsave = true },
        .{ .name = "pidfds: a child waited for with poll, epoll and waitid, signalled through its descriptor and never a later one, CLONE_PIDFD (ring 3)", .func = pidfds },
        .{ .name = "job control: stop, continue, the terminal's background (ring 3)", .func = jobControl },
        .{ .name = "pseudo-terminals: master and slave, the controlling terminal, hang-up, a shell (ring 3)", .func = pseudoTerminals },
        .{ .name = "every system call's documented errors (ring 3)", .func = documentedErrors },
        .{ .name = "real-time signals, rt_sigtimedwait, signalfd (ring 3)", .func = queuedSignals },
        .{ .name = "flock: shared, exclusive, waiting, given up on close (ring 3)", .func = fileLocks },
        .{ .name = "path walk: chains of links and the limit of them, loops, links and .. across a mount point, a view asked of every part", .func = pathWalks },
        .{ .name = "path walk: a filesystem mounted and unmounted under walks on several CPUs is never called once it is unmounted", .func = pathWalkMounts },
        .{ .name = "held directories: renamed and removed under readers on several CPUs, each reads a path it had", .func = heldDirectories },
        .{ .name = "a file is an object: what stat says by the handle a walk found is what the path says, and a rename of a directory's parent does not lose it", .func = walkedMeta },
        .{ .name = "a file made with its mode and owner in /tmp has them, with no change of a directory's bits counted", .func = madeOwned },
        .{ .name = "a directory is an object: a descriptor and a working directory follow renames, a removed one is ENOENT, .. is right; /proc/self/fd and cwd open the object (ring 3)", .func = directoryObjects },
        .{ .name = "/proc: a process that has ended and was waited for is not shown while its record is still held", .func = endedProcessNotShown },
        .{ .name = "openat's last try, with no move of a directory beside it, opens and makes what it is to (ring 3)", .func = openLockedTry },
        .{ .name = "open with O_CREAT that finds the file made by another opens it with what any open of it asks (ring 3)", .func = lostCreateChecked },
        .{ .name = "mounts: the table full beside the boot's, one more refused, each walked into, unmounted in another order, memory as before", .func = mountTableFull },
        .{ .name = "views: what is outside not there in any call that names a path, no way out by .. or links, only narrowed, inherited (ring 3)", .func = views },
        .{ .name = "a root of its own: chroot, pivot_root with Linux's rules and myos_view_move show a directory as /, in every call that takes or gives back a path; only narrowed (ring 3)", .func = viewMoves },
        .{ .name = "views and abstract Unix-domain names: reached only if bound in the same view or a narrower one, bound only if the view lists them, across threads, fork and execve (ring 3)", .func = viewAbstractNames },
        .{ .name = "rights on descriptors: each one stops what it is for, only narrowed, kept by dup, fork, execve and SCM_RIGHTS (ring 3)", .func = rights },
        .{ .name = "rights taken back: an open file revoked in every copy, dup, fork and SCM_RIGHTS, a call waiting ended, EVIOCREVOKE and DRM master (ring 3)", .func = revoked },
        .{ .name = "users and groups: dropped as a server does, reported, owners of what they make, chown's rules (ring 3)", .func = identities },
        .{ .name = "credentials as Linux's: every way back to user 0 refused, filesystem IDs, each thread's own, who may signal whom, 65536 groups (ring 3)", .func = credentials },
        .{ .name = "who is at the other end of a Unix-domain socket: SO_PEERCRED and SO_PEERGROUPS both ways, SO_PASSCRED, SCM_CREDENTIALS said and refused, streams cut where the sender changes (ring 3)", .func = peerCredentials },
        .{ .name = "Unix-domain SOCK_SEQPACKET: messages kept apart, cut with MSG_TRUNC, of no bytes, a listener, SO_PASSCRED (ring 3)", .func = seqpacketProgram },
        .{ .name = "device events: the kernel's for uevent writes, programs' to group 2 and to a port, credentials, who may send, BPF filters, views (ring 3)", .func = ueventProgram },
        .{ .name = "capabilities as Linux's: capget and capset, KEEPCAPS, the bounding and ambient sets, no_new_privs, the secure bits, privileges by capability (ring 3)", .func = capabilities },
        .{ .name = "set-user-ID and set-group-ID programs as Linux's: the IDs, capabilities and AT_SECURE they give, nothing under no_new_privs, nosuid, a script or a view, the bits cleared by a write, a truncation and chown (ring 3)", .func = setidPrograms },
        .{ .name = "profiles applied at execve: a person's default, a program's files and network whoever starts it, the network taken away, a person's keys neither read nor sent, a script's profile, a running program keeping its, a GPU limit, who loads, the loader leaving out a wrong file (ring 3)", .func = profilesProgram },
        .{ .name = "the ready profiles run the .NET, Go and C fixtures as without them (ring 3)", .func = readyProfiles },
        .{ .name = "a session at login: loginuid and sessionid as Linux's, a person logged in on a terminal with their runtime directory theirs alone and limited, every process of the session ended at its end however fast it forks, wrong passwords refused slowly, a second person kept out, the directory gone after the last session (ring 3)", .func = loginProgram },
        .{ .name = "a view narrowed by another thread while execve takes a set-user-ID program's IDs: the program built again without them if the view leaves them out by then, with them if it lists them (ring 3)", .func = setidRacedNarrowing },
        .{ .name = "permissions as Linux's: the owner's, group's and others' bits, search on every directory of a walk, making and removing in a directory, the sticky bit, execve, access by the real IDs, capabilities kept or dropped (ring 3)", .func = permissions },
        .{ .name = "O_PATH: a descriptor of a name opens nothing, what works on one and what is EBADF, a link itself, no way around a permission, a right or a view (ring 3)", .func = pathDescriptors },
        .{ .name = "RLIMIT_FSIZE: a write cut at the limit, then EFBIG and SIGXFSZ, from write, pwrite, writev, O_APPEND, sendfile, copy_file_range, truncate, ftruncate and fallocate; not for a pipe, a socket or a device (ring 3)", .func = fileSizeLimit },
        .{ .name = "a path as a program gives it: dots, doubled slashes, .. after a link and across a mount point, a link followed before /., the errors of path_resolution(7), a view not left, paths told plain (ring 3)", .func = pathsAsGiven },
        .{ .name = "what only an owner may do and Debian's protections: O_NOATIME, protected hard links and links, /proc/<pid> owners, and maps, environ and another's links by the ptrace rule, interpreters refused by permission, at /tmp and on myfs (ring 3)", .func = protections },
        .{ .name = "identities bound to views: no other user or group taken or given a file by chown, not even by user 0, across threads, fork and execve; only narrowed (ring 3)", .func = viewIdentities },
        .{ .name = "rseq and getcpu: the CPU in the area, a critical section aborted, kept by fork (ring 3)", .func = restartableSequences },
        .{ .name = "memfd_create and shared mappings: two views of one file, the JIT's W^X, fork, seals (ring 3)", .func = memoryFiles },
        .{ .name = "FIFOs: mknod in /tmp, each end waiting for the other, ENXIO, EINTR (ring 3)", .func = namedPipes },
        .{ .name = "inotify: a directory's and a file's watches, renames with a cookie, a read that waits (ring 3)", .func = fileWatches },
        .{ .name = "futexes shared between processes, robust mutexes whose owner dies (ring 3)", .func = sharedFutexes },
        .{ .name = "PR_SET_CHILD_SUBREAPER: an orphan adopted by the nearest ancestor that asked, not counted by the one passed over (ring 3)", .func = childSubreaper },
        .{ .name = "PR_SET_PDEATHSIG: the signal a child asked for when its parent ends, not inherited, cleared by a change of identity (ring 3)", .func = parentDeathSignal },
        .{ .name = "2 MiB pages: given, split, copied, moved (ring 3)", .func = hugePages },
        .{ .name = "execve: arguments, descriptors, signal actions, scripts, threads (ring 3)", .func = execProgram, .fxsave = true },
        .{ .name = "clocks: TSC, kvmclock or HPET, in step on every CPU; sleeps; the wall clock from the RTC", .func = clocks, .fxsave = true },
        .{ .name = "clocks: kvmclock under KVM, with the HPET and never back across CPUs", .func = kvmclock },
        .{ .name = "clocks: the TSC left for the HPET when the watch sees it part, with programs reading it", .func = tscWatch },
        .{ .name = "APIC timer: TSC-deadline mode where the CPU has it, count mode otherwise; sleeps take their ticks", .func = apicTimerMode, .fxsave = true },
        .{ .name = "extended state setup (SSE, XSAVE or FXSAVE)", .func = extendedStateSetup, .fxsave = true },
        .{ .name = "x87/SSE/AVX registers survive process switches", .func = extendedStateSwitching, .fxsave = true },
        .{ .name = "new process starts with clean x87/SSE/AVX state", .func = extendedStateClean, .fxsave = true },
        .{ .name = "syscall fuzzing from ring 3", .func = syscallFuzz },
        .{ .name = "PMM concurrent alloc/free under preemption", .func = pmmConcurrentStress },
        // Alone: each CPU's page cache has a critical section of its own,
        // so two threads exclude each other only when they share a CPU.
        .{ .name = "PMM critical sections exclude other threads", .func = pmmLock, .alone = true },
        // Alone: takes every free page of the machine, and counts the free
        // ones exactly: a page another CPU frees or takes meanwhile is one
        // the case did not give or take (its heap's keeper, a thread freed).
        .{ .name = "memory exhaustion fails cleanly (page tables, stacks, heap, processes)", .func = memoryExhaustion, .alone = true },
        // Alone: makes page allocation fail for the whole machine, and counts on which allocation is which.
        .{ .name = "process, kernel stack and heap growth fail cleanly at every allocation", .func = spawnAllocationFailures, .alone = true },
        // Alone: counts the pages a process takes from the allocator before
        // it runs (`chargedPages`), which another CPU would run it in.
        .{ .name = "per-process limits (memory, open files, descendants)", .func = processLimits, .alone = true },
        // Alone: drains the machine's memory to 1024 free pages and counts
        // them (a page another CPU takes or frees meanwhile is not the chain's).
        .{ .name = "recursive spawning until memory runs out (ring 3)", .func = recursionUntilOutOfMemory, .alone = true },
        .{ .name = "user/kernel isolation (ring 3 faults)", .func = userIsolation },
        .{ .name = "user faults kill only the process (ring 3 exceptions)", .func = userFaults },
        .{ .name = "double-fault, NMI, debug and machine-check emergency stacks", .func = emergencyStacks },
        // Alone: checks which slot and which kept stack come next, which a
        // thread made or freed on another CPU meanwhile would take.
        .{ .name = "guarded kernel stacks (alloc, guard page, free, reuse)", .func = kernelStacks, .alone = true },
        .{ .name = "kernel stack high-water mark", .func = stackUsage },
        .{ .name = "how deep an allocation that grows the heap goes", .func = allocGrowthDepth },
        .{ .name = "the heap is kept ahead of need: its stock taken under the mark is filled again, by its thread and on the way back to user mode, with nothing grown under an allocation", .func = heapKeptAhead, .alone = true },
        .{ .name = "process lifecycle and cleanup", .func = processLifecycle },
        .{ .name = "random-number generator (seeding, balance, bounds)", .func = randomNumbers },
        .{ .name = "freed memory is poisoned, user pages are zeroed", .func = poisonAndZero },
        .{ .name = "poisoning a large heap block costs a bounded amount", .func = poisonBounded },
        .{ .name = "a new process sees only zeroes (ring 3)", .func = userMemoryIsZeroed },
        .{ .name = "speculation guards (index clamp, user address clamp in user copies)", .func = speculationGuards },
        .{ .name = "Meltdown: CPU checked at boot", .func = meltdownDecision },
        // Alone: it reads each process's page tables before the process runs,
        // which another CPU taking threads would not wait for.
        .{ .name = "user stack address randomization", .func = stackRandomization, .alone = true },
        .{ .name = "kernel runs at a randomized address", .func = kernelRelocation },
        .{ .name = "spinlocks (interrupt state, nesting, exclusion under preemption)", .func = spinlocks },
        // Alone: checks the order in which woken threads run.
        .{ .name = "wait queues (several waiters, order, timeouts)", .func = waitQueues, .alone = true },
        // Alone: looks at the other CPUs while they are parked.
        .{ .name = "CPUs (all online, own per-CPU state, tables and stacks, same setup, timer interrupts)", .func = cpus, .alone = true },
        .{ .name = "speculation barrier after the conditional swapgs at kernel entry", .func = swapgsFences },
        .{ .name = "Linux startup: initial stack, FS and GS base, writev, ioctl, set_tid_address, exit_group", .func = linuxStartup, .fxsave = true },
        .{ .name = "memory on demand: mmap, munmap, mprotect, madvise (DONTFORK, WIPEONFORK, hints and refusals), brk, stack growth, faults, the limit", .func = userMemory },
        .{ .name = "a static musl program built for Linux runs (arguments, environment, printf)", .func = muslHello, .fxsave = true },
        .{ .name = "threads and futexes (clone, own FS base, join, wake counts, timeouts, requeue, how a threaded process ends)", .func = threadsAndFutexes, .fxsave = true },
        .{ .name = "one address space changed from several threads at once (faults racing munmap, mmap, mprotect, fork; ring 3)", .func = addressSpaceRaces },
        .{ .name = "a device mapping's hold given up only after every CPU flushed it (munmap, MAP_FIXED over it, many at once; ring 3)", .func = deviceHoldAfterFlush },
        .{ .name = "a multi-threaded musl program built for Linux runs (pthreads: mutex, condvar, barrier, TLS, join)", .func = muslThreads },
        .{ .name = "a static Rust program built for Linux runs (std: arguments, environment, allocation, println)", .func = rustHello, .fxsave = true },
        .{ .name = "a Go program built for Linux runs (runtime threads, goroutines, channel, GC)", .func = goHello, .fxsave = true },
        .{ .name = "position-independent programs built for Linux run, at a random address", .func = positionIndependent },
        .{ .name = "a program's ELF interpreter is loaded and started in its place", .func = elfInterpreter },
        .{ .name = "a dynamically linked C program runs with its loader and C library from files", .func = dynamicHello, .fxsave = true },
        .{ .name = "C, Rust and Go built with plain gcc, cargo build, go build run", .func = plainBuilds },
        .{ .name = "a .NET program published ahead of time for linux-x64 (glibc, dynamic) runs", .func = dotnetAot, .fxsave = true },
        .{ .name = "a self-contained .NET program with the JIT runtime runs", .func = dotnetSelfContained, .fxsave = true },
        .{ .name = "the .NET runtime answers on its diagnostics socket (a Unix-domain socket in /tmp): who it is, and to go on", .func = dotnetDiagnostics },
        .{ .name = "a .NET app: the generic host, configuration reload, FileSystemWatcher, Process.Start, a named Mutex", .func = dotnetRealApp },
        .{ .name = "compat: what real programs found missing (int descriptors, /dev/zero, close_range, SIGCHLD on a signalfd; ring 3)", .func = compatAbi },
        .{ .name = "compat: busybox's applets agree with Linux (files, text, archives, shell, processes, loopback network)", .func = compatBusybox },
        .{ .name = "compat: Debian's script and tmux on the pseudo-terminals", .func = compatTerminals },
        .{ .name = "descriptors: standard streams, dup, pipes that wait, closed ends, a write of up to PIPE_BUF whole among several writers (ring 3)", .func = descriptorsAndPipes },
        .{ .name = "directories, /proc/self, /dev/null, a growing descriptor table, scheduling calls (ring 3)", .func = filesAndProc },
        .{ .name = "every name of the tree: no two with one device and inode, a listing's numbers as stat's, a device a mount (ring 3)", .func = inodeNumbers },
        .{ .name = "devices as nodes: /dev's, mknod anywhere, renamed, ENXIO, EPERM, /dev mounted again, a disk written only when not in use (ring 3)", .func = deviceNodes },
        .{ .name = "driver processes: a node of a device that cannot be handed out is ENXIO (ring 3)", .func = pcidevNone },
        .{ .name = "driver processes: the edu device driven from ring 3, its interrupt, DMA, IOMMU faults, a killed driver (ring 3)", .func = userDriver },
        .{ .name = "driver processes: pages mapped for a request and unmapped, out of the edu device's reach at once, held while mapped; the time it takes", .func = iommuZeroCopy },
        .{ .name = "driver processes: a disk whose driver is a process (ring 3): read and written through its rings and the IOMMU, stray DMA stopped, another geometry and bad tags refused, a killed driver's requests ended once by the next, 256 in flight, a stuck driver killed, no driver: NoDevice", .func = processDisk },
        .{ .name = "driver processes: a device node the driver serves (ring 3): its opens and ioctls forwarded, pointers in an argument read and written for it, its DMA outside its memory stopped, a killed driver's call ENODEV and the node served by the next", .func = processNode },
        .{ .name = "driver processes: a DRM render node the driver serves (ring 3): drmGetVersion names it, its PCI device in /sys, a buffer it makes mapped, exported as a dma-buf and imported by another program, freed at its last handle, its event wakes a poll, a killed driver's call ENODEV, the buffers still the programs', the node served by the next, its buffers charged to their programs, one in its BAR shared as a dma-buf and taken back from the programs that mapped it", .func = processDrmNode },
        .{ .name = "driver processes: a Wi-Fi radio whose driver is a process (ring 3): the station with its attach, a scan by the radio, a WPA2 join and data through it, gone with the driver and back with the next, bad entries refused", .func = processRadio },
        .{ .name = "driver processes: a display device whose driver is run by hand (ring 3): its attach makes its display and DRM's card its own, EBUSY while the firmware's card is open, the firmware's card back when it is gone and nothing holds its card, said anew by the next, taken under an open card by a driver the kernel started, ENODEV for a device that is no display", .func = handRunDisplay },
        .{ .name = "NVMe driver process: writes read back: sizes past a request's largest, page offsets, FUA, the ends of the disk and partitions, flush, completions by interrupt", .func = onProcessDisk(nvmeWrites) },
        .{ .name = "NVMe driver process: several threads at once, own blocks, own patterns, several commands in flight", .func = onProcessDisk(nvmeParallel) },
        .{ .name = "NVMe driver process: a status that allows it is sent again; Do Not Retry, or too many tries, is one error", .func = onProcessDisk(nvmeStatusRetry) },
        .{ .name = "NVMe driver process: a lost completion times out, is aborted, the controller reset and the command sent again", .func = onProcessDisk(nvmeLostCompletion) },
        .{ .name = "NVMe driver process: the page cache's requests nobody waits for, sent again, a lost one aborted and the controller reset, the reader given its page", .func = onProcessDisk(nvmeStartedRecovery) },
        .{ .name = "NVMe driver process: the controller reset while eight threads have commands in flight; all sent again, nothing lost", .func = onProcessDisk(nvmeResetUnderLoad) },
        .{ .name = "NVMe driver process: a command that never starts fails after the retries, with one error; the controller stays", .func = onProcessDisk(nvmeNeverCompletes) },
        .{ .name = "NVMe driver process: the page cache on the disk, sync ends with a flush", .func = onProcessDisk(pageCacheNvme) },
        .{ .name = "NVMe driver process: the page cache's neighbours as one request, read-ahead, readers' requests in flight together", .func = onProcessDisk(pageCacheNvmeRuns) },
        .{ .name = "NVMe driver process: 256 requests of 64 pages at once, given to a driver as it starts, spread over its queues; the longest hold of the ring's lock", .func = onProcessDisk(procMany) },
        .{ .name = "NVMe driver process: a myfs volume written while the driver is killed ten times, read back whole after a remount", .func = onProcessDisk(procKilledUnderWrites) },
        .{ .name = "NVMe driver process: a command times out and the reset fails; the controller is given up on, then the driver killed and started again serves the disk", .func = onProcessDisk(nvmeTimeout) },
        .{ .name = "/proc and /sys as filesystems: types, devices, magic, listings, the disks of /sys/block, mounted again, in a chroot, exe from a view (ring 3)", .func = procMounts },
        .{ .name = "a mount table for each view: two views mounting at one place see their own, EBUSY under a held directory, twenty in one view, the machine's unmounted in a view alone, a volume closed when its view ends, read-only, nodev, noexec and nosuid per mount, nothing left once the views end (ring 3)", .func = viewMounts },
        .{ .name = "mounts in a table of the caller's own: unshare -m and mount's calls, bwrap's whole sequence with a tmpfs as its base and both its pivot_roots, unshare -m and chroot, mount -t tmpfs with its options, clone with CLONE_NEWNS, seen by no other process; no mount, no memory and no held directory left once the processes end (ring 3)", .func = bindMounts },
        .{ .name = "a mount table, root, working directory and mask of one thread's own: unshare(CLONE_NEWNS) and CLONE_FS by one thread of several, the threads it makes, fork and execve from it, a view narrowed beside it; nothing left once the processes end (ring 3)", .func = threadFs },
        .{ .name = "pivot_root is the mount table's: every process and thread that sees the table and had the old root has the new one, a root and a table of its own are kept, the machine's is not pivoted; a pivot beside walks, fork, a narrowing and exits; nothing left once the processes end (ring 3)", .func = pivotShared },
        .{ .name = "the tables of mounts are never left half changed by a thread put aside: one that makes tables without end beside one that makes them with interrupts off, as a process that ends lets go of its own", .func = tablesWritten },
        .{ .name = "the preempt window a woken thread takes a busy CPU from is Linux's slice, scaled by the CPUs", .func = preemptWindow },
        .{ .name = "a woken thread preempts a busy CPU", .func = wakeLatency },
        .{ .name = "a thread woken after a third took the CPU for a moment does not wait a slice", .func = wokenAfterThird },
        .{ .name = "a thread woken while a third has the CPU a busy thread's slice ran out for does not wait out its next slice", .func = wokenAtSliceEnd },
        .{ .name = "a spurious kernel page fault (stale TLB entry) is retried", .func = spuriousKernelFault },
        .{ .name = "eventfd and epoll: counters, waiting on several descriptors (ring 3)", .func = eventLoop },
        .{ .name = "poll and epoll report hang-ups, edges, one-shot and nested instances as Linux (ring 3)", .func = readinessReports },
        .{ .name = "select, pselect6 and ppoll: sets, waits, signal masks (ring 3)", .func = selectProgram },
        .{ .name = "EPOLLEXCLUSIVE wakes one worker per connection and loses none; a change wakes only its waiters (ring 3)", .func = wakeups },
        .{ .name = "signals: handlers, masks, faults, alternate stack, EINTR and SA_RESTART (ring 3)", .func = signals, .fxsave = true },
        .{ .name = "interval timers: alarm, setitimer, getitimer, SIGALRM, kept by execve (ring 3)", .func = itimers },
        .{ .name = "CPU time: clocks, getrusage, times, /proc stat, CPU-time timers, RLIMIT_CPU (ring 3)", .func = cpuTime },
        .{ .name = "timers at their time: sleeps, poll, epoll, futex, timerfd, setitimer, slack (ring 3)", .func = hrtimers },
        .{ .name = "POSIX timers: one shot, repeating, overruns, SIGEV_NONE, SIGEV_THREAD_ID, CPU-time clocks, deleted while firing, fork, execve, RLIMIT_SIGPENDING, /proc timers (ring 3)", .func = posixTimers },
        .{ .name = "POSIX timers through musl's and glibc's timer_create: SIGEV_SIGNAL and SIGEV_THREAD", .func = posixTimersC, .fxsave = true },
        .{ .name = "the terminal: line editing, Ctrl+D, raw keys, settings, Ctrl+C ends the foreground (ring 3)", .func = terminal },
        .{ .name = "a writable filesystem at /tmp: files, directories, rename, a program run from it (ring 3)", .func = writableFiles },
        .{ .name = "a .NET Native AOT program built for Linux runs (runtime, managed threads, GC)", .func = dotnetHello, .fxsave = true },
        .{ .name = "on every CPU at once: removed kernel mappings leave every TLB", .func = tlbShootdown },
        .{ .name = "on every CPU at once: allocators, locks, wait queues with timeouts, kernel stacks", .func = kernelStress },
        .{ .name = "on every CPU at once: programs run, are preempted, crash and are torn down", .func = parallelPrograms, .fxsave = true },
        .{ .name = "locking model (locks held per CPU, idle wake-up in place, wake timers, unstarted threads)", .func = lockingModel },
        .{ .name = "kernel timers (order, expiry, cancel, sleep)", .func = timers, .fxsave = true },
        .{ .name = "an idle CPU takes interrupts with a request to switch threads left standing", .func = idleWithPreemptRequest },
        .{ .name = "a thread alone on a CPU takes no ticks; a second one brings them back", .func = tickWhenAlone },
        .{ .name = "a CPU that polls and finds work is sent no interrupt for it", .func = wakesWhilePolling },
        .{ .name = "a halted CPU asked to switch threads runs the next with its timer set for running", .func = preemptWhileHalted },
        .{ .name = "a timer fires on the CPU it was armed on, and one cancelled costs no interrupt", .func = timerOnItsCpu },
        .{ .name = "a mutex held across an I/O is handed to the next thread in microseconds", .func = mutexHandOver },
        .{ .name = "poll waiters are woken only by the objects they watch; retired objects outlive their waiters", .func = readinessPerObject },
        .{ .name = "I/O requests: ended with their result, timed out and cancelled; a pipe's bytes handed to the waiting side", .func = ioRequests },
        .{ .name = "exclusive hooks: one told in turn, each told if none wakes a thread, a wake passed on as one goes", .func = readinessExclusive },
        .{ .name = "the network stack starts with no address: loopback only; one set by hand and cleared", .func = networkNoAddress },
        .{ .name = "the network card: an ARP request for the gateway, its reply by interrupt", .func = networkCard },
        .{ .name = "the network stack: the gateway answers a ping (ARP, IPv4, ICMP)", .func = networkPing },
        .{ .name = "DHCP: address, netmask, gateway and name server from QEMU's server (UDP, broadcast)", .func = networkDhcp },
        .{ .name = "DHCP: the lease renewed at T1, from anyone at T2, given up when it runs out, given back; asked for again and again with no answer (short times)", .func = networkDhcpLease },
        .{ .name = "TCP with the host: 300 KiB out and back, a refusal, a connection from the host answered", .func = networkTcp },
        .{ .name = "the network card's driver in a process: killed under a TCP transfer, started again, the transfer whole", .func = networkDriverRestart },
        .{ .name = "TCP SYN cookies: a flood past the half-open limit keeps nothing; a connection opens through a cookie", .func = tcpSynCookies },
        .{ .name = "TCP TIME-WAIT: ended by a new SYN of the same two ends, not an old one; a full table gives up the oldest", .func = tcpTimeWait },
        .{ .name = "TCP to a listener's port just closed, from a port chosen for it: refused, never connected to itself (from that port asked for: to itself)", .func = tcpNoSelfConnect },
        .{ .name = "TCP connections found by a hash of their ends: five in one bucket each get their own, also with one gone from the middle", .func = tcpHashChains },
        .{ .name = "listeners that share a port: which one a connection goes to (a key and ends that are always the same)", .func = tcpSharedPortPick },
        .{ .name = "TCP and UDP from every CPU at once: connections made, used, reset and closed while others carry data; cookies, a timeout, a listener closed with a queue, keepalive, TIME-WAIT; datagrams to sockets coming and going", .func = tcpConcurrency },
        .{ .name = "TCP follows its next hop: a gratuitous ARP, an entry pushed out of the cache, a new gateway; ARP asked again when nothing gets through", .func = tcpNextHop },
        .{ .name = "UDP to a closed port: ICMP port unreachable (never to a broadcast, limited in rate), ECONNREFUSED on a connected socket", .func = networkUdpRefused },
        .{ .name = "sockets: listen, accept, connect, data, poll and epoll, refusals, over loopback and to the host (ring 3)", .func = socketsProgram },
        .{ .name = "sockets over loopback while TCP's thread takes in the loopback queues (ring 3)", .func = socketsTcpPoked },
        .{ .name = "SO_REUSEPORT: listeners sharing a port, connections spread over them, none lost when one closes; a connection shared by three processes (ring 3)", .func = reusePortProgram },
        .{ .name = "UDP longer than a frame: whole over loopback, in fragments to the host and back, put together in any order, dropped on overlap", .func = networkUdpLarge },
        .{ .name = "the card under a flood from the host: frames taken a budget of 64 at a time, its interrupt off and on again, other threads of its CPU in between; a TCP stream whole", .func = networkRxFlood },
        .{ .name = "the card's link down and up: told by interrupt, ARP forgotten, a datagram reported sent and lost, a TCP connection sending again at once and living on, the lease renewed", .func = networkLinkChange },
        .{ .name = "the network as a grant: only what was allowed, for a process and its children; never widened (ring 3)", .func = networkGrant },
        .{ .name = "route netlink: links, addresses and routes dumped; errors; the address and default route taken away and set, sockets following; who may not (ring 3)", .func = netlinkProgram },
        .{ .name = "nl80211: the family by name, the wiphy dump split, interfaces, a scan and its results, errors with extended ack (ring 3)", .func = nl80211Program },
        .{ .name = "packet sockets: an interface beside the stack's through ioctl and route netlink, raw and datagram frames sent and answered; IPv4's raw sockets of protocol 255 and of ICMP (ring 3)", .func = packetProgram },
        .{ .name = "Wi-Fi: WPA2 and WPA3 (SAE) networks joined on the virtual radio pair, keys, data, protected management frames, leaving; another passphrase turned down (ring 3)", .func = wifiJoinProgram },
        .{ .name = "Wi-Fi: wlan0's address from the kernel's DHCP (the AP's server), renewed, left alone when set by hand, given back as wlan0 goes down; eth0's lease untouched (ring 3)", .func = wifiKernelDhcp },

        .{ .name = "the machine's interfaces seen by musl's and glibc's getifaddrs and if_nameindex", .func = interfacesSeen },
        .{ .name = "Unix-domain sockets: pairs, paths and abstract names, datagrams, credentials, epoll (ring 3)", .func = unixSockets },
        .{ .name = "messages in pieces and several at once: sendmsg, recvmsg, sendmmsg, recvmmsg, FIONREAD, recvmmsg's timeout, MSG_TRUNC, IP_PKTINFO (ring 3)", .func = socketMessages },
        .{ .name = "socket timeouts: receives, accept, sends and connect give up after SO_RCVTIMEO and SO_SNDTIMEO (ring 3)", .func = socketTimeouts },
        .{ .name = "SO_LINGER: a reset, a close that waits, one whose time runs out, an end that does not wait (ring 3)", .func = socketLinger },
        .{ .name = "socket options: the keepalive times, a silent peer given up, listen's backlog (ring 3 and the host)", .func = socketOptions },
        .{ .name = "names looked up by musl's and glibc's getaddrinfo, through /etc/resolv.conf and a name server on the loopback address", .func = nameLookup },
        .{ .name = "a web server in Go (net/http) answers the host through a forwarded port", .func = goHttpServer },
        .{ .name = "an ASP.NET Core API on Kestrel answers the host through a forwarded port", .func = aspNetServer },
        .{ .name = "flock waiters are woken by their own file's locks only", .func = flockWakesOwnWaiters },
        .{ .name = "mutex exclusion and hand-off under preemption", .func = mutexes },
        .{ .name = "reader-writer lock: a writer alone under preemption on several CPUs, and spinning as Linux's rwsem does", .func = rwlocks },
        .{ .name = "keyboard readers wait on a queue", .func = keyboardReaders },
        .{ .name = "usb: the xHCI controller, and a boot-protocol keyboard, mouse and tablet", .func = usbInput },
        .{ .name = "process exit status outlives the process; early exit, shared and no waiters", .func = processWaiting },
        .{ .name = "orphaned child is handed to its grandparent", .func = orphanedChild },
        .{ .name = "lifecycle stress (spawn, exit, wait, orphan, failures)", .func = lifecycleStress },
        // Alone: checks the exact interleaving of two threads.
        .{ .name = "scheduler round robin and reaping", .func = schedulerRoundRobin, .alone = true },
        .{ .name = "wake before block", .func = wakeBeforeBlock },
        .{ .name = "a process's run time is asked for while its threads run on other CPUs", .func = runTimeAcrossCpus },
        // Alone: counts one CPU's CR3 loads while two threads take turns on it.
        .{ .name = "kernel thread keeps the loaded address space (no CR3 load)", .func = kernelThreadAddressSpace, .alone = true },
        // Alone: counts one CPU's switches and halts.
        .{ .name = "no idling while a thread is ready; a retired thread never runs", .func = idleOnlyWhenNothingIsReady, .alone = true },
        .{ .name = "syscall handler is replaceable in the test kernel only", .func = syscallHandlerReplaceable },
        .{ .name = "tarfs lookup and normalization", .func = tarfsLookup },
        .{ .name = "tarfs offsets and partial reads", .func = tarfsBoundaries },
        .{ .name = "tarfs malformed archives", .func = tarfsMalformed },
        .{
            .name = "symbolize kernel functions",
            .func = symbolizeKnownFunctions,
        },
        .{
            .name = "backtrace through frame chain",
            .func = backtraceThroughFrames,
        },
        .{ .name = "input devices: the PS/2 keyboard and mouse as event devices, their nodes and /sys (ring 3)", .func = inputDevices },
        .{ .name = "input devices: keys and pointer events the host injects, PS/2 and virtio-input (ring 3)", .func = inputInjected },
        // The last case that uses the NVMe disk: it is failed for good after it.
        .{ .name = "NVMe: a command times out and the reset fails; the controller is given up on, then the driver killed and started again serves the disk", .func = nvmeTimeout },
        .{
            .name = "fw_cfg scenario selection",
            .func = fwCfgScenario,
            .fxsave = true,
        },
        .{ .name = "framebuffer mapped write-combining, the PAT the same on every CPU", .func = framebufferWriteCombining },
        .{ .name = "console: a scroll draws the text from the cells, not from the screen", .func = consoleScrollRedraws },
        .{ .name = "framebuffer: time to fill and to scroll the screen", .func = framebufferDrawTimes },
        .{ .name = "timerfd: once, repeating, absolute, each clock, poll, select, epoll, fork, dup (ring 3)", .func = timerfdProgram },
        .{ .name = "System V shared memory: keys, IDs, attach, detach, removal, permissions (ring 3)", .func = sysvShmProgram },
        .{ .name = "POSIX shared memory in /dev/shm, /proc/cmdline, pid_max and tainted (ring 3)", .func = devShmProgram },
        .{ .name = "DRM: modes, dumb buffers, page flips and their events, master, a panic over the picture, nothing left after a kill (ring 3)", .func = drmDisplay },
        .{ .name = "DRM: atomic commits as a compositor makes them, tested and refused ones changing nothing, blobs, the legacy calls on the same state (ring 3)", .func = drmAtomic },
        .{ .name = "DRM: PRIME, a dumb buffer out as a dma-buf and back in another file, shown (ring 3)", .func = drmPrime },
        .{ .name = "virtio-gpu: two outputs, their modes from EDID, commits shown on each, and outputs the host turns on and resizes (ring 3)", .func = drmVirtioGpu },
        .{ .name = "virgl: a context of the host's renderer for each file, 3D resources drawn by command streams, one file's resources out of another's reach (ring 3)", .func = drmVirgl },
    };

    // A test runs with every CPU taking threads, so its threads and the
    // programs it starts are spread over the machine, unless it is marked
    // `.alone = true` (with the reason, above): then the other CPUs are
    // parked while it runs. They start out parked.
    const irq = helpers.enableInterrupts();
    if (!helpers.setOthersParked(true)) @panic("tests: the other CPUs did not park");
    helpers.restoreInterrupts(irq);

    // A loop over a table, not an unrolled one: each unrolled case would
    // add to this function's stack frame.
    //
    // `.fxsave = true` marks what the `tests_fxsave` scenario runs: the
    // cases where it matters how a thread's x87 and SSE registers are
    // saved (switches, fork, clone, execve, signal frames, threads) and
    // one program of each runtime, which all choose other code on a CPU
    // without AVX. The rest would only repeat the `tests` scenario.
    const Case = struct { name: []const u8, func: *const fn () TestError!void, alone: bool, fxsave: bool };
    const table = comptime blk: {
        var t: [cases.len]Case = undefined;
        for (cases, 0..) |case, i| t[i] = .{ .name = case.name, .func = case.func, .alone = @hasField(@TypeOf(case), "alone") and case.alone, .fxsave = @hasField(@TypeOf(case), "fxsave") and case.fxsave };
        break :blk t;
    };
    var ran: usize = 0;
    var deepest_stack: usize = 0;
    // Only some cases, some times over, when the host asks
    // (`MYOS_TEST_CASES`): to run a case that fails now and then in a loop.
    var filter_buf: [96]u8 = undefined;
    const filter = caseFilter(&filter_buf);
    for (&table) |*case| for (0..filter.repeat) |_| {
        if (expect_fxsave and !case.fxsave) continue;
        if (!caseMatches(filter.part, case.name)) continue;
        ran += 1;
        // A case that hangs panics instead (`watchdog` in `main.zig`): the
        // report says where every CPU was. No case takes a minute.
        const began = root.kernel.clock.nanos();
        root.test_deadline.store(began + WATCHDOG_NS, .monotonic);
        root.kernel.stack_probe.newPath(case.name); // `-Dstack-probe` only
        const ok = runCase(case.func, case.alone);
        root.test_deadline.store(0, .monotonic);
        if (ok) passed += 1 else failed += 1;
        afterCase(case.name, ok, began, &deepest_stack);
    };
    finish(passed, failed, ran);
}

/// What the run says after a case: its result, and how long it took and
/// how deep a stack got if that is worth saying. (Not in `runCases`,
/// whose frame is under every case.)
noinline fn afterCase(name: []const u8, ok: bool, began: u64, deepest_stack: *usize) void {
    serial.puts(if (ok) "[PASS] " else "[FAIL] ");
    serial.puts(name);
    serial.puts("\n");
    // The slow ones say so: what makes a run long (a line of its own,
    // after the result, which the host's patterns match whole).
    const took_ms = (root.kernel.clock.nanos() - began) / std.time.ns_per_ms;
    if (took_ms >= 2000) {
        var line_buf: [48]u8 = undefined;
        serial.puts(std.fmt.bufPrint(&line_buf, "  took {d} ms\n", .{took_ms}) catch "");
    }
    // The cases that took a kernel stack deeper than any before them,
    // once it is deep at all: which one the run's peak is.
    const stack_now = helpers.stackPeak();
    if (stack_now > deepest_stack.*) {
        deepest_stack.* = stack_now;
        if (stack_now >= helpers.STACK_WARN_BYTES / 4 * 3) {
            var line_buf: [64]u8 = undefined;
            serial.puts(std.fmt.bufPrint(&line_buf, "  kernel stack: {d} bytes deep now\n", .{stack_now}) catch "");
        }
    }
}

/// The end of a run: the stacks' report, the summary, QEMU ended with
/// the result.
noinline fn finish(passed: usize, failed_cases: usize, ran: usize) noreturn {
    const failed = failed_cases + reportStackPeaks();

    var summary: [128]u8 = undefined;

    const line = std.fmt.bufPrint(
        &summary,
        "MYOS_TEST_SUMMARY passed={d} failed={d}\n",
        .{ passed, failed },
    ) catch unreachable;

    serial.puts(line);

    if (failed == 0 and passed == ran) {
        serial.puts("MYOS_TEST_PASS\n");
        qemu_exit.exit(0);
    }

    serial.puts("MYOS_TEST_FAIL\n");
    qemu_exit.exit(1);
}
