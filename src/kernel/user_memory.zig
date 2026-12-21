//! The memory of a running program: regions, and pages given on demand.
//!
//! A process's address space is described by its regions
//! (`vm_regions.zig`): the program's segments, the stack, the `brk` heap
//! and its `mmap`s. Anonymous memory is not there until it is touched:
//! `mmap` and `brk` only record a region, the first access to a page
//! faults, and `handleFault` gives it a zeroed page. So a program can
//! reserve address space far beyond the machine's memory (garbage
//! collectors reserve tens of gigabytes) and pay for what it uses.
//!
//! ## What a process pays
//!
//! Every page given on demand, and every page table that had to be added
//! for it, counts against the process's memory limit
//! (`process.Limits.max_pages`), like the pages of its program. `munmap`
//! and the like give the count back. Reserving costs nothing.
//!
//! ## Running out
//!
//! When a fault cannot be given a page (the machine has none left, or the
//! process is at its limit), the process is killed, as for any fault it
//! cannot recover from; nothing else is. A system call that needs memory
//! fails with `ENOMEM` instead.
//!
//! ## Permissions
//!
//! A region's permissions are in its pages' entries: writable or not,
//! executable or not. A region with no permissions (`PROT_NONE`) keeps
//! pages it already has, with the program locked out of them, so
//! protecting memory and unprotecting it again loses nothing.
//!
//! ## Locking
//!
//! A process's regions, `brk` and page tables are protected by its
//! address-space lock (`docs/locking.md`). The page-fault handler takes it
//! too, once, after zeroing the page it will most likely need without it;
//! a page of a file on a disk is read with it let go, and the lock taken
//! again to map it ("A page of a file on a disk", at `handleFault`).
//! Pages are allocated under it; the list of regions may allocate from
//! the heap under it. Both rank after it. The page cache's lock ranks
//! after it too: a shared mapping of a file on a disk maps the cache's
//! pages (`filemap.zig`).
//!
//! ## Unmapping after the lock
//!
//! Measured at 8 CPUs (2026-11-30), `munmap` held the lock some 15 times
//! as long as a fault or an `mmap` did: it waited, holding it, for every
//! CPU that runs the process to flush the range from its TLB. So `munmap`
//! takes the range out of the regions and the page tables under the lock,
//! lets the lock go, and then flushes and frees (`vmm.Unmapped`), with
//! interrupts off throughout so that it is not preempted in between. Until
//! the flush is done another CPU may still reach the old pages through
//! its TLB. That is safe, and the same as on Linux (whose `munmap` flushes
//! under its lock taken for reading), because of three rules:
//!
//! 1. Nothing is freed before the flush: the pages and the page tables
//!    taken out wait in the `Unmapped` until every CPU has flushed (the
//!    order `vmm.unmap` keeps).
//! 2. Nothing is mapped in the range before the flush. The range is
//!    recorded in a slot of `UserMemory.retiring` under the lock, before
//!    the lock is let go, and the slot is let go only after the flush. No
//!    region is placed over a busy slot (`placeFree`, `isFreeNow`, and
//!    `waitRetired` for an address asked for), so no fault maps a page
//!    there either (a fault maps only within a region; checked in
//!    `handleFault`). Otherwise a CPU with an old translation would reach
//!    the old page at an address that is now a new mapping's.
//! 3. An `munmap` of a range with a busy slot in it waits for that slot
//!    first: once it returns, nothing reaches the old pages, as when the
//!    two calls take turns.
//! 4. Nothing a region holds that its entries do not is let go before
//!    the flush. A device's memory (a BAR of a device handed to a
//!    process, a GPU blob's place in the host-visible region) is mapped
//!    by entries that own nothing; only the region's hold keeps it the
//!    process's, and once that goes the memory may be another program's
//!    (the next claim of the device, the next blob given that place). So
//!    the holds of device regions are kept (`vm_regions.Kept`) and given
//!    up after the flush; an unmap of more of them than are kept, like
//!    every other unmap under the lock (`unmapLocked`), flushes before
//!    the regions go. Linux orders it so too: `vm_ops->close` and the
//!    object's put come after `tlb_finish_mmu`.
//!
//! A fault in the range meanwhile finds no region and is a fault of the
//! program, as it would be a moment later. `fork` copies the regions and
//! the page tables, which no longer have the range; `execve` and the end
//! of a process come after the other threads are gone, so no slot is
//! busy then, and they let go of the old regions (and what those hold)
//! only after the address space is loaded on no CPU (`vmm.unloadRoot`;
//! loading other page tables drops its translations). With every slot
//! busy, an `munmap` flushes under the lock, as before.

const std = @import("std");

const abi = @import("abi");
const vmm = @import("../arch/x86_64/vmm.zig");
const heap = @import("heap.zig");
const pmm = @import("pmm.zig");
const proc = @import("process.zig");
const Process = proc.Process;
const SpinLock = @import("sync/spinlock.zig").SpinLock;
const vm_regions = @import("vm_regions.zig");
const vfs = @import("vfs.zig");
const vdso = @import("vdso.zig");
const memfd = @import("memfd.zig");
const shm = @import("shm.zig");
const filemap = @import("filemap.zig");
const cpu = @import("../arch/x86_64/cpu.zig");
const ipi = @import("../arch/x86_64/ipi.zig");
const assert = @import("debug/assert.zig");
const kcred = @import("cred.zig");
const thread = @import("thread.zig");
const Prot = vm_regions.Prot;

const PAGE = pmm.PAGE_SIZE;

/// The memory state of one process, part of `Process`.
pub const UserMemory = struct {
    lock: SpinLock = .{ .rank = .address_space },
    regions: vm_regions.Regions = .{},
    /// Where the `brk` heap starts (the page after the program) and its
    /// current end, which need not be page aligned.
    brk_start: u64 = 0,
    brk_end: u64 = 0,
    /// Mappings without a fixed address go below this: the bottom of the
    /// stack's reservation, less a gap.
    mmap_top: u64 = 0,
    /// The ranges an `munmap` has taken out of the regions and the page
    /// tables but not yet flushed from every CPU ("Unmapping after the
    /// lock" above). A slot is taken under the lock and let go without
    /// it, once the flush is done; nothing is mapped where one is busy.
    retiring: [RETIRING_SLOTS]Retiring = @splat(.{}),
    /// The files' objects this process has mapped shared, and is a mapper
    /// of (`filemap.zig`: its lock, not this one's).
    file_maps: std.ArrayListUnmanaged(*filemap.FileObject) = .empty,
};

/// Unmaps whose flush may wait until the lock is let go, at once; one
/// more waits under it, as before. More than the CPUs that can be in one
/// at a time, with interrupts off from the unmap to the end of the flush,
/// need not be.
pub const RETIRING_SLOTS = 8;

/// A range being unmapped after the lock (`UserMemory.retiring`).
pub const Retiring = struct {
    start: u64 = 0,
    end: u64 = 0,
    /// Set under the lock with the range; cleared after the flush, without
    /// the lock (release order: whoever sees it clear sees the flush done).
    busy: bool = false,
};

/// The busy slot whose range overlaps `[start, end)`, or null. Under the
/// lock: a slot found busy may be let go a moment later (which only makes
/// the caller careful for nothing), but none becomes busy meanwhile.
fn retiringIn(m: *UserMemory, start: u64, end: u64) ?*Retiring {
    for (&m.retiring) |*s| {
        if (@atomicLoad(bool, &s.busy, .acquire) and s.start < end and start < s.end) return s;
    }
    return null;
}

/// The ranges of the busy slots, for placing a mapping around them. Under
/// the lock.
fn retiringSpans(m: *UserMemory, out: *[RETIRING_SLOTS]vm_regions.Span) []const vm_regions.Span {
    var n: usize = 0;
    for (&m.retiring) |*s| {
        if (!@atomicLoad(bool, &s.busy, .acquire)) continue;
        out[n] = .{ .start = s.start, .end = s.end };
        n += 1;
    }
    return out[0..n];
}

/// Whether `[start, start + len)` is in no region and no busy slot: free
/// to be mapped now (rule 2 of "Unmapping after the lock"). Under the lock.
fn isFreeNow(p: *Process, start: u64, len: u64) bool {
    return p.mem.regions.isFree(start, len) and retiringIn(&p.mem, start, start + len) == null;
}

/// Wait, with the lock held on entry and on return, until no busy slot
/// overlaps `[start, end)`: for a mapping at an address asked for, and
/// an unmap (rules 2 and 3). The lock is let go while waiting, so what
/// the caller looked at before must be looked at again; a slot is let go
/// without it, by a CPU that has interrupts off until then, so the wait
/// is a flush long.
fn waitRetired(p: *Process, start: u64, end: u64, held: *SpinLock.Held) void {
    while (retiringIn(&p.mem, start, end)) |s| {
        p.mem.lock.release(held.*);
        while (@atomicLoad(bool, &s.busy, .acquire)) {
            // The CPU flushing may be asking this one to flush too: a
            // caller with interrupts off would not take the request.
            const flags = cpu.saveAndDisableInterrupts();
            ipi.poll();
            cpu.restoreInterrupts(flags);
            std.atomic.spinLoopHint();
        }
        held.* = p.mem.lock.acquire();
    }
}

/// For `execve`, as it replaces the regions: the other threads are gone,
/// so no unmap of theirs is still flushing in the old address space.
pub fn assertNoneRetiring(p: *Process) void {
    for (&p.mem.retiring) |*s| assert.check(.vm, !@atomicLoad(bool, &s.busy, .acquire), "an unmap of 0x{x}-0x{x} still flushing as the program is replaced", .{ s.start, s.end });
}

/// Whether every slot is busy. Under the lock: none becomes busy
/// meanwhile.
fn retiringFull(m: *UserMemory) bool {
    for (&m.retiring) |*s| {
        if (!@atomicLoad(bool, &s.busy, .acquire)) return false;
    }
    return true;
}

/// Take a free slot for `[start, end)`, or null if every one is busy.
/// Under the lock.
fn claimRetiring(m: *UserMemory, start: u64, end: u64) ?*Retiring {
    for (&m.retiring) |*s| {
        if (@atomicLoad(bool, &s.busy, .acquire)) continue;
        s.start = start;
        s.end = end;
        @atomicStore(bool, &s.busy, true, .release);
        return s;
    }
    return null;
}

/// Lowest and highest address a mapping may have.
const MAP_MIN = proc.IMAGE_MIN;
const MAP_MAX = vmm.USER_MAP_END;

