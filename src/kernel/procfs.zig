//! The few files of `/proc` a program reads about itself and the machine.
//!
//! They are text, made when the file is opened and kept with the open
//! file: reading is then reading a file, and what is read does not change
//! under the reader. Only the entries programs built for Linux were seen
//! to need are here (`docs/linux-programs.md`), in Linux's format, with
//! the fields nobody reads left at zero.
//!
//!   /proc/<pid>/maps     the mappings of the address space, one a line:
//!                        a C library finds the main thread's stack in it
//!   /proc/<pid>/stat     one line about the process (`ps` reads it)
//!   /proc/<pid>/cmdline  its arguments, each ending in a NUL
//!   /proc/<pid>/environ  its environment, each string ending in a NUL
//!                        (read only by who may trace it, as `maps`)
//!   /proc/<pid>/comm     its name, as `stat` gives it
//!   /proc/meminfo        memory in the machine and how much is free
//!   /proc/cpuinfo        each CPU, with its features (`cpuinfo.zig`)
//!   /proc/syscalls, /proc/lockstat, /proc/<pid>/schedstat
//!                        the always-on counters (`stats.zig`)
//!
//!   /proc/<pid>/mountinfo, /proc/mounts
//!                          the filesystems, as Linux lists them: the
//!                          VFS's mounts and the kernel's own (`mountsText`)
//!   /proc/<pid>/cgroup     "0::/": the one control group, at the root
//!   /proc/<pid>/loginuid, sessionid
//!                          who logged in to its session, and which session
//!
//!   /proc/stat               the machine's counters and what the CPUs did
//!                           (`top` reads it; nothing keeps CPU time
//!                           system-wide yet, so the counts are zero)
//!   /proc/interrupts         the timer interrupts each CPU has taken
//!   /proc/sys/net/ipv4/ip_local_port_range
//!                           the ports given when nobody asked for one
//!   /proc/sys/kernel/*       what the kernel tells of itself, as `uname`
//!                           says it (`sysctl` reads them), its ceiling
//!                           of IDs (`pid_max`) and `tainted`
//!   /proc/cmdline            the kernel's command line, as the boot
//!                           loader gave it
//!   /proc/net/dev, /proc/net/tcp, /proc/net/tcp6
//!                           the interfaces and the TCP connections, as
//!                           `ifconfig` and `netstat` read them
//!
//! And the files of `/sys` that tell how many CPUs there are and what a
//! process may use:
//!
//!   /sys/devices/system/cpu/online, possible, present    "0-3"
//!   /sys/fs/cgroup/memory.max, memory.current, memory.stat, cpu.max,
//!       cpuset.cpus.effective, cgroup.controllers
//!
//! There are no control groups; the files at `/sys/fs/cgroup` say what
//! the reader's own limits are in the form of the one at the root of a
//! control-group (v2) hierarchy, which is what runtimes read to size
//! themselves (.NET's collector its heap, Go its threads): `memory.max`
//! is the reader's memory limit, `memory.current` what it uses.
//!
//! `/proc/self` is the calling process's directory, and there is one for
//! every process by its ID; only the caller's own has `exe`, `maps` and
//! `fd`.
//!
//! What is here is what the files say, and which names there are; the
//! filesystems that show them, mounted at `/proc`, `/sys` and
//! `/sys/fs/cgroup` and wherever `mount` puts them, are `fs/proc.zig` and
//! `fs/sysfs.zig`.

const std = @import("std");

const heap = @import("heap.zig");
const pmm = @import("pmm.zig");
const pagecache = @import("pagecache.zig");
const proc = @import("process.zig");
const cputime = @import("cputime.zig");
const cred_mod = @import("cred.zig");
const user_memory = @import("user_memory.zig");
const cpuinfo = @import("cpuinfo.zig");
const stats = @import("stats.zig");
const clock = @import("clock.zig");
const cpu = @import("../arch/x86_64/cpu.zig");
const percpu = @import("../arch/x86_64/percpu.zig");
const vfs = @import("vfs.zig");
const kview = @import("view.zig");
const devices = @import("devices.zig");
const block_registry = @import("block/registry.zig");
const Partition = @import("block/partition.zig").Partition;
const evdev = @import("input/evdev.zig");
const core = @import("procfs_core.zig");

/// The files of `/proc` (and the few of `/sys` and `/etc`) the kernel makes.
pub const File = enum {
    /// `/proc/<pid>/status`, `statm`, `mounts` (also `/proc/mounts`).
    status,
    statm,
    mounts,
    /// `/proc/<pid>/task/<tid>/comm`, `stat` and `status`: one thread's.
    task_comm,
    task_stat,
    task_status,
    maps,
    stat,
    cmdline,
    /// `/proc/<pid>/environ`: the bytes of its environment area.
    environ,
    comm,
    mountinfo,
    cgroup,
    schedstat,
    /// `/proc/<pid>/timers`: its POSIX timers, as Linux lists them.
    timers,
    /// `/proc/<pid>/loginuid` and `sessionid`: who logged in to the
    /// session it is of, and which session (`Process.audit`), as Linux's
    /// audit says them; `loginuid` is written by a login
    /// (`process.setLoginUid`).
    loginuid,
    sessionid,
    meminfo,
    /// `/proc/uptime`, `/proc/loadavg` and `/proc/version`: how long the
    /// machine has run (`uptime`, `top`, `pstree`, `w`), how busy it is
    /// (no average is kept: zeroes, with the processes counted and the
    /// newest process ID), and what kernel it says it is.
    uptime,
    loadavg,
    version,
    syscalls,
    lockstat,
    profile,
    cpuinfo,
    cpus_online,
    /// `/proc/stat`: the machine's counters and what the CPUs did, in
    /// Linux's format (`top` reads it). Nothing keeps CPU time system-wide
    /// yet, so the counts are zero but the one the clock knows (`btime`).
    system_stat,
    /// `/proc/interrupts`: the timer interrupts each CPU has taken, as
    /// Linux's `LOC` line says them (the only line: the other interrupts
    /// are not counted).
    interrupts,
    /// `/proc/sys/kernel/*`: what the kernel tells of itself (`sysctl`
    /// reads them), as `uname` says it.
    sys_ostype,
    sys_osrelease,
    sys_version,
    sys_hostname,
    sys_domainname,
    /// `/proc/sys/kernel/cap_last_cap`: the highest capability there is
    /// (`cred.LAST_CAP`; libcap reads it).
    sys_cap_last_cap,
    /// `/proc/sys/kernel/pid_max`: the ceiling of process and thread IDs,
    /// 2^22 (Linux's `PID_MAX_LIMIT`): `/proc` shows none at or above it
    /// (`procfs_core.MAX_ID`). Read only.
    sys_pid_max,
    /// `/proc/sys/kernel/tainted`: 0, as nothing taints the kernel (no
    /// module of another licence, no forced load, no oops).
    sys_tainted,
    /// `/proc/cmdline`: the kernel's command line as the boot loader gave
    /// it, with a newline (the machine's, the same for every reader).
    boot_cmdline,
    /// `/proc/sys/net/ipv4/ip_local_port_range`: the ports given when
    /// nobody asked for one (`net/tcp.zig`, `LocalPorts`); read only.
    sys_port_range,
    /// `/proc/net/*`: the network as `ifconfig` and `netstat` read it.
    net_dev,
    net_tcp,
    net_tcp6,
    /// `/sys/devices/system/node`: one NUMA node, 0, with every CPU and
    /// all the memory (the .NET collector looks for nodes there). MyOS
    /// does not tell nodes apart (a task in `docs/todo.md`).
    node_list,
    node_cpumap,
    /// `/etc/resolv.conf`, when the filesystem has none of its own: the
    /// name servers the network was told of (DHCP, on each interface), as
    /// the C libraries' resolvers read it. Not under `/proc`, but made
    /// the same way: the kernel knows the answer, and no program has to
    /// write it down.
    resolv_conf,
    cg_controllers,
    cg_memory_max,
    cg_memory_current,
    cg_memory_stat,
    cg_cpu_max,
    cg_cpuset,
    /// A file of `/sys/devices/system/cpu/cpu0/cache/index<N>`; the
    /// argument says which index and which file (`cacheText`).
    cpu_cache,
    /// `/sys/block/<disk>/size` (in blocks of 512 bytes) and
    /// `/sys/block/<disk>/device/model`: the argument is the device's
    /// place in the block registry (`blockText`).
    block_size,
    block_model,
    /// A file of an input device's directory (`input/evdev.zig`): three
    /// kinds of eight attributes each, the argument the device and the
    /// attribute (`evdev.argOf`).
    input_a,
    input_b,
    input_c,
    /// A file of the display card's in `/sys`: the argument says which
    /// (`kms.SysFile`, `drm.sysText`).
    drm_sys,
    /// A file of a DRM node a driver that is a process serves, in `/sys`:
    /// the argument says which (`drm/served.zig`, `served.sysText`).
    drm_served,
    /// A file of a PCI device's directory in `/sys` (`pcisys.zig`): two
    /// kinds of four files each, the argument the device and the file
    /// (`pci_sysfs.argOf`).
    pci_a,
    pci_b,
};

