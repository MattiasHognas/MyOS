//! `myos-install`: MyOS installed onto a disk, from the system the ISO
//! started, so that the machine then starts from the disk, without the
//! ISO, at MyOS's prompt.
//!
//!   myos-install                          asks which disk, and to confirm
//!   myos-install --list                   the disks, and what is on them
//!   myos-install --disk NAME --yes-erase  without a question (for tests)
//!   myos-install ... --root-password-file FILE
//!                                         root's password from FILE
//!
//! The whole disk is taken: a GPT with the partitions of
//! `app/disk_layout.zig` (Limine's for the BIOS and for UEFI, the image
//! twice, the state), Limine's stages, the kernel and its archive of
//! drivers on the EFI system partition with a `limine.conf` that names
//! the partitions by their unique GUIDs (`root=PARTUUID=`), in two
//! entries: the system, and MyOS alone with no userland laid over the
//! image (`userland=none`), the system's image on `root-a`, and an empty
//! myfs volume as the state. What is written is the machine's own: the
//! image the ISO started with (`/dev/boot-image`), its kernel
//! (`/dev/boot-kernel`) and archive (`/dev/boot-initrd`), the kernel's
//! block devices of what the boot loader brought (`block/bootfiles.zig`),
//! and Limine's files the image carries in `/usr/lib/myos/boot`. The
//! filesystems are made with the code the host's tools make them with
//! (`tools/mkfat`, `tools/mkfs-myfs`) and the GPT with the kernel's own.
//!
//! Kept from the wrong disk: only whole disks that can be written are
//! offered (no partition, nothing read-only), never one by default; a
//! disk the system uses (a volume open on it or on a partition of it:
//! the kernel says `EBUSY` when it is opened for writing) or one too small
//! is refused; what is on the chosen disk is shown, and nothing is written
//! before its name is typed again. Without a terminal to ask at, the disk
//! and the word `--yes-erase` must both be given.
//!
//! Root's password on the installed system is asked for, typed twice
//! with the echo off (as Debian's installer asks for it), once the disk is
//! confirmed and before anything is written, or read from the first line
//! of the file `--root-password-file` names. Its hash (yescrypt, as
//! Debian's `passwd` makes it) goes into the state's `/etc/shadow`, with
//! the lines this system's has for its other accounts. With none (nothing
//! typed, or no terminal and no file) the installed system has none, and
//! its console's `login` has one chosen at the first login.
//!
//! What was written is read back where that is cheap: the table with the
//! kernel's parser, the image against the SHA-256 of what was copied and
//! opened with the kernel's EROFS reader (its superblock's checksum, its
//! root), the state opened with myfs's own code. What makes the disk
//! start comes after that: the boot code an earlier system left in block
//! 0 and its EFI system partition's boot sector are cleared first, and
//! the EFI system partition and Limine's stages for the BIOS are written
//! last, so a disk an install stopped on half way starts nothing.
//!
//! Exit status: 0 installed (or listed), 1 failed (said why; a disk half
//! written is to be installed again), 2 wrong arguments, 3 stopped before
//! anything was written.

const std = @import("std");
const linux = std.os.linux;
const u = @import("util");
const block = @import("block");
const gpt = block.gpt;
const layout = @import("disk_layout");
const image_file = @import("image_file");
const mkfs_myfs = @import("mkfs_myfs");
const myfs = @import("myfs");
const mkfat = @import("mkfat");
const erofs = @import("erofs");
const pw = @import("pwhash");
const accounts = @import("accounts");

const NAME = "myos-install";
const BOOT_DIR = "/usr/lib/myos/boot";

const BLKGETSIZE64: u32 = 0x8008_1272;
const BLKSSZGET: u32 = 0x1268;
const BLKROGET: u32 = 0x125e;

const gpa = std.heap.page_allocator;

fn say(comptime fmt: []const u8, args: anytype) void {
    u.print(1, fmt ++ "\n", args);
}

fn fail(comptime fmt: []const u8, args: anytype) u8 {
    u.print(2, NAME ++ ": " ++ fmt ++ "\n", args);
    return 1;
}

// The disks.

/// A block device of `/dev`, as it is offered.
const Disk = struct {
    name: [32]u8 = undefined,
    name_len: usize = 0,
    bytes: u64 = 0,
    block_size: u32 = 512,
    model: [48]u8 = undefined,
    model_len: usize = 0,
    read_only: bool = false,
    partition: bool = false,
    /// Opened for writing: `EBUSY` (the system uses it) or another error.
    busy: bool = false,
    denied: bool = false,

    fn nameText(d: *const Disk) []const u8 {
        return d.name[0..d.name_len];
    }

    fn modelText(d: *const Disk) []const u8 {
        return d.model[0..d.model_len];
    }

    fn tooSmall(d: *const Disk) bool {
        return d.bytes < layout.MIN_BYTES;
    }

    /// Why it cannot be installed onto, or null.
    fn refusal(d: *const Disk) ?[]const u8 {
        if (d.read_only) return "read-only";
        if (d.partition) return "a partition, not a disk";
        if (d.busy) return "in use by the running system";
        if (d.denied) return "cannot be written (only user 0 may)";
        if (d.tooSmall()) return "too small";
        return null;
    }
};

