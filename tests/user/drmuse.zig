//! `/test/drmuse <mode> ...`: a program that uses the DRM render node a
//! driver process serves (`/test/drmdrv`, `kernel/drm/served.zig`) as a
//! GPU's Mesa driver uses one: DRM's own requests the way libdrm makes
//! them, the driver's own, buffers mapped, shared as `dma-buf`s, events
//! read. The in-kernel case (`tests/kernel/drmnode_cases.zig`) starts the
//! driver, and runs this.
//!
//! - `use <minor> <address>`: the node (`/dev/dri/renderD<minor>`) a
//!   character device of DRM's major, root's 0600; `drmGetVersion`'s two
//!   calls name the driver; the node in `/sys` as libdrm's
//!   `drmGetDevice2` reads it (its PCI device at `address`, its IDs);
//!   `GET_CAP`, and what a render node may not, refused; a buffer the
//!   driver makes, filled by its device, mapped and written; named back
//!   by the driver from its handle; exported as a `dma-buf`, which
//!   another program (this one, `import`) imports and maps; its last
//!   handle closed, the driver told and freeing it; an event of the
//!   driver's waking a `poll`, read; sync objects signalled by the
//!   driver's submits (`syncobjs`).
//! - `import <minor> <fd> <id> <sum>`: the `dma-buf` `fd` imported as a
//!   handle, the same buffer to the driver (`id`, the sum of its bytes),
//!   mapped through the node and as the `dma-buf`, the bytes the first
//!   program wrote there.
//! - `pending <minor>`: a buffer made and mapped, exported; a call the
//!   driver never answers, ended with `ENODEV` when the driver is killed,
//!   and so is every request of the file after; the buffer's memory still
//!   there through the mapping and the `dma-buf`; the node opened again,
//!   which waits for the next driver, and used. Before the call, a submit
//!   whose fence the driver never signals, its point waited for by
//!   another process and exported as a sync file: the wait ends when the
//!   driver is killed, its fence signalled with `ENODEV`.
//! - `limited <minor>` (`exec-limited <minor>` runs it by `execve`), under
//!   a profile of `limit gpu 1M`: a 2 MiB buffer the driver makes for it
//!   refused (`ENOMEM`), the driver told it is gone and freeing it; a
//!   256 KiB one given, mapped and written; another 1 MiB past what it
//!   holds refused, and 768 KiB given once the first is closed. Before
//!   them, two buffers asked for in one call, the second past the limit:
//!   neither given, the first's handle taken back.
//! - `barfree <minor>`: a buffer in the device's BAR (its registers)
//!   mapped, the device's answers read through it, exported as a
//!   `dma-buf` (imported again on the file as the handle it has, refused
//!   on another device); its handle closed and its mapping gone, the
//!   `dma-buf` alone holds it (the driver is not told it is gone); taken
//!   back in as a new handle, mapped as the `dma-buf`, and held by
//!   another program (`barheld`); freed by the driver: its handle and
//!   `dma-buf` map it no more, and a touch of either program's mapping
//!   ends it with `SIGBUS`.
//! - `bar <minor>`: the same buffer mapped, and through its `dma-buf` by
//!   another program, while the driver is killed: a call it never
//!   answers ended with `ENODEV`, the node opened again (of the next
//!   driver, which has the device only once the mappings are taken back),
//!   then a touch of either mapping ends its program with `SIGBUS`.
//! - `barheld <minor> <dmabuf> <id> <ready> <go>`: the other program: the
//!   `dma-buf` a file of the buffer's size, a private mapping and one past
//!   its end refused, mapped and the device's answers read through it,
//!   imported on the node as the same buffer to the driver and mapped
//!   there; told by `go`, neither maps it any more and a touch faults.
//! - `syncfile <minor> <fd>`: the sync file `fd` (a point of a timeline
//!   the first program exported) waited for with `poll`, signalled.
//!   which waits for the next driver, and used.
//!
//! Exits with 0, or with the number of the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib;
}
const Sys = lib.Sys;
const abi = @import("abi");
const uapi = @import("drm_uapi");
const R = uapi.IOCTL;
const drv = @import("drmdrv.zig");

const ENOENT = 2;
const ENODEV = 19;
const EINVAL = 22;
const EACCES = 13;

const EIO = 5;
const ENOMEM = 12;
const SY = uapi.SYNCOBJ;

fn expect(ok: bool, n: u64) void {
    if (!ok) {
        lib.print("drmuse: check {d} failed\n", .{n});
        lib.exit(n);
    }
}

fn isErr(r: u64, e: u64) bool {
    return r == @as(u64, @bitCast(-@as(i64, @intCast(e))));
}

fn ioctl(fd: u64, cmd: u32, arg: anytype) u64 {
    return lib.syscall(Sys.ioctl, fd, cmd, @intFromPtr(arg));
}

var path_buf: [32]u8 = undefined;

fn nodePath(minor: u32) [*:0]const u8 {
    return (std.fmt.bufPrintSentinel(&path_buf, "/dev/dri/renderD{d}", .{minor}, 0) catch unreachable).ptr;
}

fn openNode(minor: u32) u64 {
    return lib.syscall(Sys.open, @intFromPtr(nodePath(minor)), abi.O.RDWR | abi.O.CLOEXEC, 0);
}

fn number(arg: [*:0]const u8) u64 {
    return std.fmt.parseInt(u64, std.mem.span(arg), 10) catch lib.exit(102);
}

fn mapShared(fd: u64, len: u64, offset: u64) u64 {
    return lib.syscall6(Sys.mmap, 0, len, abi.PROT.READ | abi.PROT.WRITE, abi.MAP.SHARED, fd, offset);
}

fn pollIn(fd: u64, timeout_ms: i64) i16 {
    var pfd = [_]abi.PollFd{.{ .fd = @intCast(fd), .events = abi.POLL.IN, .revents = 0 }};
    const n = lib.syscall(Sys.poll, @intFromPtr(&pfd), 1, @bitCast(timeout_ms));
    return if (n == 1) pfd[0].revents else 0;
}

