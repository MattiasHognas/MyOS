//! Host tests for what `desktop` reads and works out (`app/desktop.zig`):
//! the list built into the program and the lines a list refuses, the
//! packages an install brought from `dpkg-query`'s lists before and
//! after, the lines of apt's that are shown, niri's default
//! configuration found among a binary's bytes and given foot, a group's
//! number and a person's name, and what a removal works out: what a
//! simulated purge or autoremove would take, which packages it marks,
//! and what a package that stays needs. Fetching, apt and niri itself
//! are the QEMU scenario `desktop_niri`'s.

const std = @import("std");
const dk = @import("desktop");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

const BUILT_IN = @embedFile("niri_list");

fn sha(bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}

test "the built-in list: niri 26.04 from MyOS's release, Mesa from trixie-backports, what niri's default configuration starts" {
    var l: dk.List = .{};
    try dk.parse(BUILT_IN, &l);
    try expectEqualStrings("niri", l.name);
    try expectEqualStrings("26.04", l.version);
    try expectEqualStrings("https://github.com/MattiasHognas/MyOS/releases/download/niri-26.04/niri", l.url);
    try expect(l.size > 1 << 20);
    try expectEqual(@as(u64, 27264), l.config_size);
    try expect(std.mem.startsWith(u8, l.backports, "http://snapshot.debian.org/archive/debian/"));
    var from_backports: usize = 0;
    for (l.packageList()) |p| {
        if (p.backports) from_backports += 1;
        // Mesa's own packages all from backports: they depend on each
        // other at exactly their own version.
        if (std.mem.eql(u8, p.name, "mesa-libgallium") or std.mem.eql(u8, p.name, "libgbm1") or
            std.mem.eql(u8, p.name, "libgl1-mesa-dri") or std.mem.eql(u8, p.name, "libegl-mesa0")) try expect(p.backports);
    }
    try expectEqual(@as(usize, 4), from_backports);
    for ([_][]const u8{ "udev", "seatd", "foot", "waybar", "fuzzel", "dbus-daemon", "dbus-bin", "adwaita-icon-theme", "fonts-dejavu-core", "fonts-font-awesome", "libwayland-server0" }) |want| {
        var found = false;
        for (l.packageList()) |p| found = found or std.mem.eql(u8, p.name, want);
        try expect(found);
    }
}

test "the release's version is tools/niri's" {
    var l: dk.List = .{};
    try dk.parse(BUILT_IN, &l);
    const versions = @embedFile("tools_versions");
    const at = std.mem.indexOf(u8, versions, "\nNIRI_VERSION=").? + "\nNIRI_VERSION=".len;
    const end = std.mem.indexOfScalarPos(u8, versions, at, '\n').?;
    try expectEqualStrings(versions[at..end], l.version);
    var url_buf: [128]u8 = undefined;
    try expect(std.mem.endsWith(u8, l.url, try std.fmt.bufPrint(&url_buf, "/niri-{s}/niri", .{l.version})));
}

const GOOD =
    \\# a comment
    \\desktop niri 1.0
    \\binary https://example.org/niri 10 0000000000000000000000000000000000000000000000000000000000000000
    \\config 5 1111111111111111111111111111111111111111111111111111111111111111
    \\backports http://example.org/debian/
    \\package foot
    \\package libgbm1 backports
    \\
;

test "a list is read: its lines, and a package from backports" {
    var l: dk.List = .{};
    try dk.parse(GOOD, &l);
    try expectEqual(@as(u64, 10), l.size);
    try expectEqual(@as(usize, 2), l.n_packages);
    try expect(!l.packages[0].backports);
    try expect(l.packages[1].backports);
    var buf: [256]u8 = undefined;
    try expectEqualStrings("deb [check-valid-until=no] http://example.org/debian trixie-backports main\n", try dk.backportsLine(&buf, l.backports));
}

test "the lines a list refuses" {
    var l: dk.List = .{};
    const head = "desktop niri 1.0\nbinary https://e/n 10 0000000000000000000000000000000000000000000000000000000000000000\nconfig 5 1111111111111111111111111111111111111111111111111111111111111111\nbackports http://e/d\n";
    try expectError(error.BadLine, dk.parse(head ++ "package foot extra\n", &l));
    try expectError(error.BadLine, dk.parse(head ++ "package foot\npackage foot\n", &l));
    try expectError(error.BadLine, dk.parse(head ++ "package -foot\n", &l));
    try expectError(error.BadLine, dk.parse(head ++ "package fo'ot\n", &l));
    try expectError(error.BadLine, dk.parse(head ++ "desktop again 2\npackage foot\n", &l));
    try expectError(error.BadLine, dk.parse(head ++ "nonsense\n", &l));
    try expectError(error.Incomplete, dk.parse(head, &l));
    try expectError(error.BadLine, dk.parse("binary ftp://e/n 10 0000000000000000000000000000000000000000000000000000000000000000\n", &l));
    try expectError(error.BadLine, dk.parse("binary https://e/n 10 00\n", &l));
    try expectError(error.BadLine, dk.parse("backports http://e/d main\n", &l));
    try expectError(error.Incomplete, dk.parse("package foot\n", &l));
    // The line said is the one refused.
    try expectError(error.BadLine, dk.parse(head ++ "nonsense\n", &l));
    try expectEqual(@as(usize, 5), l.bad_line);
}

