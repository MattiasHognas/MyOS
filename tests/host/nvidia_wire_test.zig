//! What the NVIDIA GB20x driver hands the card for its boot and its
//! calls, byte for byte: each structure as the model read it from the
//! card's memory or the command ring, held against an image written here
//! from the layouts in NVIDIA's headers at 570.144 (nova-core's
//! `gsp/fw/r570_144/bindings.rs`, nouveau's `rm/r535/nvrm/` and
//! `rm/r570/nvrm/`). Every offset and number below is a literal taken
//! from those definitions, none is the driver's own name for it: a field
//! the driver has at a wrong offset, of a wrong width, or with a wrong
//! number fails here, where a model that reads through the driver's
//! structures would agree with the mistake.

const std = @import("std");
const nv = @import("nvidia");
const t = @import("nvidia_test.zig");
const rmt = @import("nvidia_rm_test.zig");
const gsp = nv.gsp;
const rm = nv.rm;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const gpa = std.testing.allocator;

fn w64(b: []u8, off: usize, v: u64) void {
    std.mem.writeInt(u64, b[off..][0..8], v, .little);
}
fn w32(b: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, b[off..][0..4], v, .little);
}
fn w16(b: []u8, off: usize, v: u16) void {
    std.mem.writeInt(u16, b[off..][0..2], v, .little);
}

/// The two images byte for byte, the first that differs said.
fn same(comptime what: []const u8, want: []const u8, got: []const u8) !void {
    try expectEqual(want.len, got.len);
    for (want, got, 0..) |a, b, i| {
        if (a != b) {
            std.debug.print(what ++ ": byte {d} is 0x{x:0>2}, the layout has 0x{x:0>2}\n", .{ i, b, a });
            return error.WrongLayout;
        }
    }
}

const MiB: u64 = 1 << 20;

