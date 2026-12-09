//! Host tests for what `net-peer --serve` answers a path with
//! (`tools/net-peer/served.zig`): the files of the "userland" scenario's
//! archives, flat and laid out as Debian's own.

const std = @import("std");
const served = @import("net_peer_served");
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

test "a file by its name, in the directory or below it" {
    var buf: [256]u8 = undefined;
    try expectEqualStrings("alpha_1.0_amd64.deb", served.answer("/file/alpha_1.0_amd64.deb", &buf).file);
    // What apt asks of `deb http://host/file ./`.
    try expectEqualStrings("Packages", served.answer("/file/./Packages", &buf).file);
    // And of `deb http://host/file/debian trixie main`.
    try expectEqualStrings("debian/dists/trixie/InRelease", served.answer("/file/debian/dists/trixie/InRelease", &buf).file);
    try expectEqualStrings(
        "debian/dists/trixie/main/binary-amd64/by-hash/SHA256/7778d3e3f303b7ddb8ce0fe7c8d57473a076c6bf2e8f241f75421d2396352498",
        served.answer("/file/debian/dists/trixie/main/binary-amd64/by-hash/SHA256/7778d3e3f303b7ddb8ce0fe7c8d57473a076c6bf2e8f241f75421d2396352498", &buf).file,
    );
}

test "a name apt wrote with %XX is the file's own" {
    var buf: [256]u8 = undefined;
    try expectEqualStrings(
        "debian/pool/main/c/curl/curl_8.14.1-2+deb13u5_amd64.deb",
        served.answer("/file/debian/pool/main/c/curl/curl_8.14.1-2%2bdeb13u5_amd64.deb", &buf).file,
    );
    try expectEqualStrings("a~b", served.answer("/file/a%7Eb", &buf).file);
    try expect(served.answer("/file/a%7", &buf) == .none);
    try expect(served.answer("/file/a%zzb", &buf) == .none);
    try expect(served.answer("/file/a%00b", &buf) == .none);
    // A dot or a slash written so is still one.
    try expect(served.answer("/file/%2e%2e/secret", &buf) == .none);
    try expect(served.answer("/file/a%2f%2e%2e%2fb", &buf) == .none);
}

test "a package of the pool is moved to its file" {
    var buf: [256]u8 = undefined;
    try expectEqualStrings("dash_0.5.12-12_amd64.deb", served.answer("/pool/dash_0.5.12-12_amd64.deb", &buf).moved);
    try expect(served.answer("/pool/main/d/dash.deb", &buf) == .none);
    try expect(served.answer("/pool/", &buf) == .none);
    try expect(served.answer("/pool/./dash.deb", &buf) == .none);
}

test "what is no file of the directory" {
    var buf: [256]u8 = undefined;
    for ([_][]const u8{
        "",            "/",           "/file",               "/file/",
        "/file/.",     "/file/..",    "/file/../etc/passwd", "/file/a/../b",
        "/file/a//b",  "/file/a/",    "/file/.hidden",       "/file/a/.hidden",
        "/file/./",    "/file/././a", "/other/a",            "/files/a",
        "/file/a?x=1", "file/a",
    }) |path| try expect(served.answer(path, &buf) == .none);
    // A name longer than there is room for.
    var small: [4]u8 = undefined;
    try expect(served.answer("/file/abcde", &small) == .none);
    try expectEqualStrings("abcd", served.answer("/file/abcd", &small).file);
}