/// The file kind of an input device's attributes of `group`
/// (`evdev.argOf`).
pub fn inputFile(group: u2) File {
    return switch (group) {
        0 => .input_a,
        1 => .input_b,
        else => .input_c,
    };
}

/// The generated file `name` names below `/proc/self` (or `/proc/<pid>`),
/// if `per_process`, or below `/proc`.
pub fn find(name: []const u8, per_process: bool) ?File {
    const table = if (per_process)
        &[_]struct { []const u8, File }{ .{ "maps", .maps }, .{ "stat", .stat }, .{ "cmdline", .cmdline }, .{ "environ", .environ }, .{ "comm", .comm }, .{ "mountinfo", .mountinfo }, .{ "cgroup", .cgroup }, .{ "schedstat", .schedstat }, .{ "status", .status }, .{ "statm", .statm }, .{ "mounts", .mounts }, .{ "timers", .timers }, .{ "loginuid", .loginuid }, .{ "sessionid", .sessionid } }
    else
        &[_]struct { []const u8, File }{ .{ "stat", .system_stat }, .{ "meminfo", .meminfo }, .{ "uptime", .uptime }, .{ "loadavg", .loadavg }, .{ "version", .version }, .{ "cpuinfo", .cpuinfo }, .{ "syscalls", .syscalls }, .{ "lockstat", .lockstat }, .{ "profile", .profile }, .{ "mounts", .mounts }, .{ "cmdline", .boot_cmdline }, .{ "interrupts", .interrupts } };
    for (table) |entry| {
        if (std.mem.eql(u8, name, entry[0])) return entry[1];
    }
    return null;
}

/// The text of `/etc/resolv.conf` for the name servers `servers` (IPv4
/// addresses, the leases' with the card's first: `stack.nameServers`;
/// none: then no server is named, and a resolver asks nobody, or the one
/// on the loopback address as glibc does). At most three, as the C
/// libraries read (`MAXNS`).
pub fn resolvConf(servers: []const u32) error{OutOfMemory}![]u8 {
    if (servers.len == 0) return heap.allocator.dupe(u8, "# No name server is known: the network has not been told of one.\n");
    var text: [48 + 3 * 28]u8 = undefined;
    var w: std.Io.Writer = .fixed(&text);
    w.writeAll("# From the network's configuration (DHCP).\n") catch unreachable;
    for (servers[0..@min(servers.len, 3)]) |dns| {
        w.print("nameserver {d}.{d}.{d}.{d}\n", .{
            @as(u8, @truncate(dns >> 24)), @as(u8, @truncate(dns >> 16)), @as(u8, @truncate(dns >> 8)), @as(u8, @truncate(dns)),
        }) catch unreachable;
    }
    return heap.allocator.dupe(u8, w.buffered());
}

/// Everything there is below `/sys`: directories, and the generated
/// files in them. A directory lists the entries whose parent it is.
pub const SysEntry = struct { path: []const u8, file: ?File = null, arg: u8 = 0 };

/// The caches listed under `/sys/devices/system/cpu/cpu0/cache`, at most,
/// and the files of each, in that order: what the .NET collector sizes its
/// youngest generation by (`size`, `level`).
const CACHE_INDEXES = 4;
const cache_files = [_][]const u8{ "level", "size", "type", "coherency_line_size", "ways_of_associativity", "number_of_sets" };

