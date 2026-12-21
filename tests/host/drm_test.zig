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
        .{ R.MODE_ATOMIC, 0xc03864bc },
        .{ R.MODE_CREATEPROPBLOB, 0xc01064bd },
        .{ R.MODE_DESTROYPROPBLOB, 0xc00464be },
        .{ R.MODE_GETFB2, 0xc06864ce },
    };
    for (want) |w| try expectEqual(w[1], w[0]);
    try expectEqual(0x0a, uapi.NR.GEM_FLINK);
    try expectEqual(0x0b, uapi.NR.GEM_OPEN);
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
        .{ @sizeOf(uapi.Atomic), 56 },
        .{ @sizeOf(uapi.CreateBlob), 16 },
        .{ @sizeOf(uapi.DestroyBlob), 4 },
        .{ @sizeOf(uapi.ModeRect), 16 },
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
        .{ @offsetOf(uapi.Atomic, "flags"), 0 },
        .{ @offsetOf(uapi.Atomic, "count_objs"), 4 },
        .{ @offsetOf(uapi.Atomic, "objs_ptr"), 8 },
        .{ @offsetOf(uapi.Atomic, "count_props_ptr"), 16 },
        .{ @offsetOf(uapi.Atomic, "props_ptr"), 24 },
        .{ @offsetOf(uapi.Atomic, "prop_values_ptr"), 32 },
        .{ @offsetOf(uapi.Atomic, "reserved"), 40 },
        .{ @offsetOf(uapi.Atomic, "user_data"), 48 },
        .{ @offsetOf(uapi.CreateBlob, "data"), 0 },
        .{ @offsetOf(uapi.CreateBlob, "length"), 8 },
        .{ @offsetOf(uapi.CreateBlob, "blob_id"), 12 },
        .{ @offsetOf(uapi.ModeRect, "x2"), 8 },
        .{ @offsetOf(uapi.ModeRect, "y2"), 12 },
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
    try expectEqual(0x100, uapi.ATOMIC.TEST_ONLY);
    try expectEqual(0x200, uapi.ATOMIC.NONBLOCK);
    try expectEqual(0x400, uapi.ATOMIC.ALLOW_MODESET);
    try expectEqual(0x703, uapi.ATOMIC.FLAGS);
    try expectEqual(0x80000000, uapi.PROP.ATOMIC);
    try expectEqual(0x80, uapi.PROP.SIGNED_RANGE);
    try expectEqual(0xffc0, uapi.PROP.EXTENDED_TYPE);
    try expectEqual(3, uapi.CLIENT_CAP.ATOMIC);
    try expectEqual(5, uapi.CLIENT_CAP.WRITEBACK_CONNECTORS);
    try expectEqual(0xfbfbfbfb, uapi.OBJECT.FB);
    try expectEqual(0xbbbbbbbb, uapi.OBJECT.BLOB);
    try expectEqual(0, uapi.LINK_STATUS.GOOD);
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
    try expectEqual(null, kms.checkLegacyMode(&m, false));
    try testing.expect(kms.modeFits(&m, screen));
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

test "a mode from a program: what is no mode, and what is not the screen's" {
    const good = kms.mode(screen);
    var m = good;
    m.clock = 0;
    try expectEqual(E.INVAL, kms.convertMode(&m).?);
    m = good;
    m.clock = 0x8000_0000;
    try expectEqual(E.RANGE, kms.convertMode(&m).?);
    m = good;
    m.vrefresh = 0x8000_0000;
    try expectEqual(E.RANGE, kms.convertMode(&m).?);
    m = good;
    m.hsync_start = 1000;
    try expectEqual(E.INVAL, kms.convertMode(&m).?);
    m = good;
    m.vtotal = 799;
    try expectEqual(E.INVAL, kms.convertMode(&m).?);
    m = good;
    m.hdisplay = 1024;
    m.hsync_start = 1024;
    m.hsync_end = 1024;
    m.htotal = 1024;
    // A mode, but simpledrm has one size: the CRTC's own check says so,
    // later than the others.
    try expectEqual(null, kms.convertMode(&m));
    try expectEqual(null, kms.checkLegacyMode(&m, false));
    try testing.expect(!kms.modeFits(&m, screen));
    m = good;
    m.vdisplay = 801;
    m.vsync_start = 801;
    m.vsync_end = 801;
    m.vtotal = 801;
    try testing.expect(!kms.modeFits(&m, screen));
    m = good;
    m.htotal = 1700; // other timings, the same size
    try testing.expect(kms.modeFits(&m, screen));
    m = good;
    m.flags = 1 << 19; // 4:3: for SETCRTC only from a file that asked
    try expectEqual(E.INVAL, kms.checkLegacyMode(&m, false).?);
    try expectEqual(null, kms.checkLegacyMode(&m, true));
    try expectEqual(null, kms.convertMode(&m)); // a blob may say it
    m.flags = 5 << 19; // no such ratio
    try expectEqual(E.INVAL, kms.checkLegacyMode(&m, true).?);
    try expectEqual(E.INVAL, kms.convertMode(&m).?);
    m = good;
    m.flags = 1 << 10; // `BCAST`: no flag a mode may have
    try expectEqual(E.INVAL, kms.convertMode(&m).?);
    m = good;
    m.flags = 9 << 14; // past the last 3D layout
    try expectEqual(E.INVAL, kms.convertMode(&m).?);
    m = good;
    m.type = 0xFF; // what a mode may not say is cut, not refused
    try expectEqual(null, kms.convertMode(&m));
    try expectEqual(uapi.MODE_TYPE.ALL, kms.keptMode(&m).type);
    // The name ends, and nothing is kept after its end.
    m = good;
    @memset(&m.name, 'x');
    try expectEqual(0, kms.keptMode(&m).name[31]);
    m.name[4] = 0;
    const k = kms.keptMode(&m);
    try testing.expectEqualStrings("xxxx", std.mem.sliceTo(&k.name, 0));
    for (k.name[4..]) |ch| try expectEqual(0, ch);
    m = good;
    m.vrefresh = 1;
    try expectEqual(60, kms.keptMode(&m).vrefresh);
}

test "modes that are the same to the hardware (drm_mode_equal)" {
    const a = kms.mode(screen);
    var b = a;
    try testing.expect(kms.modesEqual(&a, &b));
    @memcpy(b.name[0..5], "other");
    b.type = uapi.MODE_TYPE.USERDEF;
    b.vrefresh = 59;
    try testing.expect(kms.modesEqual(&a, &b)); // name, type and the rate said do not count
    inline for (.{ "hdisplay", "hsync_start", "hsync_end", "htotal", "hskew", "vdisplay", "vsync_start", "vsync_end", "vtotal", "vscan" }) |field| {
        b = a;
        @field(b, field) += 1;
        try testing.expect(!kms.modesEqual(&a, &b));
    }
    b = a;
    b.flags = uapi.MODE_FLAG.PHSYNC;
    try testing.expect(!kms.modesEqual(&a, &b));
    b.flags = 1 << 14; // a 3D layout
    try testing.expect(!kms.modesEqual(&a, &b));
    b.flags = 1 << 19; // an aspect ratio
    try testing.expect(!kms.modesEqual(&a, &b));
    // Clocks by their period in whole picoseconds: 61440 kHz and
    // 61439 kHz are both 16276 ps, 61441 kHz is 16275.
    b = a;
    b.clock = 61439;
    try testing.expect(kms.modesEqual(&a, &b));
    b.clock = 61441;
    try testing.expect(!kms.modesEqual(&a, &b));
    b.clock = 0;
    try testing.expect(!kms.modesEqual(&a, &b));
    const none: uapi.ModeInfo = .{};
    try testing.expect(kms.modesEqual(&none, &none));
    try testing.expect(!kms.modesEqual(&none, &a));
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
    try expectEqual(uapi.IOCTL.MODE_ATOMIC, kms.ownRequest(0xBC).?);
    try expectEqual(uapi.IOCTL.MODE_GETFB2, kms.ownRequest(0xCE).?);
    try expectEqual(null, kms.ownRequest(uapi.NR.GEM_FLINK));
    // An atomic commit is longer than what `ioctl` keeps on its stack.
    try expectEqual(kms.Sizes{ .in = 56, .out = 56, .kernel = 56 }, kms.sizes(uapi.IOCTL.MODE_ATOMIC, uapi.IOCTL.MODE_ATOMIC));
}

test "who may call what" {
    try expectEqual(kms.Need.master, kms.need(uapi.nrOf(uapi.IOCTL.MODE_SETCRTC)).?);
    try expectEqual(kms.Need.master, kms.need(uapi.nrOf(uapi.IOCTL.MODE_PAGE_FLIP)).?);
    try expectEqual(kms.Need.master, kms.need(uapi.nrOf(uapi.IOCTL.AUTH_MAGIC)).?);
    try expectEqual(kms.Need.anyone, kms.need(uapi.nrOf(uapi.IOCTL.MODE_CREATE_DUMB)).?);
    try expectEqual(kms.Need.anyone, kms.need(uapi.nrOf(uapi.IOCTL.MODE_ADDFB2)).?);
    try expectEqual(kms.Need.anyone, kms.need(uapi.nrOf(uapi.IOCTL.SET_MASTER)).?);
    try expectEqual(kms.Need.authenticated, kms.need(uapi.nrOf(uapi.IOCTL.PRIME_HANDLE_TO_FD)).?);
    try expectEqual(kms.Need.master, kms.need(uapi.nrOf(uapi.IOCTL.MODE_ATOMIC)).?);
    try expectEqual(kms.Need.master, kms.need(uapi.nrOf(uapi.IOCTL.MODE_OBJ_SETPROPERTY)).?);
    try expectEqual(kms.Need.anyone, kms.need(uapi.nrOf(uapi.IOCTL.MODE_CREATEPROPBLOB)).?);
    try expectEqual(kms.Need.anyone, kms.need(uapi.nrOf(uapi.IOCTL.MODE_DESTROYPROPBLOB)).?);
    try expectEqual(kms.Need.anyone, kms.need(uapi.nrOf(uapi.IOCTL.MODE_GETFB2)).?);
    try expectEqual(kms.Need.anyone, kms.need(uapi.nrOf(uapi.IOCTL.MODE_GETPROPBLOB)).?);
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
    try expectEqual(E.INVAL, c.set(uapi.CLIENT_CAP.UNIVERSAL_PLANES, 2, false).?);
    try expectEqual(E.INVAL, c.set(uapi.CLIENT_CAP.STEREO_3D, 2, false).?);
    try expectEqual(E.INVAL, c.set(uapi.CLIENT_CAP.ASPECT_RATIO, 2, false).?);
    try expectEqual(E.INVAL, c.set(99, 1, false).?);
    try expectEqual(E.INVAL, c.set(0, 1, false).?);
    try expectEqual(null, c.set(uapi.CLIENT_CAP.UNIVERSAL_PLANES, 1, false));
    try testing.expect(c.universal_planes);
    try expectEqual(null, c.set(uapi.CLIENT_CAP.UNIVERSAL_PLANES, 0, false));
    try testing.expect(!c.universal_planes);
    // Writeback connectors only after atomic commits.
    try expectEqual(E.INVAL, c.set(uapi.CLIENT_CAP.WRITEBACK_CONNECTORS, 1, false).?);
    // Atomic commits: 0, 1 or 2, and universal planes and aspect ratios
    // come and go with them.
    try expectEqual(E.INVAL, c.set(uapi.CLIENT_CAP.ATOMIC, 3, false).?);
    try testing.expect(c.atomic == 0 and !c.universal_planes and !c.aspect_ratio);
    try expectEqual(null, c.set(uapi.CLIENT_CAP.ATOMIC, 1, false));
    try testing.expect(c.atomic == 1 and c.universal_planes and c.aspect_ratio);
    try expectEqual(E.INVAL, c.set(uapi.CLIENT_CAP.WRITEBACK_CONNECTORS, 2, false).?);
    try expectEqual(null, c.set(uapi.CLIENT_CAP.WRITEBACK_CONNECTORS, 1, false));
    try testing.expect(c.writeback);
    try expectEqual(null, c.set(uapi.CLIENT_CAP.ATOMIC, 2, false));
    try expectEqual(2, c.atomic);
    try expectEqual(null, c.set(uapi.CLIENT_CAP.ATOMIC, 0, false));
    try testing.expect(c.atomic == 0 and !c.universal_planes and !c.aspect_ratio);
    // A program whose name begins with an X is refused 1, not 2 or 0.
    try expectEqual(E.OPNOTSUPP, c.set(uapi.CLIENT_CAP.ATOMIC, 1, true).?);
    try expectEqual(0, c.atomic);
    try expectEqual(null, c.set(uapi.CLIENT_CAP.ATOMIC, 2, true));
    try expectEqual(null, c.set(uapi.CLIENT_CAP.ATOMIC, 0, true));
    try expectEqual(E.INVAL, c.set(uapi.CLIENT_CAP.ATOMIC, 3, true).?);
    try expectEqual(null, c.set(uapi.CLIENT_CAP.UNIVERSAL_PLANES, 1, true));
}

