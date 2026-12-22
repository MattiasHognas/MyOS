const std = @import("std");

pub fn build(b: *std.Build) void {
    const test_filters = b.option(
        []const []const u8,
        "test-filter",
        "Run only tests matching these filters",
    ) orelse &.{};
    const Feature = std.Target.x86.Feature;
    var sub = std.Target.Cpu.Feature.Set.empty;
    var add = std.Target.Cpu.Feature.Set.empty;
    inline for (.{ Feature.mmx, Feature.sse, Feature.sse2, Feature.avx, Feature.avx2 }) |f|
        sub.addFeature(@backingInt(f));
    add.addFeature(@backingInt(Feature.soft_float));

    const target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .freestanding,
        .abi = .none,
        .cpu_features_sub = sub,
        .cpu_features_add = add,
    });

    // User programs use SSE2, like every x86-64 program built for Linux; the
    // kernel saves and restores their registers (src/arch/x86_64/fpu.zig).
    const user_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .freestanding,
        .abi = .none,
    });
    const optimize = b.standardOptimizeOption(.{});

    const kopts: KernelOptions = .{
        .log_level = b.option(
            std.log.Level,
            "log-level",
            "Kernel log level: err, warn, info or debug (default: debug in Debug builds, info otherwise)",
        ) orelse if (optimize == .debug) .debug else .info,
        .assertions = b.option(
            bool,
            "assertions",
            "Enable kernel subsystem assertions (default: true)",
        ) orelse true,
        .alloc_debug = b.option(
            bool,
            "alloc-debug",
            "Log every kernel heap allocation and free (default: false)",
        ) orelse false,
        .allow_meltdown = b.option(
            bool,
            "allow-meltdown",
            "Boot on CPUs affected by Meltdown, where user programs can read kernel memory, instead of refusing (default: false)",
        ) orelse false,
        .poison = b.option(
            bool,
            "poison",
            "Fill freed heap memory and freed pages with a pattern, and check it on reuse (default: true in Debug builds, false otherwise; always on in the test kernel)",
        ) orelse (optimize == .debug),
        .stack_usage = b.option(
            bool,
            "stack-usage",
            "Measure how much of each kernel stack is used (default: true in Debug builds, false otherwise; always on in the test kernel)",
        ) orelse (optimize == .debug),
        .bench = b.option(
            bool,
            "bench",
            "Build the test kernel as a release kernel is built, without the poisoning and stack measuring it otherwise always has: for tools/bench, so that MyOS is measured as it ships (default: false)",
        ) orelse false,
        .stack_probe = b.option(
            bool,
            "stack-probe",
            "Build the test kernel with every function measuring how deep its kernel stack is, and report the deepest paths per system call at the end of a run (src/kernel/stack_probe.zig; slow: for finding deep paths, default: false)",
        ) orelse false,
        .version = b.option(
            []const u8,
            "version",
            "Version shown in the boot banner; set by release builds (default: dev)",
        ) orelse "dev",
    };

    // Compare the tools with tools.versions: an error in CI, a warning
    // elsewhere. Every build checks Zig itself; the steps that run QEMU or
    // kcov check those too (below).
    const check_zig = b.addSystemCommand(&.{ "bash", "scripts/check-tools.sh", "zig" });
    b.getInstallStep().dependOn(&check_zig.step);

    const kernel = kernelArtifact(b, "kernel.elf", target, optimize, false, kopts);
    b.installArtifact(kernel);
    // Syscall numbers and error values, shared by the kernel and user programs.
    const abi = b.createModule(.{
        .root_source_file = b.path("src/abi/linux.zig"),
        .target = user_target,
        .optimize = optimize,
    });

    // MyOS's own programs: ordinary Linux programs, built with the Zig
    // standard library for x86_64-linux, packaged as /usr/bin/<name>.
    const linux_target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .none });
    // Built optimized with the safety checks on even in a Debug build, and
    // without symbols: a Debug build of a standard-library program is
    // 11 MB, and the image holds them all in memory.
    const app_optimize: std.builtin.OptimizeMode = if (optimize == .debug) .ReleaseSafe else optimize;
    const util = b.createModule(.{
        .root_source_file = b.path("app/util.zig"),
        .target = linux_target,
        .optimize = app_optimize,
    });
    const sh_words = b.createModule(.{
        .root_source_file = b.path("app/sh_words.zig"),
        .target = linux_target,
        .optimize = app_optimize,
    });
    const net_text = b.createModule(.{
        .root_source_file = b.path("app/net_text.zig"),
        .target = linux_target,
        .optimize = app_optimize,
    });
    const dns_text = b.createModule(.{
        .root_source_file = b.path("app/dns_text.zig"),
        .target = linux_target,
        .optimize = app_optimize,
    });
    const env_file = b.createModule(.{
        .root_source_file = b.path("app/env_file.zig"),
        .target = linux_target,
        .optimize = app_optimize,
    });
    // The password hashes and account files `login` reads; tested on the
    // host.
    const pwhash = b.createModule(.{
        .root_source_file = b.path("app/pwhash.zig"),
        .target = linux_target,
        .optimize = app_optimize,
    });
    // The tar unpacker of `seed` (app/bin/seed.zig), tested on the host.
    const untar = b.createModule(.{
        .root_source_file = b.path("app/untar.zig"),
        .target = linux_target,
        .optimize = app_optimize,
    });
    // What `userland` (app/bin/userland.zig) reads Debian's packages with,
    // and fetches them with; tested on the host.
    const deb = b.createModule(.{
        .root_source_file = b.path("app/deb.zig"),
        .target = linux_target,
        .optimize = app_optimize,
    });
    const http_get = b.createModule(.{
        .root_source_file = b.path("app/http_get.zig"),
        .target = linux_target,
        .optimize = app_optimize,
    });
    // The profiles a person writes, and the table the kernel takes, which
    // `profiles` (app/bin/profiles.zig) reads and makes; tested on the host.
    const profile_table = b.createModule(.{
        .root_source_file = b.path("src/kernel/profile_table.zig"),
        .target = linux_target,
        .optimize = app_optimize,
    });
    const profile_text = b.createModule(.{
        .root_source_file = b.path("app/profile_text.zig"),
        .target = linux_target,
        .optimize = app_optimize,
    });
    profile_text.addImport("profile_table", profile_table);
    // The account files read and written in a system's `etc`: by `login`,
    // `seed` and `userland`.
    const accounts = b.createModule(.{
        .root_source_file = b.path("app/accounts.zig"),
        .target = linux_target,
        .optimize = app_optimize,
    });
    accounts.addImport("util", util);
    accounts.addImport("pwhash", pwhash);
    http_get.addImport("util", util);
    http_get.addImport("net_text", net_text);
    // What `firmware` (app/bin/firmware.zig) reads its table with and
    // fetches by; tested on the host.
    const firmware = b.createModule(.{
        .root_source_file = b.path("app/firmware.zig"),
        .target = linux_target,
        .optimize = app_optimize,
    });
    firmware.addImport("http_get", http_get);
    // What `desktop` (app/bin/desktop.zig) reads its list with and works
    // out; tested on the host.
    const desktop = b.createModule(.{
        .root_source_file = b.path("app/desktop.zig"),
        .target = linux_target,
        .optimize = app_optimize,
    });
    util.addImport("dns_text", dns_text);
    inline for (.{
        "sh",       "init",  "echo",     "cat",     "ls",     "pwd",      "mkdir", "rmdir",
        "rm",       "clear", "true",     "false",   "sleep",  "env",      "kill",  "ps",
        "wc",       "head",  "nc",       "ping",    "reboot", "poweroff", "seed",  "userland",
        "profiles", "login", "firmware", "desktop",
    }) |name| {
        const exe = b.addExecutable(.{
            .name = "bin-" ++ name,
            .root_module = b.createModule(.{
                .root_source_file = b.path("app/bin/" ++ name ++ ".zig"),
                .target = linux_target,
                .optimize = app_optimize,
                .strip = true,
            }),
        });
        exe.root_module.addImport("util", util);
        exe.root_module.addImport("sh_words", sh_words);
        exe.root_module.addImport("net_text", net_text);
        exe.root_module.addImport("dns_text", dns_text);
        exe.root_module.addImport("env_file", env_file);
        exe.root_module.addImport("pwhash", pwhash);
        exe.root_module.addImport("untar", untar);
        exe.root_module.addImport("accounts", accounts);
        exe.root_module.addImport("deb", deb);
        exe.root_module.addImport("http_get", http_get);
        exe.root_module.addImport("firmware", firmware);
        exe.root_module.addImport("desktop", desktop);
        exe.root_module.addImport("profile_text", profile_text);
        exe.root_module.addImport("profile_table", profile_table);
        // The list of the packages `userland install debian` fetches.
        if (comptime std.mem.eql(u8, name, "userland")) exe.root_module.addAnonymousImport("debian_list", .{ .root_source_file = b.path("app/userlands/debian.list") });
        // The table of the firmware `firmware fetch` brings.
        if (comptime std.mem.eql(u8, name, "firmware")) exe.root_module.addAnonymousImport("firmware_list", .{ .root_source_file = b.path("app/firmware.list") });
        // The list of what `desktop install niri` brings.
        if (comptime std.mem.eql(u8, name, "desktop")) exe.root_module.addAnonymousImport("niri_list", .{ .root_source_file = b.path("app/desktops/niri.list") });
        b.installArtifact(exe); // scripts/build.sh puts zig-out/bin/bin-<name> at /usr/bin/<name>
    }
    // `myos-install` (app/bin/myos-install.zig): MyOS onto a disk, with
    // the kernel's own GPT, EROFS and myfs code and the host tools' FAT32
    // and myfs makers, built for MyOS as the tools are for the host.
    {
        const mod = struct {
            fn of(bb: *std.Build, path: []const u8, t: std.Build.ResolvedTarget, o: std.builtin.OptimizeMode) *std.Build.Module {
                return bb.createModule(.{ .root_source_file = bb.path(path), .target = t, .optimize = o });
            }
        };
        const app_block = mod.of(b, "src/kernel/block/core.zig", linux_target, app_optimize);
        const app_myfs = mod.of(b, "src/kernel/fs/myfs/core.zig", linux_target, app_optimize);
        app_myfs.addImport("block", app_block);
        const app_fat32 = mod.of(b, "src/kernel/fs/fat32.zig", linux_target, app_optimize);
        const app_mkfat = mod.of(b, "tools/mkfat/image.zig", linux_target, app_optimize);
        app_mkfat.addImport("block", app_block);
        app_mkfat.addImport("fat32", app_fat32);
        const app_mkfs_myfs = mod.of(b, "tools/mkfs-myfs/image.zig", linux_target, app_optimize);
        app_mkfs_myfs.addImport("block", app_block);
        app_mkfs_myfs.addImport("myfs", app_myfs);
        const app_image_file = mod.of(b, "tools/mkfs-myfs/file.zig", linux_target, app_optimize);
        app_image_file.addImport("block", app_block);
        const disk_layout = mod.of(b, "app/disk_layout.zig", linux_target, app_optimize);
        disk_layout.addImport("block", app_block);
        const exe = b.addExecutable(.{
            .name = "bin-myos-install",
            .root_module = b.createModule(.{
                .root_source_file = b.path("app/bin/myos-install.zig"),
                .target = linux_target,
                .optimize = app_optimize,
                .strip = true,
            }),
        });
        exe.root_module.addImport("util", util);
        exe.root_module.addImport("block", app_block);
        exe.root_module.addImport("myfs", app_myfs);
        exe.root_module.addImport("mkfat", app_mkfat);
        exe.root_module.addImport("mkfs_myfs", app_mkfs_myfs);
        exe.root_module.addImport("image_file", app_image_file);
        exe.root_module.addImport("disk_layout", disk_layout);
        exe.root_module.addImport("pwhash", pwhash);
        exe.root_module.addImport("accounts", accounts);
        exe.root_module.addImport("erofs", mod.of(b, "src/kernel/fs/erofs.zig", linux_target, app_optimize));
        b.installArtifact(exe);
    }
    // The benchmark of tools/bench, as /usr/bin/bench: always optimized,
    // since its numbers are compared with Linux's.
    const bench_exe = b.addExecutable(.{
        .name = "bin-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/bench/bench.zig"),
            .target = linux_target,
            .optimize = .ReleaseFast,
            .strip = true,
        }),
    });
    b.installArtifact(bench_exe);
    // The drivers that run as processes, packaged into the initrd as
    // /usr/lib/myos/drivers/<name> (`scripts/build.sh`): optimized with
    // their safety checks on whatever the build is, as a driver that
    // trips one is only started again.
    b.installArtifact(userProgram(b, "driver-e1000e", "src/drivers/e1000e_main.zig", 0x40_0000, user_target, .ReleaseSafe));
    b.installArtifact(userProgram(b, "driver-virtio_net", "src/drivers/virtio_net_main.zig", 0x40_0000, user_target, .ReleaseSafe));
    b.installArtifact(userProgram(b, "driver-virtio_input", "src/drivers/virtio_input_main.zig", 0x40_0000, user_target, .ReleaseSafe));
    b.installArtifact(userProgram(b, "driver-xhci", "src/drivers/xhci_main.zig", 0x40_0000, user_target, .ReleaseSafe));
    b.installArtifact(userProgram(b, "driver-virtio_gpu", "src/drivers/virtio_gpu_main.zig", 0x40_0000, user_target, .ReleaseSafe));
    // The RTL8922AE's, which the kernel does not start: run by hand.
    b.installArtifact(userProgram(b, "driver-rtw89", "src/drivers/rtw89_main.zig", 0x40_0000, user_target, .ReleaseSafe));
    // The NVIDIA GB20x's, which the kernel does not start either.
    {
        const exe = userProgram(b, "driver-nvidia", "src/drivers/nvidia_main.zig", 0x40_0000, user_target, .ReleaseSafe);
        // Its display reads EDIDs with the kernel's parser.
        exe.root_module.addImport("drm_edid", b.createModule(.{
            .root_source_file = b.path("src/kernel/drm/edid.zig"),
            .target = user_target,
            .optimize = .ReleaseSafe,
        }));
        b.installArtifact(exe);
    }
    // NVMe's, as it ships, and for the tests with the test kernel's
    // faults (`/test/nvmedrv`, which the test kernel starts instead).
    inline for (.{ .{ "driver-nvme", false }, .{ "test-nvmedrv", true } }) |v| {
        const exe = userProgram(b, v[0], "src/drivers/nvme_main.zig", 0x40_0000, user_target, .ReleaseSafe);
        const nvme_options = b.addOptions();
        nvme_options.addOption(bool, "faults", v[1]);
        exe.root_module.addOptions("nvme_options", nvme_options);
        b.installArtifact(exe);
    }
    // User-mode test programs, packaged into the test initrd as /test/<name>.
    const user_lib = b.createModule(.{
        .root_source_file = b.path("tests/user/lib.zig"),
        .target = user_target,
        .optimize = optimize,
    });
    user_lib.addImport("abi", abi);
    var hello_program: ?*std.Build.Step.Compile = null;
    inline for (.{
        "syscalls",   "kernel_read", "privileged",   "write_text",     "user_pointers",
        "entry_regs", "umip",        "div_zero",     "invalid_opcode", "syscall_abi",
        "preempt",    "gs_base",     "fpu",          "fpu_clean",      "fuzz",
        "bad_return", "single_step", "recurse",      "open_count",     "run_many",
        "getchar",    "zero_pages",  "linux_abi",    "vm",             "threads",
        "pipes",      "files",       "tmp",          "terminal",       "signals",
        "epoll",      "fsgsbase",    "fork",         "exec",           "clock",
        "jobs",       "errors",      "sigqueue",     "flock",          "hugepages",
        "rseq",       "memfd",       "fifo",         "inotify",        "robust",
        "view",       "rights",      "ids",          "sockets",        "hello",
        "netgrant",   "unix",        "fat",          "messages",       "dns",
        "timeouts",   "dotnetdiag",  "readiness",    "wakeups",        "sockopts",
        "erofs",      "myfs",        "myfs_persist", "fatwrite",       "reuseport",
        "linger",     "vmrace",      "abstract",     "viewids",        "filemap",
        "netlink",    "iostress",    "mapreclaim",   "noecho",         "pty",
        "compat_abi", "itimer",      "moves",        "inodes",         "devnodes",
        "procmount",  "dirobj",      "creds",        "peercreds",      "caps",
        "select",     "setid",       "subreaper",    "pidfd",          "timerfd",
        "shm",        "evdev",       "perms",        "drm",            "viewmounts",
        "drm_atomic", "protect",     "binds",        "paths",          "threadfs",
        "opath",      "pivots",      "fsize",        "cputime",        "devshm",
        "profiles",   "hrtimer",     "pdeathsig",    "uevent",         "seqpacket",
        "posixtimer", "drm_prime",   "utimes",       "pcidev",         "drm_virtio",
        "revoke",     "nl80211",     "packet",       "wifi_join",      "wifi_ap",
        "drm_virgl",  "login",       "blockdrv",     "clock_watch",    "nodedrv",
        "nodeuse",    "drmdrv",      "drmuse",       "wifi_radio",
    }) |name| {
        @setEvalBranchQuota(4000);
        const exe = userProgram(b, "test-" ++ name, "tests/user/" ++ name ++ ".zig", 0x40_0000, user_target, optimize);
        exe.root_module.addImport("lib", user_lib);
        exe.root_module.addImport("abi", abi);
        // What the "persist" scenario writes and promises, shared with
        // `tools/crash-replay`.
        if (comptime std.mem.eql(u8, name, "myfs_persist")) exe.root_module.addImport("myfs_persist", b.createModule(.{
            .root_source_file = b.path("tests/kernel/myfs_persist.zig"),
            .target = user_target,
            .optimize = optimize,
        }));
        b.installArtifact(exe); // scripts/build.sh --package-test picks them up from zig-out/bin
        // A program for the test disk's EROFS volume to hold, which
        // `/test/erofs` runs from it.
        if (comptime std.mem.eql(u8, name, "hello")) hello_program = exe;
        // The table of profiles, as the loader makes it.
        if (comptime std.mem.eql(u8, name, "profiles")) exe.root_module.addImport("profile_table", b.createModule(.{
            .root_source_file = b.path("src/kernel/profile_table.zig"),
            .target = user_target,
            .optimize = optimize,
        }));
        // The Wi-Fi library: the test joins with its SAE and 4-way
        // handshake, and the access point (`/test/wifi_ap`) answers with them.
        if (comptime std.mem.startsWith(u8, name, "wifi_")) exe.root_module.addImport("wifi", b.createModule(.{
            .root_source_file = b.path("src/net/wifi/wifi.zig"),
            .target = user_target,
            .optimize = optimize,
        }));
        // A driver that runs as a process: the driver interface, with
        // system calls behind it, and the device's calls.
        if (comptime std.mem.eql(u8, name, "pcidev") or std.mem.eql(u8, name, "blockdrv") or std.mem.startsWith(u8, name, "node") or std.mem.eql(u8, name, "drmdrv") or std.mem.eql(u8, name, "drmuse") or std.mem.eql(u8, name, "wifi_radio")) exe.root_module.addImport("driver_proc", b.createModule(.{
            .root_source_file = b.path("src/drivers/driver_proc.zig"),
            .target = user_target,
            .optimize = optimize,
        }));
        // The DRM uAPI the kernel has, its structures and numbers.
        if (comptime std.mem.startsWith(u8, name, "drm") or std.mem.eql(u8, name, "revoke") or std.mem.eql(u8, name, "profiles")) exe.root_module.addImport("drm_uapi", b.createModule(.{
            .root_source_file = b.path("src/kernel/drm/uapi.zig"),
            .target = user_target,
            .optimize = optimize,
        }));
    }

    // Generate API documentation. Autodoc uses `<artifact name>.zig` (or the
    // first file it sees) as the module root, so the docs come from a copy of
    // the kernel named "main" to make src/main.zig the entry page. Only built
    // by `zig build docs`.
    const docs_kernel = kernelArtifact(b, "main", target, optimize, false, kopts);
    const install_docs = b.addInstallDirectory(.{
        .source_dir = docs_kernel.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });

    const docs_step = b.step(
        "docs",
        "Generate kernel API documentation",
    );

    docs_step.dependOn(&install_docs.step);

    // The test kernel follows -Doptimize so CI can run the QEMU tests against
    // both debug and optimized builds.
    const test_kernel = kernelArtifact(b, "kernel-test.elf", target, optimize, true, kopts);
    // Both consumers must share one module instance.
    const qemu_exit = b.createModule(.{
        .root_source_file = b.path("tests/support/qemu_exit.zig"),
        .target = target,
        .optimize = optimize,
    });
    const kernel_tests = b.createModule(.{
        .root_source_file = b.path("tests/kernel/main.zig"),
        .target = target,
        .optimize = optimize,
        .error_tracing = false, // as the kernel (`kernelArtifact`)
    });
    kernel_tests.addImport("qemu_exit", qemu_exit);
    test_kernel.root_module.addImport("kernel_tests", kernel_tests);
    test_kernel.root_module.addImport("qemu_exit", qemu_exit);

    // With `-Dstack-probe`, what is installed is the same kernel instrumented
    // (`probeKernel`).
    const shipped_test_kernel = if (kopts.stack_probe) probeKernel(b, test_kernel, target, optimize) else test_kernel;
    const install_test_kernel = b.addInstallArtifact(shipped_test_kernel, .{});
    const test_kernel_step = b.step("test-kernel", "Compile the QEMU test kernel");
    test_kernel_step.dependOn(&install_test_kernel.step);

    const host_tests = hostTests(b, test_filters, false);
    const run_host_tests = b.addRunArtifact(host_tests);
    const host_step = b.step("test-host", "Run native unit tests with fakes");
    host_step.dependOn(&run_host_tests.step);

    // For the editor's "Debug Test": install the host tests where the VS Code
    // Zig extension looks for them (zig.debugTestArgs in .vscode/settings.json).
    // LLVM build, since debuggers read its debug info best (shared with coverage).
    const llvm_host_tests = hostTests(b, test_filters, true);
    const install_debug_tests = b.addInstallArtifact(llvm_host_tests, .{ .dest_sub_path = "debug-unit-tests" });
    const debug_tests_step = b.step("debug-test-host", "Build the host tests for a debugger (zig-out/bin/debug-unit-tests)");
    debug_tests_step.dependOn(&install_debug_tests.step);

    // Coverage-guided fuzzing of the host tests that call `std.testing.fuzz`:
    // `zig build fuzz-host --fuzz` (docs/testing.md). The instrumentation
    // needs the LLVM backend, so it runs the LLVM build of the tests.
    const run_fuzz_tests = b.addRunArtifact(llvm_host_tests);
    const fuzz_step = b.step("fuzz-host", "Run the host tests for fuzzing: add --fuzz, or --fuzz=<iterations>");
    fuzz_step.dependOn(&run_fuzz_tests.step);

    // Host-code coverage with kcov (scripts/coverage.sh explains how to install
    // it if it is missing). Report: zig-out/coverage/index.html
    const check_kcov = b.addSystemCommand(&.{ "bash", "scripts/check-tools.sh", "zig", "kcov" });
    const run_coverage = b.addSystemCommand(&.{"bash"});
    run_coverage.step.dependOn(&check_kcov.step);
    run_coverage.addFileArg(b.path("scripts/coverage.sh")); // tracked: edits re-run coverage
    run_coverage.addDirectoryArg(b.path("src"));
    const coverage_dir = run_coverage.addOutputDirectoryArg("coverage");
    // kcov can't read the debug info of Zig's own x86 backend (it reports 0
    // lines), so coverage uses a separate LLVM build of the host tests.
    run_coverage.addArtifactArg(llvm_host_tests);
    const install_coverage = b.addInstallDirectory(.{
        .source_dir = coverage_dir,
        .install_dir = .prefix,
        .install_subdir = "coverage",
    });
    const coverage_step = b.step("coverage", "Run host tests under kcov and write zig-out/coverage");
    coverage_step.dependOn(&install_coverage.step);

    // The programs below run on the host (they make the test disk and
    // check what the QEMU tests leave), built for this machine's OS and
    // architecture but any x86-64 CPU, not this one's features: CI builds
    // them in one job and runs them in others, on whatever CPU those get.
    const tool_target = b.resolveTargetQuery(.{ .cpu_model = .baseline });

    // The host's end of the network tests (`tools/net-peer`): a program
    // for this machine, started by scripts/test-qemu.sh for each suite boot.
    const net_peer = b.addExecutable(.{
        .name = "net-peer",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/net-peer/main.zig"),
            .target = tool_target,
            .optimize = .ReleaseSafe,
        }),
    });
    b.installArtifact(net_peer);

    // The list `userland install debian` fetches by, made from the
    // archive's `Packages` index (`tools/userland-list`).
    const userland_list = b.addExecutable(.{
        .name = "userland-list",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/userland-list/main.zig"),
            .target = tool_target,
            .optimize = .ReleaseSafe,
        }),
    });
    b.installArtifact(userland_list);

    // A picture of the screen held to what libdrm's `modetest` shows
    // (`tools/screen-check`): the QEMU scenario `modetest`.
    const screen_check = b.addExecutable(.{
        .name = "screen-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/screen-check/main.zig"),
            .target = tool_target,
            .optimize = .ReleaseSafe,
        }),
    });
    b.installArtifact(screen_check);

    // A display of QEMU's resized from the host, as a VNC viewer's window
    // resized asks (`tools/vnc-resize`): the QEMU scenarios with virtio-gpu.
    const vnc_resize = b.addExecutable(.{
        .name = "vnc-resize",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/vnc-resize/main.zig"),
            .target = tool_target,
            .optimize = .ReleaseSafe,
        }),
    });
    b.installArtifact(vnc_resize);

    // The seed's packages as `.deb` files again (`tools/seed-debs`): what
    // the QEMU scenario `userland` serves in place of Debian's archive.
    const seed_debs = b.addExecutable(.{
        .name = "seed-debs",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/seed-debs/main.zig"),
            .target = tool_target,
            .optimize = .ReleaseSafe,
        }),
    });
    b.installArtifact(seed_debs);

    // Writes a GPT onto a disk image (`tools/mkgpt`), with the kernel's
    // own GPT code. It makes the QEMU tests' NVMe disk, below.
    const mkgpt = b.addExecutable(.{
        .name = "mkgpt",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/mkgpt/main.zig"),
            .target = tool_target,
            .optimize = .ReleaseSafe,
        }),
    });
    mkgpt.root_module.addImport("block", b.createModule(.{
        .root_source_file = b.path("src/kernel/block/core.zig"),
        .target = tool_target,
        .optimize = .ReleaseSafe,
    }));
    b.installArtifact(mkgpt);

    // Makes a FAT32 filesystem in a disk image or a partition of one, with
    // a tree of the host's files in it (`tools/mkfat`).
    const fat32_host = b.createModule(.{
        .root_source_file = b.path("src/kernel/fs/fat32.zig"),
        .target = tool_target,
        .optimize = .ReleaseSafe,
    });
    const mkfat = b.addExecutable(.{
        .name = "mkfat",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/mkfat/main.zig"),
            .target = tool_target,
            .optimize = .ReleaseSafe,
        }),
    });
    mkfat.root_module.addImport("block", mkgpt.root_module.import_table.get("block").?);
    mkfat.root_module.addImport("fat32", fat32_host);
    b.installArtifact(mkfat);
    // Make and check myfs volumes (`tools/mkfs-myfs`, `tools/fsck-myfs`),
    // with the kernel's own myfs code (`src/kernel/fs/myfs/`).
    const tool_block = b.createModule(.{
        .root_source_file = b.path("src/kernel/block/core.zig"),
        .target = tool_target,
        .optimize = .ReleaseSafe,
    });
    const tool_myfs = b.createModule(.{
        .root_source_file = b.path("src/kernel/fs/myfs/core.zig"),
        .target = tool_target,
        .optimize = .ReleaseSafe,
    });
    tool_myfs.addImport("block", tool_block);
    const image_file = b.createModule(.{
        .root_source_file = b.path("tools/mkfs-myfs/file.zig"),
        .target = tool_target,
        .optimize = .ReleaseSafe,
    });
    image_file.addImport("block", tool_block);
    var mkfs_myfs: ?*std.Build.Step.Compile = null;
    inline for (.{ .{ "mkfs-myfs", "tools/mkfs-myfs/main.zig" }, .{ "fsck-myfs", "tools/fsck-myfs/main.zig" } }) |t| {
        const exe = b.addExecutable(.{
            .name = t[0],
            .root_module = b.createModule(.{
                .root_source_file = b.path(t[1]),
                .target = tool_target,
                .optimize = .ReleaseSafe,
            }),
        });
        exe.root_module.addImport("block", tool_block);
        exe.root_module.addImport("myfs", tool_myfs);
        exe.root_module.addImport("image_file", image_file);
        b.installArtifact(exe);
        if (comptime std.mem.eql(u8, t[0], "mkfs-myfs")) mkfs_myfs = exe;
    }
    // Replays a recorded run's block writes at every crash point
    // (`tools/crash-replay`); scripts/test-qemu.sh runs it on the
    // "persist" scenario's record.
    const crash_replay = b.addExecutable(.{
        .name = "crash-replay",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/crash-replay/main.zig"),
            .target = tool_target,
            .optimize = .ReleaseSafe,
        }),
    });
    crash_replay.root_module.addImport("crash_record", b.createModule(.{
        .root_source_file = b.path("tests/kernel/crash_record.zig"),
        .target = tool_target,
        .optimize = .ReleaseSafe,
    }));
    // With `--myfs`, the myfs volume's record: checked with myfs's own
    // `fsck` and the promises of the "persist" program.
    crash_replay.root_module.addImport("block", tool_block);
    crash_replay.root_module.addImport("myfs", tool_myfs);
    crash_replay.root_module.addImport("myfs_persist", b.createModule(.{
        .root_source_file = b.path("tests/kernel/myfs_persist.zig"),
        .target = tool_target,
        .optimize = .ReleaseSafe,
    }));
    b.installArtifact(crash_replay);

    // Makes an uncompressed EROFS image of a tree of the host's, or one in
    // a partition of a disk image (`tools/mkerofs`), with the constants of
    // the kernel's own reader.
    const mkerofs = b.addExecutable(.{
        .name = "mkerofs",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/mkerofs/main.zig"),
            .target = tool_target,
            .optimize = .ReleaseSafe,
        }),
    });
    mkerofs.root_module.addImport("erofs", b.createModule(.{
        .root_source_file = b.path("src/kernel/fs/erofs.zig"),
        .target = tool_target,
        .optimize = .ReleaseSafe,
    }));
    b.installArtifact(mkerofs);

    // The QEMU tests' NVMe disk (scripts/test-qemu.sh copies it for each
    // boot): 96 MiB, sparse, with four partitions whose first and last
    // blocks are marked, which tests/kernel/main.zig reads back through
    // the block layer. The second (52 MiB) is then made a FAT32 volume
    // holding tests/fixtures/fat and a generated file of 300 KiB, which
    // the kernel tests mount (its first block becomes the boot sector;
    // its last is in a cluster no file uses, and keeps its mark). The
    // third (9 MiB) is made an EROFS volume holding tests/fixtures/erofs,
    // the same generated file and a program (at three paths); EROFS leaves its first 1024
    // bytes alone, and the image stops short of its last block, so both
    // keep their marks. The fourth (32 MiB, from 64 MiB to the end of the
    // usable blocks) is made a myfs volume holding tests/fixtures/myfs,
    // which the tests mount read-write and the "persist" scenario keeps
    // across a reboot: its first block becomes superblock 0, and its
    // last 7 blocks are past the volume's last 4096-byte block, so the
    // last keeps its mark.
    const make_gpt = b.addRunArtifact(mkgpt);
    make_gpt.addArgs(&.{ "--size", "96M", "--mark" });
    const gpt_disk = make_gpt.addOutputFileArg("nvme-gpt.img");
    make_gpt.addArgs(&.{ "one:2048:6143", "two:6144:112639", "three:112640:131038", "four:131072:196574" });
    const make_fat = b.addRunArtifact(mkfat);
    make_fat.addArg("--base");
    make_fat.addFileArg(gpt_disk);
    make_fat.addArgs(&.{ "--offset", "3145728", "--length", "54525952", "--label", "MYOS TEST", "--pattern", "data/pattern.bin:307200" });
    const fat_disk = make_fat.addOutputFileArg("nvme-fat.img");
    make_fat.addDirectoryArg(b.path("tests/fixtures/fat"));
    const make_disk = b.addRunArtifact(mkerofs);
    make_disk.addArg("--base");
    make_disk.addFileArg(fat_disk);
    make_disk.addArgs(&.{
        "--offset", "57671680",                  "--length",  "9420288",                 "--label", "MYOS TEST",
        "--mode",   "etc/secret:0600:1000:1000", "--pattern", "data/pattern.bin:307200",
    });
    // Compressed files, with LZ4, in both index forms: text, zeros (an
    // extent of about a megabyte a block), the pattern (that does not get
    // smaller: stored as it is), and a small text whose one extent is
    // inline.
    for ([_][]const u8{ "full", "compact" }) |form| {
        make_disk.addArgs(&.{
            "--text",     b.fmt("data/z/{s}/text.txt:1048576", .{form}),
            "--zeros",    b.fmt("data/z/{s}/zeros.bin:2097152", .{form}),
            "--pattern",  b.fmt("data/z/{s}/pattern.bin:307200", .{form}),
            "--text",     b.fmt("data/z/{s}/small.txt:3000", .{form}),
            "--compress", b.fmt("data/z/{s}:{s}", .{ form, form }),
        });
    }
    make_disk.addArg("--ztailpacking");
    make_disk.addArg("--add");
    make_disk.addPrefixedFileArg("bin/hello:", hello_program.?.getEmittedBin());
    // The same program where the system's `init` is (`init_path`) and at
    // Debian's place for it, for the "image" scenario, which lays another
    // over the second on the state.
    make_disk.addArg("--add");
    make_disk.addPrefixedFileArg("usr/lib/myos/init:", hello_program.?.getEmittedBin());
    make_disk.addArg("--add");
    make_disk.addPrefixedFileArg("usr/sbin/init:", hello_program.?.getEmittedBin());
    const erofs_disk = make_disk.addOutputFileArg("nvme-erofs.img");
    make_disk.addDirectoryArg(b.path("tests/fixtures/erofs"));
    const make_myfs = b.addRunArtifact(mkfs_myfs.?);
    make_myfs.addArg("--base");
    make_myfs.addFileArg(erofs_disk);
    // 131072 and 65503 blocks of 512 bytes; 2026-01-01 00:00 UTC.
    make_myfs.addArgs(&.{ "--offset", "67108864", "--length", "33537536", "--seed", "4", "--time", "1767225600", "--from" });
    make_myfs.addDirectoryArg(b.path("tests/fixtures/myfs"));
    const test_disk = make_myfs.addOutputFileArg("nvme-test.img");
    b.getInstallStep().dependOn(&b.addInstallFile(test_disk, "disk/nvme-test.img").step);

    // scripts/test-qemu.sh packages already installed binaries; it never calls zig build.
    const run_qemu = b.addSystemCommand(&.{ "bash", "scripts/test-qemu.sh" });
    const check_qemu_tools = b.addSystemCommand(&.{ "bash", "scripts/check-tools.sh", "zig", "limine", "qemu", "xorriso" });
    run_qemu.step.dependOn(&check_qemu_tools.step);
    run_qemu.step.dependOn(&install_test_kernel.step);
    run_qemu.step.dependOn(b.getInstallStep());
    const qemu_step = b.step("test-qemu", "Run real kernel tests under QEMU");
    qemu_step.dependOn(&run_qemu.step);

    // No kernel function may have a stack frame that could step over a kernel
    // stack's guard page. Checks the kernels as built, the ones that would
    // be installed, without installing them: so that `-Dbench` checks the
    // kernels built to be benchmarked without putting them in place of the
    // others.
    // The functions on the deepest paths are held to ceilings of their own,
    // measured in one build (`framesMode`).
    const run_frames = b.addSystemCommand(&.{ "bash", "scripts/check-frames.sh", "--ceilings" });
    run_frames.addFileArg(b.path("scripts/frame-ceilings.txt"));
    run_frames.addArgs(&.{ "--mode", framesMode(b, optimize, kopts) });
    run_frames.addArtifactArg(kernel);
    run_frames.addArtifactArg(shipped_test_kernel);
    const frames_step = b.step("check-frames", "Check the stack frame sizes of the kernel and the test kernel");
    frames_step.dependOn(&run_frames.step);

    // The normal kernel must call its syscall dispatcher directly; only the
    // test kernel has a replaceable handler. Checks the installed kernels.
    const run_dispatch = b.addSystemCommand(&.{ "bash", "scripts/check-dispatch.sh", "zig-out/bin/kernel.elf", "zig-out/bin/kernel-test.elf" });
    run_dispatch.step.dependOn(&install_test_kernel.step);
    run_dispatch.step.dependOn(b.getInstallStep());
    const dispatch_step = b.step("check-dispatch", "Check that the normal kernel has no replaceable syscall handler");
    dispatch_step.dependOn(&run_dispatch.step);

    // Model checks of the blocking protocols (docs/locking.md): the checker
    // in tools/modelcheck with its own tests, and the models in tests/models.
    // Optimized, since a check visits every state of a model.
    const modelcheck = b.createModule(.{
        .root_source_file = b.path("tools/modelcheck/modelcheck.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const modelcheck_tests = b.addTest(.{ .root_module = modelcheck, .filters = test_filters });
    const model_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/models/main.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
        .filters = test_filters,
    });
    model_tests.root_module.addImport("modelcheck", modelcheck);
    const run_modelcheck_tests = b.addRunArtifact(modelcheck_tests);
    const run_model_tests = b.addRunArtifact(model_tests);
    const models_step = b.step("check-models", "Model-check the kernel's blocking protocols");
    models_step.dependOn(&run_modelcheck_tests.step);
    models_step.dependOn(&run_model_tests.step);

    const all = b.step("test", "Run host tests, the model checks, the stack frame and syscall dispatch checks and QEMU kernel tests");
    all.dependOn(&run_host_tests.step);
    all.dependOn(&run_modelcheck_tests.step);
    all.dependOn(&run_model_tests.step);
    all.dependOn(&run_frames.step);
    all.dependOn(&run_dispatch.step);
    all.dependOn(&run_qemu.step);
}