/// The page-table bits for a page of a region with permissions `prot`.
fn pteFlags(prot: Prot) u64 {
    if (!prot.any()) return vmm.NX; // present for the kernel's bookkeeping, not for the program
    var flags: u64 = vmm.USER;
    if (prot.write) flags |= vmm.WRITABLE;
    if (!prot.exec) flags |= vmm.NX;
    return flags;
}

fn protFromAbi(prot: u64) ?Prot {
    if (prot & ~@as(u64, abi.PROT.READ | abi.PROT.WRITE | abi.PROT.EXEC) != 0) return null;
    return .{
        .read = prot & abi.PROT.READ != 0,
        .write = prot & abi.PROT.WRITE != 0,
        .exec = prot & abi.PROT.EXEC != 0,
    };
}

/// Free what `p.mem` holds besides the address space itself. Called when
/// the process exits.
pub fn deinit(p: *Process) void {
    // A mapper still listed would be visited after it is freed.
    assert.check(.vm, p.mem.file_maps.items.len == 0, "process '{s}' freed while a mapper of {d} files' objects", .{ p.name, p.mem.file_maps.items.len });
    p.mem.regions.deinit(heap.allocator);
}

/// Copy the memory of `p` at `addr` into `buf`, as far as its pages are
/// there (in its page tables, for its program to use): the bytes copied.
/// For the kernel reading another process's memory (`/proc/<pid>/cmdline`,
/// as Linux's `access_remote_vm`); nothing is faulted in. A page at a time
/// under the address-space lock, so that none goes meanwhile: `munmap`
/// and `execve` change them under it, and the end of the process takes
/// the address space away under it (`process.freeAddressSpace`).
pub fn readOther(p: *Process, addr: u64, buf: []u8) usize {
    var done: usize = 0;
    while (done < buf.len) {
        const at = addr +% done;
        if (at < addr or at >= vmm.USER_END) break;
        const n = @min(buf.len - done, PAGE - at % PAGE);
        const held = p.mem.lock.acquire();
        defer p.mem.lock.release(held);
        if (p.root == 0) break;
        const e = vmm.leafEntry(p.root, at) orelse break;
        if (e & vmm.USER == 0) break;
        const phys = vmm.translate(p.root, at) orelse break;
        @memcpy(buf[done..][0..n], pmm.physToVirt(phys)[0..n]);
        done += n;
    }
    return done;
}

/// Why a page fault could not be resolved.
pub const FaultError = error{
    /// The address is in no region, or the region does not allow the access.
    BadAccess,
    /// It is a valid access to a page the process cannot be given.
    OutOfMemory,
    /// A page of a file's mapping past the file's end, or one its file
    /// could not be read for (Linux: `SIGBUS`).
    PastEnd,
};

/// What the program was doing when it faulted.
pub const Access = struct {
    write: bool,
    exec: bool,
    /// The page was mapped: the access broke its permissions.
    present: bool,
    /// The code that faulted had interrupts on, so holds no spinlock: the
    /// fault may sleep (a page of a file on a disk read meanwhile). Always
    /// so from ring 3; inside a user copy, so where the copy is made
    /// without a spinlock held.
    may_sleep: bool = false,
};

/// Resolve a page fault at `addr` in the address space of `p`: if the
/// address is in a region that allows the access and has no page there
/// yet, give it a zeroed one, or the file's page for a mapping of a file.
/// Returns normally if the faulting instruction can be run again.
/// Interrupts are off. Called for faults from ring 3 and for faults on
/// user addresses inside a user copy.
///
/// ## A page of a file on a disk
///
/// A private mapping of a file on a disk (`vfs.Ops.on_disk`: myfs, FAT32,
/// EROFS) is filled page by page as it is touched, as Linux fills it:
/// mapping a large file costs nothing, and only the pages touched take
/// memory. Reading the page waits for the disk, and the address-space lock
/// is a spinlock, so the read is made without it (`fillFromDisk`):
///
/// 1. Under the lock the region is found and checked as for any page; the
///    file is held once more (`vfs.retain`: the region's own hold may go
///    with an `munmap` meanwhile) and the lock is let go.
/// 2. With interrupts on and no lock held, a zeroed page is filled from
///    the file (its reads may sleep, and a block not cached is read by
///    the page cache's I/O threads); past the file's end, or if the file
///    cannot be read, the fault is `PastEnd` (`SIGBUS`).
/// 3. Under the lock again everything is looked at anew: if the address
///    is no longer in a region of that file at that offset, or allows
///    the access no more, or has a page now (another thread's fault), the
///    page read is given back and the instruction runs again, to fault as
///    the address space now says. So the three rules of "Unmapping after
///    the lock" hold as for any fault: a page is mapped only in a region,
///    found under the lock it is mapped under.
///
/// A fault that may not sleep (a user copy made with a spinlock held) and
/// would have to read is a bad access: the copy fails with `EFAULT`.
pub fn handleFault(p: *Process, addr: u64, access: Access) FaultError!void {
    if (addr >= vmm.USER_END) return error.BadAccess;
    // A page that is not there yet is most likely wanted, zeroed: get it
    // before taking the lock, so that zeroing 4 KiB is not done while the
    // process's other threads wait for the lock (their faults, `mmap`).
    // Given back if it is not used (and when a 2 MiB page is given
    // instead, one fault in 512 there).
    var fresh: ?u64 = if (access.present) null else pmm.allocZeroed();
    defer if (fresh) |f| pmm.free(f);
    // (Results through pointers here and below: in a Debug build every
    // place a function returns a struct makes a copy of its own in the
    // frame, and these frames are on top of every copy to or from user
    // memory that faults, where the kernel's stack is deepest.)
    var read: DiskRead = undefined;
    if (!try faultLocked(p, addr, access, &fresh, &read)) return;
    if (read.object != null) return fillObject(&read);
    return fillFromDisk(p, addr, access, &read, &fresh);
}

/// Step 2 of "A page of a file on a disk" for a file's object
/// (`filemap.zig`): its page read into the cache, the object's hold for
/// the read given up; the instruction then runs again and finds it there.
/// (A function of its own, with nothing in its frame: the read under it
/// goes through the page cache to the filesystem, and through the
/// filesystem's tree to the device's pages in the cache again, on top of
/// a copy to or from user memory deep in a system call. `fillFromDisk`'s
/// frame, 752 bytes in a Debug build, was under it.)
noinline fn fillObject(want: *const DiskRead) FaultError!void {
    const fo = want.object.?;
    cpu.restoreInterrupts(1 << 9);
    defer _ = cpu.saveAndDisableInterrupts();
    defer filemap.put(fo);
    return filemap.fill(fo, want.offset);
}

/// A page of a file on a disk that a fault has to read (step 1 of "A page
/// of a file on a disk"): the file, held once for the read, and where.
const DiskRead = struct {
    node: vfs.Node,
    offset: u64,
    /// The region's file, to know it again under the lock.
    file: [3]u64,
    /// A shared mapping's: the file's object, whose page is read into the
    /// cache (held once for it, `filemap.get`); the instruction then runs
    /// again and finds it there.
    object: ?*filemap.FileObject = null,
};

/// Steps 2 and 3 of "A page of a file on a disk" (`handleFault`), for a
/// file without an object (that is `fillObject`).
noinline fn fillFromDisk(p: *Process, addr: u64, access: Access, want: *const DiskRead, fresh: *?u64) FaultError!void {
    const page = addr & ~@as(u64, PAGE - 1);
    var node = want.node;
    // The program's thread waits for the disk here as it would in a read:
    // interrupts on, no lock held (the fault came with interrupts on).
    cpu.restoreInterrupts(1 << 9);
    const got: FaultError!u64 = blk: {
        const phys = fresh.* orelse pmm.allocZeroed() orelse break :blk error.OutOfMemory;
        fresh.* = null;
        readFilePage(&node, want.offset, phys) catch |e| {
            pmm.free(phys);
            break :blk e;
        };
        break :blk phys;
    };
    vfs.release(&node);
    _ = cpu.saveAndDisableInterrupts();
    const phys = try got;
    var mapped = false;
    defer if (!mapped) pmm.free(phys);

    const held = p.mem.lock.acquire();
    defer p.mem.lock.release(held);
    // Looked at anew: anything may have changed while the lock was let go.
    const region = p.mem.regions.find(addr) orelse return; // gone: runs again, and faults as it should
    assert.check(.vm, retiringIn(&p.mem, addr, addr + 1) == null, "a fault at 0x{x} in a region over a range being unmapped", .{addr});
    if (region.kind != .file or !std.mem.eql(u64, &region.backing.file, &want.file) or region.fileOffset(page) != want.offset) return;
    const allowed = if (access.exec) region.prot.exec else if (access.write) region.prot.write else region.prot.read;
    if (!allowed) return;
    if (vmm.leafEntry(p.root, page) != null) return; // given meanwhile
    if (p.pages + 1 > p.limits.max_pages) return error.OutOfMemory;
    var tables: usize = 0;
    vmm.mapCounting(p.root, page, phys, pteFlags(region.prot), &tables) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.AlreadyMapped => {},
    };
    mapped = true;
    p.pages += 1 + tables;
}

/// Fill the zeroed page `phys` with the 4 KiB of the file from `offset`
/// (zeroes past its end). `PastEnd` if the page is wholly past the end or
/// the file cannot be read. Sleeps: interrupts on, no lock held.
fn readFilePage(node: *const vfs.Node, offset: u64, phys: u64) FaultError!void {
    if (offset >= vfs.sizeOf(node)) return error.PastEnd;
    _ = vfs.readChecked(node, offset, pmm.physToVirt(phys)[0..PAGE]) catch return error.PastEnd;
}