test "nvidia wire: the boot's structures in the card's memory, each field where NVIDIA's headers have it" {
    var f = try t.made();
    defer f.deinit();
    const r = try t.Rig.init();
    defer r.deinit();
    r.m.fmc_image = f.fmc_image;
    var d = t.Drv.init(&r.m, .{
        .bar0 = 0xf000_0000,
        .bar1 = 0x40_0000_0000,
        .bar3 = 0x42_0000_0000,
        .bus = 1,
        .devfn = 0,
        .vendor = 0x10de,
        .device = 0x2c05,
        .subvendor = 0x1043,
        .subdevice = 0x89ab,
        .revision = 0xa1,
    }, r.scratch);
    try d.start(f.files());
    const mem = d.mem.?;
    // The driver's seven control pages: the flush page, then the FMC's
    // parameters, the WPR metadata, LibOS's regions, GSP-RM's arguments
    // and the radix3 table's two first levels.
    const ctrl = mem.ctrl.iova;
    const bl = try nv.fw.parseBootloader(f.bootloader);

    // `GSP_FMC_BOOT_PARAMS` (80 bytes): `initParams.regkeys` at 0;
    // `bootGspRmParams` at 8 (target, gspRmDescSize, gspRmDescOffset at
    // 16, wprCarveoutOffset at 24, wprCarveoutSize at 32, bIsGspRmBoot at
    // 36); `gspRmParams` at 40 (target, bootArgsOffset at 48);
    // `gspSpdmParams` at 56 (target, payloadBufferOffset at 64,
    // payloadBufferSize at 72).
    {
        var want: [80]u8 = @splat(0);
        w32(&want, 8, 1); // GSP_DMA_TARGET_COHERENT_SYSTEM
        w32(&want, 12, 256); // sizeof(GspFwWprMeta)
        w64(&want, 16, ctrl + 2 * 4096);
        want[36] = 1;
        w32(&want, 40, 2); // GSP_DMA_TARGET_NONCOHERENT_SYSTEM
        w64(&want, 48, ctrl + 3 * 4096);
        try same("GSP_FMC_BOOT_PARAMS", &want, &r.m.wire.fmc_params);
    }

    // `GspFwWprMeta` (256 bytes), all of it: on the FSP's path the sizes
    // only (nova-core's `from_sizes`), every offset in the framebuffer 0.
    {
        var want: [256]u8 = @splat(0);
        w64(&want, 0, 0xdc3aae21371a60b3); // magic
        w64(&want, 8, 1); // revision
        w64(&want, 16, ctrl + 5 * 4096); // sysmemAddrOfRadix3Elf
        w64(&want, 24, 0x2_3456); // sizeOfRadix3Elf
        w64(&want, 32, mem.bootloader.iova); // sysmemAddrOfBootloader
        w64(&want, 40, 0x3000); // sizeOfBootloader
        w64(&want, 48, bl.code_offset); // bootloaderCodeOffset
        w64(&want, 56, bl.data_offset); // bootloaderDataOffset
        w64(&want, 64, bl.manifest_offset); // bootloaderManifestOffset
        w64(&want, 72, mem.signature.iova); // sysmemAddrOfSignature
        w64(&want, 80, 0x1000); // sizeOfSignature
        // gspFwRsvdStart 88, nonWprHeapOffset 96: 0
        w64(&want, 104, 0x22_0000); // nonWprHeapSize
        // gspFwWprStart 112, gspFwHeapOffset 120: 0
        w64(&want, 128, 134 * MiB); // gspFwHeapSize, for 16 GiB
        // gspFwOffset 136, bootBinOffset 144, frtsOffset 152: 0
        w64(&want, 160, 1 * MiB); // frtsSize
        // gspFwWprEnd 168, fbSize 176, vgaWorkspaceOffset 184: 0
        w64(&want, 192, 128 << 10); // vgaWorkspaceSize
        // bootCount 200, the partition's 32 bytes at 208,
        // gspFwHeapVfPartitionCount 240, flags 241, padding 242: 0
        w32(&want, 244, 0x182_0000); // pmuReservedSize
        // verified 248: 0
        try same("GspFwWprMeta", &want, &r.m.wire.wpr_meta);
        try expect(bl.code_offset == 0x200);
    }

    // `LibosMemoryRegionInitArgument` (32 bytes each): id8 at 0, pa at 8,
    // size at 16, kind at 24 (1: contiguous), loc at 25 (1: system
    // memory). An id8 is the name's characters, the first in the highest
    // byte used: in memory, the name backwards.
    {
        var want: [128]u8 = @splat(0);
        const names = [4][]const u8{ "TINIGOL", "RTNIGOL", "MRGOL", "SGRAMR" };
        const at = [4]u64{ mem.logs.iova, mem.logs.iova + 0x1_0000, mem.logs.iova + 0x2_0000, ctrl + 4 * 4096 };
        const sizes = [4]u64{ 0x1_0000, 0x1_0000, 0x1_0000, 0x1000 };
        for (0..4) |i| {
            const e = want[i * 32 ..][0..32];
            @memcpy(e[0..names[i].len], names[i]);
            w64(e, 8, at[i]);
            w64(e, 16, sizes[i]);
            e[24] = 1;
            e[25] = 1;
        }
        try same("LibosMemoryRegionInitArgument", &want, &r.m.wire.libos);
    }

    // `GSP_ARGUMENTS_CACHED` (72 bytes): `messageQueueInitArguments`
    // (sharedMemPhysAddr at 0, pageTableEntryCount at 8, cmdQueueOffset
    // at 16, statQueueOffset at 24), `srInitArguments` at 32 (oldLevel,
    // flags, bInPMTransition at 40), gpuInstance at 44, bDmemStack at
    // 48, `profilerArgs` at 56 (pa, size).
    {
        var want: [72]u8 = @splat(0);
        w64(&want, 0, mem.shm.iova);
        w32(&want, 8, 129); // the page table's page and the two rings' 128
        w64(&want, 16, 0x1000);
        w64(&want, 24, 0x4_1000);
        want[48] = 1;
        try same("GSP_ARGUMENTS_CACHED", &want, &r.m.wire.rm_args);
    }

    // `GspSystemInfo` (928 bytes), all of it, as nova-core's
    // `GspSetSystemInfo::init` fills it: the three BARs at 0, 8 and 16,
    // nvDomainBusDeviceFunc at 32, maxUserVa at 72, the configuration
    // space's mirror at 80 and 84 (0x92000 on a GB20x, 4 KiB), the ids
    // at 88, 92 and 96; everything else 0, the padding too.
    {
        var want: [928]u8 = @splat(0);
        w64(&want, 0, 0xf000_0000);
        w64(&want, 8, 0x40_0000_0000);
        w64(&want, 16, 0x42_0000_0000);
        w64(&want, 32, 0x0100); // bus 1, device 0, function 0
        w64(&want, 72, (1 << 47) - 4096);
        w32(&want, 80, 0x09_2000);
        w32(&want, 84, 0x1000);
        w32(&want, 88, 0x2c05_10de);
        w32(&want, 92, 0x89ab_1043);
        w32(&want, 96, 0xa1);
        try same("GspSystemInfo", &want, &r.m.wire.system_info);
    }

    // The first command's ring element: `GSP_MSG_QUEUE_ELEMENT` (the
    // authentication tag's 16 bytes, the AAD's 16, checkSum at 32, seqNum
    // at 36, elemCount at 40) and `rpc_message_header_v03_00` at 48
    // (header_version, signature "VRPC" as the bytes lie, length at 56,
    // function at 60, rpc_result at 64, rpc_result_private at 68,
    // sequence at 72, the union at 76).
    {
        var want: [80]u8 = @splat(0);
        w32(&want, 36, 0);
        w32(&want, 40, 1);
        w32(&want, 48, 0x0300_0000);
        @memcpy(want[52..56], "VRPC");
        w32(&want, 56, 32 + 928);
        w32(&want, 60, 72); // NV_VGPU_MSG_FUNCTION_GSP_SET_SYSTEM_INFO
        w32(&want, 64, 0xffff_ffff);
        w32(&want, 68, 0xffff_ffff);
        var got = r.m.wire.first_element;
        // The checksum is its own test's (the model checked it too).
        @memset(got[32..36], 0);
        try same("GSP_MSG_QUEUE_ELEMENT", &want, &got);
    }
    try d.unload();
    try t.clean(&r.m);
}