/// The native host test binary, with the hardware-independent kernel modules
/// it tests. `use_llvm` selects the LLVM backend (needed by kcov).
fn hostTests(b: *std.Build, filters: []const []const u8, use_llvm: bool) *std.Build.Step.Compile {
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/host/main.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
        .filters = filters,
        .use_llvm = use_llvm,
    });
    inline for (.{
        .{ "vfs", "src/kernel/vfs.zig" },
        .{ "symbols", "src/kernel/debug/symbols.zig" },
        .{ "log_format", "src/kernel/debug/log_format.zig" },
        .{ "user_range", "src/kernel/user_range.zig" },
        .{ "elf_image", "src/kernel/elf_image.zig" },
        .{ "abi", "src/abi/linux.zig" },
        .{ "sysret", "src/arch/x86_64/sysret.zig" },
        .{ "fpu", "src/arch/x86_64/fpu.zig" },
        .{ "page_bitmap", "src/kernel/page_bitmap.zig" },
        .{ "heap_ahead", "src/kernel/heap_ahead.zig" },
        .{ "heap_free", "src/kernel/heap_free.zig" },
        .{ "raw_spinlock", "src/kernel/sync/raw_spinlock.zig" },
        .{ "lock_order", "src/kernel/sync/lock_order.zig" },
        .{ "pcidev_uapi", "src/drivers/pcidev_uapi.zig" },
        .{ "random_core", "src/kernel/random_core.zig" },
        .{ "meltdown_rule", "src/arch/x86_64/meltdown_rule.zig" },
        .{ "tsc_sync", "src/kernel/tsc_sync.zig" },
        .{ "tsc_trust", "src/kernel/tsc_trust.zig" },
        .{ "ap_start", "src/arch/x86_64/ap_start.zig" },
        .{ "timer_queue", "src/kernel/sync/timer_queue.zig" },
        .{ "io_core", "src/kernel/io_core.zig" },
        .{ "startup_stack", "src/kernel/startup_stack.zig" },
        .{ "profile_sort", "src/kernel/profile_sort.zig" },
        .{ "cputime", "src/kernel/cputime.zig" },
        .{ "sh_words", "app/sh_words.zig" },
        .{ "net_text", "app/net_text.zig" },
        .{ "dns_text", "app/dns_text.zig" },
        .{ "env_file", "app/env_file.zig" },
        .{ "pwhash", "app/pwhash.zig" },
        .{ "profile_text", "app/profile_text.zig" },
        .{ "profile_table", "src/kernel/profile_table.zig" },
        .{ "untar", "app/untar.zig" },
        .{ "deb", "app/deb.zig" },
        .{ "http_get", "app/http_get.zig" },
        .{ "firmware", "app/firmware.zig" },
        .{ "desktop", "app/desktop.zig" },
        .{ "pci_sysfs", "src/kernel/pci_sysfs.zig" },
        .{ "userland_list", "tools/userland-list/list.zig" },
        .{ "screen_check", "tools/screen-check/screen.zig" },
        .{ "screen_desktop", "tools/screen-check/desktop.zig" },
        .{ "seed_debs", "tools/seed-debs/debs.zig" },
        .{ "net_peer_served", "tools/net-peer/served.zig" },
        .{ "util", "app/util.zig" },
        .{ "disk_layout", "app/disk_layout.zig" },
        .{ "vm_regions", "src/kernel/vm_regions.zig" },
        .{ "tar", "src/kernel/fs/tar.zig" },
        .{ "name_hash", "src/kernel/name_hash.zig" },
        .{ "ramfs", "src/kernel/fs/ramfs.zig" },
        .{ "devices", "src/kernel/devices.zig" },
        .{ "procfs_core", "src/kernel/procfs_core.zig" },
        .{ "tty_core", "src/kernel/tty_core.zig" },
        .{ "signal_frame", "src/kernel/signal_frame.zig" },
        .{ "ansi_core", "src/kernel/ansi_core.zig" },
        .{ "calendar", "src/kernel/calendar.zig" },
        .{ "cpuinfo", "src/kernel/cpuinfo.zig" },
        .{ "net_packet", "src/kernel/net/packet.zig" },
        .{ "tcp_scripts", "tests/tcp-scripts/scripts.zig" },
        .{ "netgrant", "src/kernel/netgrant.zig" },
        .{ "rtnetlink", "src/kernel/net/rtnetlink.zig" },
        .{ "bpf", "src/kernel/bpf.zig" },
        .{ "uevent_core", "src/kernel/uevent_core.zig" },
        .{ "viewids", "src/kernel/viewids.zig" },
        .{ "tmpfs_options", "src/kernel/fs/tmpfs_options.zig" },
        .{ "cred", "src/kernel/cred.zig" },
        .{ "scm_creds", "src/kernel/scm_creds.zig" },
        .{ "block", "src/kernel/block/core.zig" },
        .{ "pagecache", "src/kernel/pagecache_core.zig" },
        .{ "nvme_cmd", "src/drivers/nvme_cmd.zig" },
        .{ "vtd_core", "src/drivers/vtd_core.zig" },
        .{ "amdvi_core", "src/drivers/amdvi_core.zig" },
        .{ "iova", "src/drivers/iova.zig" },
        .{ "pcblock_core", "src/kernel/pcblock_core.zig" },
        .{ "iommu_table", "src/drivers/iommu_table.zig" },
        .{ "mkgpt", "tools/mkgpt/image.zig" },
        .{ "fat32", "src/kernel/fs/fat32.zig" },
        .{ "mkfat", "tools/mkfat/image.zig" },
        .{ "myfs", "src/kernel/fs/myfs/core.zig" },
        .{ "mkfs_myfs", "tools/mkfs-myfs/image.zig" },
        .{ "fsck_myfs", "tools/fsck-myfs/main.zig" },
        .{ "image_file", "tools/mkfs-myfs/file.zig" },
        .{ "crash_replay", "tools/crash-replay/replay.zig" },
        .{ "crash_record", "tests/kernel/crash_record.zig" },
        .{ "myfs_persist", "tests/kernel/myfs_persist.zig" },
        .{ "erofs", "src/kernel/fs/erofs.zig" },
        .{ "mkerofs", "tools/mkerofs/image.zig" },
        .{ "lz4_fixtures", "tests/fixtures/lz4/fixtures.zig" },
        .{ "pat_core", "src/arch/x86_64/pat_core.zig" },
        .{ "evdev_core", "src/kernel/input/evdev_core.zig" },
        .{ "console_keys", "src/kernel/input/console_keys.zig" },
        .{ "hid", "src/drivers/hid.zig" },
        .{ "drm_kms", "src/kernel/drm/kms.zig" },
        .{ "drm_fence", "src/kernel/drm/fence.zig" },
        .{ "gpu_account", "src/kernel/drm/gpu_account.zig" },
        .{ "gpu_watch", "src/kernel/gpu_watch.zig" },
        .{ "virtio_gpu_cmd", "src/drivers/virtio_gpu_cmd.zig" },
        .{ "wifi", "src/net/wifi/wifi.zig" },
        .{ "nl80211", "src/kernel/net/nl80211.zig" },
        .{ "station", "src/kernel/net/station.zig" },
        .{ "rtw89", "src/drivers/rtw89_driver.zig" },
        .{ "nvidia", "src/drivers/nvidia_driver.zig" },
    }) |m| {
        tests.root_module.addImport(m[0], b.createModule(.{
            .root_source_file = b.path(m[1]),
            .target = b.graph.host,
            .optimize = .Debug,
        }));
    }
    // The list `userland` carries and the pinned seed's packages, which
    // the tests hold against each other.
    tests.root_module.addAnonymousImport("debian_list", .{ .root_source_file = b.path("app/userlands/debian.list") });
    // And the firmware table `firmware` carries.
    tests.root_module.addAnonymousImport("firmware_list", .{ .root_source_file = b.path("app/firmware.list") });
    // And the list `desktop` carries.
    tests.root_module.addAnonymousImport("niri_list", .{ .root_source_file = b.path("app/desktops/niri.list") });
    // And the versions of the tools, niri's among them, which its release
    // is named by.
    tests.root_module.addAnonymousImport("tools_versions", .{ .root_source_file = b.path("tools.versions") });
    tests.root_module.addAnonymousImport("seed_packages", .{ .root_source_file = b.path("tools/seed/packages.txt") });
    // And the list of the archive CI's `apt` is served, with the names it
    // was made for.
    tests.root_module.addAnonymousImport("archive_list", .{ .root_source_file = b.path("tools/archive/packages.list") });
    tests.root_module.addAnonymousImport("archive_names", .{ .root_source_file = b.path("tools/archive/names.txt") });
    // And the newer versions of the seed's packages it has.
    tests.root_module.addAnonymousImport("archive_updates", .{ .root_source_file = b.path("tools/archive/updates.list") });
    tests.root_module.addAnonymousImport("archive_updates_names", .{ .root_source_file = b.path("tools/archive/updates.txt") });
    // And the newer Mesa it has from trixie-backports.
    tests.root_module.addAnonymousImport("archive_backports", .{ .root_source_file = b.path("tools/archive/backports.list") });
    tests.root_module.addAnonymousImport("archive_backports_names", .{ .root_source_file = b.path("tools/archive/backports.txt") });
    // The parser of wireless-regdb's db.txt, and the tree's db.txt.
    tests.root_module.addImport("regdb_parse", b.createModule(.{
        .root_source_file = b.path("tools/regdb/parse.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    }));
    tests.root_module.addAnonymousImport("regdb_txt", .{ .root_source_file = b.path("tools/regdb/db.txt") });
    // The test image's accounts and their passwords, which the tests hold
    // against each other.
    tests.root_module.addAnonymousImport("test_shadow", .{ .root_source_file = b.path("tests/image/etc/shadow") });
    tests.root_module.addAnonymousImport("test_passwords", .{ .root_source_file = b.path("tests/image/passwords") });
    // Modules that use the ABI definitions import the same module the tests do.
    const imports = tests.root_module.import_table;
    imports.get("startup_stack").?.addImport("abi", imports.get("abi").?);
    imports.get("drm_kms").?.addImport("abi", imports.get("abi").?);
    // The NVIDIA driver's display reads EDIDs with the kernel's parser,
    // here the one the tests' `drm_kms` holds.
    const drm_edid_shim = b.createModule(.{
        .root_source_file = b.path("tests/host/drm_edid_shim.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    drm_edid_shim.addImport("drm_kms", imports.get("drm_kms").?);
    imports.get("nvidia").?.addImport("drm_edid", drm_edid_shim);
    // The station layer joins with the Wi-Fi library.
    imports.get("station").?.addImport("wifi", imports.get("wifi").?);
    // The regulatory domain's countries, made from wireless-regdb's db.txt.
    imports.get("nl80211").?.addImport("regdb", b.createModule(.{
        .root_source_file = regdbTable(b),
        .target = b.graph.host,
        .optimize = .Debug,
    }));
    // The cache of names (in `vfs`) and the tar index hash names alike.
    imports.get("vfs").?.addImport("name_hash", imports.get("name_hash").?);
    imports.get("tar").?.addImport("name_hash", imports.get("name_hash").?);
    // `userland`'s HTTP client, with the system calls and the URLs of
    // the programs' own modules.
    imports.get("util").?.addImport("dns_text", imports.get("dns_text").?);
    imports.get("http_get").?.addImport("util", imports.get("util").?);
    imports.get("profile_text").?.addImport("profile_table", imports.get("profile_table").?);
    imports.get("http_get").?.addImport("net_text", imports.get("net_text").?);
    imports.get("firmware").?.addImport("http_get", imports.get("http_get").?);
    // And `tools/mkgpt` the same block layer, so its devices are the tests'.
    imports.get("mkgpt").?.addImport("block", imports.get("block").?);
    // `myos-install`'s layout, with the GPT code it writes the table with.
    imports.get("disk_layout").?.addImport("block", imports.get("block").?);
    // `tools/mkfat` too, and the FAT32 reader the tests read its images with.
    imports.get("mkfat").?.addImport("block", imports.get("block").?);
    imports.get("mkfat").?.addImport("fat32", imports.get("fat32").?);
    // myfs reads and writes through the same block layer, and `mkfs-myfs`
    // makes its volumes with the same myfs.
    imports.get("myfs").?.addImport("block", imports.get("block").?);
    imports.get("mkfs_myfs").?.addImport("block", imports.get("block").?);
    imports.get("mkfs_myfs").?.addImport("myfs", imports.get("myfs").?);
    // `fsck-myfs`, for its exit status.
    imports.get("image_file").?.addImport("block", imports.get("block").?);
    imports.get("fsck_myfs").?.addImport("block", imports.get("block").?);
    imports.get("fsck_myfs").?.addImport("myfs", imports.get("myfs").?);
    imports.get("fsck_myfs").?.addImport("image_file", imports.get("image_file").?);
    // `tools/mkerofs` writes with the constants of the EROFS reader the
    // tests read its images with.
    imports.get("mkerofs").?.addImport("erofs", imports.get("erofs").?);
    // The ready profiles the image has (app/profiles), read as the loader
    // reads them.
    {
        const ready = b.addWriteFiles();
        var source: std.ArrayList(u8) = .empty;
        for ([_][]const u8{ "command", "dotnet-app", "go-server", "graphical-app", "compositor" }) |name| {
            _ = ready.addCopyFile(b.path(b.fmt("app/profiles/{s}", .{name})), name);
            source.appendSlice(b.allocator, b.fmt(".{{ \"{s}\", @embedFile(\"{s}\") }},\n", .{ name, name })) catch @panic("out of memory");
        }
        const file = ready.add("ready.zig", b.fmt("pub const all = [_]struct {{ []const u8, []const u8 }}{{\n{s}}};\n", .{source.items}));
        tests.root_module.addImport("ready_profiles", b.createModule(.{ .root_source_file = file }));
    }
    return tests;
}

/// Kernel configuration exposed to the kernel as `build_options`.
const KernelOptions = struct {
    log_level: std.log.Level,
    assertions: bool,
    alloc_debug: bool,
    stack_usage: bool,
    poison: bool,
    bench: bool,
    stack_probe: bool,
    allow_meltdown: bool,
    version: []const u8,
};

/// The name of the build whose stack frames `check-frames` holds to
/// `scripts/frame-ceilings.txt`: the optimize mode, and a mark for each
/// kernel option that is not at its default for that mode. Frames differ
/// between such builds, so a ceiling applies to the build it was
/// measured in only.
fn framesMode(b: *std.Build, optimize: std.builtin.OptimizeMode, kopts: KernelOptions) []const u8 {
    const debug = optimize == .debug;
    var name: []const u8 = switch (optimize) {
        .debug => "Debug",
        .safe => "ReleaseSafe",
        .fast => "ReleaseFast",
        .small => "ReleaseSmall",
    };
    if (kopts.log_level != (if (debug) std.log.Level.debug else std.log.Level.info)) name = b.fmt("{s}+log-{s}", .{ name, @tagName(kopts.log_level) });
    if (!kopts.assertions) name = b.fmt("{s}+no-assertions", .{name});
    if (kopts.alloc_debug) name = b.fmt("{s}+alloc-debug", .{name});
    if (kopts.stack_usage != debug) name = b.fmt("{s}+{s}stack-usage", .{ name, if (kopts.stack_usage) "" else "no-" });
    if (kopts.poison != debug) name = b.fmt("{s}+{s}poison", .{ name, if (kopts.poison) "" else "no-" });
    if (kopts.bench) name = b.fmt("{s}+bench", .{name});
    if (kopts.stack_probe) name = b.fmt("{s}+stack-probe", .{name});
    if (kopts.allow_meltdown) name = b.fmt("{s}+allow-meltdown", .{name});
    return name;
}

var regdb_table: ?std.Build.LazyPath = null;

/// The table of the regulatory domain's countries (`tools/regdb`: made
/// from wireless-regdb's db.txt, its SHA-256 checked), made once.
fn regdbTable(b: *std.Build) std.Build.LazyPath {
    if (regdb_table) |t| return t;
    const tool = b.addExecutable(.{
        .name = "regdb",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/regdb/main.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_model = .baseline }),
            .optimize = .ReleaseSafe,
        }),
    });
    const run = b.addRunArtifact(tool);
    run.addFileArg(b.path("tools/regdb/db.txt"));
    const t = run.addOutputFileArg("regdb.zig");
    regdb_table = t;
    return t;
}

fn kernelArtifact(
    b: *std.Build,
    name: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    is_test: bool,
    kopts: KernelOptions,
) *std.Build.Step.Compile {
    const kernel = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            // Position independent, so the bootloader can load the kernel at
            // a random address (KASLR): every reference inside the image is
            // relative to the instruction pointer.
            .red_zone = false,
            .pic = true,
            .sanitize_c = .off,
            // Keep RBP frame chains so panics and faults can print backtraces.
            .omit_frame_pointer = false,
            // No error return traces: nothing prints them, and in a Debug
            // build every entry point (a system call, an interrupt, a
            // thread) would keep a buffer of 32 addresses for one on its
            // kernel stack.
            .error_tracing = false,
        }),
        .use_llvm = true,
        .use_lld = true,
    });
    kernel.pie = true;
    kernel.entry = .{ .symbol_name = "kmain" };
    kernel.setLinkerScript(b.path("linker.ld"));
    // The vDSO (src/vdso): position independent, in one segment, with the
    // symbol versions and both hash tables glibc and Go look for; linked by
    // hand with Zig's lld for the options a library step does not offer.
    const vdso_obj = b.addObject(.{
        .name = "vdso",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/vdso/vdso.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .freestanding }),
            .optimize = .ReleaseSmall,
            .pic = true,
            .stack_check = false,
            .stack_protector = false,
            .strip = true,
        }),
    });
    const vdso_link = b.addSystemCommand(&.{ b.graph.zig_exe, "ld.lld", "-shared", "--hash-style=both", "--eh-frame-hdr", "-soname", "linux-vdso.so.1", "-z", "max-page-size=4096", "--no-undefined", "--build-id=none", "-T" });
    vdso_link.addFileArg(b.path("src/vdso/vdso.lds"));
    vdso_link.addArg("--version-script");
    vdso_link.addFileArg(b.path("src/vdso/vdso.map"));
    vdso_link.addArg("-o");
    const vdso_so = vdso_link.addOutputFileArg("vdso.so");
    vdso_link.addArtifactArg(vdso_obj);
    kernel.root_module.addAnonymousImport("vdso.so", .{ .root_source_file = vdso_so });

    const options = b.addOptions();
    options.addOption(bool, "is_test", is_test);
    options.addOption(std.log.Level, "log_level", kopts.log_level);
    options.addOption(bool, "assertions", kopts.assertions);
    options.addOption(bool, "alloc_debug", kopts.alloc_debug);
    // The test kernel always measures, so the tests cover it in every build
    // mode; unless it is built to be benchmarked (`-Dbench`).
    const test_extras = is_test and !kopts.bench;
    options.addOption(bool, "stack_usage", kopts.stack_usage or test_extras);
    options.addOption(bool, "poison", kopts.poison or test_extras);
    // Benchmarked kernels sample where the time goes (`profile.zig`).
    options.addOption(bool, "profile", kopts.bench);
    options.addOption(bool, "bench", kopts.bench);
    // Every function of the test kernel measures its stack (`-Dstack-probe`).
    const probe = is_test and kopts.stack_probe;
    options.addOption(bool, "stack_probe", probe);
    options.addOption(bool, "allow_meltdown", kopts.allow_meltdown);
    options.addOption([]const u8, "version", kopts.version);
    kernel.root_module.addOptions("build_options", options);
    // The user/kernel ABI, as a module of its own: the kernel's files that
    // are also tested on the host import it by name there too. Built like
    // the kernel itself (no red zone: interrupts use the same stack).
    kernel.root_module.addImport("abi", b.createModule(.{
        .root_source_file = b.path("src/abi/linux.zig"),
        .target = target,
        .optimize = optimize,
        .red_zone = false,
        .pic = true,
        .sanitize_c = .off,
        .omit_frame_pointer = false,
        .error_tracing = false,
    }));
    // The keyed hash of names that the cache of names and the tar index
    // share, a module of its own for the same reason.
    kernel.root_module.addImport("name_hash", b.createModule(.{
        .root_source_file = b.path("src/kernel/name_hash.zig"),
        .target = target,
        .optimize = optimize,
        .red_zone = false,
        .pic = true,
        .sanitize_c = .off,
        .omit_frame_pointer = false,
        .error_tracing = false,
    }));
    // The regulatory domain's countries (`net/regdom.zig`).
    kernel.root_module.addImport("regdb", b.createModule(.{
        .root_source_file = regdbTable(b),
        .target = target,
        .optimize = optimize,
        .red_zone = false,
        .pic = true,
        .sanitize_c = .off,
        .omit_frame_pointer = false,
        .error_tracing = false,
    }));
    // The Wi-Fi library the station layer joins with (`src/net/wifi/`),
    // the same as the host tests and programs build.
    kernel.root_module.addImport("wifi", b.createModule(.{
        .root_source_file = b.path("src/net/wifi/wifi.zig"),
        .target = target,
        .optimize = optimize,
        .red_zone = false,
        .pic = true,
        .sanitize_c = .off,
        .omit_frame_pointer = false,
        .error_tracing = false,
    }));
    // myfs (`src/kernel/fs/myfs/`), as a module of its own as on the host,
    // so that it stays apart from the rest of the kernel: only
    // `fs/myfsfs.zig` imports it. Its `block` is the kernel's own block
    // layer (`fs/myfs_block.zig`, which reaches it through the root).
    const kernel_block = b.createModule(.{
        .root_source_file = b.path("src/kernel/fs/myfs_block.zig"),
        .target = target,
        .optimize = optimize,
        .red_zone = false,
        .pic = true,
        .sanitize_c = .off,
        .omit_frame_pointer = false,
        .error_tracing = false,
    });
    const kernel_myfs = b.createModule(.{
        .root_source_file = b.path("src/kernel/fs/myfs/core.zig"),
        .target = target,
        .optimize = optimize,
        .red_zone = false,
        .pic = true,
        .sanitize_c = .off,
        .omit_frame_pointer = false,
        .error_tracing = false,
    });
    kernel_myfs.addImport("block", kernel_block);
    kernel.root_module.addImport("myfs", kernel_myfs);
    return kernel;
}