/// Everything a fault does under the address-space lock. Null when the
/// fault is resolved (or the instruction is simply to run again); a
/// `DiskRead` when a page of a file on a disk has to be read first, the
/// file held once more for it (`handleFault`).
/// `faultLocked` for a page that is there. (Each kind of fault in a
/// function of its own, not inlined: one frame held them all, 2016 bytes
/// in a Debug build, under every copy to or from user memory that
/// faults, which is where the kernel's stack is deepest.)
noinline fn presentFault(p: *Process, region: *const vm_regions.Region, page: u64, access: Access) FaultError!void {
    // Permissions are right and the page is there: another CPU gave
    // it between the fault and now, or this CPU's TLB still had the
    // entry from before the permissions were widened. Run it again.
    // No longer there: another thread gave it back (`MADV_DONTNEED`)
    // between the fault and now. The region allows the access, so
    // the instruction runs again and faults for a page that is not
    // there, which it is then given. (Taken for a bad access, this
    // killed a program whose thread wrote to a page copied on write
    // while another gave the memory back.)
    const entry = vmm.leafEntry(p.root, page) orelse return;
    // A write to a page shared copy-on-write since a `fork`: a page of
    // its own now (or the same one, if the others let go of it).
    if (access.write and entry & vmm.COW != 0) {
        _ = vmm.breakCow(p.root, page) catch return error.OutOfMemory;
        return;
    }
    // A write to a file's page mapped read-only (`vmm.FILE_MAP`): the
    // cache's page is dirty from now on, then the entry writable (the
    // rule of `filemap.zig`).
    if (access.write and entry & vmm.FILE_MAP != 0 and entry & vmm.WRITABLE == 0) {
        // A private mapping's: a copy of its own now, the cache's page
        // left as it is (`privateFileFault`). Counted as the page it
        // replaces was.
        if (region.kind == .file) {
            _ = vmm.copyFilePage(p.root, page) catch return error.OutOfMemory;
            return;
        }
        const fo = filemap.of(&nodeOf(region.backing)) orelse return error.BadAccess;
        filemap.markWrite(fo, region.fileOffset(page), vmm.entryAddress(entry)) catch return error.PastEnd;
        _ = vmm.allowFileWrite(p.root, page);
        return;
    }
    const want = pteFlags(region.prot);
    // (A file's page is writable only once written: for a read, the
    // rest of the bits.)
    const bits = if (entry & vmm.FILE_MAP != 0 and !access.write) vmm.USER else vmm.USER | vmm.WRITABLE;
    if (entry & bits == want & bits) {
        vmm.flushLocal(page, 1);
        return;
    }
    return error.BadAccess;
}

/// `faultLocked` for a page of a shared mapping that is not there yet.
noinline fn sharedFault(p: *Process, region: *const vm_regions.Region, page: u64, access: Access, read: *DiskRead) FaultError!bool {
    if (p.pages + 1 > p.limits.max_pages) return error.OutOfMemory;
    const node = nodeOf(region.backing);
    if (filemap.of(&node)) |fo| return fileSharedLocked(p, region, page, access, &node, fo, read);
    const map_page = node.ops.map_page.?; // only such files are mapped shared
    const phys = map_page(&node, region.fileOffset(page)) catch |e| return switch (e) {
        error.PastEnd => error.PastEnd,
        error.OutOfMemory => error.OutOfMemory,
    };
    var tables: usize = 0;
    vmm.mapCounting(p.root, page, phys, pteFlags(region.prot) | vmm.SHARED_MAP, &tables) catch |e| {
        pmm.release(phys);
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.AlreadyMapped => false,
        };
    };
    p.pages += 1 + tables;
    return false;
}

/// `faultLocked` for a page of a device's memory (a device's registers,
/// `pcidev.zig`, uncached; a GPU's memory the host shows, `drm.zig`; a
/// buffer in a GPU's BAR, `drm/bar_mem.zig`): of the memory type its
/// node says (`vfs.Ops.device_page`), and marked as no page of the
/// process's own, so that unmapping it frees nothing.
/// Past its end: `PastEnd`.
noinline fn deviceFault(p: *Process, region: *const vm_regions.Region, page: u64) FaultError!void {
    const node = nodeOf(region.backing);
    const at = node.ops.device_page.?(region.backing.file[1], region.fileOffset(page)) orelse return error.PastEnd;
    var tables: usize = 0;
    vmm.mapCounting(p.root, page, at.phys, pteFlags(region.prot) | vmm.SHARED | at.cache, &tables) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.AlreadyMapped => {},
    };
    p.pages += tables;
}

/// `faultLocked` for a page of the vDSO.
noinline fn vdsoFault(p: *Process, region: *const vm_regions.Region, page: u64) FaultError!void {
    const index = (page - region.start) / PAGE + @as(u64, if (region.kind == .vdso) 1 else 0);
    var tables: usize = 0;
    vmm.mapCounting(p.root, page, vdso.page(@intCast(index)), pteFlags(region.prot) | vmm.SHARED, &tables) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.AlreadyMapped => {},
    };
    p.pages += tables;
    return;
}

/// True when a page of a file on a disk has to be read first (`read`,
/// the file held once more for it).
fn faultLocked(p: *Process, addr: u64, access: Access, fresh: *?u64, read: *DiskRead) FaultError!bool {
    var held = p.mem.lock.acquire();
    // Whether this is a fault for a 2 MiB page is looked at under the same
    // hold as the rest: one taking of the lock per small fault, not two
    // (measured 2026-11-30: a quarter of the waits for it at 8 CPUs).
    if (!access.present and huge_pages and hugeFits(p, addr, access) != null) {
        p.mem.lock.release(held);
        if (tryHugePage(p, addr, access)) return false;
        held = p.mem.lock.acquire(); // changed meanwhile, or no 2 MiB to be had
    }
    defer p.mem.lock.release(held);
    // (In a function of its own: a `defer` is made again at every return,
    // each copy with its temporaries in the frame.)
    return faultUnderLock(p, addr, access, fresh, read);
}

/// `faultLocked` with the lock held.
fn faultUnderLock(p: *Process, addr: u64, access: Access, fresh: *?u64, read: *DiskRead) FaultError!bool {
    // (The region where it is in the list: nothing changes the list while
    // the lock is held.)
    const region = p.mem.regions.findPtr(addr) orelse return error.BadAccess;
    // Rule 2 of "Unmapping after the lock": no region over a range whose
    // old translations may still be in a TLB, so no page is mapped there.
    assert.check(.vm, retiringIn(&p.mem, addr, addr + 1) == null, "a fault at 0x{x} in a region over a range being unmapped", .{addr});
    const allowed = if (access.exec) region.prot.exec else if (access.write) region.prot.write else region.prot.read;
    if (!allowed) return error.BadAccess;
    const page = addr & ~@as(u64, PAGE - 1);
    if (access.present) {
        try presentFault(p, region, page, access);
        return false;
    }
    if (vmm.leafEntry(p.root, page) != null) return false; // given meanwhile

    // A shared mapping of a memory object: the object's own page, one
    // more owner of it; counted against the process like any it maps.
    if (region.kind == .shared) return sharedFault(p, region, page, access, read);

    // A device's registers: its own addresses, not memory.
    if (region.kind == .device) {
        try deviceFault(p, region, page);
        return false;
    }

    // The vDSO's pages: the ones every process shares, not a page of its
    // own; not counted against its limit.
    if (region.kind == .vvar or region.kind == .vdso) {
        try vdsoFault(p, region, page);
        return false;
    }

    if (p.pages + 1 > p.limits.max_pages) return error.OutOfMemory;
    return newPageFault(p, region, page, access, fresh, read);
}

/// `faultLocked` for a page of anonymous memory, the stack, the heap or a
/// file, not there yet: a page of its own.
fn newPageFault(p: *Process, region: *const vm_regions.Region, page: u64, access: Access, fresh: *?u64, read: *DiskRead) FaultError!bool {
    // A page of a file is filled from it, and what is past the file's end
    // within its last page is zero. A page wholly past the end is not
    // there (Linux: SIGBUS).
    var node: vfs.Node = undefined;
    var file_offset: u64 = 0;
    if (region.kind == .file) {
        node = nodeOf(region.backing);
        file_offset = region.fileOffset(page);
        if (filemap.of(&node)) |fo| return privateFileFault(p, region, page, access, fresh, read, &node, fo);
        if (node.ops.on_disk) {
            // Read without the lock (`handleFault`), the file held for it.
            if (!access.may_sleep) return error.BadAccess;
            vfs.retain(&node);
            read.node = node;
            read.offset = file_offset;
            read.file = region.backing.file;
            read.object = null;
            return true;
        }
        if (file_offset >= vfs.sizeOf(&node)) return error.PastEnd;
    }
    const phys = blk: {
        if (fresh.*) |f| {
            fresh.* = null; // used: not freed on the way out
            break :blk f;
        }
        break :blk pmm.allocZeroed() orelse return error.OutOfMemory;
    };
    if (region.kind == .file) {
        // (A file in memory: reading it cannot wait.)
        _ = node.ops.read(&node, file_offset, pmm.physToVirt(phys)[0..PAGE]);
    }
    var tables: usize = 0;
    vmm.mapCounting(p.root, page, phys, pteFlags(region.prot), &tables) catch |e| {
        pmm.free(phys);
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.AlreadyMapped => false,
        };
    };
    p.pages += 1 + tables;
    return false;
}

/// A fault in a private mapping of a file's object (`filemap.zig`), under
/// the lock, for a page not there yet: the cache's page, mapped read-only
/// (`vmm.FILE_MAP` without `SHARED_MAP`), so that every process mapping
/// the file has the one copy until it writes; for a write, a copy of it
/// of the process's own at once. If the cache does not have it, a
/// `DiskRead` to have it read without the lock, after which the
/// instruction runs again. A write later to a page mapped so copies it
/// (`presentFault`). What `read` and `write` do to the file is seen
/// through the page until it is copied, and a page past a cut is taken
/// out (`filemap.shrink`), as on Linux.
noinline fn privateFileFault(p: *Process, region: *const vm_regions.Region, page: u64, access: Access, fresh: *?u64, read: *DiskRead, node: *const vfs.Node, fo: *filemap.FileObject) FaultError!bool {
    const offset = region.fileOffset(page);
    const cached = (filemap.mapPage(fo, offset, false) catch |e| return switch (e) {
        error.PastEnd => error.PastEnd,
        error.OutOfMemory => error.OutOfMemory, // as many owners as can be counted
    }) orelse {
        if (!access.may_sleep) return error.BadAccess;
        filemap.get(fo); // given up by `fillFromDisk`
        read.* = .{ .node = node.*, .offset = offset, .file = region.backing.file, .object = fo };
        return true;
    };
    var phys = cached;
    var flags = pteFlags(region.prot);
    if (access.write) {
        // Written at once: a copy of the process's own.
        phys = fresh.* orelse pmm.alloc() orelse {
            pmm.release(cached);
            return error.OutOfMemory;
        };
        fresh.* = null;
        @memcpy(pmm.physToVirt(phys)[0..PAGE], pmm.physToVirt(cached)[0..PAGE]);
        pmm.release(cached);
    } else {
        flags = (flags & ~vmm.WRITABLE) | vmm.FILE_MAP;
    }
    var tables: usize = 0;
    vmm.mapCounting(p.root, page, phys, flags, &tables) catch |e| {
        pmm.release(phys);
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.AlreadyMapped => false,
        };
    };
    p.pages += 1 + tables;
    return false;
}