fn sumOf(bytes: []const u8) u64 {
    var s: u64 = 0;
    for (bytes) |b| s += b;
    return s;
}

/// The byte the driver's device put at `at` of a buffer made with `fill`.
fn filled(fill: u32, at: usize) u8 {
    return @truncate(fill +% @as(u32, @intCast(at % 4096)));
}

var sys_buf: [256]u8 = undefined;
var sys_path: [128]u8 = undefined;

fn sysPath(comptime fmt: []const u8, args: anytype) [*:0]const u8 {
    return (std.fmt.bufPrintSentinel(&sys_path, fmt, args, 0) catch unreachable).ptr;
}

fn readlinkText(path: [*:0]const u8) []const u8 {
    const n = lib.syscall(Sys.readlink, @intFromPtr(path), @intFromPtr(&sys_buf), sys_buf.len);
    return if (lib.isError(n)) "" else sys_buf[0..n];
}

fn fileText(path: [*:0]const u8) []const u8 {
    const fd = lib.open(path);
    if (lib.isError(fd)) return "";
    defer _ = lib.close(fd);
    const n = lib.read(fd, &sys_buf);
    return if (lib.isError(n)) "" else sys_buf[0..n];
}

/// Whether the directory `dir` lists `name`, as a directory (`d_type` 4)
/// or a link (10).
fn lists(dir: [*:0]const u8, name: []const u8, d_type: u8) bool {
    const fd = lib.syscall(Sys.open, @intFromPtr(dir), abi.O.RDONLY | abi.O.DIRECTORY, 0);
    if (lib.isError(fd)) return false;
    defer _ = lib.close(fd);
    var dents: [1024]u8 align(8) = undefined;
    while (true) {
        const n = lib.syscall(Sys.getdents64, fd, @intFromPtr(&dents), dents.len);
        if (lib.isError(n) or n == 0) return false;
        var at: usize = 0;
        while (at < n) {
            const reclen = std.mem.readInt(u16, dents[at + 16 ..][0..2], .little);
            if (std.mem.eql(u8, std.mem.sliceTo(dents[at + 19 .. at + reclen], 0), name)) return dents[at + 18] == d_type;
            at += reclen;
        }
    }
}

pub fn main() noreturn {
    const args = lib.argv();
    if (args.len < 3) lib.exit(100);
    const mode = std.mem.span(args[1]);
    const minor: u32 = @intCast(number(args[2]));
    if (std.mem.eql(u8, mode, "pending")) pending(minor);
    if (std.mem.eql(u8, mode, "limited")) limited(minor);
    if (std.mem.eql(u8, mode, "bar")) bar(minor);
    if (std.mem.eql(u8, mode, "barfree")) barFree(minor);
    if (std.mem.eql(u8, mode, "barheld") and args.len >= 7) barHeld(minor, number(args[3]), number(args[4]), number(args[5]), number(args[6]));
    if (std.mem.eql(u8, mode, "exec-limited")) {
        // Run again by `execve`, where a profile is applied.
        const list = [_:null]?[*:0]const u8{ args[0], "limited", args[2] };
        _ = lib.syscall(Sys.execve, @intFromPtr(args[0]), @intFromPtr(&list), @intFromPtr(lib.environPointers()));
        lib.exit(103);
    }
    if (std.mem.eql(u8, mode, "syncfile") and args.len >= 4) syncFile(number(args[3]));
    if (std.mem.eql(u8, mode, "import") and args.len >= 6) import(minor, number(args[3]), number(args[4]), number(args[5]));
    if (!std.mem.eql(u8, mode, "use") or args.len < 4) lib.exit(101);
    use(minor, std.mem.span(args[3]));
}