const MAX_DISKS = 32;
var disks: [MAX_DISKS]Disk = undefined;
var disk_count: usize = 0;

/// Every block device of `/dev`, with what it is.
fn findDisks() bool {
    disk_count = 0;
    const dir = u.open("/dev", u.O.RDONLY | u.O.DIRECTORY | u.O.CLOEXEC, 0);
    if (u.isErr(dir)) {
        u.complain(NAME, "/dev", dir);
        return false;
    }
    defer u.close(dir);
    var buf: [4096]u8 align(8) = undefined;
    while (true) {
        const n = u.sys3(.getdents64, dir, @intFromPtr(&buf), buf.len);
        if (u.isErr(n) or n == 0) break;
        var at: usize = 0;
        while (at < n) {
            const reclen = std.mem.readInt(u16, buf[at + 16 ..][0..2], .little);
            const dtype = buf[at + 18];
            const name = std.mem.sliceTo(buf[at + 19 .. at + reclen], 0);
            at += reclen;
            if (dtype != linux.DT.BLK or name.len > 32 or disk_count == MAX_DISKS) continue;
            const d = &disks[disk_count];
            d.* = .{};
            @memcpy(d.name[0..name.len], name);
            d.name_len = name.len;
            disk_count += 1;
        }
    }
    var names: [MAX_DISKS][]const u8 = undefined;
    for (disks[0..disk_count], 0..) |*d, i| names[i] = d.nameText();
    for (disks[0..disk_count]) |*d| {
        d.partition = layout.isPartition(d.nameText(), names[0..disk_count]);
        describe(d);
    }
    return true;
}

/// What the kernel says of `d`: its size, block, whether it can be
/// written, its model, and whether it may be opened for writing now.
fn describe(d: *Disk) void {
    var path_buf: [64]u8 = undefined;
    const path = u.bufZ(&path_buf, "/dev/{s}", .{d.nameText()}) catch return;
    const fd = u.open(path, u.O.RDONLY | u.O.CLOEXEC, 0);
    if (u.isErr(fd)) {
        d.read_only = true;
        return;
    }
    var size: u64 = 0;
    if (!u.isErr(u.sys3(.ioctl, fd, BLKGETSIZE64, @intFromPtr(&size)))) d.bytes = size;
    var bs: u32 = 512;
    if (!u.isErr(u.sys3(.ioctl, fd, BLKSSZGET, @intFromPtr(&bs)))) d.block_size = bs;
    var ro: i32 = 0;
    if (!u.isErr(u.sys3(.ioctl, fd, BLKROGET, @intFromPtr(&ro)))) d.read_only = ro != 0;
    u.close(fd);
    // Its model, as Linux tells it (`/sys/block/<disk>/device/model`).
    var model_path: [96]u8 = undefined;
    if (u.bufZ(&model_path, "/sys/block/{s}/device/model", .{d.nameText()})) |mp| {
        const mfd = u.open(mp, u.O.RDONLY | u.O.CLOEXEC, 0);
        if (!u.isErr(mfd)) {
            const got = u.read(mfd, &d.model);
            if (!u.isErr(got)) d.model_len = std.mem.trimEnd(u8, d.model[0..got], "\n ").len;
            u.close(mfd);
        }
    } else |_| {}
    if (d.read_only or d.partition) return;
    // Whether it may be written: the kernel refuses a disk it uses.
    const w = u.open(path, u.O.RDWR | u.O.CLOEXEC, 0);
    if (u.isErr(w)) {
        if (u.errnoOf(w) == 16) d.busy = true else d.denied = true; // EBUSY
        return;
    }
    u.close(w);
}

/// The disk named `name` among those found, or null.
fn diskNamed(name: []const u8) ?*Disk {
    for (disks[0..disk_count]) |*d| {
        if (u.eql(d.nameText(), name)) return d;
    }
    return null;
}

/// The whole disks, one a line, with what is on each.
fn listDisks() usize {
    var offered: usize = 0;
    var any = false;
    for (disks[0..disk_count]) |*d| {
        if (d.read_only or d.partition) continue;
        any = true;
        var size: [32]u8 = undefined;
        const why = d.refusal();
        say("  {s}  {s}  {s}{s}{s}", .{
            d.nameText(),
            layout.sizeText(&size, d.bytes),
            if (d.model_len == 0) "(no model given)" else d.modelText(),
            if (why != null) "  -- " else "",
            why orelse "",
        });
        showPartitions(d);
        if (why == null) offered += 1;
    }
    if (!any) say("  (no disk: MyOS has a driver for NVMe disks only)", .{});
    return offered;
}