/// A fault in a shared mapping of a file's object (`filemap.zig`), under
/// the lock: the cache's page, mapped read-only unless the program writes
/// (then dirty first); or, if the cache does not have it, a `DiskRead` to
/// have it read without the lock, after which the instruction runs again.
fn fileSharedLocked(p: *Process, region: *const vm_regions.Region, page: u64, access: Access, node: *const vfs.Node, fo: *filemap.FileObject, read: *DiskRead) FaultError!bool {
    const offset = region.fileOffset(page);
    const phys = (filemap.mapPage(fo, offset, access.write) catch |e| return switch (e) {
        error.PastEnd => error.PastEnd,
        error.OutOfMemory => error.OutOfMemory,
    }) orelse {
        if (!access.may_sleep) return error.BadAccess;
        filemap.get(fo); // given up by `fillFromDisk`
        read.* = .{ .node = node.*, .offset = offset, .file = region.backing.file, .object = fo };
        return true;
    };
    var flags = pteFlags(region.prot) | vmm.SHARED_MAP | vmm.FILE_MAP;
    if (!access.write) flags &= ~vmm.WRITABLE;
    var tables: usize = 0;
    vmm.mapCounting(p.root, page, phys, flags, &tables) catch |e| {
        pmm.release(phys);
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.AlreadyMapped => false,
        };
    };
    p.pages += 1 + tables;
    return false;
}

/// For `filemap.zig`: no entry of `p` may write the page at `offset` of the
/// object `ctx` once this returns. Unmaps of `p` still flushing are waited
/// for first: one may have taken a writable entry of the page out and not
/// yet flushed it everywhere ("Unmapping after the lock"). Then every
/// entry of a region of the object that maps the page loses its write
/// permission, flushed from every CPU. Without a lock held but `filemap`'s
/// mutex.
pub fn denyFileWrites(p: *Process, ctx: u64, offset: u64) void {
    var held = p.mem.lock.acquire();
    defer p.mem.lock.release(held);
    waitRetired(p, 0, std.math.maxInt(u64), &held);
    for (p.mem.regions.items()) |r| {
        if (r.kind != .shared or r.backing.file[1] != ctx) continue;
        if (offset < r.backing.offset or offset - r.backing.offset >= r.end - r.start) continue;
        const va = r.start + (offset - r.backing.offset);
        if (vmm.denyFileWrite(p.root, va) != null) vmm.flushUserRange(p.root, va, 1);
    }
}

/// Whether `r` is a region of a mapping of the file's object `ctx`
/// (`filemap.zig`): a shared one, or a private one, whose pages not
/// written are the cache's (`privateFileFault`).
fn ofObject(r: *const vm_regions.Region, ctx: u64) bool {
    return r.hasOffset() and r.backing.file[1] == ctx and filemap.isObjectNode(r.backing.file[2]);
}

/// For `filemap.zig`: the entries of `p` that map pages of the object
/// `ctx` at `from` (a page's start) and after it taken out, flushed and
/// let go of (the file was cut short). The regions stay: a touch there
/// now faults, past the file's end.
pub fn zapFilePages(p: *Process, ctx: u64, from: u64) void {
    const held = p.mem.lock.acquire();
    defer p.mem.lock.release(held);
    for (p.mem.regions.items()) |r| {
        if (!ofObject(&r, ctx)) continue;
        const len = r.end - r.start;
        if (r.backing.offset + len <= from) continue;
        const skip = if (from > r.backing.offset) from - r.backing.offset else 0;
        releasePages(p, r.start + skip, r.end);
    }
}

/// For `filemap.zig`: whether `p` used the page at `offset` of the object
/// `ctx` through an entry of its own since this was last asked (the marks
/// are taken off: `vmm.fileUsed`).
pub fn fileUsed(p: *Process, ctx: u64, offset: u64) bool {
    const held = p.mem.lock.acquire();
    defer p.mem.lock.release(held);
    var used = false;
    for (p.mem.regions.items()) |r| {
        if (!ofObject(&r, ctx)) continue;
        if (offset < r.backing.offset or offset - r.backing.offset >= r.end - r.start) continue;
        if (vmm.fileUsed(p.root, r.start + (offset - r.backing.offset))) used = true;
    }
    return used;
}

/// For `filemap.zig`: the entries of `p` that map the page at `offset` of
/// the object `ctx` taken out, flushed and let go of (the cache wants the
/// page back). The regions stay: a touch there faults, and maps the page
/// again from the cache or from the file. A private mapping's copy of the
/// page (written to) is the process's own, and stays.
pub fn zapFilePage(p: *Process, ctx: u64, offset: u64) void {
    const held = p.mem.lock.acquire();
    defer p.mem.lock.release(held);
    for (p.mem.regions.items()) |r| {
        if (!ofObject(&r, ctx)) continue;
        if (offset < r.backing.offset or offset - r.backing.offset >= r.end - r.start) continue;
        const va = r.start + (offset - r.backing.offset);
        const entry = vmm.leafEntry(p.root, va) orelse continue;
        if (entry & vmm.FILE_MAP == 0) continue;
        releasePages(p, va, va + PAGE);
    }
}

/// The entries of `p` that map the device memory `ctx` (the regions of
/// a device whose node has `ctx` and `ops`) taken out and flushed from
/// every CPU: the regions stay, and a touch there faults again, which the
/// memory may then refuse (Linux's `unmap_mapping_range` of a GPU's
/// buffer). Unmaps of `p` still flushing are waited for first, so that
/// once this returns no CPU reaches the memory through `p`. Nothing once
/// `p`'s address space is gone. Without a lock held.
pub fn zapDevice(p: *Process, ctx: u64, ops: *const vfs.Ops) void {
    var held = p.mem.lock.acquire();
    defer p.mem.lock.release(held);
    waitRetired(p, 0, std.math.maxInt(u64), &held);
    if (p.root == 0) return;
    for (p.mem.regions.items()) |r| {
        if (r.kind != .device or r.backing.file[1] != ctx or r.backing.file[2] != @intFromPtr(ops)) continue;
        releasePages(p, r.start, r.end);
    }
}

/// `msync` with `MS_SYNC`: the shared mappings of files' objects in
/// `[addr, addr + len)` written back to their files and put on the medium
/// (`filemap.zig`). `EIO` if any could not be.
pub fn syncFileMappings(p: *Process, addr: u64, len: u64) u64 {
    const end = addr +| len;
    var at = addr;
    var failed = false;
    while (at < end) {
        // A few objects at a time, held, found under the lock; synced
        // without it.
        var found: [8]*filemap.FileObject = undefined;
        var n: usize = 0;
        {
            const held = p.mem.lock.acquire();
            defer p.mem.lock.release(held);
            var next = end;
            for (p.mem.regions.items()) |r| {
                if (r.end <= at or r.start >= end) continue;
                if (r.kind != .shared) continue;
                const fo = filemap.of(&nodeOf(r.backing)) orelse continue;
                if (n == found.len) {
                    next = @max(at, r.start);
                    break;
                }
                filemap.get(fo);
                found[n] = fo;
                n += 1;
            }
            at = next;
        }
        for (found[0..n]) |fo| {
            filemap.syncObject(fo, false) catch {
                failed = true;
            };
            filemap.put(fo);
        }
    }
    return if (failed) abi.err(.IO) else 0;
}

/// Where a mapping of `len` bytes with no address asked for goes: the
/// highest free place below `mmap_top`; for anonymous memory of 2 MiB or
/// more, one that starts on a 2 MiB boundary, so that its 2 MiB blocks can
/// be 2 MiB pages (as Linux does since 6.7), unless there is no such place.
/// Not over a range being unmapped (rule 2 of "Unmapping after the lock"):
/// an `munmap` by another thread a moment ago leaves its addresses out
/// until its flush is done, and the next highest place is taken instead.
fn placeFree(p: *Process, len: u64, anonymous: bool) ?u64 {
    var buf: [RETIRING_SLOTS]vm_regions.Span = undefined;
    const busy = retiringSpans(&p.mem, &buf);
    if (anonymous and huge_pages and len >= HUGE) {
        if (p.mem.regions.findFreeAvoiding(len + HUGE - PAGE, MAP_MIN, p.mem.mmap_top, busy)) |at| {
            // The aligned start within it, as high as the room allows.
            const top = at + len + HUGE - PAGE;
            return std.mem.alignBackward(u64, top - len, HUGE);
        }
    }
    return p.mem.regions.findFreeAvoiding(len, MAP_MIN, p.mem.mmap_top, busy);
}

/// Whether to give 2 MiB pages to anonymous memory at all.
pub var huge_pages = true;
const HUGE = 2 * 1024 * 1024;

/// Whether a fault at `addr` can be given a 2 MiB page: in anonymous
/// memory whose region holds the whole 2 MiB around it, which allows the
/// access, with nothing mapped there yet, within the memory limit. The
/// lock must be held.
fn hugeFits(p: *Process, addr: u64, access: Access) ?*const vm_regions.Region {
    const region = p.mem.regions.findPtr(addr) orelse return null;
    if (region.kind != .anon) return null;
    const block = addr & ~@as(u64, HUGE - 1);
    if (block < region.start or block + HUGE > region.end) return null;
    const allowed = if (access.exec) region.prot.exec else if (access.write) region.prot.write else region.prot.read;
    if (!allowed) return null;
    if (p.pages + 512 + 2 > p.limits.max_pages) return null; // and the tables it may take
    if (!vmm.blockEmpty(p.root, block)) return null;
    return region;
}

/// A fault in anonymous memory that can have a 2 MiB page gets one, as
/// Linux's transparent large pages do: one fault where there would be
/// 512, and one TLB entry where there would be 512. The page is found and
/// zeroed (2 MiB, which takes a while) without the lock, then mapped under
/// it if nothing changed meanwhile. The caller has seen, under the lock,
/// that it fits (`hugeFits`) and has let the lock go. False if it no
/// longer fits (or 2 MiB were not to be had in one piece): the small path
/// decides.
fn tryHugePage(p: *Process, addr: u64, access: Access) bool {
    const big = pmm.allocHugeZeroed() orelse return false;
    const held = p.mem.lock.acquire();
    defer p.mem.lock.release(held);
    const region = hugeFits(p, addr, access) orelse {
        pmm.freeHuge(big);
        return false; // changed meanwhile: the small path decides
    };
    assert.check(.vm, retiringIn(&p.mem, addr & ~@as(u64, HUGE - 1), (addr & ~@as(u64, HUGE - 1)) + HUGE) == null, "a 2 MiB page at 0x{x} over a range being unmapped", .{addr});
    var tables: usize = 0;
    vmm.mapHugeCounting(p.root, addr & ~@as(u64, HUGE - 1), big, pteFlags(region.prot), &tables) catch {
        pmm.freeHuge(big);
        return false;
    };
    p.pages += 512 + tables;
    return true;
}