fn use(minor: u32, address: []const u8) noreturn {
    // The node: a character device of DRM's major, as libdrm checks
    // (`drmGetMinorType`), root's 0600.
    var st: [144]u8 align(8) = undefined;
    expect(lib.syscall(Sys.stat, @intFromPtr(nodePath(minor)), @intFromPtr(&st), 0) == 0, 1);
    const mode_bits = std.mem.readInt(u32, st[24..28], .little);
    const rdev = std.mem.readInt(u64, st[40..48], .little);
    expect(mode_bits == 0o20600, 2);
    expect((rdev >> 8) & 0xFFF == 226 and ((rdev & 0xFF) | ((rdev >> 12) & 0xFFF00)) == minor, 3);
    const fd = openNode(minor);
    expect(!lib.isError(fd), 4);

    // `drmGetVersion`: the lengths, then the texts.
    var v: uapi.Version = .{};
    expect(ioctl(fd, R.VERSION, &v) == 0, 5);
    expect(v.name_len == drv.NAME.len and v.desc_len == drv.DESC.len and v.date_len == drv.DATE.len, 6);
    var name: [16]u8 = undefined;
    var desc: [64]u8 = undefined;
    var date: [16]u8 = undefined;
    v = .{ .name_len = name.len, .name = @intFromPtr(&name), .desc_len = desc.len, .desc = @intFromPtr(&desc), .date_len = date.len, .date = @intFromPtr(&date) };
    expect(ioctl(fd, R.VERSION, &v) == 0, 7);
    expect(std.mem.eql(u8, name[0..v.name_len], drv.NAME), 8);
    expect(std.mem.eql(u8, desc[0..v.desc_len], drv.DESC) and std.mem.eql(u8, date[0..v.date_len], drv.DATE), 9);
    expect(v.version_major == drv.VERSION[0] and v.version_minor == drv.VERSION[1] and v.version_patchlevel == drv.VERSION[2], 10);

    // In `/sys`, as `drmGetDevice2` reads it: the node in its PCI
    // device's `drm`, the bus by `device/subsystem`, the slot and the
    // IDs by the device's files.
    var target_buf: [96]u8 = undefined;
    const target = std.fmt.bufPrint(&target_buf, "../../devices/pci0000:00/{s}/drm/renderD{d}", .{ address, minor }) catch unreachable;
    expect(std.mem.eql(u8, readlinkText(sysPath("/sys/dev/char/226:{d}", .{minor})), target), 20);
    expect(std.mem.eql(u8, readlinkText(sysPath("/sys/class/drm/renderD{d}", .{minor})), target), 21);
    expect(std.mem.endsWith(u8, readlinkText(sysPath("/sys/dev/char/226:{d}/device/subsystem", .{minor})), "/bus/pci"), 22);
    expect(std.mem.endsWith(u8, readlinkText(sysPath("/sys/class/drm/renderD{d}/subsystem", .{minor})), "/class/drm"), 23);
    var slot_line: [48]u8 = undefined;
    const want_slot = std.fmt.bufPrint(&slot_line, "PCI_SLOT_NAME={s}\n", .{address}) catch unreachable;
    expect(std.mem.indexOf(u8, fileText(sysPath("/sys/dev/char/226:{d}/device/uevent", .{minor})), want_slot) != null, 24);
    expect(std.mem.eql(u8, fileText(sysPath("/sys/dev/char/226:{d}/device/vendor", .{minor})), "0x1234\n"), 25);
    expect(std.mem.eql(u8, fileText(sysPath("/sys/dev/char/226:{d}/device/device", .{minor})), "0x11e8\n"), 26);
    var dev_line: [16]u8 = undefined;
    expect(std.mem.eql(u8, fileText(sysPath("/sys/class/drm/renderD{d}/dev", .{minor})), std.fmt.bufPrint(&dev_line, "226:{d}\n", .{minor}) catch unreachable), 27);
    var devname: [32]u8 = undefined;
    expect(std.mem.indexOf(u8, fileText(sysPath("/sys/class/drm/renderD{d}/uevent", .{minor})), std.fmt.bufPrint(&devname, "DEVNAME=dri/renderD{d}\n", .{minor}) catch unreachable) != null, 28);
    var render_name: [16]u8 = undefined;
    const rname = std.fmt.bufPrint(&render_name, "renderD{d}", .{minor}) catch unreachable;
    expect(lists("/sys/class/drm", rname, 10), 29);
    expect(lists(sysPath("/sys/dev/char/226:{d}/device/drm", .{minor}), rname, 4), 30);
    expect(lists("/sys/bus/pci/devices", address, 10), 31);

    // DRM's own: a render node's capabilities, and what it may not.
    var cap: uapi.GetCap = .{ .capability = uapi.CAP.PRIME };
    expect(ioctl(fd, R.GET_CAP, &cap) == 0 and cap.value == uapi.PRIME_CAP.IMPORT | uapi.PRIME_CAP.EXPORT, 40);
    cap = .{ .capability = uapi.CAP.DUMB_BUFFER };
    expect(isErr(ioctl(fd, R.GET_CAP, &cap), EINVAL), 41);
    expect(isErr(lib.syscall(Sys.ioctl, fd, R.SET_MASTER, 0), EACCES), 42);
    cap = .{ .capability = uapi.CAP.SYNCOBJ_TIMELINE };
    expect(ioctl(fd, R.GET_CAP, &cap) == 0 and cap.value == 1, 43);
    var gc: uapi.GemClose = .{ .handle = 77 };
    expect(isErr(ioctl(fd, R.GEM_CLOSE, &gc), EINVAL), 44);

    // A buffer the driver makes, filled by its device: mapped by the
    // offset the kernel wrote into the answer, written.
    const size: u64 = 8192;
    var g: drv.GemNew = .{ .size = size, .fill = 0x10 };
    expect(ioctl(fd, drv.GEM_NEW, &g) == 0, 50);
    expect(g.handle != 0 and g.id != 0 and g.offset >= 1 << 32, 51);
    const at = mapShared(fd, size, g.offset);
    expect(!lib.isError(at), 52);
    const bytes: [*]u8 = @ptrFromInt(at);
    for (0..size) |i| expect(bytes[i] == filled(g.fill, i), 53);
    @memset(bytes[4096..8192], 0xA5);
    // Named back by the driver from the handle.
    var info: drv.GemInfo = .{ .handle = g.handle };
    expect(ioctl(fd, drv.GEM_INFO, &info) == 0, 54);
    expect(info.id == g.id and info.offset == g.offset and info.sum == sumOf(bytes[0..size]), 55);
    info = .{ .handle = 999 };
    expect(isErr(ioctl(fd, drv.GEM_INFO, &info), ENOENT), 56);

    // Exported, and imported by another program.
    var ph: uapi.PrimeHandle = .{ .handle = g.handle, .flags = uapi.PRIME_FLAG.RDWR };
    expect(ioctl(fd, R.PRIME_HANDLE_TO_FD, &ph) == 0 and ph.fd >= 0, 60);
    var a: [4][24]u8 = undefined;
    const argv = [_:null]?[*:0]const u8{
        "/test/drmuse",
        "import",
        (std.fmt.bufPrintSentinel(&a[0], "{d}", .{minor}, 0) catch unreachable).ptr,
        (std.fmt.bufPrintSentinel(&a[1], "{d}", .{ph.fd}, 0) catch unreachable).ptr,
        (std.fmt.bufPrintSentinel(&a[2], "{d}", .{g.id}, 0) catch unreachable).ptr,
        (std.fmt.bufPrintSentinel(&a[3], "{d}", .{sumOf(bytes[0..size])}, 0) catch unreachable).ptr,
    };
    const code = lib.runArgs("/test/drmuse", &argv, null);
    if (code != 0) lib.print("drmuse: import failed check {d}\n", .{code});
    expect(code == 0, 61);

    // Its last handle closed (the mapping and the `dma-buf` hold only
    // its memory): the driver told, and freeing it.
    var s0: drv.Stats = .{};
    expect(ioctl(fd, drv.STATS, &s0) == 0, 70);
    gc = .{ .handle = g.handle };
    expect(ioctl(fd, R.GEM_CLOSE, &gc) == 0, 71);
    expect(isErr(ioctl(fd, R.GEM_CLOSE, &gc), EINVAL), 72);
    var s1: drv.Stats = .{};
    expect(ioctl(fd, drv.STATS, &s1) == 0, 73);
    expect(s1.gone == s0.gone + 1 and s1.freed == s0.freed + 1, 74);
    // The memory is still the mapping's and the `dma-buf`'s.
    expect(bytes[0] == filled(0x10, 0) and bytes[4096] == 0xA5, 75);
    expect(lib.close(@intCast(ph.fd)) == 0, 76);
    expect(lib.munmap(at, size) == 0, 77);

    // An event of the driver's, sent a while after the call: it wakes a
    // `poll`, and is read whole.
    expect(pollIn(fd, 0) == 0, 80);
    var ev: drv.Event = .{ .value = 77, .delay_ms = 300 };
    expect(ioctl(fd, drv.EVENT, &ev) == 0, 81);
    expect(pollIn(fd, 0) == 0, 82);
    expect(pollIn(fd, 5000) & abi.POLL.IN != 0, 83);
    var msg: [64]u8 align(8) = undefined;
    expect(lib.syscall(Sys.read, fd, @intFromPtr(&msg), msg.len) == @sizeOf(drv.EventMsg), 84);
    const got = std.mem.bytesAsValue(drv.EventMsg, msg[0..@sizeOf(drv.EventMsg)]);
    expect(got.type == drv.EVENT_TYPE and got.length == @sizeOf(drv.EventMsg) and got.value == 77, 85);
    expect(pollIn(fd, 0) == 0, 86);

    syncobjs(fd, minor);

    // The driver's opens and releases: this file's open, the other
    // program's open and release.
    expect(ioctl(fd, drv.STATS, &s1) == 0, 90);
    expect(s1.opens >= 2 and s1.releases >= 1, 91);
    expect(lib.close(fd) == 0, 92);
    lib.exit(0);
}