fn cacheEntries() [2 + CACHE_INDEXES * (1 + cache_files.len)]SysEntry {
    var list: [2 + CACHE_INDEXES * (1 + cache_files.len)]SysEntry = undefined;
    list[0] = .{ .path = "/sys/devices/system/cpu/cpu0" };
    list[1] = .{ .path = "/sys/devices/system/cpu/cpu0/cache" };
    var n = 2;
    for (0..CACHE_INDEXES) |i| {
        const dir = std.fmt.comptimePrint("/sys/devices/system/cpu/cpu0/cache/index{d}", .{i});
        list[n] = .{ .path = dir };
        n += 1;
        for (cache_files, 0..) |f, k| {
            list[n] = .{ .path = dir ++ "/" ++ f, .file = .cpu_cache, .arg = @intCast(i * 16 + k) };
            n += 1;
        }
    }
    return list;
}
pub const sys_tree = [_]SysEntry{
    .{ .path = "/sys" },
    .{ .path = "/sys/devices" },
    .{ .path = "/sys/devices/system" },
    .{ .path = "/sys/devices/system/cpu" },
    .{ .path = "/sys/devices/system/cpu/online", .file = .cpus_online },
    .{ .path = "/sys/devices/system/cpu/possible", .file = .cpus_online },
    .{ .path = "/sys/devices/system/cpu/present", .file = .cpus_online },
    .{ .path = "/sys/devices/system/node" },
    .{ .path = "/sys/devices/system/node/online", .file = .node_list },
    .{ .path = "/sys/devices/system/node/possible", .file = .node_list },
    .{ .path = "/sys/devices/system/node/has_cpu", .file = .node_list },
    .{ .path = "/sys/devices/system/node/has_memory", .file = .node_list },
    .{ .path = "/sys/devices/system/node/has_normal_memory", .file = .node_list },
    .{ .path = "/sys/devices/system/node/node0" },
    .{ .path = "/sys/devices/system/node/node0/cpulist", .file = .cpus_online },
    .{ .path = "/sys/devices/system/node/node0/cpumap", .file = .node_cpumap },
} ++ cacheEntries() ++ [_]SysEntry{
    .{ .path = "/sys/block" },
    // The input devices' (`input/evdev.zig`): their directories and the
    // links to them are below these.
    .{ .path = "/sys/class" },
    .{ .path = "/sys/class/input" },
    .{ .path = "/sys/dev" },
    .{ .path = "/sys/dev/char" },
    .{ .path = "/sys/devices/virtual" },
    .{ .path = "/sys/devices/virtual/input" },
    .{ .path = "/sys/fs" },
    .{ .path = "/sys/fs/cgroup" },
    .{ .path = "/sys/fs/cgroup/cgroup.controllers", .file = .cg_controllers },
    .{ .path = "/sys/fs/cgroup/cpu.max", .file = .cg_cpu_max },
    .{ .path = "/sys/fs/cgroup/cpuset.cpus.effective", .file = .cg_cpuset },
    .{ .path = "/sys/fs/cgroup/memory.current", .file = .cg_memory_current },
    .{ .path = "/sys/fs/cgroup/memory.max", .file = .cg_memory_max },
    .{ .path = "/sys/fs/cgroup/memory.stat", .file = .cg_memory_stat },
    // The display (`drm/drm.zig`): the card's directories, its files
    // and the links to them are below these (`kms.sysFind`).
    .{ .path = "/sys/class/drm" },
    .{ .path = "/sys/devices/platform" },
    .{ .path = "/sys/bus" },
    .{ .path = "/sys/bus/platform" },
    .{ .path = "/sys/bus/platform/devices" },
    .{ .path = "/sys/bus/platform/drivers" },
};

/// What the absolute `path` names below `/sys`: a directory, one of the
/// generated files, or nothing (null) if it is not below `/sys` at all.
pub fn findSys(path: []const u8) ?union(enum) { none, directory, file: struct { file: File, arg: u8 } } {
    if (!std.mem.eql(u8, path, "/sys") and !std.mem.startsWith(u8, path, "/sys/")) return null;
    for (sys_tree) |e| {
        if (!std.mem.eql(u8, path, e.path)) continue;
        return if (e.file) |f| .{ .file = .{ .file = f, .arg = e.arg } } else .directory;
    }
    if (std.mem.startsWith(u8, path, "/sys/block/")) {
        // `/sys/block/<a disk>`, its `size`, its `device` and that one's
        // `model`: what a program choosing a disk reads. Not of
        // `sys_tree`: the disks are the block registry's (`nextSysBlock`
        // lists them).
        var parts = std.mem.splitScalar(u8, path["/sys/block/".len..], '/');
        const name = parts.first();
        const index = blockIndex(name) orelse return .none;
        const rest = parts.rest();
        if (rest.len == 0 or std.mem.eql(u8, rest, "device")) return .directory;
        if (std.mem.eql(u8, rest, "size")) return .{ .file = .{ .file = .block_size, .arg = index } };
        if (std.mem.eql(u8, rest, "device/model")) return .{ .file = .{ .file = .block_model, .arg = index } };
    }
    return .none;
}

/// An entry of a directory at or below `/sys/block`, which `sys_tree`
/// does not hold.
pub const SysBlockEntry = struct { name: []const u8, file: ?File = null, arg: u8 = 0 };

/// The entry at `at.*` of the directory `dir` (`/sys/block`, a disk's
/// directory in it, or that one's `device`), with `at` moved past it;
/// null after the last, and for any other directory. `/sys/block` has
/// the disks of the block registry in the order they were added, no
/// partitions; a name is the registry's memory, which stays.
pub fn nextSysBlock(dir: []const u8, at: *u64) ?SysBlockEntry {
    if (std.mem.eql(u8, dir, "/sys/block")) {
        var it = block_registry.iterator();
        var i: u64 = 0;
        while (it.next()) |d| : (i += 1) {
            if (i < at.* or Partition.diskOf(d) != null) continue;
            at.* = i + 1;
            return .{ .name = d.name };
        }
        return null;
    }
    if (!std.mem.startsWith(u8, dir, "/sys/block/")) return null;
    var parts = std.mem.splitScalar(u8, dir["/sys/block/".len..], '/');
    const index = blockIndex(parts.first()) orelse return null;
    const rest = parts.rest();
    const entries: []const SysBlockEntry = if (rest.len == 0)
        &.{ .{ .name = "device" }, .{ .name = "size", .file = .block_size, .arg = index } }
    else if (std.mem.eql(u8, rest, "device"))
        &.{.{ .name = "model", .file = .block_model, .arg = index }}
    else
        return null;
    if (at.* >= entries.len) return null;
    defer at.* += 1;
    return entries[@intCast(at.*)];
}

/// The place in the block registry of the disk named `name` (a partition
/// is no disk), or null.
fn blockIndex(name: []const u8) ?u8 {
    var it = block_registry.iterator();
    var i: u8 = 0;
    while (it.next()) |d| : (i += 1) {
        if (!std.mem.eql(u8, d.name, name)) continue;
        if (Partition.diskOf(d) != null) return null;
        return i;
    }
    return null;
}

/// `/sys/block/<disk>/size` or `device/model` of the device at `index`
/// of the block registry.
fn blockText(file: File, index: u8) error{OutOfMemory}![]u8 {
    var it = block_registry.iterator();
    var i: u8 = 0;
    while (it.next()) |d| : (i += 1) {
        if (i != index) continue;
        if (file == .block_model) return std.fmt.allocPrint(heap.allocator, "{s}\n", .{d.model});
        return std.fmt.allocPrint(heap.allocator, "{d}\n", .{(d.bytes() orelse 0) / 512});
    }
    return heap.allocator.dupe(u8, "");
}