/// Remove `[start, start + len)` from the regions of `p` and free what was
/// mapped there. The lock must be held. The range is flushed from every
/// CPU before the regions go and give up what they hold: a device's
/// memory is held by its region alone, and may be another program's as
/// soon as the hold goes (`vm_regions.Kept`). The regions are cut first,
/// so that nothing fails once the pages are gone.
fn unmapLocked(p: *Process, start: u64, len: u64) vm_regions.Error!void {
    try splitFor(p, start, start + len, false);
    try p.mem.regions.isolate(heap.allocator, start, len);
    releasePages(p, start, start + len);
    p.mem.regions.remove(heap.allocator, start, len) catch unreachable; // cut already
}

/// Split the 2 MiB pages `[start, end)` covers only partly (all of them,
/// with `all`), before anything else changes: an operation on part of one
/// works on small pages. The page tables this takes count against the
/// process. The lock must be held.
fn splitFor(p: *Process, start: u64, end: u64, all: bool) error{OutOfMemory}!void {
    const added = try vmm.splitHugeIn(p.root, start, end, all);
    p.pages += added;
}

/// Free the pages mapped in `[start, end)` and give their count back. The
/// regions are left as they are. The lock must be held.
fn releasePages(p: *Process, start: u64, end: u64) void {
    const freed = vmm.unmapUserRange(p.root, start, end);
    p.pages -|= freed;
}

fn mapError(e: vm_regions.Error) u64 {
    return switch (e) {
        error.OutOfMemory, error.TooManyRegions, error.NotMapped => abi.err(.NOMEM),
        error.BadRange => abi.err(.INVAL),
        error.Overlap => abi.err(.EXIST),
    };
}

/// True if `[addr, addr + len)` is a page-aligned range a program may map.
fn mappable(addr: u64, len: u64) bool {
    if (addr % PAGE != 0 or addr < MAP_MIN or addr > MAP_MAX) return false;
    return len <= MAP_MAX - addr;
}

/// `mmap`: anonymous memory only. Returns the address, or an error value.
pub fn mmap(p: *Process, hint: u64, length: u64, prot_bits: u64, flags: u64, file: ?FileMap) u64 {
    const prot = protFromAbi(prot_bits) orelse return abi.err(.INVAL);
    if (length == 0) return abi.err(.INVAL);
    if (length > MAP_MAX) return abi.err(.NOMEM); // more than an address space holds
    const len = std.mem.alignForward(u64, length, PAGE);
    const sharing = flags & (abi.MAP.SHARED | abi.MAP.PRIVATE);
    if (sharing == 0 or sharing == (abi.MAP.SHARED | abi.MAP.PRIVATE)) return abi.err(.INVAL);
    // Locked from the start: as `mlock` (`EPERM` with a limit of 0; past
    // it, `EAGAIN` in `mmapPlace`).
    if (flags & abi.MAP.LOCKED != 0) kcred.mayLock(&thread.current().cred, lockLimit(p), 0, 0) catch return abi.err(.PERM);
    const anonymous = flags & abi.MAP.ANONYMOUS != 0;
    const shared = sharing == abi.MAP.SHARED;
    // The file a shared mapping maps the pages of (`vfs.Ops.map_page`: a
    // memory file, a file of `/tmp`), and whether it may write them.
    var share_node: ?vfs.Node = null;
    var may_write = false;
    // A file's object a shared mapping maps (`filemap.zig`), held while
    // the mapping is made (its region takes a hold of its own).
    var object: ?*filemap.FileObject = null;
    defer if (object) |fo| filemap.put(fo);
    // (The file's part and the placing are functions of their own: every
    // `return` here makes its own copy of the `defer`s, with their
    // temporaries, in this frame.)
    if (!anonymous) {
        if (mmapFile(p, file, len, prot, shared, &share_node, &may_write, &object)) |e| return e;
    }
    // Shared anonymous memory is a memory object of its own, which the
    // mapping (and its copies in children) hold.
    var anon_object: ?*memfd.Object = null;
    defer if (anon_object) |o| memfd.release(o); // the region took its own hold
    if (anonymous and shared) {
        anon_object = memfd.createAnonymous(len) catch return abi.err(.NOMEM);
        share_node = memfd.node(anon_object.?);
        may_write = true;
    }
    return mmapPlace(p, hint, len, prot, flags, &share_node, may_write, file, if (shared) null else object);
}

/// Where `mapShared` maps.
pub const Place = enum { anywhere, fixed, fixed_noreplace };

/// A shared mapping of the memory behind `node` from its start, `length`
/// bytes, made by the kernel for a program (`shmat`): at `addr`, if
/// `place` says so (replacing what is there, or only where nothing is),
/// else where there is room. `may_write`: it may be made writable. The
/// address, or an error value as `mmap`'s.
pub fn mapShared(p: *Process, addr: u64, length: u64, prot_bits: u64, place: Place, node: vfs.Node, may_write: bool) u64 {
    const prot = protFromAbi(prot_bits) orelse return abi.err(.INVAL);
    if (length == 0) return abi.err(.INVAL);
    if (length > MAP_MAX) return abi.err(.NOMEM);
    const flags: u64 = abi.MAP.SHARED | switch (place) {
        .anywhere => @as(u64, 0),
        .fixed => abi.MAP.FIXED,
        .fixed_noreplace => abi.MAP.FIXED_NOREPLACE,
    };
    const share_node: ?vfs.Node = node;
    return mmapPlace(p, addr, std.mem.alignForward(u64, length, PAGE), prot, flags, &share_node, may_write, null, null);
}

/// For `shmdt`: unmap the mapping of a memory object whose node has the
/// operations `ops` and which starts at `addr`: the first region at or
/// after `addr` of such an object whose offset in it is its distance
/// from `addr`, and then every region of the same object up to
/// `size_of(object)` bytes from `addr` that is where it would be in a
/// mapping of the whole from there (Linux's `shmdt`). False if there is
/// no such region.
pub fn unmapSharedAt(p: *Process, addr: u64, ops: *const vfs.Ops, size_of: *const fn (ctx: u64) u64) bool {
    var object: u64 = 0;
    var end: u64 = 0;
    var next_from = addr;
    while (true) {
        // The next region to go, found under the lock; unmapped after it.
        const range: ?[2]u64 = blk: {
            const held = p.mem.lock.acquire();
            defer p.mem.lock.release(held);
            for (p.mem.regions.items()) |r| {
                if (r.end <= next_from or r.kind != .shared or r.start < addr) continue;
                if (nodeOf(r.backing).ops != ops or r.backing.offset != r.start - addr) continue;
                if (object == 0) {
                    object = r.backing.file[1];
                    end = addr +| std.mem.alignForward(u64, size_of(object), PAGE);
                } else if (r.backing.file[1] != object) continue;
                if (r.end > end) break;
                break :blk .{ r.start, r.end };
            }
            break :blk null;
        };
        const r = range orelse return object != 0;
        _ = munmap(p, r[0], r[1] - r[0]);
        next_from = r[1];
    }
}

/// `mmap`'s checks of the file `file` (null: no descriptor) for a mapping
/// of `len` bytes; for a shared mapping, the node whose pages it maps
/// (`share_node`), whether it may write them; for either, the file's
/// object, if it has one, held (a private mapping maps the cache's pages
/// until it writes: `privateFileFault`). An error number, or null.
fn mmapFile(p: *Process, file: ?FileMap, len: u64, prot: Prot, shared: bool, share_node: *?vfs.Node, may_write: *bool, object: *?*filemap.FileObject) ?u64 {
    const f = file orelse return abi.err(.BADF);
    if (f.offset % PAGE != 0) return abi.err(.INVAL);
    if (f.offset > MAP_MAX or len > MAP_MAX - f.offset) return abi.err(.INVAL); // Linux: EOVERFLOW
    // A file on a disk: the cache's pages, through its object; this
    // process one of its mappers before any of them is mapped here. (A
    // file of an overlay whose layer has no objects says `Invalid`: its
    // pages are then mapped as any other file's.)
    const has_object = f.node.ops.map_object != null and !(shared and prot.write and !f.writable);
    if (has_object) {
        if (f.node.ops.map_object.?(&f.node)) |n| {
            object.* = filemap.of(&n).?;
            filemap.addMapper(object.*.?, p) catch return abi.err(.NOMEM);
            if (shared) {
                may_write.* = f.writable;
                share_node.* = n;
            }
            return null;
        } else |e| switch (e) {
            error.Invalid => {},
            error.Io => return abi.err(.IO),
            else => return abi.err(.NOMEM),
        }
    }
    if (shared and vfs.canMapShared(&f.node)) {
        // One that may write needs a descriptor open for writing, and (a
        // memory file) no seal against it.
        if (prot.write and !f.writable) return abi.err(.ACCES);
        may_write.* = f.writable;
        if (memfd.fromNode(&f.node)) |o| {
            if (f.writable and !memfd.mayMapWritable(o)) {
                if (prot.write) return abi.err(.PERM);
                may_write.* = false;
            }
        }
        share_node.* = f.node;
    } else if (shared and prot.write) {
        // Other files cannot be written: a shared mapping may only be
        // read, and is then the same as a private one.
        return abi.err(.ACCES);
    }
    return null;
}