fn import(minor: u32, dmabuf: u64, id: u64, sum: u64) noreturn {
    const fd = openNode(minor);
    expect(!lib.isError(fd), 120);
    var ph: uapi.PrimeHandle = .{ .fd = @intCast(dmabuf) };
    expect(ioctl(fd, R.PRIME_FD_TO_HANDLE, &ph) == 0 and ph.handle != 0, 121);
    // The same buffer, to the driver.
    var info: drv.GemInfo = .{ .handle = ph.handle };
    expect(ioctl(fd, drv.GEM_INFO, &info) == 0, 122);
    expect(info.id == id and info.sum == sum and info.offset >= 1 << 32, 123);
    // Mapped through the node, and as the `dma-buf`: what the first
    // program wrote.
    const at = mapShared(fd, 8192, info.offset);
    expect(!lib.isError(at), 124);
    const bytes: [*]const u8 = @ptrFromInt(at);
    expect(bytes[0] == filled(0x10, 0) and bytes[4095] == filled(0x10, 4095) and bytes[4096] == 0xA5, 125);
    const direct = mapShared(dmabuf, 8192, 0);
    expect(!lib.isError(direct), 126);
    expect(@as([*]const u8, @ptrFromInt(direct))[8191] == 0xA5, 127);
    // Imported again: the handle it has.
    var again: uapi.PrimeHandle = .{ .fd = @intCast(dmabuf) };
    expect(ioctl(fd, R.PRIME_FD_TO_HANDLE, &again) == 0 and again.handle == ph.handle, 128);
    var gc: uapi.GemClose = .{ .handle = ph.handle };
    expect(ioctl(fd, R.GEM_CLOSE, &gc) == 0, 129);
    expect(lib.close(fd) == 0, 130);
    lib.exit(0);
}

fn pending(minor: u32) noreturn {
    const fd = openNode(minor);
    expect(!lib.isError(fd), 140);
    var g: drv.GemNew = .{ .size = 4096, .fill = 0x20 };
    expect(ioctl(fd, drv.GEM_NEW, &g) == 0, 141);
    const at = mapShared(fd, 4096, g.offset);
    expect(!lib.isError(at), 142);
    var ph: uapi.PrimeHandle = .{ .handle = g.handle, .flags = uapi.PRIME_FLAG.RDWR };
    expect(ioctl(fd, R.PRIME_HANDLE_TO_FD, &ph) == 0, 143);
    // A submit whose fence the driver never signals: its point out as a
    // sync file, and waited for by another process.
    const tl = newSyncobj(fd, 200);
    var sub: drv.Submit = .{ .syncobj = tl, .point = 1, .flags = drv.SUBMIT_HANG };
    expect(ioctl(fd, drv.SUBMIT, &sub) == 0, 201);
    const sf = exportPoint(fd, tl, 1);
    expect(sf >= 0 and syncStatus(sf) == 0, 202);
    const waiter = lib.syscall(Sys.fork, 0, 0, 0);
    expect(!lib.isError(waiter), 203);
    if (waiter == 0) {
        // Woken when the driver is killed: the fence signalled with
        // `ENODEV`, and every call of the file's on sync objects
        // `ENODEV` from then on.
        expect(waitPoint(fd, tl, 1, 60_000) == 0, 204);
        expect(syncStatus(sf) == -ENODEV, 205);
        expect(isErr(query(fd, tl), ENODEV), 206);
        lib.exit(0);
    }
    // Never answered: ended when the driver is killed.
    expect(isErr(lib.syscall(Sys.ioctl, fd, drv.HOLD, 0), ENODEV), 144);
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, waiter, @intFromPtr(&status), 0, 0, 0, 0);
    const wcode: u64 = if (status & 0x7f == 0) @intCast((status >> 8) & 0xff) else 199;
    expect(wcode == 0, if (wcode != 0) wcode else 207);
    expect(syncStatus(sf) == -ENODEV, 208);
    _ = lib.close(@intCast(sf));
    // Every request of the file after, DRM's own too.
    var v: uapi.Version = .{};
    expect(isErr(ioctl(fd, R.VERSION, &v), ENODEV), 145);
    var info: drv.GemInfo = .{ .handle = g.handle };
    expect(isErr(ioctl(fd, drv.GEM_INFO, &info), ENODEV), 146);
    // The buffer's memory is the kernel's: still there.
    const bytes: [*]const u8 = @ptrFromInt(at);
    expect(bytes[0] == filled(0x20, 0) and bytes[4095] == filled(0x20, 4095), 147);
    const direct = mapShared(@intCast(ph.fd), 4096, 0);
    expect(!lib.isError(direct) and @as([*]const u8, @ptrFromInt(direct))[100] == filled(0x20, 100), 148);
    expect(lib.close(fd) == 0, 149);
    // Opened again: of the next driver, which it waits for.
    const again = openNode(minor);
    expect(!lib.isError(again), 150);
    v = .{};
    expect(ioctl(again, R.VERSION, &v) == 0 and v.name_len == drv.NAME.len, 151);
    g = .{ .size = 4096, .fill = 0x30 };
    expect(ioctl(again, drv.GEM_NEW, &g) == 0, 152);
    const m2 = mapShared(again, 4096, g.offset);
    expect(!lib.isError(m2) and @as([*]const u8, @ptrFromInt(m2))[5] == filled(0x30, 5), 153);
    expect(lib.close(again) == 0, 154);
    lib.exit(0);
}

