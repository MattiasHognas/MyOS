//! `/test/vm`: the memory calls a runtime is built on: `mmap`, `munmap`,
//! `mprotect`, `madvise` (what `fork` copies, what is a hint and what is
//! refused), `brk`, and memory that is only there once it is touched.
//!
//! Without arguments it runs the checks that must succeed and exits with
//! 0, or with the number of the first failing check. With one argument it
//! does something a program is killed for, and the kernel test expects
//! status 255:
//!
//!   none      read a page of a `PROT_NONE` reservation
//!   readonly  write to a read-only page
//!   unmapped  read a page that was unmapped
//!   pasteof   read a page of a file's mapping past the end of the file
//!   filereadonly  write to a read-only mapping of a file
//!   stack     recurse until the stack's reservation (8 MiB) is used up
//!   oom       touch more memory than the process's limit allows
//!
//! and with `deep` it recurses through 2 MiB of stack, which must work:
//! the stack grows as it is used.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const PROT = abi.PROT;
const MAP = abi.MAP;
const Sys = lib.Sys;

const PAGE = 4096;
const MIB = 1024 * 1024;
const GIB = 1024 * MIB;
const RW = PROT.READ | PROT.WRITE;

fn expect(ok: bool, check: u64) void {
    if (!ok) lib.exit(check);
}

fn bytes(addr: u64, len: usize) []volatile u8 {
    return @as([*]volatile u8, @ptrFromInt(addr))[0..len];
}

fn allZero(addr: u64, len: usize) bool {
    for (bytes(addr, len)) |b| {
        if (b != 0) return false;
    }
    return true;
}

/// Use about `depth` KiB of stack and return a value that depends on all of it.
noinline fn recurse(depth: usize) usize {
    var pad: [1000]u8 = undefined;
    const p: *volatile [1000]u8 = &pad;
    p[depth % pad.len] = @truncate(depth);
    if (depth == 0) return p[0];
    return recurse(depth - 1) + p[depth % pad.len];
}

fn eql(s: [*:0]const u8, want: []const u8) bool {
    return std.mem.eql(u8, std.mem.span(s), want);
}

/// The status of the child `pid`, once it has ended.
fn waitFor(pid: u64) u32 {
    var status: u32 = 0xFFFF;
    _ = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
    return status;
}

/// `MADV_DONTFORK` and `MADV_DOFORK`: a child made by `fork` has nothing
/// where the parent's mapping was left out (the address is free in it),
/// and has the rest as always. Kept through `mprotect` and `mremap`.
fn dontFork() void {
    const m = lib.mmap(0, 3 * PAGE, RW, MAP.PRIVATE | MAP.ANONYMOUS);
    expect(!lib.isError(m), 120);
    bytes(m, 1)[0] = 1;
    bytes(m + PAGE, 1)[0] = 2;
    bytes(m + 2 * PAGE, 1)[0] = 3;
    expect(lib.syscall(Sys.madvise, m + PAGE, PAGE, abi.MADV.DONTFORK) == 0, 121);
    expect(lib.syscall(Sys.mprotect, m + PAGE, PAGE, PROT.READ) == 0, 122); // keeps it
    // Outside any mapping: as the other advice, ENOMEM.
    expect(lib.syscall(Sys.madvise, 0x7000_0000_0000, PAGE, abi.MADV.DONTFORK) == lib.err(.NOMEM), 123);
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        // The pages around it as before; nothing in the middle: a mapping
        // there that may not replace one succeeds, and finds zeroes.
        if (bytes(m, 1)[0] != 1 or bytes(m + 2 * PAGE, 1)[0] != 3) lib.exit(1);
        if (lib.syscall(Sys.madvise, m + PAGE, PAGE, abi.MADV.DONTNEED) != lib.err(.NOMEM)) lib.exit(2);
        if (lib.mmap(m + PAGE, PAGE, RW, MAP.PRIVATE | MAP.ANONYMOUS | MAP.FIXED_NOREPLACE) != m + PAGE) lib.exit(3);
        if (bytes(m + PAGE, 1)[0] != 0) lib.exit(4);
        lib.exit(0);
    }
    expect(waitFor(child) == 0, 124);
    expect(bytes(m + PAGE, 1)[0] == 2, 125); // the parent's own is untouched
    // Moved by mremap: still left out, at its new place.
    const moved = lib.syscall6(Sys.mremap, m + PAGE, PAGE, 2 * PAGE, abi.MREMAP.MAYMOVE, 0, 0);
    expect(!lib.isError(moved) and bytes(moved, 1)[0] == 2, 126);
    const second = lib.syscall(Sys.fork, 0, 0, 0);
    if (second == 0) {
        lib.exit(if (lib.syscall(Sys.madvise, moved, 2 * PAGE, abi.MADV.DONTNEED) == lib.err(.NOMEM)) 0 else 5);
    }
    expect(waitFor(second) == 0, 127);
    // MADV_DOFORK: a child has it again, with the parent's contents.
    expect(lib.syscall(Sys.madvise, moved, 2 * PAGE, abi.MADV.DOFORK) == 0, 128);
    const third = lib.syscall(Sys.fork, 0, 0, 0);
    if (third == 0) lib.exit(if (bytes(moved, 1)[0] == 2) 0 else 6);
    expect(waitFor(third) == 0, 129);
    expect(lib.munmap(m, PAGE) == 0 and lib.munmap(m + 2 * PAGE, PAGE) == 0 and lib.munmap(moved, 2 * PAGE) == 0, 130);
}

