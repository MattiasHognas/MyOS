//! The initial stack of a program, as Linux lays it out.
//!
//! A program built for Linux expects to find, at its first instruction:
//!
//!     rsp ->  argc
//!             argv[0] ... argv[argc-1], NULL
//!             envp[0] ... , NULL
//!             auxiliary vector: (key, value) pairs, ended by (AT_NULL, 0)
//!             ...
//!             the strings and data those point to
//!     top ->
//!
//! with `rsp` on a 16-byte boundary. The C library's startup code reads
//! all of it: the arguments and environment for `main`, and the auxiliary
//! vector to find its own program headers (for thread-local storage), the
//! page size and 16 random bytes.
//!
//! `build` writes that block into memory the caller will put at the top of
//! the new stack. No kernel dependencies: tested on the host.

const std = @import("std");
const abi = @import("abi");
const AT = abi.AT;

/// What goes on the stack.
pub const Args = struct {
    argv: []const []const u8,
    envp: []const []const u8,
    /// The path the program was started with (`AT_EXECFN`).
    execfn: []const u8,
    /// `AT_RANDOM`.
    random: [16]u8,
    /// Address of the program headers in the new address space, or 0 if
    /// they are not part of any loaded segment.
    phdr: u64,
    phent: u64,
    phnum: u64,
    entry: u64,
    /// The process's users: its real, effective and saved one (the layout
    /// of `cred.Cred`'s first three). They go on the stack as `AT_UID` and
    /// `AT_EUID`, and, with the groups', say whether the
    /// program is started secure (`AT_SECURE`).
    uid: [3]u32,
    /// The process's groups, laid out as `uid` is.
    gid: [3]u32,
    /// Started secure for what `execve` did to its capabilities, whatever
    /// its IDs say (`cred.exec`).
    secure_caps: bool = false,
    /// Where the program's interpreter (the dynamic loader) was put; 0
    /// without one (`AT_BASE`).
    base: u64 = 0,
    /// CPUID.1:EDX.
    hwcap: u64,
    /// `AT_HWCAP2`: bit 1 (`HWCAP2_FSGSBASE`) if programs may use the
    /// FS and GS base instructions.
    hwcap2: u64 = 0,
    /// Timer ticks per second.
    clktck: u64,
    /// Where the vDSO is mapped (`AT_SYSINFO_EHDR`); 0 for none, and the
    /// pair is then `AT_IGNORE`.
    sysinfo_ehdr: u64 = 0,
};

pub const Error = error{
    /// The block does not fit in the memory given.
    TooBig,
};

const platform = "x86_64";
const PAGE_SIZE = 4096;

/// Number of (key, value) pairs `build` writes, `AT_NULL` included.
const AUX_PAIRS = 20;

/// Number of 8-byte words in the vectors: argc, the two pointer arrays
/// with their terminators, and the auxiliary vector.
fn vectorWords(a: Args) usize {
    return 1 + a.argv.len + 1 + a.envp.len + 1 + 2 * AUX_PAIRS;
}

/// Bytes `build` needs for `a`, exactly.
pub fn size(a: Args) usize {
    var strings: usize = a.execfn.len + 1 + platform.len + 1 + a.random.len;
    for (a.argv) |s| strings += s.len + 1;
    for (a.envp) |s| strings += s.len + 1;
    // The vectors end on a 16-byte boundary below the strings, and start
    // on one: an odd number of words gets one word of padding.
    const words = vectorWords(a);
    return std.mem.alignForward(usize, strings, 16) + (words + words % 2) * 8;
}

