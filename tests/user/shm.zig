//! `/test/shm`: System V shared memory as Linux has it (shmget(2),
//! shmat(2), shmctl(2)). What each call refuses and with which error;
//! keys and IDs (`IPC_PRIVATE`, `IPC_CREAT`, `IPC_EXCL`, a size larger
//! than the segment's); what `IPC_STAT` says as it is attached and
//! detached (the count, the times, the processes); two processes share a
//! segment, a child made by `fork` and one that attaches it by its ID;
//! `munmap`, `mprotect`'s split and the end of a process count as
//! Linux's do; a removed segment loses its key, is still there while
//! attached (attachable by its ID, as on Linux) and goes with the last
//! detach, at once if none; `SHM_RDONLY`, `SHM_RND`, `SHM_REMAP`,
//! `SHM_EXEC`; permissions by the owner's mode and who may remove and
//! change; `IPC_SET`, `IPC_INFO`, `SHM_INFO`, `SHM_STAT`, `SHM_STAT_ANY`,
//! `SHM_LOCK`; `/proc/self/maps` names it. Every segment it makes is
//! removed. Exits with 0, or with the number of the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;
const err = lib.err;
const IPC = abi.IPC;
const SHM = abi.SHM;

const PAGE: u64 = 4096;
const PROT_READ = 1;
const PROT_WRITE = 2;
const PROT_EXEC = 4;

var check_no: u64 = 0;

/// Record check number `check_no + 1`; exit with that number if `ok` is false.
fn expect(ok: bool) void {
    check_no += 1;
    if (!ok) lib.exit(check_no);
}

fn get(key: i64, size: u64, flags: u64) u64 {
    return lib.syscall(Sys.shmget, @bitCast(key), size, flags);
}

fn at(id: u64, addr: u64, flags: u64) u64 {
    return lib.syscall(Sys.shmat, id, addr, flags);
}

fn dt(addr: u64) u64 {
    return lib.syscall(Sys.shmdt, addr, 0, 0);
}

fn ctl(id: u64, cmd: u64, buf: u64) u64 {
    return lib.syscall(Sys.shmctl, id, cmd, buf);
}

fn stat(id: u64) ?abi.ShmidDs {
    var ds: abi.ShmidDs = .{};
    if (ctl(id, IPC.STAT, @intFromPtr(&ds)) != 0) return null;
    return ds;
}

fn nattch(id: u64) u64 {
    return (stat(id) orelse lib.exit(200)).nattch;
}

fn wait(pid: u64) i32 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
    return status;
}

fn fork() u64 {
    return lib.syscall(Sys.fork, 0, 0, 0);
}