/// The device whose `uevent` file is the generated file `file` of
/// argument `arg` in `/sys`: its directory below `/sys` (written into
/// `buf`) and its subsystem. Null for any other file.
pub fn ueventDevice(file: File, arg: u8, buf: []u8) ?struct { devpath: []const u8, subsystem: []const u8 } {
    switch (file) {
        .input_a, .input_b, .input_c => {
            const group: u2 = switch (file) {
                .input_a => 0,
                .input_b => 1,
                else => 2,
            };
            const which = evdev.attrOf(group, arg) orelse return null;
            const i = which.index;
            const devpath = switch (which.attr) {
                .uevent => std.fmt.bufPrint(buf, "/devices/virtual/input/input{d}", .{i}),
                .event_uevent => std.fmt.bufPrint(buf, "/devices/virtual/input/input{d}/event{d}", .{ i, i }),
                else => return null,
            } catch return null;
            return .{ .devpath = devpath, .subsystem = "input" };
        },
        .drm_sys => {
            const d = @import("drm/drm.zig").ueventDevice(arg) orelse return null;
            return .{ .devpath = d.devpath, .subsystem = d.subsystem };
        },
        .drm_served => {
            const d = @import("drm/served.zig").ueventDevice(arg) orelse return null;
            return .{ .devpath = d.devpath, .subsystem = d.subsystem };
        },
        .pci_a, .pci_b => {
            const devpath = @import("pcisys.zig").ueventDevice(@intFromBool(file == .pci_b), arg) orelse return null;
            return .{ .devpath = devpath, .subsystem = "pci" };
        },
        else => return null,
    }
}

/// A file of an input device's directory, by its kind and argument.
fn inputText(file: File, arg: u8) error{OutOfMemory}![]u8 {
    const group: u2 = switch (file) {
        .input_a => 0,
        .input_b => 1,
        else => 2,
    };
    const which = evdev.attrOf(group, arg) orelse return heap.allocator.dupe(u8, "");
    return evdev.sysText(which.attr, which.index);
}

/// The files of `/proc/sys` and `/proc/net` below their directories: what
/// `sysctl` reads of the kernel's settings and `ifconfig` and `netstat`
/// of the network. A directory lists the entries whose parent it is
/// (`fs/proc.zig`).
pub const ProcEntry = struct { path: []const u8, file: ?File };
pub const proc_tree = [_]ProcEntry{
    .{ .path = "/proc/sys", .file = null },
    .{ .path = "/proc/sys/kernel", .file = null },
    .{ .path = "/proc/sys/kernel/ostype", .file = .sys_ostype },
    .{ .path = "/proc/sys/kernel/osrelease", .file = .sys_osrelease },
    .{ .path = "/proc/sys/kernel/version", .file = .sys_version },
    .{ .path = "/proc/sys/kernel/hostname", .file = .sys_hostname },
    .{ .path = "/proc/sys/kernel/domainname", .file = .sys_domainname },
    .{ .path = "/proc/sys/kernel/cap_last_cap", .file = .sys_cap_last_cap },
    .{ .path = "/proc/sys/kernel/pid_max", .file = .sys_pid_max },
    .{ .path = "/proc/sys/kernel/tainted", .file = .sys_tainted },
    .{ .path = "/proc/sys/net", .file = null },
    .{ .path = "/proc/sys/net/ipv4", .file = null },
    .{ .path = "/proc/sys/net/ipv4/ip_local_port_range", .file = .sys_port_range },
    .{ .path = "/proc/net", .file = null },
    .{ .path = "/proc/net/dev", .file = .net_dev },
    .{ .path = "/proc/net/tcp", .file = .net_tcp },
    .{ .path = "/proc/net/tcp6", .file = .net_tcp6 },
};

/// The entry `i` of `proc_tree`, null past its end (`fs/proc.zig` lists
/// them by it).
pub fn procEntryAt(i: u32) ?ProcEntry {
    return if (i < proc_tree.len) proc_tree[i] else null;
}

/// What the path (as `/proc` has it, no trailing slash) names in
/// `/proc/sys` and `/proc/net`: a directory, one of the generated files;
/// null if it is none of them.
pub fn findProc(path: []const u8) ?union(enum) { none, directory, file: File } {
    for (proc_tree) |e| {
        if (!std.mem.eql(u8, path, e.path)) continue;
        return if (e.file) |f| .{ .file = f } else .directory;
    }
    return null;
}

/// `/proc/mounts` (`info` false) or `/proc/self/mountinfo` (true): the
/// mounts of `p`'s table (`vfs.eachMountIn`: its view's, or the machine's),
/// the kernel's own (`/proc`, `/sys`,
/// `/dev`) among them, in Linux's formats.
noinline fn mountsText(p: *proc.Process, info: bool) error{OutOfMemory}![]u8 {
    const Out = struct {
        list: std.ArrayList(u8) = .empty,
        info: bool,
        view: ?*const kview.View,
        /// The process has ended: it has no mounts (Linux refuses the
        /// open).
        ended: bool = false,

        /// The line's two forms, each printed from a frame that holds its
        /// own arguments only. The list has room for the line by then
        /// (`mount`): nothing is allocated from under the formatting,
        /// which goes deep.
        fn infoLine(o: *@This(), m: *const vfs.MountLine, path: []const u8, mode: []const u8, opts: []const u8, source: []const u8) error{OutOfMemory}!void {
            // id parent major:minor root mount-point options - type source super-options
            // (The super-options' `ro` or `rw` is the filesystem's.)
            // The root is the mount's own directory in its filesystem:
            // a bind's is the directory it shows (`vfs.bind`).
            const fs_mode = if (m.fs_read_only) "ro" else "rw";
            try o.list.print(heap.allocator, "{d} {d} {d}:{d} {s} {s} {s}{s},relatime - {s} {s} {s}\n", .{ m.id, m.parent, m.dev >> 8, m.dev & 0xff, m.root, path, mode, opts, m.kind, source, fs_mode });
        }

        fn plainLine(o: *@This(), m: *const vfs.MountLine, path: []const u8, mode: []const u8, opts: []const u8, source: []const u8) error{OutOfMemory}!void {
            try o.list.print(heap.allocator, "{s} {s} {s} {s}{s},relatime 0 0\n", .{ source, path, m.kind, mode, opts });
        }

        fn mount(o: *@This(), m: *const vfs.MountLine) error{OutOfMemory}!void {
            // As the process's root shows it (`chroot`, `pivot_root`): a
            // mount that is not at or below the root is not told, as on
            // Linux.
            const path = kview.shownOf(o.view, m.path, &.{}) orelse return;
            const mode = if (m.read_only) "ro" else "rw";
            // The mount's own flags, in Linux's order (`show_mnt_opts`).
            var opts_buf: [32]u8 = undefined;
            const opts = std.fmt.bufPrint(&opts_buf, "{s}{s}{s}", .{
                if (m.flags.nosuid) ",nosuid" else "",
                if (m.flags.nodev) ",nodev" else "",
                if (m.flags.noexec) ",noexec" else "",
            }) catch unreachable;
            var source_buf: [64]u8 = undefined;
            const source = if (m.device.len == 0) m.kind else std.fmt.bufPrint(&source_buf, "/dev/{s}", .{m.device}) catch m.kind;
            // More than the line takes: its texts, four numbers of at
            // most ten digits each, and what stands between them.
            try o.list.ensureUnusedCapacity(heap.allocator, m.root.len + path.len + opts.len + m.kind.len + source.len + 96);
            return if (o.info) o.infoLine(m, path, mode, opts, source) else o.plainLine(m, path, mode, opts, source);
        }
    };
    // (Held: its main thread's, which may end meanwhile.)
    var out: Out = .{ .info = info, .view = null };
    out.view = proc.viewHeldOf(p, &out.ended);
    defer proc.putView(out.view);
    errdefer out.list.deinit(heap.allocator);
    if (!out.ended) try vfs.eachMountIn(kview.tableOf(@constCast(out.view)), &out, Out.mount);
    return out.list.toOwnedSlice(heap.allocator);
}