/// `MADV_WIPEONFORK` and `MADV_KEEPONFORK`: a child made by `fork` has
/// the mapping but reads zeroes where the parent's was marked (its own
/// child too), while the parent keeps its bytes; also inside a 2 MiB
/// page. `EINVAL` for a file's mapping and a shared one.
fn wipeOnFork() void {
    const m = lib.mmap(0, 3 * PAGE, RW, 0);
    expect(!lib.isError(m), 150);
    @memset(bytes(m, 3 * PAGE), 0x5A);
    expect(lib.syscall(Sys.madvise, m + PAGE, PAGE, abi.MADV.WIPEONFORK) == 0, 151);
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        if (bytes(m, 1)[0] != 0x5A or bytes(m + 2 * PAGE, 1)[0] != 0x5A) lib.exit(1);
        if (!allZero(m + PAGE, PAGE)) lib.exit(2);
        // The child's own memory, to write; marked in it too.
        bytes(m + PAGE, 1)[0] = 7;
        const grandchild = lib.syscall(Sys.fork, 0, 0, 0);
        if (grandchild == 0) lib.exit(if (bytes(m + PAGE, 1)[0] == 0) 0 else 1);
        lib.exit(if (waitFor(grandchild) == 0 and bytes(m + PAGE, 1)[0] == 7) 0 else 3);
    }
    expect(waitFor(child) == 0, 152);
    expect(bytes(m + PAGE, 1)[0] == 0x5A and bytes(m + 2 * PAGE - 1, 1)[0] == 0x5A, 153);
    // MADV_KEEPONFORK: a child has the parent's bytes again.
    expect(lib.syscall(Sys.madvise, m, 3 * PAGE, abi.MADV.KEEPONFORK) == 0, 154);
    const second = lib.syscall(Sys.fork, 0, 0, 0);
    if (second == 0) lib.exit(if (bytes(m + PAGE, 1)[0] == 0x5A) 0 else 1);
    expect(waitFor(second) == 0, 155);
    expect(lib.munmap(m, 3 * PAGE) == 0, 156);

    // Part of a 2 MiB page: the page is cut, and only the part marked is
    // empty in the child.
    const h = lib.mmap(0, 4 * MIB, RW, 0);
    expect(!lib.isError(h), 157);
    var at: u64 = 0;
    while (at < 4 * MIB) : (at += PAGE) bytes(h + at, 1)[0] = 0x33;
    expect(lib.syscall(Sys.madvise, h + MIB, 2 * PAGE, abi.MADV.WIPEONFORK) == 0, 158);
    const third = lib.syscall(Sys.fork, 0, 0, 0);
    if (third == 0) {
        if (bytes(h + MIB, 1)[0] != 0 or bytes(h + MIB + PAGE, 1)[0] != 0) lib.exit(1);
        if (bytes(h + MIB - PAGE, 1)[0] != 0x33 or bytes(h + MIB + 2 * PAGE, 1)[0] != 0x33) lib.exit(2);
        if (bytes(h, 1)[0] != 0x33 or bytes(h + 3 * MIB, 1)[0] != 0x33) lib.exit(3);
        lib.exit(0);
    }
    expect(waitFor(third) == 0, 159);
    expect(bytes(h + MIB, 1)[0] == 0x33, 160);
    expect(lib.munmap(h, 4 * MIB) == 0, 161);

    // Not for a file's mapping, nor for shared memory.
    const file = lib.open("/etc/motd");
    const fm = lib.syscall6(Sys.mmap, 0, PAGE, RW, MAP.PRIVATE, file, 0);
    expect(!lib.isError(fm), 162);
    expect(lib.syscall(Sys.madvise, fm, PAGE, abi.MADV.WIPEONFORK) == lib.err(.INVAL), 163);
    expect(lib.syscall(Sys.madvise, fm, PAGE, abi.MADV.KEEPONFORK) == lib.err(.INVAL), 164);
    expect(lib.munmap(fm, PAGE) == 0 and lib.close(file) == 0, 165);
    const sh = lib.syscall6(Sys.mmap, 0, PAGE, RW, MAP.SHARED | MAP.ANONYMOUS, ~@as(u64, 0), 0);
    expect(!lib.isError(sh), 166);
    expect(lib.syscall(Sys.madvise, sh, PAGE, abi.MADV.WIPEONFORK) == lib.err(.INVAL), 167);
    expect(lib.munmap(sh, PAGE) == 0, 168);
}