fn monotonicNs() i64 {
    var ts: [2]i64 = .{ 0, 0 };
    _ = lib.syscall(Sys.clock_gettime, 1, @intFromPtr(&ts), 0);
    return ts[0] * std.time.ns_per_s + ts[1];
}

fn newSyncobj(fd: u64, n: u64) u32 {
    var c: uapi.SyncobjCreate = .{};
    expect(ioctl(fd, R.SYNCOBJ_CREATE, &c) == 0 and c.handle != 0, n);
    return c.handle;
}

fn waitPoint(fd: u64, handle: u32, point: u64, timeout_ms: i64) u64 {
    var h = handle;
    var p = point;
    var w: uapi.SyncobjTimelineWait = .{ .handles = @intFromPtr(&h), .points = @intFromPtr(&p), .count_handles = 1, .timeout_nsec = monotonicNs() + timeout_ms * std.time.ns_per_ms };
    return ioctl(fd, R.SYNCOBJ_TIMELINE_WAIT, &w);
}

fn query(fd: u64, handle: u32) u64 {
    var h = handle;
    var p: u64 = 99;
    var q: uapi.SyncobjTimelineArray = .{ .handles = @intFromPtr(&h), .points = @intFromPtr(&p), .count_handles = 1 };
    const r = ioctl(fd, R.SYNCOBJ_QUERY, &q);
    return if (r != 0) r else p;
}

/// Point `point` of `handle` out as a sync file.
fn exportPoint(fd: u64, handle: u32, point: u64) i32 {
    var h: uapi.SyncobjHandle = .{ .handle = handle, .flags = SY.HANDLE_TO_FD_EXPORT_SYNC_FILE | SY.HANDLE_TO_FD_TIMELINE, .point = point };
    if (ioctl(fd, R.SYNCOBJ_HANDLE_TO_FD, &h) != 0) return -1;
    return h.fd;
}

fn syncStatus(sf: i32) i32 {
    var info: uapi.SyncFileInfo = .{};
    if (ioctl(@intCast(sf), uapi.SYNC_IOC.FILE_INFO, &info) != 0) return 99;
    return info.status;
}