/// The text of `file` for the process `p`, in memory the caller frees with
/// `heap.allocator`.
pub fn generate(file: File, p: *proc.Process) error{OutOfMemory}![]u8 {
    return generateArg(file, p, 0);
}

/// The mask of CPUs 0 to `n - 1` as Linux prints a bitmap of `n` bits
/// (`cpumap`): 32-bit groups in hexadecimal, the highest first, separated
/// by commas, each as wide as the bits it holds (4 CPUs: `f`; 40:
/// `ff,ffffffff`).
fn cpuMask(n: usize) error{OutOfMemory}![]u8 {
    var buf: [percpu.MAX_CPUS / 4 + percpu.MAX_CPUS / 32 + 2]u8 = undefined;
    var len: usize = 0;
    const groups = @max(1, (n + 31) / 32);
    var g: usize = groups;
    while (g > 0) {
        g -= 1;
        const bits = @min(32, n - g * 32);
        const value: u32 = if (bits == 32) std.math.maxInt(u32) else (@as(u32, 1) << @intCast(bits)) - 1;
        const digits = (bits + 3) / 4;
        const text = std.fmt.bufPrint(buf[len..], "{x:0>[1]}", .{ value, digits }) catch unreachable;
        len += text.len;
        buf[len] = if (g == 0) '\n' else ',';
        len += 1;
    }
    return heap.allocator.dupe(u8, buf[0..len]);
}

/// The name `/proc/<pid>/task/<tid>/comm` gives: the thread's own, or its
/// process's.
fn threadComm(p: *proc.Process, tid: u64, buf: *[16]u8) []const u8 {
    const own = proc.threadName(p, tid, buf) orelse return comm(p);
    return if (own.len != 0) own else comm(p);
}

/// A file of one thread (`task_comm`, `task_stat`, `task_status`) of `p`:
/// `tid` says which. Null if `p` has no such thread (any more).
pub fn generateThread(file: File, p: *proc.Process, tid: u64) error{OutOfMemory}!?[]u8 {
    var buf: [16]u8 = undefined;
    if (proc.threadName(p, tid, &buf) == null) return null;
    const name = threadComm(p, tid, &buf);
    return switch (file) {
        .task_comm => try std.fmt.allocPrint(heap.allocator, "{s}\n", .{name}),
        .task_status => try statusText(p, tid),
        .task_stat => blk: {
            const info = proc.describe(p);
            const times = cpuTicks(p, tid);
            break :blk try std.fmt.allocPrint(heap.allocator, "{d} ({s}) {c} {d} {d} {d} {d} {d} 0 0 0 0 0 {d} {d} {d} {d} 20 0 {d} 0 {d} 0 {d}\n", .{
                tid, name, info.state, info.ppid, info.pgid, info.sid, ttyNr(info.tty), tpgid(info.tpgid), times[0], times[1], times[2], times[3], info.threads, p.start_ticks, p.pages,
            });
        },
        else => try generate(file, p),
    };
}

/// `/proc/cpuinfo`. Not inlined: the CPUID leaves it gathers would sit in
/// every generated file's frame.
noinline fn cpuinfoText() error{OutOfMemory}![]u8 {
    var leaves: cpuinfo.Leaves = .{};
    const l0 = cpu.cpuid(0, 0);
    leaves.l0 = .{ .eax = l0.eax, .ebx = l0.ebx, .ecx = l0.ecx, .edx = l0.edx };
    const l1 = cpu.cpuid(1, 0);
    leaves.l1 = .{ .eax = l1.eax, .ebx = l1.ebx, .ecx = l1.ecx, .edx = l1.edx };
    if (l0.eax >= 7) {
        const l7 = cpu.cpuid(7, 0);
        leaves.l7 = .{ .eax = l7.eax, .ebx = l7.ebx, .ecx = l7.ecx, .edx = l7.edx };
    }
    const top = cpu.cpuid(0x8000_0000, 0).eax;
    if (top >= 0x8000_0001) {
        const e1 = cpu.cpuid(0x8000_0001, 0);
        leaves.e1 = .{ .eax = e1.eax, .ebx = e1.ebx, .ecx = e1.ecx, .edx = e1.edx };
    }
    if (top >= 0x8000_0004) for (&leaves.brand, 0..) |*b, i| {
        const r = cpu.cpuid(0x8000_0002 + @as(u32, @intCast(i)), 0);
        b.* = .{ .eax = r.eax, .ebx = r.ebx, .ecx = r.ecx, .edx = r.edx };
    };
    const n = percpu.count();
    const cpus = try heap.allocator.alloc(cpuinfo.Cpu, n); // up to 256: not on the stack
    defer heap.allocator.free(cpus);
    for (cpus, 0..) |*c, i| c.* = .{ .number = @intCast(i), .apic_id = percpu.get(i).apic_id };
    return cpuinfo.format(heap.allocator, &leaves, cpus, clock.tscHz());
}

/// Supplementary groups as `status` shows them: each followed by a
/// space, in order (up to 65536 of them, as on Linux).
fn groupsText(groups_or_none: ?*const cred_mod.Groups) error{OutOfMemory}![]u8 {
    const groups = groups_or_none orelse return heap.allocator.alloc(u8, 0);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(heap.allocator);
    try out.ensureTotalCapacity(heap.allocator, groups.ids.len * 4);
    for (groups.ids) |g| try out.print(heap.allocator, "{d} ", .{g});
    return out.toOwnedSlice(heap.allocator);
}

/// The lines of `/proc/<pid>/status` on the size of `p`'s memory and how
/// much of it is locked (`mlock`), on the heap. Apart from `statusText`:
/// its format takes 32 values at the most, and its frame is at its limit.
noinline fn vmText(p: *proc.Process) error{OutOfMemory}![]u8 {
    const size_pages, const locked = blk: {
        const held = p.mem.lock.acquire();
        defer p.mem.lock.release(held);
        break :blk .{ p.mem.regions.accessiblePages(), p.mem.regions.lockedIn(0, std.math.maxInt(u64)) };
    };
    return std.fmt.allocPrint(heap.allocator, "VmPeak:\t{d} kB\nVmSize:\t{d} kB\nVmLck:\t{d} kB\n", .{ size_pages * 4, size_pages * 4, locked / 1024 });
}