/// The rest of `madvise`'s advice: a hint is taken and changes nothing;
/// advice Linux does not know, or knows only with a feature MyOS does
/// not have, is `EINVAL` (before the address is looked at, as there);
/// the populating advice asks the permission it needs; `MADV_HWPOISON`
/// is `EINVAL` for a thread with `CAP_SYS_ADMIN` and `EPERM` for one
/// without.
fn adviceKinds() void {
    const m = lib.mmap(0, 2 * PAGE, RW, 0);
    expect(!lib.isError(m), 170);
    bytes(m, 1)[0] = 9;
    const M = abi.MADV;
    for ([_]u64{ M.NORMAL, M.RANDOM, M.SEQUENTIAL, M.WILLNEED, M.HUGEPAGE, M.NOHUGEPAGE, M.DONTDUMP, M.DODUMP, M.COLD, M.PAGEOUT, M.COLLAPSE }) |hint| {
        expect(lib.syscall(Sys.madvise, m, 2 * PAGE, hint) == 0, 171);
    }
    expect(bytes(m, 1)[0] == 9, 172); // a hint changes nothing
    for ([_]u64{ 5, 6, 7, 26, 99, 104, 1000, M.MERGEABLE, M.UNMERGEABLE, M.GUARD_INSTALL, M.GUARD_REMOVE }) |unknown| {
        expect(lib.syscall(Sys.madvise, m, 2 * PAGE, unknown) == lib.err(.INVAL), 173);
        expect(lib.syscall(Sys.madvise, m + 1, 0, unknown) == lib.err(.INVAL), 174);
    }
    expect(lib.syscall(Sys.madvise, m, 2 * PAGE, M.POPULATE_READ) == 0 and lib.syscall(Sys.madvise, m, 2 * PAGE, M.POPULATE_WRITE) == 0, 175);
    expect(lib.mprotect(m + PAGE, PAGE, PROT.READ) == 0, 176);
    expect(lib.syscall(Sys.madvise, m, 2 * PAGE, M.POPULATE_WRITE) == lib.err(.INVAL), 177);
    expect(lib.syscall(Sys.madvise, m, 2 * PAGE, M.POPULATE_READ) == 0, 178);
    expect(lib.syscall(Sys.madvise, m, PAGE, M.REMOVE) == lib.err(.INVAL), 179); // private memory
    expect(lib.syscall(Sys.madvise, m, PAGE, M.HWPOISON) == lib.err(.INVAL), 180);
    expect(lib.syscall(Sys.madvise, m, PAGE, M.SOFT_OFFLINE) == lib.err(.INVAL), 181);
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        // Another user: no capabilities left.
        if (lib.syscall(Sys.setresuid, 65534, 65534, 65534) != 0) lib.exit(1);
        if (lib.syscall(Sys.madvise, m, PAGE, M.HWPOISON) != lib.err(.PERM)) lib.exit(2);
        if (lib.syscall(Sys.madvise, m, PAGE, M.SOFT_OFFLINE) != lib.err(.PERM)) lib.exit(3);
        lib.exit(0);
    }
    expect(waitFor(child) == 0, 182);
    expect(lib.munmap(m, 2 * PAGE) == 0, 183);
}

