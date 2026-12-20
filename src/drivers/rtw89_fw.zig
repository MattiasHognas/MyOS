//! The RTL8922AE's firmware file (`rtw89/rtw8922a_fw-4.bin` of Linux's
//! `linux-firmware`) read: which firmware in it is the chip's, its
//! header and sections, which signature section and key are the chip's,
//! the H2C packets its download is made of, and the elements after the
//! firmware (the BB MCU's firmware among them). As Linux's `rtw89` reads
//! it (`fw.c`, `fw.h`). Pure: no allocation, nothing but the bytes.
//!
//! The file is several firmwares behind one header (the multi-firmware
//! header, its first byte 0xFF): each entry a chip version, a type
//! (normal, WoWLAN, the log's formats) and where it is. After the last
//! firmware, at 16-byte steps, come elements: an id, a size and a body.

const std = @import("std");
const regs = @import("rtw89_regs.zig");

pub const Error = error{
    /// The file or a part of it is shorter than it says, or a field is
    /// out of range.
    Malformed,
    /// No firmware in the file for this chip version.
    NoFirmware,
    /// A header version or format the driver does not know.
    Unsupported,
    /// An element the chip needs is not in the file.
    MissingElement,
};

/// Firmware types (`enum rtw89_fw_type`).
pub const TYPE_NORMAL: u8 = 1;
pub const TYPE_WOWLAN: u8 = 3;
pub const TYPE_LOGFMT: u8 = 255;

const MFW_SIG: u8 = 0xFF;
const MFW_HDR_SIZE = 16;
const MFW_INFO_SIZE = 16;

fn le32(b: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, b[off..][0..4], .little);
}
fn le16(b: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, b[off..][0..2], .little);
}

/// The firmware of `kind` for chip version `cv` (`rtw89_mfw_recognize`):
/// the newest whose version is at most the chip's and that is not for
/// manufacturing tests. A file without the multi-firmware header is one
/// normal firmware.
pub fn find(file: []const u8, kind: u8, cv: u8) Error![]const u8 {
    if (file.len < MFW_HDR_SIZE or file[0] != MFW_SIG) {
        if (kind != TYPE_NORMAL) return error.NoFirmware;
        return file;
    }
    const n = file[1];
    if (n == 0 or MFW_HDR_SIZE + @as(usize, n) * MFW_INFO_SIZE > file.len) return error.Malformed;
    var best: ?usize = null;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const e = MFW_HDR_SIZE + i * MFW_INFO_SIZE;
        if (file[e + 1] != kind) continue;
        if (kind == TYPE_LOGFMT) {
            best = e;
            break;
        }
        const e_cv = file[e];
        const mp = file[e + 2];
        if (e_cv <= cv and mp == 0) {
            if (best == null or file[best.?] < e_cv) best = e;
        }
    }
    const e = best orelse return error.NoFirmware;
    const shift = le32(file, e + 4);
    const size = le32(file, e + 8);
    if (shift > file.len or size > file.len - shift) return error.Malformed;
    return file[shift..][0..size];
}

/// Where the firmwares end (`rtw89_mfw_get_size`): the last entry's end.
pub fn firmwaresEnd(file: []const u8) Error!usize {
    if (file.len < MFW_HDR_SIZE or file[0] != MFW_SIG) return error.Malformed;
    const n = file[1];
    if (n == 0 or MFW_HDR_SIZE + @as(usize, n) * MFW_INFO_SIZE > file.len) return error.Malformed;
    const e = MFW_HDR_SIZE + (@as(usize, n) - 1) * MFW_INFO_SIZE;
    const end = @as(usize, le32(file, e + 4)) + le32(file, e + 8);
    if (end > file.len) return error.Malformed;
    return end;
}

/// A firmware's version (`struct rtw89_fw_suit`'s).
pub const Version = struct {
    major: u8,
    minor: u8,
    sub: u8,
    idx: u8,
    cmd_ver: u8,
    hdr_ver: u8,
};

/// The header's version fields (`rtw89_fw_update_ver`): only header
/// version 1 is the RTL8922A's.
pub fn version(fw: []const u8) Error!Version {
    if (fw.len < HDR_V1_SIZE) return error.Malformed;
    const w1 = le32(fw, 4);
    const w3 = le32(fw, 12);
    const hdr_ver: u8 = @intCast(regs.get(regs.genmask(31, 24), w3));
    if (hdr_ver != 1) return error.Unsupported;
    return .{
        .major = @truncate(w1),
        .minor = @truncate(w1 >> 8),
        .sub = @truncate(w1 >> 16),
        .idx = @truncate(w1 >> 24),
        .cmd_ver = @intCast(regs.get(regs.genmask(23, 16), w3)),
        .hdr_ver = hdr_ver,
    };
}