/// `/proc/<pid>/status`, and with `tid` `/proc/<pid>/task/<tid>/status`
/// (that thread's users and groups; null if it is gone). Not inlined: its formatting of some thirty
/// values makes a frame that every other generated file would carry.
noinline fn statusText(p: *proc.Process, tid: ?u64) error{OutOfMemory}!?[]u8 {
    const info = proc.describe(p);
    const u = proc.usage(p, false);
    const sets = signalSets(p);
    const vm_text = try vmText(p);
    defer heap.allocator.free(vm_text);
    var cpus_buf: [24]u8 = undefined;
    const cpu_list = std.mem.trimEnd(u8, cpuinfo.rangeList(&cpus_buf, percpu.count()), "\n");
    // The process's are its main thread's, as Linux shows its leader's.
    const who: proc.Who = if (tid) |id| proc.threadCredOf(p, id) orelse return null else .{ .cred = proc.credOf(p), .groups = proc.groupsOf(p) };
    defer if (who.groups) |g| g.release(heap.allocator);
    const cred = who.cred;
    const groups_text = try groupsText(who.groups);
    defer heap.allocator.free(groups_text);
    // The capability sets and `no_new_privs` (`cred.zig`), as Linux prints them.
    var caps_buf: [160]u8 = undefined;
    const caps_text = std.fmt.bufPrint(&caps_buf, "CapInh:\t{x:0>16}\nCapPrm:\t{x:0>16}\nCapEff:\t{x:0>16}\nCapBnd:\t{x:0>16}\nCapAmb:\t{x:0>16}\nNoNewPrivs:\t{d}\n", .{ cred.inheritable, cred.permitted, cred.effective, cred.bounding, cred.ambient, @intFromBool(cred.no_new_privs) }) catch unreachable;
    var name_buf: [16]u8 = undefined;
    const n_cpus = percpu.count();
    const mask: u64 = if (n_cpus >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(n_cpus)) - 1;
    return try std.fmt.allocPrint(heap.allocator, "Name:\t{s}\nUmask:\t0022\nState:\t{c} ({s})\nTgid:\t{d}\nNgid:\t0\nPid:\t{d}\nPPid:\t{d}\nTracerPid:\t0\nUid:\t{d}\t{d}\t{d}\t{d}\nGid:\t{d}\t{d}\t{d}\t{d}\nFDSize:\t{d}\nGroups:\t{s}\n{s}VmHWM:\t{d} kB\nVmRSS:\t{d} kB\nRssAnon:\t{d} kB\nRssFile:\t0 kB\nRssShmem:\t0 kB\nVmData:\t{d} kB\nVmStk:\t0 kB\nVmExe:\t0 kB\nVmLib:\t0 kB\nVmPTE:\t0 kB\nVmSwap:\t0 kB\nThreads:\t{d}\nSigQ:\t{d}/{d}\nSigPnd:\t0000000000000000\nShdPnd:\t{x:0>16}\nSigBlk:\t0000000000000000\nSigIgn:\t{x:0>16}\nSigCgt:\t{x:0>16}\n{s}Seccomp:\t0\nCpus_allowed:\t{x}\nCpus_allowed_list:\t{s}\nvoluntary_ctxt_switches:\t{d}\nnonvoluntary_ctxt_switches:\t0\n", .{
        threadComm(p, tid orelse p.pid, &name_buf), info.state,
        switch (info.state) {
            'R' => "running",
            'T' => "stopped",
            'Z' => "zombie",
            else => "sleeping",
        },
        p.pid,                                      tid orelse p.pid,
        info.ppid,
        cred.uid[0],      cred.uid[1],                                          cred.uid[2],                       cred.uid[3], // the filesystem's last
        cred.gid[0],      cred.gid[1],                                          cred.gid[2],                       cred.gid[3],
        p.files.len,      groups_text,                                          vm_text,                           u.max_pages * 4,
        p.pages * 4,      p.pages * 4,                                          p.pages * 4,                       info.threads,
        p.signals_queued, p.other_limits[@import("abi").RLIMIT.SIGPENDING].cur, p.signal_pending.load(.monotonic), sets.ignored,
        sets.caught,      caps_text,                                            mask,                              cpu_list,
        u.slices,
    });
}

/// `/proc/stat`: what the CPUs did and the machine's counters, in Linux's
/// format (`top` reads it). Nothing keeps CPU time system-wide yet, so
/// the counts are zero, as the fields nobody reads are; `btime` is the
/// one the clock knows (the wall time at boot). Not inlined: its making
/// of up to 256 CPU lines would sit in every generated file's frame.
noinline fn statText() error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(heap.allocator);
    try out.appendSlice(heap.allocator, "cpu  0 0 0 0 0 0 0 0 0 0\n");
    var line: [32]u8 = undefined;
    for (0..percpu.count()) |i| {
        const text = std.fmt.bufPrint(&line, "cpu{d} 0 0 0 0 0 0 0 0 0 0\n", .{i}) catch unreachable;
        try out.appendSlice(heap.allocator, text);
    }
    const btime = clock.bootWallNanos() / 1_000_000_000;
    var rest: [160]u8 = undefined;
    const text = std.fmt.bufPrint(&rest,
        \\intr 0
        \\ctxt 0
        \\btime {d}
        \\processes 0
        \\procs_running 0
        \\procs_blocked 0
        \\softirq 0 0 0 0 0 0 0 0 0 0
        \\
    , .{btime}) catch unreachable;
    try out.appendSlice(heap.allocator, text);
    return out.toOwnedSlice(heap.allocator);
}

/// `/proc/uptime`: seconds since boot, and seconds the CPUs idled (not
/// kept: 0). Not inlined, as `statText`.
noinline fn uptimeText() error{OutOfMemory}![]u8 {
    const cs = clock.nanos() / 10_000_000;
    return std.fmt.allocPrint(heap.allocator, "{d}.{d:0>2} 0.00\n", .{ cs / 100, cs % 100 });
}

/// `/proc/loadavg`. Not inlined, as `statText`.
noinline fn loadavgText() error{OutOfMemory}![]u8 {
    const counts = proc.counts();
    return std.fmt.allocPrint(heap.allocator, "0.00 0.00 0.00 1/{d} {d}\n", .{ counts.alive, counts.newest });
}

/// `/proc/interrupts`, in Linux's format: a heading with the CPUs, then
/// the timer interrupts of each (`PerCpu.ticks`). Not inlined, as
/// `statText`.
noinline fn interruptsText() error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(heap.allocator);
    var cell: [32]u8 = undefined;
    try out.appendSlice(heap.allocator, "           "); // as wide as "LOC: " and a count
    for (0..percpu.count()) |i| try out.appendSlice(heap.allocator, std.fmt.bufPrint(&cell, "CPU{d:<8}", .{i}) catch unreachable);
    try out.appendSlice(heap.allocator, "\nLOC: ");
    for (0..percpu.count()) |i| {
        const n = @atomicLoad(u64, &percpu.get(i).ticks, .monotonic);
        try out.appendSlice(heap.allocator, std.fmt.bufPrint(&cell, "{d:>10} ", .{n}) catch unreachable);
    }
    try out.appendSlice(heap.allocator, "  Local timer interrupts\n");
    return out.toOwnedSlice(heap.allocator);
}

