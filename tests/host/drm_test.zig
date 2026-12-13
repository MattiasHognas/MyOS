//! Host tests of the DRM uAPI (`src/kernel/drm/uapi.zig`) and of the
//! mode-setting core's rules (`src/kernel/drm/kms.zig`).
//!
//! The ioctl numbers, sizes and offsets below are literals printed by a C
//! program compiled against Linux's own `drm/drm.h`, `drm/drm_mode.h` and
//! `drm/drm_fourcc.h` (the host's kernel headers, `zig cc`), so a
//! structure laid out differently from Linux's fails here.

const std = @import("std");
const testing = std.testing;
const expectEqual = testing.expectEqual;

const kms = @import("drm_kms");
const uapi = kms.uapi;
const E = @import("abi").E;

test "ioctl numbers are Linux's" {
    const R = uapi.IOCTL;
    const want = [_]struct { u32, u32 }{
        .{ R.VERSION, 0xc0406400 },
        .{ R.GET_UNIQUE, 0xc0106401 },
        .{ R.GET_MAGIC, 0x80046402 },
        .{ R.GET_CAP, 0xc010640c },
        .{ R.SET_CLIENT_CAP, 0x4010640d },
        .{ R.SET_VERSION, 0xc0106407 },
        .{ R.SET_MASTER, 0x0000641e },
        .{ R.DROP_MASTER, 0x0000641f },
        .{ R.AUTH_MAGIC, 0x40046411 },
        .{ R.GEM_CLOSE, 0x40086409 },
        .{ R.PRIME_HANDLE_TO_FD, 0xc00c642d },
        .{ R.PRIME_FD_TO_HANDLE, 0xc00c642e },
        .{ R.WAIT_VBLANK, 0xc018643a },
        .{ R.MODE_GETRESOURCES, 0xc04064a0 },
        .{ R.MODE_GETCRTC, 0xc06864a1 },
        .{ R.MODE_SETCRTC, 0xc06864a2 },
        .{ R.MODE_CURSOR, 0xc01c64a3 },
        .{ R.MODE_GETGAMMA, 0xc02064a4 },
        .{ R.MODE_SETGAMMA, 0xc02064a5 },
        .{ R.MODE_GETENCODER, 0xc01464a6 },
        .{ R.MODE_GETCONNECTOR, 0xc05064a7 },
        .{ R.MODE_GETPROPERTY, 0xc04064aa },
        .{ R.MODE_SETPROPERTY, 0xc01064ab },
        .{ R.MODE_GETPROPBLOB, 0xc01064ac },
        .{ R.MODE_GETFB, 0xc01c64ad },
        .{ R.MODE_ADDFB, 0xc01c64ae },
        .{ R.MODE_RMFB, 0xc00464af },
        .{ R.MODE_PAGE_FLIP, 0xc01864b0 },
        .{ R.MODE_DIRTYFB, 0xc01864b1 },
        .{ R.MODE_CREATE_DUMB, 0xc02064b2 },
        .{ R.MODE_MAP_DUMB, 0xc01064b3 },
        .{ R.MODE_DESTROY_DUMB, 0xc00464b4 },
        .{ R.MODE_GETPLANERESOURCES, 0xc01064b5 },
        .{ R.MODE_GETPLANE, 0xc02064b6 },
        .{ R.MODE_SETPLANE, 0xc03064b7 },
        .{ R.MODE_ADDFB2, 0xc06864b8 },
        .{ R.MODE_OBJ_GETPROPERTIES, 0xc02064b9 },
        .{ R.MODE_OBJ_SETPROPERTY, 0xc01864ba },
        .{ R.MODE_CURSOR2, 0xc02464bb },
    };
    for (want) |w| try expectEqual(w[1], w[0]);
    try expectEqual(0xBC, uapi.NR.MODE_ATOMIC);
    try expectEqual(0xCE, uapi.NR.MODE_GETFB2);
}