test "capabilities and SET_VERSION" {
    try expectEqual(1, kms.capability(uapi.CAP.DUMB_BUFFER).?);
    try expectEqual(24, kms.capability(uapi.CAP.DUMB_PREFERRED_DEPTH).?);
    try expectEqual(1, kms.capability(uapi.CAP.TIMESTAMP_MONOTONIC).?);
    try expectEqual(uapi.PRIME_CAP.IMPORT | uapi.PRIME_CAP.EXPORT, kms.capability(uapi.CAP.PRIME).?);
    try expectEqual(1, kms.capability(uapi.CAP.CRTC_IN_VBLANK_EVENT).?);
    try expectEqual(null, kms.capability(0x15)); // newer than 6.1
    var named = false;
    var v: uapi.SetVersion = .{ .drm_di_major = 1, .drm_di_minor = 4, .drm_dd_major = -1, .drm_dd_minor = 0 };
    try expectEqual(null, kms.setVersion(&v, &named));
    try expectEqual(uapi.SetVersion{ .drm_di_major = 1, .drm_di_minor = 4, .drm_dd_major = 1, .drm_dd_minor = 0 }, v);
    try testing.expect(named); // 1.1 or later: the master is named
    named = false;
    v = .{ .drm_di_major = 1, .drm_di_minor = 5, .drm_dd_major = -1, .drm_dd_minor = 0 };
    try expectEqual(E.INVAL, kms.setVersion(&v, &named).?);
    try expectEqual(1, v.drm_dd_major); // said all the same
    try testing.expect(!named);
    v = .{ .drm_di_major = -1, .drm_di_minor = 0, .drm_dd_major = 2, .drm_dd_minor = 0 };
    try expectEqual(E.INVAL, kms.setVersion(&v, &named).?);
    try testing.expect(!named);
    // 1.0 names nothing; 1.1 with a driver version that is not this
    // one's still does, as on Linux, and is refused.
    v = .{ .drm_di_major = 1, .drm_di_minor = 0, .drm_dd_major = -1, .drm_dd_minor = 0 };
    try expectEqual(null, kms.setVersion(&v, &named));
    try testing.expect(!named);
    v = .{ .drm_di_major = 1, .drm_di_minor = 1, .drm_dd_major = 2, .drm_dd_minor = 0 };
    try expectEqual(E.INVAL, kms.setVersion(&v, &named).?);
    try testing.expect(named);
}