/// Header version 1's fixed part: twelve words, then 16 bytes a section.
pub const HDR_V1_SIZE = 48;
const SECTION_SIZE = 16;
pub const MAX_SECTIONS = 10;
/// A section's checksum, when it has one, is 8 bytes after it.
const SECTION_CHKSUM_LEN = 8;
const SECURITY_SECTION_TYPE = 9;
const SECURITY_SIGLEN = 512;
const SECURITY_CHKSUM_LEN = 8;
const FORMATTED_MSSC: u32 = 0xFF;
const MSS_POOL_DEFKEYSETS_SIZE = 8;
const MSS_SIGNATURE = "MSSKPOOL";
const MSS_POOL_HDR_SIZE = 32;

/// A section of the firmware as it is downloaded
/// (`struct rtw89_fw_hdr_section_info`).
pub const Section = struct {
    /// Its bytes in the file (its checksum included).
    data: []const u8 = &.{},
    kind: u8 = 0,
    /// Not downloaded: a signature section other than the one the chip's
    /// key chose.
    ignore: bool = false,
    /// The key copied over the last `key.len` bytes of the section's
    /// last packet, for a chip with secure boot.
    key: []const u8 = &.{},
};

/// What the header says (`struct rtw89_fw_bin_info`).
pub const Info = struct {
    /// The header's bytes, of which the first `hdr_len - dynamic_hdr_len`
    /// are sent (`__rtw89_fw_download_hdr`).
    hdr_len: u32,
    dynamic_hdr_len: u32,
    /// The most bytes a download packet carries.
    part_size: u32,
    dsp_checksum: bool,
    idmem_share_mode: u8,
    n_sections: u8,
    sections: [MAX_SECTIONS]Section,
    secure_section_exist: bool,
};

/// The firmware's header and sections, the signature sections chosen by
/// `sec` (`rtw89_fw_hdr_parser_v1`).
pub fn parse(fw: []const u8, sec: anytype) Error!Info {
    if (fw.len < HDR_V1_SIZE) return error.Malformed;
    const w5 = le32(fw, 20);
    const w6 = le32(fw, 24);
    const w7 = le32(fw, 28);
    var info: Info = .{
        .hdr_len = 0,
        .dynamic_hdr_len = 0,
        .part_size = regs.get(regs.genmask(15, 0), w7),
        .dsp_checksum = w6 & regs.bit(24) != 0,
        .idmem_share_mode = @intCast(regs.get(regs.genmask(21, 18), w7)),
        .n_sections = @intCast(regs.get(regs.genmask(15, 8), w6)),
        .sections = @splat(.{}),
        .secure_section_exist = false,
    };
    if (info.n_sections > MAX_SECTIONS or info.part_size == 0) return error.Malformed;
    const base_len: u32 = HDR_V1_SIZE + @as(u32, info.n_sections) * SECTION_SIZE;
    if (base_len > fw.len) return error.Malformed;
    if (w7 & regs.bit(16) != 0) {
        info.hdr_len = regs.get(regs.genmask(31, 16), w5);
        if (info.hdr_len < base_len + 4 or info.hdr_len > fw.len) return error.Malformed;
        info.dynamic_hdr_len = info.hdr_len - base_len;
        if (le32(fw, base_len) != info.dynamic_hdr_len) return error.Malformed;
    } else {
        info.hdr_len = base_len;
    }
    var bin: usize = info.hdr_len;
    var i: usize = 0;
    while (i < info.n_sections) : (i += 1) {
        const s = HDR_V1_SIZE + i * SECTION_SIZE;
        const w1 = le32(fw, s + 4);
        const w2 = le32(fw, s + 8);
        var len: usize = regs.get(regs.genmask(23, 0), w1);
        if (w1 & regs.bit(28) != 0) len += SECTION_CHKSUM_LEN;
        const kind: u8 = @intCast(regs.get(regs.genmask(27, 24), w1));
        if (len > fw.len - bin) return error.Malformed;
        var section: Section = .{ .data = fw[bin..][0..len], .kind = kind };
        var mssc_len: usize = 0;
        if (kind == SECURITY_SECTION_TYPE) {
            mssc_len = try securitySection(fw[bin..], &info, &section, w2 & 0xFF, sec);
        }
        info.sections[i] = section;
        if (mssc_len > fw.len - bin - len) return error.Malformed;
        bin += len + mssc_len;
    }
    if (bin != fw.len) return error.Malformed;
    return info;
}