/// `mmap` once what it maps is known: the mapping placed, under the lock.
fn mmapPlace(p: *Process, hint: u64, len: u64, prot: Prot, flags: u64, share_node: *const ?vfs.Node, may_write: bool, file: ?FileMap, private_object: ?*filemap.FileObject) u64 {
    const anonymous = flags & abi.MAP.ANONYMOUS != 0;
    const fixed = flags & (abi.MAP.FIXED | abi.MAP.FIXED_NOREPLACE) != 0;
    // Below `mmap_min_addr` (64 KiB, Linux's default) Linux maps only for
    // a thread with `CAP_SYS_RAWIO` (`cap_mmap_addr`); MyOS for none.
    if (fixed and hint % PAGE == 0 and hint < MAP_MIN and !kcred.capable(&thread.current().cred, .sys_rawio)) return abi.err(.PERM);
    if (fixed and !mappable(hint, len)) return abi.err(if (hint % PAGE != 0) .INVAL else .NOMEM);
    const locked = flags & abi.MAP.LOCKED != 0;
    var held = p.mem.lock.acquire();
    defer p.mem.lock.release(held);
    // (Linux's `mlock_future_ok`: what is locked now and this mapping.)
    if (locked) kcred.mayLock(&thread.current().cred, lockLimit(p), p.mem.regions.lockedIn(0, std.math.maxInt(u64)), len) catch return abi.err(.AGAIN);

    var addr: u64 = undefined;
    if (fixed) {
        addr = hint;
        // An unmap of these addresses that is still flushing finishes
        // first (rule 2 of "Unmapping after the lock").
        waitRetired(p, addr, addr + len, &held);
        if (flags & abi.MAP.FIXED_NOREPLACE != 0) {
            if (!p.mem.regions.isFree(addr, len)) return abi.err(.EXIST);
        } else unmapLocked(p, addr, len) catch |e| return mapError(e);
    } else {
        // The hint, if it is free; otherwise the highest free place.
        // (A hint beyond user space is no hint; rounding it up could wrap.)
        const wanted = if (hint <= MAP_MAX) std.mem.alignForward(u64, hint, PAGE) else 0;
        addr = if (wanted != 0 and mappable(wanted, len) and isFreeNow(p, wanted, len))
            wanted
        else
            placeFree(p, len, anonymous) orelse return abi.err(.NOMEM);
    }
    if (share_node.*) |n| {
        // The file's own pages, from where in it the offset says (0 for
        // anonymous memory).
        const backing: vm_regions.Backing = .{ .file = .{ n.size, n.ctx, @intFromPtr(n.ops) }, .offset = if (file) |f| f.offset else 0, .counted = true, .may_write = may_write };
        // A device's registers are a region of their own kind, which a
        // child made by `fork` does not get: the device is one process's.
        const device = n.ops.device_page != null;
        p.mem.regions.addBacked(heap.allocator, addr, len, prot, if (device) .device else .shared, backing) catch |e| return mapError(e);
        if (device) p.mem.regions.setDontFork(heap.allocator, addr, len, true) catch |e| {
            unmapLocked(p, addr, len) catch {};
            return mapError(e);
        };
    } else if (anonymous) {
        p.mem.regions.add(heap.allocator, addr, len, prot, .anon) catch |e| return mapError(e);
    } else {
        // A private mapping: of a file with an object, the cache's pages
        // until it writes one (`privateFileFault`), the region holding
        // the object; else its pages copied from the file when touched
        // (from a file on a disk, read without the lock: `handleFault`).
        // A counted file's mapping holds it (a memory object, a file of a
        // volume), so that it is there to be read from while the mapping
        // is.
        const f = file.?;
        const n = if (private_object) |fo| filemap.node(fo) else f.node;
        const backing: vm_regions.Backing = .{ .file = .{ n.size, n.ctx, @intFromPtr(n.ops) }, .offset = f.offset, .counted = n.ops.hold_map != null };
        p.mem.regions.addBacked(heap.allocator, addr, len, prot, .file, backing) catch |e| return mapError(e);
    }
    if (locked) p.mem.regions.setLocked(heap.allocator, addr, len, true) catch |e| {
        unmapLocked(p, addr, len) catch {};
        return mapError(e);
    };
    return addr;
}

/// The key of the futex at `addr` of `p` (`futex.Key`): for a shared one
/// (no `FUTEX_PRIVATE_FLAG`) in a shared mapping, the memory object and
/// the offset in it, which every process mapping it shares; otherwise
/// the process and the address.
pub fn futexKey(p: *Process, addr: u64, private: bool) @import("futex.zig").Key {
    const own: @import("futex.zig").Key = .{ .space = @intFromPtr(p), .addr = addr };
    if (private) return own;
    const held = p.mem.lock.acquire();
    defer p.mem.lock.release(held);
    const region = p.mem.regions.find(addr) orelse return own;
    if (region.kind != .shared) return own;
    return .{ .space = region.backing.file[1], .addr = region.fileOffset(addr) };
}

/// `vm_regions.hold` for the regions that hold a memory object: a shared
/// mapping's (the object in `file[1]`) and a private mapping of one (its
/// node's `ctx`, also `file[1]`).
fn holdBacking(backing: vm_regions.Backing, take: bool) void {
    const node = nodeOf(backing);
    if (node.ops.hold_map) |hold| hold(&node, take, backing.may_write);
}

/// Let the region lists hold memory objects (`vm_regions.hold`). At boot,
/// before the first process.
pub fn init() void {
    vm_regions.hold = &holdBacking;
}

/// The file behind a mapping and where in it the mapping starts.
pub const FileMap = struct {
    node: vfs.Node,
    offset: u64,
    /// Whether the descriptor is open for writing (a shared mapping of a
    /// memory object may write only then).
    writable: bool = false,
};

/// The file a region was made for: its three words are the node's fields.
fn nodeOf(backing: vm_regions.Backing) vfs.Node {
    return .{ .size = backing.file[0], .ctx = backing.file[1], .ops = @ptrFromInt(backing.file[2]) };
}

/// `nodeOf`, for `filemap.zig`.
pub const nodeOfBacking = nodeOf;

/// `mremap`: change the size of the mapping at `addr` from `old_length`
/// to `new_length` and return its address.
///
/// Shrinking unmaps the end. Growing takes the addresses after the
/// mapping if they are free; the new part is anonymous memory with the
/// mapping's protection (or more of the file, for a file's mapping). If
/// they are not free, or the range is not the end of its mapping, the
/// mapping is moved with `MREMAP_MAYMOVE`: to free addresses, or to
/// `new_addr` with `MREMAP_FIXED` too, which first unmaps what is there.
/// Moving moves the pages (their page-table entries), not their contents.
///
/// `EINVAL` for an unaligned address, a zero length, unknown flags,
/// `MREMAP_FIXED` without `MREMAP_MAYMOVE`, or a fixed address that
/// overlaps the old range; `EFAULT` if the old range is not all mapped as
/// one mapping; `ENOMEM` if it cannot grow where it is and may not move,
/// or there is no room or memory to move it.
pub fn mremap(p: *Process, addr: u64, old_length: u64, new_length: u64, flags: u64, new_addr: u64) u64 {
    if (flags & ~@as(u64, abi.MREMAP.MAYMOVE | abi.MREMAP.FIXED) != 0) return abi.err(.INVAL);
    const may_move = flags & abi.MREMAP.MAYMOVE != 0;
    const fixed = flags & abi.MREMAP.FIXED != 0;
    if (fixed and !may_move) return abi.err(.INVAL);
    if (addr % PAGE != 0 or old_length == 0 or new_length == 0) return abi.err(.INVAL);
    if (old_length > MAP_MAX or new_length > MAP_MAX) return abi.err(.NOMEM);
    const old_len = std.mem.alignForward(u64, old_length, PAGE);
    const new_len = std.mem.alignForward(u64, new_length, PAGE);
    if (!mappable(addr, old_len)) return abi.err(.FAULT);
    if (fixed) {
        if (new_addr % PAGE != 0) return abi.err(.INVAL);
        if (!mappable(new_addr, new_len)) return abi.err(.NOMEM);
        if (new_addr < addr + old_len and addr < new_addr + new_len) return abi.err(.INVAL); // overlap
    }

    var held = p.mem.lock.acquire();
    defer p.mem.lock.release(held);
    // A destination asked for that an unmap is still flushing: that
    // finishes first (rule 2 of "Unmapping after the lock").
    if (fixed) waitRetired(p, new_addr, new_addr + new_len, &held);
    const region = p.mem.regions.find(addr) orelse return abi.err(.FAULT);
    if (region.end - addr < old_len) return abi.err(.FAULT);
    // A device's registers stay where they were mapped, at their size
    // (Linux: its `VM_DONTEXPAND` and `VM_PFNMAP`).
    if (region.kind == .device) return abi.err(.INVAL);
    // A locked mapping that grows is counted again (Linux's
    // `vma_to_resize`: `EAGAIN` past `RLIMIT_MEMLOCK`).
    if (region.locked and new_len > old_len) {
        kcred.mayLock(&thread.current().cred, lockLimit(p), p.mem.regions.lockedIn(0, std.math.maxInt(u64)), new_len - old_len) catch return abi.err(.AGAIN);
    }
    if (!fixed) {
        if (new_len == old_len) return addr;
        if (new_len < old_len) {
            unmapLocked(p, addr + new_len, old_len - new_len) catch |e| return mapError(e);
            return addr;
        }
        // The end of a mapping can grow into free addresses where it is.
        const tail = addr + old_len;
        const more = new_len - old_len;
        if (tail == region.end and (region.kind == .anon or region.hasOffset()) and mappable(tail, more) and
            tail + more <= p.mem.mmap_top and isFreeNow(p, tail, more))
        {
            if (region.hasOffset()) {
                var b = region.backing;
                b.offset = region.fileOffset(tail);
                p.mem.regions.addBacked(heap.allocator, tail, more, region.prot, region.kind, b) catch |e| return mapError(e);
            } else p.mem.regions.add(heap.allocator, tail, more, region.prot, .anon) catch |e| return mapError(e);
            // (Exactly the new region: nothing to split, nothing can fail.)
            if (region.dont_fork) p.mem.regions.setDontFork(heap.allocator, tail, more, true) catch {};
            if (region.wipe_on_fork) p.mem.regions.setWipeOnFork(heap.allocator, tail, more, true) catch {};
            if (region.locked) p.mem.regions.setLocked(heap.allocator, tail, more, true) catch {};
            return addr;
        }
        if (!may_move) return abi.err(.NOMEM);
    }
    return moveLocked(p, region, addr, old_len, new_len, if (fixed) new_addr else null);
}