test "structures have Linux's sizes and layouts" {
    const sizes = [_]struct { usize, usize }{
        .{ @sizeOf(uapi.Version), 64 },
        .{ @sizeOf(uapi.Unique), 16 },
        .{ @sizeOf(uapi.Auth), 4 },
        .{ @sizeOf(uapi.GetCap), 16 },
        .{ @sizeOf(uapi.SetClientCap), 16 },
        .{ @sizeOf(uapi.SetVersion), 16 },
        .{ @sizeOf(uapi.GemClose), 8 },
        .{ @sizeOf(uapi.PrimeHandle), 12 },
        .{ @sizeOf(uapi.WaitVblank), 24 },
        .{ @sizeOf(uapi.CardRes), 64 },
        .{ @sizeOf(uapi.ModeInfo), 68 },
        .{ @sizeOf(uapi.Crtc), 104 },
        .{ @sizeOf(uapi.GetEncoder), 20 },
        .{ @sizeOf(uapi.GetConnector), 80 },
        .{ @sizeOf(uapi.PropertyEnum), 40 },
        .{ @sizeOf(uapi.GetProperty), 64 },
        .{ @sizeOf(uapi.ConnectorSetProperty), 16 },
        .{ @sizeOf(uapi.ObjGetProperties), 32 },
        .{ @sizeOf(uapi.ObjSetProperty), 24 },
        .{ @sizeOf(uapi.GetBlob), 16 },
        .{ @sizeOf(uapi.FbCmd), 28 },
        .{ @sizeOf(uapi.FbCmd2), 104 },
        .{ @sizeOf(uapi.FbDirtyCmd), 24 },
        .{ @sizeOf(uapi.ClipRect), 8 },
        .{ @sizeOf(uapi.CrtcPageFlip), 24 },
        .{ @sizeOf(uapi.CreateDumb), 32 },
        .{ @sizeOf(uapi.MapDumb), 16 },
        .{ @sizeOf(uapi.DestroyDumb), 4 },
        .{ @sizeOf(uapi.GetPlaneRes), 16 },
        .{ @sizeOf(uapi.GetPlane), 32 },
        .{ @sizeOf(uapi.SetPlane), 48 },
        .{ @sizeOf(uapi.Cursor), 28 },
        .{ @sizeOf(uapi.Cursor2), 36 },
        .{ @sizeOf(uapi.CrtcLut), 32 },
        .{ @sizeOf(uapi.Event), 8 },
        .{ @sizeOf(uapi.EventVblank), 32 },
        .{ @sizeOf(uapi.FormatModifierBlob), 24 },
        .{ @sizeOf(uapi.FormatModifier), 24 },
    };
    for (sizes, 0..) |s, i| {
        if (s[0] != s[1]) std.debug.print("structure {d}: {d} bytes, Linux's {d}\n", .{ i, s[0], s[1] });
        try expectEqual(s[1], s[0]);
    }
    const offsets = [_]struct { usize, usize }{
        .{ @offsetOf(uapi.Version, "name_len"), 16 },
        .{ @offsetOf(uapi.Version, "name"), 24 },
        .{ @offsetOf(uapi.Version, "date_len"), 32 },
        .{ @offsetOf(uapi.Version, "desc"), 56 },
        .{ @offsetOf(uapi.CardRes, "count_fbs"), 32 },
        .{ @offsetOf(uapi.CardRes, "min_width"), 48 },
        .{ @offsetOf(uapi.ModeInfo, "vrefresh"), 24 },
        .{ @offsetOf(uapi.ModeInfo, "flags"), 28 },
        .{ @offsetOf(uapi.ModeInfo, "type"), 32 },
        .{ @offsetOf(uapi.ModeInfo, "name"), 36 },
        .{ @offsetOf(uapi.Crtc, "count_connectors"), 8 },
        .{ @offsetOf(uapi.Crtc, "crtc_id"), 12 },
        .{ @offsetOf(uapi.Crtc, "fb_id"), 16 },
        .{ @offsetOf(uapi.Crtc, "x"), 20 },
        .{ @offsetOf(uapi.Crtc, "gamma_size"), 28 },
        .{ @offsetOf(uapi.Crtc, "mode_valid"), 32 },
        .{ @offsetOf(uapi.Crtc, "mode"), 36 },
        .{ @offsetOf(uapi.GetConnector, "count_modes"), 32 },
        .{ @offsetOf(uapi.GetConnector, "encoder_id"), 44 },
        .{ @offsetOf(uapi.GetConnector, "connector_id"), 48 },
        .{ @offsetOf(uapi.GetConnector, "connection"), 60 },
        .{ @offsetOf(uapi.GetConnector, "mm_width"), 64 },
        .{ @offsetOf(uapi.GetConnector, "subpixel"), 72 },
        .{ @offsetOf(uapi.GetProperty, "prop_id"), 16 },
        .{ @offsetOf(uapi.GetProperty, "flags"), 20 },
        .{ @offsetOf(uapi.GetProperty, "name"), 24 },
        .{ @offsetOf(uapi.GetProperty, "count_values"), 56 },
        .{ @offsetOf(uapi.GetProperty, "count_enum_blobs"), 60 },
        .{ @offsetOf(uapi.ObjGetProperties, "count_props"), 16 },
        .{ @offsetOf(uapi.ObjGetProperties, "obj_type"), 24 },
        .{ @offsetOf(uapi.ObjSetProperty, "obj_id"), 12 },
        .{ @offsetOf(uapi.FbCmd, "pitch"), 12 },
        .{ @offsetOf(uapi.FbCmd, "handle"), 24 },
        .{ @offsetOf(uapi.FbCmd2, "handles"), 20 },
        .{ @offsetOf(uapi.FbCmd2, "pitches"), 36 },
        .{ @offsetOf(uapi.FbCmd2, "offsets"), 52 },
        .{ @offsetOf(uapi.FbCmd2, "modifier"), 72 },
        .{ @offsetOf(uapi.CrtcPageFlip, "user_data"), 16 },
        .{ @offsetOf(uapi.CreateDumb, "handle"), 16 },
        .{ @offsetOf(uapi.CreateDumb, "size"), 24 },
        .{ @offsetOf(uapi.GetPlane, "possible_crtcs"), 12 },
        .{ @offsetOf(uapi.GetPlane, "count_format_types"), 20 },
        .{ @offsetOf(uapi.GetPlane, "format_type_ptr"), 24 },
        .{ @offsetOf(uapi.SetPlane, "crtc_x"), 16 },
        .{ @offsetOf(uapi.SetPlane, "src_x"), 32 },
        .{ @offsetOf(uapi.EventVblank, "user_data"), 8 },
        .{ @offsetOf(uapi.EventVblank, "tv_sec"), 16 },
        .{ @offsetOf(uapi.EventVblank, "sequence"), 24 },
        .{ @offsetOf(uapi.EventVblank, "crtc_id"), 28 },
        .{ @offsetOf(uapi.FormatModifier, "offset"), 8 },
        .{ @offsetOf(uapi.FormatModifier, "modifier"), 16 },
    };
    for (offsets, 0..) |o, i| {
        if (o[0] != o[1]) std.debug.print("offset {d}: {d}, Linux's {d}\n", .{ i, o[0], o[1] });
        try expectEqual(o[1], o[0]);
    }
}