test "DRM master: the master a file belongs to, whose name GET_UNIQUE gives" {
    var m: kms.Master = .{};
    var a: kms.Opener = .{ .id = 1, .pid = 10 };
    var b: kms.Opener = .{ .id = 2, .pid = 20 };
    m.opened(&a, false);
    m.opened(&b, false);
    // Opened while a is master: of a's master.
    try testing.expect(a.group != 0 and b.group == a.group);
    // Master dropped, and taken by b, which never was: a master of its
    // own, not yet named.
    a.unique = true;
    b.unique = true;
    try expectEqual(null, m.drop(&a, 10, false));
    try expectEqual(null, m.set(&b, 20, true));
    try testing.expect(b.group != a.group and !b.unique);
    var c: kms.Opener = .{ .id = 3, .pid = 30 };
    m.opened(&c, false);
    try expectEqual(b.group, c.group);
    // b gives it up and a takes it back: a's own again, with its name.
    try expectEqual(null, m.drop(&b, 20, false));
    try expectEqual(null, m.set(&a, 10, false));
    try testing.expect(a.group == 1 and a.unique);
    try expectEqual(a.group, m.group);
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
    try expectEqual(uapi.OBJECT.PLANE, kms.fixedType(31).?);
    try expectEqual(uapi.OBJECT.BLOB, kms.fixedType(32).?);
    try expectEqual(uapi.OBJECT.CRTC, kms.fixedType(33).?);
    try expectEqual(uapi.OBJECT.ENCODER, kms.fixedType(34).?);
    try expectEqual(uapi.OBJECT.CONNECTOR, kms.fixedType(35).?);
    for (1..31) |id| try expectEqual(uapi.OBJECT.PROPERTY, kms.fixedType(@intCast(id)).?);
    try expectEqual(null, kms.fixedType(0));
    try expectEqual(null, kms.fixedType(kms.ID.FIRST_FREE));
    try expectEqual(36, kms.ID.FIRST_FREE);
    try testing.expect(kms.typeMatches(uapi.OBJECT.ANY, uapi.OBJECT.PLANE));
    try testing.expect(!kms.typeMatches(uapi.OBJECT.CRTC, uapi.OBJECT.PLANE));

    // Every property Linux 6.1 makes for a device, by its number (the
    // order `drm_mode_config_init` makes them in), name and flags.
    const RANGE = 0x2;
    const IMMUTABLE = 0x4;
    const ENUM = 0x8;
    const BLOB = 0x10;
    const OBJECT = 0x40;
    const SIGNED = 0x80;
    const ATOMIC = 0x80000000;
    const want = [_]struct { []const u8, u32, usize }{
        .{ "EDID", BLOB | IMMUTABLE, 0 },
        .{ "DPMS", ENUM, 4 },
        .{ "PATH", BLOB | IMMUTABLE, 0 },
        .{ "TILE", BLOB | IMMUTABLE, 0 },
        .{ "link-status", ENUM, 2 },
        .{ "non-desktop", RANGE | IMMUTABLE, 2 },
        .{ "HDR_OUTPUT_METADATA", BLOB, 0 },
        .{ "type", ENUM | IMMUTABLE, 3 },
        .{ "SRC_X", RANGE | ATOMIC, 2 },
        .{ "SRC_Y", RANGE | ATOMIC, 2 },
        .{ "SRC_W", RANGE | ATOMIC, 2 },
        .{ "SRC_H", RANGE | ATOMIC, 2 },
        .{ "CRTC_X", SIGNED | ATOMIC, 2 },
        .{ "CRTC_Y", SIGNED | ATOMIC, 2 },
        .{ "CRTC_W", RANGE | ATOMIC, 2 },
        .{ "CRTC_H", RANGE | ATOMIC, 2 },
        .{ "FB_ID", OBJECT | ATOMIC, 1 },
        .{ "IN_FENCE_FD", SIGNED | ATOMIC, 2 },
        .{ "OUT_FENCE_PTR", RANGE | ATOMIC, 2 },
        .{ "CRTC_ID", OBJECT | ATOMIC, 1 },
        .{ "FB_DAMAGE_CLIPS", BLOB | ATOMIC, 0 },
        .{ "ACTIVE", RANGE | ATOMIC, 2 },
        .{ "MODE_ID", BLOB | ATOMIC, 0 },
        .{ "VRR_ENABLED", RANGE, 2 },
        .{ "DEGAMMA_LUT", BLOB, 0 },
        .{ "DEGAMMA_LUT_SIZE", RANGE | IMMUTABLE, 2 },
        .{ "CTM", BLOB, 0 },
        .{ "GAMMA_LUT", BLOB, 0 },
        .{ "GAMMA_LUT_SIZE", RANGE | IMMUTABLE, 2 },
        .{ "IN_FORMATS", BLOB | IMMUTABLE, 0 },
    };
    try expectEqual(want.len, kms.props.len);
    for (want, 1..) |w, id| {
        const p = kms.propById(@intCast(id)).?;
        try expectEqual(id, p.id);
        try testing.expectEqualStrings(w[0], p.name);
        try expectEqual(w[1], p.flags);
        try expectEqual(w[2], p.values.len);
        try testing.expect(p.name.len < uapi.PROP_NAME_LEN);
    }
    try expectEqual(null, kms.propById(0));
    try expectEqual(null, kms.propById(31));
    // The bounds of the ranges, and what the object properties name.
    try expectEqual(0xFFFF_FFFF, kms.propById(kms.ID.PROP_SRC_W).?.values[1]);
    try expectEqual(0x7FFF_FFFF, kms.propById(kms.ID.PROP_CRTC_W).?.values[1]);
    try expectEqual(0xFFFF_FFFF_8000_0000, kms.propById(kms.ID.PROP_CRTC_X).?.values[0]);
    try expectEqual(0x7FFF_FFFF, kms.propById(kms.ID.PROP_CRTC_X).?.values[1]);
    try expectEqual(0xFFFF_FFFF_FFFF_FFFF, kms.propById(kms.ID.PROP_IN_FENCE_FD).?.values[0]);
    try expectEqual(0xfbfbfbfb, kms.propById(kms.ID.PROP_FB_ID).?.values[0]);
    try expectEqual(0xcccccccc, kms.propById(kms.ID.PROP_CRTC_ID).?.values[0]);
    try expectEqual(1, kms.propById(kms.ID.PROP_ACTIVE).?.values[1]);
    const dpms = kms.propById(kms.ID.PROP_DPMS).?;
    try expectEqual(4, dpms.enums.len);
    try testing.expectEqualStrings("Off", dpms.enums[3].name);

    // What each object has, in Linux's order, and what a file that has
    // not asked for atomic commits is shown of it.
    const names = struct {
        fn of(obj_type: u32, atomic: bool, out: *[16][]const u8) [][]const u8 {
            var n: usize = 0;
            for (kms.propsOf(obj_type).?) |id| {
                if (!kms.listed(id, atomic)) continue;
                out[n] = kms.propById(id).?.name;
                n += 1;
            }
            return out[0..n];
        }
    };
    var buf: [16][]const u8 = undefined;
    const expectNames = struct {
        fn f(have: []const []const u8, wanted: []const []const u8) !void {
            try expectEqual(wanted.len, have.len);
            for (wanted, have) |w, h| try testing.expectEqualStrings(w, h);
        }
    }.f;
    try expectNames(names.of(uapi.OBJECT.CONNECTOR, false, &buf), &.{ "EDID", "DPMS", "link-status", "non-desktop", "TILE" });
    try expectNames(names.of(uapi.OBJECT.CONNECTOR, true, &buf), &.{ "EDID", "DPMS", "link-status", "non-desktop", "TILE", "CRTC_ID" });
    try expectNames(names.of(uapi.OBJECT.PLANE, false, &buf), &.{ "type", "IN_FORMATS" });
    try expectNames(names.of(uapi.OBJECT.PLANE, true, &buf), &.{ "type", "FB_ID", "IN_FENCE_FD", "CRTC_ID", "CRTC_X", "CRTC_Y", "CRTC_W", "CRTC_H", "SRC_X", "SRC_Y", "SRC_W", "SRC_H", "IN_FORMATS", "FB_DAMAGE_CLIPS" });
    try expectNames(names.of(uapi.OBJECT.CRTC, false, &buf), &.{"VRR_ENABLED"});
    try expectNames(names.of(uapi.OBJECT.CRTC, true, &buf), &.{ "ACTIVE", "MODE_ID", "VRR_ENABLED" });
    try expectEqual(null, kms.propsOf(uapi.OBJECT.ENCODER));
    try expectEqual(null, kms.propsOf(uapi.OBJECT.FB));
    try expectEqual(null, kms.propsOf(uapi.OBJECT.BLOB));
    try expectEqual(null, kms.propsOf(uapi.OBJECT.PROPERTY));
    try testing.expect(kms.hasProp(uapi.OBJECT.PLANE, kms.ID.PROP_FB_ID));
    try testing.expect(!kms.hasProp(uapi.OBJECT.CRTC, kms.ID.PROP_FB_ID));
    try testing.expect(!kms.hasProp(uapi.OBJECT.CRTC, kms.ID.PROP_OUT_FENCE_PTR)); // no sync files
    try testing.expect(!kms.hasProp(uapi.OBJECT.CRTC, kms.ID.PROP_GAMMA_LUT)); // simpledrm has no gamma table
    try testing.expect(!kms.hasProp(uapi.OBJECT.ENCODER, kms.ID.PROP_CRTC_ID));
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

// The state and its commits. Framebuffers and blobs as the device would
// answer for them.

const FB_SCREEN = 40; // the screen's size
const FB_LARGE = 41; // larger
const FB_ARGB = 42; // a format the plane does not take
const BLOB_MODE = 50; // the screen's mode
const BLOB_MODE_AGAIN = 51; // the same, in another blob
const BLOB_MODE_TIMINGS = 52; // the screen's size, other timings
const BLOB_MODE_SMALL = 53; // a mode of another size
const BLOB_SHORT = 54; // a byte short of a mode
const BLOB_NO_MODE = 55; // as long as a mode, with no clock
const BLOB_DAMAGE = 56; // two rectangles
const BLOB_DAMAGE_EMPTY = 57; // one of them empty
const BLOB_CLOCK = 58; // a clock past INT_MAX
const BLOB_DAMAGE_ODD = 59; // not whole rectangles

const no_mode: [68]u8 = @splat(0);
var blob_modes: [5]uapi.ModeInfo = undefined;
var blob_damage = [_]uapi.ModeRect{ .{ .x1 = 10, .y1 = 20, .x2 = 110, .y2 = 40 }, .{ .x1 = 1200, .y1 = 700, .x2 = 1400, .y2 = 900 } };
var blob_damage_empty = [_]uapi.ModeRect{ .{ .x1 = 10, .y1 = 20, .x2 = 110, .y2 = 40 }, .{ .x1 = 5, .y1 = 5, .x2 = 5, .y2 = 9 } };

const Objs = struct {
    fn init() Objs {
        const m = kms.mode(screen);
        blob_modes[0] = m;
        blob_modes[1] = m;
        @memcpy(blob_modes[1].name[0..5], "again");
        blob_modes[2] = m;
        blob_modes[2].htotal = 1700;
        blob_modes[2].clock = 81600;
        blob_modes[3] = kms.mode(.{ .width = 1024, .height = 768 });
        blob_modes[4] = m;
        blob_modes[4].clock = 0x8000_0000;
        return .{};
    }
    pub fn fb(_: Objs, id: u32) ?kms.FbInfo {
        return switch (id) {
            FB_SCREEN => .{ .width = 1280, .height = 800, .format = uapi.FORMAT.XRGB8888 },
            FB_LARGE => .{ .width = 1400, .height = 900, .format = uapi.FORMAT.XRGB8888 },
            FB_ARGB => .{ .width = 1280, .height = 800, .format = uapi.FORMAT.ARGB8888 },
            else => null,
        };
    }
    pub fn blob(_: Objs, id: u32) ?[]const u8 {
        return switch (id) {
            BLOB_MODE => std.mem.asBytes(&blob_modes[0]),
            BLOB_MODE_AGAIN => std.mem.asBytes(&blob_modes[1]),
            BLOB_MODE_TIMINGS => std.mem.asBytes(&blob_modes[2]),
            BLOB_MODE_SMALL => std.mem.asBytes(&blob_modes[3]),
            BLOB_SHORT => std.mem.asBytes(&blob_modes[0])[0..67],
            BLOB_NO_MODE => &no_mode,
            BLOB_DAMAGE => std.mem.sliceAsBytes(&blob_damage),
            BLOB_DAMAGE_EMPTY => std.mem.sliceAsBytes(&blob_damage_empty),
            BLOB_CLOCK => std.mem.asBytes(&blob_modes[4]),
            BLOB_DAMAGE_ODD => std.mem.sliceAsBytes(&blob_damage)[0..20],
            kms.ID.BLOB_IN_FORMATS => &kms.in_formats_blob,
            else => null,
        };
    }
};

const PLANE = uapi.OBJECT.PLANE;
const CRTC = uapi.OBJECT.CRTC;
const CONNECTOR = uapi.OBJECT.CONNECTOR;
const I = kms.ID;

fn signed(v: i64) u64 {
    return @bitCast(v);
}

/// The properties wlroots' atomic backend sets to show a framebuffer of
/// `w` by `h` (`backend/drm/atomic.c`, `atomic_connector_add`), in the
/// order libdrm sends them: by object, then by property.
fn wlrootsOn(c: *kms.Commit, o: Objs, fb: u32, w: u32, h: u32, mode_blob: u32) ?E {
    const plane = [_]struct { u32, u64 }{
        .{ I.PROP_SRC_X, 0 },                 .{ I.PROP_SRC_Y, 0 },
        .{ I.PROP_SRC_W, @as(u64, w) << 16 }, .{ I.PROP_SRC_H, @as(u64, h) << 16 },
        .{ I.PROP_CRTC_X, 0 },                .{ I.PROP_CRTC_Y, 0 },
        .{ I.PROP_CRTC_W, w },                .{ I.PROP_CRTC_H, h },
        .{ I.PROP_FB_ID, fb },                .{ I.PROP_CRTC_ID, I.CRTC },
        .{ I.PROP_FB_DAMAGE_CLIPS, 0 },
    };
    for (plane) |p| if (c.set(PLANE, p[0], p[1], o)) |e| return e;
    if (c.set(CRTC, I.PROP_ACTIVE, 1, o)) |e| return e;
    if (c.set(CRTC, I.PROP_MODE_ID, mode_blob, o)) |e| return e;
    if (c.set(CRTC, I.PROP_VRR_ENABLED, 0, o)) |e| return e;
    if (c.set(CONNECTOR, I.PROP_LINK_STATUS, uapi.LINK_STATUS.GOOD, o)) |e| return e;
    return c.set(CONNECTOR, I.PROP_CRTC_ID, I.CRTC, o);
}

/// What wlroots sets to turn the output off, and at its start
/// (`drm_atomic_reset`).
fn wlrootsOff(c: *kms.Commit, o: Objs) ?E {
    if (c.set(PLANE, I.PROP_FB_ID, 0, o)) |e| return e;
    if (c.set(PLANE, I.PROP_CRTC_ID, 0, o)) |e| return e;
    if (c.set(CRTC, I.PROP_ACTIVE, 0, o)) |e| return e;
    if (c.set(CRTC, I.PROP_MODE_ID, 0, o)) |e| return e;
    return c.set(CONNECTOR, I.PROP_CRTC_ID, 0, o);
}

/// The state with the screen's framebuffer shown: a first mode set,
/// checked and applied.
fn stateOn(o: Objs) !kms.State {
    const off: kms.State = .{};
    var c = kms.Commit.init(&off);
    try expectEqual(null, wlrootsOn(&c, o, FB_SCREEN, 1280, 800, BLOB_MODE));
    try expectEqual(null, c.check(screen, o));
    return c.applied();
}

test "what a property may be set to (drm_property_change_valid_get)" {
    const o = Objs.init();
    const valid = struct {
        fn f(id: u32, value: u64, ob: Objs) bool {
            return kms.valueValid(kms.propById(id).?, value, ob);
        }
    }.f;
    // Immutable ones never, whatever the value.
    for ([_]u32{ I.PROP_EDID, I.PROP_PATH, I.PROP_TILE, I.PROP_NON_DESKTOP, I.PROP_TYPE, I.PROP_IN_FORMATS, I.PROP_GAMMA_LUT_SIZE }) |id| {
        try testing.expect(!valid(id, 0, o));
        try testing.expect(!valid(id, 1, o));
    }
    // Ranges within their bounds.
    try testing.expect(valid(I.PROP_ACTIVE, 0, o) and valid(I.PROP_ACTIVE, 1, o) and !valid(I.PROP_ACTIVE, 2, o));
    try testing.expect(valid(I.PROP_VRR_ENABLED, 1, o) and !valid(I.PROP_VRR_ENABLED, 2, o));
    try testing.expect(valid(I.PROP_SRC_W, 0xFFFF_FFFF, o) and !valid(I.PROP_SRC_W, 0x1_0000_0000, o));
    try testing.expect(valid(I.PROP_CRTC_W, 0x7FFF_FFFF, o) and !valid(I.PROP_CRTC_W, 0x8000_0000, o));
    // Signed ones.
    try testing.expect(valid(I.PROP_CRTC_X, signed(-2147483648), o) and valid(I.PROP_CRTC_X, 0x7FFF_FFFF, o));
    try testing.expect(!valid(I.PROP_CRTC_X, signed(-2147483649), o) and !valid(I.PROP_CRTC_X, 0x8000_0000, o));
    try testing.expect(valid(I.PROP_IN_FENCE_FD, signed(-1), o) and !valid(I.PROP_IN_FENCE_FD, signed(-2), o));
    try testing.expect(valid(I.PROP_OUT_FENCE_PTR, 0xFFFF_FFFF_FFFF_FFFF, o));
    // Objects: none, or one of the type that is there; by the low 32
    // bits of the value, as Linux looks them up.
    try testing.expect(valid(I.PROP_FB_ID, 0, o) and valid(I.PROP_FB_ID, FB_SCREEN, o));
    try testing.expect(!valid(I.PROP_FB_ID, 99, o) and !valid(I.PROP_FB_ID, I.CRTC, o) and !valid(I.PROP_FB_ID, BLOB_MODE, o));
    try testing.expect(valid(I.PROP_FB_ID, 1 << 32 | FB_SCREEN, o));
    try testing.expect(valid(I.PROP_CRTC_ID, 0, o) and valid(I.PROP_CRTC_ID, I.CRTC, o));
    try testing.expect(!valid(I.PROP_CRTC_ID, I.CONNECTOR, o) and !valid(I.PROP_CRTC_ID, I.PLANE, o) and !valid(I.PROP_CRTC_ID, FB_SCREEN, o));
    // Blobs: none, or one that is there, whatever is in it.
    try testing.expect(valid(I.PROP_MODE_ID, 0, o) and valid(I.PROP_MODE_ID, BLOB_MODE, o) and valid(I.PROP_MODE_ID, BLOB_SHORT, o));
    try testing.expect(!valid(I.PROP_MODE_ID, 99, o) and !valid(I.PROP_MODE_ID, FB_SCREEN, o));
    try testing.expect(valid(I.PROP_FB_DAMAGE_CLIPS, BLOB_DAMAGE, o) and !valid(I.PROP_FB_DAMAGE_CLIPS, 99, o));
    // Enums: one of their values.
    try testing.expect(valid(I.PROP_DPMS, 3, o) and !valid(I.PROP_DPMS, 4, o));
    try testing.expect(valid(I.PROP_LINK_STATUS, 1, o) and !valid(I.PROP_LINK_STATUS, 2, o));
}

test "each property of a commit: what it sets, what reads it back, what it refuses" {
    const o = Objs.init();
    const off: kms.State = .{};
    var c = kms.Commit.init(&off);

    // The plane's, one by one.
    const plane = [_]struct { u32, u64 }{
        .{ I.PROP_FB_ID, FB_LARGE },    .{ I.PROP_CRTC_ID, I.CRTC },
        .{ I.PROP_CRTC_X, signed(-7) }, .{ I.PROP_CRTC_Y, signed(-2147483648) },
        .{ I.PROP_CRTC_W, 1294 },       .{ I.PROP_CRTC_H, 0x7FFF_FFFF },
        .{ I.PROP_SRC_X, 0x8000 },      .{ I.PROP_SRC_Y, 0xFFFF_FFFF },
        .{ I.PROP_SRC_W, 1294 << 16 },  .{ I.PROP_SRC_H, 5 },
    };
    for (plane) |p| {
        try expectEqual(null, c.set(PLANE, p[0], p[1], o));
        try expectEqual(p[1], kms.propValue(&c.new, PLANE, p[0]));
    }
    try testing.expect(c.plane and c.crtc and !c.connector); // a plane put on a CRTC brings it in
    try expectEqual(-7, c.new.crtc_x);
    try expectEqual(uapi.PLANE_TYPE.PRIMARY, kms.propValue(&c.new, PLANE, I.PROP_TYPE));
    try expectEqual(I.BLOB_IN_FORMATS, kms.propValue(&c.new, PLANE, I.PROP_IN_FORMATS));
    try expectEqual(signed(-1), kms.propValue(&c.new, PLANE, I.PROP_IN_FENCE_FD));
    try expectEqual(0, kms.propValue(&c.new, PLANE, I.PROP_FB_DAMAGE_CLIPS));
    try expectEqual(null, c.set(PLANE, I.PROP_IN_FENCE_FD, signed(-1), o));
    try expectEqual(null, c.set(PLANE, I.PROP_IN_FENCE_FD, 3, o)); // its sync file is looked up by drm.zig
    try testing.expect(c.in_fence);
    try expectEqual(E.INVAL, c.set(PLANE, I.PROP_IN_FENCE_FD, 4, o).?); // a second fence for the plane
    try expectEqual(null, c.set(PLANE, I.PROP_IN_FENCE_FD, signed(-1), o)); // none is always taken
    try expectEqual(E.INVAL, c.set(PLANE, I.PROP_FB_ID, 99, o).?);
    try expectEqual(E.INVAL, c.set(PLANE, I.PROP_CRTC_ID, I.PLANE, o).?);
    try expectEqual(E.INVAL, c.set(PLANE, I.PROP_TYPE, 1, o).?);
    try expectEqual(E.INVAL, c.set(PLANE, I.PROP_IN_FORMATS, 0, o).?);
    try expectEqual(E.INVAL, c.set(PLANE, I.PROP_CRTC_W, 0x8000_0000, o).?);
    try expectEqual(null, c.set(PLANE, I.PROP_FB_DAMAGE_CLIPS, BLOB_DAMAGE, o));
    try expectEqual(32, c.damage.?.len);
    try expectEqual(E.INVAL, c.set(PLANE, I.PROP_FB_DAMAGE_CLIPS, BLOB_DAMAGE_ODD, o).?);
    try expectEqual(E.INVAL, c.set(PLANE, I.PROP_FB_DAMAGE_CLIPS, I.BLOB_IN_FORMATS, o).?); // 56 bytes: no rectangles
    try expectEqual(null, c.set(PLANE, I.PROP_FB_DAMAGE_CLIPS, 0, o));
    try expectEqual(null, c.damage);
    try expectEqual(null, c.set(PLANE, I.PROP_FB_ID, 0, o));
    try expectEqual(0, c.new.fb);

    // The CRTC's.
    c = kms.Commit.init(&off);
    try expectEqual(null, c.set(CRTC, I.PROP_ACTIVE, 1, o));
    try testing.expect(c.crtc and !c.plane and !c.connector);
    try expectEqual(1, kms.propValue(&c.new, CRTC, I.PROP_ACTIVE));
    try expectEqual(E.INVAL, c.set(CRTC, I.PROP_ACTIVE, 2, o).?);
    try expectEqual(null, c.set(CRTC, I.PROP_VRR_ENABLED, 1, o));
    try expectEqual(1, kms.propValue(&c.new, CRTC, I.PROP_VRR_ENABLED));
    try expectEqual(null, c.set(CRTC, I.PROP_MODE_ID, BLOB_MODE, o));
    try expectEqual(BLOB_MODE, kms.propValue(&c.new, CRTC, I.PROP_MODE_ID));
    try testing.expect(c.new.enable and c.new.mode.hdisplay == 1280 and c.new.mode.vrefresh == 60);
    // A mode of another size is a mode: the check says no, not the property.
    try expectEqual(null, c.set(CRTC, I.PROP_MODE_ID, BLOB_MODE_SMALL, o));
    try expectEqual(1024, c.new.mode.hdisplay);
    try expectEqual(null, c.set(CRTC, I.PROP_MODE_ID, 0, o));
    try testing.expect(!c.new.enable and c.new.mode_blob == 0 and c.new.mode.hdisplay == 0);
    // What is no mode is EINVAL, a clock out of range too (ERANGE is SETCRTC's).
    for ([_]u32{ BLOB_SHORT, BLOB_NO_MODE, BLOB_CLOCK, BLOB_DAMAGE, I.BLOB_IN_FORMATS }) |b| {
        try expectEqual(E.INVAL, c.set(CRTC, I.PROP_MODE_ID, b, o).?);
    }
    try expectEqual(E.INVAL, c.set(CRTC, I.PROP_MODE_ID, 99, o).?);

    // The connector's.
    c = kms.Commit.init(&off);
    try expectEqual(null, c.set(CONNECTOR, I.PROP_CRTC_ID, I.CRTC, o));
    try testing.expect(c.connector and c.crtc and !c.plane);
    try expectEqual(I.CRTC, kms.propValue(&c.new, CONNECTOR, I.PROP_CRTC_ID));
    try expectEqual(E.INVAL, c.set(CONNECTOR, I.PROP_CRTC_ID, I.CONNECTOR, o).?);
    // DPMS is not an atomic commit's to set, whatever the value.
    for (0..5) |v| try expectEqual(E.INVAL, c.set(CONNECTOR, I.PROP_DPMS, v, o).?);
    // The link's status is taken and stays good.
    try expectEqual(null, c.set(CONNECTOR, I.PROP_LINK_STATUS, uapi.LINK_STATUS.BAD, o));
    try expectEqual(uapi.LINK_STATUS.GOOD, kms.propValue(&c.new, CONNECTOR, I.PROP_LINK_STATUS));
    try expectEqual(E.INVAL, c.set(CONNECTOR, I.PROP_LINK_STATUS, 2, o).?);
    try expectEqual(E.INVAL, c.set(CONNECTOR, I.PROP_EDID, 0, o).?);
    try expectEqual(null, c.set(CONNECTOR, I.PROP_CRTC_ID, 0, o));

    // An object without properties.
    try expectEqual(E.INVAL, c.set(uapi.OBJECT.ENCODER, I.PROP_CRTC_ID, 0, o).?);

    // A connector that was off brings no CRTC in when only named.
    c = kms.Commit.init(&off);
    try expectEqual(null, c.set(CONNECTOR, I.PROP_LINK_STATUS, 0, o));
    try testing.expect(c.connector and !c.crtc);
    // One that is on, or a plane that is, brings it.
    const on = try stateOn(o);
    c = kms.Commit.init(&on);
    try expectEqual(null, c.set(CONNECTOR, I.PROP_LINK_STATUS, 0, o));
    try testing.expect(c.crtc);
    c = kms.Commit.init(&on);
    try expectEqual(null, c.set(PLANE, I.PROP_SRC_X, 0, o));
    try testing.expect(c.crtc and c.plane);
}

test "wlroots' first mode set: a test first, then with ALLOW_MODESET; and off again" {
    const o = Objs.init();
    const off: kms.State = .{};
    var c = kms.Commit.init(&off);
    try expectEqual(null, wlrootsOn(&c, o, FB_SCREEN, 1280, 800, BLOB_MODE));
    const before = c.new;
    try expectEqual(null, c.check(screen, o));
    try testing.expect(c.modeset and c.plane and c.crtc and c.connector);
    try testing.expect(std.meta.eql(off, kms.State{})); // the state itself is as it was
    try testing.expect(c.new.visible and c.new.src.eql(.{ .x2 = 1280 << 16, .y2 = 800 << 16 }));
    try expectEqual(before.fb, c.new.fb);
    const on = c.applied();
    try testing.expect(on.enable and on.active and on.conn_crtc and on.plane_crtc and on.fb == FB_SCREEN and on.mode_blob == BLOB_MODE);
    try expectEqual(uapi.DPMS.ON, on.dpms);
    try expectEqual(kms.Commit.Draw.all, c.draw());

    // The same without ALLOW_MODESET: it sets a mode.
    c = kms.Commit.init(&off);
    c.allow_modeset = false;
    try expectEqual(null, wlrootsOn(&c, o, FB_SCREEN, 1280, 800, BLOB_MODE));
    try expectEqual(E.INVAL, c.check(screen, o).?);

    // A page flip: the same properties with another framebuffer, and no
    // mode set, whether the mode's blob is the same or says the same.
    for ([_]u32{ BLOB_MODE, BLOB_MODE_AGAIN }) |blob| {
        c = kms.Commit.init(&on);
        c.allow_modeset = false;
        c.event = true;
        try expectEqual(null, wlrootsOn(&c, o, FB_LARGE, 1280, 800, blob));
        try expectEqual(null, c.check(screen, o));
        try testing.expect(!c.modeset);
        const flipped = c.applied();
        try testing.expect(flipped.fb == FB_LARGE and flipped.mode_blob == blob and flipped.dpms == uapi.DPMS.ON);
        try expectEqual(kms.Commit.Draw.all, c.draw());
    }
    // Other timings are another mode: not without ALLOW_MODESET.
    c = kms.Commit.init(&on);
    c.allow_modeset = false;
    try expectEqual(null, wlrootsOn(&c, o, FB_SCREEN, 1280, 800, BLOB_MODE_TIMINGS));
    try expectEqual(E.INVAL, c.check(screen, o).?);
    c.allow_modeset = true;
    try expectEqual(null, c.check(screen, o));
    try testing.expect(c.modeset);
    // A mode of another size never.
    c = kms.Commit.init(&on);
    try expectEqual(null, wlrootsOn(&c, o, FB_SCREEN, 1280, 800, BLOB_MODE_SMALL));
    try expectEqual(E.INVAL, c.check(screen, o).?);

    // Off: everything at once, and DPMS with it.
    c = kms.Commit.init(&on);
    try expectEqual(null, wlrootsOff(&c, o));
    try expectEqual(null, c.check(screen, o));
    const gone = c.applied();
    try testing.expect(!gone.enable and !gone.active and !gone.conn_crtc and !gone.plane_crtc and gone.fb == 0 and gone.mode_blob == 0 and !gone.visible);
    try expectEqual(uapi.DPMS.OFF, gone.dpms);
    try expectEqual(kms.Commit.Draw.nothing, c.draw());
    c = kms.Commit.init(&on);
    c.allow_modeset = false;
    try expectEqual(null, wlrootsOff(&c, o));
    try expectEqual(E.INVAL, c.check(screen, o).?);
    // Off when it is off: nothing to do, and no mode set.
    c = kms.Commit.init(&off);
    c.allow_modeset = false;
    try expectEqual(null, wlrootsOff(&c, o));
    try expectEqual(null, c.check(screen, o));
    try testing.expect(!c.modeset);
    // An empty commit is fine, either way.
    c = kms.Commit.init(&on);
    c.allow_modeset = false;
    try expectEqual(null, c.check(screen, o));
    try expectEqual(kms.Commit.Draw.nothing, c.draw());
}

test "what may be shown: every way of having the plane, the CRTC and the connector on or off" {
    const o = Objs.init();
    const off: kms.State = .{};
    const on = try stateOn(o);
    var inactive = on;
    inactive.active = false;
    var passed: usize = 0;
    for ([_]*const kms.State{ &off, &on, &inactive }) |old| {
        for (0..128) |bits| {
            const fb = bits & 1 != 0;
            const plane_crtc = bits & 2 != 0;
            const enable = bits & 4 != 0;
            const active = bits & 8 != 0;
            const conn = bits & 16 != 0;
            const allow = bits & 32 != 0;
            const event = bits & 64 != 0;
            var c = kms.Commit.init(old);
            c.allow_modeset = allow;
            c.event = event;
            c.new = on; // the rectangles and the mode of a state that is on
            c.new.dpms = old.dpms;
            c.new.fb = if (fb) FB_SCREEN else 0;
            c.new.plane_crtc = plane_crtc;
            c.new.enable = enable;
            if (!enable) {
                c.new.mode = .{};
                c.new.mode_blob = 0;
            }
            c.new.active = active;
            c.new.conn_crtc = conn;
            // Said another way than the check goes: all on (active or
            // not) or all off; an event only of a CRTC that is or was
            // active; and a mode set only when allowed.
            const all_on = fb and plane_crtc and enable and conn;
            const all_off = !fb and !plane_crtc and !enable and !conn and !active;
            const modeset = old.enable != enable or old.active != active or old.conn_crtc != conn;
            const ok = (all_on or all_off) and !(event and !active and !old.active) and (allow or !modeset);
            const got = c.check(screen, o);
            if (ok) {
                try expectEqual(null, got);
                try expectEqual(modeset, c.modeset);
                try expectEqual(all_on, c.new.visible);
                // DPMS follows a mode set, and stays otherwise.
                const after = c.applied();
                const dpms: u64 = if (!conn) (if (old.conn_crtc) uapi.DPMS.OFF else old.dpms) else if (modeset) (if (active) uapi.DPMS.ON else uapi.DPMS.OFF) else old.dpms;
                try expectEqual(dpms, after.dpms);
                passed += 1;
            } else try expectEqual(E.INVAL, got.?);
        }
    }
    // Of the 384, the few that are a state: from off, off (4 ways of
    // asking) and on with a mode set allowed (active 2, inactive 1);
    // from on and from inactive likewise.
    try expectEqual(18, passed);
}

test "the plane's rectangles: Linux's errors in Linux's order" {
    const o = Objs.init();
    const on = try stateOn(o);
    const Case = struct { fb: u32 = FB_LARGE, x: i32 = 0, y: i32 = 0, w: u32 = 1280, h: u32 = 800, sx: u32 = 0, sy: u32 = 0, sw: u32 = 1280 << 16, sh: u32 = 800 << 16 };
    const run = struct {
        fn f(old: *const kms.State, ob: Objs, k: Case) struct { ?E, kms.State } {
            var c = kms.Commit.init(old);
            c.new.fb = k.fb;
            c.new.crtc_x = k.x;
            c.new.crtc_y = k.y;
            c.new.crtc_w = k.w;
            c.new.crtc_h = k.h;
            c.new.src_x = k.sx;
            c.new.src_y = k.sy;
            c.new.src_w = k.sw;
            c.new.src_h = k.sh;
            c.plane = true;
            const e = c.check(screen, ob);
            return .{ e, c.new };
        }
    }.f;
    // The whole screen, from the corner or from elsewhere in a larger
    // framebuffer, whole pixels or not.
    try expectEqual(null, run(&on, o, .{})[0]);
    var r = run(&on, o, .{ .sx = 120 << 16, .sy = 100 << 16 });
    try expectEqual(null, r[0]);
    try testing.expect(r[1].visible and r[1].srcX() == 120 and r[1].srcY() == 100);
    r = run(&on, o, .{ .sx = 0x18000 });
    try testing.expect(r[0] == null and r[1].srcX() == 1);
    // A format the plane does not take, before anything of the numbers.
    try expectEqual(E.INVAL, run(&on, o, .{ .fb = FB_ARGB, .w = 0x8000_0000 })[0].?);
    // Coordinates past a signed 32-bit number: ERANGE, before the source.
    try expectEqual(E.RANGE, run(&on, o, .{ .w = 0x8000_0000, .sw = 0xFFFF_FFFF })[0].?);
    try expectEqual(E.RANGE, run(&on, o, .{ .x = 1, .w = 0x7FFF_FFFF })[0].?);
    try expectEqual(E.RANGE, run(&on, o, .{ .y = 0x7FFF_FFFF, .h = 1 })[0].?);
    // A source not within the framebuffer: ENOSPC, before the scaling.
    try expectEqual(E.NOSPC, run(&on, o, .{ .sx = 121 << 16 })[0].?);
    try expectEqual(E.NOSPC, run(&on, o, .{ .sw = 1401 << 16, .w = 5 })[0].?);
    try expectEqual(E.NOSPC, run(&on, o, .{ .sy = 101 << 16 })[0].?);
    try expectEqual(E.NOSPC, run(&on, o, .{ .fb = FB_SCREEN, .sx = 1 })[0].?);
    // Scaled, by however little: ERANGE, before where it is.
    try expectEqual(E.RANGE, run(&on, o, .{ .sw = (1280 << 16) + 1 })[0].?);
    try expectEqual(E.RANGE, run(&on, o, .{ .sw = (1280 << 16) - 1 })[0].?);
    try expectEqual(E.RANGE, run(&on, o, .{ .sh = 400 << 16 })[0].?);
    try expectEqual(E.RANGE, run(&on, o, .{ .x = 50, .w = 640 })[0].?);
    // Unscaled, but not the whole screen: EINVAL.
    try expectEqual(E.INVAL, run(&on, o, .{ .x = 1 })[0].?);
    try expectEqual(E.INVAL, run(&on, o, .{ .y = -1 })[0].?);
    try expectEqual(E.INVAL, run(&on, o, .{ .w = 640, .sw = 640 << 16 })[0].?);
    try expectEqual(E.INVAL, run(&on, o, .{ .h = 799, .sh = 799 << 16 })[0].?);
    // More than the screen: what is on it is shown.
    r = run(&on, o, .{ .x = -100, .y = -50, .w = 1400, .h = 900, .sw = 1400 << 16, .sh = 900 << 16 });
    try expectEqual(null, r[0]);
    try testing.expect(r[1].visible and r[1].src.eql(.{ .x1 = 100 << 16, .y1 = 50 << 16, .x2 = 1380 << 16, .y2 = 850 << 16 }));
    // None of it on the screen, or as large as nothing: a plane that
    // shows nothing, which is allowed.
    r = run(&on, o, .{ .x = 1280 });
    try testing.expect(r[0] == null and !r[1].visible);
    r = run(&on, o, .{ .y = -800 });
    try testing.expect(r[0] == null and !r[1].visible);
    r = run(&on, o, .{ .w = 0, .h = 0, .sw = 0, .sh = 0 });
    try testing.expect(r[0] == null and !r[1].visible);
    r = run(&on, o, .{ .w = 0, .sw = 77 << 16 }); // nothing wide is not scaled
    try testing.expect(r[0] == null and !r[1].visible);

    // Every placement across the screen's width against the rule said
    // another way.
    for ([_]i32{ -2000, -20, -1, 0, 1, 20, 1279, 1280 }) |x| {
        for ([_]u32{ 0, 1, 1260, 1279, 1280, 1281, 1300, 1400 }) |w| {
            for ([_]i64{ -1, 0, 1 }) |d| {
                for ([_]u32{ 0, 20, 121 }) |sx| {
                    const sw64 = (@as(i64, w) << 16) + d;
                    if (sw64 < 0) continue;
                    const sw: u32 = @intCast(sw64);
                    r = run(&on, o, .{ .x = x, .w = w, .sx = sx << 16, .sw = sw });
                    const want: ?E = blk: {
                        if ((@as(u64, sx) << 16) + sw > 1400 << 16) break :blk .NOSPC;
                        if (w != 0 and d != 0) break :blk .RANGE;
                        const left = @max(@as(i64, x), 0);
                        const right = @min(@as(i64, x) + w, 1280);
                        if (left >= right) break :blk null; // not on the screen
                        if (left != 0 or right != 1280) break :blk .INVAL;
                        break :blk null;
                    };
                    try expectEqual(want, r[0]);
                    if (want == null) {
                        const shown = x <= 0 and @as(i64, x) + w >= 1280 and w != 0;
                        try expectEqual(shown, r[1].visible);
                        if (shown) try expectEqual(sx + @as(u32, @intCast(-x)), r[1].srcX());
                    }
                }
            }
        }
    }

    // The order across the objects. The plane's own numbers (ENOSPC)
    // before a mode that is not the screen's (EINVAL); that before the
    // plane's scaling (ERANGE).
    var c = kms.Commit.init(&on);
    try expectEqual(null, c.set(CRTC, I.PROP_MODE_ID, BLOB_MODE_SMALL, o));
    try expectEqual(null, c.set(PLANE, I.PROP_SRC_X, 1, o));
    try expectEqual(E.NOSPC, c.check(screen, o).?);
    try expectEqual(null, c.set(PLANE, I.PROP_SRC_X, 0, o));
    try expectEqual(null, c.set(PLANE, I.PROP_SRC_W, 5, o));
    try expectEqual(E.INVAL, c.check(screen, o).?);
    try expectEqual(null, c.set(CRTC, I.PROP_MODE_ID, BLOB_MODE, o));
    try expectEqual(E.RANGE, c.check(screen, o).?);
    // A plane on a CRTC without a framebuffer, or the other way: EINVAL
    // before any of its numbers.
    c = kms.Commit.init(&on);
    try expectEqual(null, c.set(PLANE, I.PROP_FB_ID, 0, o));
    try expectEqual(null, c.set(PLANE, I.PROP_CRTC_W, 0x7FFF_FFFF, o));
    try expectEqual(null, c.set(PLANE, I.PROP_CRTC_X, 5, o));
    try expectEqual(E.INVAL, c.check(screen, o).?);
    c = kms.Commit.init(&on);
    try expectEqual(null, c.set(PLANE, I.PROP_CRTC_ID, 0, o));
    try expectEqual(E.INVAL, c.check(screen, o).?);
    // The plane alone cannot go while the CRTC is enabled, nor the CRTC
    // while the plane is on it, nor the connector alone.
    c = kms.Commit.init(&on);
    try expectEqual(null, c.set(PLANE, I.PROP_FB_ID, 0, o));
    try expectEqual(null, c.set(PLANE, I.PROP_CRTC_ID, 0, o));
    try expectEqual(E.INVAL, c.check(screen, o).?);
    c = kms.Commit.init(&on);
    try expectEqual(null, c.set(CRTC, I.PROP_MODE_ID, 0, o));
    try expectEqual(null, c.set(CRTC, I.PROP_ACTIVE, 0, o));
    try expectEqual(null, c.set(CONNECTOR, I.PROP_CRTC_ID, 0, o));
    try expectEqual(E.INVAL, c.check(screen, o).?);
    c = kms.Commit.init(&on);
    try expectEqual(null, c.set(CONNECTOR, I.PROP_CRTC_ID, 0, o));
    try expectEqual(E.INVAL, c.check(screen, o).?);
    // ACTIVE alone is a mode set that keeps the rest.
    c = kms.Commit.init(&on);
    try expectEqual(null, c.set(CRTC, I.PROP_ACTIVE, 0, o));
    try expectEqual(null, c.check(screen, o));
    const dark = c.applied();
    try testing.expect(c.modeset and dark.enable and !dark.active and dark.fb == FB_SCREEN and dark.dpms == uapi.DPMS.OFF);
    try expectEqual(kms.Commit.Draw.all, c.draw()); // black
    // An event of a CRTC that is off and stays off is refused, of one
    // going off or coming on it is not.
    c = kms.Commit.init(&dark);
    c.event = true;
    try expectEqual(null, c.set(CRTC, I.PROP_VRR_ENABLED, 1, o));
    try expectEqual(E.INVAL, c.check(screen, o).?);
    try expectEqual(null, c.set(CRTC, I.PROP_ACTIVE, 1, o));
    try expectEqual(null, c.check(screen, o));
    try expectEqual(uapi.DPMS.ON, c.applied().dpms);
    c = kms.Commit.init(&on);
    c.event = true;
    try expectEqual(null, c.set(CRTC, I.PROP_ACTIVE, 0, o));
    try expectEqual(null, c.check(screen, o));
}

test "damage: which rectangles are ones, and where on the screen they are" {
    const o = Objs.init();
    const on = try stateOn(o);
    // Said with a flip: only they are drawn.
    var c = kms.Commit.init(&on);
    c.allow_modeset = false;
    try expectEqual(null, c.set(PLANE, I.PROP_FB_ID, FB_LARGE, o));
    try expectEqual(null, c.set(PLANE, I.PROP_FB_DAMAGE_CLIPS, BLOB_DAMAGE, o));
    try expectEqual(null, c.check(screen, o));
    const s = c.applied();
    switch (c.draw()) {
        .damage => |d| try expectEqual(32, d.len),
        else => return error.TestUnexpectedResult,
    }
    try expectEqual(kms.Area{ .x0 = 10, .y0 = 20, .x1 = 110, .y1 = 40 }, kms.damageArea(&s, blob_damage[0]).?);
    // Cut to what the plane shows of the framebuffer.
    try expectEqual(kms.Area{ .x0 = 1200, .y0 = 700, .x1 = 1280, .y1 = 800 }, kms.damageArea(&s, blob_damage[1]).?);
    try expectEqual(null, kms.damageArea(&s, .{ .x1 = 1280, .y1 = 0, .x2 = 1400, .y2 = 10 }));
    // An empty rectangle, or one before the origin, is EINVAL.
    c = kms.Commit.init(&on);
    try expectEqual(null, c.set(PLANE, I.PROP_FB_DAMAGE_CLIPS, BLOB_DAMAGE_EMPTY, o));
    try expectEqual(E.INVAL, c.check(screen, o).?);
    blob_damage_empty[1] = .{ .x1 = -1, .y1 = 0, .x2 = 5, .y2 = 5 };
    try expectEqual(E.INVAL, c.check(screen, o).?);
    blob_damage_empty[1] = .{ .x1 = 0, .y1 = 9, .x2 = 5, .y2 = 5 };
    try expectEqual(E.INVAL, c.check(screen, o).?);
    // One past the framebuffer is let through, as on Linux (which holds
    // it against the size in 16.16), but not past that.
    blob_damage_empty[1] = .{ .x1 = 0, .y1 = 0, .x2 = 1280 << 16, .y2 = 800 << 16 };
    try expectEqual(null, c.check(screen, o));
    try expectEqual(kms.Area{ .x0 = 0, .y0 = 0, .x1 = 1280, .y1 = 800 }, kms.damageArea(&c.new, blob_damage_empty[1]).?);
    blob_damage_empty[1] = .{ .x1 = 0, .y1 = 0, .x2 = (1280 << 16) + 1, .y2 = 5 };
    try expectEqual(E.INVAL, c.check(screen, o).?);
    blob_damage_empty[1] = .{ .x1 = 5, .y1 = 5, .x2 = 5, .y2 = 9 };
    // Damage with a mode set, or with the plane showing another part of
    // the framebuffer, counts for nothing: all is drawn.
    c = kms.Commit.init(&on);
    try expectEqual(null, c.set(PLANE, I.PROP_FB_DAMAGE_CLIPS, BLOB_DAMAGE, o));
    try expectEqual(null, c.set(CRTC, I.PROP_MODE_ID, BLOB_MODE_TIMINGS, o));
    try expectEqual(null, c.check(screen, o));
    try expectEqual(kms.Commit.Draw.all, c.draw());
    c = kms.Commit.init(&on);
    try expectEqual(null, c.set(PLANE, I.PROP_FB_ID, FB_LARGE, o));
    try expectEqual(null, c.set(PLANE, I.PROP_FB_DAMAGE_CLIPS, BLOB_DAMAGE, o));
    try expectEqual(null, c.set(PLANE, I.PROP_SRC_X, 100 << 16, o));
    try expectEqual(null, c.check(screen, o));
    try expectEqual(kms.Commit.Draw.all, c.draw());
    // A plane that shows the framebuffer from (100, 50): the screen's
    // corner is that pixel.
    try expectEqual(null, c.set(PLANE, I.PROP_SRC_Y, 50 << 16, o));
    try expectEqual(null, c.check(screen, o));
    const panned = c.applied();
    try expectEqual(kms.Area{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 5 }, kms.damageArea(&panned, .{ .x1 = 90, .y1 = 40, .x2 = 110, .y2 = 55 }).?);
    try expectEqual(kms.Area{ .x0 = 1100, .y0 = 650, .x1 = 1280, .y1 = 800 }, kms.damageArea(&panned, blob_damage[1]).?);
    try expectEqual(null, kms.damageArea(&panned, blob_damage[0]));
    const off: kms.State = .{};
    try expectEqual(null, kms.damageArea(&off, blob_damage[0]));
    // A commit that names only the CRTC draws the plane too (the
    // driver's check brings it in); one that names only a connector
    // that is off draws nothing.
    c = kms.Commit.init(&on);
    try expectEqual(null, c.set(CRTC, I.PROP_VRR_ENABLED, 1, o));
    try expectEqual(null, c.check(screen, o));
    try testing.expect(!c.modeset);
    try expectEqual(kms.Commit.Draw.all, c.draw());
}

test "the legacy calls as commits (Linux's helpers for an atomic driver)" {
    const o = Objs.init();
    const off: kms.State = .{};
    const m = kms.keptMode(&kms.mode(screen));

    // SETCRTC: all on, the plane showing the mode from (x, y).
    var c = kms.Commit.init(&off);
    c.setConfig(&m, BLOB_MODE, FB_LARGE, 100, 50);
    try expectEqual(null, c.check(screen, o));
    const on = c.applied();
    try testing.expect(on.enable and on.active and on.conn_crtc and on.plane_crtc and on.fb == FB_LARGE and on.mode_blob == BLOB_MODE);
    try testing.expect(on.crtc_w == 1280 and on.crtc_h == 800 and on.src_x == 100 << 16 and on.src_y == 50 << 16 and on.src_w == 1280 << 16);
    try testing.expect(on.visible and on.srcX() == 100 and on.srcY() == 50 and on.dpms == uapi.DPMS.ON);
    // What an atomic client reads of it.
    try expectEqual(FB_LARGE, kms.propValue(&on, PLANE, I.PROP_FB_ID));
    try expectEqual(I.CRTC, kms.propValue(&on, PLANE, I.PROP_CRTC_ID));
    try expectEqual(100 << 16, kms.propValue(&on, PLANE, I.PROP_SRC_X));
    try expectEqual(1, kms.propValue(&on, CRTC, I.PROP_ACTIVE));
    try expectEqual(BLOB_MODE, kms.propValue(&on, CRTC, I.PROP_MODE_ID));
    try expectEqual(I.CRTC, kms.propValue(&on, CONNECTOR, I.PROP_CRTC_ID));
    try expectEqual(uapi.DPMS.ON, kms.propValue(&on, CONNECTOR, I.PROP_DPMS));
    // A mode of another size reaches the check, and is refused there.
    c = kms.Commit.init(&off);
    const small = kms.keptMode(&blob_modes[3]);
    c.setConfig(&small, BLOB_MODE_SMALL, FB_LARGE, 0, 0);
    try expectEqual(E.INVAL, c.check(screen, o).?);

    // PAGE_FLIP: another framebuffer, never a mode set.
    c = kms.Commit.init(&on);
    try expectEqual(null, c.pageFlip(FB_LARGE, true));
    try testing.expect(!c.allow_modeset and c.event and c.crtc and c.plane);
    try expectEqual(null, c.check(screen, o));
    try testing.expect(!c.modeset);
    try expectEqual(kms.Commit.Draw.all, c.draw());
    // Of a CRTC that is not active: EINVAL.
    var dark = on;
    dark.active = false;
    c = kms.Commit.init(&dark);
    try expectEqual(E.INVAL, c.pageFlip(FB_LARGE, false).?);

    // DPMS off and on: the CRTC inactive and active, the rest as it was.
    c = kms.Commit.init(&on);
    c.setActive(false);
    try expectEqual(null, c.check(screen, o));
    dark = c.applied();
    try testing.expect(dark.enable and !dark.active and dark.fb == FB_LARGE and dark.dpms == uapi.DPMS.OFF);
    try expectEqual(0, kms.propValue(&dark, CRTC, I.PROP_ACTIVE));
    try expectEqual(kms.Commit.Draw.all, c.draw());
    c = kms.Commit.init(&dark);
    c.setActive(true);
    try expectEqual(null, c.check(screen, o));
    try expectEqual(uapi.DPMS.ON, c.applied().dpms);

    // SETPLANE: the whole screen from elsewhere in the framebuffer; a
    // part of the screen is refused; off only when the CRTC is.
    var sp: uapi.SetPlane = .{ .crtc_w = 1280, .crtc_h = 800, .src_x = 7 << 16, .src_w = 1280 << 16, .src_h = 800 << 16 };
    c = kms.Commit.init(&on);
    c.updatePlane(FB_LARGE, &sp);
    try expectEqual(null, c.check(screen, o));
    try expectEqual(7, c.applied().srcX());
    sp.crtc_w = 640;
    sp.src_w = 640 << 16;
    c = kms.Commit.init(&on);
    c.updatePlane(FB_LARGE, &sp);
    try expectEqual(E.INVAL, c.check(screen, o).?);
    c = kms.Commit.init(&off);
    c.updatePlane(FB_LARGE, &sp);
    try expectEqual(E.INVAL, c.check(screen, o).?); // a plane on a CRTC that is not enabled
    c = kms.Commit.init(&on);
    c.disablePlane(true);
    try expectEqual(E.INVAL, c.check(screen, o).?);
    c = kms.Commit.init(&off);
    c.disablePlane(true);
    try expectEqual(null, c.check(screen, o));

    // A shown framebuffer removed: the plane alone cannot go, all can.
    c = kms.Commit.init(&on);
    c.disablePlane(false);
    try expectEqual(E.INVAL, c.check(screen, o).?);
    c = kms.Commit.init(&on);
    c.allOff();
    try expectEqual(null, c.check(screen, o));
    const gone = c.applied();
    try testing.expect(!gone.enable and !gone.active and !gone.conn_crtc and gone.fb == 0 and gone.mode_blob == 0 and gone.dpms == uapi.DPMS.OFF);
    try expectEqual(1280, gone.crtc_w); // the rectangles stay, as on Linux
    try expectEqual(kms.Commit.Draw.nothing, c.draw());

    // DIRTYFB: the plane with its damage, or all of it.
    c = kms.Commit.init(&on);
    c.dirty(std.mem.sliceAsBytes(blob_damage[0..1]));
    try expectEqual(null, c.check(screen, o));
    try testing.expect(c.draw() == .damage);
    c = kms.Commit.init(&on);
    c.dirty(null);
    try expectEqual(null, c.check(screen, o));
    try expectEqual(kms.Commit.Draw.all, c.draw());
    c = kms.Commit.init(&on);
    c.dirty(std.mem.sliceAsBytes(blob_damage_empty[1..2]));
    try expectEqual(E.INVAL, c.check(screen, o).?);
}

test "source and screen rectangles at their bounds" {
    try expectEqual(null, kms.checkSrc(0, 0, 1280 << 16, 800 << 16, 1280, 800));
    try expectEqual(E.NOSPC, kms.checkSrc(1, 0, 1280 << 16, 800 << 16, 1280, 800).?);
    try expectEqual(E.NOSPC, kms.checkSrc(0, 0, 0xFFFF_FFFF, 1, 4096, 4096).?);
    try expectEqual(null, kms.checkSrc(4096 << 16, 4096 << 16, 0, 0, 4096, 4096));
    try expectEqual(null, kms.checkCrtcCoords(0x7FFF_FFFF, 0, 0, 0));
    try expectEqual(null, kms.checkCrtcCoords(-2147483648, -2147483648, 0x7FFF_FFFF, 0x7FFF_FFFF));
    try expectEqual(E.RANGE, kms.checkCrtcCoords(1, 0, 0x7FFF_FFFF, 0).?);
    try expectEqual(E.RANGE, kms.checkCrtcCoords(0, 0, 0, 0x8000_0000).?);
}

test "the card's paths in /sys, as Linux lays them out for simpledrm" {
    const S = std.testing;
    try S.expectEqualStrings("Unknown-1", kms.CONNECTOR_NAME);
    // The links udev and libdrm go by.
    try S.expectEqualStrings("../../devices/platform/simple-framebuffer.0/drm/card0", (try kms.sysFind("/sys/class/drm/card0", true)).?.link);
    try S.expectEqualStrings("../../devices/platform/simple-framebuffer.0/drm/card0/card0-Unknown-1", (try kms.sysFind("/sys/class/drm/card0-Unknown-1", true)).?.link);
    try S.expectEqualStrings("../../devices/platform/simple-framebuffer.0/drm/card0", (try kms.sysFind("/sys/dev/char/226:0", true)).?.link);
    try S.expectEqualStrings("../../../simple-framebuffer.0", (try kms.sysFind("/sys/devices/platform/simple-framebuffer.0/drm/card0/device", true)).?.link);
    try S.expectEqualStrings("../../../../../class/drm", (try kms.sysFind("/sys/devices/platform/simple-framebuffer.0/drm/card0/subsystem", true)).?.link);
    try S.expectEqualStrings("../../card0", (try kms.sysFind("/sys/devices/platform/simple-framebuffer.0/drm/card0/card0-Unknown-1/device", true)).?.link);
    try S.expectEqualStrings("../../../../../../class/drm", (try kms.sysFind("/sys/devices/platform/simple-framebuffer.0/drm/card0/card0-Unknown-1/subsystem", true)).?.link);
    // libdrm's bus type is the last name of the device's `subsystem`
    // link ("/platform"), and `drmNodeIsDRM` is whether the device has
    // `drm`.
    try S.expectEqualStrings("../../../bus/platform", (try kms.sysFind("/sys/devices/platform/simple-framebuffer.0/subsystem", true)).?.link);
    try S.expectEqualStrings("../../../bus/platform/drivers/simple-framebuffer", (try kms.sysFind("/sys/devices/platform/simple-framebuffer.0/driver", true)).?.link);
    try expectEqual(kms.SysNode.directory, (try kms.sysFind("/sys/devices/platform/simple-framebuffer.0/drm", true)).?);
    try S.expectEqualStrings("../../../devices/platform/simple-framebuffer.0", (try kms.sysFind("/sys/bus/platform/devices/simple-framebuffer.0", true)).?.link);
    try S.expectEqualStrings("../../../../devices/platform/simple-framebuffer.0", (try kms.sysFind("/sys/bus/platform/drivers/simple-framebuffer/simple-framebuffer.0", true)).?.link);
    // The directories and files.
    const D = "/sys/devices/platform/simple-framebuffer.0";
    try expectEqual(kms.SysNode.directory, (try kms.sysFind(D, true)).?);
    try expectEqual(kms.SysNode.directory, (try kms.sysFind(D ++ "/drm/card0", true)).?);
    try expectEqual(kms.SysNode.directory, (try kms.sysFind(D ++ "/drm/card0/card0-Unknown-1", true)).?);
    try expectEqual(kms.SysNode.directory, (try kms.sysFind("/sys/bus/platform/drivers/simple-framebuffer", true)).?);
    try expectEqual(kms.SysFile.platform_uevent, (try kms.sysFind(D ++ "/uevent", true)).?.file);
    try expectEqual(kms.SysFile.platform_modalias, (try kms.sysFind(D ++ "/modalias", true)).?.file);
    try expectEqual(kms.SysFile.card_dev, (try kms.sysFind(D ++ "/drm/card0/dev", true)).?.file);
    try expectEqual(kms.SysFile.card_uevent, (try kms.sysFind(D ++ "/drm/card0/uevent", true)).?.file);
    try expectEqual(kms.SysFile.status, (try kms.sysFind(D ++ "/drm/card0/card0-Unknown-1/status", true)).?.file);
    try expectEqual(kms.SysFile.modes, (try kms.sysFind(D ++ "/drm/card0/card0-Unknown-1/modes", true)).?.file);
    try expectEqual(kms.SysFile.connector_uevent, (try kms.sysFind(D ++ "/drm/card0/card0-Unknown-1/uevent", true)).?.file);
    try expectEqual(kms.SysFile.version, (try kms.sysFind("/sys/class/drm/version", true)).?.file);
    // Not the card's: the caller looks elsewhere.
    for ([_][]const u8{ "/sys/class/drm", "/sys/dev/char", "/sys/dev/char/13:64", "/sys/devices/platform", "/sys/bus/platform/drivers", "/sys/class/drm/card1", "/sys/block/nvme0n1" }) |p|
        try expectEqual(@as(?kms.SysNode, null), try kms.sysFind(p, true));
    // The card's, naming nothing.
    for ([_][]const u8{ D ++ "/drm/card1", D ++ "/power", D ++ "/drm/card0/card0-VGA-1", D ++ "/drm/card0/card0-Unknown-1/edid/x", D ++ "/drm/card0/card0-Unknown-1/x", "/sys/bus/platform/drivers/simple-framebuffer/bind" }) |p|
        try std.testing.expectError(error.NotFound, kms.sysFind(p, true));
    // With no card, DRM's version alone.
    try expectEqual(kms.SysFile.version, (try kms.sysFind("/sys/class/drm/version", false)).?.file);
    for ([_][]const u8{ "/sys/class/drm/card0", "/sys/dev/char/226:0", D, D ++ "/uevent", "/sys/bus/platform/devices/simple-framebuffer.0" }) |p|
        try expectEqual(@as(?kms.SysNode, null), try kms.sysFind(p, false));
}

fn sysListing(dir: []const u8, present: bool, out: []u8) []const u8 {
    var at: u64 = 0;
    var n: usize = 0;
    while (kms.sysNext(dir, &at, present)) |e| {
        const s = std.fmt.bufPrint(out[n..], "{s}{s} ", .{ e.name, switch (e.kind) {
            .directory => "/",
            .link => "@",
            .file => "",
        } }) catch unreachable;
        n += s.len;
    }
    return out[0..n];
}

test "the card's directories in /sys listed" {
    var buf: [256]u8 = undefined;
    const S = std.testing;
    const D = "/sys/devices/platform/simple-framebuffer.0";
    try S.expectEqualStrings("version card0@ card0-Unknown-1@ ", sysListing("/sys/class/drm", true, &buf));
    try S.expectEqualStrings("226:0@ ", sysListing("/sys/dev/char", true, &buf));
    try S.expectEqualStrings("simple-framebuffer.0/ ", sysListing("/sys/devices/platform", true, &buf));
    try S.expectEqualStrings("driver@ drm/ modalias subsystem@ uevent ", sysListing(D, true, &buf));
    try S.expectEqualStrings("card0/ ", sysListing(D ++ "/drm", true, &buf));
    try S.expectEqualStrings("card0-Unknown-1/ dev device@ subsystem@ uevent ", sysListing(D ++ "/drm/card0", true, &buf));
    try S.expectEqualStrings("dpms enabled modes status uevent device@ subsystem@ ", sysListing(D ++ "/drm/card0/card0-Unknown-1", true, &buf));
    try S.expectEqualStrings("simple-framebuffer.0@ ", sysListing("/sys/bus/platform/devices", true, &buf));
    try S.expectEqualStrings("simple-framebuffer/ ", sysListing("/sys/bus/platform/drivers", true, &buf));
    try S.expectEqualStrings("simple-framebuffer.0@ ", sysListing("/sys/bus/platform/drivers/simple-framebuffer", true, &buf));
    // Every entry listed is found, as what it was listed as.
    for ([_][]const u8{ "/sys/class/drm", "/sys/dev/char", "/sys/devices/platform", D, D ++ "/drm", D ++ "/drm/card0", D ++ "/drm/card0/card0-Unknown-1", "/sys/bus/platform/devices", "/sys/bus/platform/drivers", "/sys/bus/platform/drivers/simple-framebuffer" }) |dir| {
        var at: u64 = 0;
        while (kms.sysNext(dir, &at, true)) |e| {
            var path_buf: [128]u8 = undefined;
            const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir, e.name });
            const node = (try kms.sysFind(path, true)).?;
            try expectEqual(@as(@TypeOf(e.kind), switch (node) {
                .directory => .directory,
                .file => .file,
                .link => .link,
            }), e.kind);
        }
    }
    // With no card, DRM's version alone.
    try S.expectEqualStrings("version ", sysListing("/sys/class/drm", false, &buf));
    try S.expectEqualStrings("", sysListing("/sys/dev/char", false, &buf));
    try S.expectEqualStrings("", sysListing(D, false, &buf));
    try S.expectEqualStrings("", sysListing("/sys/block", true, &buf));
}