/// A signature section: how many bytes of signatures follow it, and the
/// key the chip's efuse chose (`__parse_security_section`). `content`
/// begins at the section.
fn securitySection(content: []const u8, info: *Info, section: *Section, mssc: u32, sec: anytype) Error!usize {
    if (mssc == FORMATTED_MSSC) return formattedMssc(content, info, section, sec);
    var mssc_len: usize = mssc * SECURITY_SIGLEN;
    if (info.dsp_checksum) mssc_len += mssc * SECURITY_CHKSUM_LEN;
    if (sec.secure_boot) {
        // The older form's index (`mss_idx`) is the AX chips'; the
        // RTL8922A's files carry the formatted pool.
        return error.Unsupported;
    }
    info.secure_section_exist = true;
    return mssc_len;
}

/// The key pool after a formatted signature section
/// (`__parse_formatted_mssc`): its header, a bit map of which keys it
/// holds, and the keys.
fn formattedMssc(content: []const u8, info: *Info, section: *Section, sec: anytype) Error!usize {
    const len = section.data.len;
    if (len < 62 or content.len < len + MSS_POOL_HDR_SIZE) return error.Malformed;
    const pool = content[len..];
    if (!std.mem.eql(u8, pool[0..8], MSS_SIGNATURE)) return error.Malformed;
    const key_raw_offset = le32(pool, 12);
    const defen = pool[16];
    const rmpfmt = pool[20];
    const mssdev_max = pool[21];
    const keypair_num = le16(pool, 22);
    const msscust_max = le16(pool, 24);
    const msskey_num_max = le16(pool, 26);
    if (rmpfmt != 0) return error.Unsupported;
    var rmp_tbl_size: usize = (@as(usize, msskey_num_max) * msscust_max * mssdev_max) >> 3;
    if (defen != 0) rmp_tbl_size += MSS_POOL_DEFKEYSETS_SIZE;
    if (rmp_tbl_size + MSS_POOL_HDR_SIZE != key_raw_offset) return error.Malformed;
    var key_sign_len: usize = le16(section.data, 60) >> 2;
    if (key_sign_len == 0) key_sign_len = 512;
    if (info.dsp_checksum) key_sign_len += SECURITY_CHKSUM_LEN;
    const mssc_len = MSS_POOL_HDR_SIZE + rmp_tbl_size + @as(usize, keypair_num) * key_sign_len;
    if (pool.len < mssc_len) return error.Malformed;

    if (sec.secure_boot) {
        const sb_sel_ver = le32(section.data, 58);
        const chosen = if (sb_sel_ver != 0 and sb_sel_ver != sec.sb_sel_mgn)
            null
        else
            keyIndex(pool[MSS_POOL_HDR_SIZE..][0..rmp_tbl_size], defen != 0, msskey_num_max, msscust_max, sec);
        if (chosen) |k| {
            if (k >= keypair_num) return error.Malformed;
            const at = key_raw_offset + k * key_sign_len;
            section.key = pool[at..][0..key_sign_len];
        } else {
            section.ignore = true;
            return mssc_len;
        }
    }
    // Only the first signature section that is the chip's is sent.
    if (info.secure_section_exist) {
        section.ignore = true;
    } else {
        info.secure_section_exist = true;
    }
    return mssc_len;
}

/// Which key of the pool is the chip's (`__get_mssc_key_idx`): its bit
/// in the map, and its index the bits set before it. Null when the pool
/// does not hold it.
fn keyIndex(rmp: []const u8, defen: bool, key_num_max: u16, cust_max: u16, sec: anytype) ?usize {
    var sel: usize = 0;
    if (sec.mss_dev_type == 0xF) {
        if (!defen) return null;
        sel = @as(usize, sec.mss_cust_idx) * key_num_max + sec.mss_key_num;
    } else {
        if (defen) sel = MSS_POOL_DEFKEYSETS_SIZE << 3;
        sel += @as(usize, sec.mss_dev_type) * key_num_max * cust_max +
            @as(usize, sec.mss_cust_idx) * key_num_max + sec.mss_key_num;
    }
    const byte = sel >> 3;
    const b: u3 = @intCast(sel & 7);
    if (byte >= rmp.len) return null;
    if (rmp[byte] & (@as(u8, 1) << b) == 0) return null;
    var idx: usize = @popCount(rmp[byte] & ((@as(u8, 1) << b) - 1));
    for (rmp[0..byte]) |x| idx += @popCount(x);
    return idx;
}

