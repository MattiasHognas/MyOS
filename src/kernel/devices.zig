//! Devices by number: what a device node (`mknod`) opens.
//!
//! A node is a name and a number, as Linux's: character or block, and a
//! device number of a major and a minor. Opening it goes by the number,
//! never by the name, so a node made anywhere (`/dev`, `/tmp`, a disk)
//! opens the same device, and one renamed still does. The numbers are
//! Linux's (`Documentation/admin-guide/devices.txt`): what `stat` gives
//! as `st_rdev` and `mknod` takes, encoded as Linux's `new_encode_dev`.
//!
//! A filesystem keeps a node as it keeps a FIFO: a name and a number
//! (`vfs.Fs.mkfifo`, `vfs.Fs.fifo_at`), the number a special file's word
//! (`Special`). The cache of names keeps it so too.
//!
//! The kernel's own nodes, in `/dev` (`fs/devtmpfs.zig`), are made from
//! `standard` and the block layer's registry (`block/devnode.zig`);
//! `/dev/pts` has the pseudo-terminals' (`fs/devpts.zig`).
//!
//! No kernel dependencies: tested on the host.

const std = @import("std");

/// A character or a block device.
pub const Type = enum { char, block };

/// A node: its type and its device number (`st_rdev`).
pub const Node = struct {
    type: Type,
    rdev: u32,
};

/// The device number of `major` and `minor`, as `stat` gives it and
/// `mknod` takes it (Linux's `new_encode_dev`: the minor's low byte, the
/// major's twelve bits, the minor's next twelve).
pub fn makedev(maj: u32, min: u32) u32 {
    return (min & 0xff) | ((maj & 0xfff) << 8) | ((min & ~@as(u32, 0xff)) << 12);
}

pub fn major(rdev: u32) u32 {
    return (rdev & 0xfff00) >> 8;
}

pub fn minor(rdev: u32) u32 {
    return (rdev & 0xff) | ((rdev >> 12) & 0xfff00);
}

/// A special file's word: what a filesystem keeps for a name that is a
/// FIFO, a socket's name or a device node (`vfs.Fs.fifo_at`,
/// `vfs.Fs.mkfifo`, `vfs.What.fifo`), never 0. A FIFO's is the number of
/// its pipe (`fifo.zig`), a socket's the number of its socket
/// (`unix.zig`) with the highest bit set, a node's its type and device
/// number with the next bit set (and the one after for a block device).
/// Only this type makes and reads them.
pub const Special = struct {
    word: u64,

    const SOCKET: u64 = 1 << 63;
    const DEVICE: u64 = 1 << 62;
    const BLOCK: u64 = 1 << 61;

    pub const Kind = enum { fifo, socket, char, block };

    /// A FIFO's, of the pipe numbered `id` (below 2^61, not 0).
    pub fn fifo(id: u64) Special {
        std.debug.assert(id != 0 and id < BLOCK);
        return .{ .word = id };
    }

    /// A socket's name's, of the socket numbered `id` (below 2^61).
    pub fn socket(id: u64) Special {
        std.debug.assert(id < BLOCK);
        return .{ .word = SOCKET | id };
    }

    /// A device node's.
    pub fn node(n: Node) Special {
        return .{ .word = DEVICE | (if (n.type == .block) BLOCK else 0) | n.rdev };
    }

    pub fn of(w: u64) Special {
        return .{ .word = w };
    }

    pub fn kind(s: Special) Kind {
        if (s.word & SOCKET != 0) return .socket;
        if (s.word & DEVICE == 0) return .fifo;
        return if (s.word & BLOCK != 0) .block else .char;
    }

    /// The device node it is; null for a FIFO's or a socket's.
    pub fn asNode(s: Special) ?Node {
        return switch (s.kind()) {
            .char => .{ .type = .char, .rdev = @truncate(s.word) },
            .block => .{ .type = .block, .rdev = @truncate(s.word) },
            .fifo, .socket => null,
        };
    }
};

/// What a character device is to the kernel.
pub const Driver = enum {
    null,
    zero,
    full,
    random,
    urandom,
    /// The caller's controlling terminal.
    tty,
    /// The console.
    console,
    /// A new pseudo-terminal, its master end.
    ptmx,
    /// A pseudo-terminal's slave end, by its number (`Char.index`).
    pts,
    /// An input device's event device (`input/evdev.zig`), by its number
    /// (`Char.index`).
    input,
    /// A DRM device's node, by its minor (`Char.index`): the primary node
    /// `/dev/dri/card<n>` (`n`), the render node `/dev/dri/renderD128`
    /// (128) (`drm/drm.zig`).
    drm,
    /// A PCI device handed to a process, by its bus, device and function
    /// (`Char.index`): `/dev/bus/pci/<address>` (`pcidev.zig`).
    pcidev,
    /// A node a driver that is a process made for its device, by the
    /// device's number (`Char.index`): `/dev/<name>` (`pcnode.zig`).
    served,
};

