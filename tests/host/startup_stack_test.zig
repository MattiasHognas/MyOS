//! Host tests for the initial stack of a program
//! (`src/kernel/startup_stack.zig`): the block is read back the way a C
//! library's startup code reads it.

const std = @import("std");
const startup_stack = @import("startup_stack");
const abi = @import("abi");
const AT = abi.AT;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const TOP: u64 = 0x7FFF_1234_5000;

fn sample(argv: []const []const u8, envp: []const []const u8) startup_stack.Args {
    return .{
        .argv = argv,
        .envp = envp,
        .execfn = "/bin/prog",
        .random = "0123456789abcdef".*,
        .phdr = 0x400040,
        .phent = 56,
        .phnum = 6,
        .entry = 0x401000,
        .hwcap = 0x178bfbff,
        .uid = .{ 0, 0, 0 },
        .gid = .{ 0, 0, 0 },
        .clktck = 100,
    };
}

/// The block as a program sees it: memory by address.
const View = struct {
    mem: []const u8,
    top: u64,

    fn word(v: View, addr: u64) u64 {
        const off: usize = @intCast(addr - (v.top - v.mem.len));
        return std.mem.readInt(u64, v.mem[off..][0..8], .little);
    }

    fn string(v: View, addr: u64) []const u8 {
        const off: usize = @intCast(addr - (v.top - v.mem.len));
        return std.mem.sliceTo(v.mem[off..], 0);
    }

    fn bytes(v: View, addr: u64, len: usize) []const u8 {
        const off: usize = @intCast(addr - (v.top - v.mem.len));
        return v.mem[off..][0..len];
    }

    /// The value for `key` in the auxiliary vector starting at `aux`.
    fn auxValue(v: View, aux: u64, key: u64) ?u64 {
        var at = aux;
        while (v.word(at) != AT.NULL) : (at += 16) {
            if (v.word(at) == key) return v.word(at + 8);
        }
        return null;
    }
};

test "arguments, environment and auxiliary vector read back as written" {
    var mem: [2048]u8 = @splat(0xAA);
    const argv = [_][]const u8{ "/bin/prog", "one", "two words", "" };
    const envp = [_][]const u8{ "HOME=/", "TERM=myos" };
    const rsp = try startup_stack.build(&mem, TOP, sample(&argv, &envp));
    const v = View{ .mem = &mem, .top = TOP };

    try expectEqual(0, rsp % 16);
    try expect(rsp >= TOP - mem.len and rsp < TOP);
    try expectEqual(argv.len, v.word(rsp));
    for (argv, 0..) |want, i| try expectEqualStrings(want, v.string(v.word(rsp + 8 + 8 * i)));
    try expectEqual(0, v.word(rsp + 8 + 8 * argv.len));
    const env_at = rsp + 8 + 8 * (argv.len + 1);
    for (envp, 0..) |want, i| try expectEqualStrings(want, v.string(v.word(env_at + 8 * i)));
    try expectEqual(0, v.word(env_at + 8 * envp.len));

    const aux = env_at + 8 * (envp.len + 1);
    try expectEqual(0x400040, v.auxValue(aux, AT.PHDR).?);
    try expectEqual(56, v.auxValue(aux, AT.PHENT).?);
    try expectEqual(6, v.auxValue(aux, AT.PHNUM).?);
    try expectEqual(4096, v.auxValue(aux, AT.PAGESZ).?);
    try expectEqual(0x401000, v.auxValue(aux, AT.ENTRY).?);
    try expectEqual(0, v.auxValue(aux, AT.BASE).?);
    try expectEqual(0x178bfbff, v.auxValue(aux, AT.HWCAP).?);
    try expectEqual(100, v.auxValue(aux, AT.CLKTCK).?);
    try expectEqual(0, v.auxValue(aux, AT.UID).?);
    try expectEqual(0, v.auxValue(aux, AT.SECURE).?);
    try expectEqualStrings("0123456789abcdef", v.bytes(v.auxValue(aux, AT.RANDOM).?, 16));
    try expectEqualStrings("/bin/prog", v.string(v.auxValue(aux, AT.EXECFN).?));
    try expectEqualStrings("x86_64", v.string(v.auxValue(aux, AT.PLATFORM).?));
    try expect(v.auxValue(aux, 33) == null); // no vDSO (AT_SYSINFO_EHDR)

    // The arguments are in order of address, as on Linux, and every
    // pointer is inside the block.
    try expect(v.word(rsp + 8) < v.word(rsp + 16));
    for (0..argv.len) |i| {
        const p = v.word(rsp + 8 + 8 * i);
        try expect(p > rsp and p < TOP);
    }
}