/// The partitions on `d` and their labels, read with the kernel's parser.
fn showPartitions(d: *const Disk) void {
    var path_buf: [64]u8 = undefined;
    const path = u.bufZ(&path_buf, "/dev/{s}", .{d.nameText()}) catch return;
    const fd = u.open(path, u.O.RDONLY | u.O.CLOEXEC, 0);
    if (u.isErr(fd)) return;
    defer u.close(fd);
    var f: image_file.File = .{ .fd = @intCast(fd), .block_size = d.block_size, .offset = 0 };
    const dev = f.device(d.bytes / d.block_size, false);
    const t = gpa.create(gpt.Table) catch return;
    defer gpa.destroy(t);
    const scratch = gpa.alloc(u8, d.block_size) catch return;
    defer gpa.free(scratch);
    gpt.parse(&dev, scratch, t) catch |e| {
        switch (e) {
            error.NotGpt => say("      no GPT partition table (empty, or partitioned otherwise)", .{}),
            else => say("      a GPT that cannot be read ({s})", .{@errorName(e)}),
        }
        return;
    };
    if (t.count == 0) say("      a GPT with no partitions", .{});
    for (t.slice()) |*p| {
        var size: [32]u8 = undefined;
        var label: [gpt.MAX_NAME]u8 = undefined;
        say("      partition {d}: {s}  \"{s}\"", .{ p.index + 1, layout.sizeText(&size, p.blocks() * d.block_size), printable(p.name(), &label) });
    }
}

/// `text` (read from a disk) with what is not printable ASCII made '?'.
fn printable(text: []const u8, buf: *[gpt.MAX_NAME]u8) []const u8 {
    const n = @min(text.len, buf.len);
    for (text[0..n], buf[0..n]) |c, *o| o.* = if (c >= 0x20 and c < 0x7F) c else '?';
    return buf[0..n];
}

/// A line typed at the terminal, without its end; null at the end of input.
fn ask(comptime question: []const u8, args: anytype, buf: []u8) ?[]const u8 {
    u.print(1, question, args);
    var len: usize = 0;
    while (len < buf.len) {
        const n = u.read(0, buf[len .. len + 1]);
        if (u.isErr(n) or n == 0) return if (len == 0) null else buf[0..len];
        if (buf[len] == '\n') return std.mem.trimEnd(u8, buf[0..len], "\r ");
        len += 1;
    }
    return buf[0..len];
}

// The program.

pub fn main(init: std.process.Init.Minimal) u8 {
    const argv = init.args.vector;
    var list = false;
    var yes = false;
    var named: ?[]const u8 = null;
    var password_file: ?[*:0]const u8 = null;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const a = u.span(argv[i]);
        if (u.eql(a, "--list")) {
            list = true;
        } else if (u.eql(a, "--yes-erase")) {
            yes = true;
        } else if (u.eql(a, "--disk") and i + 1 < argv.len) {
            i += 1;
            named = u.span(argv[i]);
        } else if (u.eql(a, "--root-password-file") and i + 1 < argv.len) {
            i += 1;
            password_file = argv[i];
        } else return usage();
    }
    if (yes and named == null) return usage();
    if (list and (yes or named != null or password_file != null)) return usage();

    if (!findDisks()) return 1;
    if (list) {
        say("Disks:", .{});
        _ = listDisks();
        return 0;
    }

    say("MyOS is installed onto a whole disk: everything on it is erased.", .{});
    say("Disks:", .{});
    const offered = listDisks();

    var line: [64]u8 = undefined;
    const name = named orelse blk: {
        if (offered == 0) {
            u.print(2, NAME ++ ": no disk to install onto (at least {s}, writable, not in use)\n", .{sizeOf(layout.MIN_BYTES)});
            return 3;
        }
        break :blk ask("Which disk? Type its name (nothing stops): ", .{}, &line) orelse return stopped();
    };
    if (name.len == 0) return stopped();
    const d = diskNamed(name) orelse {
        u.print(2, NAME ++ ": {s}: no such disk\n", .{name});
        return 3;
    };
    if (d.refusal()) |why| {
        if (u.eql(why, "too small")) {
            u.print(2, NAME ++ ": {s}: {s} is too small: MyOS needs at least {s}\n", .{ d.nameText(), sizeOf(d.bytes), sizeOf(layout.MIN_BYTES) });
        } else u.print(2, NAME ++ ": {s}: {s}\n", .{ d.nameText(), why });
        return 3;
    }
    const plan = layout.plan(d.block_size, d.bytes / d.block_size) catch |e| {
        u.print(2, NAME ++ ": {s}: {s}\n", .{ d.nameText(), @errorName(e) });
        return 3;
    };

    var sources: Sources = .{};
    if (!sources.open()) return 1;
    defer sources.close();

    if (!yes) {
        say("", .{});
        say("{s} ({s}, {s}) holds:", .{ d.nameText(), if (d.model_len == 0) "no model given" else d.modelText(), sizeOf(d.bytes) });
        showPartitions(d);
        var again: [64]u8 = undefined;
        const typed = ask("All of it is erased. Type the disk's name, {s}, to install MyOS onto it (anything else stops): ", .{d.nameText()}, &again) orelse return stopped();
        if (!layout.confirmed(typed, d.nameText())) return stopped();
    }
    // Root's password on the installed system, made into its hash before
    // anything is written. None (not asked, or nothing typed): it is
    // chosen at the installed system's first login.
    var pass_buf: [pw.MAX_PASSWORD + 2]u8 = undefined;
    defer std.crypto.secureZero(u8, &pass_buf);
    var password: []const u8 = "";
    if (password_file) |f| {
        password = readPasswordFile(f, &pass_buf) orelse return 1;
    } else if (!yes and isTerminal()) {
        password = askPassword(&pass_buf) orelse return stopped();
    }
    var shadow: ?[]const u8 = null;
    if (password.len != 0) shadow = rootShadow(password) orelse return 1;
    return install(d, &plan, &sources, shadow);
}

