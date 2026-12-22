//! The card's VRAM in the model, as the driver reaches it once GSP-RM
//! runs: the framebuffer's regions GSP-RM's static information gives,
//! BAR 1's root page directory GSP-RM made (with a table of its own
//! under it), the memory itself as sparse pages behind BAR 0's window,
//! and the TLB invalidation.
//!
//! VRAM never written reads as a pattern, so a table the driver did not
//! clear shows. A write through the window into GSP-RM's memory (other
//! than BAR 1's tables), a window set past the framebuffer, or a TLB
//! invalidation asked for wrongly is a violation; `walk` reads a page
//! table as the MMU would, for the tests to check against.

const std = @import("std");
const nv = @import("nvidia");
const regs = nv.regs;
const gsp = nv.gsp;
const mmu = nv.mmu;

pub const MiB: u64 = 1 << 20;
pub const GARBAGE: u32 = 0xbad0_bad0;

pub const Flush = struct { pdb: u64, ctrl: u32 };

pub const VramModel = struct {
    gpa: std.mem.Allocator,
    pages: std.AutoHashMapUnmanaged(u64, *[1024]u32) = .empty,
    window: u64 = 0,
    flush_pdb_lo: u32 = 0,
    flush_pdb_hi: u32 = 0,
    flush_busy: bool = false,
    flushes: std.ArrayList(Flush) = .empty,
    window_writes: u64 = 0,

    // Knobs, set before the boot.

    /// Where usable VRAM ends (region 0 from 0 to here); null: 512 MiB
    /// below the framebuffer's end.
    usable_top: ?u64 = null,
    /// A second usable region, with a reserved hole before it.
    split: bool = false,
    /// BAR 1's size, as configuration space says it.
    bar1_size: u64 = 256 * MiB,
    /// BAR 1's root page directory as GSP-RM made it: none (0), an empty
    /// root, or a root naming a table of GSP-RM's under it.
    bar1_root: enum { none, empty, with_table } = .with_table,
    /// The TLB invalidation never ends.
    flush_stuck: bool = false,
    /// The framebuffer as one shared mapping of a memory file, and BAR 1's
    /// aperture mapping its pages where BAR 1's tables say after each of
    /// the hub's invalidations: the CPU's view through BAR 1 and VRAM
    /// are then the same bytes, as on the card. For the whole driver's
    /// test; VRAM never written reads as zeros there.
    flat_mode: bool = false,
    flat: ?[]align(4096) u8 = null,
    aperture: ?[]align(4096) u8 = null,
    /// For each page of the aperture, the VRAM address it shows plus one
    /// (0: none).
    ap_vram: []u64 = &.{},
    fd: i32 = -1,
    /// The aperture's pages looked at again (tests).
    bar1_syncs: u32 = 0,

    // Set at the boot.

    fb_size: u64 = 0,
    gsp_lo: u64 = 0,
    bar1_pdb: u64 = 0,
    bar1_pde3: u64 = 0,
    bar2_pdb: u64 = 0,

    pub fn deinit(v: *VramModel) void {
        if (v.aperture) |a| std.posix.munmap(a);
        if (v.flat) |a| std.posix.munmap(a);
        if (v.fd >= 0) _ = std.os.linux.close(v.fd);
        if (v.ap_vram.len != 0) v.gpa.free(v.ap_vram);
        var it = v.pages.valueIterator();
        while (it.next()) |p| v.gpa.destroy(p.*);
        v.pages.deinit(v.gpa);
        v.flushes.deinit(v.gpa);
    }

    /// The static information's memory part, and GSP-RM's BAR 1 tables
    /// in VRAM, for a framebuffer of `fb_size` bytes.
    pub fn fill(v: *VramModel, info: *gsp.StaticInfo, fb_size: u64) void {
        v.fb_size = fb_size;
        if (v.flat_mode) v.makeFlat(fb_size) catch @panic("the model's flat VRAM");
        const top = v.usable_top orelse fb_size - 512 * MiB;
        v.gsp_lo = fb_size - 512 * MiB;
        var n: u32 = 0;
        if (v.split) {
            info.fb_regions[n] = region(0, 1024 * MiB, false);
            n += 1;
            info.fb_regions[n] = .{ .base = 1024 * MiB, .limit = 1088 * MiB - 1, .reserved = 1, .performance = 0, .support_compressed = 0, .support_iso = 0, .protected = 0, .black_list = @splat(0) };
            n += 1;
            info.fb_regions[n] = region(1088 * MiB, top, false);
            n += 1;
        } else {
            info.fb_regions[n] = region(0, top, false);
            n += 1;
        }
        info.fb_regions[n] = region(v.gsp_lo, fb_size, true);
        n += 1;
        info.num_fb_regions = n;
        info.fb_length = fb_size;
        v.bar1_pdb = v.gsp_lo + 64 * MiB;
        v.bar1_pde3 = v.bar1_pdb + 4096;
        v.bar2_pdb = v.gsp_lo + 65 * MiB;
        switch (v.bar1_root) {
            .none => {},
            .empty => {
                info.bar1_pde_base = v.bar1_pdb;
                v.zero(v.bar1_pdb);
            },
            .with_table => {
                info.bar1_pde_base = v.bar1_pdb;
                v.zero(v.bar1_pdb);
                v.zero(v.bar1_pde3);
                // Root entry 0 names a directory of GSP-RM's, as the
                // first three levels of a BAR it built would.
                v.put64(v.bar1_pdb, mmu.pde(v.bar1_pde3));
            },
        }
        info.bar2_pde_base = v.bar2_pdb;
    }

    fn region(lo: u64, hi: u64, protected: bool) gsp.FbRegion {
        return .{ .base = lo, .limit = hi - 1, .reserved = 0, .performance = 0, .support_compressed = 1, .support_iso = 1, .protected = @intFromBool(protected), .black_list = @splat(0) };
    }

    fn zero(v: *VramModel, at: u64) void {
        if (v.flat) |f| return @memset(f[@intCast(at)..][0..4096], 0);
        const p = v.page(at) orelse return;
        @memset(p, 0);
    }

    fn page(v: *VramModel, addr: u64) ?*[1024]u32 {
        const key = addr / 4096;
        const e = v.pages.getOrPut(v.gpa, key) catch return null;
        if (!e.found_existing) {
            const p = v.gpa.create([1024]u32) catch {
                _ = v.pages.remove(key);
                return null;
            };
            @memset(p, GARBAGE);
            e.value_ptr.* = p;
        }
        return e.value_ptr.*;
    }

    pub fn get32(v: *VramModel, addr: u64) u32 {
        if (v.flat) |f| return std.mem.readInt(u32, f[@intCast(addr)..][0..4], .little);
        const p = v.pages.get(addr / 4096) orelse return GARBAGE;
        return p[(addr % 4096) / 4];
    }

    pub fn put32(v: *VramModel, addr: u64, value: u32) void {
        if (v.flat) |f| return std.mem.writeInt(u32, f[@intCast(addr)..][0..4], value, .little);
        const p = v.page(addr) orelse return;
        p[(addr % 4096) / 4] = value;
    }

    pub fn get64(v: *VramModel, addr: u64) u64 {
        return @as(u64, v.get32(addr + 4)) << 32 | v.get32(addr);
    }

    pub fn put64(v: *VramModel, addr: u64, value: u64) void {
        v.put32(addr, @truncate(value));
        v.put32(addr + 4, @truncate(value >> 32));
    }

    /// GSP-RM's BAR 1 tables, which the driver may write.
    fn bar1Table(v: *const VramModel, addr: u64) bool {
        if (v.bar1_root == .none) return false;
        const p = addr & ~@as(u64, 4095);
        return p == v.bar1_pdb or (v.bar1_root == .with_table and p == v.bar1_pde3);
    }

    // The bus, for the registers this part has.

    pub fn read(v: *VramModel, off: u32) ?u32 {
        if (off >= regs.PRAMIN and off < regs.PRAMIN + regs.PRAMIN_SIZE) return v.get32(v.window + (off - regs.PRAMIN));
        return switch (off) {
            regs.PRAMIN_WINDOW => @intCast(v.window >> regs.PRAMIN_WINDOW_SHIFT),
            regs.TLB_FLUSH_CTRL => if (v.flush_busy) regs.TLB_FLUSH_TRIGGER else 0,
            else => null,
        };
    }

    /// The write taken (true), or not this part's register; a broken rule
    /// given back in `bad`.
    pub fn write(v: *VramModel, off: u32, value: u32, bad: *?[]const u8) bool {
        if (off >= regs.PRAMIN and off < regs.PRAMIN + regs.PRAMIN_SIZE) {
            const at = v.window + (off - regs.PRAMIN);
            if (at >= v.fb_size) {
                bad.* = "a write through the window past the framebuffer";
            } else if (at >= v.gsp_lo and !v.bar1Table(at)) {
                bad.* = "a write through the window into GSP-RM's memory";
            } else {
                v.put32(at, value);
                v.window_writes += 1;
            }
            return true;
        }
        switch (off) {
            regs.PRAMIN_WINDOW => {
                const base = @as(u64, value) << regs.PRAMIN_WINDOW_SHIFT;
                if (base >= v.fb_size) bad.* = "the window set past the framebuffer";
                v.window = base;
            },
            regs.TLB_FLUSH_PDB_LO => v.flush_pdb_lo = value,
            regs.TLB_FLUSH_PDB_HI => v.flush_pdb_hi = value,
            regs.TLB_FLUSH_CTRL => {
                if (value & regs.TLB_FLUSH_TRIGGER == 0) bad.* = "a TLB invalidation without its trigger";
                if (v.flush_busy) bad.* = "a TLB invalidation while one runs";
                const pdb = (@as(u64, v.flush_pdb_hi) << 40) | (@as(u64, v.flush_pdb_lo) << 8);
                v.flushes.append(v.gpa, .{ .pdb = pdb, .ctrl = value }) catch {};
                v.flush_busy = v.flush_stuck;
                if (v.aperture != null and value & regs.TLB_FLUSH_HUB_ONLY != 0) v.syncBar1();
            },
            else => return false,
        }
        return true;
    }

    // The flat framebuffer and BAR 1's aperture.

    fn makeFlat(v: *VramModel, fb_size: u64) !void {
        const linux = std.os.linux;
        v.fd = try std.posix.memfd_create("vram", 0);
        if (linux.errno(linux.ftruncate(v.fd, @intCast(fb_size))) != .SUCCESS) return error.Truncate;
        v.flat = try std.posix.mmap(null, @intCast(fb_size), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, v.fd, 0);
        v.aperture = try std.posix.mmap(null, @intCast(v.bar1_size), .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        v.ap_vram = try v.gpa.alloc(u64, @intCast(v.bar1_size / 4096));
        @memset(v.ap_vram, 0);
    }

    /// The aperture's pages mapped onto the VRAM BAR 1's tables name now,
    /// those that name none made unreachable.
    fn syncBar1(v: *VramModel) void {
        const ap = v.aperture.?;
        v.bar1_syncs += 1;
        for (v.ap_vram, 0..) |*cur, i| {
            const va = @as(u64, i) * 4096;
            var want: u64 = 0;
            if (v.walk(v.bar1_pdb, va) catch null) |w| {
                if ((w.entry >> 1) & 3 == 0) want = (w.entry & mmu.ADDR_MASK) + va % w.page.bytes() + 1;
            }
            if (want == cur.*) continue;
            const at: [*]align(4096) u8 = @alignCast(ap.ptr + va);
            if (want != 0) {
                _ = std.posix.mmap(at, 4096, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .FIXED = true }, v.fd, want - 1) catch @panic("BAR 1's aperture");
            } else {
                _ = std.posix.mmap(at, 4096, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = true }, -1, 0) catch @panic("BAR 1's aperture");
            }
            cur.* = want;
        }
    }

    // The MMU's reading.

    pub const Walked = struct { entry: u64, page: mmu.Page };

    /// What the MMU finds for `va` under the root at `root`: the page's
    /// entry and size, or null. A level that names a page above where a
    /// page may be, or a big page's entry sending the MMU to a small
    /// table that is not there, is given back as an error.
    pub fn walk(v: *VramModel, root: u64, va: u64) error{Malformed}!?Walked {
        var table = root;
        for (mmu.LEVELS[0..mmu.PD0], 0..) |l, lvl| {
            const e = v.get64(table + mmu.index(va, l) * l.size);
            if (e & 1 != 0) {
                if (lvl != 3) return error.Malformed;
                return .{ .entry = e, .page = .m512 };
            }
            if ((e >> 1) & 3 == 0) return null;
            if ((e >> 1) & 3 != 1) return error.Malformed;
            table = e & mmu.ADDR_MASK;
        }
        const at = table + mmu.index(va, mmu.LEVELS[mmu.PD0]) * 16;
        const lo = v.get64(at);
        const hi = v.get64(at + 8);
        if (lo & 1 != 0) return .{ .entry = lo, .page = .m2 };
        if ((lo >> 1) & 3 != 0) {
            const e = v.get64((lo & mmu.BIG_ADDR_MASK) + mmu.index(va, mmu.LPT) * 8);
            if (e & 1 != 0) return .{ .entry = e, .page = .k64 };
            // Not valid: "no small page here", or look at the small table.
            if (e == mmu.LPTE_NO_VALID_4K) return null;
            if (e != 0) return error.Malformed;
            if ((hi >> 1) & 3 == 0) return error.Malformed;
        }
        if ((hi >> 1) & 3 == 0) return null;
        const e = v.get64((hi & mmu.ADDR_MASK) + mmu.index(va, mmu.LEVELS[5]) * 8);
        if (e & 1 != 0) return .{ .entry = e, .page = .k4 };
        if (e != 0) return error.Malformed;
        return null;
    }

    /// GSP-RM's BAR 1 tables as it made them: true when nothing of the
    /// driver's is left in them.
    pub fn bar1Clean(v: *VramModel) bool {
        if (v.bar1_root == .none) return true;
        var i: u64 = 0;
        while (i < 512) : (i += 1) {
            const e = v.get64(v.bar1_pdb + i * 8);
            const want: u64 = if (i == 0 and v.bar1_root == .with_table) mmu.pde(v.bar1_pde3) else 0;
            if (e != want) return false;
            if (v.bar1_root == .with_table and v.get64(v.bar1_pde3 + i * 8) != 0) return false;
        }
        return true;
    }
};