test "the process's users and groups go on the stack, and AT_SECURE says when they differ" {
    var mem: [2048]u8 = @splat(0xAA);
    const argv = [_][]const u8{"/bin/prog"};
    var args = sample(&argv, &.{});
    args.uid = .{ 1000, 1000, 1000 };
    args.gid = .{ 100, 100, 100 };
    const rsp = try startup_stack.build(&mem, TOP, args);
    const v = View{ .mem = &mem, .top = TOP };
    // argc, argv[0], its NUL, the envp's NUL: the vector is four words down.
    const aux = rsp + 32;
    try expectEqual(1000, v.auxValue(aux, AT.UID).?);
    try expectEqual(1000, v.auxValue(aux, AT.EUID).?);
    try expectEqual(100, v.auxValue(aux, AT.GID).?);
    try expectEqual(100, v.auxValue(aux, AT.EGID).?);
    // Every user and every group is its real one: not secure.
    try expectEqual(0, v.auxValue(aux, AT.SECURE).?);

    // The effective user is not the real one: secure, as Linux says.
    args.uid = .{ 0, 1000, 0 };
    const rsp2 = try startup_stack.build(&mem, TOP, args);
    const v2 = View{ .mem = &mem, .top = TOP };
    try expectEqual(0, v2.auxValue(rsp2 + 32, AT.UID).?);
    try expectEqual(1000, v2.auxValue(rsp2 + 32, AT.EUID).?);
    try expectEqual(1, v2.auxValue(rsp2 + 32, AT.SECURE).?);

    // A saved group that is not the real one: secure too.
    args.uid = .{ 0, 0, 0 };
    args.gid = .{ 100, 0, 0 };
    const rsp3 = try startup_stack.build(&mem, TOP, args);
    const v3 = View{ .mem = &mem, .top = TOP };
    try expectEqual(100, v3.auxValue(rsp3 + 32, AT.GID).?);
    try expectEqual(1, v3.auxValue(rsp3 + 32, AT.SECURE).?);

    // A saved user or group alone that is not the real one: not secure
    // (Linux looks at the effective ones only).
    args.uid = .{ 1000, 1000, 0 };
    args.gid = .{ 100, 100, 0 };
    const rsp4 = try startup_stack.build(&mem, TOP, args);
    const v4 = View{ .mem = &mem, .top = TOP };
    try expectEqual(0, v4.auxValue(rsp4 + 32, AT.SECURE).?);
}

test "the stack pointer is on a 16-byte boundary for every number of strings" {
    var mem: [4096]u8 = undefined;
    var storage: [12][]const u8 = @splat("x");
    for (0..7) |argc| {
        for (0..6) |envc| {
            const rsp = try startup_stack.build(&mem, TOP, sample(storage[0..argc], storage[argc..][0..envc]));
            try expectEqual(0, rsp % 16);
            const v = View{ .mem = &mem, .top = TOP };
            try expectEqual(argc, v.word(rsp));
            try expectEqual(0, v.word(rsp + 8 + 8 * argc)); // argv ends
            try expectEqual(0, v.word(rsp + 8 + 8 * (argc + 1 + envc))); // envp ends
        }
    }
}