test "nvidia wire: the registry table, the command ring's header and the unload, byte for byte" {
    // `PACKED_REGISTRY_TABLE`: size, numEntries, then each entry
    // (nameOffset, type at 4, data at 8, length at 12), then the names.
    var reg: [gsp.REGISTRY_SIZE]u8 = undefined;
    gsp.buildRegistry(&reg);
    var want: [117]u8 = @splat(0);
    w32(&want, 0, 117);
    w32(&want, 4, 3);
    const names = [3][]const u8{ "RMSecBusResetEnable", "RMForcePcieConfigSave", "RMDevidCheckIgnore" };
    const at = [3]u32{ 56, 76, 98 };
    for (0..3) |i| {
        const e = want[8 + i * 16 ..][0..16];
        w32(e, 0, at[i]);
        e[4] = 1; // REGISTRY_TABLE_ENTRY_TYPE_DWORD
        w32(e, 8, 1);
        w32(e, 12, 4);
        @memcpy(want[at[i]..][0..names[i].len], names[i]);
    }
    try same("PACKED_REGISTRY_TABLE", &want, &reg);

    // `msgqTxHeader` of the command ring: version 0, size 0x40000,
    // msgSize 0x1000, msgCount 63, writePtr 0, flags 1, rxHdrOff 32,
    // entryOff 0x1000; the page table before it, a page a ring page.
    const shm = try gpa.alloc(u8, 0x8_1000);
    defer gpa.free(shm);
    const scratch = try gpa.alloc(u8, 0x1_0000);
    defer gpa.free(scratch);
    _ = gsp.Queues.init(.{ .iova = 0x7_0000_0000, .mem = shm }, scratch);
    var tx: [32]u8 = @splat(0);
    w32(&tx, 4, 0x4_0000);
    w32(&tx, 8, 0x1000);
    w32(&tx, 12, 63);
    w32(&tx, 20, 1);
    w32(&tx, 24, 32);
    w32(&tx, 28, 0x1000);
    try same("msgqTxHeader", &tx, shm[0x1000..0x1020]);
    for (0..129) |i| try expectEqual(@as(u64, 0x7_0000_0000 + i * 0x1000), std.mem.readInt(u64, shm[i * 8 ..][0..8], .little));

    // `rpc_unloading_guest_driver_v1F_07`: bInPMTransition, bGc6Entering,
    // newLevel at 4; a plain unload is all 0.
    const stop: gsp.UnloadingGuestDriver = .{ .in_pm_transition = 1, .gc6_entering = 2, .new_level = 0x0403_0201 };
    try same("rpc_unloading_guest_driver", &.{ 1, 2, 0, 0, 1, 2, 3, 4 }, &gsp.wire(stop));
    try same("rpc_unloading_guest_driver", &@as([8]u8, @splat(0)), &gsp.wire(gsp.UnloadingGuestDriver{}));
}