/// Write the block for `a` into the end of `mem`, which is the memory that
/// will be at the addresses below `top` in the new address space; `top`
/// is on a 16-byte boundary. Returns the stack pointer the program starts
/// with. Bytes of `mem` below that are left as they are.
pub fn build(mem: []u8, top: u64, a: Args) Error!u64 {
    std.debug.assert(top % 16 == 0);
    const need = size(a);
    if (need > mem.len) return error.TooBig;
    const base = top - mem.len; // the address of mem[0]
    var at: usize = mem.len; // strings are written downwards from the top

    const execfn = pushString(mem, &at, base, a.execfn);
    const platform_addr = pushString(mem, &at, base, platform);
    at -= a.random.len;
    @memcpy(mem[at..][0..a.random.len], &a.random);
    const random = base + at;

    // The vectors start where the block starts. Each string's address
    // goes straight into its slot there as the string is written (keeping
    // them in an array first would take 2 KiB of kernel stack). Last
    // string first, so that the first argument has the lowest address, as
    // on Linux.
    const vectors = mem.len - need;
    const rsp = base + vectors;
    std.debug.assert(rsp % 16 == 0);
    const argv_slot = vectors + 8;
    const envp_slot = argv_slot + (a.argv.len + 1) * 8;
    var i = a.envp.len;
    while (i > 0) {
        i -= 1;
        putWord(mem, envp_slot + i * 8, pushString(mem, &at, base, a.envp[i]));
    }
    i = a.argv.len;
    while (i > 0) {
        i -= 1;
        putWord(mem, argv_slot + i * 8, pushString(mem, &at, base, a.argv[i]));
    }
    std.debug.assert(at >= envp_slot + (a.envp.len + 1) * 8); // the strings end above the vectors

    putWord(mem, vectors, a.argv.len);
    putWord(mem, argv_slot + a.argv.len * 8, 0);
    putWord(mem, envp_slot + a.envp.len * 8, 0);
    var w = Writer{ .mem = mem, .at = envp_slot + (a.envp.len + 1) * 8 };
    // As Linux's `bprm->secureexec` for a program without capabilities
    // of its own: started secure when its effective user is not its real
    // one, or its effective group not its real one (`cred.secureExec`;
    // the saved ones are the effective ones by now), or when `execve`
    // gave it capabilities a user other than 0 has not in its ambient
    // set (`secure_caps`, `cred.exec`).
    const secure = a.secure_caps or a.uid[1] != a.uid[0] or a.gid[1] != a.gid[0];
    const aux = [AUX_PAIRS][2]u64{
        .{ AT.HWCAP, a.hwcap },
        .{ AT.HWCAP2, a.hwcap2 },
        .{ AT.PAGESZ, PAGE_SIZE },
        .{ AT.CLKTCK, a.clktck },
        .{ AT.PHDR, a.phdr },
        .{ AT.PHENT, a.phent },
        .{ AT.PHNUM, a.phnum },
        .{ AT.BASE, a.base },
        .{ AT.FLAGS, 0 },
        .{ AT.ENTRY, a.entry },
        .{ AT.UID, a.uid[0] },
        .{ AT.EUID, a.uid[1] },
        .{ AT.GID, a.gid[0] },
        .{ AT.EGID, a.gid[1] },
        .{ AT.SECURE, @intFromBool(secure) },
        .{ AT.RANDOM, random },
        .{ AT.EXECFN, execfn },
        .{ AT.PLATFORM, platform_addr },
        if (a.sysinfo_ehdr != 0) .{ AT.SYSINFO_EHDR, a.sysinfo_ehdr } else .{ AT.IGNORE, 0 },
        .{ AT.NULL, 0 },
    };
    for (aux) |pair| {
        w.word(pair[0]);
        w.word(pair[1]);
    }
    return rsp;
}

/// Where `build` puts the argument strings of `a` below `top`: one after
/// the other, each with its NUL, the first lowest, from `start` up to
/// `end`, where the environment's start, which go on up to `env_end`.
/// What `/proc/<pid>/cmdline` and `environ` read, as Linux's
/// `mm->arg_start`, `arg_end` (`env_start`) and `env_end`.
pub fn argStrings(top: u64, a: Args) struct { start: u64, end: u64, env_end: u64 } {
    const env_end: u64 = top - (a.execfn.len + 1 + platform.len + 1 + a.random.len);
    var env_len: u64 = 0;
    for (a.envp) |s| env_len += s.len + 1;
    var len: u64 = 0;
    for (a.argv) |s| len += s.len + 1;
    return .{ .start = env_end - env_len - len, .end = env_end - env_len, .env_end = env_end };
}

/// Copy `s` and a terminating NUL to just below `at`, move `at` down, and
/// return the address the string has in the new address space.
fn pushString(mem: []u8, at: *usize, base: u64, s: []const u8) u64 {
    at.* -= s.len + 1;
    @memcpy(mem[at.*..][0..s.len], s);
    mem[at.* + s.len] = 0;
    return base + at.*;
}

fn putWord(mem: []u8, at: usize, value: u64) void {
    std.mem.writeInt(u64, mem[at..][0..8], value, .little);
}

const Writer = struct {
    mem: []u8,
    at: usize,

    fn word(self: *Writer, value: u64) void {
        std.mem.writeInt(u64, self.mem[self.at..][0..8], value, .little);
        self.at += 8;
    }
};