test "no arguments and no environment" {
    var mem: [1024]u8 = undefined;
    const rsp = try startup_stack.build(&mem, TOP, sample(&.{}, &.{}));
    const v = View{ .mem = &mem, .top = TOP };
    try expectEqual(0, v.word(rsp));
    try expectEqual(0, v.word(rsp + 8));
    try expectEqual(0, v.word(rsp + 16));
    try expect(v.auxValue(rsp + 24, AT.PAGESZ).? == 4096);
}

test "the argument strings lie together where argStrings says, the environment's right above them up to env_end" {
    var mem: [2048]u8 = @splat(0xAA);
    const argv = [_][]const u8{ "/bin/prog", "one", "", "two words" };
    const envp = [_][]const u8{ "HOME=/", "TERM=myos" };
    const args = sample(&argv, &envp);
    const rsp = try startup_stack.build(&mem, TOP, args);
    const v = View{ .mem = &mem, .top = TOP };
    const at = startup_stack.argStrings(TOP, args);
    try expectEqual(v.word(rsp + 8), at.start);
    try expectEqual(v.word(rsp + 8 + 8 * (argv.len + 1)), at.end);
    try expectEqualStrings("/bin/prog\x00one\x00\x00two words\x00", v.bytes(at.start, @intCast(at.end - at.start)));
    try expectEqualStrings("HOME=/\x00TERM=myos\x00", v.bytes(at.end, @intCast(at.env_end - at.end)));
    // With none, an empty range where the environment starts.
    const bare = sample(&.{}, &envp);
    const rsp2 = try startup_stack.build(&mem, TOP, bare);
    const none = startup_stack.argStrings(TOP, bare);
    try expectEqual(none.start, none.end);
    try expectEqual(v.word(rsp2 + 16), none.end);
}

test "what does not fit is refused, and exactly the size asked for is enough" {
    const long: [300]u8 = @splat('a');
    const argv = [_][]const u8{ "prog", &long };
    const args = sample(&argv, &.{"E=1"});
    const need = startup_stack.size(args);
    var mem: [2048]u8 = undefined;
    try expect(need < mem.len and need % 16 == 0);
    _ = try startup_stack.build(mem[0..need], TOP, args);
    try std.testing.expectError(error.TooBig, startup_stack.build(mem[0 .. need - 1], TOP, args));
    try std.testing.expectError(error.TooBig, startup_stack.build(mem[0..0], TOP, args));
}

test "thousands of strings are laid out as a few are" {
    // (What `find ... -exec ... +` and a package's script give a program:
    // no number of strings is too many, only their size together.)
    const mem = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(mem);
    const many: [5000][]const u8 = @splat("an argument");
    const env: [3000][]const u8 = @splat("NAME=value");
    const args = sample(&many, &env);
    const need = startup_stack.size(args);
    try expect(need <= mem.len);
    const rsp = try startup_stack.build(mem, TOP, args);
    try expectEqual(TOP - need, rsp);
    const v = View{ .mem = mem, .top = TOP };
    try expectEqual(many.len, v.word(rsp));
    for ([_]usize{ 0, 1, 2500, 4999 }) |i| try expectEqualStrings("an argument", v.string(v.word(rsp + 8 + 8 * i)));
    try expectEqual(0, v.word(rsp + 8 + 8 * many.len));
    const env_at = rsp + 8 + 8 * (many.len + 1);
    for ([_]usize{ 0, 1500, 2999 }) |i| try expectEqualStrings("NAME=value", v.string(v.word(env_at + 8 * i)));
    try expectEqual(0, v.word(env_at + 8 * env.len));
    // The first argument has the lowest address, as on Linux.
    try expect(v.word(rsp + 8) < v.word(rsp + 16));
    try std.testing.expectError(error.TooBig, startup_stack.build(mem[0 .. need - 1], TOP, args));
}

test "nothing below the stack pointer is written" {
    var mem: [2048]u8 = @splat(0x5A);
    const rsp = try startup_stack.build(&mem, TOP, sample(&.{"p"}, &.{}));
    const used: usize = @intCast(TOP - rsp);
    for (mem[0 .. mem.len - used]) |b| try expectEqual(0x5A, b);
}