pub fn main() noreturn {
    const pid = lib.syscall(Sys.getpid, 0, 0, 0);
    // A key of this process's own, so that two copies of the program
    // meet on none.
    const key: i64 = 0x4D59_0000 + @as(i64, @intCast(pid & 0xFFFF));

    // What shmget refuses.
    expect(get(IPC.PRIVATE, 0, 0o600) == err(.INVAL)); // smaller than 1 byte
    expect(get(IPC.PRIVATE, ~@as(u64, 0), 0o600) == err(.INVAL)); // above SHMMAX
    expect(get(key, PAGE, 0o600) == err(.NOENT)); // no such key, and no IPC_CREAT
    expect(get(IPC.PRIVATE, PAGE, SHM.HUGETLB | 0o600) == err(.NOMEM)); // no large pages set aside, as Linux by default

    // A segment: what IPC_STAT says of a new one.
    const size = 3 * PAGE + 100;
    const id = get(IPC.PRIVATE, size, 0o600);
    expect(!lib.isError(id));
    const other = get(IPC.PRIVATE, size, 0o600);
    expect(!lib.isError(other) and other != id); // IPC_PRIVATE is always a new one
    expect(ctl(other, IPC.RMID, 0) == 0);
    var ds = stat(id) orelse lib.exit(250);
    expect(ds.segsz == size and ds.perm.mode == 0o600 and ds.perm.key == 0);
    expect(ds.perm.uid == 0 and ds.perm.cuid == 0 and ds.perm.gid == 0 and ds.perm.cgid == 0);
    expect(ds.cpid == pid and ds.lpid == 0 and ds.nattch == 0);
    expect(ds.atime == 0 and ds.dtime == 0 and ds.ctime > 0);
    expect(ds.perm.seq == id / 32768); // the ID is the round and the place
    expect(stat(id + 32768) == null and ctl(id + 32768, IPC.STAT, @intFromPtr(&ds)) == err(.INVAL)); // another round
    expect(ctl(id, IPC.STAT, 8) == err(.FAULT));
    expect(ctl(id, 99, 0) == err(.INVAL));
    expect(ctl(@bitCast(@as(i64, -1)), IPC.STAT, @intFromPtr(&ds)) == err(.INVAL));

    // Attached: the memory, the count, the times.
    const addr = at(id, 0, 0);
    expect(!lib.isError(addr) and addr % PAGE == 0);
    const mem: [*]volatile u8 = @ptrFromInt(addr);
    expect(mem[0] == 0 and mem[size - 1] == 0); // zeroes
    mem[0] = 'A';
    mem[size - 1] = 'Z';
    ds = stat(id).?;
    expect(ds.nattch == 1 and ds.lpid == pid and ds.atime > 0);
    // /proc/self/maps names it.
    {
        const maps = lib.syscall(Sys.open, @intFromPtr("/proc/self/maps"), 0, 0);
        var text: [8192]u8 = undefined;
        var n: usize = 0;
        while (n < text.len) {
            const got = lib.syscall(Sys.read, maps, @intFromPtr(&text[n]), text.len - n);
            if (lib.isError(got) or got == 0) break;
            n += got;
        }
        _ = lib.close(maps);
        expect(std.mem.indexOf(u8, text[0..n], "rw-s 00000000 00:00 0                          /SYSV00000000 (deleted)") != null);
    }

    // A child made by fork has it attached too, and its end detaches.
    const child = fork();
    if (child == 0) {
        if (mem[0] != 'A' or nattch(id) != 2) lib.exit(1);
        mem[1] = 'C';
        lib.exit(0);
    }
    expect(wait(child) == 0);
    expect(mem[1] == 'C'); // written by the child
    ds = stat(id).?;
    expect(ds.nattch == 1 and ds.lpid == child and ds.dtime > 0); // its end detached

    // Another process attaches it by its ID: two processes share it.
    {
        const pipe_fds = blk: {
            var fds: [2]i32 = undefined;
            if (lib.syscall(Sys.pipe2, @intFromPtr(&fds), 0, 0) != 0) lib.exit(252);
            break :blk fds;
        };
        const peer = fork();
        if (peer == 0) {
            _ = dt(addr); // (its copy from fork, away: its own attach)
            if (nattch(id) != 1) lib.exit(1);
            const a = at(id, 0, 0);
            if (lib.isError(a)) lib.exit(2);
            const m: [*]volatile u8 = @ptrFromInt(a);
            if (m[0] != 'A' or m[size - 1] != 'Z') lib.exit(3);
            m[2] = 'P';
            // Wait for the parent to have written.
            var byte: u8 = 0;
            _ = lib.syscall(Sys.read, @intCast(pipe_fds[0]), @intFromPtr(&byte), 1);
            if (m[3] != 'Q') lib.exit(4);
            if (dt(a) != 0) lib.exit(5);
            if (dt(a) != err(.INVAL)) lib.exit(6); // nothing there any more
            lib.exit(0);
        }
        while (mem[2] != 'P') lib.yield();
        expect(nattch(id) == 2);
        mem[3] = 'Q';
        _ = lib.syscall(Sys.write, @intCast(pipe_fds[1]), @intFromPtr("x"), 1);
        expect(wait(peer) == 0);
        expect(nattch(id) == 1);
        _ = lib.close(@intCast(pipe_fds[0]));
        _ = lib.close(@intCast(pipe_fds[1]));
    }

    // Each region of a mapping counts, as on Linux: mprotect splits it
    // in two; munmap of a part detaches that part.
    expect(lib.mprotect(addr, PAGE, PROT_READ) == 0);
    expect(nattch(id) == 2);
    expect(lib.munmap(addr + 3 * PAGE, PAGE) == 0);
    expect(nattch(id) == 2); // [0, 1) and [1, 3) left
    expect(lib.munmap(addr + PAGE, 2 * PAGE) == 0);
    expect(nattch(id) == 1);
    // shmdt of where it starts: the rest goes.
    expect(dt(addr + 1) == err(.INVAL)); // not a page's start
    expect(dt(addr + PAGE) == err(.INVAL)); // no segment starts there
    expect(dt(addr) == 0);
    expect(nattch(id) == 0);
    expect(dt(addr) == err(.INVAL));

    // Keys.
    const kid = get(key, size, IPC.CREAT | 0o640);
    expect(!lib.isError(kid) and kid != id);
    expect(get(key, 0, 0) == kid);
    expect(get(key, size, IPC.CREAT) == kid);
    expect(get(key, size, IPC.CREAT | IPC.EXCL | 0o600) == err(.EXIST));
    expect(get(key, size + 1, 0) == err(.INVAL)); // larger than it is
    expect(stat(kid).?.perm.key == @as(i32, @intCast(key)));

    // Where it is attached: an address asked for, rounded, replaced.
    {
        const free_at = lib.mmap(0, 8 * PAGE, PROT_READ | PROT_WRITE, 0x22); // private, anonymous
        expect(!lib.isError(free_at));
        expect(lib.munmap(free_at, 8 * PAGE) == 0); // a place known to be free
        expect(at(kid, free_at + 1, 0) == err(.INVAL)); // not a page's start
        expect(at(kid, free_at + 1, SHM.RND) == free_at); // rounded down
        expect(at(kid, free_at, 0) == err(.INVAL)); // something is there
        expect(at(kid, free_at, SHM.REMAP) == free_at); // replaced
        expect(nattch(kid) == 1); // the old one detached
        expect(at(kid, 0, SHM.REMAP) == err(.INVAL)); // REMAP needs an address
        expect(dt(free_at) == 0);
        expect(at(99999, 0, 0) == err(.INVAL)); // no such ID
        expect(at(@bitCast(@as(i64, -1)), 0, 0) == err(.INVAL));
    }

    // Read-only, and executable.
    {
        const ro = at(kid, 0, SHM.RDONLY);
        expect(!lib.isError(ro));
        expect(lib.mprotect(ro, PAGE, PROT_READ | PROT_WRITE) == err(.ACCES));
        const writer = fork();
        if (writer == 0) {
            const m: *volatile u8 = @ptrFromInt(ro);
            m.* = 1; // faults
            lib.exit(0);
        }
        expect(wait(writer) & 0x7F == 11); // SIGSEGV
        const rw = at(kid, 0, 0);
        const rx = at(kid, 0, SHM.RDONLY | SHM.EXEC);
        expect(!lib.isError(rw) and !lib.isError(rx));
        const code = [_]u8{ 0xB8, 42, 0, 0, 0, 0xC3 }; // mov eax, 42; ret
        const w: [*]volatile u8 = @ptrFromInt(rw);
        for (code, 0..) |b, i| w[i] = b;
        const f: *const fn () callconv(.c) u32 = @ptrFromInt(rx);
        expect(f() == 42);
        expect(nattch(kid) == 3);
        expect(dt(ro) == 0 and dt(rw) == 0 and dt(rx) == 0);
    }

    // Removed while attached: the key goes, the ID stays, and so does
    // the memory, until the last detach.
    {
        const a = at(kid, 0, 0);
        const m: [*]volatile u8 = @ptrFromInt(a);
        m[0] = 'R';
        expect(ctl(kid, IPC.RMID, 0) == 0);
        ds = stat(kid) orelse lib.exit(251);
        expect(ds.perm.mode & SHM.DEST != 0 and ds.perm.key == 0 and ds.nattch == 1);
        expect(get(key, 0, 0) == err(.NOENT)); // the key is free
        const again = get(key, PAGE, IPC.CREAT | 0o600);
        expect(!lib.isError(again) and again != kid); // a new one with it
        expect(ctl(again, IPC.RMID, 0) == 0 and stat(again) == null); // none attached: gone at once
        expect(m[0] == 'R');
        const b = at(kid, 0, 0); // still by its ID, as Linux allows
        expect(!lib.isError(b) and @as(*volatile u8, @ptrFromInt(b)).* == 'R');
        expect(nattch(kid) == 2);
        expect(dt(a) == 0);
        expect(stat(kid) != null);
        expect(dt(b) == 0);
        expect(stat(kid) == null); // gone with the last
        expect(at(kid, 0, 0) == err(.INVAL));
    }

    // Who may: another user.
    {
        const mine = get(IPC.PRIVATE, PAGE, 0o600);
        const readable = get(IPC.PRIVATE, PAGE, 0o644);
        const pkey = key + 0x1_0000;
        const keyed = get(pkey, PAGE, IPC.CREAT | 0o600);
        expect(!lib.isError(mine) and !lib.isError(readable) and !lib.isError(keyed));
        const stranger = fork();
        if (stranger == 0) {
            if (lib.syscall(Sys.setresuid, 1000, 1000, 1000) != 0) lib.exit(1);
            var d: abi.ShmidDs = .{};
            if (get(pkey, 0, 0o600) != err(.ACCES)) lib.exit(2); // asking to read and write it
            if (at(mine, 0, 0) != err(.ACCES)) lib.exit(3);
            if (at(mine, 0, SHM.RDONLY) != err(.ACCES)) lib.exit(4);
            if (ctl(mine, IPC.STAT, @intFromPtr(&d)) != err(.ACCES)) lib.exit(5);
            if (ctl(mine, IPC.RMID, 0) != err(.PERM)) lib.exit(6);
            if (ctl(mine, IPC.SET, @intFromPtr(&d)) != err(.PERM)) lib.exit(7);
            // SHM_STAT_ANY asks for nothing; SHM_STAT what IPC_STAT does.
            const place = mine % 32768;
            if (ctl(place, SHM.STAT_ANY, @intFromPtr(&d)) != mine or d.perm.mode != 0o600) lib.exit(8);
            if (ctl(place, SHM.STAT, @intFromPtr(&d)) != err(.ACCES)) lib.exit(9);
            // Readable by others: read-only only.
            if (at(readable, 0, 0) != err(.ACCES)) lib.exit(10);
            const r = at(readable, 0, SHM.RDONLY);
            if (lib.isError(r)) lib.exit(11);
            if (ctl(readable, IPC.STAT, @intFromPtr(&d)) != 0 or d.nattch != 1) lib.exit(12);
            if (ctl(mine, SHM.LOCK, 0) != err(.PERM)) lib.exit(13);
            lib.exit(0);
        }
        expect(wait(stranger) == 0);
        expect(nattch(readable) == 0); // its end detached it

        // IPC_SET by the owner: the owner and the mode's bits change.
        ds = stat(mine).?;
        ds.perm.uid = 1000;
        ds.perm.mode = 0o7640; // only the permission bits are taken
        expect(ctl(mine, IPC.SET, @intFromPtr(&ds)) == 0);
        ds = stat(mine).?;
        expect(ds.perm.uid == 1000 and ds.perm.cuid == 0 and ds.perm.mode == 0o640);
        ds.perm.uid = 0xFFFF_FFFF;
        expect(ctl(mine, IPC.SET, @intFromPtr(&ds)) == err(.INVAL));
        expect(ctl(mine, IPC.SET, 8) == err(.FAULT));
        // The new owner may now remove it.
        const owner = fork();
        if (owner == 0) {
            if (lib.syscall(Sys.setresuid, 1000, 1000, 1000) != 0) lib.exit(1);
            lib.exit(if (ctl(mine, IPC.RMID, 0) == 0) 0 else 2);
        }
        expect(wait(owner) == 0);
        expect(stat(mine) == null);

        // SHM_LOCK, SHM_UNLOCK.
        expect(ctl(readable, SHM.LOCK, 0) == 0 and stat(readable).?.perm.mode & SHM.LOCKED != 0);
        expect(ctl(readable, SHM.UNLOCK, 0) == 0 and stat(readable).?.perm.mode & SHM.LOCKED == 0);
        expect(ctl(readable, IPC.RMID, 0) == 0);
        expect(ctl(keyed, IPC.RMID, 0) == 0);
    }

    // The limits and what is in use.
    {
        var info: abi.ShmInfo64 = .{};
        const most = ctl(0, IPC.INFO, @intFromPtr(&info));
        expect(!lib.isError(most));
        expect(info.shmmni == 4096 and info.shmmin == 1 and info.shmmax == ~@as(u64, 0) - (1 << 24) and info.shmall == ~@as(u64, 0) - (1 << 24));
        var usage: abi.ShmUsage = .{};
        const most2 = ctl(0, SHM.INFO, @intFromPtr(&usage));
        expect(!lib.isError(most2) and usage.used_ids >= 1 and usage.shm_tot >= 4); // this one's 4 pages at least
        expect(usage.shm_rss >= 1); // it was written
        const place = id % 32768;
        expect(most >= place and ctl(place, SHM.STAT, @intFromPtr(&ds)) == id);
        expect(ctl(0, IPC.INFO, 8) == err(.FAULT));
    }

    // Removed with nothing attached: gone at once.
    expect(ctl(id, IPC.RMID, 0) == 0);
    expect(stat(id) == null and ctl(id, IPC.RMID, 0) == err(.INVAL));
    lib.exit(0);
}