test "the packages an install brought: installed after, not before" {
    const before =
        \\install ok installed base-files
        \\install ok installed libc6
        \\deinstall ok config-files foot
        \\
    ;
    const after =
        \\install ok installed base-files
        \\install ok installed foot
        \\install ok installed libc6
        \\install ok installed seatd
        \\deinstall ok config-files old
        \\hold ok installed held
        \\install ok half-configured broken
        \\
    ;
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try expectEqual(@as(usize, 3), try dk.newPackages(before, after, &w));
    try expectEqualStrings("foot\nseatd\nheld\n", w.buffered());
    try expect(dk.isInstalled(after, "libc6"));
    try expect(!dk.isInstalled(before, "foot"));
    try expect(!dk.isInstalled(after, "broken"));
    // Nothing new: nothing written.
    var w2: std.Io.Writer = .fixed(&buf);
    try expectEqual(@as(usize, 0), try dk.newPackages(after, after, &w2));
    try expectEqual(@as(usize, 0), w2.buffered().len);
}

test "apt's lines that are shown, and those that are not" {
    const pkg = dk.aptLine("Get:12 http://10.0.2.2:8000/file/debian trixie/main amd64 foot amd64 1.21.0-2 [415 kB]").?;
    try expect(pkg.kind == .fetching);
    try expectEqualStrings("foot amd64 1.21.0-2", pkg.what);
    const index = dk.aptLine("Get:1 http://snapshot.debian.org/archive/debian/20261217T000000Z trixie-backports InRelease [47.4 kB]").?;
    try expectEqualStrings("trixie-backports InRelease", index.what);
    const backport = dk.aptLine("Get:3 http://e/debian trixie-backports/main amd64 libgbm1 amd64 26.1.6-1~bpo13+1 [46.1 kB]").?;
    try expectEqualStrings("libgbm1 amd64 26.1.6-1~bpo13+1", backport.what);
    try expectEqualStrings("foot (1.21.0-2)", dk.aptLine("Setting up foot (1.21.0-2) ...").?.what);
    try expect(dk.aptLine("Unpacking seatd (0.9.1-1) ...").?.kind == .unpacking);
    try expectEqualStrings("waybar (0.12.0-1)", dk.aptLine("Removing waybar (0.12.0-1) ...").?.what);
    try expect(dk.aptLine("Purging configuration files for udev (257.9-1~deb13u1) ...").?.kind == .removing);
    try expect(dk.aptLine("Need to get 60.2 MB of archives.").?.kind == .need);
    try expectEqualStrings("Unable to locate package nope", dk.aptLine("E: Unable to locate package nope").?.what);
    try expect(dk.aptLine("W: something").?.kind == .warning);
    try expect(dk.aptLine("Reading package lists...") == null);
    try expect(dk.aptLine("Selecting previously unselected package foot.") == null);
    try expect(dk.aptLine("Get:") == null);
}

test "niri's default configuration is found among a binary's bytes by its size and SHA-256, and given foot" {
    const config = dk.CONFIG_START ++ ": https://kdl.dev\nbinds {\n    Mod+T hotkey-overlay-title=\"Open a Terminal: alacritty\" { spawn \"alacritty\"; }\n}\n";
    // A first beginning that is not it, then the configuration, then
    // the rest of the binary.
    const binary = "\x7fELF....." ++ dk.CONFIG_START ++ " (a string that is not it)" ++ config ++ "\x00more bytes";
    const found = dk.findConfig(binary, config.len, sha(config)).?;
    try expectEqualStrings(config, found);
    try expect(dk.findConfig(binary, config.len, sha("another")) == null);
    try expect(dk.findConfig(binary, binary.len, sha(config)) == null);
    try expect(dk.findConfig("no configuration", config.len, sha(config)) == null);
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try dk.withFoot(found, &w);
    const out = w.buffered();
    try expect(std.mem.startsWith(u8, out, dk.CONFIG_HEADER));
    try expect(std.mem.indexOf(u8, out, "alacritty") == null);
    try expect(std.mem.indexOf(u8, out, "Mod+T hotkey-overlay-title=\"Open a Terminal: foot\" { spawn \"foot\"; }") != null);
    try expectEqual(config.len - 2 * ("alacritty".len - "foot".len), out.len - dk.CONFIG_HEADER.len);
}