/// The signals `p` ignores and catches, as `/proc/<pid>/status` shows
/// them (bit `n - 1` for signal `n`).
fn signalSets(p: *proc.Process) struct { ignored: u64, caught: u64 } {
    var ignored: u64 = 0;
    var caught: u64 = 0;
    for (p.signal_actions, 0..) |a, i| {
        if (i >= 64) break;
        if (a.handler == 1) ignored |= @as(u64, 1) << @intCast(i) else if (a.handler > 1) caught |= @as(u64, 1) << @intCast(i);
    }
    return .{ .ignored = ignored, .caught = caught };
}

/// `generate` for a file that takes an argument (`SysEntry.arg`).
pub fn generateArg(file: File, p: *proc.Process, arg: u8) error{OutOfMemory}![]u8 {
    // The texts made by functions of their own straight from here; the
    // rest, each a line or two, from `smallText`, whose frame holds the
    // arguments of all of them (and is not under these).
    return switch (file) {
        .cpu_cache => cacheText(arg),
        .block_size, .block_model => blockText(file, arg),
        .input_a, .input_b, .input_c => inputText(file, arg),
        .drm_sys, .drm_served, .pci_a, .pci_b => deviceText(file, arg),
        .maps => user_memory.describe(p),
        .status => (try statusText(p, null)).?,
        .cpuinfo => cpuinfoText(),
        .syscalls => stats.syscallReport(heap.allocator),
        .lockstat => stats.lockReport(heap.allocator),
        .profile => @import("profile.zig").report(heap.allocator),
        .mounts => mountsText(p, false),
        .mountinfo => mountsText(p, true),
        .loginuid, .sessionid => auditText(file, p),
        else => smallText(file, p),
    };
}

/// `generateArg` of a device's file in `/sys`: a DRM node's, one a
/// driver process serves, a PCI device's.
noinline fn deviceText(file: File, arg: u8) error{OutOfMemory}![]u8 {
    return switch (file) {
        .drm_sys => @import("drm/drm.zig").sysText(arg),
        .drm_served => @import("drm/served.zig").sysText(arg),
        .pci_a, .pci_b => @import("pcisys.zig").sysText(@intFromBool(file == .pci_b), arg),
        else => unreachable,
    };
}

/// `/proc/<pid>/stat`'s `tty_nr`: the controlling terminal's device number
/// (a pseudo-terminal's, `/dev/pts/<n>`), 0 for none. `sudo` finds its
/// terminal by it (`get_process_ttyname`), as `ps` does.
fn ttyNr(index: ?u32) u32 {
    return if (index) |n| devices.makedev(devices.PTS_MAJOR, n) else 0;
}

/// `/proc/<pid>/stat`'s `tpgid`: the controlling terminal's foreground
/// group, -1 for none.
fn tpgid(group: u64) i64 {
    return if (group == 0) -1 else @intCast(group);
}

/// The user, system, children's user and children's system time of `p`
/// in clock ticks, as `stat` shows them; with `tid`, that thread's own
/// (and the process's children's, as Linux shows). Not inlined: a frame
/// of its own.
noinline fn cpuTicks(p: *proc.Process, tid: ?u64) [4]u64 {
    const own = if (tid) |id| proc.threadCpuTimes(p, id) orelse cputime.Split{} else proc.usage(p, false).cpu;
    const children = proc.usage(p, true).cpu;
    var out: [4]u64 = undefined;
    for (&out, [4]u64{ own.user, own.sys, children.user, children.sys }) |*o, cycles| o.* = cputime.nsToClockTicks(proc.cpuNs(cycles));
    return out;
}

/// `loginuid` or `sessionid`: the number alone, as Linux's, no newline;
/// `(u32)-1` for none.
noinline fn auditText(file: File, p: *proc.Process) error{OutOfMemory}![]u8 {
    const login = proc.loginOf(p);
    const n = if (file == .loginuid) login.uid else login.session;
    var buf: [10]u8 = undefined;
    return heap.allocator.dupe(u8, std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable);
}