test "constants are Linux's" {
    try expectEqual(0x34325258, uapi.FORMAT.XRGB8888);
    try expectEqual(0x34325241, uapi.FORMAT.ARGB8888);
    try expectEqual(0xcccccccc, uapi.OBJECT.CRTC);
    try expectEqual(0xeeeeeeee, uapi.OBJECT.PLANE);
    try expectEqual(0x40, uapi.PROP.OBJECT);
    try expectEqual(0x00780000, uapi.MODE_FLAG.PIC_AR_MASK);
    try expectEqual(0x0007c000, uapi.MODE_FLAG.@"3D_MASK");
    try expectEqual(0x00020000, uapi.MODE_FLAG.@"3D_MAX");
    try expectEqual(0xf, uapi.PAGE_FLIP.FLAGS);
    try expectEqual(0xc, uapi.PAGE_FLIP.TARGET);
    try expectEqual(0x3, uapi.FB_DIRTY.FLAGS);
}

const screen: kms.Screen = .{ .width = 1280, .height = 800 };

test "the screen's one mode, as simpledrm makes it" {
    const m = kms.mode(screen);
    try expectEqual(61440, m.clock);
    try expectEqual(60, m.vrefresh);
    try expectEqual(1280, m.htotal);
    try expectEqual(800, m.vsync_end);
    try expectEqual(uapi.MODE_TYPE.DRIVER | uapi.MODE_TYPE.PREFERRED, m.type);
    try testing.expectEqualStrings("1280x800", std.mem.sliceTo(&m.name, 0));
    try expectEqual(null, kms.checkMode(&m, screen, false));
    try expectEqual(338, kms.millimetres(1280));
    try expectEqual(211, kms.millimetres(800));
}