test "a group's number in /etc/group" {
    const group = "root:x:0:\nvideo:x:44:ana\nrender:x:992:\nbad:x:nope:\n";
    try expectEqual(@as(?u32, 44), dk.groupId(group, "video"));
    try expectEqual(@as(?u32, 992), dk.groupId(group, "render"));
    try expectEqual(@as(?u32, null), dk.groupId(group, "vide"));
    try expectEqual(@as(?u32, null), dk.groupId(group, "bad"));
}

test "a simulated purge: the packages it takes away, and what makes it more than those that may go" {
    const simulated =
        \\Reading package lists...
        \\The following packages will be REMOVED:
        \\  systemd* systemd-sysv*
        \\Purg systemd-sysv [257.13-1~deb13u1]
        \\Purg systemd [257.13-1~deb13u1]
        \\Remv libpam-systemd:amd64 [257.13-1~deb13u1]
        \\
    ;
    var it = dk.Removals.of(simulated);
    try expectEqualStrings("systemd-sysv", it.next().?);
    try expectEqualStrings("systemd", it.next().?);
    try expectEqualStrings("libpam-systemd", it.next().?);
    try expect(it.next() == null);
    try expect(dk.checkSimulated(simulated, false, "systemd\nsystemd-sysv\nlibpam-systemd\n") == .within);
    try expectEqualStrings("libpam-systemd", dk.checkSimulated(simulated, false, "systemd\nsystemd-sysv\n").beyond);
    try expect(dk.isListed("a\nbb\n", "bb"));
    try expect(!dk.isListed("a\nbb\n", "b"));
    // What apt said was cut off: a line that names another package may
    // be in what is missing.
    try expect(dk.checkSimulated(simulated, true, "systemd\nsystemd-sysv\nlibpam-systemd\n") == .truncated);
    // A purge that installs another package in the place of one it
    // takes away is not one that only takes away.
    const replacing =
        \\Purg systemd-sysv [257.13-1~deb13u1]
        \\Inst sysvinit-core (3.14-4 Debian:13.2/stable [amd64])
        \\Conf sysvinit-core (3.14-4 Debian:13.2/stable [amd64])
        \\
    ;
    try expectEqualStrings("sysvinit-core", dk.checkSimulated(replacing, false, "systemd-sysv\n").installs);
    // Nothing removed, nothing installed.
    try expect(dk.checkSimulated("Reading package lists...\n0 upgraded, 0 newly installed, 0 to remove and 0 not upgraded.\n", false, "") == .within);
}

test "a simulated autoremove: only what the install brought is taken, an orphan from before counted and left" {
    const simulated =
        \\Purg waybar [0.12.0-1]
        \\Purg old-orphan [1.0]
        \\Purg libgtk-3-0t64:amd64 [3.24.49-3]
        \\
    ;
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const found = try dk.removalsAmong(simulated, "foot\nwaybar\nlibgtk-3-0t64\n", &w);
    try expectEqual(@as(usize, 2), found.among);
    try expectEqual(@as(usize, 1), found.others);
    try expectEqualStrings("waybar\nlibgtk-3-0t64\n", w.buffered());
}