// A card of several outputs: virtio-gpu's.

test "several outputs: the objects' numbers, the first's simpledrm's" {
    try expectEqual(@as(u32, kms.ID.PLANE), kms.planeId(0));
    try expectEqual(@as(u32, kms.ID.CONNECTOR), kms.connectorId(0));
    try expectEqual(@as(u32, kms.ID.FIRST_FREE), kms.firstFree(1));
    // The second's four after the first's, then framebuffers and blobs.
    try expectEqual(@as(u32, 36), kms.planeId(1));
    try expectEqual(@as(u32, 37), kms.crtcId(1));
    try expectEqual(@as(u32, 38), kms.encoderId(1));
    try expectEqual(@as(u32, 39), kms.connectorId(1));
    try expectEqual(@as(u32, 40), kms.firstFree(2));
    for (0..3) |h| {
        try expectEqual(kms.Fixed{ .type = uapi.OBJECT.PLANE, .head = @intCast(h) }, kms.fixedOf(kms.planeId(h), 3).?);
        try expectEqual(kms.Fixed{ .type = uapi.OBJECT.CRTC, .head = @intCast(h) }, kms.fixedOf(kms.crtcId(h), 3).?);
        try expectEqual(kms.Fixed{ .type = uapi.OBJECT.ENCODER, .head = @intCast(h) }, kms.fixedOf(kms.encoderId(h), 3).?);
        try expectEqual(kms.Fixed{ .type = uapi.OBJECT.CONNECTOR, .head = @intCast(h) }, kms.fixedOf(kms.connectorId(h), 3).?);
    }
    // Past the outputs there are, and on a card of one, nothing.
    try expectEqual(@as(?kms.Fixed, null), kms.fixedOf(kms.planeId(3), 3));
    try expectEqual(@as(?kms.Fixed, null), kms.fixedOf(36, 1));
    try expectEqual(kms.Fixed{ .type = uapi.OBJECT.PROPERTY, .head = 0 }, kms.fixedOf(kms.ID.PROP_EDID, 2).?);
}