const TCGETS = 0x5401;
const TCSETS = 0x5402;
const ECHO: u32 = 0o10;

/// Whether standard input is a terminal.
fn isTerminal() bool {
    var tty: [64]u8 align(4) = undefined;
    return !u.isErr(u.sys3(.ioctl, 0, TCGETS, @intFromPtr(&tty)));
}

/// A line typed with the terminal's echo off, after `prompt`.
fn askQuietly(prompt: []const u8, buf: []u8) ?[]const u8 {
    var tty: [64]u8 align(4) = undefined;
    const has_tty = !u.isErr(u.sys3(.ioctl, 0, TCGETS, @intFromPtr(&tty)));
    if (has_tty) {
        var quiet = tty;
        const lflag = std.mem.readInt(u32, quiet[12..16], .little) & ~ECHO;
        std.mem.writeInt(u32, quiet[12..16], lflag, .little);
        _ = u.sys3(.ioctl, 0, TCSETS, @intFromPtr(&quiet));
    }
    defer if (has_tty) {
        _ = u.sys3(.ioctl, 0, TCSETS, @intFromPtr(&tty));
        say("", .{});
    };
    // Read as typed: spaces at its end are the password's.
    u.print(1, "{s}", .{prompt});
    var len: usize = 0;
    while (len < buf.len) {
        const n = u.read(0, buf[len .. len + 1]);
        if (u.isErr(n) or n == 0) return if (len == 0) null else buf[0..len];
        if (buf[len] == '\n') return std.mem.trimEnd(u8, buf[0..len], "\r");
        len += 1;
    }
    return buf[0..len];
}

/// Root's password, typed twice; "" for none (chosen at the installed
/// system's first login). Null at the end of input, or when the two
/// differ three times.
fn askPassword(buf: *[pw.MAX_PASSWORD + 2]u8) ?[]const u8 {
    var again: [pw.MAX_PASSWORD + 2]u8 = undefined;
    defer std.crypto.secureZero(u8, &again);
    for (0..3) |_| {
        const first = askQuietly("Root's password on the installed system (nothing: it is chosen at its first login): ", buf) orelse return null;
        if (first.len == 0) return "";
        if (first.len > pw.MAX_PASSWORD) {
            say("The password is longer than {d} bytes.", .{pw.MAX_PASSWORD});
            continue;
        }
        const second = askQuietly("The same again: ", &again) orelse return null;
        if (pw.ctEql(first, second)) return first;
        say("The two differ.", .{});
    }
    return null;
}

/// The password in the file `path`: its first line (for tests and
/// scripts, which have no one to type it). Null if it cannot be read
/// (said).
fn readPasswordFile(path: [*:0]const u8, buf: *[pw.MAX_PASSWORD + 2]u8) ?[]const u8 {
    const fd = u.open(path, u.O.RDONLY | u.O.CLOEXEC, 0);
    if (u.isErr(fd)) {
        u.complain(NAME, u.span(path), fd);
        return null;
    }
    defer u.close(fd);
    var len: usize = 0;
    while (len < buf.len) {
        const n = u.read(fd, buf[len..]);
        if (u.isErr(n)) {
            if (u.errnoOf(n) == 4) continue;
            u.complain(NAME, u.span(path), n);
            return null;
        }
        if (n == 0) break;
        len += n;
    }
    const line = buf[0 .. std.mem.indexOfScalar(u8, buf[0..len], '\n') orelse len];
    if (line.len > pw.MAX_PASSWORD) {
        u.print(2, NAME ++ ": {s}: the password is longer than {d} bytes\n", .{ u.span(path), pw.MAX_PASSWORD });
        return null;
    }
    return line;
}