test "removal marks as installed for others only the list's names the install newly installed" {
    var l: dk.List = .{};
    try dk.parse(GOOD, &l);
    // The install brought foot (the list's) and libfcft4 (for foot);
    // libgbm1, the list's too, was installed before it, so it is not
    // among what it brought. A person installed grim by name since.
    const before = "install ok installed libc6\ninstall ok installed libgbm1\n";
    const now = "install ok installed libc6\ninstall ok installed libgbm1\ninstall ok installed foot\ninstall ok installed libfcft4\ninstall ok installed grim\n";
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try expectEqual(@as(usize, 1), try dk.namesToMark(l.packageList(), "foot\nlibfcft4\n", now, &w));
    try expectEqualStrings("foot\n", w.buffered());

    // The install stopped before it kept the names: they are worked out
    // from what was installed before it. grim, installed meanwhile, is
    // then among them, but is not marked: it stays the person's.
    var names_buf: [128]u8 = undefined;
    var names: std.Io.Writer = .fixed(&names_buf);
    try expectEqual(@as(usize, 3), try dk.newPackages(before, now, &names));
    try expectEqualStrings("foot\nlibfcft4\ngrim\n", names.buffered());
    var w2: std.Io.Writer = .fixed(&buf);
    try expectEqual(@as(usize, 1), try dk.namesToMark(l.packageList(), names.buffered(), now, &w2));
    try expectEqualStrings("foot\n", w2.buffered());

    // A name of the list's that is no longer installed is not marked.
    var w3: std.Io.Writer = .fixed(&buf);
    try expectEqual(@as(usize, 0), try dk.namesToMark(l.packageList(), "foot\n", before, &w3));

    // After the marking: what apt has as installed for others only may
    // go, what was asked for by name is the person's.
    const auto = "foot\nlibfcft4\n";
    var w4: std.Io.Writer = .fixed(&buf);
    try expectEqual(@as(usize, 2), try dk.installedOf(names.buffered(), now, auto, true, &w4));
    try expectEqualStrings("foot\nlibfcft4\n", w4.buffered());
    var w5: std.Io.Writer = .fixed(&buf);
    try expectEqual(@as(usize, 1), try dk.installedOf(names.buffered(), now, auto, false, &w5));
    try expectEqualStrings("grim\n", w5.buffered());
    // And one of them purged meanwhile is in neither.
    var w6: std.Io.Writer = .fixed(&buf);
    try expectEqual(@as(usize, 1), try dk.installedOf(names.buffered(), "install ok installed foot\ndeinstall ok config-files grim\n", auto, true, &w6));
}

test "what a package that stays needs, from apt-cache depends, is kept out of a purge" {
    const depends =
        \\grim
        \\  Depends: libc6
        \\  Depends: libpixman-1-0
        \\ |Depends: libjpeg62-turbo
        \\    libjpeg-dev
        \\  Depends: <libjpeg>
        \\libc6
        \\  Depends: libgcc-s1
        \\libpixman-1-0:amd64
        \\  Depends: libc6
        \\<libjpeg>
        \\libgcc-s1
        \\
    ;
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try expectEqual(@as(usize, 4), try dk.dependedOn(depends, &w));
    try expectEqualStrings("grim\nlibc6\nlibpixman-1-0\nlibgcc-s1\n", w.buffered());
    var rest_buf: [128]u8 = undefined;
    var rest: std.Io.Writer = .fixed(&rest_buf);
    try expectEqual(@as(usize, 2), try dk.namesWhere("dbus\nlibpixman-1-0\nsystemd\n", w.buffered(), false, &rest));
    try expectEqualStrings("dbus\nsystemd\n", rest.buffered());
    var held: std.Io.Writer = .fixed(&rest_buf);
    try expectEqual(@as(usize, 1), try dk.namesWhere("dbus\nlibpixman-1-0\nsystemd\n", w.buffered(), true, &held));
    try expectEqualStrings("libpixman-1-0\n", held.buffered());
}

test "another niri's default configuration is found by how it begins and where its braces close" {
    const config = dk.CONFIG_START ++ ": https://kdl.dev\n// a brace in a comment: }\ninput {\n    keyboard {\n        xkb { layout \"us}\" }\n    }\n}\nbinds {\n    Mod+T { spawn \"alacritty\"; }\n}\n";
    // As the binary carries it: text before it, and other text right
    // after it, up to a byte that is not text's.
    const binary = "\x7fELF\x00unexpected property `default-config.kdl" ++ config ++ "default config must not have includes\nerror {\x00\x01more";
    try expectEqualStrings(config, dk.findConfigByMarks(binary).?);
    // Text after it that closes a brace of its own is not taken for its
    // end: the braces up to there are not all closed.
    const tricky = "\x00" ++ config ++ "other {\n}\n}\n\x00";
    try expectEqualStrings(config ++ "other {\n}\n", dk.findConfigByMarks(tricky).?);
    try expect(dk.findConfigByMarks("\x7fELF no configuration here") == null);
    try expect(dk.findConfigByMarks(dk.CONFIG_START ++ "\nbinds {\n    never closed\n\x00") == null);
}

test "a person's name in /etc/passwd, for the command that adds them to the groups" {
    const passwd = "root:x:0:0:root:/root:/bin/bash\nana:x:1000:1000::/home/ana:/bin/bash\nbad:x:nope:1::/:/bin/sh\nbob:x:1001:1001::/home/bob:/bin/bash\n";
    try expectEqualStrings("ana", dk.userName(passwd, 1000).?);
    try expectEqualStrings("bob", dk.userName(passwd, 1001).?);
    try expectEqualStrings("root", dk.userName(passwd, 0).?);
    try expect(dk.userName(passwd, 1002) == null);
}