/// Sync objects signalled by the driver's submits: a point of a timeline
/// a wait wakes for, one out as a sync file another program waits for, a
/// fence signalled with an error, a binary object; what is refused.
fn syncobjs(fd: u64, minor: u32) void {
    var s0: drv.Stats = .{};
    expect(ioctl(fd, drv.STATS, &s0) == 0, 160);
    const tl = newSyncobj(fd, 161);
    expect(query(fd, tl) == 0, 162);

    // Point 1, signalled a while after the submit: the wait wakes then.
    var sub: drv.Submit = .{ .syncobj = tl, .point = 1, .delay_ms = 200 };
    expect(ioctl(fd, drv.SUBMIT, &sub) == 0, 163);
    expect(query(fd, tl) == 0, 164);
    expect(waitPoint(fd, tl, 1, 5000) == 0, 165);
    expect(query(fd, tl) == 1, 166);

    // Point 2, out as a sync file not yet signalled, which another
    // program waits for with `poll` (closed by `execve` as Linux makes it:
    // left open for the program).
    sub = .{ .syncobj = tl, .point = 2, .delay_ms = 400 };
    expect(ioctl(fd, drv.SUBMIT, &sub) == 0, 167);
    const sf = exportPoint(fd, tl, 2);
    expect(sf >= 0, 168);
    expect(lib.syscall(Sys.fcntl, @intCast(sf), 1, 0) == 1, 169); // FD_CLOEXEC
    expect(pollIn(@intCast(sf), 0) == 0 and syncStatus(sf) == 0, 170);
    expect(lib.syscall(Sys.fcntl, @intCast(sf), 2, 0) == 0, 171); // F_SETFD 0
    var a: [2][24]u8 = undefined;
    const argv = [_:null]?[*:0]const u8{
        "/test/drmuse",
        "syncfile",
        (std.fmt.bufPrintSentinel(&a[0], "{d}", .{minor}, 0) catch unreachable).ptr,
        (std.fmt.bufPrintSentinel(&a[1], "{d}", .{sf}, 0) catch unreachable).ptr,
    };
    const code = lib.runArgs("/test/drmuse", &argv, null);
    if (code != 0) lib.print("drmuse: syncfile failed check {d}\n", .{code});
    expect(code == 0, 172);
    expect(syncStatus(sf) == 1 and query(fd, tl) == 2, 173);
    _ = lib.close(@intCast(sf));

    // Point 3, its work not done: the wait ends, the sync file says the
    // error, and a submit that waits for it is told it by the kernel.
    sub = .{ .syncobj = tl, .point = 3, .delay_ms = 50, .flags = drv.SUBMIT_FAIL };
    expect(ioctl(fd, drv.SUBMIT, &sub) == 0, 174);
    expect(waitPoint(fd, tl, 3, 5000) == 0, 175);
    const failed = exportPoint(fd, tl, 3);
    expect(failed >= 0 and syncStatus(failed) == -EIO, 176);
    _ = lib.close(@intCast(failed));
    sub = .{ .syncobj = tl, .point = 4, .wait_syncobj = tl, .wait_point = 3 };
    expect(isErr(ioctl(fd, drv.SUBMIT, &sub), EIO), 177);
    // A submit that waits for point 2, reached, goes on.
    sub = .{ .syncobj = tl, .point = 4, .wait_syncobj = tl, .wait_point = 2 };
    expect(ioctl(fd, drv.SUBMIT, &sub) == 0, 178);
    expect(waitPoint(fd, tl, 4, 5000) == 0 and query(fd, tl) == 4, 179);

    // A binary object: its fence replaced by the submit's.
    const bin = newSyncobj(fd, 180);
    sub = .{ .syncobj = bin, .delay_ms = 10 };
    expect(ioctl(fd, drv.SUBMIT, &sub) == 0, 181);
    var h = bin;
    var w: uapi.SyncobjWait = .{ .handles = @intFromPtr(&h), .count_handles = 1, .timeout_nsec = monotonicNs() + 5 * std.time.ns_per_s };
    expect(ioctl(fd, R.SYNCOBJ_WAIT, &w) == 0, 182);

    // Refused: a submit to wait for a handle the file has not (the
    // driver told `ENOENT`), or a point not there (`EINVAL`); one to
    // signal a handle the file has not (`ENOENT` from the kernel, the
    // fence put nowhere, the driver's signal of it refused).
    sub = .{ .syncobj = tl, .point = 5, .wait_syncobj = 999 };
    expect(isErr(ioctl(fd, drv.SUBMIT, &sub), ENOENT), 183);
    sub = .{ .syncobj = tl, .point = 5, .wait_syncobj = tl, .wait_point = 50 };
    expect(isErr(ioctl(fd, drv.SUBMIT, &sub), EINVAL), 184);
    sub = .{ .syncobj = 999 };
    expect(isErr(ioctl(fd, drv.SUBMIT, &sub), ENOENT), 185);

    var s1: drv.Stats = .{};
    expect(ioctl(fd, drv.STATS, &s1) == 0, 186);
    expect(s1.submits == s0.submits + 6 and s1.signalled == s0.signalled + 5 and s1.refused == s0.refused + 1, 187);
    for ([_]u32{ tl, bin }) |one| {
        var d: uapi.SyncobjDestroy = .{ .handle = one };
        expect(ioctl(fd, R.SYNCOBJ_DESTROY, &d) == 0, 188);
    }
}

fn syncFile(sf: u64) noreturn {
    expect(pollIn(sf, 5000) & abi.POLL.IN != 0, 190);
    expect(syncStatus(@intCast(sf)) == 1, 191);
    lib.exit(0);
}

/// Under a profile of `limit gpu 1M`: the buffers the driver makes for it
/// charged to it.
fn limited(minor: u32) noreturn {
    const fd = openNode(minor);
    expect(!lib.isError(fd), 1);
    var s0: drv.Stats = .{};
    expect(ioctl(fd, drv.STATS, &s0) == 0, 2);
    // Two buffers in one answer, the second past it: neither given, the
    // first's handle taken back, the driver told both are gone; then all
    // of the limit is there for one buffer.
    var pair: drv.GemPair = .{ .size = .{ 256 << 10, 2 << 20 } };
    expect(isErr(ioctl(fd, drv.GEM_PAIR, &pair), ENOMEM), 15);
    var sp: drv.Stats = .{};
    expect(ioctl(fd, drv.STATS, &sp) == 0, 16);
    expect(sp.buffers == s0.buffers + 2 and sp.gone == s0.gone + 2 and sp.freed == s0.freed + 2, 17);
    var whole: drv.GemNew = .{ .size = 1 << 20, .fill = drv.NO_FILL };
    expect(ioctl(fd, drv.GEM_NEW, &whole) == 0, 18);
    var wc: uapi.GemClose = .{ .handle = whole.handle };
    expect(ioctl(fd, R.GEM_CLOSE, &wc) == 0, 19);
    expect(ioctl(fd, drv.STATS, &s0) == 0, 2);
    // 2 MiB: past it, refused; the driver's buffer gone with it.
    var big: drv.GemNew = .{ .size = 2 << 20, .fill = drv.NO_FILL };
    expect(isErr(ioctl(fd, drv.GEM_NEW, &big), ENOMEM), 3);
    var s1: drv.Stats = .{};
    expect(ioctl(fd, drv.STATS, &s1) == 0, 4);
    expect(s1.buffers == s0.buffers + 1 and s1.gone == s0.gone + 1 and s1.freed == s0.freed + 1, 5);
    // 256 KiB: within it, given, mapped and written.
    var small: drv.GemNew = .{ .size = 256 << 10, .fill = drv.NO_FILL };
    expect(ioctl(fd, drv.GEM_NEW, &small) == 0, 6);
    expect(small.handle != 0, 7);
    const at = mapShared(fd, small.size, small.offset);
    expect(!lib.isError(at), 8);
    const bytes: [*]u8 = @ptrFromInt(at);
    expect(bytes[0] == 0 and bytes[small.size - 1] == 0, 9);
    bytes[small.size - 1] = 0x5A;
    // 256 KiB held: another 1 MiB is past it.
    var more: drv.GemNew = .{ .size = 1 << 20, .fill = drv.NO_FILL };
    expect(isErr(ioctl(fd, drv.GEM_NEW, &more), ENOMEM), 10);
    // Its handle closed: the charge let go of, and 768 KiB given.
    expect(lib.munmap(at, small.size) == 0, 11);
    var gc: uapi.GemClose = .{ .handle = small.handle };
    expect(ioctl(fd, R.GEM_CLOSE, &gc) == 0, 12);
    var back: drv.GemNew = .{ .size = 768 << 10, .fill = drv.NO_FILL };
    expect(ioctl(fd, drv.GEM_NEW, &back) == 0, 13);
    expect(lib.close(fd) == 0, 14);
    lib.exit(0);
}