/// The moving part of `mremap`: `[addr, addr + old_len)` of `region` goes
/// to `dest` (or the highest free place) as a mapping of `new_len` bytes.
/// The lock must be held.
fn moveLocked(p: *Process, region: vm_regions.Region, addr: u64, old_len: u64, new_len: u64, dest: ?u64) u64 {
    // Room first for what changes below (unmapping at the destination and
    // at the old place may each cut a region in two, and the new one is
    // one more), so that nothing can fail halfway for want of memory.
    p.mem.regions.reserve(heap.allocator, 6) catch |e| return mapError(e);
    if (dest) |d| unmapLocked(p, d, new_len) catch |e| return mapError(e);
    var buf: [RETIRING_SLOTS]vm_regions.Span = undefined;
    const to = dest orelse (p.mem.regions.findFreeAvoiding(new_len, MAP_MIN, p.mem.mmap_top, retiringSpans(&p.mem, &buf)) orelse return abi.err(.NOMEM));
    // The new mapping is what the old one was, from `addr` on: a file's
    // goes on at the same place in the file; anything else is anonymous
    // memory from now on (the stack and the heap keep their own regions).
    if (region.hasOffset()) {
        var b = region.backing;
        b.offset = region.fileOffset(addr);
        p.mem.regions.addBacked(heap.allocator, to, new_len, region.prot, region.kind, b) catch |e| return mapError(e);
    } else p.mem.regions.add(heap.allocator, to, new_len, region.prot, .anon) catch |e| return mapError(e);
    if (region.dont_fork) p.mem.regions.setDontFork(heap.allocator, to, new_len, true) catch {};
    if (region.wipe_on_fork) p.mem.regions.setWipeOnFork(heap.allocator, to, new_len, true) catch {};
    if (region.locked) p.mem.regions.setLocked(heap.allocator, to, new_len, true) catch {};

    // The pages that are there, one by one; on running out of memory (for
    // page tables at the new place), the moved ones go back, which needs
    // none: their old tables are still there.
    const moved = @min(old_len, new_len);
    // Moved page by page: 2 MiB pages in the way become small ones first.
    splitFor(p, addr, addr + moved, true) catch {
        p.mem.regions.remove(heap.allocator, to, new_len) catch {};
        return abi.err(.NOMEM);
    };
    var off: u64 = 0;
    var added: usize = 0;
    while (off < moved) : (off += PAGE) {
        var tables: usize = 0;
        if (p.pages + 3 > p.limits.max_pages) break; // room for the tables it may need
        _ = vmm.moveUserPage(p.root, addr + off, to + off, &tables) catch break;
        added += tables;
        p.pages += tables;
    }
    if (off < moved) {
        var back: u64 = 0;
        while (back < off) : (back += PAGE) {
            var none: usize = 0;
            _ = vmm.moveUserPage(p.root, to + back, addr + back, &none) catch unreachable;
        }
        vmm.flushUserRange(p.root, to, off / PAGE);
        p.mem.regions.remove(heap.allocator, to, new_len) catch {};
        releasePages(p, to, to + new_len); // the tables added for it
        return abi.err(.NOMEM);
    }
    vmm.flushUserRange(p.root, addr, old_len / PAGE);
    // The old range: out of the regions, and its emptied tables freed (its
    // pages are at the new place; beyond `new_len` when shrinking they are
    // still here, and go too).
    unmapLocked(p, addr, old_len) catch {};
    return to;
}

/// The mappings of `p` as `/proc/self/maps` lists them, one a line, lowest
/// first: `start-end perms offset dev inode name`, with the name given
/// for the stack and the heap. In memory the caller frees with
/// `heap.allocator`.
pub fn describe(p: *Process) error{OutOfMemory}![]u8 {
    const LINE = 96; // more than the longest line
    // The text is written with the lock held and the memory for it cannot
    // be got then: room for the regions there are now and some more, and
    // again from the start if they have become more than that meanwhile.
    var room: usize = 0;
    while (true) {
        {
            const held = p.mem.lock.acquire();
            defer p.mem.lock.release(held);
            room = @max(room, (p.mem.regions.items().len + 16) * LINE);
        }
        const buf = try heap.allocator.alloc(u8, room);
        var len: usize = 0;
        const fits = blk: {
            const held = p.mem.lock.acquire();
            defer p.mem.lock.release(held);
            for (p.mem.regions.items()) |r| {
                if (buf.len - len < LINE) break :blk false;
                // (Only a shared region names an object: the others have none.)
                const ops: ?*const vfs.Ops = if (r.kind == .shared) nodeOf(r.backing).ops else null;
                const in_memory = ops == &memfd.ops or ops == &shm.ops;
                const object_name = if (ops == &memfd.ops) memfd.name(@ptrFromInt(r.backing.file[1])) else if (ops == &shm.ops) shm.name(r.backing.file[1]) else "";
                const line = std.fmt.bufPrint(buf[len..], "{x:0>8}-{x:0>8} {c}{c}{c}{c} {x:0>8} 00:00 0 {s}{s}{s}\n", .{
                    r.start,
                    r.end,
                    @as(u8, if (r.prot.read) 'r' else '-'),
                    @as(u8, if (r.prot.write) 'w' else '-'),
                    @as(u8, if (r.prot.exec) 'x' else '-'),
                    @as(u8, if (r.kind == .shared or r.kind == .device) 's' else 'p'),
                    if (r.hasOffset()) r.backing.offset else 0,
                    switch (r.kind) {
                        .stack => "                         [stack]",
                        .heap => "                         [heap]",
                        .vvar => "                         [vvar]",
                        .vdso => "                         [vdso]",
                        .shared => if (object_name.len != 0) "                         /" else if (in_memory) "                         /dev/zero" else "",
                        .device => "                         ",
                        .image, .anon, .file => "",
                    },
                    if (r.kind == .device) nodeOf(r.backing).ops.device_path.?(r.backing.file[1]) else object_name,
                    if (in_memory) " (deleted)" else "",
                }) catch break :blk false;
                len += line.len;
            }
            break :blk true;
        };
        defer heap.allocator.free(buf);
        if (fits) return heap.allocator.dupe(u8, buf[0..len]); // exactly as long as the text
        room *= 2;
    }
}

/// Whether `addr` is in one of the mappings of `p`: what tells a fault on
/// memory the program may not touch that way (`SEGV_ACCERR`) from one on
/// memory that is not there (`SEGV_MAPERR`).
pub fn isMapped(p: *Process, addr: u64) bool {
    const held = p.mem.lock.acquire();
    defer p.mem.lock.release(held);
    return p.mem.regions.find(addr) != null;
}

/// Whether every page from `addr` for `len` bytes is in a mapping of `p`.
pub fn isCovered(p: *Process, addr: u64, len: u64) bool {
    const start = std.mem.alignBackward(u64, addr, PAGE);
    const end = std.mem.alignForward(u64, addr +| len, PAGE);
    const held = p.mem.lock.acquire();
    defer p.mem.lock.release(held);
    return p.mem.regions.isCovered(start, end - start);
}

/// `RLIMIT_MEMLOCK`'s soft limit of `p`, in bytes.
pub fn lockLimit(p: *const Process) u64 {
    return @atomicLoad(u64, &p.other_limits[abi.RLIMIT.MEMLOCK].cur, .monotonic);
}

/// `mlock`, `mlock2` (`on`) and `munlock` (not `on`) of the pages from
/// `addr` for `length` bytes, as Linux's `do_mlock` and `munlock`: the
/// pages are marked locked (`Region.locked`) and counted against
/// `RLIMIT_MEMLOCK` unless the calling thread has `CAP_IPC_LOCK`
/// (`cred.mayLock`): `EPERM` for a caller whose limit is 0, `ENOMEM` for
/// one past it (pages it has locked already count once), and for a range
/// that is not all mapped. Memory is never paged out, so a lock keeps
/// nothing in that was not; its pages are not made at once either.
pub fn lockRange(p: *Process, addr: u64, length: u64, on: bool) u64 {
    const c = &thread.current().cred;
    if (on) kcred.mayLock(c, lockLimit(p), 0, 0) catch return abi.err(.PERM);
    const start = std.mem.alignBackward(u64, addr, PAGE);
    const end_raw = std.math.add(u64, addr, length) catch return abi.err(.INVAL);
    // A range that wraps when rounded up to its page is EINVAL, as Linux's
    // `apply_vma_lock_flags` (`end < start`).
    const end = std.mem.alignBackward(u64, std.math.add(u64, end_raw, PAGE - 1) catch return abi.err(.INVAL), PAGE);
    if (end == start) return 0;
    if (!mappable(start, end - start)) return abi.err(.NOMEM);
    const held = p.mem.lock.acquire();
    defer p.mem.lock.release(held);
    if (on) {
        // What is locked already in the range is not counted twice.
        const others = p.mem.regions.lockedIn(0, std.math.maxInt(u64)) - p.mem.regions.lockedIn(start, end);
        kcred.mayLock(c, lockLimit(p), others, end - start) catch return abi.err(.NOMEM);
    }
    p.mem.regions.setLocked(heap.allocator, start, end - start, on) catch |e| return mapError(e);
    return 0;
}

/// Bytes of `p`'s memory locked (`VmLck` of `/proc/<pid>/status`).
pub fn lockedBytes(p: *Process) u64 {
    const held = p.mem.lock.acquire();
    defer p.mem.lock.release(held);
    return p.mem.regions.lockedIn(0, std.math.maxInt(u64));
}

/// `munmap`.
pub fn munmap(p: *Process, addr: u64, length: u64) u64 {
    if (length == 0 or addr % PAGE != 0 or length > MAP_MAX) return abi.err(.INVAL);
    const len = std.mem.alignForward(u64, length, PAGE);
    if (!mappable(addr, len)) return abi.err(.INVAL);
    var later: vmm.Unmapped = undefined;
    var held = p.mem.lock.acquire();
    // Another unmap of these addresses that is still flushing finishes
    // first (rule 3 of "Unmapping after the lock").
    waitRetired(p, addr, addr + len, &held);
    // More device regions than can be kept until the flush, or every
    // slot busy: flushed under the lock, before the regions go (rule 4).
    if (p.mem.regions.devicesIn(addr, len) > vm_regions.Kept.MAX or retiringFull(&p.mem)) {
        const result = unmapLocked(p, addr, len);
        p.mem.lock.release(held);
        return if (result) |_| 0 else |e| mapError(e);
    }
    splitFor(p, addr, addr + len, false) catch |e| {
        p.mem.lock.release(held);
        return mapError(e);
    };
    var kept: vm_regions.Kept = .{};
    p.mem.regions.removeKeeping(heap.allocator, addr, len, &kept) catch |e| {
        p.mem.lock.release(held);
        return mapError(e);
    };
    const slot = claimRetiring(&p.mem, addr, addr + len).?; // one was free, under the lock
    vmm.unmapUserRangeLater(&later, p.root, addr, addr + len);
    p.pages -|= later.freed;
    // The lock goes; interrupts stay off until the flush is done and the
    // slot let go, so that nothing preempts this between the two and
    // keeps others waiting for the slot (`waitRetired`).
    p.mem.lock.drop();
    later.finish(); // every CPU flushed, then the pages and tables freed (rule 1)
    kept.release(); // and only then the devices' memory (rule 4)
    @atomicStore(bool, &slot.busy, false, .release);
    cpu.restoreInterrupts(held.flags);
    return 0;
}

