//! `vnc-resize`: ask QEMU to resize one of its displays, as a VNC
//! viewer whose window was resized asks it: through QEMU's VNC server
//! (`-vnc unix:SOCKET,display=ID,head=N`), with RFB's `SetDesktopSize`.
//! QEMU gives the new size to the display's device (virtio-gpu: the
//! output's size, and its EDID's preferred mode), which tells the guest.
//! A display the host did not show until then is shown from then on.
//! What the QEMU scenarios with virtio-gpu (`scripts/test-qemu.sh`)
//! resize its outputs with, where no window of QEMU's is there to
//! resize.
//!
//!   vnc-resize SOCKET WIDTH HEIGHT
//!
//! Exits with 0 once QEMU has the request, 1 if it could not be sent
//! (or QEMU refused it), 2 for wrong arguments. Linux only, with the
//! system calls themselves, as the other tools.

const std = @import("std");
const linux = std.os.linux;

fn out(comptime fmt: []const u8, args: anytype) void {
    var buf: [256]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "vnc-resize: " ++ fmt ++ "\n", args) catch return;
    _ = linux.write(2, line.ptr, line.len);
}

fn failed(rc: usize) bool {
    return @as(isize, @bitCast(rc)) < 0;
}

/// Read exactly `buf.len` bytes, waiting at most 10 s for each part.
fn readAll(fd: i32, buf: []u8) bool {
    var got: usize = 0;
    while (got < buf.len) {
        var pfd = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        if (linux.poll(&pfd, 1, 10_000) != 1) return false;
        const n = linux.read(fd, buf[got..].ptr, buf.len - got);
        if (failed(n) or n == 0) return false;
        got += n;
    }
    return true;
}

fn writeAll(fd: i32, bytes: []const u8) bool {
    var sent: usize = 0;
    while (sent < bytes.len) {
        const n = linux.write(fd, bytes[sent..].ptr, bytes.len - sent);
        if (failed(n)) return false;
        sent += n;
    }
    return true;
}

/// RFB's messages, big-endian.
const SET_ENCODINGS = 2;
const UPDATE_REQUEST = 3;
const SET_DESKTOP_SIZE = 251;
const ENCODING_RAW: i32 = 0;
/// The pseudo-encoding a viewer that can resize the desktop names.
const ENCODING_EXT_DESKTOP_SIZE: i32 = -308;

/// The `SetDesktopSize` message for one screen of `w` by `h`.
pub fn setDesktopSize(w: u16, h: u16) [24]u8 {
    var m: [24]u8 = @splat(0);
    m[0] = SET_DESKTOP_SIZE;
    std.mem.writeInt(u16, m[2..4], w, .big);
    std.mem.writeInt(u16, m[4..6], h, .big);
    m[6] = 1; // one screen
    // The screen: id 0 at (0, 0), the whole desktop, no flags.
    std.mem.writeInt(u16, m[16..18], w, .big);
    std.mem.writeInt(u16, m[18..20], h, .big);
    return m;
}

fn resize(fd: i32, w: u16, h: u16) bool {
    // The protocol's version: 3.8.
    var version: [12]u8 = undefined;
    if (!readAll(fd, &version) or !std.mem.startsWith(u8, &version, "RFB ")) return false;
    if (!writeAll(fd, "RFB 003.008\n")) return false;
    // Security: none (QEMU's VNC server as the scenarios start it).
    var count: [1]u8 = undefined;
    if (!readAll(fd, &count) or count[0] == 0) return false;
    var types: [255]u8 = undefined;
    if (!readAll(fd, types[0..count[0]])) return false;
    if (std.mem.indexOfScalar(u8, types[0..count[0]], 1) == null) {
        out("the server asks for a password", .{});
        return false;
    }
    if (!writeAll(fd, &[_]u8{1})) return false;
    var result: [4]u8 = undefined;
    if (!readAll(fd, &result) or std.mem.readInt(u32, &result, .big) != 0) return false;
    // Shared; then the server's size, pixel format and name.
    if (!writeAll(fd, &[_]u8{1})) return false;
    var init: [24]u8 = undefined;
    if (!readAll(fd, &init)) return false;
    var name: [256]u8 = undefined;
    var left = std.mem.readInt(u32, init[20..24], .big);
    while (left > 0) {
        const n = @min(left, name.len);
        if (!readAll(fd, name[0..n])) return false;
        left -= @intCast(n);
    }
    out("{d}x{d} now, asking for {d}x{d}", .{ std.mem.readInt(u16, init[0..2], .big), std.mem.readInt(u16, init[2..4], .big), w, h });
    // That this viewer resizes the desktop, then the size.
    var enc: [12]u8 = @splat(0);
    enc[0] = SET_ENCODINGS;
    std.mem.writeInt(u16, enc[2..4], 2, .big);
    std.mem.writeInt(i32, enc[4..8], ENCODING_RAW, .big);
    std.mem.writeInt(i32, enc[8..12], ENCODING_EXT_DESKTOP_SIZE, .big);
    if (!writeAll(fd, &enc)) return false;
    const msg = setDesktopSize(w, h);
    if (!writeAll(fd, &msg)) return false;
    // An update asked for: the server answers once it has read both
    // (an `ExtendedDesktopSize` rectangle says whether it took the size).
    var req: [10]u8 = @splat(0);
    req[0] = UPDATE_REQUEST;
    req[1] = 1;
    std.mem.writeInt(u16, req[6..8], w, .big);
    std.mem.writeInt(u16, req[8..10], h, .big);
    if (!writeAll(fd, &req)) return false;
    var reply: [4]u8 = undefined;
    return readAll(fd, &reply);
}

pub fn main(init: std.process.Init.Minimal) u8 {
    const argv = init.args.vector;
    if (argv.len != 4) {
        out("usage: vnc-resize SOCKET WIDTH HEIGHT", .{});
        return 2;
    }
    const path = std.mem.span(argv[1]);
    const w = std.fmt.parseInt(u16, std.mem.span(argv[2]), 10) catch return 2;
    const h = std.fmt.parseInt(u16, std.mem.span(argv[3]), 10) catch return 2;
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    if (path.len >= addr.path.len) return 2;
    @memcpy(addr.path[0..path.len], path);
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (failed(rc)) return 1;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    if (failed(linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un)))) {
        out("{s}: cannot connect", .{path});
        return 1;
    }
    if (!resize(fd, w, h)) {
        out("{s}: the server did not take the request", .{path});
        return 1;
    }
    return 0;
}