/// The edu device's registers, as a buffer in its BAR gives them: its
/// identification, and a word it gives back inverted.
const EDU_IDENT: u32 = 0x010000ED;
const R_LIVENESS = 4;

/// The device's answers read through a mapping of its registers `at`:
/// its identification, and a word written given back inverted.
fn answers(at: u64, word: u32) bool {
    const regs: [*]volatile u32 = @ptrFromInt(at);
    if (regs[0] != EDU_IDENT) return false;
    regs[R_LIVENESS / 4] = word;
    asm volatile ("mfence" ::: .{ .memory = true });
    return regs[R_LIVENESS / 4] == ~word;
}

/// A buffer the driver makes in its device's BAR, mapped: written, and
/// what the device answers read back; exported as a `dma-buf`. Its
/// handle, mapping and `dma-buf`.
fn barBuffer(fd: u64) struct { handle: u32, id: u64, at: u64, offset: u64, dmabuf: u64 } {
    var g: drv.GemBar = .{ .at = 0, .size = 4096 };
    expect(ioctl(fd, drv.GEM_BAR, &g) == 0, 220);
    expect(g.handle != 0 and g.id != 0, 221);
    const at = mapShared(fd, 4096, g.offset);
    expect(!lib.isError(at), 222);
    expect(answers(at, 0x1234_5678), 223);
    // A flag PRIME has not: refused; then its `dma-buf`.
    var ph: uapi.PrimeHandle = .{ .handle = g.handle, .flags = 0x4 };
    expect(isErr(ioctl(fd, R.PRIME_HANDLE_TO_FD, &ph), EINVAL), 224);
    ph = .{ .handle = g.handle, .flags = uapi.PRIME_FLAG.RDWR };
    expect(ioctl(fd, R.PRIME_HANDLE_TO_FD, &ph) == 0 and ph.fd >= 0, 225);
    // Imported again on the same file: the handle it has.
    var back: uapi.PrimeHandle = .{ .fd = ph.fd };
    expect(ioctl(fd, R.PRIME_FD_TO_HANDLE, &back) == 0 and back.handle == g.handle, 226);
    // Another device cannot reach the BAR: refused there (where the
    // machine has one, and a file of it may import at all).
    const card = lib.syscall(Sys.open, @intFromPtr("/dev/dri/card0"), abi.O.RDWR | abi.O.CLOEXEC, 0);
    if (!lib.isError(card)) {
        var other: uapi.PrimeHandle = .{ .fd = ph.fd };
        const r = ioctl(card, R.PRIME_FD_TO_HANDLE, &other);
        expect(isErr(r, EINVAL) or isErr(r, EACCES), 227);
        _ = lib.close(card);
    }
    return .{ .handle = g.handle, .id = g.id, .at = at, .offset = g.offset, .dmabuf = @intCast(ph.fd) };
}

/// A touch of the buffer's mapping that must fault (`SIGBUS`): the
/// program ends here, or with `check` if it does not.
fn touchGone(at: u64, check: u64) noreturn {
    const regs: [*]volatile u32 = @ptrFromInt(at);
    regs[R_LIVENESS / 4] = 0x5555_aaaa;
    _ = regs[0];
    lib.exit(check);
}

/// A second program on the buffer's `dma-buf` (`barheld`), and the pipe
/// that tells it to touch the buffer.
const Holder = struct { pid: u64, go: u64 };

/// `/test/drmuse barheld` started on the `dma-buf`, the descriptor
/// passed down: back once it has mapped and imported it.
fn startHolder(minor: u32, dmabuf: u64, id: u64) Holder {
    var ready: [2]i32 = undefined;
    var go: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&ready), 0, 0) == 0 and lib.syscall(Sys.pipe2, @intFromPtr(&go), 0, 0) == 0, 270);
    var a: [5][24]u8 = undefined;
    const argv = [_:null]?[*:0]const u8{
        "/test/drmuse",
        "barheld",
        (std.fmt.bufPrintSentinel(&a[0], "{d}", .{minor}, 0) catch unreachable).ptr,
        (std.fmt.bufPrintSentinel(&a[1], "{d}", .{dmabuf}, 0) catch unreachable).ptr,
        (std.fmt.bufPrintSentinel(&a[2], "{d}", .{id}, 0) catch unreachable).ptr,
        (std.fmt.bufPrintSentinel(&a[3], "{d}", .{ready[1]}, 0) catch unreachable).ptr,
        (std.fmt.bufPrintSentinel(&a[4], "{d}", .{go[0]}, 0) catch unreachable).ptr,
    };
    const pid = lib.syscall(Sys.fork, 0, 0, 0);
    expect(!lib.isError(pid), 271);
    if (pid == 0) {
        _ = lib.syscall(Sys.execve, @intFromPtr(argv[0].?), @intFromPtr(&argv), @intFromPtr(lib.environPointers()));
        lib.exit(272);
    }
    _ = lib.close(@intCast(ready[1]));
    _ = lib.close(@intCast(go[0]));
    var byte: [1]u8 = undefined;
    if (lib.read(@intCast(ready[0]), &byte) != 1) {
        holderEnded(pid, 273);
        lib.exit(273);
    }
    _ = lib.close(@intCast(ready[0]));
    return .{ .pid = pid, .go = @intCast(go[1]) };
}

/// The holder waited for: killed by `SIGBUS`, or this program ends with
/// its check (or `check`).
fn holderEnded(pid: u64, check: u64) void {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
    if (status & 0x7f == 7) return;
    const code: u64 = if (status & 0x7f == 0) @intCast((status >> 8) & 0xff) else 0;
    lib.print("drmuse: barheld ended with status {d}\n", .{status});
    lib.exit(if (code != 0) code else check);
}