/// `mprotect`.
pub fn mprotect(p: *Process, addr: u64, length: u64, prot_bits: u64) u64 {
    const prot = protFromAbi(prot_bits) orelse return abi.err(.INVAL);
    if (addr % PAGE != 0 or length > MAP_MAX) return abi.err(.INVAL);
    if (length == 0) return 0;
    const len = std.mem.alignForward(u64, length, PAGE);
    if (!mappable(addr, len)) return abi.err(.NOMEM);
    const held = p.mem.lock.acquire();
    defer p.mem.lock.release(held);
    // The vDSO's pages are every process's: never writable (Linux: EACCES).
    // Nor is a shared mapping that may not write (its descriptor was not
    // open for writing, or the object is sealed against it).
    if (prot.write) {
        for (p.mem.regions.items()) |r| {
            if (!(r.start < addr + len and addr < r.end)) continue;
            if (r.kind == .vvar or r.kind == .vdso) return abi.err(.ACCES);
            if (r.kind == .shared and !r.backing.may_write) return abi.err(.ACCES);
            // A device's registers made writable again: not (their
            // entries are not the process's, and are not changed back).
            if (r.kind == .device) return abi.err(.ACCES);
        }
    }
    splitFor(p, addr, addr + len, false) catch return abi.err(.NOMEM);
    p.mem.regions.protect(heap.allocator, addr, len, prot) catch |e| return mapError(e);
    vmm.protectUserRange(p.root, addr, addr + len, pteFlags(prot));
    return 0;
}

/// For `vmm.copyUserSpace`: how much of `[start, end)` the regions `ctx`
/// keep `fork` from copying (left out of the child, or empty there).
pub fn uncopiedIn(ctx: *const anyopaque, start: u64, end: u64) vmm.Skip.Share {
    const regions: *const vm_regions.Regions = @ptrCast(@alignCast(ctx));
    return switch (regions.uncopiedIn(start, end)) {
        .none => .none,
        .all => .all,
        .part => .part,
    };
}

/// What `madvise` does with an advice: Linux's list of the advice it
/// knows (`madvise_behavior_valid`), each carried out, taken as the hint
/// it is, or refused as a Linux built without the feature refuses it.
const Advice = enum {
    /// Not advice Linux knows, or a feature MyOS does not have (no KSM,
    /// no guard regions): `EINVAL`.
    unknown,
    /// A hint: 0, nothing done. How memory will be read, that it may be
    /// paged out (it never is), whether it goes in a core dump (there are
    /// none), and 2 MiB pages, which anonymous memory gets where they fit
    /// whatever the hint says.
    hint,
    /// `MADV_DONTNEED`, `MADV_FREE`, `MADV_DONTNEED_LOCKED`.
    give_back,
    dont_fork,
    do_fork,
    wipe_on_fork,
    keep_on_fork,
    /// `MADV_POPULATE_READ`, `MADV_POPULATE_WRITE`: pages are made when
    /// touched and never taken away, so only the permission is asked.
    populate_read,
    populate_write,
    /// `MADV_REMOVE`: frees a shared mapping's file range.
    remove,
    /// `MADV_HWPOISON`, `MADV_SOFT_OFFLINE`: for testing memory failure.
    memory_failure,

    fn of(advice: u64) Advice {
        const M = abi.MADV;
        return switch (advice) {
            M.NORMAL, M.RANDOM, M.SEQUENTIAL, M.WILLNEED => .hint,
            M.HUGEPAGE, M.NOHUGEPAGE, M.COLLAPSE, M.DONTDUMP, M.DODUMP, M.COLD, M.PAGEOUT => .hint,
            M.DONTNEED, M.FREE, M.DONTNEED_LOCKED => .give_back,
            M.DONTFORK => .dont_fork,
            M.DOFORK => .do_fork,
            M.WIPEONFORK => .wipe_on_fork,
            M.KEEPONFORK => .keep_on_fork,
            M.POPULATE_READ => .populate_read,
            M.POPULATE_WRITE => .populate_write,
            M.REMOVE => .remove,
            M.HWPOISON, M.SOFT_OFFLINE => .memory_failure,
            else => .unknown,
        };
    }
};

/// `madvise`, in Linux's order of checks: `EINVAL` for advice it does
/// not know (`Advice`), then for an address not page aligned; a length
/// of 0 does nothing; `ENOMEM` for a range not all mapped.
/// `MADV_DONTNEED` and `MADV_FREE` give the pages back (they read as
/// zeroes when touched again); `MADV_DONTFORK` leaves the range out of a
/// child made by `fork` (it has nothing there), `MADV_DOFORK` puts it
/// back; `MADV_WIPEONFORK` makes the range empty in such a child (it
/// reads zeroes; `EINVAL` unless all of it is private anonymous memory),
/// `MADV_KEEPONFORK` undoes that. `MADV_HWPOISON` and
/// `MADV_SOFT_OFFLINE` are `EPERM` without `CAP_SYS_ADMIN` and `EINVAL`
/// with it (no memory failure to inject).
pub fn madvise(p: *Process, addr: u64, length: u64, advice: u64) u64 {
    const what = Advice.of(advice);
    if (what == .unknown) return abi.err(.INVAL);
    if (addr % PAGE != 0 or length > MAP_MAX) return abi.err(.INVAL);
    if (length == 0) return 0;
    const len = std.mem.alignForward(u64, length, PAGE);
    if (what == .memory_failure) {
        return if (kcred.capable(&thread.current().cred, .sys_admin)) abi.err(.INVAL) else abi.err(.PERM);
    }
    if (!mappable(addr, len)) return abi.err(.NOMEM);
    if (what == .give_back) return giveBack(p, addr, len);
    const held = p.mem.lock.acquire();
    defer p.mem.lock.release(held);
    if (!p.mem.regions.isCovered(addr, len)) return abi.err(.NOMEM);
    switch (what) {
        .dont_fork, .do_fork => {
            // The 2 MiB pages it cuts through first: the copy leaves out
            // whole small pages.
            splitFor(p, addr, addr + len, false) catch return abi.err(.NOMEM);
            p.mem.regions.setDontFork(heap.allocator, addr, len, what == .dont_fork) catch |e| return mapError(e);
        },
        .wipe_on_fork, .keep_on_fork => {
            // Linux's: only memory that is the process's own and no file's
            // (the heap and the stack are such too). Refused whole, before
            // anything changes.
            if (!allRegions(p, addr, len, isPrivateAnon)) return abi.err(.INVAL);
            splitFor(p, addr, addr + len, false) catch return abi.err(.NOMEM);
            p.mem.regions.setWipeOnFork(heap.allocator, addr, len, what == .wipe_on_fork) catch |e| return mapError(e);
        },
        .populate_read => if (!allRegions(p, addr, len, isReadable)) return abi.err(.INVAL),
        .populate_write => if (!allRegions(p, addr, len, isWritable)) return abi.err(.INVAL),
        // A shared mapping's range would be punched out of its object,
        // which none of them can do (Linux's `EOPNOTSUPP` from the
        // filesystem); for anything else Linux says `EINVAL`.
        .remove => return if (allRegions(p, addr, len, isShared)) abi.err(.OPNOTSUPP) else abi.err(.INVAL),
        .hint => {},
        .unknown, .give_back, .memory_failure => unreachable,
    }
    return 0;
}

fn isPrivateAnon(r: *const vm_regions.Region) bool {
    return r.kind == .anon or r.kind == .heap or r.kind == .stack;
}

fn isReadable(r: *const vm_regions.Region) bool {
    return r.prot.read;
}

fn isWritable(r: *const vm_regions.Region) bool {
    return r.prot.write;
}

fn isShared(r: *const vm_regions.Region) bool {
    return r.kind == .shared;
}

/// Whether every region `[addr, addr + len)` touches passes `ok`. The
/// range is covered; the lock is held.
fn allRegions(p: *Process, addr: u64, len: u64, comptime ok: fn (*const vm_regions.Region) bool) bool {
    var at = addr;
    while (at < addr + len) {
        const region = p.mem.regions.find(at).?;
        if (!ok(&region)) return false;
        at = region.end;
    }
    return true;
}

/// `MADV_DONTNEED` and `MADV_FREE`: the pages of `[addr, addr + len)` given
/// back, to read as zeroes when touched again. The entries are cleared
/// under the address-space lock; the flush of every CPU's translations,
/// and freeing the pages after it, wait until the lock is let go (the last
/// piece of the range; earlier ones are flushed as they go), so the
/// program's other threads may fault meanwhile, as on Linux. Nothing can
/// reach a page before it is freed: it is freed after the flush.
fn giveBack(p: *Process, addr: u64, len: u64) u64 {
    var later: vmm.Unmapped = undefined;
    var pending = false;
    defer if (pending) later.finish();
    const held = p.mem.lock.acquire();
    defer p.mem.lock.release(held);
    if (!p.mem.regions.isCovered(addr, len)) return abi.err(.NOMEM);
    splitFor(p, addr, addr + len, false) catch return abi.err(.NOMEM);
    // Only anonymous memory can be given back and come back as zeroes;
    // the program's own segments keep their contents.
    var at = addr;
    while (at < addr + len) {
        const region = p.mem.regions.find(at).?;
        const end = @min(region.end, addr + len);
        if (region.kind != .image) {
            if (pending) later.finish(); // one piece waits at a time
            vmm.unmapUserRangeLater(&later, p.root, at, end);
            p.pages -|= later.freed;
            pending = true;
        }
        at = end;
    }
    return 0;
}

/// `brk`: move the end of the heap to `addr` and return where it is now.
/// A request that cannot be met (below the start, into another mapping, or
/// no memory for the bookkeeping) changes nothing and returns the current
/// end, which is how the call reports failure.
pub fn brk(p: *Process, addr: u64) u64 {
    var held = p.mem.lock.acquire();
    defer p.mem.lock.release(held);
    const m = &p.mem;
    if (addr < m.brk_start or addr > MAP_MAX) return m.brk_end;
    const new_top = std.mem.alignForward(u64, addr, PAGE);
    var old_top = std.mem.alignForward(u64, m.brk_end, PAGE);
    // Growing over addresses an unmap is still flushing: that finishes
    // first (rule 2 of "Unmapping after the lock"), and the end of the
    // heap is looked at again.
    while (new_top > old_top and retiringIn(m, old_top, new_top) != null) {
        waitRetired(p, old_top, new_top, &held);
        old_top = std.mem.alignForward(u64, m.brk_end, PAGE);
    }
    if (new_top > old_top) {
        m.regions.add(heap.allocator, old_top, new_top - old_top, Prot.rw, .heap) catch return m.brk_end;
        // One region for the whole heap, however it grew.
        mergeHeap(p);
    } else if (new_top < old_top) {
        unmapLocked(p, new_top, old_top - new_top) catch return m.brk_end;
    }
    m.brk_end = addr;
    return addr;
}

/// The heap grows by adding a region above it; make the two one.
fn mergeHeap(p: *Process) void {
    const list = p.mem.regions.list.items;
    for (list, 0..) |*r, i| {
        if (r.kind != .heap or i + 1 >= list.len) continue;
        const next = list[i + 1];
        if (next.kind == .heap and next.start == r.end and next.prot.eql(r.prot)) {
            r.end = next.end;
            _ = p.mem.regions.list.orderedRemove(i + 1);
            return;
        }
    }
}