test "dumb buffers: pitch, size, and what is refused" {
    const d = kms.dumb(1280, 800, 32).ok;
    try expectEqual(5120, d.pitch);
    try expectEqual(5120 * 800, d.size);
    try expectEqual(4096, kms.dumb(1, 1, 32).ok.size); // whole pages
    try expectEqual(3840, kms.dumb(1280, 1, 24).ok.pitch);
    try expectEqual(1, kms.dumb(1, 1, 1).ok.pitch);
    try expectEqual(E.INVAL, kms.dumb(0, 800, 32).err);
    try expectEqual(E.INVAL, kms.dumb(1280, 0, 32).err);
    try expectEqual(E.INVAL, kms.dumb(1280, 800, 0).err);
    try expectEqual(E.INVAL, kms.dumb(0x4000_0000, 2, 32).err); // a pitch past 32 bits
    try expectEqual(E.INVAL, kms.dumb(65536, 65536, 32).err); // a size past 32 bits
    try expectEqual(E.INVAL, kms.dumb(1, 1, std.math.maxInt(u32)).err);
}

fn goodFb() uapi.FbCmd2 {
    var c: uapi.FbCmd2 = .{ .width = 1280, .height = 800, .pixel_format = uapi.FORMAT.XRGB8888 };
    c.handles[0] = 1;
    c.pitches[0] = 5120;
    return c;
}

test "ADDFB2's checks, in Linux's order" {
    var c = goodFb();
    try expectEqual(null, kms.checkFb(&c, screen));
    c.flags = 4;
    try expectEqual(E.INVAL, kms.checkFb(&c, screen).?);
    c = goodFb();
    c.width = 1279; // less than the screen: simpledrm's least
    try expectEqual(E.INVAL, kms.checkFb(&c, screen).?);
    c = goodFb();
    c.height = 4097;
    try expectEqual(E.INVAL, kms.checkFb(&c, screen).?);
    c = goodFb();
    c.width = 4096;
    c.pitches[0] = 4096 * 4;
    try expectEqual(null, kms.checkFb(&c, screen)); // larger, up to 4096
    c = goodFb();
    c.pixel_format = 0x12345678;
    try expectEqual(E.INVAL, kms.checkFb(&c, screen).?);
    c = goodFb();
    c.handles[0] = 0;
    try expectEqual(E.INVAL, kms.checkFb(&c, screen).?);
    c = goodFb();
    c.pitches[0] = 5116;
    try expectEqual(E.INVAL, kms.checkFb(&c, screen).?);
    c = goodFb();
    c.offsets[0] = 0xFFFF_0000; // past 32 bits with the rows
    try expectEqual(E.RANGE, kms.checkFb(&c, screen).?);
    c = goodFb();
    c.modifier[0] = 1;
    try expectEqual(E.INVAL, kms.checkFb(&c, screen).?); // a modifier without the flag
    c = goodFb();
    c.handles[1] = 7; // left over by an old program: no matter without the flag
    try expectEqual(null, kms.checkFb(&c, screen));
    c.flags = uapi.FB.MODIFIERS;
    try expectEqual(E.INVAL, kms.checkFb(&c, screen).?);
    c.handles[1] = 0;
    try expectEqual(null, kms.checkFb(&c, screen)); // linear, said
    c.modifier[0] = 0x0100000000000001; // a tiling the plane does not take
    try expectEqual(E.INVAL, kms.checkFb(&c, screen).?);
    c = goodFb();
    c.pixel_format = uapi.FORMAT.ARGB8888; // known, but not the plane's
    try expectEqual(E.INVAL, kms.checkFb(&c, screen).?);
    c = goodFb();
    try testing.expect(kms.bufferHolds(&c, 5120 * 800));
    try testing.expect(!kms.bufferHolds(&c, 5120 * 800 - 1));
    c.offsets[0] = 4096;
    try testing.expect(!kms.bufferHolds(&c, 5120 * 800));
}