test "several outputs: each state names its own CRTC, and only its own may be set" {
    var s: kms.State = .{ .head = 2, .plane_crtc = true, .conn_crtc = true, .edid_blob = 99 };
    try expectEqual(@as(u64, kms.crtcId(2)), kms.propValue(&s, uapi.OBJECT.PLANE, kms.ID.PROP_CRTC_ID));
    try expectEqual(@as(u64, kms.crtcId(2)), kms.propValue(&s, uapi.OBJECT.CONNECTOR, kms.ID.PROP_CRTC_ID));
    try expectEqual(@as(u64, 99), kms.propValue(&s, uapi.OBJECT.CONNECTOR, kms.ID.PROP_EDID));
    s = .{ .head = 1 };
    const o = struct {
        pub fn fb(_: @This(), _: u32) ?kms.FbInfo {
            return null;
        }
        pub fn blob(_: @This(), _: u32) ?[]const u8 {
            return null;
        }
    }{};
    var c = kms.Commit.init(&s);
    try expectEqual(E.INVAL, c.set(uapi.OBJECT.PLANE, kms.ID.PROP_CRTC_ID, kms.crtcId(0), o).?);
    try expectEqual(@as(?E, null), c.set(uapi.OBJECT.PLANE, kms.ID.PROP_CRTC_ID, kms.crtcId(1), o));
}