/// The installed system's `/etc/shadow`: this system's, with root's
/// password `password` (yescrypt, as Debian's `passwd` makes it). Null if
/// it could not be made (said).
fn rootShadow(password: []const u8) ?[]const u8 {
    var salt: [16]u8 = undefined;
    random(&salt);
    var hash_buf: [pw.YESCRYPT_LEN]u8 = undefined;
    const hash = pw.makeYescrypt(gpa, password, &salt, &hash_buf) catch {
        _ = fail("no memory to make the password's hash", .{});
        return null;
    };
    const mine = accounts.read(gpa, null, "/etc") catch {
        _ = fail("/etc: the account files cannot be read", .{});
        return null;
    };
    if (pw.findPasswd(mine.passwd, "root") == null) {
        _ = fail("/etc/passwd has no root", .{});
        return null;
    }
    const today = @as(u64, @intCast(@max(0, now()))) / 86400;
    const files = pw.setPassword(gpa, mine, "root", hash, today) catch {
        _ = fail("no memory for the account files", .{});
        return null;
    };
    return files.shadow;
}

fn usage() u8 {
    u.print(2, "usage: " ++ NAME ++ " [--list | [--disk NAME [--yes-erase]] [--root-password-file FILE]]\n", .{});
    return 2;
}

fn stopped() u8 {
    say("Stopped: nothing was written.", .{});
    return 3;
}

var size_bufs: [4][32]u8 = undefined;
var size_next: usize = 0;

/// `layout.sizeText` in one of a few buffers of its own, for a line or two.
fn sizeOf(bytes: u64) []const u8 {
    const b = &size_bufs[size_next % size_bufs.len];
    size_next += 1;
    return layout.sizeText(b, bytes);
}

/// What is copied onto the disk.
const Sources = struct {
    image: i32 = -1,
    image_bytes: u64 = 0,
    kernel: i32 = -1,
    kernel_bytes: u64 = 0,
    initrd: i32 = -1,
    initrd_bytes: u64 = 0,
    efi: []u8 = &.{},
    bios_sys: []u8 = &.{},
    bios_hdd: []u8 = &.{},

    fn open(s: *Sources) bool {
        s.image = openDevice("/dev/boot-image", &s.image_bytes) orelse {
            u.print(2, NAME ++ ": there is no system image to install (/dev/boot-image): MyOS installs from its ISO\n", .{});
            return false;
        };
        s.kernel = openDevice("/dev/boot-kernel", &s.kernel_bytes) orelse return false;
        s.initrd = openDevice("/dev/boot-initrd", &s.initrd_bytes) orelse return false;
        s.efi = readFile(BOOT_DIR ++ "/BOOTX64.EFI") orelse return false;
        s.bios_sys = readFile(BOOT_DIR ++ "/limine-bios.sys") orelse return false;
        s.bios_hdd = readFile(BOOT_DIR ++ "/limine-bios-hdd.bin") orelse return false;
        if (s.bios_hdd.len <= 512 or s.bios_hdd.len - 512 > layout.BIOS_BYTES) {
            u.print(2, NAME ++ ": " ++ BOOT_DIR ++ "/limine-bios-hdd.bin: {d} bytes, not Limine's BIOS stages\n", .{s.bios_hdd.len});
            return false;
        }
        if (s.image_bytes > layout.ROOT_BYTES) {
            u.print(2, NAME ++ ": the image is {s}, larger than its partition ({s})\n", .{ sizeOf(s.image_bytes), sizeOf(layout.ROOT_BYTES) });
            return false;
        }
        return true;
    }

    fn close(s: *Sources) void {
        for ([_]i32{ s.image, s.kernel, s.initrd }) |fd| if (fd >= 0) u.close(@intCast(fd));
    }
};

fn openDevice(path: [*:0]const u8, bytes: *u64) ?i32 {
    const fd = u.open(path, u.O.RDONLY | u.O.CLOEXEC, 0);
    if (u.isErr(fd)) {
        if (u.errnoOf(fd) != 2) u.complain(NAME, u.span(path), fd);
        return null;
    }
    if (u.isErr(u.sys3(.ioctl, fd, BLKGETSIZE64, @intFromPtr(bytes)))) {
        u.close(fd);
        return null;
    }
    return @intCast(fd);
}

fn readFile(path: [*:0]const u8) ?[]u8 {
    const fd = u.open(path, u.O.RDONLY | u.O.CLOEXEC, 0);
    if (u.isErr(fd)) {
        u.complain(NAME, u.span(path), fd);
        return null;
    }
    defer u.close(fd);
    var st: u.Stat = .{};
    if (u.isErr(u.sys2(.fstat, fd, @intFromPtr(&st)))) return null;
    const data = gpa.alloc(u8, @intCast(st.size)) catch return null;
    if (!preadAll(@intCast(fd), data, 0)) {
        u.print(2, NAME ++ ": {s}: cannot be read\n", .{u.span(path)});
        return null;
    }
    return data;
}