// The H2C packets of a download.

/// An H2C command's header (`struct fwcmd_hdr`): 8 bytes before its body.
pub const H2C_HDR_LEN = 8;
pub const H2C_CAT_MAC: u32 = 1;
pub const H2C_CL_MAC_FWDL: u32 = 3;
pub const H2C_FUNC_MAC_FWHDR_DL: u32 = 0;
pub const FWCMD_TYPE_H2C: u32 = 0;

/// The header's two words for a command of `len` bytes of body
/// (`rtw89_h2c_pkt_set_hdr_fwdl`).
pub fn h2cHeader(cat: u32, class: u32, func: u32, seq: u8, len: u32, rec_ack: bool, done_ack: bool) [H2C_HDR_LEN]u8 {
    const w0 = regs.field(regs.genmask(19, 16), FWCMD_TYPE_H2C) |
        regs.field(regs.genmask(1, 0), cat) |
        regs.field(regs.genmask(7, 2), class) |
        regs.field(regs.genmask(15, 8), func) |
        regs.field(regs.genmask(31, 24), seq);
    var w1 = regs.field(regs.genmask(13, 0), len + H2C_HDR_LEN);
    if (rec_ack) w1 |= regs.bit(14);
    if (done_ack) w1 |= regs.bit(15);
    var out: [H2C_HDR_LEN]u8 = undefined;
    std.mem.writeInt(u32, out[0..4], w0, .little);
    std.mem.writeInt(u32, out[4..8], w1, .little);
    return out;
}

/// The header as it is sent (`__rtw89_fw_download_tweak_hdr_v1`): without
/// its dynamic part, the part size written in, and the sections that are
/// not sent taken out (the others moved up, their number corrected).
/// Into `out`; its length.
pub fn downloadHeader(fw: []const u8, info: *const Info, out: []u8) Error!usize {
    var len: usize = info.hdr_len - info.dynamic_hdr_len;
    if (out.len < len or fw.len < len) return error.Malformed;
    @memcpy(out[0..len], fw[0..len]);
    var w7 = le32(out, 28);
    w7 = (w7 & ~regs.genmask(15, 0)) | regs.field(regs.genmask(15, 0), info.part_size);
    std.mem.writeInt(u32, out[28..32], w7, .little);
    var dst: usize = 0;
    var i: usize = 0;
    while (i < info.n_sections) : (i += 1) {
        if (info.sections[i].ignore) continue;
        if (dst != i) {
            const from = HDR_V1_SIZE + i * SECTION_SIZE;
            const to = HDR_V1_SIZE + dst * SECTION_SIZE;
            std.mem.copyForwards(u8, out[to..][0..SECTION_SIZE], out[from..][0..SECTION_SIZE]);
        }
        dst += 1;
    }
    var w6 = le32(out, 24);
    w6 = (w6 & ~regs.genmask(15, 8)) | regs.field(regs.genmask(15, 8), @intCast(dst));
    std.mem.writeInt(u32, out[24..28], w6, .little);
    len -= (info.n_sections - dst) * SECTION_SIZE;
    return len;
}

/// The packets a section is sent in (`__rtw89_fw_download_main`): at
/// most `part_size` bytes each, the chosen key over the end of the last
/// when the section is no longer than one packet.
pub const Parts = struct {
    section: *const Section,
    part_size: usize,
    at: usize = 0,

    pub fn next(p: *Parts, buf: []u8) ?[]const u8 {
        const s = p.section;
        if (s.ignore or p.at >= s.data.len) return null;
        const n = @min(s.data.len - p.at, p.part_size);
        if (buf.len < n) return null;
        @memcpy(buf[0..n], s.data[p.at..][0..n]);
        const copy_key = s.key.len != 0 and s.data.len <= p.part_size and s.data.len >= s.key.len;
        if (copy_key) @memcpy(buf[n - s.key.len .. n], s.key);
        p.at += n;
        return buf[0..n];
    }
};

// The elements after the firmwares.

