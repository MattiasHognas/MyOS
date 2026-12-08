//! Root of the native host test binary (`zig build test-host`).

const std = @import("std");

// Import every test file from this root. Zig discovers their test declarations.
test {
    std.testing.refAllDecls(@import("vfs_test.zig"));
    std.testing.refAllDecls(@import("mountpoints_test.zig"));
    std.testing.refAllDecls(@import("symbols_test.zig"));
    std.testing.refAllDecls(@import("log_format_test.zig"));
    std.testing.refAllDecls(@import("user_range_test.zig"));
    std.testing.refAllDecls(@import("elf_image_test.zig"));
    std.testing.refAllDecls(@import("elf_reloc_test.zig"));
    std.testing.refAllDecls(@import("abi_test.zig"));
    std.testing.refAllDecls(@import("sysret_test.zig"));
    std.testing.refAllDecls(@import("fpu_test.zig"));
    std.testing.refAllDecls(@import("page_bitmap_test.zig"));
    std.testing.refAllDecls(@import("raw_spinlock_test.zig"));
    std.testing.refAllDecls(@import("lock_order_test.zig"));
    std.testing.refAllDecls(@import("startup_stack_test.zig"));
    std.testing.refAllDecls(@import("sh_words_test.zig"));
    std.testing.refAllDecls(@import("net_text_test.zig"));
    std.testing.refAllDecls(@import("dns_text_test.zig"));
    std.testing.refAllDecls(@import("env_file_test.zig"));
    std.testing.refAllDecls(@import("vm_regions_test.zig"));
    std.testing.refAllDecls(@import("tar_test.zig"));
    std.testing.refAllDecls(@import("untar_test.zig"));
    std.testing.refAllDecls(@import("deb_test.zig"));
    std.testing.refAllDecls(@import("http_get_test.zig"));
    std.testing.refAllDecls(@import("ramfs_test.zig"));
    std.testing.refAllDecls(@import("devices_test.zig"));
    std.testing.refAllDecls(@import("procfs_test.zig"));
    std.testing.refAllDecls(@import("tty_test.zig"));
    std.testing.refAllDecls(@import("signal_frame_test.zig"));
    std.testing.refAllDecls(@import("ansi_test.zig"));
    std.testing.refAllDecls(@import("calendar_test.zig"));
    std.testing.refAllDecls(@import("cpuinfo_test.zig"));
    std.testing.refAllDecls(@import("timer_queue_test.zig"));
    std.testing.refAllDecls(@import("io_test.zig"));
    std.testing.refAllDecls(@import("random_core_test.zig"));
    std.testing.refAllDecls(@import("meltdown_rule_test.zig"));
    std.testing.refAllDecls(@import("tsc_sync_test.zig"));
    std.testing.refAllDecls(@import("net_test.zig"));
    std.testing.refAllDecls(@import("reassembly_test.zig"));
    std.testing.refAllDecls(@import("tcp_test.zig"));
    std.testing.refAllDecls(@import("tcp_script_test.zig"));
    std.testing.refAllDecls(@import("tcp_wire_test.zig"));
    std.testing.refAllDecls(@import("netgrant_test.zig"));
    std.testing.refAllDecls(@import("rtnetlink_test.zig"));
    std.testing.refAllDecls(@import("viewids_test.zig"));
    std.testing.refAllDecls(@import("viewmoves_test.zig"));
    std.testing.refAllDecls(@import("block_test.zig"));
    std.testing.refAllDecls(@import("gpt_test.zig"));
    std.testing.refAllDecls(@import("nvme_test.zig"));
    std.testing.refAllDecls(@import("fat32_test.zig"));
    std.testing.refAllDecls(@import("fat32_write_test.zig"));
    std.testing.refAllDecls(@import("erofs_test.zig"));
    std.testing.refAllDecls(@import("lz4_test.zig"));
    std.testing.refAllDecls(@import("erofs_z_test.zig"));
    std.testing.refAllDecls(@import("myfs_test.zig"));
    std.testing.refAllDecls(@import("myfs_damage_test.zig"));
    std.testing.refAllDecls(@import("overlay_test.zig"));
    std.testing.refAllDecls(@import("pagecache_test.zig"));
    std.testing.refAllDecls(@import("names_test.zig"));
    std.testing.refAllDecls(@import("walk_test.zig"));
    std.testing.refAllDecls(@import("crash_replay_test.zig"));
    std.testing.refAllDecls(@import("persist_plan_test.zig"));
}