fn preadAll(fd: i32, buf: []u8, offset: u64) bool {
    var done: usize = 0;
    while (done < buf.len) {
        const n = linux.pread(fd, buf[done..].ptr, buf.len - done, @intCast(offset + done));
        if (u.isErr(n) or n == 0) return false;
        done += n;
    }
    return true;
}

fn pwriteAll(fd: i32, data: []const u8, offset: u64) bool {
    var done: usize = 0;
    while (done < data.len) {
        const n = linux.pwrite(fd, data[done..].ptr, data.len - done, @intCast(offset + done));
        if (u.isErr(n) or n == 0) return false;
        done += n;
    }
    return true;
}

const random = u.random;

/// A random GUID (version 4).
fn randomGuid() gpt.Guid {
    var g: gpt.Guid = undefined;
    random(&g);
    g[7] = (g[7] & 0x0F) | 0x40;
    g[8] = (g[8] & 0x3F) | 0x80;
    return g;
}

fn now() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return ts.sec;
}

/// A file read from a device of the boot loader's, as `mkfat` streams it.
const Stream = struct {
    fd: i32,

    fn read(ctx: *anyopaque, offset: u64, buf: []u8) error{Io}!void {
        const s: *Stream = @ptrCast(@alignCast(ctx));
        if (!preadAll(s.fd, buf, offset)) return error.Io;
    }
};

// Installing.