test "virtio-gpu's outputs take a mode of any size within its bounds" {
    const any: kms.Screen = .{ .width = 1280, .height = 800, .any_size = true };
    var m = kms.mode(.{ .width = 1024, .height = 768 });
    try testing.expect(kms.modeFits(&m, any));
    m = kms.mode(.{ .width = 8193, .height = 600 });
    try testing.expect(!kms.modeFits(&m, any));
    m = kms.mode(.{ .width = 31, .height = 600 });
    try testing.expect(!kms.modeFits(&m, any));
    try expectEqual(@as(u32, 32), kms.minWidth(any));
    try expectEqual(@as(u32, 8192), kms.maxHeight(any));
    // A framebuffer smaller than the host's size is one.
    var cmd: uapi.FbCmd2 = .{ .width = 640, .height = 480, .pixel_format = uapi.FORMAT.XRGB8888 };
    cmd.handles[0] = 1;
    cmd.pitches[0] = 640 * 4;
    try expectEqual(@as(?E, null), kms.checkFb(&cmd, any));
}

test "virtio-gpu's version" {
    var v: uapi.SetVersion = .{ .drm_di_major = -1, .drm_di_minor = -1, .drm_dd_major = 0, .drm_dd_minor = 1 };
    var named = false;
    try expectEqual(@as(?E, null), kms.setVersionOf(&v, &named, &kms.virtio_gpu));
    try expectEqual(@as(i32, 0), v.drm_dd_major);
    v = .{ .drm_di_major = -1, .drm_di_minor = -1, .drm_dd_major = 1, .drm_dd_minor = 0 };
    try expectEqual(E.INVAL, kms.setVersionOf(&v, &named, &kms.virtio_gpu).?);
}