test "nvidia wire: the functions' and events' numbers, and GSP-RM's statuses" {
    // `NV_VGPU_MSG_FUNCTION_*` and `NV_VGPU_MSG_EVENT_*`.
    try expectEqual(@as(u32, 10), rm.FN_FREE);
    try expectEqual(@as(u32, 47), gsp.FN_UNLOADING_GUEST_DRIVER);
    try expectEqual(@as(u32, 65), gsp.FN_GET_GSP_STATIC_INFO);
    try expectEqual(@as(u32, 71), gsp.FN_CONTINUATION_RECORD);
    try expectEqual(@as(u32, 72), gsp.FN_GSP_SET_SYSTEM_INFO);
    try expectEqual(@as(u32, 73), gsp.FN_SET_REGISTRY);
    try expectEqual(@as(u32, 76), rm.FN_GSP_RM_CONTROL);
    try expectEqual(@as(u32, 103), rm.FN_GSP_RM_ALLOC);
    try expectEqual(@as(u32, 4097), gsp.EVENT_GSP_INIT_DONE);
    try expectEqual(@as(u32, 4098), gsp.EVENT_GSP_RUN_CPU_SEQUENCER);
    try expectEqual(@as(u32, 4099), gsp.EVENT_POST_EVENT);
    try expectEqual(@as(u32, 4100), rm.EVENT_RC_TRIGGERED);
    try expectEqual(@as(u32, 4101), rm.EVENT_MMU_FAULT_QUEUED);
    try expectEqual(@as(u32, 4102), gsp.EVENT_OS_ERROR_LOG);
    try expectEqual(@as(u32, 4108), gsp.EVENT_UCODE_LIBOS_PRINT);
    try expectEqual(@as(u32, 4124), gsp.EVENT_GSP_LOCKDOWN_NOTICE);
    try expectEqual(@as(u32, 4128), gsp.EVENT_GSP_POST_NOCAT_RECORD);
    // The largest ring element, and the signature as a number.
    try expectEqual(@as(usize, 65536), gsp.MAX_ELEMENT);
    try expectEqual(@as(u32, 1129337430), gsp.RPC_SIGNATURE);
    // The heap's parameters (`GSP_FW_HEAP_*`), in MiB.
    try expectEqual(@as(u64, 88), gsp.HEAP_MIN / MiB);
    try expectEqual(@as(u64, 280), gsp.HEAP_MAX / MiB);
    // Classes and the statuses told apart (`nvstatuscodes.h`).
    try expectEqual(@as(u32, 0x0000), rm.NV01_ROOT);
    try expectEqual(@as(u32, 0x0080), rm.NV01_DEVICE_0);
    try expectEqual(@as(u32, 0x2080), rm.NV20_SUBDEVICE_0);
    try expectEqual(@as(u32, 0x007e), rm.NV01_EVENT_KERNEL_CALLBACK_EX);
    try expectEqual(@as(u32, 0x2080_0301), rm.NV2080_CTRL_CMD_EVENT_SET_NOTIFICATION);
    try expectEqual(@as(u32, 0x0400_0000), rm.NV01_EVENT_CLIENT_RM);
    try expectEqual(@as(u32, 2), rm.NOTIFICATION_ACTION_REPEAT);
    try expectEqual(@as(u32, 0x03), rm.NV_ERR_BUSY_RETRY);
    try expectEqual(@as(u32, 0x51), rm.NV_ERR_NO_MEMORY);
    try expectEqual(@as(u32, 0x55), rm.NV_ERR_NOT_READY);
    try expectEqual(@as(u32, 0x66), rm.NV_ERR_TIMEOUT_RETRY);
}