/// `generateArg` of the short texts.
noinline fn smallText(file: File, p: *proc.Process) error{OutOfMemory}![]u8 {
    switch (file) {
        .cpu_cache, .block_size, .block_model, .input_a, .input_b, .input_c, .drm_sys, .drm_served, .pci_a, .pci_b, .maps, .status, .cpuinfo, .syscalls, .lockstat, .profile, .mounts, .mountinfo, .loginuid, .sessionid => unreachable, // `generateArg`'s
        .stat => {
            // pid (comm) state ppid pgrp session tty tpgid flags, four
            // fault counts, utime stime cutime cstime, priority nice
            // threads 0, starttime in clock ticks, vsize, rss in pages.
            const info = proc.describe(p);
            const times = cpuTicks(p, null);
            // (The name is its first thread's: what `prctl(PR_SET_NAME)` set.)
            var name_buf: [16]u8 = undefined;
            return std.fmt.allocPrint(heap.allocator, "{d} ({s}) {c} {d} {d} {d} {d} {d} 0 0 0 0 0 {d} {d} {d} {d} 20 0 {d} 0 {d} 0 {d}\n", .{
                p.pid,
                threadComm(p, p.pid, &name_buf),
                info.state,
                info.ppid,
                info.pgid,
                info.sid,
                ttyNr(info.tty),
                tpgid(info.tpgid),
                times[0],
                times[1],
                times[2],
                times[3],
                info.threads,
                p.start_ticks,
                p.pages,
            });
        },
        .cmdline => return proc.argsText(p),
        .environ => return proc.envText(p),
        .comm => {
            // The thread the process is known by: its first.
            var buf: [16]u8 = undefined;
            return std.fmt.allocPrint(heap.allocator, "{s}\n", .{threadComm(p, p.pid, &buf)});
        },
        .statm => {
            // size resident shared text lib data dt, in pages.
            const size_pages = blk: {
                const held = p.mem.lock.acquire();
                defer p.mem.lock.release(held);
                break :blk p.mem.regions.accessiblePages();
            };
            return std.fmt.allocPrint(heap.allocator, "{d} {d} 0 0 0 {d} 0\n", .{ size_pages, p.pages, p.pages });
        },
        .system_stat => return statText(),
        .interrupts => return interruptsText(),
        .uptime => return uptimeText(),
        .loadavg => return loadavgText(),
        .version => return heap.allocator.dupe(u8, "Linux version 6.1.0-myos (myos@myos) MyOS\n"),
        .sys_ostype => return heap.allocator.dupe(u8, "Linux\n"),
        .sys_osrelease => return heap.allocator.dupe(u8, "6.1.0-myos\n"),
        .sys_version => return heap.allocator.dupe(u8, "MyOS\n"),
        .sys_hostname, .sys_domainname => {
            var buf: [@import("uts.zig").MAX]u8 = undefined;
            const n = @import("uts.zig").get(if (file == .sys_hostname) .host else .domain, &buf);
            return std.fmt.allocPrint(heap.allocator, "{s}\n", .{buf[0..n]});
        },
        .sys_cap_last_cap => return std.fmt.allocPrint(heap.allocator, "{d}\n", .{cred_mod.LAST_CAP}),
        .sys_pid_max => return std.fmt.allocPrint(heap.allocator, "{d}\n", .{core.MAX_ID + 1}),
        .sys_tainted => return heap.allocator.dupe(u8, "0\n"),
        .boot_cmdline => return std.fmt.allocPrint(heap.allocator, "{s}\n", .{@import("root").commandLine()}),
        .sys_port_range => {
            const tcp = @import("net/packet.zig").tcp;
            return std.fmt.allocPrint(heap.allocator, "{d}\t{d}\n", .{ tcp.PORT_FIRST, tcp.PORT_LAST });
        },
        .net_dev => return @import("netlink.zig").procNetDev(heap.allocator),
        .net_tcp => return @import("net/stack.zig").procNetTcp(heap.allocator),
        .net_tcp6 => return heap.allocator.dupe(u8,
            \\  sl  local_address                         remote_address                        st tx_queue:rx_queue tr:tm->when retrnsmt   uid  timeout inode
            \\
        ),
        .task_comm, .task_stat, .task_status => return heap.allocator.dupe(u8, ""), // through `generateThread`
        .node_list => return heap.allocator.dupe(u8, "0\n"),
        .resolv_conf => {
            var servers: [3]u32 = undefined;
            return resolvConf(@import("net/stack.zig").nameServers(&servers));
        },
        .node_cpumap => return cpuMask(percpu.count()),
        .cpus_online, .cg_cpuset => {
            var buf: [24]u8 = undefined;
            return heap.allocator.dupe(u8, cpuinfo.rangeList(&buf, percpu.count()));
        },
        .cgroup => return heap.allocator.dupe(u8, "0::/\n"),
        .timers => return timersText(p),
        .schedstat => {
            const t = proc.schedTotals(p);
            return std.fmt.allocPrint(heap.allocator, "{d} {d} {d}\n", .{ stats.toNs(t.run), stats.toNs(t.wait), t.slices });
        },
        .cg_controllers => return heap.allocator.dupe(u8, "cpuset cpu memory\n"),
        .cg_cpu_max => return heap.allocator.dupe(u8, "max 100000\n"),
        .cg_memory_max => {
            const limit = p.limits.max_pages;
            if (limit == proc.Limits.UNLIMITED) return heap.allocator.dupe(u8, "max\n");
            return std.fmt.allocPrint(heap.allocator, "{d}\n", .{limit *| pmm.PAGE_SIZE});
        },
        .cg_memory_current => return std.fmt.allocPrint(heap.allocator, "{d}\n", .{p.pages * pmm.PAGE_SIZE}),
        .cg_memory_stat => return std.fmt.allocPrint(heap.allocator,
            \\anon {d}
            \\file 0
            \\kernel 0
            \\shmem 0
            \\file_mapped 0
            \\active_anon {d}
            \\inactive_anon 0
            \\active_file 0
            \\inactive_file 0
            \\
        , .{ p.pages * pmm.PAGE_SIZE, p.pages * pmm.PAGE_SIZE }),
        .meminfo => {
            const total = pmm.totalPages() * pmm.PAGE_SIZE / 1024;
            const free = pmm.free_pages * pmm.PAGE_SIZE / 1024;
            // The page cache's, in kB: its clean pages can be had back.
            const c = pagecache.meminfo();
            const kb = pmm.PAGE_SIZE / 1024;
            return std.fmt.allocPrint(heap.allocator,
                \\MemTotal:       {d: >8} kB
                \\MemFree:        {d: >8} kB
                \\MemAvailable:   {d: >8} kB
                \\Buffers:        {d: >8} kB
                \\Cached:         {d: >8} kB
                \\Dirty:          {d: >8} kB
                \\Writeback:      {d: >8} kB
                \\SwapTotal:             0 kB
                \\SwapFree:              0 kB
                \\AnonHugePages:  {d: >8} kB
                \\
            , .{ total, free, free + c.reclaimable * kb, c.buffers * kb, c.cached * kb, c.dirty * kb, c.writeback * kb, @import("../arch/x86_64/vmm.zig").huge_mapped.load(.monotonic) * 2048 });
        },
    }
}

/// A file of a cache's directory (`arg`: its index times 16 plus the
/// file's place in `cache_files`), from `cpuid`'s cache leaf: 4 on Intel,
/// 0x8000001D on AMD, which have one layout. An index past the caches
/// there are reads as empty.
fn cacheText(arg: u8) error{OutOfMemory}![]u8 {
    const index: u32 = arg / 16;
    const which = arg % 16;
    const vendor_amd = cpu.cpuid(0, 0).ecx == 0x444d4163; // "AuthenticAMD": ..."cAMD"
    const leaf: u32 = if (vendor_amd) 0x8000_001D else 4;
    const top = if (vendor_amd) cpu.cpuid(0x8000_0000, 0).eax else cpu.cpuid(0, 0).eax;
    if (top < leaf) return heap.allocator.dupe(u8, "");
    const r = cpu.cpuid(leaf, index);
    const c = cpuinfo.cacheFromLeaf(.{ .eax = r.eax, .ebx = r.ebx, .ecx = r.ecx, .edx = r.edx }) orelse return heap.allocator.dupe(u8, "");
    var buf: [32]u8 = undefined;
    const text: []const u8 = switch (which) {
        0 => std.fmt.bufPrint(&buf, "{d}\n", .{c.level}) catch unreachable,
        1 => cpuinfo.cacheSizeText(&buf, c.size),
        2 => switch (c.kind) {
            .data => "Data\n",
            .instruction => "Instruction\n",
            .unified => "Unified\n",
        },
        3 => std.fmt.bufPrint(&buf, "{d}\n", .{c.line}) catch unreachable,
        4 => std.fmt.bufPrint(&buf, "{d}\n", .{c.ways}) catch unreachable,
        else => std.fmt.bufPrint(&buf, "{d}\n", .{c.sets}) catch unreachable,
    };
    return heap.allocator.dupe(u8, text);
}

/// The name `stat` and `comm` give: the program file's name, at most 15
/// characters, as Linux keeps it.
/// The name a process has in `/proc` (its program's file name, 15 bytes).
pub fn commOf(p: *const proc.Process) []const u8 {
    return comm(p);
}

fn comm(p: *const proc.Process) []const u8 {
    // The name as it was run under (`execve`'s last path part, which a
    // symbolic link is named by, as Linux's `comm` gives it), or, until
    // one ran, the program file's name.
    const base = if (p.exec_name.len != 0)
        p.exec_name
    else if (std.mem.lastIndexOfScalar(u8, p.name, '/')) |i| p.name[i + 1 ..] else p.name;
    return base[0..@min(base.len, 15)];
}

/// `/proc/<pid>/timers`: the POSIX timers of `p`, on the heap. Its own
/// function, not inlined: the formatting stays out of `smallText`'s frame.
noinline fn timersText(p: *proc.Process) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(heap.allocator);
    try @import("posix_timer.zig").describe(p, &out);
    return out.toOwnedSlice(heap.allocator);
}