test "a connector's files of each output, numbered and back" {
    for (0..16) |h| for (kms.connector_kinds) |k| {
        const f = kms.connectorFile(k, h);
        const back = kms.fileOf(f);
        try expectEqual(k, back.kind);
        try expectEqual(@as(u8, @intCast(h)), back.head);
    };
    try expectEqual(kms.SysFile.status, kms.connectorFile(.status, 0));
}

var test_card: kms.PciCard = .{};

fn pciListing(c: *const kms.PciCard, dir: []const u8, out: []u8) []const u8 {
    var at: u64 = 0;
    var n: usize = 0;
    while (kms.sysNextIn(dir, &at, true, c)) |e| {
        const s = std.fmt.bufPrint(out[n..], "{s}{s} ", .{ e.name, switch (e.kind) {
            .directory => "/",
            .link => "@",
            .file => "",
        } }) catch unreachable;
        n += s.len;
    }
    return out[0..n];
}

test "a virtio-gpu card in /sys, as Linux lays it out on PCI" {
    const S = std.testing;
    const c = &test_card;
    try c.build(0, 4, 0, .{ .vendor = 0x1af4, .device = 0x1050, .subsystem_vendor = 0x1af4, .subsystem_device = 0x1100, .class = 0x038000, .revision = 1 }, 0, 2, false);
    const P = "/sys/devices/pci0000:00/0000:00:04.0";
    const C = P ++ "/virtio0/drm/card0";
    try S.expectEqualStrings("0000:00:04.0", c.slot);
    try S.expectEqualStrings(C["/sys".len..], c.devpath_card);
    const find = struct {
        fn f(card: *const kms.PciCard, p: []const u8) !?kms.SysNode {
            return kms.sysFindIn(p, true, card);
        }
    }.f;
    // What libdrm and udev follow: the card, its device (virtio), the
    // PCI device above it and its IDs.
    try S.expectEqualStrings("../../devices/pci0000:00/0000:00:04.0/virtio0/drm/card0", (try find(c, "/sys/dev/char/226:0")).?.link);
    try S.expectEqualStrings("../../devices/pci0000:00/0000:00:04.0/virtio0/drm/card0", (try find(c, "/sys/class/drm/card0")).?.link);
    try S.expectEqualStrings("../../../virtio0", (try find(c, C ++ "/device")).?.link);
    try S.expectEqualStrings("../../../../bus/virtio", (try find(c, P ++ "/virtio0/subsystem")).?.link);
    try S.expectEqualStrings("../../../bus/pci", (try find(c, P ++ "/subsystem")).?.link);
    try expectEqual(kms.SysFile.pci_vendor, (try find(c, P ++ "/vendor")).?.file);
    try expectEqual(kms.SysFile.pci_subsystem_device, (try find(c, P ++ "/subsystem_device")).?.file);
    try expectEqual(kms.SysFile.card_uevent, (try find(c, C ++ "/uevent")).?.file);
    // The connectors, each its files.
    try S.expectEqualStrings("../../devices/pci0000:00/0000:00:04.0/virtio0/drm/card0/card0-Virtual-2", (try find(c, "/sys/class/drm/card0-Virtual-2")).?.link);
    try expectEqual(kms.SysFile.modes, (try find(c, C ++ "/card0-Virtual-1/modes")).?.file);
    try expectEqual(kms.connectorFile(.edid, 1), (try find(c, C ++ "/card0-Virtual-2/edid")).?.file);
    try S.expectError(error.NotFound, find(c, C ++ "/card0-Virtual-2/x"));
    try S.expectError(error.NotFound, find(c, P ++ "/power"));
    try expectEqual(@as(?kms.SysNode, null), try find(c, "/sys/class/input"));
    // simpledrm's are not there.
    try expectEqual(@as(?kms.SysNode, null), try find(c, "/sys/devices/platform/simple-framebuffer.0"));

    var buf: [512]u8 = undefined;
    try S.expectEqualStrings("version card0@ card0-Virtual-1@ card0-Virtual-2@ ", pciListing(c, "/sys/class/drm", &buf));
    try S.expectEqualStrings("card0-Virtual-1/ card0-Virtual-2/ dev device@ subsystem@ uevent ", pciListing(c, C, &buf));
    try S.expectEqualStrings("dpms edid enabled modes status uevent device@ subsystem@ ", pciListing(c, C ++ "/card0-Virtual-2", &buf));
    try S.expectEqualStrings("pci/ virtio/ ", pciListing(c, "/sys/bus", &buf));
    // Every entry listed is found, as what it was listed as.
    for ([_][]const u8{ "/sys/class/drm", "/sys/dev/char", "/sys/devices", "/sys/devices/pci0000:00", P, P ++ "/virtio0", P ++ "/virtio0/drm", C, C ++ "/card0-Virtual-1", "/sys/bus/pci", "/sys/bus/pci/devices", "/sys/bus/pci/drivers", "/sys/bus/pci/drivers/virtio-pci", "/sys/bus/virtio", "/sys/bus/virtio/devices", "/sys/bus/virtio/drivers", "/sys/bus/virtio/drivers/virtio_gpu" }) |dir| {
        var at: u64 = 0;
        var seen: usize = 0;
        while (kms.sysNextIn(dir, &at, true, c)) |e| {
            seen += 1;
            if (std.mem.eql(u8, dir, "/sys/class/drm") and std.mem.eql(u8, e.name, "version")) continue;
            var path_buf: [160]u8 = undefined;
            const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir, e.name });
            const node = (try find(c, path)) orelse return error.TestUnexpectedResult;
            try expectEqual(@as(@TypeOf(e.kind), switch (node) {
                .directory => .directory,
                .file => .file,
                .link => .link,
            }), e.kind);
        }
        try testing.expect(seen != 0);
    }
}