test "ADDFB's formats from depth and bits per pixel" {
    try expectEqual(uapi.FORMAT.XRGB8888, kms.legacyFormat(32, 24).?);
    try expectEqual(uapi.FORMAT.ARGB8888, kms.legacyFormat(32, 32).?);
    try expectEqual(uapi.FORMAT.RGB565, kms.legacyFormat(16, 16).?);
    try expectEqual(uapi.FORMAT.C8, kms.legacyFormat(8, 8).?);
    try expectEqual(null, kms.legacyFormat(32, 16));
    try expectEqual(null, kms.legacyFormat(12, 12));
}

test "a mode for SETCRTC: what is no mode, and what is not the screen's" {
    const good = kms.mode(screen);
    var m = good;
    m.clock = 0;
    try expectEqual(E.INVAL, kms.checkMode(&m, screen, false).?);
    m = good;
    m.clock = 0x8000_0000;
    try expectEqual(E.RANGE, kms.checkMode(&m, screen, false).?);
    m = good;
    m.hsync_start = 1000;
    try expectEqual(E.INVAL, kms.checkMode(&m, screen, false).?);
    m = good;
    m.vtotal = 799;
    try expectEqual(E.INVAL, kms.checkMode(&m, screen, false).?);
    m = good;
    m.hdisplay = 1024;
    m.hsync_start = 1024;
    m.hsync_end = 1024;
    m.htotal = 1024;
    try expectEqual(E.INVAL, kms.checkMode(&m, screen, false).?); // simpledrm has one size
    m = good;
    m.flags = 1 << 19; // 4:3, not asked for
    try expectEqual(E.INVAL, kms.checkMode(&m, screen, false).?);
    try expectEqual(null, kms.checkMode(&m, screen, true));
    m.flags = 5 << 19; // no such ratio
    try expectEqual(E.INVAL, kms.checkMode(&m, screen, true).?);
    m = good;
    m.flags = 1 << 10; // `BCAST`: no flag a mode may have
    try expectEqual(E.INVAL, kms.checkMode(&m, screen, false).?);
    m = good;
    m.type = 0xFF; // what a mode may not say is cut, not refused
    try expectEqual(null, kms.checkMode(&m, screen, false));
    try expectEqual(uapi.MODE_TYPE.ALL, kms.keptMode(&m).type);
}

test "a framebuffer must cover the mode from where it is shown" {
    const m = kms.mode(screen);
    try expectEqual(null, kms.checkViewport(&m, 0, 0, 1280, 800));
    try expectEqual(null, kms.checkViewport(&m, 100, 50, 1380, 850));
    try expectEqual(E.NOSPC, kms.checkViewport(&m, 101, 0, 1380, 850).?);
    try expectEqual(E.NOSPC, kms.checkViewport(&m, 0, 0, 1280, 799).?);
}