test "nvidia wire: GSP-RM's calls: the allocation's, the control's and the free's headers, and the parameters of the root, device, subdevice and event" {
    // `rpc_gsp_rm_alloc_v03_00`: hClient, hParent, hObject, hClass,
    // status, paramsSize, flags, reserved[4]; the parameters at 32.
    const a: rm.AllocHeader = .{ .h_client = 0x1111_1111, .h_parent = 0x2222_2222, .h_object = 0x3333_3333, .h_class = 0x4444_4444, .status = 0x5555_5555, .params_size = 0x6666_6666, .flags = 0x7777_7777 };
    var want_a: [32]u8 = @splat(0);
    for (0..7) |i| w32(&want_a, i * 4, @intCast(0x1111_1111 * (i + 1)));
    try same("rpc_gsp_rm_alloc", &want_a, &gsp.wire(a));
    try expectEqual(@as(usize, 16), rm.ALLOC_ECHO);

    // `rpc_gsp_rm_control_v03_00`: hClient, hObject, cmd, status,
    // paramsSize, flags; the parameters at 24.
    const c: rm.ControlHeader = .{ .h_client = 0x1111_1111, .h_object = 0x2222_2222, .cmd = 0x3333_3333, .status = 0x4444_4444, .params_size = 0x5555_5555, .flags = 0x6666_6666 };
    var want_c: [24]u8 = @splat(0);
    for (0..6) |i| w32(&want_c, i * 4, @intCast(0x1111_1111 * (i + 1)));
    try same("rpc_gsp_rm_control", &want_c, &gsp.wire(c));
    try expectEqual(@as(usize, 12), rm.CONTROL_ECHO);

    // `NVOS00_PARAMETERS_v03_00`: hRoot, hObjectParent, hObjectOld, status.
    const fr: rm.FreeParams = .{ .h_root = 0x1111_1111, .h_object_parent = 0x2222_2222, .h_object_old = 0x3333_3333, .status = 0x4444_4444 };
    var want_f: [16]u8 = @splat(0);
    for (0..4) |i| w32(&want_f, i * 4, @intCast(0x1111_1111 * (i + 1)));
    try same("rpc_free", &want_f, &gsp.wire(fr));
    try expectEqual(@as(usize, 12), rm.FREE_ECHO);

    // `NV0000_ALLOC_PARAMETERS` at 570.144 (120 bytes): hClient,
    // processID, processName[100] at 8, pOsPidInfo at 112.
    var root: rm.RootParams = .{ .h_client = 0xc1d0_0005, .process_id = 0x1234_5678, .os_pid_info = 0x0102_0304_0506_0708 };
    root.process_name[0] = 'm';
    root.process_name[99] = 'z';
    var want_r: [120]u8 = @splat(0);
    w32(&want_r, 0, 0xc1d0_0005);
    w32(&want_r, 4, 0x1234_5678);
    want_r[8] = 'm';
    want_r[107] = 'z';
    w64(&want_r, 112, 0x0102_0304_0506_0708);
    try same("NV0000_ALLOC_PARAMETERS", &want_r, &gsp.wire(root));

    // `NV0080_ALLOC_PARAMETERS` (56 bytes): deviceId, hClientShare,
    // hTargetClient, hTargetDevice, flags at 16, vaSpaceSize at 24,
    // vaStartInternal at 32, vaLimitInternal at 40, vaMode at 48.
    const dev: rm.DeviceParams = .{ .device_id = 1, .h_client_share = 2, .h_target_client = 3, .h_target_device = 4, .flags = 5, .va_space_size = 6, .va_start_internal = 7, .va_limit_internal = 8, .va_mode = 9 };
    var want_d: [56]u8 = @splat(0);
    for (0..5) |i| w32(&want_d, i * 4, @intCast(i + 1));
    w64(&want_d, 24, 6);
    w64(&want_d, 32, 7);
    w64(&want_d, 40, 8);
    w32(&want_d, 48, 9);
    try same("NV0080_ALLOC_PARAMETERS", &want_d, &gsp.wire(dev));

    // `NV2080_ALLOC_PARAMETERS`: subDeviceId.
    try same("NV2080_ALLOC_PARAMETERS", &.{ 7, 0, 0, 0 }, &gsp.wire(rm.SubdeviceParams{ .sub_device_id = 7 }));

    // `NV0005_ALLOC_PARAMETERS` (24 bytes): hParentClient, hSrcResource,
    // hClass, notifyIndex, data at 16.
    const ev: rm.EventParams = .{ .h_parent_client = 1, .h_src_resource = 2, .h_class = 3, .notify_index = 4, .data = 5 };
    var want_e: [24]u8 = @splat(0);
    for (0..4) |i| w32(&want_e, i * 4, @intCast(i + 1));
    w64(&want_e, 16, 5);
    try same("NV0005_ALLOC_PARAMETERS", &want_e, &gsp.wire(ev));

    // `NV2080_CTRL_EVENT_SET_NOTIFICATION_PARAMS` (20 bytes): event,
    // action, bNotifyState at 8, info32 at 12, info16 at 16.
    const sn: rm.SetNotificationParams = .{ .event = 1, .action = 2, .notify_state = 3, .info32 = 4, .info16 = 5 };
    var want_s: [20]u8 = @splat(0);
    w32(&want_s, 0, 1);
    w32(&want_s, 4, 2);
    want_s[8] = 3;
    w32(&want_s, 12, 4);
    w16(&want_s, 16, 5);
    try same("NV2080_CTRL_EVENT_SET_NOTIFICATION_PARAMS", &want_s, &gsp.wire(sn));
}