test "virtio-gpu's own ioctl numbers and structures are Linux's" {
    const V = uapi.VIRTGPU;
    // As `virtgpu_drm.h` defines them (`DRM_IOCTL_VIRTGPU_*`), printed
    // as the others above.
    const cases = .{
        .{ V.MAP, 0xc0106441 },
        .{ V.EXECBUFFER, 0xc0406442 },
        .{ V.GETPARAM, 0xc0106443 },
        .{ V.RESOURCE_CREATE, 0xc0386444 },
        .{ V.RESOURCE_INFO, 0xc0106445 },
        .{ V.TRANSFER_FROM_HOST, 0xc02c6446 },
        .{ V.TRANSFER_TO_HOST, 0xc02c6447 },
        .{ V.WAIT, 0xc0086448 },
        .{ V.GET_CAPS, 0xc0186449 },
        .{ V.RESOURCE_CREATE_BLOB, 0xc030644a },
        .{ V.CONTEXT_INIT, 0xc010644b },
    };
    inline for (cases) |c| try std.testing.expectEqual(@as(u32, c[1]), c[0]);
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(uapi.VirtgpuExecbuffer, "in_syncobjs"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(uapi.VirtgpuResourceCreate, "bo_handle"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(uapi.VirtgpuTransfer, "offset"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(uapi.VirtgpuResourceCreateBlob, "pad"));
    // Every one of them is the device's own, and needs no master.
    inline for (cases) |c| try std.testing.expect(kms.need(uapi.nrOf(c[0])) == .anyone);
}

test "a virtio-gpu card with its render node in /sys" {
    const S = std.testing;
    const c = &test_card;
    try c.build(0, 2, 0, .{ .vendor = 0x1af4, .device = 0x1050, .subsystem_vendor = 0x1af4, .subsystem_device = 0x1100, .class = 0x038000, .revision = 1 }, 1, 1, true);
    const V = "/sys/devices/pci0000:00/0000:00:02.0/virtio1";
    const R = V ++ "/drm/renderD128";
    try S.expectEqualStrings(R["/sys".len..], c.devpath_render);
    const find = struct {
        fn f(card: *const kms.PciCard, p: []const u8) !?kms.SysNode {
            return kms.sysFindIn(p, true, card);
        }
    }.f;
    // What libdrm follows from a render node to its PCI device
    // (`drmGetDevice2`), and from the card to its render node
    // (`drmGetRenderDeviceNameFromFd`: the device's `drm` listed).
    try S.expectEqualStrings("../../devices/pci0000:00/0000:00:02.0/virtio1/drm/renderD128", (try find(c, "/sys/dev/char/226:128")).?.link);
    try S.expectEqualStrings("../../devices/pci0000:00/0000:00:02.0/virtio1/drm/renderD128", (try find(c, "/sys/class/drm/renderD128")).?.link);
    try S.expectEqualStrings("../../../virtio1", (try find(c, R ++ "/device")).?.link);
    try S.expectEqualStrings("../../../../../../class/drm", (try find(c, R ++ "/subsystem")).?.link);
    try expectEqual(kms.SysFile.render_dev, (try find(c, R ++ "/dev")).?.file);
    try expectEqual(kms.SysFile.render_uevent, (try find(c, R ++ "/uevent")).?.file);
    var buf: [512]u8 = undefined;
    try S.expectEqualStrings("card0/ renderD128/ ", pciListing(c, V ++ "/drm", &buf));
    try S.expectEqualStrings("226:0@ 226:128@ ", pciListing(c, "/sys/dev/char", &buf));
    try S.expectEqualStrings("version card0@ card0-Virtual-1@ renderD128@ ", pciListing(c, "/sys/class/drm", &buf));
    try S.expectEqualStrings("dev device@ subsystem@ uevent ", pciListing(c, R, &buf));
    // Without one, none.
    try c.build(0, 2, 0, .{ .vendor = 0x1af4, .device = 0x1050, .subsystem_vendor = 0x1af4, .subsystem_device = 0x1100, .class = 0x038000, .revision = 1 }, 1, 1, false);
    try expectEqual(@as(?kms.SysNode, null), try find(c, "/sys/dev/char/226:128"));
    try S.expectEqualStrings("card0/ ", pciListing(c, V ++ "/drm", &buf));
}

test "what a render node's file may call (DRM_RENDER_ALLOW)" {
    const R = uapi.IOCTL;
    const n = uapi.nrOf;
    for ([_]u32{ R.VERSION, R.GET_CAP, R.GEM_CLOSE, R.PRIME_HANDLE_TO_FD, R.PRIME_FD_TO_HANDLE, uapi.VIRTGPU.EXECBUFFER, uapi.VIRTGPU.GETPARAM, uapi.VIRTGPU.CONTEXT_INIT, uapi.VIRTGPU.RESOURCE_CREATE_BLOB }) |r| try testing.expect(kms.renderAllowed(n(r)));
    for ([_]u32{ R.GET_UNIQUE, R.GET_MAGIC, R.AUTH_MAGIC, R.SET_MASTER, R.DROP_MASTER, R.SET_CLIENT_CAP, R.SET_VERSION, R.WAIT_VBLANK, R.MODE_GETRESOURCES, R.MODE_CREATE_DUMB, R.MODE_MAP_DUMB, R.MODE_ADDFB2, R.MODE_ATOMIC, R.MODE_GETCONNECTOR }) |r| try testing.expect(!kms.renderAllowed(n(r)));
}

test "sync files' ioctl numbers and structures are Linux's" {
    // `sync_file.h`'s `SYNC_IOC_MERGE` and `SYNC_IOC_FILE_INFO`.
    try expectEqual(@as(u32, 0xc0303e03), uapi.SYNC_IOC.MERGE);
    try expectEqual(@as(u32, 0xc0383e04), uapi.SYNC_IOC.FILE_INFO);
    try expectEqual(@as(usize, 48), @sizeOf(uapi.SyncMergeData));
    try expectEqual(@as(usize, 56), @sizeOf(uapi.SyncFileInfo));
    try expectEqual(@as(usize, 80), @sizeOf(uapi.SyncFenceInfo));
    try expectEqual(@as(usize, 48), @offsetOf(uapi.SyncFileInfo, "sync_fence_info"));
    try expectEqual(@as(usize, 72), @offsetOf(uapi.SyncFenceInfo, "timestamp_ns"));
}

test "a dma-buf in a device's memory maps shared, inside it, by whole pages" {
    const size: u64 = 3 * 4096;
    try expectEqual(@as(?E, null), kms.dmabufMap(0, size, size, true));
    try expectEqual(@as(?E, null), kms.dmabufMap(4096, 2 * 4096, size, true));
    // A part of a page counts as the page, as `vma_pages` does.
    try expectEqual(@as(?E, null), kms.dmabufMap(2 * 4096, 100, size, true));
    try expectEqual(@as(?E, E.INVAL), kms.dmabufMap(2 * 4096, 4097, size, true));
    // Past its end, or from past it.
    try expectEqual(@as(?E, E.INVAL), kms.dmabufMap(0, size + 1, size, true));
    try expectEqual(@as(?E, E.INVAL), kms.dmabufMap(size, 4096, size, true));
    // A private mapping (one that would copy on write), or none at all.
    try expectEqual(@as(?E, E.INVAL), kms.dmabufMap(0, 4096, size, false));
    try expectEqual(@as(?E, E.INVAL), kms.dmabufMap(0, 0, size, true));
    // No overflow at the top of the offsets.
    try expectEqual(@as(?E, E.INVAL), kms.dmabufMap(std.math.maxInt(u64) & ~@as(u64, 4095), 4096, size, true));
    try expectEqual(@as(?E, E.INVAL), kms.dmabufMap(4096, std.math.maxInt(u64), size, true));
}