test "PAGE_FLIP's flags" {
    try expectEqual(null, kms.checkFlip(uapi.PAGE_FLIP.EVENT, 0));
    try expectEqual(null, kms.checkFlip(0, 0));
    try expectEqual(E.INVAL, kms.checkFlip(0x10, 0).?);
    try expectEqual(E.INVAL, kms.checkFlip(0, 1).?);
    try expectEqual(E.INVAL, kms.checkFlip(uapi.PAGE_FLIP.ASYNC, 0).?);
    try expectEqual(E.INVAL, kms.checkFlip(uapi.PAGE_FLIP.TARGET_RELATIVE, 0).?);
}

test "what drm_ioctl copies in and out" {
    const own = uapi.IOCTL.MODE_GETCRTC;
    try expectEqual(kms.Sizes{ .in = 104, .out = 104, .kernel = 104 }, kms.sizes(own, own));
    // An older, shorter structure: the rest is zeroes.
    const shorter = uapi.ioc(3, 0xA1, 64);
    try expectEqual(kms.Sizes{ .in = 64, .out = 64, .kernel = 104 }, kms.sizes(shorter, own));
    // A longer one: copied whole, both ways.
    const longer = uapi.ioc(3, 0xA1, 128);
    try expectEqual(kms.Sizes{ .in = 128, .out = 128, .kernel = 128 }, kms.sizes(longer, own));
    // Only what both directions say.
    try expectEqual(kms.Sizes{ .in = 0, .out = 4, .kernel = 4 }, kms.sizes(uapi.IOCTL.GET_MAGIC, uapi.IOCTL.GET_MAGIC));
    try expectEqual(kms.Sizes{ .in = 16, .out = 0, .kernel = 16 }, kms.sizes(uapi.ioc(1, 0x0c, 16), uapi.IOCTL.GET_CAP));
    // `TCGETS` (`isatty`) is number 1, `GET_UNIQUE`, with no size.
    try expectEqual(kms.Sizes{ .in = 0, .out = 0, .kernel = 16 }, kms.sizes(0x5401, uapi.IOCTL.GET_UNIQUE));
    try expectEqual(uapi.IOCTL.MODE_PAGE_FLIP, kms.ownRequest(0xB0).?);
    try expectEqual(null, kms.ownRequest(0xBC));
}

test "who may call what" {
    try expectEqual(kms.Need.master, kms.need(uapi.nrOf(uapi.IOCTL.MODE_SETCRTC)).?);
    try expectEqual(kms.Need.master, kms.need(uapi.nrOf(uapi.IOCTL.MODE_PAGE_FLIP)).?);
    try expectEqual(kms.Need.master, kms.need(uapi.nrOf(uapi.IOCTL.AUTH_MAGIC)).?);
    try expectEqual(kms.Need.anyone, kms.need(uapi.nrOf(uapi.IOCTL.MODE_CREATE_DUMB)).?);
    try expectEqual(kms.Need.anyone, kms.need(uapi.nrOf(uapi.IOCTL.MODE_ADDFB2)).?);
    try expectEqual(kms.Need.anyone, kms.need(uapi.nrOf(uapi.IOCTL.SET_MASTER)).?);
    try expectEqual(kms.Need.authenticated, kms.need(uapi.nrOf(uapi.IOCTL.PRIME_HANDLE_TO_FD)).?);
    try expectEqual(null, kms.need(uapi.NR.MODE_ATOMIC));
    try expectEqual(null, kms.need(uapi.NR.GEM_FLINK));
    try expectEqual(null, kms.need(0x40)); // a driver's own: simpledrm has none
    try expectEqual(E.ACCES, kms.permit(.master, false, true).?);
    try expectEqual(null, kms.permit(.master, true, true));
    try expectEqual(E.ACCES, kms.permit(.authenticated, false, false).?);
    try expectEqual(null, kms.permit(.anyone, false, false));
}

