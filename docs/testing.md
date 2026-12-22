# Testing MyOS

There are four layers of tests. Add tests to the layer that fits whenever
you change or add a subsystem.

| Layer | Command | Where | What it is for |
| --- | --- | --- | --- |
| Host unit tests | `zig build test-host` | `tests/host/` | Kernel code that does not depend on hardware, compiled natively with fakes, against models and with fixed-seed fuzzing ([the files](#host-tests)). Fast; covered by `zig build coverage`. |
| Model checks | `zig build check-models` | `tests/models/` | The kernel's blocking and lock-free protocols, in every order their steps can happen ([below](#model-checks)). |
| In-kernel tests | `zig build test-qemu` (the suites: `tests`, `tests_fxsave`, `tests_smp`, `tests_kvm`, `hpet_off`) | `tests/kernel/`, `tests/user/` | Code that needs the real kernel: the cases of `tests/kernel/main.zig`, each named there, and the ring-3 programs they run ([below](#user-mode-test-programs)). |
| QEMU scenarios | `zig build test-qemu` | `scripts/test-qemu.sh` | Whole-system behaviour checked from the serial log: the suites, boots that are meant to crash, and sessions typed at the shell. |

`zig build test` runs the host tests, the model checks, the
[stack frame check](#stack-frame-check), the
[syscall dispatch check](#syscall-dispatch-check) and all QEMU scenarios. Add
`-Doptimize=ReleaseSafe` or `-Doptimize=ReleaseFast` to run the QEMU tests
against an optimized kernel. CI runs all three build modes.

The in-kernel suite's cases are in `tests/kernel/main.zig`, with the
larger areas in files of their own:

| File | What its cases are about |
| --- | --- |
| `main.zig` | The case list, the runner, the watchdog, the scenarios' entry points, and the cases of memory, threads, scheduling, locks, timers, clocks, system calls, signals, processes, the terminal, the network and the programs built for Linux |
| `helpers.zig` | What cases share: running programs, the probes at every syscall and timer interrupt, memory drained and counted, waits |
| `myfs_cases.zig`, `fat_cases.zig` | myfs and FAT32 through the VFS, on a disk in memory and on the test disk |
| `walk_cases.zig` | The path walk, the cache of names and held directories |
| `image_cases.zig` | The system image: EROFS, the overlay, and the `image` scenario's two boots |
| `myfs_persist.zig`, `crash_record.zig` | What the `persist` scenario writes and what it is promised; the record of block writes |
| `drm_cases.zig`, `fb_cases.zig`, `input_cases.zig` | The display through DRM, the framebuffer and the console, the input devices |
| `iommu_cases.zig` | The IOMMU's mappings made one request at a time, on QEMU's `edu` device: DMA through them, a page the device may only read, an unmapped page out of its reach at once, pages held while mapped, a 2 MiB leaf; the time a mapping and its unmapping take |
| `pcblock_cases.zig` | A disk whose driver is a process, driven by `/test/blockdrv` on QEMU's `edu` device: registered at the first attach, read and written through its rings (pages as they are, and a buffer copied), DMA outside a write's pages stopped, another geometry and ends of no request refused, a request ended while the driver has another (by the kernel's thread, its page out of the window as it ends), a killed driver's requests ended once by the next, 256 in flight, a stuck driver killed by the kernel, requests copied through the disk's pool (a driver killed with some, their pages changed after they were made), a request with no driver ended with `NoDevice` |
| `nvme_proc_cases.zig`, `nvme_target.zig` | The NVMe disks, whose driver is a process (`/test/nvmedrv`): the NVMe cases of `main.zig` run on `nvme0n1`, and in the `nvme_proc` scenario on a second controller's `nvme1n1`, through `nvme_target.zig`, which says which disk they use and gives them its driver's counters and faults (through the shared header's test control, which also has it wait for its interrupt without looking first where a case counts completions by interrupt); and on the second disk alone: 256 requests of 128 pages given to a driver as it starts, spread over its queues, their ends looked for before it waits, with the longest hold of the ring's lock (`MYOS_NVME_PUMP_MAX_NS`); a myfs volume written while the driver is killed ten times, read back whole after a remount; a controller given up on, then the driver killed and started again |
| `fw_cfg.zig` | Reading the scenario's name from QEMU |

## QEMU integration-test scenarios

`scripts/test-qemu.sh` boots the test kernel (`zig-out/bin/kernel-test.elf`) once per
scenario. The scenario name reaches the kernel through QEMU's fw_cfg device
(`-fw_cfg name=opt/myos/scenario,string=<name>`); `run` in
`tests/kernel/main.zig` reads it with `tests/kernel/fw_cfg.zig`. The
comment at the top of the script says for each scenario every line it
expects; the table is the summary. The kernel's exit code is given as the
kernel gives it; QEMU reports `code*2+1`.

The suites:

| Scenario | What the kernel does | What the script checks |
| --- | --- | --- |
| `tests` | Runs the in-kernel test suite on one CPU | Exit code 0, `MYOS_TEST_PASS`, `failed=0`, no `[FAIL]` lines; the stack peaks under their limit ([below](#how-deep-the-stacks-go)); the diagnostics of the user faults the suite provokes; the reports of syscall returns to invalid states; the fuzzer finishing; `1 of 1 CPUs online` and XSAVE with AVX |
| `tests_fxsave` | The cases marked `.fxsave = true`, on a CPU without XSAVE, AVX and TSC-deadline mode (`-cpu max,xsave=off,-tsc-deadline`): where it matters how x87 and SSE registers are saved, one program of each runtime, and the clocks and timers in the APIC timer's count mode | Exit code 0, every case run passed, and the boot log names FXSAVE |
| `tests_smp` | The suite on four CPUs (`-smp 4`), all taking threads except during the cases that must be alone ([below](#tests-and-several-cpus)) | As `tests`, and `4 of 4 CPUs online` |
| `tests_kvm` | As `tests_smp`, on the host's own CPU with KVM (`-enable-kvm -cpu host`) | As `tests_smp`, with whatever extended state the host has, and a note when the stack peak is near its limit. Skipped, saying so, if `/dev/kvm` cannot be used or the kernel refuses the host's CPU (Meltdown) |
| `hpet_off` | The suite on a machine without an HPET (`-machine q35,hpet=off`): the TSC's rate from CPUID or measured against the ACPI PM timer | As `tests`, and `no HPET; the clocks go without it` |
| `e1000e` | The network cases through the e1000e card (QEMU's 82574L) behind Intel's IOMMU (`-device intel-iommu,intremap=on`, `-machine q35,kernel-irqchip=split`), whose driver is a process the kernel starts from the initrd: ARP, a ping of the gateway, 300 KiB of TCP with the host, and the driver killed with `SIGKILL` in the middle of 512 KiB of TCP echoed by the host, started again by the kernel, the transfer going on whole | Exit code 0, `MYOS_TEST_PASS`, nothing failing, and the boot log naming the driver started for the card, its address and link, the card attached, and the driver started a second time; no driver loaded into the kernel |
| `e1000e_amd` | As `e1000e`, behind AMD's IOMMU instead (`-device amd-iommu,intremap=off,dma-remap=on`: QEMU's translates only with `dma-remap`; without interrupt remapping it needs no split irqchip) | As `e1000e`, and the AMD-Vi unit found, translation turned on, no VT-d |
| `usb` | The usb case alone, with an xHCI controller, a USB keyboard, mouse and tablet, the controller's driver a process behind the IOMMU: the devices are enumerated and bound, and the host injects a tablet move, keys and a mouse move and click through QMP once the kernel prints `MYOS_USB_KEYS` (the keys read from the terminal and the event devices); then the driver killed with a key down and started again, the key let go of and the same event devices attached again; then `/test/evdev usb-latency`, the latency of 40 key events through the second driver, each press a character on the terminal too (`MYOS_USB_CPU=host` for KVM) | Exit code 0, the driver started and started again, the ports, slots and three devices bound, the tablet's report in the driver's line, the latency line, no xHCI driver in the kernel, `MYOS_TEST_SUMMARY passed=1 failed=0`, the stack peak under its limit |
| `userdriver` | The driver cases with QEMU's `edu` device behind Intel's IOMMU (`-device intel-iommu,intremap=on`, `-machine q35,kernel-irqchip=split`): `/test/pcidev` drives it from ring 3, its interrupt, DMA, two DMAs outside its memory, a driver killed while its DMA runs; then the kernel claims it and has it copy through mappings made one request at a time (`iommu_cases.zig`), and times them (`MYOS_USERDRIVER_CPU=host,+invtsc` for KVM, where the TSC gives the times); then a disk whose driver is `/test/blockdrv` (`pcblock_cases.zig`); then a node of its driver's own, `/dev/edunode`, served by `/test/nodedrv` and used by `/test/nodeuse` (`pcnode_cases.zig`); then a DRM render node, `/dev/dri/renderD<n>`, served by `/test/drmdrv` and used by `/test/drmuse` (`drmnode_cases.zig`); then a Wi-Fi radio whose driver is `/test/wifi_radio` (`pcradio_cases.zig`): a WPA2 join through it with data both ways, the radio told the association's rates, slot time, beacon interval and DTIM period and telling how each frame went; the access point made silent (`/test/wifi_join lost`): the station probes it and leaves by itself after seven beacon intervals and five probes half a second apart (3.5 s as measured), and joins again once it is back; the driver saying its card did not take the network (`/test/wifi_join failed`): the station leaves; the deauthentication of a leave with the driver before the network is taken away from it; a driver of another version of the entries refused; the driver killed and attached again, its access point WPA3's, joined with SAE and management frame protection (`/test/wifi_join radio3`); entries it must not give refused; then a display device whose driver is run by hand (a second display, QEMU's `bochs-display`, claimed by `/test/pcidev display`): no card for it before its first display attach, that attach refused while a program holds the firmware's card open, taken once it is closed, the firmware's card back when the driver is gone and nothing holds its card (held open past the driver, it stays), another display said by the next driver, and the card taken under an open file by a display made the kernel's own driver's | Exit code 0, the unit and the device found, translation turned on, the two faults logged (a write, and a read of `0xf000000`), the device taken back, the node and the DRM node each made and attached to again after the driver was killed, the radio driver attached (`pcradio` log line), the display's attach refused once and then logged as a driver's run by hand, `MYOS_TEST_SUMMARY passed=8 failed=0`, no case skipped, the stack peak reported |
| `userdriver_amd` | As `userdriver`, behind AMD's IOMMU (as `e1000e_amd`); the fw_cfg entry `opt/myos/qemu-amd-iommu` says the IOMMU is QEMU's, so `/test/pcidev` is given `qemu-amd` | As `userdriver`, with the AMD-Vi unit found; the two DMAs outside its memory logged as page faults, a write's and a read's by their reasons (QEMU's `amd-iommu` 11.1 writes every event's address as 0 and a page fault's access outside the RW flag) |
| `nvme_proc` | The cases of an NVMe disk whose driver is a process: a second NVMe controller with a copy of the test disk, behind Intel's IOMMU (as `userdriver`), driven by a `/test/nvmedrv` of its own beside the first's; two CPUs (`MYOS_NVME_PROC_CPU`, `MYOS_NVME_PROC_CPUS`) | Exit code 0, the second disk's driver attached, `MYOS_NVME_PUMP_MAX_NS`, the files written while the driver was killed, `MYOS_TEST_SUMMARY passed=12 failed=0`, no case skipped, the stack peak reported; then `fsck-myfs` finds the second disk's myfs volume whole |
| `input` | The input cases, on two CPUs (the driver processes start side by side), with a virtio keyboard and tablet bound to the display beside the PS/2 devices (their drivers processes, behind the IOMMU): `/test/evdev`; then the virtio keyboard's driver killed with a key down and started again, the key let go of; then `/test/evdev injected`, which reads what the host injects through QMP from each of the four event devices, and the latency of 40 key events to each keyboard (`MYOS_INPUT_CPU=host` for KVM, `MYOS_INPUT_CPUS=1` for one CPU) | Exit code 0, the four devices registered, the virtio drivers started and one started again, `MYOS_INPUT_INJECT`, the tablet's move read, `MYOS_INPUT_SEEN`, both latency lines, `MYOS_TEST_SUMMARY passed=2 failed=0` |
| `virtio_gpu` | The virtio-gpu case, on a virtio-gpu of two outputs (`max_outputs=2`) beside the VGA the console is on, behind Intel's IOMMU (`iommu_platform=on`), its driver a process, each output with a VNC server of its own on a socket: `/test/drm_virtio` sets modes and flips on both outputs, then has its driver killed while both show pictures; when it says `MYOS_VIRTIO_GPU_RESIZE` the host turns on the second output and resizes the first through `tools/vnc-resize` (RFB's `SetDesktopSize`, as a viewer's window resized asks); when it says `MYOS_VIRTIO_GPU_SHOWN`, QMP's `screendump` of each output, and the second resized once more | Exit code 0, the device's two outputs with EDID, the driver started and started again, the display made again, the markers, `MYOS_TEST_SUMMARY passed=1 failed=0`; each output's picture held pixel for pixel by `tools/screen-check drm` to the picture the program drew last, at the size the host asked for (taken after the restart: the pictures the next driver made again) |
| `virgl` | The virgl case, on a virtio-gpu with its 3D side (`virtio-gpu-gl-pci` behind Intel's IOMMU, its driver a process, on QEMU's D-Bus display with OpenGL, peer to peer: virglrenderer on the host's OpenGL, the host's GPU or Mesa's llvmpipe; with blob resources and a host-visible region of 256 MiB, and the guest's memory shared, where QEMU has them, and Venus where the host also has a Vulkan driver): `/test/drm_virgl` | Exit code 0, the device with `3D yes`, the case not skipped, `MYOS_TEST_SUMMARY passed=1 failed=0` |

Boots that are meant to end badly:

| Scenario | What the kernel does | What the script checks |
| --- | --- | --- |
| `panic` | Fails a subsystem assertion two calls deep | Exit code 1, the panic message, a symbolized backtrace through `scenarioPanicInner` and `scenarioPanic` |
| `panic_smp` | Panics on four CPUs while a thread on each prints without end | Exit code 1, the message and a backtrace through `scenarioPanicSmp`, and no other output after the panic began |
| `fault` | Writes to an unmapped kernel address | Exit code 1, `Page fault`, the right CR2, frame `#0` in `scenarioFault` |
| `smap` | Reads a mapped user page from kernel code outside a user copy | Exit code 1, `Page fault` with error 0x1 and CR2 = the user page, frame `#0` in `scenarioSmap` |
| `smep` | Calls code in a mapped user page from ring 0 | Exit code 1, `Page fault` with error 0x11, RIP and CR2 = the user page |
| `double_fault` | A kernel thread points RSP at unmapped memory and pushes | Exit code 1, `Double fault` with the bad RSP, CR2, the thread's stack bounds, frame `#0` in `doubleFaultThread` (a triple fault would end QEMU with status 0 and no report) |
| `stack_overflow` | A kernel thread recurses until its stack is used up | Exit code 1, `Double fault` with CR2 in a kernel stack guard page, `kernel stack overflow`, frames in `recurseForever` |
| `use_after_free` | Writes to a heap block after freeing it, then allocates again | Exit code 1, a panic naming the address, the byte written and its offset, a backtrace through `writeAfterFree` |
| `relro` | Writes to the heap's table of function pointers, which the bootloader relocated | Exit code 1, `Page fault` with error 0x3 and CR2 in the kernel image, frame `#0` in `writeRelocatedTable` |
| `text_alias` | Writes to kernel code through the direct map of physical memory | Exit code 1, `Page fault` with error 0x3 and CR2 in the direct map, frame `#0` in `writeTextThroughDirectMap` |
| `lock_order` | Takes two spinlocks against the lock order | Exit code 1, a panic naming both locks' ranks, a backtrace through `takeLocksOutOfOrder` ([locking](locking.md#checks-in-the-code)) |
| `sleep_with_lock` | Sleeps while holding a spinlock | Exit code 1, a panic saying a spinlock was held when the thread blocked, a backtrace through `sleepHoldingSpinlock` |
| `reboot` | The reboot command: every filesystem synced and unmounted, the network's lease given back, then a reset | QEMU ends itself with status 0 (it runs with `-no-reboot`), after the kernel's `ending the machine` line |
| `poweroff` | The poweroff command: the same sequence, then ACPI's S5. Booted with no IOMMU and a USB controller | QEMU ends itself with status 0, after `ending the machine`; the boot log says the USB controller is left without a driver and to enable the IOMMU in the firmware |
| `halt` | The same sequence, then the CPU stopped (reached as the reboot command's syscall reaches it) | Exit code 1 (`MYOS_HALT`), after `ending the machine` |

The system on a disk, over several boots:

| Scenario | What happens | What the script checks |
| --- | --- | --- |
| `persist` | Two boots on one copy of the disk. The first writes blocks, pages through the cache (synced and not) and files on myfs from a ring-3 program and a .NET program, with every block write and flush recorded, and ends without an unmount, as a power cut | The second boot reads back what was synced and the programs find what they were promised; `fsck-myfs` is clean after each boot; `tools/crash-replay` checks every state a crash could have left ([how](#the-crash-replay)) |
| `image` | Two boots with the disk's myfs partition as the state laid over its EROFS partition at `/`, named by label as a command line names them: the image's files are there, files and directories of it are copied up in every way (written, truncated, linked, renamed, given modes, owners and times), names are made, removed and replaced, and another program is put at `/usr/sbin/init` | Exit code 1 from both boots, `MYOS_IMAGE_FIRST 0` and `MYOS_IMAGE_SECOND 0`: the second boot finds everything as the first left it, the image's partition read raw has the same digest in both, and `fsck-myfs` is clean |
| `shell` | The system as a user boots it, on two CPUs, with the state over the whole tree: `init` starts `login` on the console, and the script types `tests/shell/session.txt` over the serial line, each line when the prompt is there. Then a second boot on the disk the first left (`session-reboot.txt`) | Exit code 1 in both boots; a wrong password refused at the console's login and root let in; after a logout the login back, and root in again; in the second boot the test account in its home with a person's search path, `/etc` not its to write, and what the first boot left in `/run` gone (a `tmpfs` at every boot); and the output of every command: pipelines, redirection, `;`, `&&`, `\|\|`, quotes and variables, errors, line editing, Ctrl+C, Ctrl+D, a session started again with the variables of `/etc/environment` and `/root/.profile`, and those variables there after the restart, the table of profiles `init` loaded at boot |
| `install` | Three boots. The ISO in the form a release has (`root=boot-image`), with an empty 4 GiB disk and a second disk of marked bytes: `session-install.txt` has Debian refused, the disks listed, wrong requests refused, then `myos-install --disk nvme0n1 --yes-erase --root-password-file /tmp/pw`. Then the disk alone under SeaBIOS (`session-installed.txt`), and under UEFI where OVMF is found (`session-installed-uefi.txt`) | Exit code 1 in every boot; the first runs from memory, its console logs root in without a password, and it writes the layout and root's password into the state's `/etc/shadow`, with what makes the disk start last; the others log root in with that password (not the image's), use `root=PARTUUID=` and `state=PARTUUID=`, keep a file across the boots, and the installer refuses the disk it runs from. On the host: `sfdisk --verify`, `fsck.fat`, `fsck-myfs`, and the second disk's SHA-256 unchanged |

Debian on MyOS ([below](#the-debian-scenarios) for what each needs and
leaves out):

| Scenario | What happens | What the script checks |
| --- | --- | --- |
| `seed` | Three boots of the image with Debian's first tree beside it and an empty state volume: the seed is unpacked into `/var/lib/myos/userlands/debian` and laid over the tree, and `session-seed.txt` is typed in Debian's `dash`; then a boot without the command line's words (MyOS's own prompt, the tree at its place); then one into the linked tree | Exit code 1 in all three; the unpacking said and the seed's memory given back; `dpkg`, `dash` and `bash` at work, a setuid program's mode, the mounts; the stack peak under its limit; `fsck-myfs` clean |
| `userland` | `userland install debian` and `userland remove debian` at MyOS's prompt and under Debian, against an archive the host serves: with three tiny packages, then with the seed's 69 packages made into `.deb` files again, then (with the pinned archive) Debian's own `apt` installing and running real programs, the first desktop's packages among them | Exit code 1 in every boot; each refusal, fetch, cut-off, removal and restart as listed [below](#the-debian-scenarios); the stack peak under its limit; `fsck-myfs` clean |
| `modetest` | libdrm's own programs on the display: the seed unpacked, `apt` installs `libdrm-tests` and `udev` from the served archive, and `session-modetest.txt` runs `drmdevice`, Debian's `udevd` with every device triggered and `udevadm monitor` listening, `udevadm info` on the input devices and the card, `modetest` listing the device, setting a mode and flipping pages, then a panic forced over the picture | Exit code 3 (the panic); the programs' output; QEMU's pictures of the screen held pixel for pixel to libdrm's patterns by `tools/screen-check`, and the panic's text read off the last one |
| `desktop` | The first desktop: the seed unpacked, `apt` installs sway, foot, seatd, udev, the tools to look with, Mesa's CPU renderers (Mesa 26.1 from trixie-backports, served beside trixie, each package asked for with `/trixie-backports`), vkcube and glmark2 from the served archive, and `passwd`, and `session-desktop.txt` starts `udevd` and `evtest` on three devices while QEMU presses keys and moves the mouse, makes a person (`useradd`, `chpasswd`), starts `seatd`, and the person logs in on the console through `login` (`#type`) and starts sway; two foot windows opened through `swaymsg exec`, a command typed into one by QEMU's keyboard, `wlr-randr`, `wayland-info` and `grim`, the focus moved and a window closed; then `vkcube` (lavapipe) and a short `glmark2-es2-wayland` (llvmpipe) | Exit code 1 (`exit` in the session); the programs' output; Mesa's packages at the version of `tools/archive/backports.list`; QEMU's pictures of the screen held by `tools/screen-check desktop` to sway's bar, its windows side by side, and the typed command drawn again as foot's output, and by `tools/screen-check frame` to frames rendered in vkcube's and glmark2's windows (one of three pictures a second after the first other); glmark2's score as a note; the first picture kept as `desktop.png`; the person's session (their runtime directory theirs, `ENOSPC` at its limit, `/run/user` not theirs), and after the logout their directory unmounted and gone and no process of theirs left |
| `desktop_virtio` | The desktop on a virtio-gpu of two outputs (the console on the VGA beside it): as `desktop`, `apt` installs sway, foot, seatd, udev, wlr-randr and passwd, and `session-desktop-virtio.txt` starts `udevd` and `seatd`, a person logs in, and sway starts as them on the one output the host shows, with a foot window; the host turns on the second (`#vnc-resize 1 800 600`), and a foot window opens on it; then the host resizes the first (`#vnc-resize 0 1024 768`) and sway is told to take the new size (`swaymsg output Virtual-1 mode`) | Exit code 1; udev's `ID_PATH` of the card on PCI; the person's runtime directory, gone after the logout; sway's outputs and their modes at each step (sway keeps the first output's mode after the host resizes it, as wlroots does on Linux, until told); the kernel's preferred mode the new size; QEMU's picture of each output, and of the first again at its new size, held by `tools/screen-check desktop` to sway's bar and a window |
| `desktop_virgl` | The desktop on a virtio-gpu with its 3D side (virglrenderer on the host, as `virgl`; the console on the VGA beside it): as `desktop`, `apt` installs passwd, sway, foot, seatd, udev, grim, Mesa's OpenGL (from trixie-backports, as `desktop`) and glmark2, and `session-desktop-virgl.txt` starts `udevd` (the render node 0600 root's before, 0660 group `render` after its rule) and `seatd`, a person in groups `video` and `render` logs in through `login`, and sway starts as them with `WLR_RENDERER=gles2`, a foot window, and a short `glmark2-es2-wayland` under a profile of its own with `limit gpu 256M` (as in `using.md`), then, where QEMU and the host offer Venus (`gl_options`; Mesa's Vulkan drivers and vulkan-tools installed before the login), Debian's `vkcube` in a window of its own; user 1000 without group `render` is refused the render node; the person logs out | Exit code 1; Mesa's packages at the version of `tools/archive/backports.list` (with Venus its Vulkan drivers too); the render node's mode before and after udev and the refusal; sway's renderer (`virgl`, GBM on `/dev/dri/renderD128`) and that it runs as the person (user 1000); glmark2's `GL_RENDERER` virgl and its score; pictures of sway's output as `grim` reads it, sent over the serial line (QEMU's `screendump` has none of an output the host draws with OpenGL), held by `tools/screen-check desktop` to sway's bar and a window, and by `tools/screen-check frame` to frames rendered in glmark2's window; the runtime directory gone after the logout; with Venus, `vulkaninfo` and vkcube naming `Virtio-GPU Venus` (driver `DRIVER_ID_MESA_VENUS`) and frames of vkcube's window held by `screen-check frame` (as glmark2's, one of three pictures a second apart after the first other); without Venus a failure in CI or with `MYOS_VENUS_REQUIRED=1`, else `SKIP: no host Vulkan, Venus not tested`. The script names QEMU's render node (the first a Mesa driver has, or `MYOS_RENDER_NODE`) and gives Venus only the host's Vulkan driver for that GPU (lavapipe for vgem's node, where OpenGL is llvmpipe, and only where this user can open `/dev/udmabuf`: lavapipe exports dma-bufs through it alone, and without them the guest's Venus has no swapchain; with `MYOS_RENDER_SERVER_VIA` QEMU itself is not to open it and only Venus's render server is, started through that command (in CI a set-group-ID `setpriv` that gives it group `udmabuf`, which the job's user lacks), as llvmpipe with `/dev/udmabuf` has native fence fds and Mesa 26.3.2's `lp_fence_get_fd()` then flushes every context of QEMU's screen from virglrenderer's fence thread while QEMU's main thread draws, a crash in llvmpipe (reported to Mesa); `MYOS_VENUS_ICD` names another), as a window's buffers go from vkcube to sway through the host and two GPUs' drivers leave vkcube waiting on a fence; with no such driver, Venus is not offered and the scenario says why; a vkcube that ends before its window shows ends the wait for it, and its log is shown; `MYOS_MESA` names a Mesa built by `scripts/install-mesa.sh` for QEMU to draw with instead of the host's, as in CI |
| `desktop_niri` | The second desktop on `desktop_virgl`'s machine, in three boots on one disk. First `desktop install niri`, as a person types it into the seed's Debian with nothing else (`session-desktop-niri-install.txt`): its packages from the archive (apt's sources pointed at the host, trixie-backports with `--archive`), niri, built from its pinned source (`tools/niri/build.sh`, [development](development.md#niri-the-second-desktops-compositor)) and served beside the archive, with `--from` and `--sha256`, first with an archive for trixie-backports that is not there, then the same command with the right one; grim, and two persons, one in groups `video` and `render`. Then (`session-desktop-niri.txt`) the boot step's udev and seatd, `desktop start niri` refused for the person without the groups, and the other, logged in through `login`, starting niri with it twice: with no configuration of their own, Super+T pressed on QEMU's virtio keyboard (`#keys`) and `desktop` sent SIGTERM; then with a configuration of theirs (no hotkey help at start, no client decorations, columns two thirds of the output wide), two foot windows opened through `niri msg`, a command typed into the second (`#keys-seen`), a click; niri asked to quit, the person logs out; `desktop remove niri`, answered no, then with `--yes` while a package of the install's is held, then with the hold off, grim still installed; grim purged. Then a boot with nothing of it (`session-desktop-niri-removed.txt`) | Exit code 1 for each boot. The install: the first run fetching niri and stopping at apt's error with status 1 and niri partly installed, the second keeping the binary and writing the source again; its lines, a progress line for each package unpacked (and at least one fetched and one set up), the backports source, Mesa's packages at the version of `tools/archive/backports.list`, niri's libraries all found, `/etc/niri/config.kdl` with foot and no alacritty that `niri validate` takes, the mark, a second run that finds it installed; neither udevd nor seatd running after it, and no `policy-rc.d` or set-aside `start-stop-daemon` left. The second boot: `desktop boot`'s line from init, udevd answering, seatd as `/usr/sbin/seatd -g video` run by user 0; the refusal naming the groups and the `usermod` command with the person's name; without a configuration of the person's, niri's log naming `/etc/niri/config.kdl` and none written into their home, waybar a layer of niri's without being started by hand, a foot window after Super+T, and after the SIGTERM `desktop`'s status 143, its line, and no niri, waybar or foot left; then niri's renderer virgl on `/dev/dri/renderD128`, its output's mode, that it runs as the person (user 1000) with `LIBSEAT_BACKEND`, `LANG` and a session bus; the windows in columns 1 and 2, the second focused; the typed command's output in a file; a picture of niri's output as `grim` reads it, sent over the serial line, held by `tools/screen-check niri` to two terminal windows side by side, the focused one at the right with its focus ring whole and the first cut by the screen's left edge (the view scrolled to the second), and the typed command's text drawn again where it printed it; no frame refused; the click focusing; niri's exit status 0, `desktop start`'s end, the runtime directory gone after the logout; the removal with a held package ending with 1 at apt's error, what the install kept and the binary still there and niri partly installed; the one after it ending with 0, saying that grim stays with the packages it needs; with grim purged the installed packages exactly those before the install, by name and by number, the binary, configuration, source, mark and seatd's log gone, udevd and seatd stopped. The third boot: neither udevd nor seatd runs, no line of `desktop`'s, the kernel stack below its warning level. Without niri, a failure in CI and with `MYOS_NIRI_REQUIRED=1`, else a skip; `MYOS_NIRI` names another binary |
| `apt` | Run only when named: Debian's `dpkg` and `apt` on the seed's tree against Debian's own archive on the network (`session-apt-seed.txt`, `session-apt.txt`, `session-apt-reboot.txt`) | Exit code 1 in all three boots; every step's exit status 0, the installed programs run, and all of it there after a restart |
| `debian` | Run only when named: Debian installed from MyOS's prompt as a person does it, from `snapshot.debian.org`, then booted (`session-debian-install.txt`, `session-debian.txt`) | Exit code 1 in both boots; 69 packages fetched and set up, the userland laid over the tree, `apt-get install` of a package that runs |

### The Debian scenarios

`seed`, `userland`, `modetest`, `desktop`, `apt` and `debian` boot with two
CPUs and 1 GiB of memory, on an empty state volume of their own: 1 GiB,
and 2 GiB for `userland`, whose Debian with every package of the archive
(Mesa's drivers among them) would leave too little of 1 GiB for the
upgrade of `libc6` and the second tree made after it.
[Development](development.md) says how the seed and the archive are made
and pinned.

What they need, and what happens without it:

| Needs | Used by | Without it |
| --- | --- | --- |
| The seed (`zig-out/test/os-seed.iso`) | `seed`, `modetest`, `apt`, and `userland`'s boots after the second | Skipped, saying so; a failure with `MYOS_SEED_REQUIRED=1` |
| The archive of Debian's own packages (`zig-out/archive/archive.tar`, pinned in `tools/archive/archive.sha256`) | `modetest`, and what `apt` does in `userland` | Left out, saying so; a failure with `MYOS_SEED_REQUIRED=1`. `MYOS_USERLAND_APT=0` leaves it out on purpose and is no failure |
| The host's `ar`, `tar`, `xz`, `zstd` and `gzip` | `userland` | Skipped, saying so |
| The host's `openssl` | `userland`'s fetches over TLS, MyOS's own and Debian's curl | That part left out |
| KVM | `userland`'s boots with `dpkg`, `modetest`, `apt`, `debian` (`MYOS_USERLAND_CPU=max` asks for the emulator) | Under the emulator; a Debug build without KVM leaves `userland`'s boots after the second out, saying so |
| A BIOS boot | `modetest`, `userland`'s boots after the second | Left out under UEFI (the firmware has no part in them) |
| The network outside | `apt`, `debian` | These two are never in a run without arguments, and CI does not run them |

**`seed`.** The first boot has `userland=debian -- seed` on its command
line: `init` runs `seed`, which unpacks the archive into the tree before
the shell and gives its memory back; the session checks `readlink
/bin/sh`, `dpkg --version`, `dash -c`, bash's `<(...)` (a pipe opened
through `/dev/fd/<n>`), a bash whose working directory's parent is renamed
under it, `stat` of a setuid program, `/proc/mounts`, and puts a file in
`/root`. The second boot (`seed_plain`, `session-seed-plain.txt`) has
MyOS's own prompt over the image, sees the tree at its place on the
volume, and at its end the kernel makes the volume's link
`/var/lib/myos/userland`. The third (`seed_linked`,
`session-seed-reboot.txt`) has `-- seed` alone: the linked tree is laid
over the root and `seed` has nothing to do.

**`userland`.** The host serves packages with `net-peer --serve`, which
answers `/pool/<name>` with a redirect to `/file/<name>`, as Debian's
snapshot archive does. Its boots:

1. **Three tiny packages** (`session-userland.txt`, a `shell` boot with an
   address from DHCP): one for each compression, made by the script.
   `userland` refuses a list without its SHA-256 and one with another's,
   reports a list the host does not have, stops at a package whose
   checksum is wrong with what it fetched kept in the cache, then
   unpacks all three and fails at the step that needs `dpkg` (the tree
   has none). Then `userland remove debian`: answered `n`, answered `y`
   (the tree deleted, the room back, `/root` untouched), and `--yes`
   with nothing left to remove; and the install once more. Then every
   PCI device in `/sys/bus/pci/devices` (the host bridge's link, vendor
   and class), and `firmware` with its own table: no device of the
   machine needs any of it, so nothing is fetched. Last, where
   the host has `openssl`, MyOS's own fetcher over https
   (`session-userland-https.txt`): two `openssl s_server -WWW`, one
   with a certificate for 10.0.2.2 and one for another name, both made
   for the run and typed in as the test's CA bundle (`SSL_CERT_FILE`);
   the list and the three packages fetched over TLS into a tree on
   `/tmp`, the server for another name refused as not for this host,
   and the right one refused where the bundle lacks its certificate.
   Then `firmware fetch` over the same two servers with tables the
   script types in and the device 10de:2c05 given: a small firmware
   file and its licence fetched from the right server after the one for
   another name is refused, a package for another device left alone, a
   second run keeping both, and a file whose SHA-256 differs refused
   with nothing of it left (no directory, no temporary file).
2. **A removal cut by the power** (`userland_cut`,
   `session-userland-reboot.txt`): the test kernel renames the tree to
   `debian.removing` before `init` starts, and `init` finishes the
   removal before the shell.
3. **The seed's 69 packages** (`userland_install`,
   `session-userland-dpkg.txt`), which `tools/seed-debs` makes into
   `.deb` files again from the seed's tree and `dpkg`'s database. The
   install is cut off with Ctrl+C in the run of `dpkg` that unpacks and
   again in the run that configures, run once with a hook that fails,
   then run in the background with a second install and a removal
   refused beside it, stopped with Ctrl+Z and continued. Each cut ends
   with status 130 and leaves no process, nothing mounted and no
   `policy-rc.d`; the last run sets up every package in `debootstrap`'s
   order, writes the sources and makes the link.
4. **MyOS alone** (`userland_alone`, `session-userland-alone.txt`):
   `userland=none` on the command line, as the installed disk's "MyOS
   alone" entry has it; no userland is laid although the link names the
   tree. A file is written into the volume's `/usr/lib/firmware/updates`.
5. **Into Debian** (`userland_installed`, `session-userland-debian.txt`):
   the file MyOS alone wrote in `/usr/lib/firmware/updates` is there
   (the kernel mounts the volume's directory into the tree); the shell
   is `dash`, `dpkg --audit` is clean, 69 of 69 packages are
   `ii`; a package fetched with `apt-helper` and installed from the
   file; the tests' self-contained .NET program run under Debian's own C
   library; `apt-get` against a small archive the script makes (update,
   install with a dependency, upgrade, removal, `autoremove --purge`).
   With the archive (`session-userland-apt.txt`): an `InRelease` with one
   letter changed refused as not signed; the packages of
   `tools/archive/names.txt` installed, each served once and no other
   asked for, with the time it took and the volume's use shown; `curl`,
   `python3`, `ssh`, `vi`, `man` and the certificate bundle at work;
   `curl` held to a profile in `/etc/myos/profiles` (the host's port and
   the "command" profile's files, as user 0), then to another port only,
   while `apt` reinstalls it; the first desktop's packages: `foot`,
   `sway`, `seatd` and `evtest` say their versions, `grim`,
   `wayland-info` and `wtype` their usage, `wlr-randr` that there is no
   compositor, every library `sway` links found and none of Mesa's
   drivers or LLVM among them, and what their scripts made (fontconfig's
   fonts, shared-mime-info's and gdk-pixbuf's caches, seatd's run-level
   links) there; Debian's `wpa_supplicant` on the virtual radio's
   `wlan0` (`session-userland-wifi.txt`, the radio pair plugged in by
   `opt/myos/wifi`) joining the test's access point (`/test/wifi_ap`)
   with WPA2-PSK and WPA3-SAE with management frames required (the AP
   asking for an anti-clogging token, then sending forged and
   unprotected deauthentications, which `wpa_supplicant` checks by SA
   Query and stays), each time `wlan0`'s address from the AP's server
   by the kernel's DHCP once joined (as `wpa_cli status` says it) and a
   TCP echo to the AP from bash, and a wrong passphrase failing at the
   4-way handshake (each access point set up before `wpa_supplicant`
   starts; an archive short of a package of its list fails the
   scenario); `su` and `sudo` with a password typed on a
   pseudo-terminal; D-Bus's own `test-dbus-daemon` and
   `test-uid-permissions`; GLib's watch of a child through a pidfd;
   `sshd` started and asked for its key by `ssh-keyscan` (its host keys
   made with `ssh-keygen -A`: the package's own script makes none under
   MyOS); a `git` repository made, cloned and pulled; `libc6` upgraded
   at the archive's later snapshot under a running `sleep`; and Debian's
   `dpkg --root` installing the 69 packages and `vim-tiny` into an empty
   tree (`MYOS_USERLAND_ROOT=all`, `session-userland-root-more.txt`,
   also into one on a `tmpfs` and through a bind). With `openssl`
   (`session-userland-tls.txt`): `curl` refuses the host until its
   certificate is added by `update-ca-certificates`. The boot ends with
   `userland remove debian` answered `n`, then `--yes`, which writes the
   mark `/var/lib/myos/userland.remove`. With the archive one more boot
   comes before that (`session-userland-restart.txt`): everything is
   there after the restart, and `apt` removes `git`.
6. **The removal** (`userland_install` again,
   `session-userland-removed.txt`): the kernel lays the volume's root
   over the image, `userland` removes the marked tree before the first
   prompt, the files in `/root` and MyOS's `/etc` stay, and the volume
   has at most 1 MiB less free than it had empty. Then the install anew:
   with KVM all of Debian again and a seventh boot into it
   (`session-userland-again.txt`); under the emulator the three tiny
   packages (`MYOS_USERLAND_AGAIN=full` or `=tiny` asks for either).

Each boot's lines of the server's log are kept beside its serial log
(`zig-out/test/<boot>/served.log`). The network of the boot into Debian
as QEMU's card saw it is kept as `zig-out/test/userland_debian/net.pcap`
when its checks fail (`MYOS_USERLAND_PCAP_MAXLEN=<bytes>` keeps only the
first bytes of each frame). Where `apt-get install` fails, what apt's
http method said of the first fetches that failed is printed: apt never
tries an address again in a run once its connection failed, so its later
errors say only "Unable to connect".

**`modetest`.** The machine has a virtio keyboard and tablet and a USB
keyboard and mouse besides the display. Debian's `systemd-udevd` is
started with `--daemon` (MyOS's `init` never starts it), `udevadm
trigger` asks for every subsystem's and device's `add` event, and
`udevadm settle` waits until its workers have handled them; two
`udevadm monitor`s listen meanwhile, one for the kernel's events and
udev's, one for the drm subsystem alone (its socket filter). Each event
device's `ID_INPUT` properties are printed, and `udevadm info
/dev/dri/card0` is udev's own look at the card: systemd walks its path
in `/sys` with each part opened by `O_PATH` and no link followed, and
starts its pager with `PR_SET_PDEATHSIG` (`SYSTEMD_PAGER=tee`: the
console is a terminal, and a pager that waits for a key would hold the
session). `modetest -M
simpledrm -s 35@33:<mode>` is held until Enter while the host takes
QEMU's picture of the screen (`#screendump` in a session: QMP's
`screendump`, a PPM); then the same with `-v` (page flips), then in the
background with a panic forced through the test kernel's call about the
screen, which holds QEMU after the report (`MYOS_HALT_HELD`) until the
host has its last picture. `tools/screen-check` makes libdrm's patterns
for the picture's size from libdrm's own rules, so no image is kept as a
reference: every pixel of the first and third picture is the SMPTE
pattern's, of the second the SMPTE pattern's or the plain one's, and in
the last every 8x16 cell is the pattern's untouched or the console's two
colours, with at least ten rows of text read off it with the console's
font, each a line of the serial log.

**`desktop`** boots as `modetest` does, with the virtio keyboard and
tablet bound to the display (`-vga none -device VGA,id=video0`, each
with `display=video0`), so keys QMP addresses to the display reach
them and the rest go to the USB keyboard and mouse; `#keys DEVICE
KEY...` in a session presses keys by QEMU's names (`shift+KEY` with
Shift held, `rel:x:N` a move). `evtest`, unmodified, shows a key on the virtio
keyboard, Right Ctrl on the USB keyboard (a key with no character: the
USB keyboard types into the console's terminal too) and a move of the
USB mouse, each on its own device only. `seatd` runs with
`SEATD_VTBOUND=0` and sway with `WLR_RENDERER=pixman` and
`LIBSEAT_BACKEND=seatd`; each wait is a poll with a deadline. The
command typed into foot (`echo typed in foot | tee /tmp/typed`) shows
the keys went through libinput and sway to the focused window, and its
file that the shell ran it. The keys are typed with `#keys-seen`: the
second foot's shell reads through `tee` with the terminal not taking
whole lines (`stty -icanon`), a loop in the serial shell says "seen N"
as each character lands in `tee`'s file, and the host sends the next
key only then. Typed faster than an emulated guest reads, the keys fill
sway's ring of the device (64 events, 16 keys, as Linux sizes it for a
keyboard), and the ring's overflow (`SYN_DROPPED`, which libinput
answers by dropping events until it has resynchronized) loses a run of
keys, as it would on Linux; that was seen under TCG with the guest
busy. What arrived is checked whole, and an `evtest` beside sway must
have every key pressed and let go with nothing dropped. `tools/screen-check desktop` needs no
reference picture: it finds sway's bar at the top (its colour from
Debian's configuration) with the focused workspace's button, counts
the windows by their title bars, checks the focused window's width
against the screen's share of one, and with `echo` finds a line of
text in the focused terminal drawn again, pixel for pixel, further
right in the line above it: the command's output under the command
itself. The first picture is kept as `desktop.png` beside the log
where the host has ImageMagick.

Then clients that draw with Mesa's CPU renderers: `vkcube --wsi
wayland` on lavapipe (Vulkan's Wayland surface; the device it selects is
named after llvmpipe, and `vulkaninfo --summary` says it is the CPU's,
Mesa's llvmpipe driver), focused beside the terminal; then
`glmark2-es2-wayland` with three scenes (build, texture and phong
shading, of 3, 5 and 3 seconds) on llvmpipe, its `GL_RENDERER` and its
score, which the scenario prints as a note. Of each client the host
takes a picture and three more a second apart, glmark2's once its
second scene is set up (it prints the scene's name then; on an emulated
CPU the setup takes seconds, with nothing drawn meanwhile).
`tools/screen-check frame` holds them to frames a client rendered:
below the focused window's title bar and within its borders, 64
colours or more in the first, and one of the three after it other in
one pixel in a hundred or more there. A slow renderer may draw nothing
new for a second; a client that stopped draws nothing new in three.
Colours alone tell no frame from text (glmark2's grey horse has some
250, a terminal's few lines some 150); a terminal does not move between
two pictures, a scene does.

**`apt`** has the test kernel's `apt` scenario: as `seed`, with the
network configured by DHCP before `init`. Its session runs `dpkg
--configure -a`, `apt-get update`, installs of `less`, `tree`, `curl`,
`adduser`, `openssh-server` and `git`, each run, a reinstall of `libc6`
and a removal. With `-fw_cfg name=opt/myos/trace,string=unknown` (or
`errors`, or `unknown+errors`) through `MYOS_QEMU_EXTRA`, the kernel
says on the serial line what programs asked for and did not get: how to
find what a new program still needs.

A session file is typed a line at a time, each when the shell's prompt
is there. It begins with `#login NAME [PASSWORD]`: `init` starts
MyOS's `login` on the console at boot and after each session, and the
line answers it, NAME when it asks for a name and the password when it
asks for that (without one, the test image's: `tests/image/passwords`,
whose accounts, root and the person `test`, only the test image has),
as root where the scenario needs root. `#wait N` pauses, `#until TEXT` waits for what a command says,
`#type TEXT` types a line with no prompt waited for (a name and a
password `login` asks for), and `#screendump NAME` takes a picture of
the screen. Each boot that types a session prints how long it took
(`  SCENARIO, boot NAME: N s`), so that a run that passes but has grown
slower shows where. When QEMU exits before the session is all typed (a
crash, or its time limit), every wait ends at once and the rest is not
typed: a line `QEMU exited (status N): the session stops before: LINE`
says so, and the scenario fails on that status in seconds.

Limits in seconds, each with a variable:

| Variable | Default | What it limits |
| --- | --- | --- |
| `MYOS_QEMU_TIMEOUT` | 600 | A boot of any scenario without a limit of its own: ended as hung |
| `MYOS_PROMPT_TIMEOUT` | 60; 300 in `seed`, 420 in `userland`'s boots with `dpkg`, 600 in `modetest`, 900 in `apt`, 1800 in `debian` | How long a prompt, or an `#until`, is waited for (in `seed` the first prompt comes when the seed is unpacked); the line is typed anyway then, and a `note:` line on the output names the scenario, the boot, what was waited for, how long, and the line |
| `MYOS_USERLAND_TIMEOUT` | 600; 1200 in `modetest` | A boot of `userland` with `dpkg`, and `modetest`'s |
| `MYOS_APT_TIMEOUT` | 1800 | A boot of `apt` |
| `MYOS_DEBIAN_TIMEOUT` | 3600 | A boot of `debian` |

### What every boot has

Every boot has Intel's IOMMU (`-device intel-iommu,intremap=off`, or
what its scenario names instead), and every boot with virtio-net has it
modern-only with its DMA through the IOMMU (`disable-legacy=on,
iommu_platform=on`): its driver is a process, which drives a device
only behind an IOMMU. The card's driver started, attached and (in a
whole run of the suites) started again after the case that kills it
are in the boot log, which the script checks.

The suites have a network card on QEMU's user networking, and a peer on
the host (`tools/net-peer`, started by the script for each suite boot;
built by `zig build`): an echo server the kernel connects to, whose port it is
told through fw_cfg, and a caller that connects to a host port QEMU
forwards to the guest's port 8080. On the kernel's word it also floods
the guest with datagrams ("flood N SIZE" to its UDP echo port), sends a
stream ("source"), and takes the card's link down and up again
("link-cycle MS") through QEMU's monitor, which listens for it (QMP) on
a port the peer chose. The script checks what the peer saw
(`zig-out/test/<scenario>/peer.log`) as well as what the kernel reports.

Every boot has an NVMe disk: a copy of `zig-out/disk/nvme-test.img`
(96 MiB, sparse), which `zig build` makes with the tools: a GPT of four
partitions whose first and last blocks are marked (`tools/mkgpt`), the
second made a FAT32 volume (`tools/mkfat`, from `tests/fixtures/fat`),
the third an EROFS volume (`tools/mkerofs`, from `tests/fixtures/erofs`,
a program and generated files, some compressed with LZ4 under
`data/z`) and the fourth a myfs volume (`tools/mkfs-myfs`, from
`tests/fixtures/myfs`). The suites use it as the block device `nvme0n1`,
as its partitions `nvme0n1p1` to `nvme0n1p4`, which the kernel found at
boot once the disk's driver, a process behind QEMU's IOMMU
(which every scenario but `poweroff` has), had attached, and through the filesystems on them; the comment above `make_gpt`
in `build.zig` says which blocks are where.

QEMU's controller does not fail commands or lose completions when asked,
so the NVMe driver can be told to (`nvme_target.zig`): to change the
status of the next completions of reads and writes at a given block, or
to take them off the queue and forget them; to hold back the doorbell of
I/O commands, so they never start; to reset the controller now; and to
fail the reset after the controller has stopped. The cases that use them
lower the timeouts to 50 to 150 ms and check the driver's counters
(`retries`, `aborts`, `resets`, `failures`) besides the data. It is told
so through eight
words of the header it shares with the kernel (`BlockCounters.test_control`:
the fault, its block, status and count, the held doorbell, the failed
reset, the timeout, a reset asked for), which only the test kernel
writes (`pcblock.setTestControl` does not compile in another kernel) and
only the driver's test build reads (`/test/nvmedrv`, built with
`nvme_options.faults`; the test kernel starts it in place of
`/usr/lib/myos/drivers/nvme`, which has no code for them). It says it
has taken them in with a counter of its own, which the cases wait for.

The scenarios boot through QEMU's BIOS by default. `MYOS_UEFI=1` boots
them under UEFI instead: QEMU is given OVMF's firmware as two pflash
drives (the code read-only, the VARS a fresh copy for every boot, as a
machine that never booted before), and OVMF boots the ISO's El Torito
UEFI image (`boot/limine/limine-uefi-cd.bin`, which `scripts/build.sh`
puts there). The firmware images are found in the common places of them
(`/usr/share/OVMF` and the like) or named by `MYOS_OVMF_CODE` and
`MYOS_OVMF_VARS`. The serial log then holds the firmware's own lines and
the escape sequences it leaves on them, which the clean log's
normalization strips (the raw log keeps everything).

The scenarios that boot, do one thing and end (the panics and faults) are
booted at once, as many at a time as the host has CPUs: they measure no
time. The suites and the shell session are booted one at a time: their
cases time things, and a busy host would show in them.

After the scenarios the script compares where the kernel was loaded in each
boot (the test kernel prints `MYOS_KERNEL_SLIDE`): with KASLR the addresses
must not all be the same.

Run a subset with `scripts/test-qemu.sh tests panic` (after `zig build test-kernel`
and `zig build`), or all but some with `scripts/test-qemu.sh --except tests
tests_smp`. The script packages the test image first
(`scripts/build.sh --package-test`); `MYOS_TEST_PREBUILT=1` boots the one
packaged last instead, which is how CI boots one image in several jobs.
A boot that takes longer than 600 s (or `MYOS_QEMU_TIMEOUT` seconds) is
ended as hung. A suite takes a few minutes under emulation and about a
minute with KVM.

Run one case, or one many times in a boot, to chase a failure that comes
now and then: `MYOS_TEST_CASES="sockets: listen*40" scripts/test-qemu.sh
tests_kvm` runs only the cases whose name has `sockets: listen` in it, 40
times each (`PART` alone: once). The checks of a whole run's output are
left out then; a failing case still fails the scenario.

Each scenario keeps its logs in `zig-out/test/<scenario>/serial.log` (raw) and
`serial-clean.log` (CR removed). When a check fails, the script prints the
serial log; CI uploads the logs of a failed job as the
`serial-logs-<mode>-<part>` artifact ([CI](#ci)).

In the test kernel, `root.halt()` and the panic handler exit QEMU with status
1 (host status 3) instead of hanging, so crashes end the run immediately.

### A failure seen once

What works for failures seen once in CI and never on the development
machine (four emulated CPUs, a loaded runner):

- Run the case alone many times, and also with its neighbours in the
  suite (`MYOS_TEST_CASES="thread"`): some failures need what the case
  before left behind.
- Hold QEMU to one host CPU (`taskset -c 0`), with busy loops on that CPU
  beside it, to stop virtual CPUs the way a loaded runner does.
- Make the check print what it measured before guessing: most of these
  failures are a check that took two readings for one moment, or a race
  of a few microseconds that a stopped virtual CPU widens.
- Run the case in the first of its two runs too: a case that runs a
  program twice to compare memory often looks only at the second exit
  status, and the first one's failures go unseen.
- A failure that is explained but not reproduced says so in the commit,
  and the check stays loud enough to say more the next time.
- A case that takes more than 90 s is stopped by the test watchdog, and
  its report says where every CPU was, where every kernel thread and
  every sleeping thread of a program waits in the kernel, what each NVMe
  queue has in flight and who took its completions (its interrupt, or a
  waiter that looked after a second: many of the second kind mean
  interrupts or wake-ups came late), and TCP's table.

### Tests and several CPUs

An in-kernel test runs with every CPU taking threads: the threads it
starts, and the programs, are spread over the machine, and the test itself
may be on a different CPU after every switch. So:

- What a test's threads share is atomic or under a lock; turning
  interrupts off protects nothing from another CPU.
- A thread that has finished its work is not gone yet. It still has to
  exit, its CPU has to leave its stack, and some CPU has to free it at its
  next switch. A test that compares memory before and after waits for that
  first: `helpers.quiesce()` (which `waitForDone` and `runProgram` include)
  returns when every thread the test case started has been freed.
- A thread or program that was just started may already be running, or
  finished, on another CPU. A test that needs an order of events arranges
  it (a program that waits for a key, a flag the threads wait for).

A few tests cannot work that way, and say so with `.alone = true` and the
reason in the case list of `tests/kernel/main.zig`: the runner
parks the other CPUs while they run (`thread.setParked`). Among what they
check: the exact interleaving of two threads, the order woken threads run in, one CPU's CR3
loads, switches and halts, the state of the other CPUs while parked, and
what happens when every page allocation in the machine fails.

Some tests exist for several CPUs in particular:

- programs on every CPU at once (extended state, long syscalls, a crash,
  fresh memory), ending with memory as it was;
- the kernel's shared parts from every CPU at once: page allocator, heap,
  kernel stacks, a spinlock, a mutex, a wait queue with timeouts;
- a kernel page read on every CPU, then unmapped and replaced: no CPU may
  see the old page;
- one address space changed by four threads at once (`/test/vmrace`), and
  a device mapping read on three CPUs while it is unmapped: its memory,
  given to another program as the last hold goes, is never reached
  (`/test/vmrace device`);
- eight processes doing file I/O on `/tmp`, myfs and FAT32 at once, and
  over TCP (`/test/iostress`);
- the scheduler's rules between CPUs (a woken thread preempting a busy
  CPU, a timer fired by the CPU it was armed on).

With one CPU everything runs the same way, without the parallelism.

Tests that pass under the emulator can fail on a real CPU, and the other
way round: the emulator runs one instruction at a time per CPU and lets
some things stand that hardware does not (a reserved bit written as 0
reads back as 0). Run `scripts/test-qemu.sh tests_kvm` when you change
anything that several CPUs share.

Under KVM the clock is the TSC where KVM says it keeps the virtual CPUs'
TSCs in step, which a host with a TSC it trusts does, and kvmclock where
it does not (`src/kernel/clock.zig`). `tests_kvm` checks kvmclock either
way (the case "clocks: kvmclock under KVM ..."); to run everything with
kvmclock as the clock, as on a host without that word (CI's nested
runners may be one), hide it:
`MYOS_QEMU_EXTRA="-cpu host,+invtsc,kvmclock-stable-bit=off" scripts/test-qemu.sh tests_kvm`
(the later `-cpu` wins). The boot log says which clock it is.

Under the emulator (`-cpu max`, no invariant TSC) the clock is the TSC
too, watched against the HPET as Linux watches it; the case "clocks:
the TSC left for the HPET ..." makes the watch see it part and checks
the change while a program reads the clock. Where the TSC is not
watched (`tests_kvm`, `hpet_off`) that case has nothing to check.

### Poisoned memory, and what it costs under the emulator

The test kernel (and every Debug build, `-Dpoison`) fills freed heap
memory with `0xDD` and checks it when it is handed out again, so a
write after a free panics and names the byte. A block up to two pages
(`heap.POISON_ALL_MAX`, 8 KiB, the largest Linux's slab caches serve)
is filled and checked all through. A larger one is filled for 256 bytes
at each end (`POISON_EDGE`), and its interior is raw: not checked when
it is handed out again, as Linux does not poison its large blocks
either. A free chunk keeps where its raw bytes are, as one range
(`src/kernel/heap_free.zig`), and what is cut from it is checked
everywhere outside that range: a small block freed beside a large one
and merged into its chunk is still checked all through. Two raw ranges
go into one chunk only where nothing but the poisoned ends of two large
blocks lies between them; with more between, the two chunks stay side
by side, unmerged, until one of them is cut. What is left of a chunk a
block was cut from is not filled again: it is poison already, or raw. A
free and an allocation therefore cost at most a fixed amount whatever
the size ("poisoning a large heap block costs a bounded amount" counts
the bytes on its own CPU, `heap.poisonBytesHere`, and has the checks
find a byte written after a free, `heap.writeAfterFreeFound`). Small
blocks lose nothing (`tests/host/heap_free_test.zig`).

A TCP connection's buffers are taken with `rawAlloc` and `rawFree`:
`Allocator.alloc` and `free` fill a block with `undefined`'s `0xAA` in a
safe build, 256 KiB more for each connection. The release kernel does not
poison at all.

Why the cost is bounded: QEMU's emulator does not chain a translation
block that crosses a page, so a build in which `memset`'s inner loop
happens to straddle a 4 KiB boundary runs that loop several times slower,
and which build straddles is chance (where the linker puts the loop). A
case that fills or checks hundreds of megabytes then runs into its
watchdog on a loaded host. A case should not spend its time in one loop
the emulator may run slowly.

### Adding a scenario

1. Add a `noinline fn scenarioX() void` to `tests/kernel/main.zig` and dispatch
   to it in `run`.
2. Add a `X)` case to `run_scenario` in `scripts/test-qemu.sh` with its expected exit
   status (`expect_status`) and output (`expect_line`), and add it to the
   default list (`all_scenarios`). CI boots it in each mode's `others` job,
   which runs all but the long suites. A long suite that is to have a job
   of its own goes into the `qemu` job's matrix in
   `.github/workflows/ci.yml` and into that job's `--except` list; a
   scenario for ReleaseSafe's own parts (`userland`, `desktop`, `gpu`)
   into the list of them in the step that runs the scenarios, which
   ReleaseSafe's `others` leaves out.
3. Document it in the table above.

## Stack frame check

A kernel stack is 16 KiB with one unmapped guard page below it
([decisions](decisions.md#the-kernel-stack-is-16-kib)). A function
whose stack frame is smaller than a page cannot move the stack pointer past
the guard without touching it, so `zig build check-frames` (run by
`zig build test` and by CI in every build mode) makes sure all of them are:

- `scripts/check-frames.sh` disassembles `kernel.elf` and `kernel-test.elf`
  as built (not the installed copies) with `objdump` and reads each
  function's frame size from its prologue.
- A frame over 4088 bytes fails the build. A frame over 2048 bytes prints a
  warning.
- A frame over 2048 bytes in the kernel's own code (functions named
  `kernel.*`, `arch.*`, `drivers.*`, `firmware.*`, `boot.*`, and myfs's
  `volume.*`, `tree.*`, `space.*`, `format.*`, `check.*`) fails too: frames
  add up along a call chain, and the deepest paths are a dozen frames of the
  kernel's own. The standard library's (`hash.wyhash`, `mem.findPos` for
  `indexOf`) and the tests' own only warn.
- A function over the limit that nothing in the disassembly refers to is
  only noted. These are library routines the linker kept in Debug builds
  (compiler-rt's big-integer division); calling one makes the check fail.
- The thirty functions on the deepest paths (`openNamed`, `Walker.next`,
  `vfs.walk`, `Path.fromWalkInto`, `createOnce`, `objectRead`,
  `sysGetdents64`, `sysMount`, `heap_free.insertRaw`, ...) each have a
  ceiling of their own in `scripts/frame-ceilings.txt`: a frame over it
  fails, naming the function, its frame and its ceiling, and so does a
  listed function that is no longer in the kernel (renamed or inlined), so
  the list cannot rot. A ceiling is the frame as measured in a plain Debug
  build plus about 10% (at least 32 bytes, a multiple of 16).
- The ceilings apply to the build they were measured in. Each line names
  its build: Zig's optimize mode with a mark for each kernel option off its
  default (`Debug`, `Debug+bench`, `ReleaseSafe+bench`,
  `Debug+stack-probe`: `framesMode` in `build.zig`). All lines are
  `Debug`'s, so the release builds and the `-Dbench` and `-Dstack-probe`
  builds read none of them. The kernel and the test kernel are both held
  to them (their frames are the same).
- The kernels `tools/bench` measures are builds of their own (`-Dbench`:
  the profiler of `src/kernel/profile.zig` in them, the test kernel
  without its poisoning and stack measuring), and LLVM inlines differently
  in them. So CI's ReleaseSafe build checks them too, with `zig build
  check-frames -Doptimize=ReleaseSafe -Dbench=true`, which builds them
  without installing them in place of the others.

The limits can be changed with `MYOS_FRAME_HARD_LIMIT`,
`MYOS_FRAME_KERNEL_LIMIT` and `MYOS_FRAME_SOFT_LIMIT`.
`scripts/test-check-frames.sh` tests the script itself against
hand-written disassembly, the ceilings too (at, over and under one, a
generic instance, a listed function that is missing, a list for another
build).

If the check fails, move the large local to the heap or to static
storage, or pass large structs by pointer. Typical causes: a buffer
declared as a local (the tests share `page_buf` in `tests/kernel/main.zig`
for this), an `inline for` with many iterations in a Debug build, and
standard-library helpers with big internal buffers (`std.debug.panic`; use
`kernel.debug.panic.panicFmt`; `std.mem.sort`'s block sort keeps up to
12 KiB on the stack, so the profiler has a heap sort of its own,
`src/kernel/profile_sort.zig`).

To change a ceiling on purpose: measure the function's frame (`objdump -d`
of `zig-out/bin/kernel.elf`, its largest `sub $N,%rsp`), set the ceiling
the same way, and say why in the commit. A frame that grew for no good
reason is split instead ([below](#what-makes-a-debug-frame-large)). A
function newly on a deepest path gets a line the same way.

### How deep the stacks go

The frame check bounds one function; total stack depth is measured at run
time. The test kernel records the high-water mark of every kernel stack
(`-Dstack-usage`, see [debugging](debugging.md)): of the threads that
exited, and, before the peak is printed, of each stack still in use
(`kstack.recordAll`: the page cache's syncer, myfs's committer, the boot
thread and the others that never exit).

| Line | What it is | Limit |
| --- | --- | --- |
| `MYOS_STACK_PEAK` | The deepest any kernel stack went | 13312 of 16384 bytes: the suites and the Debian scenarios' boots fail over it |
| `MYOS_STACK_PEAK_GROWING` | The peak had the allocation at the deepest point grown the heap | The same |
| `MYOS_IRQ_STACK_PEAK` | The deepest a CPU's interrupt stack went | The same |
| `MYOS_IST_PEAK` | The deepest an emergency stack went | Three quarters of its 4096 bytes |
| `MYOS_ALLOC_DEPTH` | How deep an allocation goes from its caller's frame: a small block from the CPU's cache, one that needs a new slab, a large block that fits what is free, and one the heap grows for | Printed |

Before the limit, `tests_kvm` prints a note, and does not fail, when its
`MYOS_STACK_PEAK` is over 11300 bytes (`MYOS_STACK_NOTE_AT` changes
that). The KVM run only: it is the run made before each pull request and
in CI's `tests_kvm` jobs alike, and measures the same in both. The
emulator's runs (`tests`, `tests_smp`) measure some 500 bytes more and
vary with the host's CPU, and the boots of the `userland` scenario go
down other paths, so a threshold there would either print on every run or
say nothing the KVM run does not.

Where the peak stands, in a Debug build under KVM: 10336 bytes for the
suite (10912 had the deepest allocation grown the heap) and 10824 for
`userland`'s boot into Debian. A release build's frames are about half
the size. Which path is deepest changes from run to run, by what is
cached.

How deep an allocation goes depends on the heap's state, which depends on
what ran before; that is what `MYOS_STACK_PEAK_GROWING` is for. The case
"how deep an allocation that grows the heap goes" measures the four kinds,
and the peak is printed again with the larger difference added. The heap
is kept ahead of need so that a new slab is taken ready, and what is left
when it is not (the search of the free list, the pages mapped) runs on the
CPU's interrupt stack ([architecture](architecture.md)); the case "the
heap is kept ahead of need" drives the stock of slabs under its low mark
and sees it filled again with nothing grown under an allocation. A free
at the deepest point is not measured this way.

An interrupt that preempts a thread at its deepest adds about a kilobyte
on the thread's stack.

The deepest paths are calls into a filesystem on a disk through the
overlay, read cold. Two cases make them, on a myfs volume whose tree has
two levels, mounted again with the page cache emptied before each call:

- "system image: execve of a program with an interpreter and of a
  script, statx, statfs, openat, an openat that makes a file and a
  faccessat of a path in a page of a file mapped private, faulted in,
  through the overlay into a myfs volume and into a directory of one,
  read cold" (`image_cases.coldCase` with the volume as the overlay's
  top, and `coldTreeCase` with a directory of it as the top, as a Debian
  tree on the state has it). It also unlinks a file of 250 extents and
  renames a file over another such: freeing their blocks empties leaves
  of the tree and merges what is left with a neighbour, read for it. The
  `faccessat` (`/test/exec mapped`) takes its path from the last page of
  another file of 250 extents, mapped private: the page faults in while
  the path is copied, and is read into the page cache through myfs, whose
  extent for it is in a leaf of the tree no lookup read, so the leaf is
  read through the device's pages in the cache below the file's. That is
  the path a library's page takes under Debian's `apt-get`, and the
  deepest of the suite. It also sets times with `utimensat` (`/test/exec
  utimens`, `/test/utimes`) of the volume's files and of the image's,
  which the overlay copies up first, with the directories above them:
  the calls `dpkg` makes of every file it unpacks.
- "myfs: files left open and nameless by a crash are freed by the next
  mount, read cold, on the committer's stack" (`myfs_cases.crashOrphans`:
  240 files opened and unlinked, the power cut, the mount; freeing them
  merges nodes of the tree, which reads their neighbours).

To see where the depth of a path comes from, build the test kernel with
`-Dstack-probe` ([debugging](debugging.md)), which lists the deepest path
of each system call with every frame's size.
[Development](development.md#room-on-the-kernel-stack) has the deepest
chains written down frame by frame.

### What makes a Debug frame large

A Debug build inlines nothing and reuses no stack slot:

- Every value of every statement gets a slot of its own: each call's
  result, each optional and each error union. Every arm of a `switch` and
  every place a function returns (with a copy of each `defer` and
  `errdefer`) keeps its temporaries in the one frame.
- A function that does three things one after another has the frames of
  all three under whichever calls deepest.
- A structure returned or passed by value is a copy in each frame it
  passes through, two or three times where a union of one is taken apart
  with `switch`. A filesystem's table (`vfs.Fs`, 384 bytes) passed by
  value likewise.
- Some leaves of the standard library are large only there: `std.mem.eql`
  and `startsWith` 1040 bytes, Wyhash (any `std.AutoHashMap`) 3600,
  `std.fmt.parseInt` 740, `std.fmt.bufPrint` of a number 1860 to the last
  write.

What the kernel does about it, none of it a function taken out of line in
a release build:

- Results go through out-pointers (`statAt`, `faultLocked`, `buildImage`;
  down myfs's tree `findInto`, `findEntryInto`, `newInodeInto`), and
  large structures and keys by pointer (`tcp.write`'s `Segment`, signal
  frames built in place, `process.Exec` in place of six slices).
- A function whose arms each need their own temporaries hands each arm to
  a function of its own (`dispatchCall`, `openNamed`, `interruptHandler`,
  `mmap`); one with many returns and a `defer` has its body in a callee
  (`faultLocked`).
- What is done before or after a deep call, and is not needed during it,
  goes into a function that has returned by then or starts after it
  (`Head.fill` in `cpuinfo.format`, `tcp.writeHeader`, `Tree.put` and
  `putIn`, the page cache's `pinFound`, `makePage` and `copyOut`,
  `process.readScript` and `parseScript`).
- A function whose frame is under a path walk calls the walk from a frame
  that holds nothing else (`vfs.walk` and `Walker.next`, `Walk.stepIn`,
  `Path.fromFollowing` and `Path.Walking`, `process.lookupFollowing`).
  `execve` reads the program and its interpreter from frames near the top
  of the system call and builds the image after, in frames that are not
  on the stack while a file is looked up or read (`ExecFiles`).
- A path's copy from user memory is in a frame of its own
  (`rawFromUser`), and so is the fill of a mapped file's page
  (`user_memory.fillObject`); the page cache's `fill` reads the page
  itself (`readMade`), so the frames that make a page are not under the
  filesystem's read.
- Buffers that were locals are on the heap: the tree's path of steps,
  `lookupFollowing`'s names, `open`'s file (made before what it opens, as
  Linux's `alloc_empty_file`).
- The steps of a walk taken per name or per call (`Walker`,
  `Walk.beforeAsking` and `afterAsking`, `Path.Walking`) are not
  `noinline`: a Debug build inlines nothing, so they are frames of their
  own there, and a release build, whose frames are small, inlines them.
  `@call(.never_inline, ...)` is no way to say "only in Debug": a Debug
  build keeps the arguments' tuple as one more copy in the caller's
  frame, with any modifier. Where a release build is to inline what a
  Debug build calls, the call is written twice, plain under
  `small_frames` and `@call(.always_inline, ...)` else (`Path.fromWalk`
  and `fromWalkInto`, the walk's steps).
- What a call through an overlay does before its deepest step is done
  in a function that has returned by then: the directory a file or link
  copied up goes into is made from a frame that holds nothing else
  (`overlay.copyFile`, `copyLink`), and `utimensat` reads its arguments
  and checks its permission in functions of their own (`Utimens.make`,
  `utimensRefused`).
- Where a large leaf of the standard library is at the bottom of a deep
  path, a loop stands in its place: in a Debug build alone for
  `names_core.sameBytes`, `tar.same` and `fatfs.NumberMap`, and in every
  build for `sysfs.same`.
- Error return traces are off in the kernel (`error_tracing = false`):
  nothing prints them, and every entry point would keep a buffer of 32
  addresses for one.
- Work that would be deep under a caller is given to a thread with a
  stack of its own: the orphans a mount finds are freed by the committer
  while the mount waits ([persistence](persistence.md#the-orphan-list)).

## Model checks

The kernel's blocking protocols (sleeping and waking, the context switch
and idling, timeouts, the mutex and the reader-writer lock, a request
ended while its submitter cancels it) and its lock-free ones (the cache
of names' grace period, a directory's permission bits kept for the walk,
the hold a path walk takes of a mount against its unmount, and
`pivot_root` beside a walk, a fork and a narrowing in another process of
its table) are checked as models. A model
describes a protocol as a handful of variables and steps;
`tools/modelcheck/modelcheck.zig` tries the steps in every order they can
happen and reports an invariant that breaks, a state where nothing can move
although the model is not finished (a deadlock or a lost wake-up), or a
state from which it can never finish, with the shortest sequence of steps
that leads there.

- The models are in `tests/models/`, one file a protocol (`sleep_wake.zig`,
  `timeout.zig`, `mutex.zig`, `rwlock.zig`, `request.zig`,
  `names_grace.zig`, `attrs_kept.zig`, `mount_pin.zig`, `pivot.zig`);
  [locking](locking.md#what-has-been-checked) says what each shows.
- `zig build check-models` runs them and the checker's own tests. It is part
  of `zig build test` and CI, and takes a second or two.
- Every rule a protocol depends on can be switched off in its model
  (`Config`), and `tests/models/main.zig` has a test that expects the
  failure that follows. Add such a test with every rule: a model that
  cannot fail proves nothing.
- A model is not the code. When the code it names changes, change the model.
- The models take one step at a time in one order of all of them, as if
  every store were seen at once (`attrs_kept.zig` too: all it models
  is written with locked instructions), except `names_grace.zig` and
  `mount_pin.zig`, which model
  x86's store buffers: a plain store waits in its CPU's buffer while the
  CPU's later loads go first, until the buffer empties (a step of its
  own) or a locked instruction empties it. A protocol whose safety rests
  on the order of a store and a later load of another address needs that:
  threaded host tests hit such a bug only now and then.

## Syscall dispatch check

The normal kernel calls its syscall dispatcher directly. Only the test
kernel reaches it through a pointer (`arch.syscall.setHandler`), so that
tests can watch and alter syscalls; in the normal kernel such a pointer
would be one more thing a stray write could redirect, and an indirect branch
on every syscall. `zig build check-dispatch` (run by `zig build test` and by
CI in every build mode) looks in the symbol tables: `scripts/check-dispatch.sh`
fails if `kernel.elf` has the pointer, and also if `kernel-test.elf` does
not, since then the check is looking for the wrong name.

## Adding in-kernel tests

All test code lives in `tests/kernel/`; the only hooks in `src/main.zig` are
the call to `run` after boot and the QEMU exit in `halt` and the panic handler.
The tests reach the kernel through `@import("root")` (for example
`root.kernel.pmm`), never by importing a kernel file by path: that would
create a second copy of the module and its global state. To add a test:

1. If it needs to poke at kernel internals, add a helper to
   `tests/kernel/helpers.zig`. A kernel declaration it needs may have to
   become `pub`.
2. Write `fn myTest() TestError!void` in `tests/kernel/main.zig` using
   `check(...)`.
3. Add it to the `cases` list in `runCases`.

The thread that runs the tests has interrupts off unless a test turns them
on (`helpers.enableInterrupts`), which tests of preemption, sleeping and
interrupt state do. A helper that starts a process and wants its result
calls `process.wait`; one that does not calls `process.release`.

A TCP case over loopback that gives its client a local port of its own
takes one below `tcp.PORT_FIRST` (32768): listeners get their ports
from 32768-60999 (`tcpFreePort`), and a client whose local port is the
listener's own takes its own SYN and opens onto itself, as on Linux,
with nothing for the listener to accept.

## User-mode test programs

Programs in `tests/user/` run in ring 3 and test the kernel from the
outside. Each says at its top what it checks, in full; the table is one
line for each. The build installs each as `zig-out/bin/test-<name>.elf`
(the list is in `build.zig`), and `scripts/build.sh --package-test` puts
them in the test initrd as `/test/<name>`. In-kernel tests run them with
`helpers.runProgram("/test/<name>")`, which returns the exit status (255
if the kernel killed the process for a fault), or two copies at once with
`helpers.runPair`, for tests that need processes to interleave. A program
exits with 0, or with the number of its first failing check.

Three files are shared and are no programs: `lib.zig` (the runtime:
system call wrappers, `print`, a panic handler), `checked.zig` (a syscall
wrapper that checks what the kernel does to the caller's registers) and
`fpu_regs.zig` (loading and storing the whole extended state).

The entry to the kernel, and faults:

| Program | What it checks |
| --- | --- |
| `syscalls` | The kernel validates syscall buffers and descriptors, and every failure returns its own Linux error number |
| `errors` | Every system call MyOS implements, with arguments for which Linux's manual pages document the result: one table, a row a call or more |
| `user_pointers` | Unmapped, partly mapped and read-only buffers and paths: `EFAULT` or a short count, never a crash |
| `syscall_abi` | A syscall preserves every register but `rax`, `rcx` and `r11`, the flags and the stack pointer, for calls that succeed, fail, block and switch threads |
| `preempt` | Long syscalls that the timer preempts halfway, run as a pair |
| `bad_return` | Syscall returns through `iretq`, with privileged flags, and to states the CPU cannot return to (the kernel test alters the saved state) |
| `single_step` | Single-stepping into a syscall: the debug trap is delivered in ring 3 after the return, never in the kernel |
| `gs_base` | The kernel's GS base is not visible in ring 3 |
| `fsgsbase` | A program's own FS and GS base (`wrfsbase`, `wrgsbase`) kept across switches, told by `arch_prctl`, and never taken for the kernel's |
| `fpu`, `fpu_clean` | x87, SSE and AVX registers survive switches between two processes; a new process starts clean |
| `entry_regs` | General-purpose registers are zero at program start |
| `zero_pages` | Memory the program has not written (`.bss`, the unused stack) is zero, after the kernel test has filled all free memory with a pattern |
| `linux_abi` | What a Linux program relies on before `main`: the initial stack, the FS and GS base, `writev`, `ioctl`, `set_tid_address`, `exit_group` |
| `compat_abi` | What real programs found missing (Debian's busybox, `script` and tmux), each checked on its own as Linux does it |
| `fuzz` | 20 000 random syscalls from a fixed seed: the kernel survives and leaks nothing |
| `kernel_read`, `privileged`, `write_text`, `umip`, `div_zero`, `invalid_opcode` | Each fault kills only the process |
| `hello` | Prints a greeting and `/etc/motd`: what the tests run to see that programs still run |

Processes, threads, signals and time:

| Program | What it checks |
| --- | --- |
| `fork` | `fork` (copy-on-write), `wait4`, a child a signal ended, `vfork` |
| `exec` | `execve` as Linux programs use it: arguments and environment, close-on-exec, signal handlers, scripts and interpreters; `mapped`: a path taken from a page of a mapped file; `utimens`: the times of a path set to now |
| `threads` | Threads and futexes through the raw system calls |
| `robust` | Futexes in shared memory and robust mutexes: a process that ends holding one leaves it marked as its owner having died, and its waiter is woken |
| `rseq` | Restartable sequences: the CPU's number kept current, a signal inside a critical section, `fork` |
| `signals`, `sigqueue` | Signal delivery as a program sees it; real-time signals in order with their values, `rt_sigtimedwait`, `signalfd` |
| `jobs` | Stopping and continuing processes as job control does, with `wait4`'s reports and `SIGCHLD` |
| `subreaper` | `PR_SET_CHILD_SUBREAPER`: the nearest ancestor that asked adopts what its descendants leave |
| `pdeathsig` | `PR_SET_PDEATHSIG`: a child gets the signal it asked for when its parent ends, the child of a process without a parent too (`orphan`); not inherited, cleared by a change of identity |
| `pidfd` | Descriptors that refer to a process: `pidfd_open`, `poll` on one, `pidfd_send_signal`, `waitid(P_PIDFD)` |
| `recurse` | A program that starts itself until the kernel refuses: `ENOMEM` when memory runs out, `EAGAIN` at the descendant limit |
| `open_count`, `run_many` | The descriptor limit; children that have exited no longer count against the descendant limit |
| `clock`, `itimer`, `timerfd` | The clocks and sleeps from ring 3; `alarm` and the interval timers with `fork` and `execve`; timers read as descriptors |
| `clock_watch` | The monotonic clock through the vDSO while the watch over the TSC leaves it for the HPET, until the vDSO says so and 300 ms more: never back, and in order with the system call's readings around it |
| `hrtimer` | Timers at their time, not at the next tick: the timer slack (`PR_SET_TIMERSLACK`); sleeps of 200 µs, 1 ms, 3 ms and 15 ms never short, within 2 ms in the median under KVM, and not spent on the CPU; `poll`, `epoll_wait` and futex timeouts of 1 ms; a timerfd every 2 ms read for 100 ms, a read for each expiration; `setitimer` at 1 ms, once and repeating, and `alarm`'s rounding; sleeps on several CPUs 2 ms apart ending in order; a timer cancelled costing its CPU no interrupt (`/proc/interrupts`). The figures are printed; the bounds on lateness only under KVM |
| `cputime` | CPU time, each against a loop of known length: the two CPU-time clocks (a busy loop advances them by about its time, a sleep by almost nothing), another thread's and a process's clock by ID, user and system time apart in `getrusage`, `times` and `/proc/self/stat`, a child's after `wait4`, `ITIMER_VIRTUAL` and `ITIMER_PROF`, and `RLIMIT_CPU` (`SIGXCPU` at the soft limit, `SIGKILL` at the hard one) |
| `posixtimer` | POSIX timers: what `timer_create` and the rest refuse and with which error; IDs given on from the last; no `sigevent` (`SIGALRM`, the ID as value); one-shot timers, relative and absolute, on the monotonic, real-time, boot and TAI clocks, never early, within 5 ms under KVM; a repeating timer every 5 ms, each signal no earlier than the expirations it tells of; overruns while the signal is blocked, between what the times around allow, and `timer_getoverrun` the same; `SIGEV_NONE` through `timer_gettime`; `SIGEV_THREAD_ID` to a second thread; the signal from a signalfd; timers on the process's and the thread's CPU-time clocks, expiring in a busy loop, not in a sleep, never before the clock reads their time; a pending signal taken back by setting or deleting the timer; deletion while armed, and by two threads while their timers fire every 20 µs; a child ending with timers firing on several CPUs; `fork` gives none, `execve` deletes them; `RLIMIT_SIGPENDING`; `/proc/self/timers`. The in-kernel case checks no kernel timer of one is left. The C libraries' own `timer_create` (`SIGEV_SIGNAL` and `SIGEV_THREAD`) is run by the next case, from the fixtures `musl-posix-timers-static` and `glibc-posix-timers-dynamic` |
| `wakeups` | Who is woken, counted from ring 3 |

Memory:

| Program | What it checks |
| --- | --- |
| `vm` | `mmap`, `munmap`, `mprotect`, `madvise` (what `fork` copies, what is a hint and what is refused), `brk`, and memory that is only there once it is touched |
| `hugepages` | Anonymous memory given 2 MiB pages, and what holds when part of one is unmapped, protected, given back or moved, and across `fork` |
| `memfd` | `memfd_create`, shared mappings that see each other's writes (one writable, one executable, as the .NET JIT has them), sealing |
| `shm` | System V shared memory: `shmget`, `shmat`, `shmctl` and their errors, two processes sharing a segment |
| `devshm` | `/dev/shm` as `shm_open` uses it: a `tmpfs` of mode 1777, a name made, sized and mapped shared by two processes, removed; the sticky bit; the same in a view with its own mount table; `/proc/cmdline`, `pid_max` and `tainted` |
| `vmrace` | One address space changed by four threads at once: the address-space lock and the flushes made after it is let go; with `device`, a device mapping's memory (the test kernel's fake device) never reached after its last hold goes |
| `filemap`, `mapreclaim` | Mappings of files on the test disk's myfs volume; a mapped file larger than the page cache may be |

Files, names and filesystems:

| Program | What it checks |
| --- | --- |
| `files` | Directories, the entries of `/proc` and `/dev`, a descriptor table that grows, the answers of a filesystem that cannot be changed; the scheduling calls a runtime makes |
| `pipes`, `fifo` | The standard streams, duplicates and pipes (a write of up to `PIPE_BUF` whole among several writers, what fits when it may not wait, and `FIONREAD` at either end; `FIONBIO`, `FIOCLEX` and `FIONCLEX`, on a Unix socket too); FIFOs as Linux has them |
| `tmp` | A filesystem that can be written, at `/tmp` or at the mount point given (the same body for `/tmp` and a myfs volume): files, directories, renames, a program copied there and run |
| `myfs`, `myfs_persist` | What only a disk has, on the test disk's myfs volume (`statfs`, `fsync`, many files, large files); the ring-3 half of the `persist` scenario |
| `fat`, `fatwrite` | The test disk's FAT32 volume walked, and written |
| `erofs` | The test disk's EROFS volume mounted and walked, compressed files among them |
| `iostress` | File I/O from eight processes at once on `/tmp`, myfs or FAT32, and over TCP |
| `utimes` | `utimensat` through an overlay over a myfs volume read cold (the case "system image: ... read cold"): times named, now and left out, on a file of the image's not copied up yet and once it is, a directory, a link's own and what the link leads to, each read back, the image's own times unchanged to the nanosecond, and the same at two looks some milliseconds apart |
| `flock` | Advisory locks on whole files, shared and exclusive, waiting and not |
| `fsize` | `RLIMIT_FSIZE`: a write cut at the limit, then `EFBIG` and `SIGXFSZ` (caught, ignored, and by default the end), from every call that writes or grows a regular file; a pipe, a socket and `/dev/null` not held to it |
| `inotify` | Changes told as Linux tells them: files made, written, renamed (one cookie for both halves), removed |
| `inodes` | Device and inode numbers over the whole tree ([below](#device-and-inode-numbers)) |
| `devnodes` | `/dev` as a filesystem of device nodes: a node opens the device of its number wherever it is |
| `procmount` | `/proc` and `/sys` as filesystems mounted like any other |
| `paths` | A path as a program gives it, at `/tmp` and on myfs: `.`, `..` and doubled slashes, `..` after a link and across a mount point, the errors of `path_resolution(7)`, a view not left by `..` |
| `dirobj` | A directory is an object: a descriptor of one and a working directory follow a `rename` of it and of the directory above it, on every filesystem; a removed one as Linux's; `/proc/self/fd/<n>` opens the object. With `locked` and `held`: the last try of an `openat`, and names given from a held directory at several depths |
| `opath` | Descriptors of a name only (`O_PATH`): of a file one may not read, a link, a FIFO, a directory and devices; what works on one and what is `EBADF`; no way around a permission, a right or a view |
| `select` | `select`, `pselect6` and `ppoll`: the three sets and what is written back, counts, refusals, timeouts and the time left, the signal mask for the wait |
| `epoll`, `readiness` | `eventfd` and `epoll` as an event loop uses them; what `poll` and `epoll` report on every kind of object, each expectation seen on Linux first |

Mounts, views and rights:

| Program | What it checks |
| --- | --- |
| `view` | A view narrowed to a few directories: what is outside is not there, neither `..` nor a link leads out, a directory opened before is a capability |
| `rights` | Rights on descriptors: each right taken off stops what it is for, with a clean error, and a `dup` or a passed descriptor can only narrow |
| `revoke` | Rights taken back: an open file revoked in every copy (a `dup`, a child's, one passed over a socket without the right to revoke), `ENODEV` for its calls, `poll` and `epoll` hung up, a `read` and a `poll` waiting ended, a mapping kept and a new one refused; `EVIOCREVOKE` and DRM master (`DROP_MASTER`, `SET_MASTER`, the card revoked) as Linux has them |
| `netgrant` | The network as a grant: what is outside is refused with `EACCES`, packet sockets and raw IPv4 sockets too unless the grant reaches every address and port (a raw socket made before sends nothing under a narrower grant, nor under a narrower one of its own); a child has the same grant and cannot widen it |
| `profiles` | Profiles applied at `execve`: a person's program with no profile cannot change the system's tree or see another's home where the permissions would let it, user 0's is not narrowed; a program held to its files and one port whoever starts it, its network taken away; a person's keys neither read nor sent; a script's own profile or its interpreter's; a running program keeping the profile it started with; a program under `limit gpu 1M` refused a dumb buffer past it (`ENOMEM`) and given one within it, the test itself given the larger one (where there is a card); only user 0 loads, a wrong table is refused whole and the loader leaves out a wrong file. With `exec`, the ready profiles running the fixtures' .NET, Go and C programs |
| `login` | A session at login: `loginuid` and `sessionid` as Linux's (unset, set once by anyone, then only with `CAP_AUDIT_CONTROL`, a new session for each write, inherited, the process's own only); one `myos_end_session` leaving nothing of a session whose processes fork as fast as they can; then MyOS's `login` on a pseudo-terminal, against an `/etc` of its own: a person logs in, their shell has the session's variables, its `loginuid` and `sessionid`, and a runtime directory of its own (mode 0700, theirs, filled to `ENOSPC`, no other person's to make), cannot leave the session or end another; six processes that leave for sessions of their own and fork as fast as they can are all gone after the logout, and so is the directory; a wrong password, a locked account and a name there is none of are refused, each after three seconds; two persons' sessions, the first's directory kept while a second session of theirs is open and gone after, the second person unable to see into it; user 0's session with its own search path and the wrong line of `/etc/environment` said; user 0 with no password set choosing one (typed twice, a second that differs refused), written to `/etc/shadow` as yescrypt with mode 0600 and asked for at the next login; `login -f` asking for none |
| `viewids` | The users and groups a view allows, which not even effective user 0 can leave |
| `abstract` | Unix-domain sockets with abstract names reach only within a view |
| `viewmounts` | A mount table for each view: two views mount at one directory and each sees its own |
| `binds` | `mount` with `MS_BIND`, `MS_REMOUNT`, `MS_MOVE` and the propagation flags, and `unshare(CLONE_NEWNS)`, as the tools make them |
| `moves` | A root of its own: `chroot`, and `pivot_root` with Linux's rules |
| `pivots` | `pivot_root` is the mount table's: every process and thread that sees the caller's table and had its root has the new one after, a root of its own is kept, and a pivot beside processes that walk, fork and narrow |
| `threadfs` | A mount table, a root, a working directory and a creation mask of one thread's own (`unshare` with `CLONE_NEWNS` and `CLONE_FS`, `clone` without `CLONE_FS`) |

Users and permissions:

| Program | What it checks |
| --- | --- |
| `ids`, `creds` | Users and groups: a child that drops to another user; every change the `set*id` calls can make |
| `caps` | Linux's capabilities, each part in a child of its own |
| `setid` | Set-user-ID and set-group-ID programs run as user 1000 |
| `perms`, `protect` | Permissions as Linux's, at `/tmp` and on myfs: the bits by class and group, the walk's search, the sticky bit, `access`, capabilities; and what only an owner may do, protected links, `/proc/<pid>`'s owners, and another process's `fd`, `exe`, `cwd`, `root` and `environ` read by its own user and refused to another (`EACCES`). The rules themselves are tested exhaustively on the host (`tests/host/cred_test.zig`) |
| `peercreds` | Who is at the other end of a Unix-domain socket, and who sent a message (`SO_PEERCRED`, `SCM_CREDENTIALS`) |

The terminal, the network and devices:

| Program | What it checks |
| --- | --- |
| `terminal`, `getchar`, `noecho` | Descriptor 0 as a terminal with the kernel test typing; one key for each waiting reader, in the order they arrived; a program that ends in raw mode (run by the `shell` scenario) |
| `pty` | Pseudo-terminals as glibc and the programs on them use them |
| `sockets`, `sockopts`, `linger`, `timeouts`, `reuseport` | TCP over loopback with a forked child; keepalive times and the backlog; `SO_LINGER`; `SO_RCVTIMEO` and `SO_SNDTIMEO`; listeners that share a port |
| `messages` | `sendmsg`, `recvmsg`, `sendmmsg`, `recvmmsg` and `FIONREAD` on the three kinds of socket |
| `unix` | Unix-domain sockets |
| `seqpacket` | Unix-domain `SOCK_SEQPACKET` sockets, as udev's control socket uses them: messages kept apart and cut, a listener, `SO_PASSCRED` |
| `netlink` | Route netlink: the dumps of links, addresses and routes as `getifaddrs` and `ip` read them |
| `nl80211` | Generic netlink and Wi-Fi's `nl80211` as `wpa_supplicant` and `iw` use them, against the test kernel's radio (`tests/kernel/wifi_cases.zig`): the family by name, the wiphy dump split, interfaces made and taken away, a scan and the networks it found (a crowd of them, more than the socket's queue holds, read whole; a socket closed with the rest waiting gives its memory back), the events on `config` and `scan`, errors with extended ack, a sender who may not change anything |
| `packet` | Packet sockets (`AF_PACKET`) and an interface beside the stack's, against the test kernel's `test0` (`tests/kernel/link_cases.zig`), which answers every frame sent through it: the interface through `ioctl` and route netlink's dump, brought up with `SIOCSIFFLAGS`; raw sockets of every protocol and of one EtherType, a datagram socket whose header the kernel makes; where a frame came from (`sockaddr_ll`), readiness, peeking and cut frames, `getsockname` and the socket options; errors, and who may not open one or bring an interface up; and IPv4's raw sockets as a DHCP client of a distribution (`udhcpc`, `dhclient`) and `ping` open them: one of protocol 255 (`IPPROTO_RAW`), through which the interface's number is asked, sending a datagram whose header the program wrote over the loopback to a UDP socket (what the kernel fills in, `IP_HDRINCL` turned off, the errors), and one of ICMP, an echo request sent and both it and the reply taken with their IP headers |
| `wifi_join` | Joining a Wi-Fi network over raw `nl80211` as `wpa_supplicant` does, on the virtual radio pair (`src/kernel/net/hwsim.zig`): `wlan0` brought up, a scan (again, up to 20 in all, while the network is not among its results, as `wpa_supplicant` scans again), open or SAE authentication (the commit and confirm made in the test, the AP's commit that comes again before its confirm passed over; with WPA3 a group the AP turns down first, then hash-to-element with the turned-down group listed and the AP's anti-clogging token sent back), association with the control port over `nl80211` owned by the socket, the 4-way handshake, the pairwise, group and (WPA3) integrity group keys installed and the AP authorized, ARP and an ICMP echo across through a packet socket and a broadcast under the group key; then IP over `wlan0` beside `eth0` with an address of its own: an address by DHCP from the AP (over the packet socket), set with `RTM_NEWADDR`, a default route with metric 600 that leaves `eth0`'s routes as they were (`RTM_GETROUTE`), the lease renewed over a UDP socket and a TCP connection to the AP's echo (the AP closing first, this end waiting for its FIN to be acknowledged, no connection left), both through the stack on `wlan0`, and the address taken away; `GET_STATION`, leaving and `ENOTCONN` after; with WPA3, protected management frames: a forged, a replayed and an unprotected deauthentication from the AP not believed (the last told as `UNPROT_DEAUTHENTICATE`), the AP's SA Query answered by the kernel, the test's own SA Query (an action frame sent with `FRAME`) answered by the AP, and the AP's deauthentication to all under BIP taken; run for WPA2-PSK, WPA3-SAE with management frames protected, and WPA2 with another passphrase (turned down, the station told it was deauthenticated). With `kernel` (WPA2, the case that sets `stack.dhcp_on_links`), `wlan0`'s address comes from the kernel instead, once the port is open: from the AP's DHCP server, with a default route of metric 600 and protocol DHCP behind `eth0`'s (`RTM_GETROUTE`, a dump), a ping through an ICMP socket and a TCP echo over it; its lease of 4 s kept past its end (the AP never asked anew), an address set by hand (`RTM_NEWADDR` with `NLM_F_REPLACE`) left alone and, taken away, one asked for again; `wlan0` brought down, the lease given back (the AP counts the release) before the station leaves with a deauthentication, reason 3, as on Linux; `eth0`'s own lease not touched (checked by the case). The access point is a child process on `hwsim0` (`tests/user/wifi_ap.zig`), waited for until it is set up (a pipe of its own), which answers a SAE commit that comes again with the same commit; killed and collected when a check fails; its counts are checked at the end, once the station has left it (10 s at most). Before the joins, the case plugs `wlan0` and `hwsim0` in and out 48 times: each interface a number of its own, none given twice. With `radio`, `radio3`, `lost <pid>` and `failed <pid>` `wlan0` is a radio whose driver is a process (`wifi_radio`, which has the access point; the `userdriver` scenarios): WPA2, WPA3, WPA2 followed by the access point out of reach (the radio's driver told with SIGUSR1), where the station must leave by itself for inactivity between 3 and 9 s later, and WPA2 followed by the driver saying its card did not take the network (SIGUSR2), where the station must leave as its own doing; no IP over `wlan0`, and `GET_STATION` tells no frame given up and the signal's mean |
| `wifi_ap` | Not a test of its own: the test's access point (`tests/user/wifi_ap.zig`: beacons, joins, ARP, echoes, DHCP with releases counted, a TCP echo) as a program, `/test/wifi_ap wpa2` or `wpa3` (`clogging` to ask for SAE's anti-clogging token) on `hwsim0`, its standard input the command pipe (`f` the forged frames, `b` a deauthentication under BIP; any other byte, or the input's end, ends it once the station has left), `wifi-ap ready` on its output once it is set up, for the userland scenario's Debian `wpa_supplicant` |

| `uevent` | Device events as udev and libudev use them: the kernel's for writes to the card's `uevent` file, programs' messages to group 2 and to a port with who sent them, who may send, BPF filters, views |
| `dns` | A name server on the loopback address, beside which the kernel's test runs programs that call `getaddrinfo` |
| `dotnetdiag` | The .NET runtime's diagnostics port, spoken to as `dotnet-counters` does |
| `evdev` | Input devices through `/dev/input/event<n>`, as libevdev and libinput use them; with `injected`, what the `input` scenario's host injects and the keys' latency; with `usb-latency`, the `usb` scenario's USB keyboard's |
| `drm`, `drm_atomic`, `drm_prime` | The display through Linux's DRM uAPI as `modetest` and a compositor use it, with the pixels checked on the screen; no sync objects on the firmware's framebuffer (capability 0, `EOPNOTSUPP`); atomic commits, every property and error; PRIME as wlroots uses it, a dumb buffer out as a `dma-buf` from one file and in as a handle in the master's, shown, and every error; the `dma-buf` passed over a Unix socket to another process that takes it in through its own file and sees and writes the same pixels, and its memory gone with the last handle, descriptor and mapping |
| `pcidev` | A driver that runs as a process, written against the driver interface, for QEMU's `edu` device (the `userdriver` scenario): the device claimed once, its registers, its interrupt read and polled, DMA both ways by the bus addresses the kernel gave, a write past its memory and a read of an address never given stopped by the IOMMU and told as faults, the device given back, claimed by a child that is killed with a DMA running, and working when claimed again; then revoked: its calls `ENODEV`, its registers reaching nothing, claimed again once they are unmapped; with `qemu-amd` (given only under QEMU's AMD-Vi), a fault told at address 0 and a write told as a read are taken, which QEMU's `amd-iommu` does. With `none`, in every suite: a node of a device that cannot be handed out is `ENXIO` |
| `blockdrv` | A disk's driver that runs as a process, without a disk, for QEMU's `edu` device (the `userdriver` scenarios, `pcblock_cases.zig`): the disk's blocks in a file in `/tmp`, moved by the device's DMA through each request's bus addresses; modes that serve, end without moving data, hold requests and never end them, write into a write's pages and read past and after them (each told as a fault), end with tags of no request and a counter that cannot be (each refused), and attach as another disk (refused) |
| `nodedrv` | A driver that runs as a process and serves a device node of its own, `/dev/edunode`, for QEMU's `edu` device (the `userdriver` scenarios, `pcnode_cases.zig`): an attach under a name that is none refused; `ioctl`s the kernel forwards to it, each through the device (a factorial, 64 bytes through its DMA), one with pointers in its argument that it asks the kernel to read (`NODE_RETRY`) and then to write, one it never answers, one that has the device write where it was never given (1 if the IOMMU stopped it); an `open` for writing only refused |
| `nodeuse` | Uses `/dev/edunode` as a program uses a device's node (`pcnode_cases.zig`): its type and mode, the driver's answers through the device, pointers in an argument read and written for the driver, `EFAULT` for those that are no memory and for the argument, `ENOTTY` for what the driver does not know, `EINVAL` for `read` and `write`, a file's release told before the next call, the stray DMA stopped; with `pending`, a call ended with `ENODEV` when its driver is killed, the file `ENODEV` after it, the node opened again from the next driver. With `limited` (run by `execve` under a profile of `limit gpu 1M` the in-kernel case loads): two buffers asked for in one call, the second past the limit, neither given (the first's handle taken back, both freed by the driver), then a 2 MiB buffer the driver makes refused (`ENOMEM`) and the driver told it is gone and freeing it, a 256 KiB one given, mapped and written, 1 MiB more refused, 768 KiB given once the first is closed. With `barfree`: a buffer in the device's BAR mapped, the device's answers read through it, exported as a `dma-buf` (a flag PRIME has not refused, imported again on the file as the handle it has, refused on `/dev/dri/card0` where there is one); its handle closed and its mapping gone, the `dma-buf` alone holds it (the driver not told it is gone), taken back in as a new handle that is the same buffer to the driver, mapped as the `dma-buf`, and held by another run of it (`barheld`: the `dma-buf`'s size by `lseek`, a private mapping and one past its end `EINVAL`, mapped and the device's answers read through it, imported on the node as the same buffer and mapped there); then freed by the driver: handle and `dma-buf` map it no more (`ENODEV`) and a touch of either program's mapping ends it with `SIGBUS`. With `bar`: the same buffer mapped, and through its `dma-buf` by `barheld`, while the driver is killed: its call `ENODEV`, the node opened again from the next driver (the device is claimed again only once the mappings are taken back), then a touch of either mapping ends its program with `SIGBUS`; at the end no buffer in a BAR is left |
| `drmdrv` | A GPU's driver in small, as a process: serves a DRM render node for QEMU's `edu` device (the `userdriver` scenarios, `drmnode_cases.zig`): attaches refused for a name and a description that are none, a DMA reach too small for a window, and a second; its window the small one for the device's 28 bits; its own calls refused where they cannot be (a buffer before the node, an id of 0, one too large, one it has, a buffer it has not, a buffer in a BAR it has not, past its BAR's end, not of whole pages or of an id it has (and one made and freed), an event of DRM's own type, a file there is not, a fence it has not, of id 0 or with no error number); then requests from `DRM_COMMAND_BASE` on: a buffer made, filled by the device's DMA through the IOMMU (or left zeros) and given to the caller; the buffer of a caller's handle named by the kernel and summed (one in its BAR, which it does not map, as 0); an event sent a while after its request; a submit, which has the kernel wait for a point of the caller's sync object first (the point's status its result if an error), puts a fence of its own in another, and signals it after a delay and a DMA (with `EIO` for one that fails, never for one that hangs); a buffer in its BAR 0 given (its registers, which answer what a program writes there); such a buffer freed on request; two buffers given in one answer; one it never answers. Frees each buffer whose last handle the kernel tells it is gone |
| `drmuse` | Uses the render node as a GPU's Mesa driver would (`drmnode_cases.zig`): its type, major and mode; `drmGetVersion`'s two calls; the node in `/sys` as libdrm's `drmGetDevice2` reads it (the links, the bus by `device/subsystem`, `PCI_SLOT_NAME`, the IDs, the listings); `GET_CAP` (sync objects and timelines 1), `SET_MASTER` `EACCES`; a buffer of the driver's mapped by the offset the kernel wrote into the answer, written, named back by the driver from its handle; exported as a `dma-buf` and imported by another run of it (`import`: the same buffer to the driver, mapped through the node and as the `dma-buf`, the first's bytes, the same handle when imported again); its last handle closed, the driver told and freeing it, the memory still the mapping's; an event of the driver's waking a `poll` and read whole; a timeline signalled by the driver's submits: `QUERY`, a `TIMELINE_WAIT` woken by the driver's fence, a point exported as a sync file not yet signalled and waited for with `poll` by another run of it (`syncfile`), a point signalled with `EIO` (its wait ends, its sync file says the error, a submit waiting for it is told it), a submit waiting for a point reached, a binary object, and what is refused (a handle to wait for or signal that the file has not, a point not there), the driver's counts of submits, signals and the signal refused. With `pending`: a call ended with `ENODEV` when its driver is killed, a submit whose fence the driver never signals, its point exported and waited for by another process, ended when the driver is killed (the wait returns, the sync file says `ENODEV`, the file's sync object calls `ENODEV`); every request of the file after (`VERSION` too), the buffer's memory still there through the mapping and the `dma-buf`, the node opened again from the next driver |
| `wifi_radio` | A Wi-Fi radio's driver that runs as a process, for QEMU's `edu` device (the `userdriver` scenarios, `pcradio_cases.zig`): attached as a radio whose firmware scans (`WIFI_ATTACH`), its air an access point (`tests/user/wifi_ap.zig`) in a child over a socket pair on 2412 MHz: frames sent on the channel it was told carried to it, a scan asked for whole answered channel by channel (130 ms each) with what the access point sends, its end told, a scan stopped told as aborted; each frame handed over told as acknowledged, each lost as given up; SIGUSR1 takes its air away and gives it back (the access point out of reach); SIGUSR2 makes it say its card did not take the network; before it attaches it asks as a driver of two other versions of the entries, each refused and told the kernel's; what it heard and sent, the association as the kernel told it, and whether a frame that ends a network came before the network was taken away or after, counted in the ring's header for the case. With `wpa3` its access point is WPA3's. With `bad`: an entry of a kind the kernel does not know, a counter that cannot be (`EINVAL`) and a frame too short, each refused |
| `nvmedrv` | The NVMe driver that runs as a process (`drivers/nvme_main.zig`), built with the test kernel's faults (`nvme_options.faults`): what `/usr/lib/myos/drivers/nvme` is, and the test control of the header it shares with the kernel read (`nvme_proc_cases.zig`, the `nvme_proc` scenario); the test kernel starts it in that one's place |
| `drm_virtio` | The display through virtio-gpu, run by the `virtio_gpu` scenario (skipped elsewhere): two of each object, the first output's modes from QEMU's EDID and the EDID as its property and in `/sys`, a mode set and a page flip shown on it, the hotplug event (`HOTPLUG=1`) and the outputs' new modes when the host turns on the second and resizes the first, one commit setting both, what a commit refuses across outputs, the driver killed and the pictures shown again and flips through the next, and dumb buffers of 32 bits alone and framebuffers with their buffer's rows inside it (each buffer is a resource of the device's); it prints `MYOS_DRM_COMMIT_US`, the time of 64 flips and of 64 small `DIRTYFB`s, their median and 90th percentile |
| `drm_virgl` | virtio-gpu's 3D side, run by the `virgl` scenario (skipped elsewhere), through the render node: the node root's 0600 and refused to another user, in `/sys` as libdrm follows it, the render calls alone (mode setting, master and authentication `EACCES`) and never master; `GETPARAM`, `GET_CAPS` and `CONTEXT_INIT` and what they refuse, a 3D resource mapped and moved to the host and back, cleared red by a command stream the host's renderer runs; another process, told the resource's number, has no handle on it (`ENOENT`) and its stream naming it leaves it red while the same stream fences: a stream's out as a sync file, readable once the host is done, `FILE_INFO`, given back in, merged, and what is refused, and `WAIT` on a buffer whose stream is done; sync objects: both capabilities 1, `CREATE` and what it refuses, a wait for one with no fence (`EINVAL`, and with `WAIT_FOR_SUBMIT` `ETIME` after its time), streams that signal a binary object and points of a timeline, wait for points (one of them reset after), and what `EXECBUFFER` refuses of them; a point exported as a sync file and imported at a point of another timeline, the object as a descriptor and back as a second handle, `RESET`, `SIGNAL`, `TRANSFER`, `TIMELINE_SIGNAL`, `QUERY`, an eventfd written when a point is reached, and `DESTROY` once; streams sent from two threads at once on one timeline, each fence with a number of its own, each thread's in the order it sent them, and the fences signalled in the order of their numbers; clears its own resource green; blobs (where the device has them): what `RESOURCE_CREATE_BLOB` refuses, one of the guest's memory mapped and written, and, with a host-visible region, one of the host's made by a virgl stream, mapped from the region (listed in `/proc/self/maps` as the render node's, shared), written and read back, not mapped executable, one not mappable refused `mmap`, another process refused the first's by its offset (`EACCES`), the first still mapped after its handle is closed and left as it was while a second blob is mapped and written all over; blobs of 32 MiB mapped until the process is refused (`ENOMEM`, past half of the host-visible region) while another process is given one, and given one again once it lets go of them; another process named `virgl-hang`, whose streams the test kernel has the driver keep from the device, gets its fence signalled with `ETIME` after 2 s and `ECANCELED` from its calls after, and draws again in a file opened after, while this one clears and reads back its resource through it all; the device's driver killed, the file's 3D calls `ECANCELED` after, and a file opened after drawn by the next driver; nothing left after (contexts, resources, buffers, fences, mapped places, GPU memory charged to any process), and one context reset, no driver killed for it |

The in-kernel side of the entry tests is a pair of probes in
`tests/kernel/helpers.zig` (`installProbes`): they wrap the syscall handler
and the timer handler and check, at every syscall and every timer
interrupt, that interrupts are masked or enabled as they should be, that
the frame sits where it should on the thread's kernel stack, and that the GS
base and address space belong to the running process. Tests that depend on
the timer hitting a particular place (inside a syscall, say) run until the
probes have seen it, counted in ticks, not in time: `/test/preempt` asks
the probes how many ticks they saw where (a test-only call) and reads
until three came inside a syscall, then computes until three came in
ring 3. A run of a fixed length is no good under KVM: it is over in a
millisecond, and a CPU's timer is one-shot, set a tick ahead when the CPU
leaves idle to run it, so most runs take no tick at all.

To add one: create `tests/user/<name>.zig` (import the runtime with
`@import("lib")`, export `_start`), add `<name>` to the list in `build.zig`,
and call it from a test in `tests/kernel/main.zig`. Report failures through
the exit code, e.g. the number of the first failing check. For a program that is
meant to be killed, the fault report it produces can be checked from the
serial log in the `tests` case of `scripts/test-qemu.sh`.

### Tests of running out of memory

Two things make memory run out on purpose:

- `drainMemory(leave)` allocates physical pages until only `leave` are
  free, and `releaseDrained` gives them back. Use it to test what happens
  with no memory, or with a known small amount.
- `pmm.fail_after = n` (test kernel only) lets `n` more page allocations
  succeed and then fails every one, until it is set to null. Running an
  operation with `n` = 0, 1, 2, ... until it succeeds makes each of its
  allocations fail once; `spawnAllocationFailures` does this for starting
  a process.

A third hook, `pmm.critical_hook`, runs inside the allocator's critical
section; `pmmLockHolds` uses it to stay in there longer than a time slice
and show that no other thread gets in.

Compare `helpers.footprint()` before and after to check that nothing was
lost. It counts free pages together with the pages the heap holds, because
the heap keeps memory it has grown by; free pages alone go down the first
time something large is allocated, and whenever the heap's keeper thread
grows it on another CPU, which it may do inside any case. A case that
counts pages itself (with interrupts off, say) counts
`heap.freeWithHeapPages()`: the free pages, the heap's and the kernel's
page tables, read together under the heap's lock, so a growth is in all
of them or in none.

### Counting what a case owns

A case counts what it owns, not what every CPU does: `pmm.free_pages`
and `heap.stats()` are the whole machine's, and the heap's keeper, a
thread being freed, TCP's thread or the page cache's move them on
another CPU between two readings: beside two threads allocating and
freeing on other CPUs, `pmm.free_pages` around one page allocated is
often off by what they took, and `pmm.takenHere` and `heap.statsHere`
never. So:

- A case that allocates and frees itself, with interrupts off and
  without blocking, counts on its own CPU, where nothing else runs then:
  `pmm.takenHere()` (pages this CPU took less those it freed),
  `helpers.pagesTakenHere()` (the same less what the heap grew by here,
  which is its pool), `helpers.freeHere()` inside helpers.zig (free pages
  as this CPU moves them), and `heap.statsHere()` (this CPU's
  allocations, frees and bytes; test kernel only).
- A case about one object counts that object's: a page-cache object's
  pages and pages asked (`pagecache.pagesOf`, `pagecache.askedOf`,
  `erofsfs.pagesAsked`, `myfsfs.objectPagesOf`), the pages one volume's
  objects had evicted (`erofsfs.pagesEvicted`) or hold, including those
  an object that has gone left behind (`myfsfs.filePagesOf`), a TCP connection's ARP
  requests (`arp_asks`), a process's returns through `iretq`
  (`helpers.runProgramIrets`), the network stack's heap bytes
  (`stack.heldBytes()`).
- A case that checks what a shared allocator hands out next (which
  kernel stack slot), takes all of memory, or counts pages a new process
  takes before it runs, is `.alone`: the other CPUs run no thread then.

`pmm.consistent()` reads the caches and the bitmap one after the other;
in the test kernel it holds every other CPU's allocations and frees back
while it reads, so it is exact whatever they do.

### A case and time

A virtual CPU the host holds up (TCG, a loaded runner,
four CPUs on a shared host) makes anything longer by any amount, and a
case cannot tell that from the kernel being slow. So a case waits for a
condition, not a time, and where the time is what it checks it checks
what the kernel did, not how long it took:

- A sleep or timeout is never shorter than asked, by the clock; that it
  is not longer is that the timer interrupt that ended it was set for
  its deadline: `helpers.sleepSeen` sleeps on a timer of the case's own,
  whose callback reads what that interrupt was set for
  (`PerCpu.timer_came_for`; `timer.arm` says a deadline that has passed
  is what it is set for, not "now"). A wait with a timeout that a wake-up
  ends returns before its own timeout, not "within so many ticks".
- What the kernel says it set its timer for is not the timer: a rate
  measured wrong at boot, or a timer set in the wrong unit, makes every
  interrupt early or late by as much, and `timer_came_for` says nothing
  of it. `helpers.timerAgainstClock` sets the CPU's timer as the kernel
  does, with interrupts off, and watches its interrupt in the APIC's
  request register while it reads the clock: no sample may come early by
  more than a tenth, and the best (of three to ten) not late by more
  than a tenth and a millisecond, where the last time it was seen not pending is the
  measure (a host holding the CPU up after the interrupt came does not
  make that later). A rate a fifth off fails; a slow host does not.
- A bound on how long a thing takes that a slow host can pass now and
  then is checked on the best of several tries (a wait that times out at
  most three ticks late, one a wake-up ends within ten ticks), not on
  each: a kernel that is late every time still fails it.
- A latency is counted where the mechanism counts: a woken thread's in
  the ticks of its CPU (`PerCpu.sched_ticks`; a slice is five of them),
  not in ticks of the clock, and not in its timer interrupts: one that
  came for another timer between the wake and the tick is not a tick.
  A wake that finds the CPU's thread without a tick of its own yet (a
  third thread had the CPU meanwhile) waits for that tick by design,
  and is checked against that bound apart.
- "Another thread has got there" is waited for (`untilBlocked`, a
  counter it moves), not taken to be true after a few ticks; "it was not
  woken" is read at once from the thread itself (still blocked, its
  slices unchanged), and again after a few ticks: a thread nobody woke
  stays so however long the host holds a CPU up.
- A count the host's timing moves is counted apart: the NVMe driver
  counts the aborts and resets of the command a case lost
  (`nvme.lost_aborts`, `lost_resets`) beside its totals, which a command
  sent again and slow on a loaded host may raise; a polling CPU counts
  the work it found only in its last look (`PerCpu.late_finds`), for
  which a waker may rightly have sent it an interrupt.
- A committer's time is from the case's own change: the committer is
  run once and waited for first (`myfsfs.quietCommitter`,
  `fatfs.quietCommitter`), and "not before its time" is by the clock
  from before the case's write.
- A bound that stays is one the mechanism gives: a mutex's hand-over at
  most a quarter of a tick (waiting for the tick makes it half a tick),
  not ten times what a quiet host measures.

None of this hides a lost wake-up: a wait that never ends runs into the
case's watchdog, and one that ends by the wrong timer is a failed check.

## Host tests

`tests/host/main.zig` names every file; each says at its top what it
tests. By area:

| Area | Files (`tests/host/<name>_test.zig`) | What they test |
| --- | --- | --- |
| The ABI and the entry | `abi`, `sysret`, `signal_frame`, `startup_stack`, `user_range`, `fpu`, `meltdown_rule`, `pat`, `ap_start`, `tsc_sync` | Linux's numbers and struct layouts, the `sysretq` or `iretq` decision, the signal frame, a program's initial stack read back as a C library reads it, user address ranges, extended-state selection, the Meltdown rule, the PAT and what the MTRRs make of a memory type, who decides about a CPU being started, the TSC check |
| Programs' images | `elf_image`, `symbols` | ELF validation with a fixed-seed mutation fuzzer, symbol lookup |
| Memory | `page_bitmap`, `vm_regions`, `heap_free`, `heap_ahead` | The physical allocator's bookkeeping and an address space's regions against models; the heap's free list and its poisoning; how far ahead of need the heap is kept |
| Locks and time | `raw_spinlock`, `lock_order`, `timer_queue`, `calendar`, `random_core`, `cputime` | The spinlock under real threads, the lock order and the record of locks held, the timer queue against a model, the RTC's date, the random generator's core, CPU time divided into user and system time and the CPU-time clock IDs, timers and `RLIMIT_CPU` |
| I/O | `io`, `pagecache`, `block`, `gpt`, `nvme`, `vtd`, `amdvi`, `iommu_table`, `iova`, `pcidev_uapi`, `pcblock_core`, `tty`, `ansi` | The completion core, the page cache's core against a model, the block layer's checks, partition tables read and damaged, the NVMe driver's hardware-independent half, the IOMMUs' (VT-d's DMAR table, entries, and invalidation descriptors as the specification has them; AMD-Vi's IVRS table as QEMU and a real machine have it, its device table, page tables, commands (a range's size against Linux's encoding of it) and events as AMD's specification has them; the page tables of both walked in memory of the test's own, with 2 MiB leaves and the two passes of an unmapping; the bus-address allocator against a model), the rings a network card's, an input device's or a disk's driver in a process shares with the kernel (their layout, the counters, when a side is told, a disk's geometry and tags), a device node's (its memory, its names, a request's data, a driver's result), the slots of a disk's requests against a model (taken, sent in order, ended once by their tag, put back first in order when the driver ends) and an input device's description, the line discipline, the console's escape sequences |
| The VFS | `vfs`, `walk`, `names`, `dirs`, `mountpoints`, `mounttable`, `procfs`, `devices`, `tmpfs_options`, `ramfs`, `tar` | The VFS over a fake filesystem, the path walk and its mount table, the cache of names, held directories, the mount points' index and the mount tables, `/proc`'s paths and handles, device numbers, `mount -t tmpfs`'s options, the filesystem in memory, the initrd's archive |
| Filesystems on a disk | `myfs`, `myfs_damage`, `overlay`, `erofs`, `erofs_z`, `lz4`, `fat32`, `fat32_write`, `crash_replay`, `persist_plan` | [How the filesystems are tested](#how-the-filesystems-are-tested): myfs against a model and in every crash state, the overlay, the EROFS reader and `tools/mkerofs` with compressed files and Linux's `mkfs.erofs` and `fsck.erofs` where the host has them, the LZ4 decoder, FAT32 read and written, the crash replay and the promises the `persist` scenario holds programs to |
| Users, views and rights | `cred`, `scm_creds`, `viewids`, `viewmoves`, `netgrant`, `profiles` | Credentials, capabilities and permissions over every state of a small set, against models written from the manual pages; who a sender may say it is; the identities a view allows; views that move; the network grant's rules; profiles: their words, files that are wrong, the table and what applying one gives, the ready profiles |
| The network | `net`, `reassembly`, `tcp`, `tcp_wire`, `tcp_script` (with the runner `tcp_script.zig`), `rtnetlink`, `bpf` | Packets and checksums, IPv4 reassembly, TCP step by step and over a lossy wire, segments as they come off the wire and damaged, the [TCP scripts](#tcp-scripts), route netlink's messages (with an interface beside the card, brought up, given its own address, subnet and default route with a metric, routed to and told, then taken away), classic BPF's checker and interpreter (socket filters) |
| The display and input | `drm`, `syncobj`, `edid`, `virtio_gpu`, `evdev`, `usb_hid`, `uevent`, `screen_check` | DRM's ioctl numbers and structures against Linux's headers and the rules of its mode-setting core, with several outputs and virtio-gpu's card in `/sys`; DRM's sync objects: fences signalled once with their error, a timeline's chain (points in order and out of order, a point looked up and reached, the walk that lets go of the reached, a binary fence before the first point), merges, and the calls' checks; the modes of an EDID and CVT's timings as Linux makes them, Linux's own test EDIDs (`edid_samples.zig`) and broken and random ones; virtio-gpu's commands byte for byte; the input devices' core and key tables; device events' form and what a write to a `uevent` file asks for; `tools/screen-check`, sway's screen, niri's, and a client's frame in sway's among its pictures |
| The NVIDIA GB20x's driver | `nvidia`, `nvidia_wire`, `nvidia_rm`, `nvidia_mem`, `nvidia_chan`, `nvidia_copy`, `nvidia_drm`, `nvidia_disp`, `nvidia_card` | Against a model of the card (`nvidia_model.zig`; GSP-RM's objects in `nvidia_rm_model.zig`, its VRAM in `nvidia_vram_model.zig`, its engines in `nvidia_chan_model.zig`, its display in `nvidia_disp_model.zig`). The bring-up to GSP-RM, and random writes that never reach the card off the driver's list. GSP-RM's objects allocated, controlled and freed, each refusal with its status, calls and answers past one ring element, GSP-RM's own messages handed to their handlers, calls never answered ending in their time, random calls ending with nothing held on either side. Memory: the VRAM heap from GSP-RM's regions below the boot's floor, page tables read back as the MMU reads them for each page size mapped and unmapped (small and big pages under one entry), BAR 1's windows under GSP-RM's root as buffers the kernel takes, address spaces handed to GSP-RM as externally owned, a TLB invalidation that never ends, random allocations, windows, address spaces and maps ending with nothing held and GSP-RM's tables as it made them. The channels: the engines as GSP-RM lists them, the golden context, channels bound and scheduled with their objects, work run by the model's engine and seen done by its semaphore and interrupt, the ring wrapping and filling, an MMU fault and a robust-channel error killing a channel and freeing it on GSP-RM, each refusal, the end with work pending, random sequences. The render node's uAPI as NVK sends it, through a stand-in for the kernel's served node (rounds, GEM handles, sync objects, gives): NVK's start, buffers in VRAM and system memory, VM_BIND's checks, splits and sparse regions, async binds, EXEC's fences done or `ENODEV`, `E2BIG` past the rounds, closing with work pending, random sequences, each ending with nothing held on either side. The display brought up in GSP-RM's order, its outputs and their EDIDs (Linux's test EDIDs), mode sets and flips whose methods the model takes apart from the push buffers in its VRAM and checks as the hardware takes them (rasters, SORs GSP-RM assigned, interlocks, surfaces inside the driver's memory, a flush of BAR 1 before each `PUT`), flips shown at the next vblank, hot-plugs through GSP-RM's event, the kernel's display ring served (pictures read back pixel by pixel, copied into VRAM or scanned out of the kernel's pages), a failure at each step, and the end leaving nothing held in GSP-RM or in VRAM. DisplayPort: the sink's DPCD and EDID over AUX, a link trained at the most lanes and highest rate first and lower when the model fails a rate, the SST stream's watermark and symbols, a link that trains at none refused with its SOR given back, a mode the link cannot carry refused, a sink that does not answer not connected, the link down and the sink asleep after its head is off. The copy engine's channel copying rectangles in VRAM. The whole driver against the joined model (its VRAM one memory file that BAR 1's aperture maps through the driver's own tables): boot, memory, a channel's work submitted through the served node and read back through BAR 1, a mode set and flips on an HDMI and a DisplayPort output with the pictures copied by the copy engine, and the end leaving nothing held anywhere; the card stopped after any part of its start. What goes to the card byte for byte against images written from NVIDIA's headers' layouts, not the driver's structures (`nvidia_wire`: the boot's structures in full, the ring's element, GSP-RM's calls and events; the display's and DisplayPort's parameters, the EVO methods, a channel's and the MMU's entries in their own tests). The ends: a bring-up told to end at any moment (the signal's flag) unloading what it had loaded, every failed bring-up leaving no refused write and the firmware told to stop, an answer that comes late to a call that timed out dropped, a message whose length cannot be ending the serving, requests with hostile numbers, memory the card may still reach after a failed unmap or free never handed out again, a mode set that fails half way undone, a DisplayPort link trained again at the sink's interrupt |
| Wi-Fi without a radio | `wifi_frame`, `wifi_keys`, `wifi_cipher`, `wifi_sae`, `wifi_aes` | 802.11's headers in every addressing form, a beacon summed up, the frames a station and an AP send built and read back, the RSN element against hostapd's accept and refuse cases; the PRF, the PMK and AES key wrap against IEEE 802.11's and RFC 3394's published vectors, a 4-way and a group key handshake (PSK and SAE's AKM) against an authenticator in the test, with changed, replayed, downgraded and out-of-turn frames refused; the authenticator's side against the supplicant (PSK and SAE, the group and integrity group keys), another passphrase and another RSN element refused, the IGTK KDE written and read back; AES against FIPS 197's examples, CCM against RFC 3610's, GCM against the specification's test cases, and all three against std.crypto on random keys, nonces and lengths; CCMP-128 and -256 and GCMP-128 and -256 against IEEE 802.11's published MPDUs, every covered octet changed and refused; SAE against Annex J.10's vectors (hunting and pecking to the commit, KCK, PMK and PMKID; hash-to-element to the PWE) and a whole exchange, a wrong password and a reflected commit refused |
| The 802.11 station layer | `station` | Open and SAE authentication, association and the elements told, the tries and their end, a refused association; the control port closed and opened, EAPOL to the supplicant, keys and their checks, data both ways under CCMP, replays and frames in the clear dropped, a broadcast under the group key; protected management frames (an unprotected deauthentication not believed, ours protected); scan results and probe requests; the rates, slot time, beacon interval and DTIM period a radio is told; the connection's watch (an access point silent for seven beacon intervals probed, left after five probes; an answer, a beacon or an acknowledgement keeps it; a scan holds it); how frames went, and the signal's mean |
| Wi-Fi's netlink | `nl80211`, `regdom`, `regdb` | Generic netlink's controller and `nl80211`'s numbers against Linux 6.12's headers; the families, commands and groups as `ctrl_fill_info` tells them; acknowledgements with and without `NETLINK_CAP_ACK` and extended ack; the policy's errors and offsets; the wiphy dump cut into Linux's parts, and whole; interfaces, numbered past those other devices have, a scan and its events, results and their expiry, the world domain, a country set with `REQ_SET_REG` (its errors, `REG_CHANGE`, the channels held to it) and an access point's Country element narrowing it while connected; the regulatory rules alone: channels and power held to the world's, countries of the database, and Country elements that narrow and never widen; wireless-regdb's `db.txt` read whole (Sweden's, Germany's, the US's and Japan's rules as it writes them), the table the kernel builds in the same, malformed lines refused with their number; frame registrations with Linux's errors; joining through a station layer that writes down what it is asked (authentication open and SAE, a BSS not among the results, association with its crypto settings and owner, keys before and after the connection and the ones Linux refuses, the AP authorized, `GET_STATION`, the control port both ways, the events on `mlme`, another socket's `DISCONNECT`, the owner's socket closed, the commands that are `EOPNOTSUPP`); requests cut short or mangled |
| The RTL8922AE's driver | `rtw89` (`tests/host/rtw89_*test.zig`) | The driver against a model of the card (`rtw89_model.zig`, its RF side in `rtw89_radio_model.zig`), which checks the order of what it is written and answers as the card and its firmware do: power on and off, the efuse's reads and the guard that refuses every write that could program it, the firmware's download, the MAC's, PCIe's and radio's init, calibrations, scans (also while associated), the station made, joined and left in Linux's order with Linux's bytes (the association's table, the rate adaptation's mask by the signal, channel access, the firmware's own frames), frames both ways, a frame kept for its PPDU's signal, how frames sent went, the radio looked after every two seconds, an L1 error recovered with the firmware (also one that comes while a command waits) and the ways that can fail, the halt and the watchdog, a step of the join that failed done again whole, the frames handed to the card waited for before a leave, the card stopped in order and during the bring-up, each stage of the bring-up told once in order, and the commands' numbers and lengths against Linux's written out (`rtw89_const_test.zig`) |
| `/proc`, logs and the profiler | `cpuinfo`, `log_format`, `profile_sort` | `/proc/cpuinfo` built from `cpuid`, log formatting, the profiler's sort |
| MyOS's programs | `sh_words`, `env_file`, `pwhash`, `util`, `deb`, `untar`, `http_get`, `dns_text`, `net_text`, `disk_layout`, `net_peer`, `desktop` | How the shell splits a line, how `login` reads `/etc/environment`, `login`'s password hashes (yescrypt and SHA-512 crypt against hashes Debian 13's `chpasswd` and `openssl passwd` made, others refused; a yescrypt hash made as Debian's `passwd` makes it; the test image's accounts against their passwords) and its reading of `/etc/passwd`, `/etc/shadow` and `/etc/group`, a password set in them, and MyOS's accounts carried into Debian's files (root's `*` taking MyOS's password, Debian's own kept, a second carry changing nothing), what the programs share, `userland`'s reading of Debian's packages and its HTTP client, `seed`'s tar unpacker, name lookups and the network programs' text, what `myos-install` puts on a disk, what `net-peer --serve` answers, and `desktop`'s list (niri's release named by its version in `tools.versions`), the packages an install brought from `dpkg-query`'s lists, apt's lines it shows, which packages a removal marks as installed for others (the list's names the install newly installed, also where the names are worked out from what was installed before it), a simulated purge that would take more than the install brought, that installs a package, or whose output was cut off, a simulated autoremove's packages that the install brought and those it did not, what a package that stays needs, niri's default configuration found in a binary by its size and SHA-256 and given foot, another version's found by how it begins and where its braces close, a group's number and a person's name |

To add one:

1. Keep the code under test free of kernel imports (only `std`).
2. Register it as a module for the host tests in `build.zig` (the list next to
   `vfs`, `symbols` and `log_format`).
3. Add `tests/host/<name>_test.zig` and reference it from `tests/host/main.zig`.

## Reading a host test run

- **A passing run is quiet.** The host tests write nothing to stderr
  when they pass, and a missing tool skips through `error.SkipZigTest`,
  so it is only counted in the summary. The build runner prints any
  stderr under a yellow `run test stderr` heading that ends in `failed
  command: ...test --listen=-`, so stderr means a test failed and printed
  its diagnostics. Only the summary and the exit
  status say whether it failed: `Build Summary: 3/3 steps succeeded`,
  `test-host success`, status 0. So a test must say nothing when it
  passes or skips: one that does makes every first run after a change
  look failed, with no test named, and every rerun pass, being cached. In
  CI,
  which installs erofs-utils (`scripts/ci-debs.sh`), a missing
  `mkfs.erofs` or `fsck.erofs` is a failure instead (`CI` set). An
  image of Linux's `mkfs.erofs` that the host's own `fsck.erofs` does
  not take is left unread (erofs-utils 1.7.1, Ubuntu 24.04's, refuses
  or crashes on some of what its `mkfs.erofs` writes); `fsck.erofs`
  refusing an image `mkerofs` made is a failure everywhere, but for its
  crash on blocks smaller than a page.
- **CI stops a test that runs past 5 minutes** (`--test-timeout 5m`):
  it names the test, and the other tests still run.
- **A passing run is cached.** If nothing changed, `zig build test-host`
  does not run the tests again and prints no stderr. A rerun after a
  real failure does run them again. A rerun after a pass does not, so it
  shows nothing about a failure that comes and goes. To run the same
  binary many times, run it directly: the path is in the `failed
  command:` line, or under `.zig-cache/o/`. Run it from the checkout's
  root, without `--listen=-`. `-Dtest-filter=...` builds a binary with
  only the matching tests. A fresh `--cache-dir` makes `zig build` run
  them again too.
- **A crash shows where it happened.** A test that dies of a signal is
  reported as `terminated with signal ABRT with stderr:`, followed by the
  stack of the thread that crashed, even when that is a thread the test
  started.

## How the filesystems are tested

What is promised, and the formats, are in
[persistence](persistence.md). This is how each part of it is checked.

### myfs on the host

`tests/host/myfs_test.zig` and `myfs_damage_test.zig`, in `zig build
test-host`, run myfs's own code on a disk in memory.

| Test | What it does |
| --- | --- |
| Against a model | A seeded random sequence of operations (files, directories, both kinds of links, writes at random places with holes, truncation, removal, renames over what is there, modes, owners, times) is applied to a volume and to a model of a POSIX filesystem. Their results must agree, error for error, and after every commit and every reopen the volume is compared with the model (names, types, metadata, contents, hard links as one inode) and checked whole. Also on a volume often full, and with the operations for a layer among them (whiteouts, opaque directories, files with no name); a file with no name left at a reopen must be gone |
| The crash property | Every write and flush is recorded. At each flush of each commit, the disk is rebuilt as a crash there can leave it: the state of the last flush with each prefix of the writes since (each also with its last write torn, a random part of its 512-byte sectors through), and with subsets of them, since a device may persist any of its unflushed writes. Each state is checked whole, opened, and must be the last commit, or the one being made exactly when its superblock got there whole. The same on a disk that writes with Force Unit Access, where after such a write only that write is durable; a commit that left out its first flush is caught there |
| Damage | Field by field, with the checksums made right again where the point is that the field's own check finds it: each superblock field, the free-space map, each node header field, layout, key order and range, a pointer's checksum, entries, inodes, extents, data, links' targets in the tree. Opening refuses, an operation gives `Corrupt`, and the check names the damage |
| A mutation loop | Random bytes changed in used blocks (half with checksums made right again), the volume opened, walked, changed, committed and checked: nothing crashes, hangs or asks the device for a block outside it |
| Limits | A full volume, names of 255 bytes, thousands of entries in one directory, hundreds of directories deep, a file of a thousand extents, sparse files to the largest size, failing and read-only devices, unknown features, and `mkfs-myfs`'s same bytes for the same command line |
| A newer format | A newest superblock of an unknown version, block size or incompatible feature (in either slot) refuses the volume, for reading too, and the check reports it and is not clean (`fsck-myfs`'s status 4); the same superblock older than the valid one, or with its checksum wrong, is passed over. The commit that first sets each incompatible feature, whole or in two halves, is followed by a second, and both superblocks have it |
| The orphan list | Files open when their last name goes (by `unlink` and by a `rename` over them) are read and written on, listed on the medium and checked clean, freed when closed, kept by a read-only open and freed by a read-write one; a list that names a file with names, or a nameless file not listed, is found |
| Whiteouts, opaque directories, files with no name | Each operation, what the ordinary ones do with a whiteout, what they refuse, the feature not set before the first and set after it, a file never named freed by a reopen; and the check counts them and finds each kind of damage to them |
| Links' targets in the tree | Short targets are in the tree and hold no block, a long one is in a block; once a link's inode was read, its target asks the device for nothing where it is in the tree. A volume as one from before the feature checks clean, takes changes with the feature still off, and gets it with its first short link |
| Readers in parallel | Threads look up names, read inodes, file blocks and listings with the tree read in from nothing, while another makes and removes files beside them and commits with the readers still in; every reader finds every file whole, and the volume is clean after. With the readers not marked as in parallel it fails |

The names' hash, written out for the kernel's stack, is compared with
the standard library's SipHash-2-4 for every length of name.

### myfs in QEMU

`tests/kernel/myfs_cases.zig`, and the ring-3 programs
`tests/user/tmp.zig` (the same as `/tmp`'s) and `myfs.zig` (what only a
disk has), run a volume on a disk in memory and on the test disk's NVMe
partition, through the VFS and the system calls: committed by its timer,
on a disk that fails, from four threads at once, with readers on two
CPUs while two others make and remove files, move directories in
opposite directions and commit, and across mounts. `fsck-myfs` checks
the disk every scenario leaves behind.

### The crash replay

The `persist` scenario records every block write and flush its first
boot makes (`src/kernel/block/recorder.zig`). `tools/crash-replay`
replays them onto the disk the boot started from, cut short at every
point a crash could cut them, the way ALICE tests programs (Pillai et
al., OSDI 2014):

- every subset of the writes between two flushes, where they are few
  (up to 12); every prefix, with one write missing or not, where they
  are more;
- by the requests the record marks, every subset of whole requests and
  every request torn from its other end, with the rest of the stretch
  there or not;
- a write with Force Unit Access is durable from its end, the writes
  before it that no flush followed still there or not.

For the myfs volume (`crash-replay --myfs`) each state is checked by
`fsck-myfs`'s checker, opened, and held against the promises of the
programs that wrote it. `tests/kernel/myfs_persist.zig` holds what the
ring-3 program (`tests/user/myfs_persist.zig`) does and what it is
promised, one file for the program, the second boot and the replay. The
program prints a mark after each `fsync` returns, which the replay
follows:

- a file `fsync`ed is there whole once its mark is printed, one written
  through a shared mapping and synced with `msync` too;
- a file replaced by a temporary file renamed over it is always one
  whole version, at least the last synced;
- a file never synced is missing or a prefix of what was written;
- the layer's operations (a whiteout, a file with no name linked) are
  each whole or not there.

A second program in the same record is a .NET one
(`tests/fixtures/src/dotnet-persist`), which saves as .NET programs do:
its settings to a temporary file, `FileStream.Flush(true)` (an `fsync`),
then `File.Move` over the old file, or `File.Replace` with a backup (a
`link` and a `rename`); and a log appended to and synced a line at a
time. .NET has no call that syncs a directory, so a save is known to be
on the disk once something after it was synced. The settings are always
missing or one whole version, at least the last save marked; the backup
is missing or the version before, whole; the log is whole lines from the
first, at least those marked.

The scenario also makes changes while an `fsync`'s commit flushes (a
file written again, another made and written, a rename), so their writes
are in the record between that commit's tree and its superblock, and the
replay checks every state of them. The blocks of the page cache's own
record, in the disk's first megabyte, are replayed the same way with
their own invariant. The second boot checks the same promises through
the system calls.

### The overlay

On the host (`tests/host/overlay_test.zig`) an EROFS image made in
memory lies under a myfs volume on a disk in memory.

- **Against a model.** Seeded random operations (files made, written and
  removed, directories made and removed, renames over what is there,
  both kinds of link, modes, owners), on names the image has among
  others, are applied to the overlay and to a model of one plain tree
  with the overlay's rules, and agree error for error. Every few
  operations the two are compared whole, and the volume is committed,
  checked and opened again. The image's bytes never change. It runs by
  the paths alone, and with each name given as a walk finds it (the
  handles of its directory and of what is there).
- **Copies.** Files of the image are written, truncated, given modes,
  owners and times, linked to and renamed among the operations, and a
  few are held open and read what the model says their file holds,
  wherever its name went. A crash state after each step of a copy-up
  (made, each piece written, its times, named) is opened under an
  overlay of its own, which shows the image's file or the whole copy.
- **Cases besides.** A node open before the copy reading what was
  written after, a mapping's node staying the image's, and `fchmod`,
  `fchown` and `futimens` through an open node; names taken away, made
  again and renamed over; directories copied up with the image's
  metadata, removed and made again, and refused a rename; a listing's
  positions (`telldir` and `seekdir`), and a merged directory of
  thousands of names listed in pieces with names made and taken away
  between them (each there throughout listed once, none twice); changes
  in a directory of the state alone asking the state by the handle only,
  and the image nothing; three layers, with a whiteout and an opaque
  directory in the middle one; and the whole tree walked, each name
  listed with the number `stat` gives it and none twice.

In QEMU, `image_cases.overlayCase` lays a myfs in memory over the
initrd, and the `image` scenario does the same on the disk across a
restart, with copies of every kind ([the scenarios](#qemu-integration-test-scenarios)).

### Device and inode numbers

`/test/inodes` (`tests/user/inodes.zig`) walks the whole tree from `/`,
with `/proc`, `/sys` and `/dev`: no two names of files with one name
each, or of directories, have one device and inode; every listed number
is the one `lstat` gives (`.` and `..` too); no number is or looks like
an address of the kernel's; and each
mount point is a device of its own, as `/proc/self/mountinfo` says.
busybox's `tar`, `cp -a` and `du` take two names of one file for one,
and its `find -xdev` stays on its device (`tests/compat/busybox.sh`).

### FAT32

`tests/host/fat32_write_test.zig` replays every crash state of FAT32's
writes as `tools/crash-replay` replays the QEMU runs: a file grown and
cut short, files and directories made, a file removed, one renamed over
another, a directory moved and one grown, files removed and their
clusters taken by a file written after. Each state is checked for what
[persistence](persistence.md#fat32) says a crash can leave. With any one
of the flushes `fat32.zig`'s rules need taken away, the replay refuses
states. Linux's `fsck.fat` checks what MyOS wrote, on the host and on
the disk every QEMU scenario leaves behind.

## TCP scripts

`tests/tcp-scripts/*.pkt` are exchanges written in
[packetdrill](https://github.com/google/packetdrill)'s language, played
against the TCP core (`src/kernel/net/tcp.zig`) by
`tests/host/tcp_script.zig` in `zig build test-host`: segments that come
(`<`), segments the core must send (`>`, on time within
`--tolerance_usecs`, 4 ms by default), the socket calls of a program,
and assertions on the connection's state. A script fails at the first
line the core does not do as written, and says which line, what was
sent instead, and when:

```
sack-recovery.pkt:29: the sequence number differs:
  sent:   > . 1:1001(1000) ack 1 win 32767
  line:   +0    > . 10001:11001(1000) ack 1
  time:   0.200000 s
```

The runner is the stack around the core, as small as it can be: one
peer (192.0.2.1) and one machine (192.168.0.1), descriptors for sockets,
a listener's queue, a reset for a segment nobody takes, the connections'
timers run on a simulated clock (so a script of minutes takes
milliseconds). Each script says at its top what it shows; they are
MyOS's own (packetdrill's and Linux's are GPLv2 and not copied here),
covering what Linux's corpus covers for what the core has: the
handshake from either side and at once from both, a refused connection,
the SYN and data timers and their backoff, a closed window probed,
keepalive, TIME-WAIT, resets and SYNs as RFC 5961 says, delayed
acknowledgments and Nagle, SACK and D-SACK as a receiver tells them,
SACK's recovery, RACK's reordering window, tail loss probes and
Proportional Rate Reduction.

What the runner takes of packetdrill's language:

- Times: `0.1` (from the start), `+0.1` (after the line before), `*`
  (any time, for a segment sent), `0.1~0.3` (a segment sent in that
  span), `0.1...0.3` (a call that returns at the second time).
- Segments: flags (`S F R P . U E W`), `start:end(length)`, `ack`, `win`,
  and the options `mss`, `wscale`, `sackOK`, `TS val ecr`, `sack l:r`,
  `nop`, `eol`, `...`. Numbers are relative to each side's first; a
  timestamp echoed in what comes is mapped to the core's clock by the
  first timestamp it sent.
- Calls: `socket`, `setsockopt` and `getsockopt` (`SO_REUSEADDR`,
  `SO_REUSEPORT`, `SO_KEEPALIVE`, `SO_LINGER`, `SO_RCVBUF`, `SO_SNDBUF`,
  `SO_ERROR`, `TCP_NODELAY`, `TCP_QUICKACK`, `TCP_KEEPIDLE`,
  `TCP_KEEPINTVL`, `TCP_KEEPCNT`), `fcntl` (`O_NONBLOCK`), `bind`,
  `listen`, `accept`, `connect`, `write`, `send`, `read`, `recv`,
  `shutdown` (`SHUT_WR`), `close`, with results such as `= -1 EAGAIN
  (...)`.
- `%{ assert tcpi_snd_cwnd == 10 }%`: assertions only, `name op number`,
  of Linux's `tcp_info` names where the core has the same (in their
  units: `tcpi_snd_cwnd`, `tcpi_snd_ssthresh`, `tcpi_snd_mss`,
  `tcpi_rto`, `tcpi_retransmits`, `tcpi_state`, `tcpi_ca_state`) and the
  core's own (`myos_pipe`, `myos_cwnd`, `myos_reo_wnd`,
  `myos_reordering_seen`, `myos_tlp_out` and others: `fieldValue`).
- Options: `--tolerance_usecs`, and MyOS's `--myos_local_isn`,
  `--myos_remote_isn` (to make the numbers wrap), `--myos_rcvbuf`,
  `--myos_sndbuf`.

What differs from packetdrill, and why:

- There is no kernel, tun device, Python or shell. A line in backquotes
  is refused (one that runs `defaults.sh` is passed over: Linux's
  defaults are taken to be MyOS's), and so is Python other than an
  assertion.
- A blocking call does not block. One that would must say when it
  returns (`start...end`) and is made then; a blocking `connect` that
  returns 0 is checked when the connection opens or fails.
- Options are compared by what they say, not their bytes (MyOS writes
  them in its own order and padding), and what comes is written by the
  core's own writer, so a script cannot send malformed options
  (`tests/host/tcp_wire_test.zig` does that). A segment sent with no
  option list in the script is not checked for options (packetdrill
  checks that it has none).
- Linux's numbers are not MyOS's: windows (a 64 KiB buffer told in
  whole segments), the window scale (the buffer's), the timestamps'
  clock (milliseconds from 0). Timers are the RFCs' as MyOS has them,
  mostly Linux's defaults, so Linux's scripts mostly keep their times.
  Where the core does otherwise the scripts say so: a closed window is
  probed with a byte of data (Linux sends an empty segment one number
  back), keepalive gives up without a reset, a segment sent again does
  not keep the PSH of the first copy.

To add a script, write `tests/tcp-scripts/<name>.pkt` with a comment at
its top saying what it shows, and add it to `tests/tcp-scripts/
scripts.zig`. To see one alone: `zig build test-host -Dtest-filter="every
TCP script"` runs them all and prints each that fails. When the core is
changed on purpose a script shows what changed; check the new segments
against the RFC before taking them into the script.

## Fuzzing

Two kinds of fuzz tests run on the host:

- **Fixed-seed** tests are ordinary tests that feed thousands of generated
  inputs to the code (the ELF validator, the page bitmap and the timer
  queue against models; random segments at an open TCP connection, and
  recorded segments damaged at random at connections in every state and
  through the frame parsers; DHCP and IP fragments mutated). The same
  inputs every run, so they run in `zig build test-host` and CI.
- **Coverage-guided** tests call `std.testing.fuzz`. In an ordinary run
  each executes once. Under the fuzzer they run for as long as they are
  left to, and the fuzzer keeps the inputs that reach new code:

  ```bash
  zig build fuzz-host --fuzz=5M                           # five million cases, then a report
  zig build fuzz-host --fuzz=5M -Dtest-filter="elf image"   # one test
  zig build fuzz-host --fuzz                              # until stopped, with a web page showing coverage
  ```

  Today: the ELF validator and the ELF symbol table. `fuzz-host` is the
  host tests built with LLVM, which the instrumentation needs
  (`zig build test-host --fuzz` finds nothing to instrument). What the
  fuzzer has learned is kept in `.zig-cache`. A failure is reported like
  a failing test.

To add one, write `fn fuzzOne(_: void, smith: *std.testing.Smith) !void`,
which builds an input from the choices `smith` hands out and checks the
result, and a test that calls `std.testing.fuzz({}, fuzzOne, .{})`. Start
from a valid input and let the fuzzer overwrite parts of it: from pure
noise it rarely gets past the first check.

## Coverage

`zig build coverage` runs the host tests under [kcov](https://github.com/SimonKagstrom/kcov)
and writes an HTML report to `zig-out/coverage/index.html`. It needs `kcov`
installed (most distributions package it; on Ubuntu 24.04, build it with
`scripts/install-kcov.sh`). Coverage covers host-tested code only; kernel code that runs only in
QEMU is checked by the scenarios above instead.

Coverage uses its own build of the host tests with the LLVM backend: kcov
cannot read the debug info of Zig's self-hosted x86 backend (used by
`zig build test-host`) and would report 0 lines.

That build is slower at some things than the other one, and it runs on
whatever machine CI gives the job. A test that compares many bytes many
times compares them by `memcmp` (compiler-rt's, built optimized), not by
`std.mem.eql`, which a Debug build by LLVM runs a byte at a time: the page
cache's three random tests (`pagecache_test.zig`, every page of every
object against the model after each of 120 000 steps) are fifteen times
faster so. All the host tests in this build take about a minute on four
CPUs. To see where such time
goes: `zig build debug-test-host -Dtest-filter=...`, then `perf record
zig-out/bin/debug-unit-tests`. (The runner's progress lines reach a pipe
in blocks, so the time between two lines is not the time of a test.)

## CI

Changes to code reach `main` through pull requests; a change of
documentation alone may be pushed to `main` directly. `.github/workflows/ci.yml`
runs the tests on a pull request, and only the release on a push to `main`:
what was tested is not built and tested again.

```
Tools ──┬── Host tests
        ├── Host test coverage
        ├── Release ISO
        └── Build (Debug | ReleaseSafe | ReleaseFast)
              ├── QEMU tests | tests_smp | tests_kvm | others   (per mode)
              │     (ReleaseSafe also: userland | desktop | gpu)
              └── QEMU uefi tests | tests_smp | hpet_off | others
                                  (Debug only: every scenario under OVMF)
```

A pull request is 26 jobs, the 19 QEMU jobs at once. The longest path is
the tools lookup, a build (3 to 4 minutes with packing and upload) and
the longest QEMU job, each against a limit of 30 minutes: about 6
minutes for `tests`, 8 to 10 for an `others`, and in ReleaseSafe 8 to 11
for `userland` (its boot into the installed Debian 6 to 8½ of them), 6
to 7½ for `desktop` and about 9 or more for `gpu`.

| Job | When | What it does |
| --- | --- | --- |
| **Tools** | Every event | Looks up the cache of every tool (Zig, Limine, QEMU, xorriso, kcov), of the C library for test images (`sysroot/`), of the test fixtures (`tests/fixtures/bin`: the one job with Go, .NET and Rust), of the Ubuntu packages the jobs run with (`scripts/ci-debs.sh`), of the seed and of the archive (`scripts/fetch-seed.sh`), and builds and saves what is missing |
| **Host tests** | Pull requests | `zig fmt --check`, `zig build test-host`, the model checks and the tests of the scripts (`test-next-version.sh`, `test-check-frames.sh`, `test-check-tools.sh`): what does not depend on the kernel's build mode, once |
| **Host test coverage** | Pull requests | `zig build coverage`, and uploads the report. Informational: it does not fail the workflow, and it does not stand in for the host tests (it runs an LLVM build of them) |
| **Build** (each mode) | Pull requests | Builds the kernel, the test kernel and the apps; runs the stack frame and syscall dispatch checks, which read that mode's kernels; packages the test image (`scripts/build.sh --package-test`, with the fixtures as cached: `MYOS_FIXTURES_PREBUILT=1`); builds the docs (Debug only); uploads what the QEMU jobs need as `build-<mode>` |
| **QEMU** (each mode × `tests`, `tests_smp`, `tests_kvm`, `others`; ReleaseSafe also `userland`, `desktop`, `gpu`) | Pull requests | Unpacks its mode's build and boots scenarios from it without building anything (`MYOS_TEST_PREBUILT=1 scripts/test-qemu.sh ...`) |
| **QEMU uefi** (Debug × `tests`, `tests_smp`, `hpet_off`, `others`) | Pull requests | Every scenario but the KVM one, booted through OVMF as a machine that never booted before ([above](#what-every-boot-has)) |
| **Release ISO** | Pull requests | `scripts/test-release.sh`: a release built as the release job builds it, and its ISO booted with the release kernel |
| **Release** | Pushes to `main` | Tags the commit and publishes a GitHub release ([releases](development.md#releases)) |
| **Seed** (`.github/workflows/seed.yml`) | When `tools/seed/make.sh` changes in a pull request, and by hand | Makes the seed with `mmdebstrap` and keeps it as its run's artifact for 90 days; it publishes nothing and only reads the repository |

**Tools.** The other jobs only restore (`.github/actions/tools`, where
the keys are); a cache missing there fails the job, saying which,
instead of building the tool again in every job at once (run the failed
jobs again). The job also runs on a push to `main`, because what is
cached there is what every pull request can restore; a pull request's own
caches are its alone. The seed is fetched from the newest artifact of the
"Seed" workflow made on `main`, by the checksum the repository pins, and
never made here (this is the one job with `actions: read`); the archive
is the same workflow's other artifact
([development](development.md) says how both are made and what to do
when the artifact and the cache are both gone).

**Build.** The artifact `build-<mode>` is a tar of the test image, its
initrd tree, the NVMe test disk, `zig-out/bin`, the console font, and the
image with the seed (`os-seed.iso`) where the seed was fetched: about 135
MB, kept 7 days. The host's programs in it (`net-peer`, `fsck-myfs`,
`crash-replay`, ...) are built for any x86-64 CPU, not the build
runner's: the QEMU jobs may get another CPU.

**QEMU.** The three long suites have a job each: they time things, so
they are never booted next to each other on one runner (four CPUs).
`others` is `scripts/test-qemu.sh --except tests tests_smp tests_kvm`:

- `tests_fxsave`, `hpet_off` and `e1000e`, each its own boot; the short
  scenarios, booted at once as locally; `persist`, `image`, `shell`,
  `install`, `seed`, `userland`, `modetest` and the desktops; and the
  KASLR check, which compares the boots of the run it is in.
- `MYOS_SEED_REQUIRED=1`: a build that came without the seed's image
  fails `seed` and `userland` instead of skipping them.
- ReleaseSafe alone, the build a release is made with, runs `apt`
  against the archive of Debian's own packages; the Debug and
  ReleaseFast jobs leave that out, saying so (`MYOS_USERLAND_APT=0`),
  and with it `modetest` and the desktops. Under the emulator those
  scenarios are too long for one job, so ReleaseSafe has three more
  parts, which its `others` leaves out (the step that runs the
  scenarios lists them in one place): `userland`; `desktop`, which is
  `modetest`, `desktop` and `desktop_virtio`; and `gpu`, which is
  `virgl`, `desktop_virgl` and `desktop_niri`. Those three restore the
  archive, and `gpu` niri too; `gpu`, and the other modes' `others`,
  load `vgem` for a render node.
- In Debug `others` leaves `hpet_off` out: the UEFI job runs it on the
  same kernel and the same machine without an HPET.
- Two parts enable `/dev/kvm` (a udev rule: the hosted runners have KVM,
  and only the device's permissions keep the runner's user from it):
  `tests_kvm`, and the Debug `others`, for `userland`'s boots with `dpkg`
  alone, whose install after the removal is then all of Debian again
  with a boot into it. The step that enables KVM fails those two jobs
  where `/dev/kvm` cannot be used: they would pass with `tests_kvm`
  skipped or the `dpkg` boots left out, a gate that never ran.
- Every other scenario of the Debug `others` runs under the emulator
  (each names the emulator's CPU itself), and the release builds' do
  throughout, `userland`'s boots with `dpkg` too (`MYOS_USERLAND_CPU=max`
  in those jobs): the emulator is slow and interleaves differently, and
  that is where timing bugs show.
- In the `tests` part, after the suite, the `/tmp` cases are run once
  more with the cases before them filtered out
  (`MYOS_TEST_CASES="/tmp"`): a case's memory check has to hold when the
  cases it follows do not run.

A failed job uploads its serial logs as `serial-logs-<mode>-<part>`. A
failed job that runs `userland` (the Debug and ReleaseFast `others`,
ReleaseSafe's `userland`) also uploads what the host served in each boot of
`userland` (`served.log`, and the whole server's `serve.log`) with the
pcap of the boot into Debian where its checks failed, as
`userland-net-<mode>`, kept 7 days: logs only, and the pcap with each
frame cut to its 54 bytes of headers (`MYOS_USERLAND_PCAP_MAXLEN=54`), so
nothing of Debian's packages is in it.

**QEMU uefi** is a job of its own (a job's conditions cannot read the
matrix), split into parts that run at the same time as the BIOS job's
are. Its `others` is `scripts/test-qemu.sh --except tests tests_smp
tests_kvm hpet_off`. Debug only: the firmware's boot path is one whatever
the optimize mode is, and Debug is where the kernel's own checks are
strongest. The job installs OVMF if the runner's image lacks it, and
uploads `serial-logs-Debug-uefi-<part>` on failure (and `others` what the
host served to `userland`, `userland-net-Debug-uefi`; under UEFI that
scenario has no boot into Debian, so no pcap).

**Release ISO.** The files of a release are the ISO, the kernel with
symbols and `SHA256SUMS`, and no other; the ISO holds the kernel, Limine,
the system's image and an initrd of only the drivers, and its command
line is `root=boot-image` alone. The test takes the released file from an
empty disk to a program `apt` installed:

1. Booted with an empty disk, it comes to the prompt (its console logs
   root in without a password) and says that it runs from memory; nothing of Debian's is there (no `dpkg`, no C
   library: a dynamically linked program put in the image for the test
   cannot start); `userland install debian` refuses; `myos-install`
   installs onto the disk, with root's password from a file.
2. The disk alone is booted: root logs in with that password, the state
   is over the image and a file is kept.
3. With the seed (restored in this job too, a failure without it), the
   disk again: `userland install debian` at its prompt, from the seed's
   packages made into `.deb` files again and served by the host as the
   scenario `userland` has them (`scripts/test-archives.sh`,
   `tools/net-peer --serve`), installs all 69 with Debian's `dpkg` and
   makes the link.
4. The boot into it: root logs in with the same password, carried into
   Debian's tree, `/bin/sh` is `dash`, `dpkg --audit` is clean, the
   file from before is there, the dynamically linked program runs, and
   `apt-get` updates from the host and installs a small package by name
   with the one it depends on, which runs.

It builds its own image and takes nothing from the build jobs, so it
runs beside them. The first two boots take about 3 seconds under the
emulator on a development machine and the two with Debian about 1 min
45 s; the rest of the job's time is its release build. Its logs are
uploaded as `serial-logs-release-iso` on failure.

To run one part again, open the run on GitHub and use **Re-run failed
jobs** (or a single job's re-run button): a QEMU job downloads its
mode's build again (the artifact is kept 7 days) and does not rebuild.
`gh run rerun <run-id> --failed` does the same from the command line.
Locally the same parts are `scripts/test-qemu.sh tests_smp`,
`scripts/test-qemu.sh --except tests tests_smp tests_kvm` and so on.

A pull request's checks test its merge with `main` as `main` was when they
ran. If `main` has moved since, bring the branch up to date (which runs
the checks again) before merging: two changes that each pass can still
break each other.

To check that a failing run publishes its serial logs, start the workflow by
hand with **simulate failure** enabled (Actions → CI → Run workflow, or
`gh workflow run ci.yml -f simulate_failure=true`). The QEMU tests then fail
on purpose after running, and each QEMU job uploads
`serial-logs-<mode>-<part>`.

CI uses the same tool versions as development. They are written down in
one file, `tools.versions`, with the checksum of each release archive:

| Tool | Installed in CI by |
| --- | --- |
| Zig | `scripts/install-zig.sh` (binary from ziglang.org) |
| Limine | `scripts/install-limine.sh` (release tarball) |
| QEMU, virglrenderer | `scripts/install-qemu.sh` (built from source: the x86-64 system emulator only, with virglrenderer built into its prefix for the virtio-gpu's 3D side) |
| Mesa (llvmpipe, lavapipe) | `scripts/install-mesa.sh` (built from source with Ubuntu's LLVM 20 and a pinned meson run from its source, into a prefix of its own; the GPU scenarios' QEMU uses it through `MYOS_MESA`, as Ubuntu 24.04's Mesa crashes QEMU with Venus on lavapipe) |
| xorriso | `scripts/install-xorriso.sh` (built from source) |
| kcov | `scripts/install-kcov.sh` (built from source) |

`scripts/check-tools.sh` compares the tools on `PATH` with that file. Every
`zig build` checks Zig, `zig build test-qemu` checks Limine, QEMU and
xorriso too, `zig build coverage` checks kcov, and `scripts/build.sh`
checks what makes the ISO. Each CI job also checks the tools it restored,
as a step of its own.

- **In CI** (the `CI` variable is set) a missing tool or another version
  fails the job.
- **On a development machine** it prints a warning and carries on, because a
  distribution's packages move on by themselves:

  ```
  warning: tool versions differ from tools.versions (CI uses exactly those):
    qemu: found 11.2.0, want 11.1.3
  ```

  Either install the pinned version (`scripts/install-qemu.sh ~/tools/qemu`,
  then put `~/tools/qemu/bin` first in `PATH`), or move the project to the
  new version. `MYOS_STRICT_TOOLS=1` makes the check fail locally as it
  does in CI.

To move to a new version of a tool, change its version and checksum in
`tools.versions`: the install scripts, the check and the CI caches all
follow from that file. `scripts/test-check-tools.sh` tests the check with
fake tools.

The console font comes from `scripts/fetch-font.sh`. `objdump`, for the
stack frame check, is the one tool taken from the runner's distribution as
the runner has it. The packages from Ubuntu the jobs run with (`fsck.fat`,
`mdir` and `mtype`, `mkfs.erofs` and `fsck.erofs`, and the shared
libraries of the cached QEMU, Mesa and kcov, and Ubuntu's Mesa, which a
QEMU without `MYOS_MESA` draws with) are fetched by the tools job and installed from its cache
(`scripts/ci-debs.sh`), so a run whose caches are there fetches nothing
from Ubuntu's mirror; if they do not install, the script takes them from
the mirror. What building QEMU, Mesa and kcov needs comes from the mirror,
only when the tools job builds them.

The tools job caches the Zig toolchain, Limine, and the QEMU, xorriso and
kcov builds (keyed on `tools.versions` and the install script, so a version
change rebuilds each once; QEMU takes several minutes to build when its
cache is empty), the Mesa build (keyed on its own versions in
`tools.versions` and its script, so that it is built again only when they
change; restored by the jobs that run the virgl scenarios alone), the C library, the fixtures (keyed on their sources, their
script and `tools.versions`) and the Ubuntu packages. The jobs that
compile (host tests, coverage, the builds and the release test)
each cache the Zig build cache `.zig-cache`. The build cache is keyed on job, build mode,
`tools.versions` and `build.zig` only, not on the sources: what it saves is compiler-rt,
the build runner and unchanged programs (about 80 s from nothing), while the
kernel is recompiled on every change anyway. A commit that changes `build.zig`
therefore builds from an empty cache once per job. Zig's cache is
content-addressed, so a restored cache never gives stale results. The release
job builds from an empty cache on purpose. To change the Zig
version, update its version and checksum in `tools.versions`.