/// The major of the pseudo-terminals' slave ends (`UNIX98_PTY_SLAVE_MAJOR`):
/// the minor is the terminal's number.
pub const PTS_MAJOR = 136;

/// The input devices' major (`INPUT_MAJOR`): an event device's minor is
/// 64 and its number, for 32 of them (Linux's `EVDEV_MINOR_BASE`,
/// `EVDEV_MINORS`).
pub const INPUT_MAJOR = 13;
pub const EVENT_MINOR_BASE = 64;
pub const EVENT_MINORS = 32;

/// The permission bits of an event device's node: Linux's devtmpfs gives
/// it 0600, root's (a system's `udev` gives the group `input` 0660 on top,
/// by its rules; the kernel knows no group by name).
pub const EVENT_MODE: u16 = 0o600;
/// The major of DRM's nodes (`DRM_MAJOR`): the minor of a card's primary node
/// is its number.
pub const DRM_MAJOR = 226;

/// The major of the nodes of PCI devices handed to processes: one Linux
/// keeps for local use (`devices.txt`, 240-254), so no number of Linux's
/// means something else here. The minor is the bus, device and function.
pub const PCIDEV_MAJOR = 240;

/// The major of the nodes drivers that are processes serve (`pcnode.zig`,
/// `pcidev_uapi.NODE_MAJOR`): another Linux keeps for local use. The
/// minor is the device's number among those that can be handed out.
pub const SERVED_MAJOR = 241;

/// A character device the kernel has, with its node in `/dev` as Linux's
/// devtmpfs makes it: name, number, permission bits, owned by root.
pub const Standard = struct {
    name: []const u8,
    major: u32,
    minor: u32,
    mode: u16,
    driver: Driver,

    pub fn rdev(s: Standard) u32 {
        return makedev(s.major, s.minor);
    }
};

/// In the order a listing of `/dev` gives them.
pub const standard = [_]Standard{
    .{ .name = "null", .major = 1, .minor = 3, .mode = 0o666, .driver = .null },
    .{ .name = "zero", .major = 1, .minor = 5, .mode = 0o666, .driver = .zero },
    .{ .name = "urandom", .major = 1, .minor = 9, .mode = 0o666, .driver = .urandom },
    .{ .name = "random", .major = 1, .minor = 8, .mode = 0o666, .driver = .random },
    .{ .name = "full", .major = 1, .minor = 7, .mode = 0o666, .driver = .full },
    .{ .name = "ptmx", .major = 5, .minor = 2, .mode = 0o666, .driver = .ptmx },
    .{ .name = "tty", .major = 5, .minor = 0, .mode = 0o666, .driver = .tty },
    .{ .name = "console", .major = 5, .minor = 1, .mode = 0o600, .driver = .console },
};

/// The permission bits Linux's devtmpfs gives a block device's node.
pub const BLOCK_MODE: u16 = 0o600;

/// The symbolic links in `/dev`, to what `/proc` has of the caller.
pub const links = [_]struct { name: []const u8, target: []const u8 }{
    .{ .name = "fd", .target = "/proc/self/fd" },
    .{ .name = "stdin", .target = "/proc/self/fd/0" },
    .{ .name = "stdout", .target = "/proc/self/fd/1" },
    .{ .name = "stderr", .target = "/proc/self/fd/2" },
};

/// A character device found by its number.
pub const Char = struct {
    driver: Driver,
    /// For `.pts`: the pseudo-terminal's number; for `.input`, the event
    /// device's.
    index: u32 = 0,
};

/// The character device of number `rdev`, if the kernel has one by it.
pub fn charOf(rdev: u32) ?Char {
    if (major(rdev) == PTS_MAJOR) return .{ .driver = .pts, .index = minor(rdev) };
    if (major(rdev) == INPUT_MAJOR) {
        const m = minor(rdev);
        if (m >= EVENT_MINOR_BASE and m < EVENT_MINOR_BASE + EVENT_MINORS) return .{ .driver = .input, .index = m - EVENT_MINOR_BASE };
        return null;
    }
    if (major(rdev) == DRM_MAJOR) return .{ .driver = .drm, .index = minor(rdev) };
    if (major(rdev) == PCIDEV_MAJOR) return .{ .driver = .pcidev, .index = minor(rdev) };
    if (major(rdev) == SERVED_MAJOR) return .{ .driver = .served, .index = minor(rdev) };
    for (standard) |s| {
        if (s.rdev() == rdev) return .{ .driver = s.driver };
    }
    return null;
}

/// The standard device of `driver` (not `.pts` nor `.input`).
pub fn standardOf(driver: Driver) *const Standard {
    for (&standard) |*s| {
        if (s.driver == driver) return s;
    }
    unreachable;
}