fn install(d: *Disk, plan: *const layout.Layout, src: *Sources, shadow: ?[]const u8) u8 {
    var path_buf: [64]u8 = undefined;
    const path = u.bufZ(&path_buf, "/dev/{s}", .{d.nameText()}) catch return 1;
    const rc = u.open(path, u.O.RDWR | u.O.CLOEXEC, 0);
    if (u.isErr(rc)) {
        u.complain(NAME, u.span(path), rc);
        return 1;
    }
    const fd: i32 = @intCast(rc);
    defer u.close(@intCast(fd));
    const bs = plan.block_size;
    var file: image_file.File = .{ .fd = fd, .block_size = bs, .offset = 0 };
    const disk = file.device(plan.blocks, true);
    const scratch = gpa.alloc(u8, bs) catch return fail("no memory", .{});

    say("Installing MyOS onto {s}:", .{d.nameText()});
    for (0..layout.COUNT) |k| {
        const p: layout.Part = @fromBackingInt(@intCast(k));
        const r = plan.of(p);
        var nb: [block.table.MAX_NAME]u8 = undefined;
        const pname = block.table.partitionName(&nb, d.nameText(), k + 1) orelse "?";
        say("  {s}  {s}  blocks {d}..{d}  {s}", .{ pname, p.label(), r.first, r.last, sizeOf(r.blocks() * bs) });
    }

    // What makes the disk start is written last, once everything it
    // starts is there and reads back: until then nothing on it starts, so
    // a disk an install stopped on half way is not booted into. First
    // what an earlier system on it starts with is taken away: the boot
    // code of block 0, and the start of where the EFI system partition
    // goes (its boot sector).
    if (!clearBoot(fd, plan)) return fail("{s}: its boot code: cannot be cleared", .{d.nameText()});

    // The partition table.
    var guids: [layout.COUNT]gpt.Guid = undefined;
    for (&guids) |*g| g.* = randomGuid();
    const parts = plan.table(&guids);
    gpt.write(&disk, scratch, randomGuid(), &parts) catch |e| return fail("{s}: the partition table: {s}", .{ d.nameText(), @errorName(e) });
    say("  the partition table: written", .{});

    // The image, on root-a; root-b's start cleared.
    const written_sum = copyImage(fd, plan.of(.root_a).first * bs, src) orelse return fail("{s}: the image: cannot be copied", .{d.nameText()});
    {
        const zeros = gpa.alloc(u8, 1 << 20) catch return fail("no memory", .{});
        defer gpa.free(zeros);
        @memset(zeros, 0);
        if (!pwriteAll(fd, zeros, plan.of(.root_b).first * bs)) return fail("{s}: root-b: cannot be written", .{d.nameText()});
    }
    say("  the system's image ({s}): copied to root-a", .{sizeOf(src.image_bytes)});

    // The state: an empty myfs volume.
    {
        const r = plan.of(.state);
        var part: image_file.File = .{ .fd = fd, .block_size = bs, .offset = r.first * bs };
        const dev = part.device(r.blocks(), true);
        var seed: [8]u8 = undefined;
        random(&seed);
        const p: mkfs_myfs.Plan = .{ .seed = std.mem.readInt(u64, &seed, .little), .time = now() };
        const v = mkfs_myfs.make(gpa, &dev, &p) catch |e| return fail("{s}: the state: {s}", .{ d.nameText(), @errorName(e) });
        // Root's password, in the state's /etc/shadow (over the image's
        // /etc, where /etc/passwd says root's is in /etc/shadow).
        if (shadow) |text| {
            mkfs_myfs.add(v, .{ .path = "/etc", .kind = .directory, .mode = 0o755 }) catch |e| {
                v.close();
                return fail("{s}: the state's /etc: {s}", .{ d.nameText(), @errorName(e) });
            };
            mkfs_myfs.add(v, .{ .path = "/etc/shadow", .kind = .file, .mode = 0o600, .data = text }) catch |e| {
                v.close();
                return fail("{s}: the state's /etc/shadow: {s}", .{ d.nameText(), @errorName(e) });
            };
        }
        v.commit() catch |e| {
            v.close();
            return fail("{s}: the state: {s}", .{ d.nameText(), @errorName(e) });
        };
        v.close();
        say("  the state (myfs, {s}): made", .{sizeOf(r.blocks() * bs)});
        if (shadow != null) say("  root's password: in the state's /etc/shadow", .{}) else say("  root's password: none yet; it is chosen at the first login", .{});
    }

    if (u.isErr(u.sys1(.fsync, @intCast(fd)))) return fail("{s}: what was written cannot be put on the disk (fsync)", .{d.nameText()});

    // Read back.
    if (!checkTable(&disk, scratch, plan, &parts)) return fail("{s}: the partition table does not read back as it was written", .{d.nameText()});
    if (!checkImage(fd, plan, written_sum, src.image_bytes)) return fail("{s}: the image on root-a is not the one copied", .{d.nameText()});
    if (!checkState(fd, plan)) return fail("{s}: the state does not open", .{d.nameText()});
    say("  read back: the table, the image (SHA-256, its superblock's checksum) and the state", .{});

    // The EFI system partition, with the configuration that names the
    // image and the state by their partitions' unique GUIDs.
    {
        const r = plan.of(.esp);
        var part: image_file.File = .{ .fd = fd, .block_size = bs, .offset = r.first * bs };
        const dev = part.device(r.blocks(), true);
        var kernel: Stream = .{ .fd = src.kernel };
        var initrd: Stream = .{ .fd = src.initrd };
        var conf_buf: [layout.LIMINE_CONF_MAX]u8 = undefined;
        const conf = layout.limineConf(&conf_buf, guids[@backingInt(layout.Part.root_a)], guids[@backingInt(layout.Part.state)]);
        const efi_boot = [_]mkfat.Node{.{ .name = "BOOTX64.EFI", .data = src.efi }};
        const efi = [_]mkfat.Node{.{ .name = "BOOT", .children = &efi_boot }};
        const limine_dir = [_]mkfat.Node{
            .{ .name = "limine-bios.sys", .data = src.bios_sys },
            .{ .name = "limine.conf", .data = conf },
        };
        const boot = [_]mkfat.Node{
            .{ .name = "initrd.tar", .source = .{ .len = src.initrd_bytes, .ctx = &initrd, .read = Stream.read } },
            .{ .name = "kernel.elf", .source = .{ .len = src.kernel_bytes, .ctx = &kernel, .read = Stream.read } },
            .{ .name = "limine", .children = &limine_dir },
        };
        const root = [_]mkfat.Node{
            .{ .name = "EFI", .children = &efi },
            .{ .name = "boot", .children = &boot },
        };
        _ = mkfat.make(gpa, &dev, &root, .{
            .sector_size = @max(512, bs),
            .label = "MYOS-ESP",
            .time = now(),
            .hidden = std.math.cast(u32, r.first) orelse 0,
        }) catch |e| return fail("{s}: the EFI system partition: {s}", .{ d.nameText(), @errorName(e) });
        say("  the EFI system partition: Limine, the kernel ({s}) and its archive ({s})", .{ sizeOf(src.kernel_bytes), sizeOf(src.initrd_bytes) });
    }
    if (u.isErr(u.sys1(.fsync, @intCast(fd)))) return fail("{s}: what was written cannot be put on the disk (fsync)", .{d.nameText()});

    // Limine for the BIOS, the very last: its second stage in the BIOS
    // boot partition (the rest of the partition zeros), its first in the
    // MBR.
    {
        const r = plan.of(.bios_boot);
        const stage2 = gpa.alloc(u8, layout.BIOS_BYTES) catch return fail("no memory", .{});
        defer gpa.free(stage2);
        @memset(stage2, 0);
        @memcpy(stage2[0 .. src.bios_hdd.len - 512], src.bios_hdd[512..]);
        if (!pwriteAll(fd, stage2, r.first * bs)) return fail("{s}: Limine's second stage: cannot be written", .{d.nameText()});
        if (u.isErr(u.sys1(.fsync, @intCast(fd)))) return fail("{s}: what was written cannot be put on the disk (fsync)", .{d.nameText()});
        var old: [512]u8 = undefined;
        if (!preadAll(fd, &old, 0)) return fail("{s}: cannot be read", .{d.nameText()});
        const sector = layout.bootSector(src.bios_hdd[0..512], &old, r.first * bs);
        if (!pwriteAll(fd, &sector, 0)) return fail("{s}: Limine's first stage: cannot be written", .{d.nameText()});
        say("  Limine for the BIOS: written", .{});
    }
    if (u.isErr(u.sys1(.fsync, @intCast(fd)))) return fail("{s}: what was written cannot be put on the disk (fsync)", .{d.nameText()});
    _ = u.sys0(.sync);

    say("", .{});
    say("MyOS is installed on {s}. Take the ISO out and restart (reboot):", .{d.nameText()});
    say("the machine then starts from {s}, under UEFI or a BIOS.", .{d.nameText()});
    return 0;
}