/// The holder told to touch the buffer, which must kill it (`SIGBUS`).
fn holderTouches(h: Holder, check: u64) void {
    expect(lib.syscall(Sys.write, h.go, @intFromPtr("g"), 1) == 1, check);
    holderEnded(h.pid, check);
}

/// `barheld <minor> <dmabuf> <id> <ready> <go>`: the `dma-buf` of a
/// buffer in the device's BAR, of another program's: a file of its size;
/// a private mapping and one past its end refused; mapped, the device's
/// answers read through it; imported on the node, the same buffer to the
/// driver, mapped there too. Then told (`go`, once the driver has let the
/// buffer go): neither maps it any more, and a touch of the `dma-buf`'s
/// mapping ends the program with `SIGBUS`.
fn barHeld(minor: u32, dmabuf: u64, id: u64, ready: u64, go: u64) noreturn {
    expect(lib.syscall(Sys.lseek, dmabuf, 0, abi.SEEK.END) == 4096, 250);
    const private = lib.syscall6(Sys.mmap, 0, 4096, abi.PROT.READ, abi.MAP.PRIVATE, dmabuf, 0);
    expect(isErr(private, EINVAL), 251);
    expect(isErr(mapShared(dmabuf, 8192, 0), EINVAL), 252);
    const direct = mapShared(dmabuf, 4096, 0);
    expect(!lib.isError(direct), 253);
    expect(answers(direct, 0x0f0f_1234), 254);
    const fd = openNode(minor);
    expect(!lib.isError(fd), 255);
    var ph: uapi.PrimeHandle = .{ .fd = @intCast(dmabuf) };
    expect(ioctl(fd, R.PRIME_FD_TO_HANDLE, &ph) == 0 and ph.handle != 0, 256);
    var info: drv.GemInfo = .{ .handle = ph.handle };
    expect(ioctl(fd, drv.GEM_INFO, &info) == 0 and info.id == id, 257);
    const at = mapShared(fd, 4096, info.offset);
    expect(!lib.isError(at), 258);
    expect(answers(at, 0x7777_0001), 259);
    var byte: [1]u8 = .{'r'};
    expect(lib.syscall(Sys.write, ready, @intFromPtr(&byte), 1) == 1, 260);
    expect(lib.read(go, &byte) == 1, 261);
    expect(isErr(mapShared(dmabuf, 4096, 0), ENODEV), 262);
    expect(isErr(mapShared(fd, 4096, info.offset), ENODEV), 263);
    touchGone(direct, 264);
}

/// `bar <minor>`: a buffer in the device's BAR, mapped and used, its
/// `dma-buf` held and mapped by another program; a call the driver never
/// answers, ended with `ENODEV` when it is killed; the node opened again,
/// which waits for the next driver (the device is not claimed again
/// before every mapping is taken back); then a touch of the other
/// program's mapping and of this one's, which must end each with
/// `SIGBUS`.
fn bar(minor: u32) noreturn {
    const fd = openNode(minor);
    expect(!lib.isError(fd), 230);
    const b = barBuffer(fd);
    const h = startHolder(minor, b.dmabuf, b.id);
    expect(isErr(lib.syscall(Sys.ioctl, fd, drv.HOLD, 0), ENODEV), 231);
    const again = openNode(minor);
    expect(!lib.isError(again), 232);
    holderTouches(h, 235);
    // Its handle maps it no more, nor its `dma-buf`.
    expect(isErr(mapShared(fd, 4096, b.offset), ENODEV), 233);
    expect(isErr(mapShared(b.dmabuf, 4096, 0), ENODEV), 236);
    touchGone(b.at, 234);
}

/// `barfree <minor>`: a buffer in the device's BAR, mapped and exported;
/// its handle closed and its mapping gone, the `dma-buf` alone holds it
/// (the driver is not told it is gone), and taken back in as a new
/// handle on it; mapped as the `dma-buf` here and by another program;
/// then freed by the driver (asked with `BAR_FREE`): a touch of the
/// other program's mapping and then of this one's must end each with
/// `SIGBUS`.
fn barFree(minor: u32) noreturn {
    const fd = openNode(minor);
    expect(!lib.isError(fd), 240);
    const b = barBuffer(fd);
    var s0: drv.Stats = .{};
    expect(ioctl(fd, drv.STATS, &s0) == 0, 245);
    var gc: uapi.GemClose = .{ .handle = b.handle };
    expect(ioctl(fd, R.GEM_CLOSE, &gc) == 0, 246);
    expect(lib.munmap(b.at, 4096) == 0, 247);
    var s1: drv.Stats = .{};
    expect(ioctl(fd, drv.STATS, &s1) == 0 and s1.gone == s0.gone, 248);
    var ph: uapi.PrimeHandle = .{ .fd = @intCast(b.dmabuf) };
    expect(ioctl(fd, R.PRIME_FD_TO_HANDLE, &ph) == 0 and ph.handle != 0, 249);
    var info: drv.GemInfo = .{ .handle = ph.handle };
    expect(ioctl(fd, drv.GEM_INFO, &info) == 0 and info.id == b.id, 280);
    const at = mapShared(b.dmabuf, 4096, 0);
    expect(!lib.isError(at) and answers(at, 0x2468_ace0), 281);
    const h = startHolder(minor, b.dmabuf, b.id);
    var id = b.id;
    expect(ioctl(fd, drv.BAR_FREE, &id) == 0, 241);
    holderTouches(h, 282);
    // Its handle stays the file's, and maps no more; nor its `dma-buf`.
    info = .{ .handle = ph.handle };
    expect(isErr(ioctl(fd, drv.GEM_INFO, &info), ENOENT), 242);
    expect(isErr(mapShared(b.dmabuf, 4096, 0), ENODEV), 244);
    touchGone(at, 243);
}