const Got = struct {
    n: u32 = 0,
    ev: rm.PostEvent = undefined,
    data: [8]u8 = @splat(0),
    len: usize = 0,

    fn on(ctx: *anyopaque, ev: *const rm.PostEvent, data: []const u8) void {
        const g: *Got = @ptrCast(@alignCast(ctx));
        g.n += 1;
        g.ev = ev.*;
        g.len = data.len;
        @memcpy(g.data[0..data.len], data);
    }
};

test "nvidia wire: an event GSP-RM posts, written as its header has it, reaches its handler field by field" {
    const b = try rmt.Booted.init();
    defer b.deinit();
    const c = try b.rm.newClient();
    const dev = try b.rm.newDevice(c);
    var got: Got = .{};
    try b.rm.newEvent(dev, 0xe7e0_0001, 7, &got, Got.on);
    // `rpc_post_event_v17_00`: hClient, hEvent, notifyIndex, data at 12,
    // info16 at 16, status at 20, eventDataSize at 24, bNotifyList at
    // 28, eventData from 29.
    var msg: [29 + 5]u8 = @splat(0);
    w32(&msg, 0, c);
    w32(&msg, 4, 0xe7e0_0001);
    w32(&msg, 8, 0x0400_0007);
    w32(&msg, 12, 0x0bad_cafe);
    w16(&msg, 16, 0x1234);
    w32(&msg, 20, 0x55);
    w32(&msg, 24, 5);
    msg[28] = 1;
    @memcpy(msg[29..], "hello");
    b.m().post(4099, 0, 0, &msg);
    _ = try b.rm.poll();
    try expectEqual(@as(u32, 1), got.n);
    try expectEqual(c, got.ev.h_client);
    try expectEqual(@as(u32, 0xe7e0_0001), got.ev.h_event);
    try expectEqual(@as(u32, 0x0400_0007), got.ev.notify_index);
    try expectEqual(@as(u32, 0x0bad_cafe), got.ev.data);
    try expectEqual(@as(u16, 0x1234), got.ev.info16);
    try expectEqual(@as(u32, 0x55), got.ev.status);
    try expectEqual(@as(u32, 5), got.ev.event_data_size);
    try expectEqual(@as(u8, 1), got.ev.notify_list);
    try std.testing.expectEqualStrings("hello", got.data[0..got.len]);
    try b.rm.freeAll();
    try t.clean(b.m());
}

test "nvidia wire: what lies between a structure's fields is sent as 0" {
    // A control's parameters with padding (after `notify_state`, after
    // `info16`), dirtied first: scrubbed where they lie before they go.
    var sn: rm.SetNotificationParams = undefined;
    @memset(std.mem.asBytes(&sn), 0xee);
    sn = .{ .event = 1, .action = 2, .notify_state = 3, .info32 = 4, .info16 = 5 };
    @memset(std.mem.asBytes(&sn)[9..12], 0xee);
    @memset(std.mem.asBytes(&sn)[18..20], 0xee);
    gsp.scrub(&sn);
    try same("scrubbed", &.{ 1, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0, 4, 0, 0, 0, 5, 0, 0, 0 }, std.mem.asBytes(&sn));
    // Nested structures and arrays of them too (`GspSystemInfo`'s bus
    // information, 9 bytes in 10).
    var bi: [2]gsp.BusInfo = undefined;
    @memset(std.mem.asBytes(&bi), 0xee);
    bi[0] = .{ .device_id = 0x0201, .vendor_id = 0x0403, .subdevice_id = 0x0605, .subvendor_id = 0x0807, .revision_id = 9 };
    bi[1] = bi[0];
    @memset(std.mem.asBytes(&bi)[9..10], 0xee);
    try same("wire of an array", &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 0 }, &gsp.wire(bi));
}
