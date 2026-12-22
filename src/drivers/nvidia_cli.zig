//! What the NVIDIA driver's program (`nvidia_main.zig`) is told from
//! outside, apart from the card: its command line, and the signals that
//! end it. Kept from the program so that the host tests hold both.

const std = @import("std");

pub const USAGE = "usage: nvidia [--check | --pattern] [--trace] [--trace-regs] /dev/bus/pci/<address>";

pub const Options = struct {
    /// Which argument names the device's node.
    path: usize = 0,
    /// Every call to GSP-RM said (`--trace`; `--trace-regs` says them too).
    trace_calls: bool = false,
    /// Every register access said (`--trace-regs`).
    trace_regs: bool = false,
    /// The card and the files only looked at (`--check`).
    check: bool = false,
    /// The driver's own picture shown, nothing served (`--pattern`).
    pattern: bool = false,
};

/// The command line (`args[0]` the program's name) as options, or null
/// for one the usage line does not allow: no device or more than one, a
/// word it does not know, `--check` together with `--pattern`.
pub fn parse(args: []const []const u8) ?Options {
    var o: Options = .{};
    var have_path = false;
    if (args.len < 2) return null;
    for (args[1..], 1..) |s, i| {
        if (std.mem.eql(u8, s, "--trace")) {
            o.trace_calls = true;
        } else if (std.mem.eql(u8, s, "--trace-regs")) {
            o.trace_calls = true;
            o.trace_regs = true;
        } else if (std.mem.eql(u8, s, "--check")) {
            o.check = true;
        } else if (std.mem.eql(u8, s, "--pattern")) {
            o.pattern = true;
        } else if (s.len != 0 and s[0] != '-' and !have_path) {
            o.path = i;
            have_path = true;
        } else return null;
    }
    if (!have_path or (o.check and o.pattern)) return null;
    return o;
}

/// The signals that end the driver as its user asks (Ctrl+C, `kill`, the
/// terminal gone): Linux's numbers for `SIGHUP`, `SIGINT` and `SIGTERM`.
pub const END_SIGNALS = [_]u6{ 1, 2, 15 };

/// The driver told to end. A signal's handler sets it (one store, all a
/// handler does); the driver's waits read it: the bring-up stops at its
/// next step, the serving loop returns, and the card is let go of as at
/// any other end. Told again, nothing more happens: letting go is bounded
/// in time and runs to its end.
pub const Stop = struct {
    signal: std.atomic.Value(u32) = .init(0),

    pub fn ask(s: *Stop, sig: u32) void {
        s.signal.store(if (sig == 0) 15 else sig, .release);
    }

    pub fn asked(s: *const Stop) bool {
        return s.signal.load(.acquire) != 0;
    }

    /// The signal that asked, 0 when none did.
    pub fn by(s: *const Stop) u32 {
        return s.signal.load(.acquire);
    }
};

pub fn signalName(sig: u32) []const u8 {
    return switch (sig) {
        1 => "SIGHUP",
        2 => "SIGINT",
        15 => "SIGTERM",
        else => "a signal",
    };
}