pub const ELEMENT_ALIGN = 16;
/// An element's header (`struct rtw89_fw_element_hdr`): id, size (of the
/// body), version, the chip's id, reserved words, and 8 bytes that each
/// kind of element uses its own way (the BB MCU firmware's chip version
/// in the first). The size does not count these 32 bytes.
pub const ELEMENT_HDR_SIZE = 32;

/// The element ids (`enum rtw89_fw_element_id`) the driver names.
pub const ElementId = enum(u32) {
    bbmcu0 = 0,
    bbmcu1 = 1,
    bb_reg = 2,
    bb_gain = 3,
    radio_a = 4,
    radio_b = 5,
    radio_c = 6,
    radio_d = 7,
    rf_nctl = 8,
    txpwr_byrate = 9,
    txpwr_lmt_2ghz = 10,
    txpwr_lmt_5ghz = 11,
    txpwr_lmt_6ghz = 12,
    txpwr_lmt_ru_2ghz = 13,
    txpwr_lmt_ru_5ghz = 14,
    txpwr_lmt_ru_6ghz = 15,
    tx_shape_lmt = 16,
    tx_shape_lmt_ru = 17,
    txpwr_trk = 18,
    rfklog_fmt = 19,
    regd = 20,
    afe_pwr_seq = 27,
    _,
};

/// The elements the RTL8922A cannot do without
/// (`RTW89_BE_GEN_DEF_NEEDED_FW_ELEMENTS`), a bit per id.
pub const NEEDED_ELEMENTS: u32 = blk: {
    var m: u32 = 0;
    for ([_]u32{ 0, 2, 4, 5, 8, 18, 9, 10, 11, 12, 13, 14, 15, 16, 17 }) |id| m |= 1 << id;
    break :blk m;
};

/// An element: its id, its version, the header's 8 bytes of its own and
/// its body (after the header).
pub const Element = struct {
    id: u32,
    ver: [4]u8,
    /// The chip id the element is for (0: any), as the XTAL SI names it.
    aid: u16,
    priv: [8]u8,
    body: []const u8,
};

/// The elements of the file, in order (`rtw89_fw_recognize_elements`).
pub const Elements = struct {
    file: []const u8,
    at: usize,

    pub fn init(file: []const u8) Error!Elements {
        const end = try firmwaresEnd(file);
        return .{ .file = file, .at = std.mem.alignForward(usize, end, ELEMENT_ALIGN) };
    }

    pub fn next(e: *Elements) ?Element {
        if (e.at + ELEMENT_HDR_SIZE >= e.file.len) return null;
        const size = le32(e.file, e.at + 4);
        // As Linux: an element that runs past the end ends the list.
        if (e.at + size >= e.file.len or e.file.len - e.at - ELEMENT_HDR_SIZE < size) return null;
        const el: Element = .{
            .id = le32(e.file, e.at),
            .ver = e.file[e.at + 8 ..][0..4].*,
            .aid = std.mem.readInt(u16, e.file[e.at + 12 ..][0..2], .little),
            .priv = e.file[e.at + 24 ..][0..8].*,
            .body = e.file[e.at + ELEMENT_HDR_SIZE ..][0..size],
        };
        e.at = std.mem.alignForward(usize, e.at + ELEMENT_HDR_SIZE + size, ELEMENT_ALIGN);
        return el;
    }
};

/// What the elements give the download: the BB MCU's firmware for the
/// chip's version (the first whose version is at most the chip's: they
/// come newest first), and which needed elements the file has.
pub const ElementSummary = struct {
    bbmcu0: ?[]const u8 = null,
    found: u32 = 0,

    pub fn missing(s: ElementSummary) u32 {
        return NEEDED_ELEMENTS & ~s.found;
    }
};

pub fn summarize(file: []const u8, cv: u8) Error!ElementSummary {
    var s: ElementSummary = .{};
    var it = try Elements.init(file);
    while (it.next()) |el| {
        if (el.id == @backingInt(ElementId.bbmcu0)) {
            // The chip version it is for in the header's own bytes, the
            // firmware its body.
            if (cv < el.priv[0] or s.bbmcu0 != null) continue;
            s.bbmcu0 = el.body;
        }
        if (el.id < 32) s.found |= @as(u32, 1) << @intCast(el.id);
    }
    return s;
}

/// The name of the firmware file the driver loads, under `/usr/lib/firmware`.
pub const FILE_NAME = "rtw89/rtw8922a_fw-4.bin";