test "DRM master: the first opener, SET_MASTER and DROP_MASTER, close" {
    var m: kms.Master = .{};
    var a: kms.Opener = .{ .id = 1, .pid = 10 };
    var b: kms.Opener = .{ .id = 2, .pid = 20 };
    m.opened(&a, false);
    m.opened(&b, false);
    try testing.expect(m.isMaster(&a));
    try testing.expect(a.authenticated and a.was_master);
    try testing.expect(!m.isMaster(&b) and !b.authenticated);
    // Not master before, no CAP_SYS_ADMIN: refused, by anyone.
    try expectEqual(E.ACCES, m.set(&b, 20, false).?);
    try expectEqual(E.ACCES, m.drop(&b, 20, false).?);
    // With it, but another is master.
    try expectEqual(E.BUSY, m.set(&b, 20, true).?);
    try expectEqual(E.INVAL, m.drop(&b, 20, true).?);
    // Master again is nothing; another process may not drop it.
    try expectEqual(null, m.set(&a, 10, false));
    try expectEqual(E.ACCES, m.drop(&a, 11, false).?);
    try expectEqual(null, m.drop(&a, 10, false));
    try expectEqual(E.INVAL, m.drop(&a, 10, false).?);
    try expectEqual(null, m.set(&b, 20, true));
    try testing.expect(m.isMaster(&b) and b.was_master);
    // Closed: nobody is; the first again takes it back, as its process.
    try testing.expect(m.closed(&b));
    try testing.expect(!m.closed(&a));
    try expectEqual(null, m.set(&a, 10, false));
    // A file opened with CAP_SYS_ADMIN while another is master.
    var c: kms.Opener = .{ .id = 3, .pid = 30 };
    m.opened(&c, true);
    try testing.expect(!m.isMaster(&c) and c.authenticated and !c.was_master);
}

test "client capabilities" {
    var c: kms.ClientCaps = .{};
    try expectEqual(E.OPNOTSUPP, c.set(uapi.CLIENT_CAP.ATOMIC, 1).?);
    try expectEqual(E.INVAL, c.set(uapi.CLIENT_CAP.UNIVERSAL_PLANES, 2).?);
    try expectEqual(E.INVAL, c.set(uapi.CLIENT_CAP.WRITEBACK_CONNECTORS, 1).?);
    try expectEqual(E.INVAL, c.set(99, 1).?);
    try expectEqual(null, c.set(uapi.CLIENT_CAP.UNIVERSAL_PLANES, 1));
    try testing.expect(c.universal_planes);
    try expectEqual(null, c.set(uapi.CLIENT_CAP.UNIVERSAL_PLANES, 0));
    try testing.expect(!c.universal_planes);
}

test "capabilities and SET_VERSION" {
    try expectEqual(1, kms.capability(uapi.CAP.DUMB_BUFFER).?);
    try expectEqual(24, kms.capability(uapi.CAP.DUMB_PREFERRED_DEPTH).?);
    try expectEqual(1, kms.capability(uapi.CAP.TIMESTAMP_MONOTONIC).?);
    try expectEqual(0, kms.capability(uapi.CAP.PRIME).?);
    try expectEqual(1, kms.capability(uapi.CAP.CRTC_IN_VBLANK_EVENT).?);
    try expectEqual(null, kms.capability(0x15)); // newer than 6.1
    var v: uapi.SetVersion = .{ .drm_di_major = 1, .drm_di_minor = 4, .drm_dd_major = -1, .drm_dd_minor = 0 };
    try expectEqual(null, kms.setVersion(&v));
    try expectEqual(uapi.SetVersion{ .drm_di_major = 1, .drm_di_minor = 4, .drm_dd_major = 1, .drm_dd_minor = 0 }, v);
    v = .{ .drm_di_major = 1, .drm_di_minor = 5, .drm_dd_major = -1, .drm_dd_minor = 0 };
    try expectEqual(E.INVAL, kms.setVersion(&v).?);
    try expectEqual(1, v.drm_dd_major); // said all the same
    v = .{ .drm_di_major = -1, .drm_di_minor = 0, .drm_dd_major = 2, .drm_dd_minor = 0 };
    try expectEqual(E.INVAL, kms.setVersion(&v).?);
}