/// Build the user program `name`.elf from `root`, linked at address `base`.
/// The kernel accepts any address from 64 KiB up to the region reserved for
/// the user stack; the test programs all use one (docs/debugging.md).
fn userProgram(
    b: *std.Build,
    name: []const u8,
    root: []const u8,
    base: u64,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = b.fmt("{s}.elf", .{name}),
        .root_module = b.createModule(.{
            .root_source_file = b.path(root),
            .target = target,
            .optimize = optimize,
            .pic = false,
            .sanitize_c = .off,
            // Debug builds keep symbols and DWARF so user programs can be
            // debugged under QEMU (docs/debugging.md); they are not loaded.
            .strip = optimize != .debug,
        }),
        .use_llvm = true,
        .use_lld = true,
    });
    exe.entry = .{ .symbol_name = "_start" };
    // tests/user/linker.ld places the program at USER_BASE, defined here.
    const script = b.addWriteFiles().add(
        b.fmt("{s}.ld", .{name}),
        b.fmt("USER_BASE = 0x{x};\n{s}", .{ base, @embedFile("tests/user/linker.ld") }),
    );
    exe.setLinkerScript(script);
    return exe;
}

/// The test kernel `kernel` again, with a call at the start of every
/// function to `__sanitizer_cov_trace_pc_guard` (`src/kernel/stack_probe.zig`
/// measures the stack there), for `-Dstack-probe`. Zig's own switch for
/// this coverage (`sanitize_coverage_trace_pc_guard`) also makes every
/// function track the lowest stack pointer in a thread-local variable,
/// through FS, which in the kernel is the program's: so the kernel's
/// LLVM bitcode is compiled by Zig's clang with only the call, and linked
/// as the kernel is.
fn probeKernel(
    b: *std.Build,
    kernel: *std.Build.Step.Compile,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", "x86_64-freestanding-none", "-fPIE", "-Wno-override-module", "-fsanitize-coverage=func,trace-pc-guard", "-c", "-o" });
    const object = cc.addOutputFileArg("kernel-test-probe.o");
    cc.addFileArg(kernel.getEmittedLlvmBc());
    const probe = b.addExecutable(.{
        .name = "kernel-test.elf",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .red_zone = false,
            .pic = true,
            .sanitize_c = .off,
            .omit_frame_pointer = false,
        }),
        .use_llvm = true,
        .use_lld = true,
    });
    probe.root_module.addObjectFile(object);
    probe.pie = true;
    probe.entry = .{ .symbol_name = "kmain" };
    probe.setLinkerScript(b.path("linker.ld"));
    return probe;
}