pub fn main() noreturn {
    const args = lib.argv();
    if (args.len > 1) {
        const mode = args[1];
        if (eql(mode, "none")) {
            const a = lib.mmap(0, 16 * PAGE, PROT.NONE, 0);
            _ = bytes(a, 1)[0];
        } else if (eql(mode, "readonly")) {
            const a = lib.mmap(0, PAGE, PROT.READ, 0);
            bytes(a, 1)[0] = 1;
        } else if (eql(mode, "unmapped")) {
            const a = lib.mmap(0, 4 * PAGE, RW, 0);
            bytes(a + PAGE, 1)[0] = 1;
            _ = lib.munmap(a + PAGE, PAGE);
            _ = bytes(a + PAGE, 1)[0];
        } else if (eql(mode, "stack")) {
            _ = recurse(16 * 1024); // 16 MiB: past the reservation
        } else if (eql(mode, "pasteof")) {
            // A page of a file's mapping that lies wholly past the file's end.
            const fd = lib.open("/etc/motd");
            const m = lib.syscall6(Sys.mmap, 0, 2 * PAGE, PROT.READ, MAP.PRIVATE, fd, 0);
            if (lib.isError(m) or bytes(m, 1)[0] != 'W') lib.exit(1);
            _ = bytes(m + PAGE, 1)[0];
        } else if (eql(mode, "filereadonly")) {
            const fd = lib.open("/etc/motd");
            const m = lib.syscall6(Sys.mmap, 0, PAGE, PROT.READ, MAP.PRIVATE, fd, 0);
            if (lib.isError(m)) lib.exit(1);
            bytes(m, 1)[0] = 'x';
        } else if (eql(mode, "oom")) {
            const a = lib.mmap(0, GIB, RW, 0);
            var at: u64 = 0;
            while (at < GIB) : (at += PAGE) bytes(a + at, 1)[0] = 1;
        } else if (eql(mode, "deep")) {
            lib.exit(if (recurse(2 * 1024) != 0 or true) 0 else 1); // 2 MiB of stack
        }
        lib.exit(98); // it survived what should have killed it
    }

    // brk: the heap grows and shrinks, and what comes back is zeroed.
    const heap0 = lib.brk(0);
    expect(heap0 != 0 and !lib.isError(heap0), 1);
    expect(lib.brk(heap0 + 100_000) == heap0 + 100_000, 2);
    expect(allZero(heap0, 100_000), 3);
    @memset(bytes(heap0, 100_000), 0xAB);
    expect(lib.brk(heap0 + 10) == heap0 + 10, 4); // shrink to within the first page
    expect(bytes(heap0, 10)[9] == 0xAB, 5); // the page that is kept keeps its contents
    expect(lib.brk(heap0 + 100_000) == heap0 + 100_000, 6);
    expect(allZero(heap0 + PAGE, 100_000 - PAGE), 7); // the pages that went came back empty
    expect(lib.brk(heap0 - 1) == heap0 + 100_000, 8); // below the start: refused, unchanged
    expect(lib.brk(heap0) == heap0, 9);

    // A fault that says the page was there, for a page that has gone
    // meanwhile (another thread gave it back between the fault and the
    // kernel's look at it): not an error, the access is tried again. The
    // test kernel has a call that hands the kernel such a fault
    // (`helpers.lateFaultHook`); elsewhere there is no such call.
    const LATE_FAULT = Sys.PRIVATE_BASE + 0x110;
    const late = lib.mmap(0, 4 * PAGE, RW, 0);
    expect(!lib.isError(late), 140);
    bytes(late, 1)[0] = 7;
    expect(lib.syscall(Sys.madvise, late, PAGE, abi.MADV.DONTNEED) == 0, 141);
    const answer = lib.syscall(LATE_FAULT, late, 0, 0);
    if (answer != lib.err(.NOSYS)) {
        expect(answer == 0, 142); // to be tried again
        expect(lib.syscall(LATE_FAULT, late + PAGE, 0, 0) == 0, 143); // never touched: the same
        // Where the region does not allow the write it is still refused.
        const ro = lib.mmap(0, PAGE, PROT.READ, 0);
        expect(lib.syscall(LATE_FAULT, ro, 0, 0) == 1, 144);
        expect(lib.syscall(LATE_FAULT, 0x7000_0000_0000, 0, 0) == 1, 145); // in no region
        expect(lib.munmap(ro, PAGE) == 0, 146);
    }
    expect(bytes(late, 1)[0] == 0, 147); // and the page comes back, empty
    bytes(late, 1)[0] = 9;
    expect(lib.munmap(late, 4 * PAGE) == 0, 148);

    // A reservation far larger than memory costs nothing; committing
    // a piece of it gives memory, and only that piece.
    const big = lib.mmap(0, 4 * GIB, PROT.NONE, MAP.NORESERVE);
    expect(!lib.isError(big) and big % PAGE == 0, 10);
    const window = big + 3 * GIB - MIB / 2; // not at either end
    expect(lib.mprotect(window, MIB, RW) == 0, 11);
    expect(allZero(window, MIB), 12);
    for (bytes(window, MIB), 0..) |*b, i| b.* = @truncate(i * 7);
    for (bytes(window, MIB), 0..) |b, i| expect(b == @as(u8, @truncate(i * 7)), 13);
    // Protecting it and unprotecting it again loses nothing.
    expect(lib.mprotect(window, MIB, PROT.NONE) == 0, 14);
    expect(lib.mprotect(window, MIB, PROT.READ) == 0, 15);
    expect(bytes(window, MIB)[12345] == @as(u8, @truncate(12345 * 7)), 16);
    expect(lib.munmap(big, 4 * GIB) == 0, 17);

    // A mapping reads as zeroes before anything is written to it.
    const a = lib.mmap(0, 16 * PAGE, RW, 0);
    expect(!lib.isError(a), 20);
    expect(allZero(a, 16 * PAGE), 21);
    @memset(bytes(a, 16 * PAGE), 0x5A);
    // Unmapping the middle leaves both sides as they were.
    expect(lib.munmap(a + 4 * PAGE, 8 * PAGE) == 0, 22);
    expect(bytes(a, 4 * PAGE)[4 * PAGE - 1] == 0x5A and bytes(a + 12 * PAGE, 1)[0] == 0x5A, 23);
    // The hole can be mapped again, exactly there, and is empty.
    expect(lib.mmap(a + 4 * PAGE, 8 * PAGE, RW, MAP.FIXED_NOREPLACE) == a + 4 * PAGE, 24);
    expect(allZero(a + 4 * PAGE, 8 * PAGE), 25);
    // What is taken is not given twice, unless asked to replace it.
    expect(lib.mmap(a, PAGE, RW, MAP.FIXED_NOREPLACE) == lib.err(.EXIST), 26);
    expect(lib.mmap(a, PAGE, RW, MAP.FIXED) == a, 27);
    expect(allZero(a, PAGE) and bytes(a + PAGE, 1)[0] == 0x5A, 28); // replaced: fresh; its neighbour: untouched
    // Without a fixed address, mappings are placed downwards and never overlap.
    const b = lib.mmap(0, PAGE, RW, 0);
    const c = lib.mmap(0, PAGE, RW, 0);
    expect(!lib.isError(b) and !lib.isError(c) and b != c and (b + PAGE <= a or b >= a + 16 * PAGE), 29);
    // A free address given as a hint is used.
    const hint = a - 64 * MIB;
    expect(lib.mmap(hint, PAGE, RW, 0) == hint, 30);
    expect(lib.munmap(hint, PAGE) == 0 and lib.munmap(b, PAGE) == 0 and lib.munmap(c, PAGE) == 0, 31);

    // madvise gives pages back; they return as zeroes.
    expect(bytes(a + 2 * PAGE, 1)[0] == 0x5A, 32);
    expect(lib.syscall(Sys.madvise, a + 2 * PAGE, PAGE, abi.MADV.DONTNEED) == 0, 33);
    expect(allZero(a + 2 * PAGE, PAGE) and bytes(a + 3 * PAGE, 1)[0] == 0x5A, 34);
    expect(lib.syscall(Sys.madvise, a, PAGE, 14) == 0, 35); // advice the kernel ignores

    // The kernel can write to memory nothing has touched yet: a read
    // into a fresh mapping, across a page boundary.
    const fresh = lib.mmap(0, 4 * PAGE, RW, 0);
    const fd = lib.open("/etc/motd");
    expect(!lib.isError(fd), 36);
    const n = lib.read(fd, @as([*]u8, @ptrFromInt(fresh + PAGE - 5))[0..64]);
    expect(n == 17, 37);
    expect(std.mem.eql(u8, @as([*]const u8, @ptrFromInt(fresh + PAGE - 5))[0..16], "Welcome to MyOS!"), 38);
    _ = lib.close(fd);
    // And read from it: a path in memory that reads as zeroes is the empty path.
    expect(lib.syscall(Sys.open, fresh + 2 * PAGE, 0, 0) == lib.err(.NOENT), 39);
    // But not where the program may not: reading into read-only or
    // reserved memory fails, and kills nothing.
    expect(lib.mprotect(fresh, PAGE, PROT.READ) == 0, 40);
    const fd2 = lib.open("/etc/motd");
    expect(lib.read(fd2, @as([*]u8, @ptrFromInt(fresh))[0..8]) == lib.err(.FAULT), 41);
    expect(lib.mprotect(fresh + 3 * PAGE, PAGE, PROT.NONE) == 0, 42);
    expect(lib.read(fd2, @as([*]u8, @ptrFromInt(fresh + 3 * PAGE))[0..8]) == lib.err(.FAULT), 43);
    _ = lib.close(fd2);

    // Memory can be made executable.
    const code = lib.mmap(0, PAGE, RW, 0);
    bytes(code, 6)[0..6].* = .{ 0xB8, 0x2A, 0x00, 0x00, 0x00, 0xC3 }; // mov $42, %eax; ret
    expect(lib.mprotect(code, PAGE, PROT.READ | PROT.EXEC) == 0, 44);
    const f: *const fn () callconv(.c) u32 = @ptrFromInt(code);
    expect(f() == 42, 45);

    // What is refused.
    expect(lib.mmap(0, 0, RW, 0) == lib.err(.INVAL), 50);
    expect(lib.syscall6(Sys.mmap, 0, PAGE, RW, MAP.PRIVATE, 99, 0) == lib.err(.BADF), 51); // a file that is not open
    expect(lib.syscall6(Sys.mmap, 0, PAGE, RW, MAP.ANONYMOUS, 0, 0) == lib.err(.INVAL), 52); // neither private nor shared
    expect(lib.mmap(0, PAGE, 8, 0) == lib.err(.INVAL), 53); // unknown permission
    expect(lib.mmap(123, PAGE, RW, MAP.FIXED) == lib.err(.INVAL), 54); // not page aligned
    expect(lib.isError(lib.mmap(0xFFFF_8000_0000_0000, PAGE, RW, MAP.FIXED)), 55); // kernel address
    expect(lib.isError(lib.mmap(0, PAGE, RW, MAP.FIXED)), 56); // the first 64 KiB stay empty
    expect(lib.mmap(0, 1 << 47, RW, 0) == lib.err(.NOMEM), 57); // more than there is
    expect(lib.munmap(a + 1, PAGE) == lib.err(.INVAL), 58);
    expect(lib.munmap(a, 0) == lib.err(.INVAL), 59);
    expect(lib.munmap(hint, PAGE) == 0, 60); // unmapping nothing is fine
    expect(lib.mprotect(hint, PAGE, RW) == lib.err(.NOMEM), 61); // nothing there
    expect(lib.mprotect(a + 15 * PAGE, 2 * PAGE, RW) == lib.err(.NOMEM) or lib.mprotect(a + 15 * PAGE, 2 * PAGE, RW) == 0, 62);
    expect(lib.syscall(Sys.madvise, hint, PAGE, abi.MADV.DONTNEED) == lib.err(.NOMEM), 63);

    // A file mapped privately: its bytes, read when a page is first
    // touched; zeroes after its end; changes that stay the program's own.
    const motd = "Welcome to MyOS!\n";
    const small = lib.open("/etc/motd");
    const fm = lib.syscall6(Sys.mmap, 0, PAGE, RW, MAP.PRIVATE, small, 0);
    expect(!lib.isError(fm), 81);
    expect(lib.close(small) == 0, 82); // the mapping outlives the descriptor
    expect(std.mem.eql(u8, @volatileCast(bytes(fm, motd.len)), motd), 83);
    expect(allZero(fm + motd.len, PAGE - motd.len), 84);
    bytes(fm, 1)[0] = 'w';
    var back: [32]u8 = undefined;
    const again = lib.open("/etc/motd");
    expect(lib.read(again, &back) == motd.len and back[0] == 'W', 85); // the file is as it was
    // Given back, the page comes from the file again.
    expect(lib.syscall(Sys.madvise, fm, PAGE, abi.MADV.DONTNEED) == 0 and bytes(fm, 1)[0] == 'W', 86);
    expect(lib.munmap(fm, PAGE) == 0, 87);

    // A larger file, from an offset: page for page what `pread` gives,
    // also after the mapping has been cut up.
    const elf = lib.open("/test/data"); // about 100 KiB of numbers, made by scripts/build.sh
    const file_span = 6 * PAGE;
    const file_at = 3 * PAGE;
    const bm = lib.syscall6(Sys.mmap, 0, file_span, PROT.READ, MAP.PRIVATE, elf, file_at);
    expect(!lib.isError(bm), 88);
    expect(lib.mprotect(bm + 2 * PAGE, PAGE, RW) == 0, 89); // three regions now
    expect(lib.munmap(bm + 4 * PAGE, PAGE) == 0, 90); // and a hole
    var one_page: [PAGE]u8 = undefined;
    for ([_]u64{ 5, 0, 2, 3, 1 }) |nth| { // in no particular order
        expect(lib.syscall6(Sys.pread64, elf, @intFromPtr(&one_page), PAGE, file_at + nth * PAGE, 0, 0) == PAGE, 91);
        expect(std.mem.eql(u8, @volatileCast(bytes(bm + nth * PAGE, PAGE)), &one_page), 92);
    }
    bytes(bm + 2 * PAGE, 1)[0] +%= 1; // the writable page takes a write
    // The same file read-only and shared, which is no different here; and
    // put at a chosen address over part of the first mapping, as a
    // dynamic loader places a library's segments.
    const sm = lib.syscall6(Sys.mmap, 0, PAGE, PROT.READ, MAP.SHARED, elf, 0);
    expect(!lib.isError(sm) and std.mem.eql(u8, @volatileCast(bytes(sm, 4)), "1\n2\n"), 93);
    expect(lib.syscall6(Sys.mmap, bm, PAGE, PROT.READ, MAP.PRIVATE | MAP.FIXED, elf, 0) == bm, 94);
    expect(std.mem.eql(u8, @volatileCast(bytes(bm, 4)), "1\n2\n"), 95);
    // What is refused.
    expect(lib.syscall6(Sys.mmap, 0, PAGE, RW, MAP.SHARED, elf, 0) == lib.err(.ACCES), 96); // files cannot be written
    expect(lib.syscall6(Sys.mmap, 0, PAGE, PROT.READ, MAP.PRIVATE, elf, 123) == lib.err(.INVAL), 97); // offset not a page
    expect(lib.syscall6(Sys.mmap, 0, PAGE, PROT.READ, MAP.PRIVATE, 1, 0) == lib.err(.NODEV), 98); // the console
    expect(lib.syscall6(Sys.mmap, 0, PAGE, PROT.READ, MAP.PRIVATE, elf, ~@as(u64, 0xFFF)) == lib.err(.INVAL), 99);
    expect(lib.syscall6(Sys.mremap, sm, PAGE, 2 * PAGE, 0, 0, 0) == lib.err(.NOMEM), 100); // a file's mapping does not grow
    expect(lib.munmap(bm, file_span) == 0 and lib.munmap(sm, PAGE) == 0, 101);
    _ = lib.close(elf);
    _ = lib.close(again);

    // mremap: a mapping shrinks and grows where it is.
    const m = lib.mmap(0, 8 * PAGE, RW, 0);
    bytes(m, 1)[0] = 0x5A;
    bytes(m + 3 * PAGE, 1)[0] = 0x5B;
    expect(lib.syscall6(Sys.mremap, m, 8 * PAGE, 4 * PAGE, 0, 0, 0) == m, 64); // the end goes
    expect(lib.mprotect(m + 4 * PAGE, PAGE, RW) == lib.err(.NOMEM), 65);
    expect(lib.syscall6(Sys.mremap, m, 4 * PAGE, 6 * PAGE, 0, 0, 0) == m, 66); // and comes back, empty
    expect(bytes(m, 1)[0] == 0x5A and bytes(m + 3 * PAGE, 1)[0] == 0x5B and bytes(m + 5 * PAGE, 1)[0] == 0, 67);
    expect(lib.syscall6(Sys.mremap, m, 6 * PAGE, 6 * PAGE, 0, 0, 0) == m, 68); // the same size
    // Not into what is mapped already, nor from the middle of a mapping,
    // unless it may move.
    const stop = lib.mmap(m + 6 * PAGE, PAGE, RW, MAP.FIXED_NOREPLACE);
    expect(stop == m + 6 * PAGE, 69);
    expect(lib.syscall6(Sys.mremap, m, 6 * PAGE, 8 * PAGE, 0, 0, 0) == lib.err(.NOMEM), 71);
    expect(lib.syscall6(Sys.mremap, m, 2 * PAGE, 3 * PAGE, 0, 0, 0) == lib.err(.NOMEM), 73);
    expect(lib.syscall6(Sys.mremap, hint, PAGE, 2 * PAGE, 0, 0, 0) == lib.err(.FAULT), 74);
    expect(lib.syscall6(Sys.mremap, m + 1, PAGE, 2 * PAGE, 0, 0, 0) == lib.err(.INVAL), 75);
    expect(lib.syscall6(Sys.mremap, m, 0, PAGE, 0, 0, 0) == lib.err(.INVAL), 76);
    expect(lib.syscall6(Sys.mremap, m, PAGE, 0, 0, 0, 0) == lib.err(.INVAL), 77);
    expect(lib.syscall6(Sys.mremap, m, PAGE, 2 * PAGE, abi.MREMAP.FIXED, 0, 0) == lib.err(.INVAL), 78);
    expect(lib.syscall6(Sys.mremap, m + PAGE, PAGE, 2 * PAGE, abi.MREMAP.FIXED | abi.MREMAP.MAYMOVE, m, 0) == lib.err(.INVAL), 110); // onto itself

    // mremap that moves: the pages go, with what is in them.
    bytes(m + 5 * PAGE, 1)[0] = 0x5C;
    const moved = lib.syscall6(Sys.mremap, m, 6 * PAGE, 9 * PAGE, abi.MREMAP.MAYMOVE, 0, 0);
    expect(!lib.isError(moved) and moved != m, 111);
    expect(bytes(moved, 1)[0] == 0x5A and bytes(moved + 3 * PAGE, 1)[0] == 0x5B and bytes(moved + 5 * PAGE, 1)[0] == 0x5C, 112);
    expect(bytes(moved + 8 * PAGE, 1)[0] == 0, 113); // the new part, empty and usable
    bytes(moved + 8 * PAGE, 1)[0] = 1;
    // The old place is free: mapping there anew works and finds zeroes.
    expect(lib.mmap(m, 6 * PAGE, RW, MAP.FIXED_NOREPLACE) == m and bytes(m, 1)[0] == 0, 114);
    expect(lib.munmap(m, 6 * PAGE) == 0, 115);
    // The middle of a mapping, to a chosen address; the parts around stay.
    const fixed_to = moved + 64 * PAGE;
    expect(lib.syscall6(Sys.mremap, moved + 3 * PAGE, PAGE, PAGE, abi.MREMAP.FIXED | abi.MREMAP.MAYMOVE, fixed_to, 0) == fixed_to, 116);
    expect(bytes(fixed_to, 1)[0] == 0x5B and bytes(moved, 1)[0] == 0x5A and bytes(moved + 5 * PAGE, 1)[0] == 0x5C, 117);
    expect(lib.munmap(moved, 9 * PAGE) == 0 and lib.munmap(fixed_to, PAGE) == 0, 118);
    expect(lib.munmap(m + 6 * PAGE, PAGE) == 0, 79);

    // The stack grows as it is used.
    expect(recurse(512) < 512 * 256, 80); // half a megabyte

    dontFork();
    wipeOnFork();
    adviceKinds();

    lib.exit(0);
}