/// `/dev` as the kernel makes it, in `fs`: a filesystem in memory
/// (`ramfs.RamFs`'s calls) that is empty. The standard character devices,
/// the directories `pts` and `shm`, the links, the display's `dri/card0` (`ENXIO` to
/// open where the firmware's framebuffer is not one DRM drives), and a
/// node for each block device of
/// `blocks` (name and number). All root's.
pub fn fill(fs: anytype, blocks: []const struct { []const u8, u32 }) !void {
    var buf: [64]u8 = undefined;
    for (standard) |s| {
        const path = pathOf(&buf, s.name);
        try fs.mkfifoWith(path, Special.node(.{ .type = .char, .rdev = s.rdev() }).word, s.mode, 0, 0);
    }
    try fs.mkdir("/pts");
    // Where the kernel mounts the filesystem in memory of POSIX shared
    // memory (`shm_open`'s files): root's 0755 below the mount, as no
    // program is to make files in `/dev` itself through it.
    try fs.mkdir("/shm");
    for (links) |l| try fs.symlink(pathOf(&buf, l.name), l.target);
    // The display's node, root's alone as Linux's devtmpfs makes it (udev
    // gives it to a group later there).
    try fs.mkdir("/dri");
    try fs.mkfifoWith("/dri/card0", Special.node(.{ .type = .char, .rdev = makedev(DRM_MAJOR, 0) }).word, 0o600, 0, 0);
    for (blocks) |b| try addBlock(fs, b[0], b[1]);
}

/// The display's render node, `dri/renderD128`, in `fs` as `fill` makes
/// it: root's alone as Linux's devtmpfs makes it (udev gives it to
/// group `render`, 0660, on Debian).
pub fn addRender(fs: anytype) !void {
    try addRenderMinor(fs, 128);
}

/// The render node of minor `minor`, `dri/renderD<minor>`, in `fs` as
/// `addRender` makes it (a GPU's whose driver is a process: `drm/served.zig`).
pub fn addRenderMinor(fs: anytype, render_minor: u32) !void {
    var buf: [32]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "/dri/renderD{d}", .{render_minor}) catch return error.Invalid;
    try fs.mkfifoWith(path, Special.node(.{ .type = .char, .rdev = makedev(DRM_MAJOR, render_minor) }).word, 0o600, 0, 0);
}

/// The node of the block device `name` of number `rdev`, in `fs` as
/// `fill` makes it.
pub fn addBlock(fs: anytype, name: []const u8, rdev: u32) !void {
    var buf: [64]u8 = undefined;
    if (name.len + 1 > buf.len) return error.Invalid;
    const path = pathOf(&buf, name);
    try fs.mkfifoWith(path, Special.node(.{ .type = .block, .rdev = rdev }).word, BLOCK_MODE, 0, 0);
}

/// The node of the PCI device `name` (`0000:00:04.0`) of minor `index`
/// in `/bus/pci` of `fs`, as `fill` makes it, root's 0600, with the
/// directories the first time.
pub fn addPci(fs: anytype, name: []const u8, index: u32) !void {
    fs.mkdir("/bus") catch |e| if (e != error.Exists) return e;
    fs.mkdir("/bus/pci") catch |e| if (e != error.Exists) return e;
    var buf: [48]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "/bus/pci/{s}", .{name}) catch return error.Invalid;
    try fs.mkfifoWith(path, Special.node(.{ .type = .char, .rdev = makedev(PCIDEV_MAJOR, index) }).word, 0o600, 0, 0);
}

/// The node `/<name>` a driver that is a process serves, of minor
/// `index`, in `fs` as `fill` makes it, root's 0600.
pub fn addServed(fs: anytype, name: []const u8, index: u32) !void {
    var buf: [64]u8 = undefined;
    if (name.len + 1 > buf.len) return error.Invalid;
    const path = pathOf(&buf, name);
    try fs.mkfifoWith(path, Special.node(.{ .type = .char, .rdev = makedev(SERVED_MAJOR, index) }).word, 0o600, 0, 0);
}

/// The node of the event device `index` (`/input/event<index>`), in `fs`
/// as `fill` makes it, with the directory `input` the first time.
pub fn addInput(fs: anytype, index: u32) !void {
    fs.mkdir("/input") catch |e| if (e != error.Exists) return e;
    var buf: [32]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "/input/event{d}", .{index}) catch return error.Invalid;
    const rdev = makedev(INPUT_MAJOR, EVENT_MINOR_BASE + index);
    try fs.mkfifoWith(path, Special.node(.{ .type = .char, .rdev = rdev }).word, EVENT_MODE, 0, 0);
}

fn pathOf(buf: *[64]u8, name: []const u8) []const u8 {
    buf[0] = '/';
    @memcpy(buf[1..][0..name.len], name);
    return buf[0 .. name.len + 1];
}