test "the events of a file: in order, 4096 bytes of them, one put back first" {
    var q: kms.Events = .{};
    var n: u64 = 0;
    while (q.push(kms.flipEvent(n, kms.ID.CRTC, 0))) n += 1;
    try expectEqual(4096 / 32, n);
    try expectEqual(0, q.pop().?.user_data);
    try expectEqual(1, q.pop().?.user_data);
    q.putBack(kms.flipEvent(1, kms.ID.CRTC, 0));
    try expectEqual(1, q.pop().?.user_data);
    for (2..n) |i| try expectEqual(i, q.pop().?.user_data);
    try expectEqual(null, q.pop());
    try testing.expect(q.empty());
    const e = kms.flipEvent(7, 32, 5 * std.time.ns_per_s + 250 * std.time.ns_per_us + 999);
    try expectEqual(uapi.EVENT_FLIP_COMPLETE, e.base.type);
    try expectEqual(32, e.base.length);
    try expectEqual(5, e.tv_sec);
    try expectEqual(250, e.tv_usec);
    try expectEqual(0, e.sequence);
    try expectEqual(32, e.crtc_id);
}

test "the objects and their properties" {
    try expectEqual(uapi.OBJECT.CRTC, kms.fixedType(kms.ID.CRTC).?);
    try expectEqual(uapi.OBJECT.PROPERTY, kms.fixedType(kms.ID.PROP_DPMS).?);
    try expectEqual(uapi.OBJECT.BLOB, kms.fixedType(kms.ID.BLOB_IN_FORMATS).?);
    try expectEqual(null, kms.fixedType(kms.ID.FIRST_FB));
    try testing.expect(kms.typeMatches(uapi.OBJECT.ANY, uapi.OBJECT.PLANE));
    try testing.expect(!kms.typeMatches(uapi.OBJECT.CRTC, uapi.OBJECT.PLANE));
    try expectEqual(5, kms.propsOf(uapi.OBJECT.CONNECTOR).?.len);
    try expectEqual(0, kms.propsOf(uapi.OBJECT.CRTC).?.len);
    try expectEqual(null, kms.propsOf(uapi.OBJECT.ENCODER));
    try expectEqual(null, kms.propsOf(uapi.OBJECT.FB));
    const dpms = kms.propById(kms.ID.PROP_DPMS).?;
    try testing.expectEqualStrings("DPMS", dpms.name);
    try expectEqual(4, dpms.enums.len);
    try testing.expectEqualStrings("Off", dpms.enums[3].name);
    const t = kms.propById(kms.propsOf(uapi.OBJECT.PLANE).?[0]).?;
    try testing.expectEqualStrings("type", t.name);
    try expectEqual(uapi.PROP.ENUM | uapi.PROP.IMMUTABLE, t.flags);
    // No property says it is atomic: this device has no atomic commits.
    for (kms.props) |p| try expectEqual(0, p.flags & uapi.PROP.ATOMIC);
}

test "the plane's IN_FORMATS blob" {
    const b = &kms.in_formats_blob;
    try expectEqual(56, b.len);
    const head = std.mem.bytesToValue(uapi.FormatModifierBlob, b[0..24]);
    try expectEqual(uapi.FormatModifierBlob{ .version = 1, .flags = 0, .count_formats = 1, .formats_offset = 24, .count_modifiers = 1, .modifiers_offset = 32 }, head);
    try expectEqual(uapi.FORMAT.XRGB8888, std.mem.readInt(u32, b[24..28], .little));
    const m = std.mem.bytesToValue(uapi.FormatModifier, b[32..56]);
    try expectEqual(uapi.FormatModifier{ .formats = 1, .offset = 0, .pad = 0, .modifier = uapi.FORMAT_MOD_LINEAR }, m);
}

test "numbers given as Linux's idr gives them" {
    try expectEqual(35, kms.lowestFree(&.{}, 35));
    try expectEqual(36, kms.lowestFree(&.{ 35, 37 }, 35));
    try expectEqual(1, kms.lowestFree(&.{ 2, 3 }, 1));
    try expectEqual(9, kms.fieldCopy(9, 100));
    try expectEqual(4, kms.fieldCopy(9, 4));
}