/// What an earlier system on the disk starts with, taken away before
/// anything else is written: the boot code of block 0
/// (`layout.clearedBootSector`), and the first MiB of where the EFI
/// system partition goes, where a FAT volume has its boot sector.
fn clearBoot(fd: i32, plan: *const layout.Layout) bool {
    var old: [512]u8 = undefined;
    if (!preadAll(fd, &old, 0)) return false;
    const cleared = layout.clearedBootSector(&old);
    if (!pwriteAll(fd, &cleared, 0)) return false;
    const zeros = gpa.alloc(u8, 1 << 20) catch return false;
    defer gpa.free(zeros);
    @memset(zeros, 0);
    if (!pwriteAll(fd, zeros, plan.of(.esp).first * plan.block_size)) return false;
    return !u.isErr(u.sys1(.fsync, @intCast(fd)));
}

/// The image copied to byte `at` of the disk; the SHA-256 of what was copied.
fn copyImage(fd: i32, at: u64, src: *const Sources) ?[32]u8 {
    const chunk = 1 << 20;
    const buf = gpa.alloc(u8, chunk) catch return null;
    defer gpa.free(buf);
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    var done: u64 = 0;
    while (done < src.image_bytes) {
        const n: usize = @intCast(@min(chunk, src.image_bytes - done));
        if (!preadAll(src.image, buf[0..n], done)) return null;
        sha.update(buf[0..n]);
        if (!pwriteAll(fd, buf[0..n], at + done)) return null;
        done += n;
    }
    return sha.finalResult();
}

/// The table read back with the kernel's parser: both copies good, and
/// the partitions those written.
fn checkTable(disk: *const block.Device, scratch: []u8, plan: *const layout.Layout, parts: []const gpt.NewPartition) bool {
    _ = plan;
    const t = gpa.create(gpt.Table) catch return false;
    defer gpa.destroy(t);
    gpt.parse(disk, scratch, t) catch return false;
    if (t.source != .primary or t.backup_error != null or t.count != parts.len) return false;
    for (t.slice(), parts) |*p, w| {
        if (p.first_lba != w.first_lba or p.last_lba != w.last_lba or !u.eql(p.name(), w.name) or
            !std.mem.eql(u8, &p.type_guid, &w.type_guid)) return false;
    }
    return true;
}

/// The image on root-a: the bytes copied (their SHA-256), and a volume
/// the kernel's EROFS reader opens (its superblock's checksum, its root).
fn checkImage(fd: i32, plan: *const layout.Layout, want: [32]u8, bytes: u64) bool {
    const bs = plan.block_size;
    const at = plan.of(.root_a).first * bs;
    const chunk = 1 << 20;
    const buf = gpa.alloc(u8, chunk) catch return false;
    defer gpa.free(buf);
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    var done: u64 = 0;
    while (done < bytes) {
        const n: usize = @intCast(@min(chunk, bytes - done));
        if (!preadAll(fd, buf[0..n], at + done)) return false;
        sha.update(buf[0..n]);
        done += n;
    }
    if (!std.mem.eql(u8, &sha.finalResult(), &want)) return false;
    const v = gpa.create(erofs.Volume) catch return false;
    defer gpa.destroy(v);
    var part: ReadAt = .{ .fd = fd, .at = at, .block_size = bs };
    v.open(.{ .ctx = &part, .block_size = bs, .blocks = plan.of(.root_a).blocks(), .read = ReadAt.read }) catch return false;
    return v.checksummed;
}

/// A partition read for the EROFS reader.
const ReadAt = struct {
    fd: i32,
    at: u64,
    block_size: u32,

    fn read(ctx: *const anyopaque, lba: u64, count: u32, buf: []u8) error{Io}!void {
        const r: *const ReadAt = @ptrCast(@alignCast(ctx));
        _ = count;
        if (!preadAll(r.fd, buf, r.at + lba * r.block_size)) return error.Io;
    }
};

/// The state opened with myfs's own code, read-only.
fn checkState(fd: i32, plan: *const layout.Layout) bool {
    const r = plan.of(.state);
    var part: image_file.File = .{ .fd = fd, .block_size = plan.block_size, .offset = r.first * plan.block_size };
    const dev = part.device(r.blocks(), false);
    const v = myfs.Volume.open(gpa, &dev, .{ .read_only = true }) catch return false;
    v.close();
    return true;
}
