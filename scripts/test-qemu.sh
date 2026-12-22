#!/usr/bin/env bash
# Boot the test kernel in QEMU once per integration-test scenario and check
# its serial output. The scenario name reaches the kernel through QEMU's
# fw_cfg device (opt/myos/scenario).
#
# Usage: scripts/test-qemu.sh [scenario...]   (default: all scenarios)
#        scripts/test-qemu.sh --except scenario...   (all but those)
#
# Scenarios:
#   tests  run the in-kernel test suite; must report MYOS_TEST_PASS
#   tests_fxsave  the part of the suite where it matters (the cases marked
#                 `.fxsave` in tests/kernel/main.zig), on a CPU without XSAVE and AVX, so the
#          kernel saves x87/SSE state with FXSAVE
#   tests_smp  the same suite on a machine with four CPUs: all must come
#          up, each with its own state, set up like the boot CPU
#   tests_kvm  the four-CPU run on the host's own CPU, with KVM: real
#          hardware and real parallelism instead of the emulator. Skipped
#          where KVM cannot be used, or where the kernel refuses the host CPU
#   hpet_off  the suite on a machine without an HPET (`-machine hpet=off`,
#          as some firmwares hide it): the clocks go without it, and every
#          case must pass as on a machine with one
#   e1000e  the network cases through the e1000e card (`-device e1000e`,
#          QEMU's 82574L) instead of virtio-net: the driver of a real
#          machine's card, under the same interface
#   e1000e_amd  the same behind AMD's IOMMU (`-device
#          amd-iommu,intremap=off,dma-remap=on`) instead of Intel's
#   input  the input devices with events the host injects through QMP: the
#          PS/2 keyboard and mouse, and a virtio keyboard and tablet bound
#          to the display (`display=video0`), so that what is addressed to
#          it reaches them and the rest the PS/2 devices; /test/evdev reads
#          each from its /dev/input/event<n>
#   userdriver  a driver that runs as a process: QEMU's `edu` device
#          behind Intel's IOMMU (`-device intel-iommu,intremap=on`, which
#          wants `kernel-irqchip=split`), driven by /test/pcidev from ring
#          3: its interrupt, its DMA, DMA outside its memory stopped by
#          the IOMMU, the driver killed and the device taken back; and a
#          node of its driver's own (/test/nodedrv), whose ioctls the
#          kernel forwards to it, used by /test/nodeuse; and a DRM render
#          node its driver serves (/test/drmdrv), used by /test/drmuse;
#          then made a disk (/test/blockdrv) and a Wi-Fi radio
#          (/test/wifi_radio, joined by /test/wifi_join radio) whose
#          drivers are processes; and a second display device
#          (`bochs-display`) whose driver is run by hand (/test/pcidev
#          display): given its display at its attach, not while the
#          firmware's card is open, and the firmware's card back when
#          it is gone
#   userdriver_amd  the same behind AMD's IOMMU (as `e1000e_amd`)
#   nvme_proc  a second NVMe controller, with a copy of the test disk,
#          driven by its own driver process (/test/nvmedrv, behind
#          VT-d), beside the first: its reads, writes and
#          flushes, faults the test kernel asks of it, 256 large requests
#          at once, a myfs volume written while the driver is killed
#          (checked by fsck-myfs after), a controller given up on
#   virtio_gpu  a virtio-gpu of two outputs beside the VGA the console
#          is on: /test/drm_virtio sets modes and flips on its card,
#          then the host turns the second output on and resizes the
#          first (tools/vnc-resize, through a VNC server of each output,
#          as a viewer's window resized asks), and the hotplug event and
#          the outputs' new modes are checked, and both outputs set to them;
#          its driver, a process behind the IOMMU, is killed while both
#          show pictures, and the host's pictures of them taken after
#          the next has made them again (MYOS_VIRTIO_GPU_CPU, default
#          max: the CPU model, host for timing under KVM)
#   virgl  a virtio-gpu with its 3D side (`virtio-gpu-gl-pci` on QEMU's
#          D-Bus display with OpenGL: virglrenderer on the host's OpenGL):
#          /test/drm_virgl has the host's renderer draw for it, maps
#          blobs (with blob=on and a host-visible region where QEMU has
#          them: gl_options), and cannot reach another process's
#          resources
#   panic  fail a subsystem assertion; must print a symbolized backtrace
#   panic_smp  panic on a machine with four CPUs that are all printing;
#          the report must come out whole, with nothing after it
#   fault  page-fault in kernel mode; must print CR2 and a symbolized backtrace
#   smap   read user memory from the kernel outside a user copy; must page-fault
#   smep   execute user memory from the kernel; must page-fault
#   double_fault  fault with an unusable kernel stack; must print a
#          double-fault report instead of triple-faulting
#   stack_overflow  recurse until a kernel stack is used up; must hit the
#          guard page and be reported as a kernel stack overflow
#   use_after_free  write to freed heap memory; the next allocation must
#          panic, naming the address
#   relro  write to a table of function pointers that the bootloader
#          relocated; it is read-only once the kernel runs, so must page-fault
#   text_alias  write to kernel code through the direct map of physical
#          memory; it is read-only there too, so must page-fault
#   lock_order  take two spinlocks against the lock order; must panic,
#          naming both
#   sleep_with_lock  sleep while holding a spinlock; must panic
#   persist  boot twice with the same copy of the NVMe disk: the first
#          boot writes blocks made from a random token and flushes, the
#          second must read the same token back; then the same through
#          the page cache, synced and not, with the first boot's block
#          writes recorded and replayed at every crash point
#          (tools/crash-replay)
#   image  boot twice with the same copy of the NVMe disk, its EROFS
#          partition as the root and its myfs partition as the system's
#          state laid over the whole tree: the first changes names and
#          directories of the image (and puts another program at
#          /usr/sbin/init), the second must find all of it as the first
#          left it, and the image is never written
#   shell  the system as a user boots it: init starts the shell, and a
#          session is typed over the serial line (tests/shell/session.txt):
#          commands, pipelines with Zig and C programs, redirection, line
#          editing, Ctrl+C, Ctrl+Z with jobs, fg and bg, &, a shell that
#          ends and is started again, with the variables the first put in
#          /etc/environment and /root/.profile (the test disk's myfs
#          partition is the state over the whole tree); then the machine
#          is booted again with that disk, and the variables are there
#   seed   the first boot with Debian's first tree beside the image (the
#          seed, zig-out/test/os-seed.iso, whose command line names the
#          userland `debian` and asks init to unpack it) and an empty
#          state volume: the tree is made at
#          /var/lib/myos/userlands/debian on the volume and laid over the
#          root, init unpacks the seed into it before the shell, and a
#          session in Debian's shell runs dpkg
#          (tests/shell/session-seed.txt); the second boot, with that disk
#          and without the command line's words, unpacks nothing and
#          comes to MyOS's own prompt, with the tree seen on the volume
#          (session-seed-plain.txt), and names the tree with the volume's
#          link; the third, with `-- seed` alone, lays the linked tree
#          over the root and unpacks nothing (session-seed-reboot.txt).
#          Skipped where there is no seed (MYOS_SEED_REQUIRED=1: a
#          failure instead)
#   apt    Debian's own dpkg and apt on the seed's tree, with the network
#          outside: run only when named (it is not among the scenarios a
#          run without arguments boots, and CI does not run it), since it
#          fetches from Debian's snapshot archive. Three boots on one
#          state volume: the seed unpacked (session-apt-seed.txt); then
#          `dpkg --configure -a`, `apt-get update`, packages installed,
#          run, installed again and removed (session-apt.txt); then a
#          restart, with what was installed there (session-apt-reboot.txt).
#          With KVM where /dev/kvm can be used. MYOS_APT_TIMEOUT is a
#          boot's limit in seconds (1800). Skipped where there is no seed
#   userland  `userland install debian` and `userland remove debian` at
#          MyOS's own prompt, against a copy of an archive the host
#          serves (net-peer --serve). Two boots on the test disk with
#          three tiny packages: a wrong checksum refused, the right list
#          fetched and unpacked, and the step that needs Debian's dpkg
#          failing as it must without one; the tree removed (asked: n,
#          then y) and installed again (session-userland.txt); then a
#          boot where the tree has the name of one whose removal was cut
#          off, which init has finished (session-userland-reboot.txt).
#          With a seed, four more on an empty state volume of 2 GiB,
#          with the seed's packages made into .deb files again
#          (tools/seed-debs): the install cut off inside dpkg and gone
#          on with, to the volume's link (session-userland-dpkg.txt);
#          then a boot with `userland=none`, MyOS alone beside the tree
#          the link names, where its removal is asked and declined
#          (session-userland-alone.txt); then the boot the link makes
#          Debian's, with dpkg's database
#          whole and one more package installed by apt, where Debian is
#          marked to be removed (session-userland-debian.txt; with the
#          archive, zig-out/archive/archive.tar or MYOS_ARCHIVE, which
#          `scripts/fetch-seed.sh archive` fetches once one is pinned,
#          apt also updates from Debian's own signed index there and
#          installs curl, python3, openssh-server, git and others by
#          name, which run, and upgrades libc6 under what runs, and
#          Debian's own `dpkg --root` installs the seed's packages
#          and vim into an empty tree on the volume, its scripts run in
#          the tree by `chroot`: session-userland-apt.txt; with
#          MYOS_USERLAND_ROOT=all into one on a tmpfs too and vim
#          through a bind: session-userland-root-more.txt; and over
#          TLS where the host has openssl: session-userland-tls.txt; MYOS_USERLAND_APT=0
#          leaves that out, saying so; MYOS_USERLAND_PCAP_MAXLEN cuts
#          each frame of that boot's pcap to its first bytes), and a
#          .NET program runs under Debian's own C library; with the
#          archive, one more boot into it, where all of that is there
#          after the restart, git is removed with apt, and Debian is
#          marked to be removed instead (session-userland-restart.txt);
#          then the
#          boot that removes it, MyOS's own again with the volume's room
#          back, and installs anew (session-userland-removed.txt): the
#          three tiny packages, or with KVM all of Debian and a sixth
#          boot into it (session-userland-again.txt;
#          MYOS_USERLAND_AGAIN=full or =tiny asks for either). With KVM
#          for those where /dev/kvm can be used (MYOS_USERLAND_CPU=max:
#          the emulator; MYOS_USERLAND_TIMEOUT: a boot's limit in
#          seconds, 600, and twice that for the boot with the archive)
#   modetest  libdrm's own `modetest` and `drmdevice` on the display:
#          one boot of the image with the seed on an empty state volume,
#          the seed unpacked, then Debian's apt installs libdrm-tests and udev
#          from the archive the host serves (zig-out/archive/archive.tar
#          or MYOS_ARCHIVE, as the userland scenario's), `drmdevice`
#          lists the card with its bus, Debian's udevd is started and
#          every device triggered (its events seen by `udevadm monitor`,
#          the input devices' properties by `udevadm info`), `udevadm
#          info` shows the card as udev finds it, `modetest` lists the device and
#          sets the mode with its pattern, and with page flips; then a
#          panic is forced while it shows the pattern
#          (session-modetest.txt). QEMU's `screendump` is taken of each
#          (QMP) and held to the pattern libdrm's rules make for the
#          screen's size (tools/screen-check): SMPTE, SMPTE or plain while
#          flipping, and the panic's report read off the SMPTE pattern it
#          was drawn over. Skipped where there is no seed or no archive,
#          or under UEFI (MYOS_SEED_REQUIRED=1: a failure without them,
#          once an archive is pinned; MYOS_USERLAND_APT=0 leaves it out,
#          saying so, as it leaves out the userland scenario's apt). With
#          KVM where /dev/kvm can be used (MYOS_USERLAND_CPU=max: the
#          emulator)
#   desktop  the first desktop: as modetest, apt installs sway, foot,
#          seatd, udev, evtest, wayland-utils, wlr-randr and grim, and
#          Mesa from trixie-backports (its versions those of
#          tools/archive/backports.list, as in the other desktops that
#          draw with it, desktop_virgl and desktop_niri); then
#          udevd, evtest on the keys and the move QEMU injects (QMP),
#          seatd without a virtual terminal, a person made with useradd
#          and chpasswd who logs in on the console through MyOS's
#          `login` (their runtime directory theirs, full at its limit),
#          and sway as that person drawing with the CPU, two foot
#          windows opened through swaymsg, a command typed into one by
#          QEMU's virtio keyboard, wlr-randr, wayland-info
#          and grim, the focus moved and a window closed; then vkcube
#          on lavapipe and a short glmark2 (OpenGL ES) on llvmpipe, its
#          score shown; the person logs out and their runtime directory
#          and processes are gone (session-desktop.txt). QEMU's
#          `screendump` of the two windows and of the one left is held by `tools/screen-check
#          desktop` to sway's bar, the windows and the typed command's
#          output, and those of vkcube's and glmark2's windows (four
#          each, a second apart) by `tools/screen-check frame` to
#          frames a client rendered (`client_frames`);
#          the first is kept as desktop.png. Skipped as modetest is,
#          with KVM as modetest (MYOS_USERLAND_TIMEOUT: the boot's limit
#          in seconds, 1200)
#   desktop_virgl  as desktop, on a virtio-gpu with its 3D side (as
#          virgl's, which it needs a render node of the host's for):
#          apt installs sway, foot, seatd, udev, grim, Mesa's OpenGL and
#          glmark2; a person in groups video and render logs in through
#          `login` and runs sway with OpenGL ES through Mesa's virgl on
#          the render node, which udev's rule gives to group render and
#          user 1000 without it is refused; a foot
#          window, then glmark2, whose renderer is virgl, then (with
#          Venus: QEMU's venus= and a Vulkan driver on the host) vkcube,
#          whose device is Venus (session-desktop-virgl.txt). grim's
#          pictures of sway's output, sent over the serial line, held by
#          `tools/screen-check desktop` and `frame`. Skipped as modetest
#          is. Without Venus, vkcube is a failure in CI and with
#          MYOS_VENUS_REQUIRED=1, else said as skipped. Venus runs on
#          the host's Vulkan driver for the GPU the host's OpenGL is
#          on (`gl_options` chooses both; MYOS_RENDER_NODE and
#          MYOS_VENUS_ICD name others); with none, or lavapipe without
#          a /dev/udmabuf this user can open, Venus is not offered.
#          MYOS_RENDER_SERVER_VIA=<command> starts Venus's render server
#          through that command, which gives it the /dev/udmabuf QEMU
#          itself is kept from (CI: llvmpipe's fence race, `gl_options`)
#   desktop_niri  the second desktop, on desktop_virgl's machine, in three
#          boots on one disk: `desktop install niri` into the seed's
#          Debian, its packages from the archive and niri, built from its
#          pinned source (tools/niri/build.sh, into zig-out/niri;
#          MYOS_NIRI names another binary), from the same server
#          (`--from`, against its SHA-256), first with an archive that
#          is not there (it stops, and the same command with the right
#          one goes on), its default configuration with foot in
#          /etc/niri, and no service started by a package's scripts
#          (session-desktop-niri-install.txt);
#          then udev and seatd started by init's boot step, a person
#          without the groups refused, and a person in groups video and
#          render who logs in through `login` and types `desktop start
#          niri`: first with no configuration of their own, so niri
#          reads /etc/niri's, starts waybar by itself and opens foot at
#          Super+T from the virtio keyboard, and ends when `desktop` is
#          sent SIGTERM; then with their own: niri, unmodified, rendering
#          through Mesa's virgl; two foot windows opened
#          through `niri msg` in columns two thirds of the output wide,
#          the second beside the first, focused and scrolled into view,
#          a command typed into it by QEMU's virtio keyboard
#          (session-desktop-niri.txt). grim's picture of niri's output,
#          sent over the serial line, held by `tools/screen-check niri`
#          to two windows side by side, the focused one ringed and whole,
#          the first cut by the left edge, and the
#          typed command's output in it; no frame niri queued refused,
#          a click by the virtio tablet on the first window
#          focusing it; then `desktop remove niri`: stopped by a held
#          package, with what it kept left, going on once the hold is
#          off, grim (installed by name since) and what it needs left;
#          with grim purged what is installed is what was before, by
#          name and by number; then a boot that starts neither udev nor
#          seatd
#          (session-desktop-niri-removed.txt). Skipped as modetest is, and
#          without niri (a failure in CI and with MYOS_NIRI_REQUIRED=1)
#   debian  Debian installed from the prompt as a person does it, from
#          Debian's own archive: run only when named (CI does not run
#          it). Two boots on one empty state volume, the image without
#          a seed: `userland install debian` and nothing else
#          (session-debian-install.txt); then a restart into the Debian
#          it installed: `dpkg --audit`, a name looked up, `apt-get
#          update`, a package installed and run (session-debian.txt).
#          With KVM where /dev/kvm can be used. MYOS_DEBIAN_TIMEOUT is a
#          boot's limit in seconds (3600)
#   install  MyOS installed onto a disk: the ISO in the form a release has
#          (zig-out/test/os-install.iso: its root the image in memory,
#          no disk named on its command line; it says that it runs
#          from memory, and `userland install debian` refuses there)
#          booted with an empty disk and another on a second NVMe
#          controller; `myos-install` onto the empty one
#          (tests/shell/session-install.txt); then that disk alone,
#          without the ISO, under a BIOS (session-installed.txt: the image
#          is the root, the state over it, and the installer refuses the
#          disk it runs from) and under UEFI where OVMF's firmware is found
#          (session-installed-uefi.txt: what the BIOS boot wrote is
#          there). The table is checked with sfdisk, the EFI system
#          partition with fsck.fat and the state with fsck-myfs where the
#          host has them, and the other disk must not have changed a byte
#   reboot  the reboot command ends the machine: the filesystems are
#          synced and unmounted and the network's lease given back before
#          the firmware ends it (QEMU runs with -no-reboot, so a reset
#          request ends the machine instead of restarting it)
#   poweroff  the poweroff command ends the machine through ACPI's S5;
#          booted with no IOMMU and a USB controller, whose boot log must
#          say it is left without a driver and to turn the IOMMU on
#   halt  the HALT command stops the CPU; the test kernel ends QEMU with
#          a failure status, as the panic scenarios do
#
# After the scenarios, the addresses the kernel was loaded at are compared:
# with KASLR they must not be the same in every boot.
#
# Logs: zig-out/test/<scenario>/serial.log (raw) and serial-clean.log.
#
# MYOS_MESA=<prefix> runs the GPU scenarios' QEMU on the Mesa that
# scripts/install-mesa.sh built into <prefix> (CI's pinned one: llvmpipe
# and lavapipe) instead of the host's own (`gl_options`).
#
# MYOS_SIMULATE_FAILURE=true makes the run fail after all scenarios ran (used
# by CI to check that the serial logs of a failing run are uploaded).
#
# MYOS_STACK_NOTE_AT=N notes `tests_kvm`'s deepest kernel stack use when
# it is over N bytes (default 11300), without failing the run; the limit
# that fails it is the kernel's own, 13312.
#
# MYOS_TEST_PREBUILT=1 boots the test image as it is (zig-out/test/os.iso,
# with zig-out/test/initrd beside it) instead of packaging it again first:
# CI packages it once per build mode and boots it in several jobs. It is
# what was packaged last, so not for local use after a change.
#
# MYOS_UEFI=1 boots the scenarios under UEFI instead: QEMU is given OVMF's
# firmware as pflash drives, and boots the ISO's El Torito UEFI image
# (boot/limine/limine-uefi-cd.bin, which scripts/build.sh puts there) rather
# than the BIOS boot QEMU's own boot does. Every scenario boots with a fresh
# copy of the OVMF VARS image, so each is a machine that never booted
# before. MYOS_OVMF_CODE and MYOS_OVMF_VARS name the two firmware images
# where the common places of them do not have them.
set -euo pipefail
cd "$(dirname "$0")/.."  # run from the repository root

# Package the test ISO without recursively invoking zig build (unless it
# was packaged already: MYOS_TEST_PREBUILT, above).
if [[ "${MYOS_TEST_PREBUILT:-}" == 1 ]]; then
    if [[ ! -f zig-out/test/os.iso || ! -d zig-out/test/initrd ]]; then
        echo "MYOS_TEST_PREBUILT=1, but there is no zig-out/test/os.iso and zig-out/test/initrd: run scripts/build.sh --package-test first" >&2
        exit 1
    fi
else
    bash scripts/build.sh --package-test
fi
# The NVMe test disk, which `zig build` makes with `tools/mkgpt`.
test_disk="zig-out/disk/nvme-test.img"
if [[ ! -f "$test_disk" ]]; then
    echo "$test_disk is missing: run zig build first" >&2
    exit 1
fi

out="zig-out/test"
# The image a scenario boots, and the machine's memory (`boot_scenario`
# sets them for each: the seed scenario has an image and more memory of
# its own).
iso="$out/os.iso"
mem=512M

# The seed scenario's disk (1 GiB): one partition "state", blocks 2048
# to 2095103 of 512 bytes, an empty myfs volume.
seed_first_block=2048
seed_last_block=2095103
seed_myfs_offset=$((seed_first_block * 512))
seed_myfs_length=$(((seed_last_block - seed_first_block + 1) * 512))
# The userland scenario's disk (2 GiB): the same, to block 4192255.
# Debian with every package of the archive (Mesa's drivers among them)
# leaves less than 100 MiB of 1 GiB, and the boot into it upgrades
# libc6 and makes a second tree after that.
userland_last_block=4192255
userland_myfs_length=$(((userland_last_block - seed_first_block + 1) * 512))

# The myfs volume of the test disk's fourth partition (build.zig: blocks
# 131072 to 196574 of 512 bytes), which `tools/fsck-myfs` checks on every
# disk a scenario leaves behind.
myfs_offset=$((131072 * 512))
myfs_length=$((65503 * 512))

# Check the myfs volume on the disk image $1 (`tools/fsck-myfs`), with its
# report in $2. True if it is clean.
fsck_myfs() {
    zig-out/bin/fsck-myfs --offset "$myfs_offset" --length "$myfs_length" "$1" >"$2" 2>&1
}

# The archives the "userland" scenario's host serves: `make_userland_archive`,
# `make_apt_archive`, `make_seed_archive` and `make_debian_archive`.
. scripts/test-archives.sh

# A web server with TLS for the same boot, of the directory $1, whose
# certificate (made here, for the address the machine under test knows
# the host by, or for the subjectAltName $2, and named for it, good for
# two days) is put there as scenario-ca.crt for the machine to fetch and
# trust: the host's `openssl s_server`, on a port of its choosing.
# Leaves its process in $tls_pid and its port in $tls_port; false, with
# both empty, where the host has no openssl or it does not say its port.
tls_pid="" tls_port=""
serve_tls() {
    local dir="$1" work="$1.tls" san="${2:-IP:10.0.2.2}" waited=0
    tls_pid="" tls_port=""
    command -v openssl >/dev/null || return 1
    rm -rf "$work"
    mkdir -p "$work"
    work="$(cd "$work" && pwd)"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -keyout "$work/key.pem" -out "$dir/scenario-ca.crt" -days 2 \
        -subj "/CN=the userland scenario for $san" -addext "subjectAltName=$san" >"$work/req.log" 2>&1 || return 1
    (cd "$dir" && exec openssl s_server -4 -accept 0 -cert scenario-ca.crt -key "$work/key.pem" -WWW </dev/null >"$work/server.log" 2>&1) &
    tls_pid=$!
    while ((waited++ < 100)); do
        tls_port=$(sed -n 's/^ACCEPT .*:\([0-9]*\)$/\1/p' "$work/server.log" 2>/dev/null | head -1)
        [[ -n "$tls_port" ]] && break
        sleep 0.05
    done
    if [[ -z "$tls_port" || "$tls_port" == 0 ]]; then
        kill "$tls_pid" 2>/dev/null || true
        wait "$tls_pid" 2>/dev/null || true
        tls_pid="" tls_port=""
        return 1
    fi
}

# A small set of device firmware for `firmware fetch` in the directory
# $1, as linux-firmware has it at the commit `fw_commit`: a firmware
# file and its licence for the device 10de:2c05, and a file for a device
# the machine has not.
fw_commit=0123abc
make_firmware_set() {
    local dir="$1/$fw_commit"
    rm -rf "$1"
    mkdir -p "$dir/gsp"
    echo "test firmware for 10de:2c05" >"$dir/gsp/test-fw.bin"
    echo "the test licence" >"$dir/LICENCE.test"
    echo "firmware for no device here" >"$dir/other.bin"
}

# The lines that type in the tables of `firmware fetch` for the set
# make_firmware_set made in $1, served over TLS at the port $2: in
# /tmp/fw.list, the server for another name (the port $3) first, whose
# certificate is refused, then the one at $2; in /tmp/fw-wrong.list, a
# file whose SHA-256 is another's.
firmware_tables() {
    local dir="$1/$fw_commit" fw lic other
    fw=$(sha256sum "$dir/gsp/test-fw.bin" | cut -d' ' -f1)
    lic=$(sha256sum "$dir/LICENCE.test" | cut -d' ' -f1)
    other=$(sha256sum "$dir/other.bin" | cut -d' ' -f1)
    {
        echo "commit $fw_commit"
        echo "source https://10.0.2.2:$3/fw/{commit}/{path}?id={commit}"
        echo "source https://10.0.2.2:$2/fw/{commit}/{path}"
        echo "package test-nvidia"
        echo "match 10de:2c05"
        echo "file gsp/test-fw.bin test/gsp/test-fw.bin $fw"
        echo "licence LICENCE.test test/LICENCE.test $lic"
        echo "package test-other"
        echo "match 1234:5678"
        echo "file other.bin other/other.bin $other"
    } | sed "s|.*|echo '&' >> /tmp/fw.list|"
    {
        echo "commit $fw_commit"
        echo "source https://10.0.2.2:$2/fw/{commit}/{path}"
        echo "package test-nvidia"
        echo "match 10de:2c05"
        echo "file gsp/test-fw.bin test/gsp/test-fw.bin $other"
    } | sed "s|.*|echo '&' >> /tmp/fw-wrong.list|"
}

# The FAT32 volume of the test disk's second partition (build.zig: blocks
# 6144 to 112639 of 512 bytes), which the tests write and Linux's
# `fsck.fat` checks on every disk a scenario leaves behind, where the host
# has it (not a tool of this repository: skipped, saying so, without it).
fat_first_block=6144
fat_blocks=106496
have_fsck_fat=false
if command -v fsck.fat >/dev/null 2>&1; then
    have_fsck_fat=true
else
    echo "note: fsck.fat is not installed: the FAT32 volume the tests write is not checked by Linux's tool"
fi

# Check the FAT32 volume on the disk image $1 with `fsck.fat -n` (nothing
# changed), with its report in $2. True if it found nothing wrong.
fsck_fat() {
    local part="$2.img"
    dd if="$1" of="$part" bs=512 skip="$fat_first_block" count="$fat_blocks" conv=sparse status=none &&
        fsck.fat -n "$part" >"$2" 2>&1
    local status=$?
    rm -f "$part"
    return "$status"
}
# Only there to end a boot that hangs (a test case that hangs is reported
# by the kernel's own watchdog first): the test scenarios take 100 to
# 140 s on a developer's machine, and the Debug build on a CI runner up to
# 300 s (measured 2026-11-30, when two of its runs were ended at 300 s a
# few cases from the end). Cases that take more than 2 s say so in the log
# ("took N ms").
timeout_s="${MYOS_QEMU_TIMEOUT:-600}"
# More QEMU options, for debugging: MYOS_QEMU_EXTRA="-s" lets gdb attach
# to a boot that hangs (`target remote :1234`).
read -ra extra <<<"${MYOS_QEMU_EXTRA:-}"
# Extra `-machine` options for the scenario being booted (set by
# `boot_scenario`): the hpet_off scenario boots without an HPET.
machine_opts=""
# The network card of the machine being booted (set by `boot_scenario`):
# virtio-net for every scenario but the e1000e one, which has the real
# card's instead. Its driver is a process, which drives only a device
# whose DMA the IOMMU holds: virtio's goes through the IOMMU only with
# `iommu_platform=on` (VIRTIO_F_ACCESS_PLATFORM).
nic_device=("-device" "virtio-net-pci,netdev=net0,disable-legacy=on,iommu_platform=on")
# The machine's IOMMU (set by `boot_scenario`): Intel's for every
# scenario, without interrupt remapping (which wants a split irqchip),
# but those that ask for it or for AMD's. Before the devices it holds.
iommu_device=("-device" "intel-iommu,intremap=off")
# Extra QEMU options for the scenario being booted (set by
# `boot_scenario`): the usb scenario's controller and devices, and the
# QMP socket the host injects keys through.
scenario_args=()
# The port the usb and input scenarios' QMP socket listens on (set by
# `boot_scenario`; the host injects through it while the kernel runs).
usb_qmp_port=""
# The modetest and desktop scenarios': the QMP socket a session's
# "#screendump" and "#keys" ask QEMU through, and where the pictures go (`screen_dump`).
screen_qmp_port=""
screen_dir=""
# Only the test cases whose name has PART in it, each N times in a row:
# MYOS_TEST_CASES="PART" or "PART*N" (`caseFilter` in tests/kernel/main.zig),
# to run a case that fails now and then in a loop. The checks of a whole
# run's output are left out then.
cases_filter="${MYOS_TEST_CASES:-}"
if [[ -n "$cases_filter" ]]; then
    extra+=(-fw_cfg "name=opt/myos/cases,string=${cases_filter//,/,,}")
fi

# Booting under UEFI (MYOS_UEFI, above): QEMU is given OVMF's firmware as
# pflash drives, and each boot a fresh copy of the VARS image (OVMF's NVRAM),
# as a machine that has never booted before. The firmware images are found in
# the common places of them, or named by MYOS_OVMF_CODE and MYOS_OVMF_VARS.
uefi="${MYOS_UEFI:-0}"
ovmf_code=""
ovmf_vars=""
# Set ovmf_code and ovmf_vars to OVMF's two images, where they are found;
# true if both are.
find_ovmf() {
    ovmf_code="${MYOS_OVMF_CODE:-}"
    ovmf_vars="${MYOS_OVMF_VARS:-}"
    if [[ -z "$ovmf_code" ]]; then
        for d in /usr/share/OVMF /usr/share/ovmf/x64 /usr/share/ovmf /usr/share/edk2/ovmf /usr/share/edk2/x64; do
            [[ -n "$ovmf_code" ]] && break
            for c in OVMF_CODE_4M.fd OVMF_CODE.4m.fd OVMF_CODE.fd; do
                if [[ -z "$ovmf_code" && -f "$d/$c" ]]; then ovmf_code="$d/$c"; fi
            done
        done
    fi
    if [[ -z "$ovmf_vars" && -n "$ovmf_code" ]]; then
        # The VARS image of the same package: the one that goes with it.
        case "${ovmf_code##*/}" in
            *CODE_4M.fd) ovmf_vars="${ovmf_code%/*}/OVMF_VARS_4M.fd" ;;
            *CODE.4m.fd) ovmf_vars="${ovmf_code%/*}/OVMF_VARS.4m.fd" ;;
            *CODE.fd) ovmf_vars="${ovmf_code%/*}/OVMF_VARS.fd" ;;
        esac
        [[ -n "$ovmf_vars" && -f "$ovmf_vars" ]] || ovmf_vars=""
    fi
    [[ -n "$ovmf_code" && -n "$ovmf_vars" ]]
}
if [[ "$uefi" == 1 || "$uefi" == true ]]; then
    uefi=1
    if ! find_ovmf; then
        echo "MYOS_UEFI is set, but no OVMF firmware was found: install the ovmf package, or name the two images with MYOS_OVMF_CODE and MYOS_OVMF_VARS" >&2
        exit 1
    fi
fi

# Boot one scenario on the CPU model $2 (default: max, every feature QEMU
# emulates; "host" runs on the host's CPU with KVM) with $3 CPUs (default:
# 1). $4 is the scenario name the kernel is told (default: $1); $5, if
# given, a file to type over the serial line (`type_session`); $6, if
# given, a disk image to boot with as it is, instead of a fresh copy. Leaves the
# QEMU exit status in $status and the CR-stripped log path in $log.
boot() {
    local scenario="$1"
    local cpu="${2:-max}"
    local cpus="${3:-1}"
    local told="${4:-$scenario}"
    local session="${5:-}"
    local reuse="${6:-}"
    local accel=()
    [[ "$cpu" == host* ]] && accel=(-enable-kvm)
    local dir="$out/$scenario"
    mkdir -p "$dir"
    local raw="$dir/serial.log"
    log="$dir/serial-clean.log"

    # Use a disposable copy of the NVMe test disk `zig build` makes with
    # `tools/mkgpt` (build.zig: a GPT with two marked partitions), with a
    # greeting at its very start, in the boot code area of the protective
    # MBR. The kernel tests read all of it back.
    local disk="$dir/disk.img"
    if [[ -n "$reuse" ]]; then
        disk="$reuse"
    else
        rm -f "$disk"
        cp --sparse=always "$test_disk" "$disk"
        printf 'Hello from the NVMe test disk!' |
            dd of="$disk" conv=notrunc status=none
    fi

    # UEFI: OVMF's firmware, with a fresh copy of the VARS image (OVMF's
    # NVRAM), so every boot is of a machine that has never booted before.
    local -a ovmf_pflash=()
    if ((uefi)); then
        cp "$ovmf_vars" "$dir/ovmf-vars.fd"
        ovmf_pflash=(-drive "if=pflash,format=raw,readonly=on,file=$ovmf_code"
            -drive "if=pflash,format=raw,file=$dir/ovmf-vars.fd")
    fi

    # The suites talk with the host (`tools/net-peer`, built by `zig
    # build`): echo servers there, whose port the kernel is told, and a
    # caller and a web client that connect to a port QEMU forwards to the
    # guest's 8080. QEMU's monitor (QMP) listens on a port the peer chose,
    # for the peer to take the card's link down and up when the kernel
    # asks it to.
    local forward="" peer_args=() peer_pid=""
    if [[ ("$told" == tests* || "$told" == hpet_off || "$told" == e1000e) && -x zig-out/bin/net-peer ]]; then
        rm -f "$dir/peer.ports" "$dir/peer.log"
        zig-out/bin/net-peer "$dir/peer.ports" "$dir/peer.log" &
        peer_pid=$!
        local waited=0
        while [[ ! -s "$dir/peer.ports" ]] && ((waited++ < 100)); do sleep 0.05; done
        if [[ -s "$dir/peer.ports" ]]; then
            local echo_port forwarded_port monitor_port
            read -r echo_port forwarded_port monitor_port <"$dir/peer.ports"
            forward=",hostfwd=tcp:127.0.0.1:$forwarded_port-:8080"
            peer_args=(-fw_cfg "name=opt/myos/tcp_echo_port,string=$echo_port"
                -qmp "tcp:127.0.0.1:$monitor_port,server=on,wait=off")
        fi
    fi

    # The usb scenario's host side: when the kernel asks for keys (the
    # case prints its marker), type a, b and c, then click and move the
    # mouse and move the tablet, through the QMP socket.
    # A run before this one may have left its serial log here: emptied
    # before anything watches it, or a watcher starting ahead of QEMU
    # would take that run's lines for this one's.
    : >"$raw"
    local watcher_pid=""
    if [[ "$told" == usb && -n "$usb_qmp_port" ]]; then
        usb_watch "$raw" "$usb_qmp_port" &
        watcher_pid=$!
    fi
    # The input scenario's: when /test/evdev has the devices open.
    if [[ "$told" == input && -n "$usb_qmp_port" ]]; then
        input_watch "$raw" "$usb_qmp_port" &
        watcher_pid=$!
    fi
    # The virtio_gpu scenario's: when /test/drm_virtio asks.
    if [[ "$told" == virtio_gpu ]]; then
        virtio_gpu_watch "$raw" "$dir" &
        watcher_pid=$!
    fi

    set +e
    if [[ -n "$session" ]]; then
        # How long the boot took, and every wait of the session that
        # gave up, on the output (CI's log keeps it, a passing run's
        # serial logs are not kept): a wait that runs to its limit makes
        # a run that passes minutes slower.
        local started=$SECONDS
        rm -f "$dir/gave-up.txt" "$dir/qemu-exited"
        type_session "$session" "$raw" "$dir/gave-up.txt" "$dir/qemu-exited" |
            {
                run_qemu
                qemu_exited_with $? "$dir/qemu-exited"
            }
        local codes=("${PIPESTATUS[@]}")
        status=${codes[1]}
        echo "  ${booting:-$scenario}, boot $scenario: $((SECONDS - started)) s"
        if [[ -s "$dir/gave-up.txt" ]]; then
            local wait_line
            while IFS= read -r wait_line; do echo "note: ${booting:-$scenario}, boot $scenario: $wait_line"; done <"$dir/gave-up.txt"
        fi
    else
        run_qemu </dev/null
        status=$?
    fi
    set -e
    if [[ -n "$watcher_pid" ]]; then
        kill "$watcher_pid" 2>/dev/null || true
        wait "$watcher_pid" 2>/dev/null || true
    fi
    if [[ -n "$peer_pid" ]]; then
        kill "$peer_pid" 2>/dev/null || true
        wait "$peer_pid" 2>/dev/null || true
    fi

    # Normalize serial CRLF line endings for log validation, and strip the
    # ANSI escape sequences OVMF's firmware leaves on the line (a cursor
    # position, say, right before the kernel's first output under UEFI).
    tr -d '\r' <"$raw" |
        sed -E 's/\x1b\[[0-9;?]*[a-zA-Z]//g' >"$log"
}

# The end of the QEMU a session is typed into: its exit status $1 written
# into the file $2, which `type_session` watches, then returned.
qemu_exited_with() {
    echo "$1" >"$2"
    return "$1"
}

# Whether the QEMU the session is typed into has exited (the file
# `qemu_exited_with` writes, named in type_session's $qemu_exited).
qemu_gone() {
    [[ -n "${qemu_exited:-}" && -e "$qemu_exited" ]]
}

# Say that the session stops, its line $1 and those after it not typed,
# since QEMU has exited, with its exit status.
session_stopped() {
    echo "QEMU exited (status $(cat "$qemu_exited" 2>/dev/null)): the session stops before: $1" >&2
}

# Wait until the shell asks for a line: the serial log $1 ends with its
# prompt ("$ ", nothing after it), and has grown since the last thing
# typed (at size $2), so it is not the prompt that line was typed at.
# Given up after MYOS_PROMPT_TIMEOUT seconds (60): the line is typed
# anyway, and the scenario's checks say what went wrong. Ends at once
# (2) when QEMU has exited (`qemu_gone`).
wait_for_prompt() {
    local raw="$1" typed_at="$2" tries=$((${MYOS_PROMPT_TIMEOUT:-60} * 20))
    while ((tries-- > 0)); do
        qemu_gone && return 2
        if (($(stat -c %s "$raw" 2>/dev/null || echo 0) > typed_at)) &&
            [[ "$(tail -c 2 "$raw")" == '$ ' || "$(tail -c 2 "$raw")" == '# ' ]]; then
            return 0
        fi
        sleep 0.05
    done
    return 1
}

# Wait until the serial log $1 has grown since the last thing typed (at
# size $2) and ends with the text $3 (what `login` asks: "login: ",
# "Password: "). Given up after MYOS_PROMPT_TIMEOUT seconds (60), as
# `wait_for_prompt`; ends at once (2) when QEMU has exited.
wait_for_end() {
    local raw="$1" typed_at="$2" text="$3" tries=$((${MYOS_PROMPT_TIMEOUT:-60} * 20))
    while ((tries-- > 0)); do
        qemu_gone && return 2
        if (($(stat -c %s "$raw" 2>/dev/null || echo 0) > typed_at)) &&
            [[ "$(tail -c "${#text}" "$raw")" == "$text" ]]; then
            return 0
        fi
        sleep 0.05
    done
    return 1
}

# The password of the test image's account $1 (tests/image/passwords).
test_password() {
    awk -v n="$1" '$1 == n { print $2 }' tests/image/passwords
}

# Type the session file $1 as a person would, reading the serial log $2:
# each line when the shell's prompt is there, then Enter (CR, as a
# terminal sends it). A line that is only a control character (\xNN) is
# sent at once and alone: it is for a program that runs, and no prompt
# comes before it. "#wait N" pauses N (whole) seconds (for a program to be
# running, or to end), "#until TEXT" until the program that runs has said
# TEXT, "#screendump NAME" has QEMU write what the screen shows into
# NAME.ppm beside the boot's log (`screen_dump`) (with "DEVICE HEAD" after it,
# that display's output), "#vnc-resize HEAD W H" resizes output HEAD of
# the display through its VNC server (`tools/vnc-resize`), "#keys DEVICE KEY..."
# and "#keys-seen DEVICE KEY..." have QEMU's input devices press keys
# (`inject_keys`), "#type TEXT" types TEXT and Enter at once, with no
# prompt waited for (what `login` asks), "#login NAME [PASSWORD]" logs
# in at the console's `login` (`init` starts it at boot and after each
# session): NAME when it asks for a name, then PASSWORD (without one, the
# test image's, tests/image/passwords) when it asks for it; "# " lines
# are comments; \xNN in a line is a control character. A wait that gives up
# (a prompt or an "#until" text that did not come in time) is written to
# the file $3 as a line saying what was waited for, for how long, and
# what was typed then (`boot` prints them). Once the file $4 is there
# (`qemu_exited_with`: QEMU has exited, crashed or ended by its timeout)
# every wait ends at once, and the rest of the session is not typed: a
# line on the output says so, with QEMU's exit status.
type_session() {
    local line raw="$2" gave_up="${3:-/dev/null}" qemu_exited="${4:-}" typed_at=0 since
    while IFS= read -r line; do
        case "$line" in
            "# "* | "#") continue ;;
        esac
        if qemu_gone; then
            session_stopped "$line"
            return 0
        fi
        case "$line" in
            "#wait "*)
                # In steps of a tenth of a second, so that QEMU's exit
                # ends it.
                local steps
                steps=$((${line#\#wait } * 10))
                while ((steps-- > 0)) && ! qemu_gone; do sleep 0.1; done
                ;;
            "#until "*)
                # Until the program that runs has said that (a fixed
                # text, in what came since the last line was typed), or
                # the time a prompt is waited for is over.
                local tries=$((${MYOS_PROMPT_TIMEOUT:-60} * 20))
                since=$SECONDS
                while ((tries-- > 0)) && ! qemu_gone && ! tail -c "+$((typed_at + 1))" "$raw" 2>/dev/null | grep -aqF -- "${line#\#until }"; do sleep 0.05; done
                if qemu_gone; then
                    session_stopped "$line"
                    return 0
                fi
                if ((tries < 0)); then echo "gave up after $((SECONDS - since)) s waiting for \"${line#\#until }\"" >>"$gave_up"; fi
                ;;
            "#screendump "*) screen_dump ${line#\#screendump } ;;
            "#vnc-resize "*)
                local head w h
                read -r head w h <<<"${line#\#vnc-resize }"
                timeout 20 zig-out/bin/vnc-resize "$screen_dir/vnc$head.sock" "$w" "$h" >>"$screen_dir/vnc-resize.log" 2>&1 || true
                ;;
            "#keys "*) inject_keys ${line#\#keys } ;;
            "#keys-seen "*) inject_keys --seen ${line#\#keys-seen } ;;
            "#login "*)
                local who pass asked
                read -r who pass <<<"${line#\#login }"
                [[ -n "$pass" ]] || pass=$(test_password "$who")
                for asked in "login: " "Password: "; do
                    since=$SECONDS
                    wait_for_end "$raw" "$typed_at" "$asked"
                    case $? in
                        0) ;;
                        2)
                            session_stopped "$line"
                            return 0
                            ;;
                        *) echo "gave up after $((SECONDS - since)) s waiting for \"$asked\", then typed: $line" >>"$gave_up" ;;
                    esac
                    typed_at=$(stat -c %s "$raw" 2>/dev/null || echo 0)
                    if [[ "$asked" == "login: " ]]; then printf '%s\r' "$who"; else printf '%s\r' "$pass"; fi
                done
                ;;
            "#type "*)
                # A line for a program that asks for it with no shell's
                # prompt (a login's name and password): typed at once.
                typed_at=$(stat -c %s "$raw" 2>/dev/null || echo 0)
                printf '%b\r' "${line#\#type }"
                ;;
            *)
                if [[ "$line" =~ ^\\x[0-9a-fA-F]{2}$ ]]; then
                    typed_at=$(stat -c %s "$raw" 2>/dev/null || echo 0)
                    printf '%b' "$line"
                else
                    since=$SECONDS
                    wait_for_prompt "$raw" "$typed_at"
                    case $? in
                        0) ;;
                        2)
                            session_stopped "$line"
                            return 0
                            ;;
                        *) echo "gave up after $((SECONDS - since)) s waiting for the prompt, then typed: $line" >>"$gave_up" ;;
                    esac
                    typed_at=$(stat -c %s "$raw" 2>/dev/null || echo 0)
                    printf '%b\r' "$line"
                fi
                ;;
        esac
    done <"$1"
}

# The QEMU of `boot`, with its variables.
# (384 MiB first: the test image with its fixtures leaves about 87 MiB free of
# 256, and the largest program of the tests, the ASP.NET Core API,
# brought that down to 9 or 10: one job in CI ran out. The kernel test
# of that program prints how low it got. 512 MiB since 2026-12-09: the
# image had grown to 208 MiB, which left 108 free of 384 at boot and 2
# or 3 at the lowest, and the SMP suite under UEFI ran out.)
# (The network is IPv4 only: MyOS has no IPv6 yet, and QEMU's would send
# router advertisements nobody asked for into tests that time things.)
run_qemu() {
    timeout --foreground "${timeout_s}s" qemu-system-x86_64 \
        -machine q35${machine_opts:+,$machine_opts} "${accel[@]}" -cpu "$cpu" -smp "$cpus" -m "$mem" \
        -cdrom "$iso" -boot d \
        -display none -monitor none -serial stdio \
        -no-reboot \
        "${ovmf_pflash[@]}" \
        "${iommu_device[@]}" \
        -drive file="$disk",if=none,id=nvm,format=raw \
        -device nvme,serial=myos-test,drive=nvm \
        -netdev "user,id=net0,ipv6=off$forward" "${nic_device[@]}" \
        -device isa-debug-exit,iobase=0xf4,iosize=0x04 \
        -fw_cfg name=opt/myos/scenario,string="$told" \
        "${peer_args[@]}" "${scenario_args[@]}" "${extra[@]}" \
        >"$raw" 2>&1
}

# A boot of the userland scenario (`boot`'s arguments), with the lines
# the host's server logged while it ran kept beside its serial log
# ($out/<boot>/served.log): the server runs through all the scenario's
# boots, and its log is the scenario's (`$out/userland/serve.log`).
boot_served() {
    local before
    before=$(wc -l <"$out/userland/serve.log" 2>/dev/null || echo 0)
    boot "$@"
    tail -n +"$((before + 1))" "$out/userland/serve.log" >"$out/$1/served.log" 2>/dev/null || true
}

# The install scenario's disks: the empty one MyOS is installed onto
# (4 GiB, sparse: `myos-install` wants 3.3 GiB at least), and another, of
# marked bytes, on a second NVMe controller, which nothing may change.
install_disk="$out/install/target.img"
install_other="$out/install/other.img"

# One boot of the install scenario, named $1 (its log in $out/$1), under
# the firmware $2 (bios or uefi), the session $3 typed, from the ISO $4
# (none: from the install disk, first in the boot order). Leaves the
# QEMU exit status in $status and the log in $log.
install_boot() {
    local name="$1" firmware="$2" session="$3" from="${4:-}"
    local dir="$out/$name"
    mkdir -p "$dir"
    local raw="$dir/serial.log"
    log="$dir/serial-clean.log"
    local -a fw=() media=()
    local boot_index=",bootindex=1"
    if [[ "$firmware" == uefi ]]; then
        cp "$ovmf_vars" "$dir/ovmf-vars.fd"
        fw=(-drive "if=pflash,format=raw,readonly=on,file=$ovmf_code"
            -drive "if=pflash,format=raw,file=$dir/ovmf-vars.fd")
    fi
    if [[ -n "$from" ]]; then
        media=(-cdrom "$from" -boot d)
        boot_index=""
    fi
    set +e
    rm -f "$dir/qemu-exited"
    type_session "$session" "$raw" /dev/null "$dir/qemu-exited" |
        {
            timeout --foreground "${timeout_s}s" qemu-system-x86_64 \
                -machine q35 -cpu max -smp 2 -m 1G \
                "${media[@]}" "${fw[@]}" \
                -display none -monitor none -serial stdio -no-reboot \
                -device intel-iommu,intremap=off \
                -drive file="$install_disk",if=none,id=target,format=raw \
                -device "nvme,serial=myos-target,drive=target$boot_index" \
                -drive file="$install_other",if=none,id=other,format=raw \
                -device nvme,serial=myos-other,drive=other \
                -netdev "user,id=net0,ipv6=off" -device virtio-net-pci,netdev=net0,disable-legacy=on,iommu_platform=on \
                -device isa-debug-exit,iobase=0xf4,iosize=0x04 \
                -fw_cfg name=opt/myos/scenario,string=system \
                "${extra[@]}" >"$raw" 2>&1
            qemu_exited_with $? "$dir/qemu-exited"
        }
    local codes=("${PIPESTATUS[@]}")
    status=${codes[1]}
    set -e
    tr -d '\r' <"$raw" | sed -E 's/\x1b\[[0-9;?]*[a-zA-Z]//g' >"$log"
}

# The install scenario: the ISO MyOS is installed from, booted with an
# empty disk and another; `myos-install` onto the empty one; then that
# disk alone booted, without the ISO, under a BIOS and under UEFI.
boot_install() {
    mkdir -p "$out/install"
    rm -f "$install_disk" "$install_other" "$out/install/"*.status
    truncate -s 4G "$install_disk"
    zig-out/bin/mkgpt --size 64M --mark "$install_other" other:2048:131038 >/dev/null
    sha256sum "$install_other" | cut -d' ' -f1 >"$out/install/other.sum"
    local first=bios
    ((uefi)) && first=uefi
    install_boot install "$first" tests/shell/session-install.txt "$out/os-install.iso"
    echo "$status" >"$out/install/install.status"
    install_boot install_bios bios tests/shell/session-installed.txt
    echo "$status" >"$out/install/install_bios.status"
    if [[ -n "$ovmf_code" ]] || find_ovmf; then
        install_boot install_uefi uefi tests/shell/session-installed-uefi.txt
        echo "$status" >"$out/install/install_uefi.status"
    fi
}

failures=()

# What of a failed scenario's serial log goes to the output: the log is
# thousands of lines (every test case prints), and CI keeps the whole of
# it as an artifact (`serial-logs-*`). So: all of it if it is short; else
# the lines before each failing test case, a panic or fault report, and
# how it ended.
show_failure() {
    local log="$1" lines
    lines=$(wc -l <"$log")
    echo "--- serial log ($log, $lines lines) ---" >&2
    if ((lines <= 200)); then
        cat "$log" >&2
    else
        echo "[the lines before each failing test case]" >&2
        grep -a -B15 '^\[FAIL\]' "$log" | head -n 150 >&2 || true
        # (A kernel fault's report starts "*** " and the exception's name;
        # "*** thread" lines are programs the tests end on purpose.)
        if grep -a -q '^PANIC\|^\*\*\* [A-Z]\|^warning(kstack)' "$log"; then
            echo "[from the first panic, fault or stack warning]" >&2
            sed -n '/^PANIC\|^\*\*\* [A-Z]\|^warning(kstack)/,$p' "$log" | head -n 120 >&2
        fi
        echo "[the last lines]" >&2
        tail -n 25 "$log" >&2
    fi
    echo "--- end of serial log (all of it: $log; in CI the serial-logs artifact) ---" >&2
}

# Record a failed check for the current scenario.
fail() {
    echo "FAIL [$scenario]: $*" >&2
    failures+=("$scenario: $*")
}

# Require an extended regex to match some line of the log.
expect_line() {
    grep -Eq -- "$1" "$log" || fail "missing output matching: $1"
}

# Mesa as the desktop sessions installed it, from trixie-backports: the
# `mesa` line names the versions of its four GL packages, and with
# `vulkan` the `mesa-vulkan` line that of its Vulkan drivers, each the
# one tools/archive/backports.list has.
expect_mesa() {
    local v
    v=$(awk '$1 == "mesa-libgallium" {print $2}' tools/archive/backports.list)
    [[ -n "$v" ]] || { fail "tools/archive/backports.list has no mesa-libgallium"; return; }
    v=${v//./\\.}
    v=${v//+/\\+}
    expect_line "^mesa $v $v $v $v\$"
    if [[ "${1:-}" == vulkan ]]; then expect_line "^mesa-vulkan $v\$"; fi
}

# The IOMMU the scenario has found, and no other: AMD's for the
# scenarios named `*_amd`, Intel's for the rest.
expect_iommu() {
    if [[ "$scenario" == *_amd ]]; then
        expect_line '^info\(iommu\): AMD-Vi at 0x[0-9a-f]+: [0-9a-f]{2}:[0-9a-f]{2}\.[0-7], [0-9]+ device range\(s\), 39-bit bus addresses$'
        if grep -q '^info(iommu): VT-d at' "$log"; then fail "VT-d found where there is only AMD-Vi"; fi
    else
        expect_line '^info\(iommu\): VT-d at 0x[0-9a-f]+: (39|48)-bit bus addresses, [0-9]+ domains, pass-through'
    fi
}

# Require the QEMU exit status. isa-debug-exit gives (code << 1) | 1, so the
# kernel's exit(0) is 1 and exit(1) is 3; 124 means the timeout fired.
expect_status() {
    if [[ "$status" != "$1" ]]; then
        case "$status" in
            124) fail "timed out after ${timeout_s}s" ;;
            *) fail "QEMU exit status $status, expected $1" ;;
        esac
    fi
}

# A symbolized backtrace line: "  #N 0x<16 hex digits> <name>+0x<offset>".
frame_re='^  #[0-9]+ 0x[0-9a-f]{16} [^?].*\+0x[0-9a-f]+$'

skipped=()

# `userland install debian`'s step with Debian's own dpkg, in $log: the
# runs in debootstrap's order, each of the $1 packages set up (a line of
# userland's for each, dpkg's own lines in the tree's log and not on the
# terminal), and the step's own end, which says where that log is. With
# "cut" as $2 the log is of a run that was cut off and one that went
# on: some packages are set up twice, and a program the cut ended may
# be said.
expect_userland_dpkg() {
    local name
    expect_line "^userland: Debian's own dpkg installs the $1 packages in the tree$"
    for name in base-passwd base-files dpkg libc6 perl-base mawk debconf; do
        expect_line "^userland: dpkg --force-depends --install $name$"
    done
    expect_line '^userland: dpkg --force-depends --skip-same-version --unpack, every package$'
    expect_line '^userland: dpkg --configure --pending --force-configure-any --force-depends$'
    expect_line "^userland: dpkg installed and configured $1 packages in [0-9.]+ s$"
    expect_line '^userland: what dpkg said, [1-9][0-9]* lines \([0-9]+ of them warnings, [0-9]+ packages set up\), is in /var/lib/myos/userlands/debian/var/log/bootstrap\.log$'
    expect_line '^userland: unpacking base-files \([^)]+\)$'
    if grep -q '^\(Setting up\|Unpacking\|Selecting previously\|Preparing to unpack\) ' "$log"; then fail "dpkg's own lines reached the terminal: $(grep -a -m1 '^\(Setting up\|Unpacking\|Selecting previously\|Preparing to unpack\) ' "$log")"; fi
    local set_up
    set_up=$(grep -c "^userland: setting up " "$log")
    if [[ "${2:-}" == cut ]]; then
        ((set_up >= $1)) || fail "dpkg set up $set_up packages, fewer than $1"
        return 0
    fi
    ((set_up == $1)) || fail "dpkg set up $set_up packages, not $1"
    if grep -q '^userland: .* in the tree \(ended with status\|was ended by signal\)' "$log"; then fail "a program in the tree failed: $(grep -a -m1 '^userland: .* in the tree ' "$log")"; fi
}
# The kernel stacks held to the suites' limit in the boot whose log is
# $log ($1 says which): a failure here is said as that.
expect_stack_held() {
    if ! grep -q '^\[PASS\] kernel stack usage below the warning level$' "$log"; then
        fail "the kernel stack went over the warning level $1: $(grep -a -m1 '^MYOS_STACK_PEAK' "$log")"
    fi
}
# A note, not a failure, when the KVM suite's deepest kernel stack use
# comes within a kilobyte of the limit: a change that adds a frame to a
# deep path is seen while there is still room, before the limit fails
# it. The KVM run only: it is the one run before each pull request and in
# CI alike, and measures the same in both; the emulator's runs (`tests`,
# `tests_smp`) measure some 500 bytes more and differ with the host's CPU,
# and the userland boots go down other paths (they fail at the limit).
stack_note_at="${MYOS_STACK_NOTE_AT:-11300}"
note_stack_peak() {
    local peak
    peak="$(grep -aoE -m1 '^MYOS_STACK_PEAK bytes=[0-9]+' "$log" | cut -d= -f2 || true)"
    if [[ -n "$peak" ]] && ((peak > stack_note_at)); then
        echo "note: [$scenario] the deepest kernel stack use is $peak bytes, over $stack_note_at (the limit is 13312): the deepest paths are in docs/development.md, \"Room on the kernel stack\""
    fi
}
# Leave the current scenario out, saying why.
# Whether there is a DRM render node this user can open: the virgl
# scenario's QEMU draws through one.
has_render_node() {
    local n
    for n in /dev/dri/renderD*; do
        [[ -r "$n" && -w "$n" ]] && return 0
    done
    return 1
}

# The options of a virtio-gpu with its 3D side: with blob resources and
# a host-visible region of 256 MiB where QEMU's virtio-gpu-gl has them
# (QEMU 9.2 on; the guest's memory is then shared memory, which blobs of
# the guest's memory need), and Venus where the host also has a Vulkan
# driver for the GPU the host's OpenGL runs on. The render node QEMU's
# OpenGL is on is chosen here and named to it (MYOS_RENDER_NODE, else
# the first this user can open whose driver is Mesa's, else the first),
# and Venus is given the Vulkan driver of that same GPU alone
# (VK_ICD_FILENAMES; MYOS_VENUS_ICD names another): a window's buffers
# go from vkcube's Vulkan to sway's OpenGL through the host, and two
# GPUs' drivers leave vkcube waiting on a fence for ever. Mesa's
# software OpenGL (vgem's node, as on CI's runners) goes with lavapipe,
# which needs /dev/udmabuf for Venus.
# With MYOS_MESA, QEMU, virglrenderer and its render server load that
# Mesa's libraries (GBM, EGL through libglvnd, lavapipe) before the
# host's, and Venus's driver is looked for there first.
# Sets gl_device (the -device value), gl_machine (more options),
# gl_display (the -display value), and gl_venus to 1 with Venus, or
# gl_why to why not.
gl_options() {
    local icd_dirs=(/usr/share/vulkan/icd.d /etc/vulkan/icd.d)
    if [[ -n "${MYOS_MESA:-}" ]]; then
        local mesa
        mesa="$(cd "$MYOS_MESA" && pwd)" && [[ -e "$mesa/lib/libgbm.so.1" ]] || {
            echo "MYOS_MESA: no Mesa from scripts/install-mesa.sh in $MYOS_MESA" >&2
            exit 1
        }
        [[ ":${LD_LIBRARY_PATH:-}:" == *":$mesa/lib:"* ]] ||
            export LD_LIBRARY_PATH="$mesa/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
        export GBM_BACKENDS_PATH="$mesa/lib/gbm"
        export __EGL_VENDOR_LIBRARY_FILENAMES="$mesa/share/glvnd/egl_vendor.d/50_mesa.json"
        icd_dirs=("$mesa/share/vulkan/icd.d" "${icd_dirs[@]}")
        echo "note: QEMU's OpenGL and Vulkan from Mesa $(cat "$mesa/share/mesa-version" 2>/dev/null) in $mesa"
    fi
    gl_device="virtio-gpu-gl-pci,id=gpu0,iommu_platform=on"
    gl_machine=()
    gl_venus=0
    local node="${MYOS_RENDER_NODE:-}" n driver
    if [[ -z "$node" ]]; then
        for n in /dev/dri/renderD*; do
            [[ -r "$n" && -w "$n" ]] || continue
            driver=$(basename "$(readlink -f "/sys/class/drm/$(basename "$n")/device/driver" || true)")
            [[ -n "$node" ]] || node="$n"
            if [[ "$driver" != nvidia ]]; then
                node="$n"
                break
            fi
        done
    fi
    driver=$(basename "$(readlink -f "/sys/class/drm/$(basename "${node:-none}")/device/driver" || true)")
    gl_display="dbus,gl=on,p2p=on"
    [[ -n "$node" ]] && gl_display+=",rendernode=$node"
    gl_why="QEMU's virtio-gpu-gl has no blob resources or Venus (QEMU 9.2 on, built with virglrenderer's Venus)"
    local props
    props=$(qemu-system-x86_64 -device virtio-gpu-gl-pci,help 2>/dev/null) || return 0
    grep -q 'hostmem=' <<<"$props" && grep -q 'blob=' <<<"$props" && grep -q 'venus=' <<<"$props" || return 0
    gl_device+=",blob=on,hostmem=256M"
    gl_machine=(-object "memory-backend-memfd,id=gm,size=$mem,share=on" -machine memory-backend=gm)
    if [[ "${MYOS_VENUS:-1}" == 0 ]]; then
        gl_why="MYOS_VENUS=0"
        return 0
    fi
    local icd="${MYOS_VENUS_ICD:-}" want
    case "$driver" in
        amdgpu | radeon) want=radeon_icd ;;
        i915 | xe) want=intel_icd ;;
        nouveau) want=nouveau_icd ;;
        nvidia) want=nvidia_icd ;;
        *) want=lvp_icd ;; # vgem and the like: OpenGL on llvmpipe
    esac
    if [[ -n "$icd" ]]; then
        [[ -f "$icd" ]] || { echo "MYOS_VENUS_ICD: no such file: $icd" >&2; exit 1; }
    else
        local d
        for d in "${icd_dirs[@]}"; do
            icd=$(compgen -G "$d/$want*.json" || true)
            icd="${icd%%$'\n'*}"
            [[ -z "$icd" ]] || break
        done
    fi
    if [[ -z "$icd" ]]; then
        gl_why="no host Vulkan driver for the GPU the host's OpenGL runs on ($node, driver ${driver:-unknown}: no $want*.json in ${icd_dirs[*]})"
        return 0
    fi
    # lavapipe exports its memory as dma-bufs only through /dev/udmabuf,
    # and the guest's Venus offers no swapchain (VK_KHR_swapchain)
    # without dma-bufs from the host: vkcube would end at once.
    # MYOS_RENDER_SERVER_VIA is a command (its words) that starts Venus's
    # render server with an access to /dev/udmabuf that QEMU itself is
    # not given (CI's gpu job: a set-group-ID setpriv). llvmpipe offers
    # native fence fds only where it can open /dev/udmabuf, and then its
    # lp_fence_get_fd() (Mesa 26.3.2) finishes every context of the
    # screen from the calling thread without a lock: virglrenderer's
    # fence thread calls it while QEMU's main thread draws, and QEMU
    # crashes in llvmpipe (reported to Mesa). QEMU's OpenGL without
    # /dev/udmabuf has no native fences and waits on its fences another
    # way; lavapipe in the render server, a process of its own that
    # virglrenderer starts from RENDER_SERVER_EXEC_PATH, still has it.
    if [[ "$(basename "$icd")" == lvp_icd* && -n "${MYOS_RENDER_SERVER_VIA:-}" ]]; then
        if [[ ! -e /dev/udmabuf ]]; then
            gl_why="lavapipe ($icd) cannot export dma-bufs: there is no /dev/udmabuf ('modprobe udmabuf'), and without them Venus has no swapchain"
            return 0
        fi
        # (The server virglrenderer would start: RENDER_SERVER_EXEC_PATH
        # where it is set, else the one installed beside QEMU; kept, as
        # the variable then names the command below.)
        local server="${gl_render_server:-${RENDER_SERVER_EXEC_PATH:-$(dirname "$(readlink -f "$(command -v qemu-system-x86_64)")")/../libexec/virgl_render_server}}"
        [[ -x "$server" ]] || { echo "no virglrenderer render server at $server" >&2; exit 1; }
        gl_render_server="$(readlink -f "$server")"
        mkdir -p "$out/gl"
        # A set-ID program's environment loses LD_LIBRARY_PATH (glibc's
        # secure mode), which MYOS_MESA's libraries are found through: it
        # is given again after the command.
        printf '#!/bin/bash\nexec %s env LD_LIBRARY_PATH="${LD_LIBRARY_PATH:-}" %q "$@"\n' \
            "$MYOS_RENDER_SERVER_VIA" "$gl_render_server" >"$out/gl/render-server"
        chmod +x "$out/gl/render-server"
        export RENDER_SERVER_EXEC_PATH="$out/gl/render-server"
        if [[ -r /dev/udmabuf && -w /dev/udmabuf ]]; then
            echo "note: QEMU can open /dev/udmabuf too: llvmpipe's fence race is not kept out"
        fi
    elif [[ "$(basename "$icd")" == lvp_icd* && ! (-r /dev/udmabuf && -w /dev/udmabuf) ]]; then
        gl_why="lavapipe ($icd) cannot export dma-bufs: /dev/udmabuf is missing or this user cannot open it ('modprobe udmabuf', and access to it), and without them Venus has no swapchain"
        return 0
    elif [[ "$(basename "$icd")" == lvp_icd* && "$want" == lvp_icd ]]; then
        echo "note: QEMU's OpenGL on llvmpipe with /dev/udmabuf open to it can crash in Mesa's lp_fence_get_fd (MYOS_RENDER_SERVER_VIA keeps it out)"
    fi
    export VK_ICD_FILENAMES="$icd"
    gl_device+=",venus=on"
    gl_venus=1
    gl_why=""
    echo "note: virgl's OpenGL on $node ($driver), Venus on $icd"
}

# Whether Venus must be tested where the desktop_virgl scenario runs: in
# CI, or with MYOS_VENUS_REQUIRED=1 (0 lets it be skipped there too).
venus_required() {
    [[ "${MYOS_VENUS_REQUIRED:-}" == 1 ]] || [[ -z "${MYOS_VENUS_REQUIRED:-}" && "${CI:-}" == true ]]
}

skip() {
    echo "SKIP [$scenario]: $*"
    skipped+=("$scenario")
    rm -rf "${out:?}/$scenario"
}

# What the cases of a whole run of the suite print, checked line by line
# (the kernel checks each case's result itself; this is what only the
# host can see). Not for `tests_fxsave`, which runs a part of the suite.
expect_case_output() {
    # The wall clock comes from the RTC, which QEMU sets from the
    # host's clock: within a day of it (time zones, a slow run).
    rt="$(grep -aoE '^MYOS_REALTIME [0-9]+' "$log" | head -1 | cut -d' ' -f2 || true)" # (no such line is told below, not the script's end)
    if [[ -z "$rt" ]]; then
        fail "no MYOS_REALTIME line"
    elif ((rt < $(date +%s) - 86400 || rt > $(date +%s) + 86400)); then
        fail "the wall clock says $rt, the host $(date +%s)"
    fi
    # Interrupts' handlers run on stacks of their own, which are used and not too deep.
    expect_line '^MYOS_IRQ_STACK_PEAK bytes=[1-9][0-9]* of=16384 limit=13312$'
    expect_line '^\[PASS\] interrupt stack usage below the warning level$'
    # The deepest use of an emergency stack (a debug trap that ends a process) is reported and under its warning level.
    expect_line '^MYOS_IST_PEAK bytes=[1-9][0-9]* of=4096$'
    expect_line '^\[PASS\] emergency stack usage below the warning level$'
    # The network with the host: what the host's end saw (`tools/net-peer`).
    if [[ -x zig-out/bin/net-peer ]]; then
        local peer_log="$out/$scenario/peer.log"
        grep -qx 'echo: 307200 bytes' "$peer_log" 2>/dev/null || fail "the host's echo server did not see 300 KiB come and go ($peer_log: $(tr '\n' ';' <"$peer_log" 2>/dev/null))"
        grep -qx 'caller: ok' "$peer_log" 2>/dev/null || fail "the host's caller got no answer from the kernel ($peer_log)"
        grep -qx 'udp echo: datagram 3, 1472 bytes' "$peer_log" 2>/dev/null || fail "the host's UDP echo did not see three datagrams ($peer_log)"
        grep -qx 'udp flood: 300 datagrams of 256 bytes' "$peer_log" 2>/dev/null || fail "the host did not flood the card with datagrams ($peer_log)"
        grep -qx 'source: 262144 bytes' "$peer_log" 2>/dev/null || fail "the host's source did not send 256 KiB ($peer_log)"
        grep -qx 'link: down for 1000 ms, up again' "$peer_log" 2>/dev/null || fail "the host did not take the card's link down and up through QEMU's monitor ($peer_log: $(grep '^link' "$peer_log" 2>/dev/null | tr '\n' ';'))"
        # The fourth, from ring 3, and one from the kernel's own case: in fragments.
        grep -qx 'udp echo: datagram 4, 20000 bytes' "$peer_log" 2>/dev/null || fail "the host's UDP echo did not get a datagram of 20000 bytes in fragments ($peer_log)"
        grep -qx 'udp echo: datagram 5, 20000 bytes' "$peer_log" 2>/dev/null || fail "the host's UDP echo did not get the kernel's datagram of 20000 bytes ($peer_log)"
        # A web server in Go, fetched from twice (a warm-up and the run).
        if [[ -e zig-out/test/initrd/fixtures/go-httpd-static ]]; then
            (($(grep -c '^http: ok go: hello from Go on MyOS: GET /some/page from the host$' "$peer_log" 2>/dev/null) == 2)) ||
                fail "the host did not get its pages from the Go web server twice ($peer_log: $(grep '^http' "$peer_log" 2>/dev/null | tr '\n' ';'))"
            expect_line '^httpd: served 1, done$'
            # The interfaces, through route netlink (net.Interfaces).
            expect_line '^interface: lo 1 up\|loopback\|running 127\.0\.0\.1/8$'
            expect_line '^interface: eth0 2 up\|broadcast\|multicast\|running 10\.0\.2\.15/24$'
            expect_line '^interfaces: all found$'
        fi
        # An ASP.NET Core API on Kestrel, answering the host.
        if [[ -e zig-out/test/initrd/fixtures/dotnet-webapi/webapi && -f zig-out/test/initrd/lib64/ld-linux-x86-64.so.2 ]]; then
            grep -q '^http: ok aspnet: {"message":"hello host from ASP.NET Core on MyOS","askedBy":"the host","cpus":[0-9]*}$' "$peer_log" 2>/dev/null ||
                fail "the host did not get its answer from the ASP.NET Core API ($peer_log: $(grep '^http' "$peer_log" 2>/dev/null | tr '\n' ';'))"
            expect_line '^webapi: served 1, done$'
        fi
    fi
    # User-fault diagnostics: process, fault, vector, error code, then RIP/RSP, and CR2 for page faults.
    expect_line '^\*\*\* thread [0-9]+ \(/test/kernel_read\): Page fault in user mode \(vector 14, error 0x5\), killed$'
    expect_line '^CR2=0xffff800000100000 \(faulting address\)$'
    expect_line '^\*\*\* thread [0-9]+ \(/test/privileged\): General protection in user mode \(vector 13, error 0x0\), killed$'
    expect_line '^\*\*\* thread [0-9]+ \(/test/div_zero\): Divide error in user mode \(vector 0, error 0x0\), killed$'
    expect_line '^\*\*\* thread [0-9]+ \(/test/single_step\): Debug in user mode \(vector 1, error 0x0\), killed$'
    expect_line '^\*\*\* thread [0-9]+ \(/test/invalid_opcode\): Invalid opcode in user mode \(vector 6, error 0x0\), killed$'
    expect_line '^RIP=0x4[0-9a-f]{5} RSP=0x7ff[b-f][0-9a-f]{8} RFLAGS=0x[0-9a-f]+$'
    # The user's GS base is its own: reading through it faults on a user address.
    expect_line '^\*\*\* thread [0-9]+ \(/test/gs_base\): Page fault in user mode \(vector 14, error 0x4\), killed$'
    expect_line '^CR2=0x5a5000 \(faulting address\)$'
    # Syscall returns to states the CPU cannot return to kill the process.
    expect_line '^\*\*\* thread [0-9]+ \(/test/bad_return\): invalid return state after syscall, killed$'
    expect_line '^RIP=0x800000000000 RSP=0x7ff[b-f][0-9a-f]{8} RFLAGS=0x[0-9a-f]+ CS=0x23 SS=0x1b$'
    expect_line '^RIP=0xffffffff[89a-f][0-9a-f]{7} RSP=0x7ff[b-f][0-9a-f]{8} RFLAGS=0x[0-9a-f]+ CS=0x23 SS=0x1b$'
    expect_line '^RIP=0x4[0-9a-f]{5} RSP=0x7ff[b-f][0-9a-f]{8} RFLAGS=0x[0-9a-f]+ CS=0x8 SS=0x1b$'
    expect_line '^RIP=0x4[0-9a-f]{5} RSP=0x7ff[b-f][0-9a-f]{8} RFLAGS=0x[0-9a-f]+ CS=0x23 SS=0x10$'
    expect_line '^fuzz done$'
    # Programs built for Linux (tests/fixtures), each checked if the
    # image has it: they are built with whatever toolchains there are.
    fixture() { [[ -e "zig-out/test/initrd/fixtures/$1" ]]; }
    libc() { [[ -f zig-out/test/initrd/lib64/ld-linux-x86-64.so.2 ]]; }
    expect_line '^linux_abi: writev works$'
    if grep -q '^syscall trace: ' "$log"; then fail "a fixture made a call the kernel does not know: $(grep -m3 '^syscall trace: ' "$log" | tr '\n' ' ')"; fi
    # A C program against musl prints what it was started with.
    if fixture musl-hello-static; then
        expect_line '^hello from musl: 3 args$'
        expect_line '^argv\[0\]=musl-hello$'
        expect_line '^argv\[2\]=two words$'
        expect_line '^env GREETING=hi$'
        expect_line '^env EMPTY=$'
    fi
    # A pthreads program checks its own numbers.
    if fixture musl-threads-static; then
        expect_line '^threads: 8 threads, counter 160000 of 160000, baton passed 24 times, timed wait timed out, main.s own count 0$'
        expect_line '^threads: all correct$'
        if grep -q '^threads: WRONG' "$log"; then fail "the pthreads program found a wrong result"; fi
    fi
    # Go: goroutines on every CPU, a channel, a GC.
    if fixture go-hello-static; then
        expect_line '^hello from go: 3 args$'
        expect_line '^goroutines: 8 sum: 479976 cpus: [0-9]+$'
        expect_line '^GREETING=hi go$'
        # Signals: a nil pointer recovered as a panic, a spinning
        # goroutine preempted.
        expect_line '^nil pointer: recovered: runtime error: invalid memory address or nil pointer dereference$'
        expect_line '^preempted a spinning goroutine$'
    fi
    # .NET: faults become exceptions, through signals.
    if fixture dotnet-hello-static || fixture dotnet-hello-aot || fixture dotnet-hello-app/hello; then
        expect_line '^caught: NullReferenceException$'
        expect_line '^caught: DivideByZeroException$'
        # The collector stops a thread that spins without a safe point.
        expect_line '^collected around a spinning thread: True$'
        # Its collector takes the memory limit from the control group.
        expect_line '^memory limit honored: True$'
        if grep -q 'Unhandled exception' "$log"; then fail "a .NET program had an unhandled exception: $(grep -m1 -A3 'Unhandled exception' "$log" | tr '\n' ' ')"; fi
    fi
    # .NET compiled ahead of time: managed threads, a GC.
    if fixture dotnet-hello-static; then
        expect_line '^hello from dotnet: 2 args$'
        expect_line '^threads: 8 sum: 12188000 cpus: [0-9]+ collected: True$'
        expect_line '^GREETING=hi dotnet$'
    fi
    # Rust with its standard library.
    if fixture rust-hello-static; then
        expect_line '^hello from rust: 3 args$'
        expect_line '^argv\[2\]=MyOS$'
        expect_line '^sum of squares below 100000: 333328333350000$'
        expect_line '^GREETING=hi rust$'
    fi
    # Dynamically linked against glibc.
    if libc && fixture glibc-hello-dynamic; then
        expect_line '^env GREETING=hi dynamic$'
        expect_line '^argv\[2\]=at run time$'
    fi
    # Names looked up with the C library's resolver (musl's, and glibc's).
    if fixture musl-resolve-static || { libc && fixture glibc-resolve-dynamic; }; then
        expect_line '^resolve: myos\.test is 10\.1\.2\.3$'
        expect_line '^resolve: MyOS\.Test is 10\.1\.2\.3$'
        expect_line '^resolve: nowhere\.test: '
        expect_line '^resolve: localhost is 127\.0\.0\.1$'
    fi
    if libc && fixture dotnet-hello-aot; then
        expect_line '^GREETING=hi dotnet aot$'
    fi
    if libc && fixture dotnet-hello-app/hello; then
        expect_line '^GREETING=hi dotnet jit$'
    fi
    if libc && fixture dotnet-realapp/realapp; then
        expect_line '^realapp: all correct$'
    fi
    # The same C and Rust programs as position-independent executables.
    if fixture musl-hello-static-pie; then expect_line '^env GREETING=hi pie$'; fi
    if fixture rust-hello-static-pie; then expect_line '^GREETING=hi rust pie$'; fi
    # A program past its memory limit is told so, and killed like any fault.
    expect_line '^\*\*\* thread [0-9]+ \(/test/vm\): no memory for the page it touched'
    expect_line '^\*\*\* thread [0-9]+ \(/test/vm\): Page fault in user mode \(vector 14, error 0x[0-9a-f]+\), killed$'
}

# A free port for a QEMU socket to listen on: one that refuses a
# connection now, tried from 20000 up. (Below Linux's ports for
# outgoing connections, 32768 to 60999: one there can be any
# connection's own end at the moment QEMU binds it, and QEMU then
# fails with "Address already in use".)
usb_find_port() {
    local p=$((20000 + RANDOM % 1024)) tries=0
    while ((tries < 64)); do
        if (exec 3<>/dev/tcp/127.0.0.1/$p) 2>/dev/null; then
            p=$((p + 1))
        else
            echo "$p"
            return 0
        fi
        tries=$((tries + 1))
    done
    return 1
}

# Send one batch of QMP input events through the socket QEMU listens on,
# once: the greeting and the capabilities answer are read, the event is
# sent, and its answer read back, so a batch that QEMU has not taken is
# not counted as sent. With a third argument, the batch is addressed to
# that display device (`input-send-event`'s `device`): it goes to the
# input devices bound to it.
qmp_once() {
    local port="$1" events="$2" device="${3:-}" resp=""
    local args="{\"events\":$events}"
    [[ -n "$device" ]] && args="{\"device\":\"$device\",\"events\":$events}"
    exec 3<>/dev/tcp/127.0.0.1/"$port" || return 1
    IFS= read -r -t 5 _greeting <&3 || { exec 3>&-; return 1; }
    printf '{"execute":"qmp_capabilities"}\r\n' >&3 || { exec 3>&-; return 1; }
    IFS= read -r -t 5 _capabilities <&3 || { exec 3>&-; return 1; }
    printf '{"execute":"input-send-event","arguments":%s}\r\n' "$args" >&3 || { exec 3>&-; return 1; }
    IFS= read -r -t 5 resp <&3 || { exec 3>&-; return 1; }
    exec 3>&-
    [[ "$resp" == *'"return"'* ]]
}

# Have QEMU write what the screen shows into $screen_dir/$1.ppm (QMP's
# `screendump`, a binary PPM, through the socket at $screen_qmp_port),
# and wait until it has: the command answers when the file is written.
# A failure leaves no file, which the scenario's checks find. With a
# display device $2 and its output $3, that output's picture.
screen_dump() {
    local file="$screen_dir/$1.ppm" resp="" which=""
    [[ -n "${2:-}" ]] && which=",\"device\":\"$2\",\"head\":$3"
    [[ -n "$screen_qmp_port" ]] || return 0
    rm -f "$file"
    exec 4<>/dev/tcp/127.0.0.1/"$screen_qmp_port" || return 0
    IFS= read -r -t 5 _greeting <&4 &&
        printf '{"execute":"qmp_capabilities"}\r\n' >&4 &&
        IFS= read -r -t 5 _capabilities <&4 &&
        printf '{"execute":"screendump","arguments":{"filename":"%s"%s}}\r\n' "$PWD/$file" "$which" >&4 &&
        IFS= read -r -t 30 resp <&4
    exec 4>&-
    [[ "$resp" == *'"return"'* ]] || echo "screendump $1: $resp" >&2
}

# A client's frames in the focused window, in pictures $1/$2.ppm and
# $1/$2-next1.ppm to -next3.ppm taken a second apart after it: the first
# a frame the client rendered, and one of the others different
# (`screen-check frame`). A slow renderer may draw nothing new for a
# second or more (glmark2 setting up a scene on an emulated CPU); a
# client that stopped draws nothing new in all three.
client_frames() {
    local d="$1" client="$2" k found=0 said=""
    for k in 1 2 3; do
        [[ -s "$d/$client-next$k.ppm" ]] || continue
        found=1
        [[ -s "$d/$client.ppm" ]] || break
        if zig-out/bin/screen-check frame "$d/$client.ppm" "$d/$client-next$k.ppm" >"$d/$client.txt"; then
            [[ -z "$said" ]] || echo "note: $client drew nothing new at first: $said"
            sed 's/^/note: /' "$d/$client.txt"
            return 0
        fi
        said+="$(tr '\n' ' ' <"$d/$client.txt")"
    done
    if [[ ! -s "$d/$client.ppm" ]] || ((!found)); then
        fail "no pictures of $client's window"
    else
        fail "no frames of $client on the screen: $said"
    fi
}

# Press and release keys through QEMU's input devices, as a session's
# "#keys DEVICE KEY..." asks, through the QMP socket at $screen_qmp_port:
# addressed to the display device DEVICE (the input devices bound to
# it), or with "-" to none (the first that is bound to no display).
# Each KEY is QEMU's name of a key (its `qcode`), "shift+KEY" or
# "meta+KEY" for the key with Shift or the left Super key held,
# "rel:AXIS:N" for a relative move, "abs:X:Y" for a tablet's move to X,
# Y (each 0 to 32767 across the screen), or "btn:NAME" for a click of a
# button (QEMU's name: left, right, middle). Each press
# and each release is a batch of its own (a batch is one report).
#
# "#keys-seen DEVICE KEY..." is the same for keys that each give the
# program that reads them one character, each key sent only once that
# program has the one before: the session runs, beside it, a loop that
# prints "seen N" as N characters have arrived (`key_seen`). A host
# that types faster than an emulated guest reads would otherwise fill
# the compositor's ring of the device (64 events for a keyboard, 16
# keys, as Linux's), and what came after would be lost, as on Linux.
inject_keys() {
    local seen=0
    if [[ "$1" == --seen ]]; then
        seen=1
        shift
    fi
    local device="$1" key held typed=0
    [[ -n "$screen_qmp_port" ]] || return 0
    [[ "$device" == - ]] && device=""
    shift
    local press='{"type":"key","data":{"down":%s,"key":{"type":"qcode","data":"%s"}}}'
    for key in "$@"; do
        # Not to a QEMU that has exited (`qemu_gone`): each batch would be
        # tried for two seconds.
        qemu_gone && return 0
        if [[ "$key" == rel:* ]]; then
            IFS=: read -r _ axis value <<<"$key"
            qmp_event "$screen_qmp_port" "[{\"type\":\"rel\",\"data\":{\"axis\":\"$axis\",\"value\":$value}}]" "$device"
            continue
        fi
        if [[ "$key" == abs:* ]]; then
            IFS=: read -r _ x y <<<"$key"
            qmp_event "$screen_qmp_port" "[{\"type\":\"abs\",\"data\":{\"axis\":\"x\",\"value\":$x}},{\"type\":\"abs\",\"data\":{\"axis\":\"y\",\"value\":$y}}]" "$device"
            continue
        fi
        if [[ "$key" == btn:* ]]; then
            local button="${key#btn:}" down
            for down in true false; do
                qmp_event "$screen_qmp_port" "[{\"type\":\"btn\",\"data\":{\"down\":$down,\"button\":\"$button\"}}]" "$device"
            done
            continue
        fi
        held=""
        if [[ "$key" == shift+* || "$key" == meta+* ]]; then
            held="${key%%+*}"
            [[ "$held" == meta ]] && held=meta_l
            key="${key#*+}"
            qmp_event "$screen_qmp_port" "[$(printf "$press" true "$held")]" "$device"
        fi
        qmp_event "$screen_qmp_port" "[$(printf "$press" true "$key")]" "$device"
        qmp_event "$screen_qmp_port" "[$(printf "$press" false "$key")]" "$device"
        [[ -n "$held" ]] && qmp_event "$screen_qmp_port" "[$(printf "$press" false "$held")]" "$device"
        if ((seen)); then
            typed=$((typed + 1))
            key_seen "$typed" || seen=0
        fi
    done
    return 0
}

# Wait until the session has said "seen N" with N at least $1, since
# its last line was typed (`type_session`'s raw log and offset), for a
# minute at most; 1 when it did not come, and the keys after it are
# then sent without waiting: what the session checks finds it missing.
key_seen() {
    local tries=1200 last
    while ((tries-- > 0)); do
        qemu_gone && return 1
        last=$(tail -c "+$((typed_at + 1))" "$raw" 2>/dev/null | grep -ao 'seen [0-9][0-9]*' | tail -1)
        if [[ -n "$last" ]] && ((${last#seen } >= $1)); then return 0; fi
        sleep 0.05
    done
    return 1
}

# Send one batch of QMP input events, trying until QEMU takes it.
qmp_event() {
    local port="$1" events="$2" device="${3:-}" tries=0
    while ((tries < 8)) && ! qemu_gone; do
        qmp_once "$port" "$events" "$device" && return 0
        tries=$((tries + 1))
        sleep 0.25
    done
    qemu_gone && return 1
    echo "qmp: the batch was not taken: $events" >&2
    return 1
}

# The usb scenario's host side: wait for the kernel to ask for keys (the
# case prints its marker), then move the tablet, type a, b and c, and
# click and move the mouse. The tablet's absolute move goes to the
# tablet, which is the only device that takes it; the mouse's button and
# motion go to the mouse (the first pointer device that takes them). The
# tablet first: its report is taken before the keys', which the case
# waits for. Then, once /test/evdev asks, the keys it times.
usb_watch() {
    local raw="$1" port="$2" tries=0
    while ((tries < 1200)) && ! grep -q MYOS_USB_KEYS "$raw" 2>/dev/null; do
        sleep 0.25
        tries=$((tries + 1))
    done
    # If the kernel never asked for the keys, there is nothing to inject.
    grep -q MYOS_USB_KEYS "$raw" 2>/dev/null || return 0
    local k
    qmp_event "$port" '[{"type":"abs","data":{"axis":"x","value":100}},{"type":"abs","data":{"axis":"y","value":50}}]'
    sleep 0.2
    for k in a b c; do
        qmp_event "$port" "[{\"type\":\"key\",\"data\":{\"down\":true,\"key\":{\"type\":\"qcode\",\"data\":\"$k\"}}},{\"type\":\"key\",\"data\":{\"down\":false,\"key\":{\"type\":\"qcode\",\"data\":\"$k\"}}}]"
        sleep 0.2
    done
    qmp_event "$port" '[{"type":"btn","data":{"down":true,"button":"left"}},{"type":"btn","data":{"down":false,"button":"left"}}]'
    sleep 0.2
    qmp_event "$port" '[{"type":"rel","data":{"axis":"x","value":5}},{"type":"rel","data":{"axis":"y","value":3}}]'
    # Then the latency: 20 presses and releases of c, apart, once
    # /test/evdev waits for them (its marker).
    tries=0
    while ((tries < 240)) && ! grep -q MYOS_USB_LATENCY "$raw" 2>/dev/null; do
        sleep 0.25
        tries=$((tries + 1))
    done
    grep -q MYOS_USB_LATENCY "$raw" 2>/dev/null || return 0
    local i down
    for ((i = 0; i < 20; i++)); do
        for down in true false; do
            qmp_event "$port" "[{\"type\":\"key\",\"data\":{\"down\":$down,\"key\":{\"type\":\"qcode\",\"data\":\"c\"}}}]"
            sleep 0.03
        done
    done
}

# The input scenario's host side: wait for /test/evdev to have the
# devices open (its marker), then type a and click and move the mouse,
# unaddressed (the PS/2 keyboard and mouse, the only devices not bound to
# a display, take them), and type b, move the tablet and click with it,
# addressed to the display the virtio keyboard and tablet are bound to.
# Each press and release is a batch of its own: a batch is one report.
input_watch() {
    local raw="$1" port="$2" tries=0
    while ((tries < 1200)) && ! grep -q MYOS_INPUT_INJECT "$raw" 2>/dev/null; do
        sleep 0.25
        tries=$((tries + 1))
    done
    grep -q MYOS_INPUT_INJECT "$raw" 2>/dev/null || return 0
    local key='{"type":"key","data":{"down":%s,"key":{"type":"qcode","data":"%s"}}}'
    local btn='{"type":"btn","data":{"down":%s,"button":"left"}}'
    qmp_event "$port" "[$(printf "$key" true a)]"
    qmp_event "$port" "[$(printf "$key" false a)]"
    qmp_event "$port" "[$(printf "$btn" true)]"
    qmp_event "$port" "[$(printf "$btn" false)]"
    qmp_event "$port" '[{"type":"rel","data":{"axis":"x","value":5}},{"type":"rel","data":{"axis":"y","value":3}}]'
    qmp_event "$port" "[$(printf "$key" true b)]" video0
    qmp_event "$port" "[$(printf "$key" false b)]" video0
    qmp_event "$port" '[{"type":"abs","data":{"axis":"x","value":100}},{"type":"abs","data":{"axis":"y","value":50}}]' video0
    qmp_event "$port" "[$(printf "$btn" true)]" video0
    qmp_event "$port" "[$(printf "$btn" false)]" video0
    # Then the latency: 20 presses and releases of c to each keyboard in
    # turn, apart, once the program waits for them (its marker).
    tries=0
    while ((tries < 240)) && ! grep -q MYOS_INPUT_LATENCY "$raw" 2>/dev/null; do
        sleep 0.25
        tries=$((tries + 1))
    done
    grep -q MYOS_INPUT_LATENCY "$raw" 2>/dev/null || return 0
    local i down
    for ((i = 0; i < 20; i++)); do
        for down in true false; do
            qmp_event "$port" "[$(printf "$key" "$down" c)]"
            sleep 0.03
            qmp_event "$port" "[$(printf "$key" "$down" c)]" video0
            sleep 0.03
        done
    done
}

# The virtio_gpu scenario's host side: when /test/drm_virtio is ready
# for it (its marker), turn on the second output at 800x600 and resize
# the first to 1024x768, as a VNC viewer whose window was resized asks
# QEMU to (`tools/vnc-resize`, through the VNC server of each output).
virtio_gpu_watch() {
    local raw="$1" dir="$2" tries=0
    while ((tries < 1200)) && ! grep -q MYOS_VIRTIO_GPU_RESIZE "$raw" 2>/dev/null; do
        sleep 0.25
        tries=$((tries + 1))
    done
    grep -q MYOS_VIRTIO_GPU_RESIZE "$raw" 2>/dev/null || return 0
    timeout 20 zig-out/bin/vnc-resize "$dir/vnc1.sock" 800 600 >>"$dir/vnc-resize.log" 2>&1 || true
    timeout 20 zig-out/bin/vnc-resize "$dir/vnc0.sock" 1024 768 >>"$dir/vnc-resize.log" 2>&1 || true
    # Then, when both outputs show their pictures, a picture of each as
    # the host has it, and the second output resized once more: the
    # program waits for that to go on.
    tries=0
    while ((tries < 1200)) && ! grep -q MYOS_VIRTIO_GPU_SHOWN "$raw" 2>/dev/null; do
        sleep 0.25
        tries=$((tries + 1))
    done
    grep -q MYOS_VIRTIO_GPU_SHOWN "$raw" 2>/dev/null || return 0
    screen_dump head0 gpu0 0
    screen_dump head1 gpu0 1
    timeout 20 zig-out/bin/vnc-resize "$dir/vnc1.sock" 640 480 >>"$dir/vnc-resize.log" 2>&1 || true
}

# Boot scenario $1 on the machine it is for (`boot`).
boot_scenario() {
    # (The scenario a boot is of, for what `boot` prints.)
    booting="$1"
    machine_opts=""
    scenario_args=()
    usb_qmp_port=""
    nic_device=("-device" "virtio-net-pci,netdev=net0,disable-legacy=on,iommu_platform=on")
    iommu_device=("-device" "intel-iommu,intremap=off")
    iso="$out/os.iso"
    mem=512M
    case "$1" in
        # The image with the seed beside it, a disk of its own with an
        # empty state volume (1 GiB: Debian's tree does not fit the test
        # disk's), and memory for the seed besides the system (1 GiB:
        # the seed is in memory until it is unpacked). Three times, the
        # second and third with the disk the one before left, and command
        # lines of their own (the test kernel's: tests/kernel/main.zig,
        # scenarioSeed). The first prompt comes when the seed is unpacked
        # (40 s in Debug on a fast host, 2026-12-09; a CI runner is
        # slower), so it is waited for longer than a command's 60 s.
        seed)
            iso="$out/os-seed.iso"
            mem=1G
            local MYOS_PROMPT_TIMEOUT="${MYOS_PROMPT_TIMEOUT:-300}"
            mkdir -p "$out/seed"
            rm -f "$out/seed/state.img" "$out/seed/disk.img"
            zig-out/bin/mkgpt --size 1G "$out/seed/state.img" "state:$seed_first_block:$seed_last_block" >/dev/null
            zig-out/bin/mkfs-myfs --offset "$seed_myfs_offset" --length "$seed_myfs_length" --time "$(date +%s)" "$out/seed/state.img" >/dev/null
            boot seed max 2 seed tests/shell/session-seed.txt "$out/seed/state.img"
            echo "$status" >"$out/seed/first-status"
            boot seed_plain max 2 seed_plain tests/shell/session-seed-plain.txt "$out/seed/state.img"
            echo "$status" >"$out/seed/plain-status"
            boot seed_reboot max 2 seed_linked tests/shell/session-seed-reboot.txt "$out/seed/state.img"
            ;;
        # The image with the seed, a state volume of its own, and the
        # network outside: the seed unpacked, then Debian's dpkg and apt
        # at work (the test kernel's `apt`: the network configured before
        # init), then a restart. On the host's CPU where KVM can be used:
        # apt's work is long without it. A command may take minutes (the
        # prompt is waited for that long), and a boot longer than the
        # others' limit.
        apt)
            iso="$out/os-seed.iso"
            mem=1G
            local apt_cpu=max
            [[ -w /dev/kvm ]] && apt_cpu=host
            local MYOS_PROMPT_TIMEOUT="${MYOS_PROMPT_TIMEOUT:-900}"
            local timeout_s="${MYOS_APT_TIMEOUT:-1800}"
            mkdir -p "$out/apt"
            rm -f "$out/apt/state.img"
            zig-out/bin/mkgpt --size 1G "$out/apt/state.img" "state:$seed_first_block:$seed_last_block" >/dev/null
            zig-out/bin/mkfs-myfs --offset "$seed_myfs_offset" --length "$seed_myfs_length" --time "$(date +%s)" "$out/apt/state.img" >/dev/null
            boot apt_seed "$apt_cpu" 2 seed tests/shell/session-apt-seed.txt "$out/apt/state.img"
            echo "$status" >"$out/apt/seed-status"
            boot apt "$apt_cpu" 2 apt tests/shell/session-apt.txt "$out/apt/state.img"
            echo "$status" >"$out/apt/first-status"
            boot apt_reboot "$apt_cpu" 2 apt tests/shell/session-apt-reboot.txt "$out/apt/state.img"
            ;;
        # The image with the seed, an empty state volume of its own, the
        # network, and the archive the host serves (as the userland
        # scenario's, `net-peer --serve`, its port put into the session):
        # the seed unpacked, then libdrm's test programs installed
        # by apt and run on the display, with QMP's socket for the
        # session's pictures of the screen (`screen_dump`). The test
        # kernel answers its call about the screen there (`modetest`),
        # by which the session forces a panic at the end, and holds that
        # end until the host has its picture.
        modetest)
            iso="$out/os-seed.iso"
            mem=1G
            local modetest_cpu="${MYOS_USERLAND_CPU:-}"
            if [[ -z "$modetest_cpu" ]]; then
                modetest_cpu=max
                [[ -w /dev/kvm ]] && modetest_cpu=host
            fi
            local MYOS_PROMPT_TIMEOUT="${MYOS_PROMPT_TIMEOUT:-600}"
            local timeout_s="${MYOS_USERLAND_TIMEOUT:-1200}"
            local served="$out/modetest/archive" serve_pid port_file="$out/modetest/serve.port"
            rm -f "$out/modetest/state.img" "$port_file" "$out/modetest/serve.log" "$out/modetest"/*.ppm
            zig-out/bin/mkgpt --size 1G "$out/modetest/state.img" "state:$seed_first_block:$seed_last_block" >/dev/null
            zig-out/bin/mkfs-myfs --offset "$seed_myfs_offset" --length "$seed_myfs_length" --time "$(date +%s)" "$out/modetest/state.img" >/dev/null
            zig-out/bin/net-peer --serve "$served" "$port_file" "$out/modetest/serve.log" &
            serve_pid=$!
            local waited=0
            while [[ ! -s "$port_file" ]] && ((waited++ < 100)); do sleep 0.05; done
            sed -e "s/@PORT@/$(tr -d '\n' <"$port_file")/g" tests/shell/session-modetest.txt >"$out/modetest/session.txt"
            screen_qmp_port=$(usb_find_port) || screen_qmp_port=49779
            screen_dir="$out/modetest"
            # The input devices udev is to find: a virtio keyboard and
            # tablet, and a USB keyboard and mouse.
            scenario_args+=(-qmp "tcp:127.0.0.1:$screen_qmp_port,server=on,wait=off"
                -device virtio-keyboard-pci,iommu_platform=on -device virtio-tablet-pci,iommu_platform=on
                -device qemu-xhci -device usb-kbd -device usb-mouse)
            boot modetest "$modetest_cpu" 2 modetest "$out/modetest/session.txt" "$out/modetest/state.img"
            screen_qmp_port=""
            kill "$serve_pid" 2>/dev/null || true
            wait "$serve_pid" 2>/dev/null || true
            ;;
        # The image with the seed, an empty state volume of its own, the
        # network and the archive the host serves, as modetest's: the
        # first desktop's packages installed by apt, then udevd, seatd,
        # sway and foot on the display, with QMP's socket for the
        # session's pictures of the screen and its keys. The display has
        # an ID (`-vga none` and the same VGA with one) for the virtio
        # keyboard and tablet to be bound to: what QMP addresses to it
        # reaches them, and the rest the USB keyboard and mouse. Its
        # pictures are kept beside the log, and the last one as a PNG
        # where the host has ImageMagick (desktop.png).
        desktop)
            iso="$out/os-seed.iso"
            mem=1G
            local desktop_cpu="${MYOS_USERLAND_CPU:-}"
            if [[ -z "$desktop_cpu" ]]; then
                desktop_cpu=max
                [[ -w /dev/kvm ]] && desktop_cpu=host
            fi
            local MYOS_PROMPT_TIMEOUT="${MYOS_PROMPT_TIMEOUT:-600}"
            local timeout_s="${MYOS_USERLAND_TIMEOUT:-1200}"
            local served="$out/desktop/archive" serve_pid port_file="$out/desktop/serve.port"
            rm -f "$out/desktop/state.img" "$port_file" "$out/desktop/serve.log" "$out/desktop"/*.ppm "$out/desktop"/*.png
            zig-out/bin/mkgpt --size 1G "$out/desktop/state.img" "state:$seed_first_block:$seed_last_block" >/dev/null
            zig-out/bin/mkfs-myfs --offset "$seed_myfs_offset" --length "$seed_myfs_length" --time "$(date +%s)" "$out/desktop/state.img" >/dev/null
            zig-out/bin/net-peer --serve "$served" "$port_file" "$out/desktop/serve.log" &
            serve_pid=$!
            local waited=0
            while [[ ! -s "$port_file" ]] && ((waited++ < 100)); do sleep 0.05; done
            sed -e "s/@PORT@/$(tr -d '\n' <"$port_file")/g" tests/shell/session-desktop.txt >"$out/desktop/session.txt"
            screen_qmp_port=$(usb_find_port) || screen_qmp_port=49780
            screen_dir="$out/desktop"
            scenario_args+=(-qmp "tcp:127.0.0.1:$screen_qmp_port,server=on,wait=off"
                -vga none -device VGA,id=video0
                -device virtio-keyboard-pci,display=video0,iommu_platform=on -device virtio-tablet-pci,display=video0,iommu_platform=on
                -device qemu-xhci -device usb-kbd -device usb-mouse)
            boot desktop "$desktop_cpu" 2 desktop "$out/desktop/session.txt" "$out/desktop/state.img"
            screen_qmp_port=""
            kill "$serve_pid" 2>/dev/null || true
            wait "$serve_pid" 2>/dev/null || true
            if [[ -f "$out/desktop/desktop.ppm" ]] && command -v magick >/dev/null; then
                magick "$out/desktop/desktop.ppm" "$out/desktop/desktop.png" 2>/dev/null || true
            fi
            ;;
        # As the desktop scenario, on a virtio-gpu of two outputs (the
        # console on the VGA beside it), each output with a VNC server of
        # its own on a socket, which the session resizes outputs through
        # (`#vnc-resize`), as a viewer's window resized asks. A virtio
        # keyboard and tablet: with the PS/2 devices alone libinput finds
        # none, and sway does not start (as on the desktop scenario's
        # machine, which has them too).
        desktop_virtio)
            iso="$out/os-seed.iso"
            mem=1G
            local dv_cpu="${MYOS_USERLAND_CPU:-}"
            if [[ -z "$dv_cpu" ]]; then
                dv_cpu=max
                [[ -w /dev/kvm ]] && dv_cpu=host
            fi
            local MYOS_PROMPT_TIMEOUT="${MYOS_PROMPT_TIMEOUT:-600}"
            local timeout_s="${MYOS_USERLAND_TIMEOUT:-1200}"
            local d="$out/desktop_virtio"
            local served="$d/archive" serve_pid port_file="$d/serve.port"
            rm -f "$d/state.img" "$port_file" "$d/serve.log" "$d"/*.ppm "$d"/vnc*.sock
            zig-out/bin/mkgpt --size 1G "$d/state.img" "state:$seed_first_block:$seed_last_block" >/dev/null
            zig-out/bin/mkfs-myfs --offset "$seed_myfs_offset" --length "$seed_myfs_length" --time "$(date +%s)" "$d/state.img" >/dev/null
            zig-out/bin/net-peer --serve "$served" "$port_file" "$d/serve.log" &
            serve_pid=$!
            local waited=0
            while [[ ! -s "$port_file" ]] && ((waited++ < 100)); do sleep 0.05; done
            sed -e "s/@PORT@/$(tr -d '\n' <"$port_file")/g" tests/shell/session-desktop-virtio.txt >"$d/session.txt"
            screen_qmp_port=$(usb_find_port) || screen_qmp_port=49782
            screen_dir="$d"
            scenario_args+=(-qmp "tcp:127.0.0.1:$screen_qmp_port,server=on,wait=off"
                -device virtio-gpu-pci,max_outputs=2,id=gpu0,iommu_platform=on
                -vnc "unix:$d/vnc0.sock,id=vnc0,display=gpu0,head=0"
                -vnc "unix:$d/vnc1.sock,id=vnc1,display=gpu0,head=1"
                -device virtio-keyboard-pci,iommu_platform=on -device virtio-tablet-pci,iommu_platform=on)
            boot desktop_virtio "$dv_cpu" 2 desktop "$d/session.txt" "$d/state.img"
            screen_qmp_port=""
            kill "$serve_pid" 2>/dev/null || true
            wait "$serve_pid" 2>/dev/null || true
            ;;
        # As the desktop scenario, on a virtio-gpu with its 3D side
        # (virglrenderer on the host, as the virgl scenario's), the
        # console on the VGA beside it: sway renders with OpenGL ES
        # through Mesa's virgl, as a person logged in through `login`.
        desktop_virgl)
            has_render_node || return 0
            iso="$out/os-seed.iso"
            mem=1G
            local dg_cpu="${MYOS_USERLAND_CPU:-}"
            if [[ -z "$dg_cpu" ]]; then
                dg_cpu=max
                [[ -w /dev/kvm ]] && dg_cpu=host
            fi
            local MYOS_PROMPT_TIMEOUT="${MYOS_PROMPT_TIMEOUT:-600}"
            local timeout_s="${MYOS_USERLAND_TIMEOUT:-1200}"
            local d="$out/desktop_virgl"
            local served="$d/archive" serve_pid port_file="$d/serve.port"
            rm -f "$d/state.img" "$port_file" "$d/serve.log" "$d"/*.ppm
            zig-out/bin/mkgpt --size 1G "$d/state.img" "state:$seed_first_block:$seed_last_block" >/dev/null
            zig-out/bin/mkfs-myfs --offset "$seed_myfs_offset" --length "$seed_myfs_length" --time "$(date +%s)" "$d/state.img" >/dev/null
            zig-out/bin/net-peer --serve "$served" "$port_file" "$d/serve.log" &
            serve_pid=$!
            local waited=0
            while [[ ! -s "$port_file" ]] && ((waited++ < 100)); do sleep 0.05; done
            gl_options
            echo "$gl_venus" >"$d/venus"
            echo "$gl_why" >"$d/venus-why"
            # With Venus, its packages are in the main install (@VPKGS@), Mesa's
            # Vulkan drivers from trixie-backports (the slash escaped for sed),
            # and @V@ lines are kept.
            local venus_lines="/^@V@/d"
            local venus_pkgs=""
            ((gl_venus)) && venus_lines="s/^@V@//"
            ((gl_venus)) && venus_pkgs=" mesa-vulkan-drivers\/trixie-backports libvulkan1 vulkan-tools"
            sed -e "s/@PORT@/$(tr -d '\n' <"$port_file")/g" -e "$venus_lines" -e "s/@VPKGS@/$venus_pkgs/" tests/shell/session-desktop-virgl.txt >"$d/session.txt"
            screen_qmp_port=$(usb_find_port) || screen_qmp_port=49784
            screen_dir="$d"
            scenario_args+=(-qmp "tcp:127.0.0.1:$screen_qmp_port,server=on,wait=off"
                -device "$gl_device" "${gl_machine[@]}" -display "$gl_display"
                -device virtio-keyboard-pci,iommu_platform=on -device virtio-tablet-pci,iommu_platform=on)
            boot desktop_virgl "$dg_cpu" 2 desktop "$d/session.txt" "$d/state.img"
            screen_qmp_port=""
            kill "$serve_pid" 2>/dev/null || true
            wait "$serve_pid" 2>/dev/null || true
            ;;
        # As desktop_virgl's machine, with niri (tools/niri/build.sh)
        # served beside the archive, in three boots on one disk: `desktop
        # install niri`; then niri on the GPU as a person logged in
        # through `login` (`desktop start niri`), with /etc/niri's
        # configuration and then their own, two foot windows and keys
        # typed into one, and `desktop remove niri`; then a boot that
        # starts neither udev nor seatd.
        desktop_niri)
            has_render_node || return 0
            iso="$out/os-seed.iso"
            mem=1G
            local dn_cpu="${MYOS_USERLAND_CPU:-}"
            if [[ -z "$dn_cpu" ]]; then
                dn_cpu=max
                [[ -w /dev/kvm ]] && dn_cpu=host
            fi
            local MYOS_PROMPT_TIMEOUT="${MYOS_PROMPT_TIMEOUT:-600}"
            local timeout_s="${MYOS_USERLAND_TIMEOUT:-1200}"
            local d="$out/desktop_niri"
            local served="$d/archive" serve_pid port_file="$d/serve.port" niri_sha part
            rm -f "$d/state.img" "$port_file" "$d/serve.log" "$d"/*.ppm "$d"/*-status
            zig-out/bin/mkgpt --size 1G "$d/state.img" "state:$seed_first_block:$seed_last_block" >/dev/null
            zig-out/bin/mkfs-myfs --offset "$seed_myfs_offset" --length "$seed_myfs_length" --time "$(date +%s)" "$d/state.img" >/dev/null
            cp "$niri_binary" "$served/niri"
            niri_sha=$(sha256sum "$served/niri" | cut -d' ' -f1)
            zig-out/bin/net-peer --serve "$served" "$port_file" "$d/serve.log" &
            serve_pid=$!
            local waited=0
            while [[ ! -s "$port_file" ]] && ((waited++ < 100)); do sleep 0.05; done
            gl_options
            for part in install "" removed; do
                sed -e "s/@PORT@/$(tr -d '\n' <"$port_file")/g" -e "s/@NIRI_SHA@/$niri_sha/" "tests/shell/session-desktop-niri${part:+-$part}.txt" >"$d/session${part:+-$part}.txt"
            done
            screen_qmp_port=$(usb_find_port) || screen_qmp_port=49786
            screen_dir="$d"
            scenario_args+=(-qmp "tcp:127.0.0.1:$screen_qmp_port,server=on,wait=off"
                -device "$gl_device" "${gl_machine[@]}" -display "$gl_display"
                -device virtio-keyboard-pci,iommu_platform=on -device virtio-tablet-pci,iommu_platform=on)
            boot desktop_niri_install "$dn_cpu" 2 desktop "$d/session-install.txt" "$d/state.img"
            echo "$status" >"$d/install-status"
            boot desktop_niri "$dn_cpu" 2 desktop "$d/session.txt" "$d/state.img"
            echo "$status" >"$d/niri-status"
            boot desktop_niri_removed "$dn_cpu" 2 desktop "$d/session-removed.txt" "$d/state.img"
            echo "$status" >"$d/removed-status"
            screen_qmp_port=""
            kill "$serve_pid" 2>/dev/null || true
            wait "$serve_pid" 2>/dev/null || true
            ;;
        # The image alone (no seed), an empty state volume of 1 GiB and
        # the network outside: `userland install debian` as a person
        # types it, from Debian's own archive; then a restart, into the
        # Debian it installed. On the host's CPU where KVM can be used.
        debian)
            mem=1G
            local debian_cpu=max
            [[ -w /dev/kvm ]] && debian_cpu=host
            local MYOS_PROMPT_TIMEOUT="${MYOS_PROMPT_TIMEOUT:-1800}"
            local timeout_s="${MYOS_DEBIAN_TIMEOUT:-3600}"
            mkdir -p "$out/debian"
            rm -f "$out/debian/state.img"
            zig-out/bin/mkgpt --size 1G "$out/debian/state.img" "state:$seed_first_block:$seed_last_block" >/dev/null
            zig-out/bin/mkfs-myfs --offset "$seed_myfs_offset" --length "$seed_myfs_length" --time "$(date +%s)" "$out/debian/state.img" >/dev/null
            boot debian_install "$debian_cpu" 2 userland_install tests/shell/session-debian-install.txt "$out/debian/state.img"
            echo "$status" >"$out/debian/install-status"
            boot debian "$debian_cpu" 2 userland_installed tests/shell/session-debian.txt "$out/debian/state.img"
            ;;
        # With the host's invariant TSC passed through: the clock's TSC path.
        tests_kvm) boot "$1" host,+invtsc 4 tests_smp ;;
        # Without XSAVE there is no AVX either (and nothing that builds on it).
        # (and without TSC-deadline mode: the APIC timer's count mode)
        tests_fxsave) boot "$1" max,xsave=off,-tsc-deadline ;;
        # Without an HPET: the clocks go without it, and the suite must
        # pass as on a machine with one.
        hpet_off) machine_opts="hpet=off"; boot hpet_off ;;
        # With the e1000e card instead of virtio-net: the network cases
        # run through the driver of a real machine's card, a process the
        # kernel starts, behind VT-d (QEMU's, as in `userdriver`).
        e1000e)
            nic_device=("-device" "e1000e,netdev=net0")
            machine_opts="kernel-irqchip=split"
            iommu_device=(-device intel-iommu,intremap=on)
            scenario_args+=(-fw_cfg "name=opt/myos/cases,string=network card;network stack starts;gateway answers a ping;TCP with the host")
            boot e1000e
            ;;
        # The same behind AMD's IOMMU: QEMU's `amd-iommu` translates only
        # with `dma-remap=on`, and without interrupt remapping it needs
        # no split irqchip. The kernel is told `e1000e`.
        e1000e_amd)
            nic_device=("-device" "e1000e,netdev=net0")
            iommu_device=(-device amd-iommu,intremap=off,dma-remap=on)
            scenario_args+=(-fw_cfg "name=opt/myos/cases,string=network card;network stack starts;gateway answers a ping;TCP with the host")
            boot e1000e_amd max 1 e1000e
            ;;
        # With a USB controller and the boot-protocol devices on it: the
        # kernel's usb case runs alone, and the host injects keys and
        # pointer events when the kernel asks for them.
        usb)
            usb_qmp_port=$(usb_find_port) || usb_qmp_port=49777
            scenario_args+=(-device qemu-xhci -device usb-kbd -device usb-mouse -device usb-tablet
                -qmp "tcp:127.0.0.1:$usb_qmp_port,server=on,wait=off"
                -fw_cfg "name=opt/myos/cases,string=usb")
            boot usb "${MYOS_USB_CPU:-max}" "${MYOS_USB_CPUS:-1}"
            ;;
        # The input devices: the PS/2 keyboard and mouse every machine
        # has, a virtio keyboard and tablet bound to the display (`-vga
        # none` and the same VGA with an ID, which QMP can address), and
        # the host injecting into each when /test/evdev has them open.
        # Two CPUs, so the drivers that are processes start side by side
        # as on a desktop. MYOS_INPUT_CPU=host measures the keys' latency
        # under KVM (MYOS_INPUT_CPUS=1 on one CPU).
        input)
            usb_qmp_port=$(usb_find_port) || usb_qmp_port=49778
            scenario_args+=(-vga none -device VGA,id=video0
                -device virtio-keyboard-pci,display=video0,iommu_platform=on -device virtio-tablet-pci,display=video0,iommu_platform=on
                -qmp "tcp:127.0.0.1:$usb_qmp_port,server=on,wait=off"
                -fw_cfg "name=opt/myos/cases,string=input devices")
            boot input "${MYOS_INPUT_CPU:-max}" "${MYOS_INPUT_CPUS:-2}"
            ;;
        # QEMU's edu device behind VT-d, the driver cases alone.
        userdriver)
            machine_opts="kernel-irqchip=split"
            iommu_device=(-device intel-iommu,intremap=on)
            scenario_args+=(-device edu -device bochs-display
                -fw_cfg "name=opt/myos/cases,string=driver processes")
            boot userdriver "${MYOS_USERDRIVER_CPU:-max}"
            ;;
        # The same behind AMD's IOMMU (as in `e1000e_amd`). The kernel is
        # told it is QEMU's (`opt/myos/qemu-amd-iommu`), whose faults
        # /test/pcidev then takes without their address and kind.
        userdriver_amd)
            iommu_device=(-device amd-iommu,intremap=off,dma-remap=on)
            scenario_args+=(-device edu -device bochs-display
                -fw_cfg "name=opt/myos/qemu-amd-iommu,string=1"
                -fw_cfg "name=opt/myos/cases,string=driver processes")
            boot userdriver_amd "${MYOS_USERDRIVER_CPU:-max}" 1 userdriver
            ;;
        # A second NVMe controller, with a copy of the test disk, whose
        # driver is a process of its own (/test/nvmedrv, behind VT-d)
        # beside the first's: the cases of that disk alone.
        nvme_proc)
            mkdir -p "$out/nvme_proc"
            rm -f "$out/nvme_proc/second.img"
            cp --sparse=always "$test_disk" "$out/nvme_proc/second.img"
            machine_opts="kernel-irqchip=split"
            iommu_device=(-device intel-iommu,intremap=on)
            scenario_args+=(-drive "file=$out/nvme_proc/second.img,if=none,id=second,format=raw"
                -device nvme,serial=myos-proc,drive=second
                -fw_cfg "name=opt/myos/cases,string=NVMe driver process")
            boot nvme_proc "${MYOS_NVME_PROC_CPU:-max}" "${MYOS_NVME_PROC_CPUS:-2}"
            ;;
        # A virtio-gpu of two outputs beside the VGA the console is on,
        # each output with a VNC server of its own on a socket (only
        # the host's scenario talks to them), and the virtio-gpu case
        # alone.
        virtio_gpu)
            mkdir -p "$out/virtio_gpu"
            screen_qmp_port=$(usb_find_port) || screen_qmp_port=49781
            screen_dir="$out/virtio_gpu"
            rm -f "$out/virtio_gpu/vnc0.sock" "$out/virtio_gpu/vnc1.sock" "$out/virtio_gpu/vnc-resize.log"
            scenario_args+=(-device virtio-gpu-pci,max_outputs=2,id=gpu0,iommu_platform=on
                -vnc "unix:$out/virtio_gpu/vnc0.sock,id=vnc0,display=gpu0,head=0"
                -vnc "unix:$out/virtio_gpu/vnc1.sock,id=vnc1,display=gpu0,head=1"
                -qmp "tcp:127.0.0.1:$screen_qmp_port,server=on,wait=off"
                -fw_cfg "name=opt/myos/cases,string=virtio-gpu")
            boot virtio_gpu "${MYOS_VIRTIO_GPU_CPU:-max}"
            screen_qmp_port=""
            ;;
        # A virtio-gpu with a 3D side, its commands run by virglrenderer
        # on the host's OpenGL (the host's GPU, or Mesa's llvmpipe where
        # there is none), and the virgl case alone. The display is QEMU's
        # D-Bus one with OpenGL, peer to peer (no bus, no client):
        # `egl-headless` would do as well, but QEMU then crashes in the
        # host's Mesa as it ends (seen with Mesa 26.3, not with Ubuntu
        # 24.04's 25.2), and the scenario goes by QEMU's exit status.
        # QEMU's OpenGL displays want a DRM render node, the host's GPU's
        # or, with none, the kernel's vgem (`modprobe vgem`).
        virgl)
            # (Without a render node QEMU would only fail to start: not
            # booted, run_scenario says why.)
            has_render_node || return 0
            gl_options
            scenario_args+=(-device "$gl_device" "${gl_machine[@]}" -display "$gl_display"
                -fw_cfg "name=opt/myos/cases,string=virgl")
            boot virgl
            ;;
        tests_smp | panic_smp) boot "$1" max 4 ;;
        # Twice, the second time with the disk the first left: what the
        # first session put in /etc and /root is there after a restart.
        shell)
            boot shell max 2 shell tests/shell/session.txt
            echo "$status" >"$out/shell/first-status"
            boot shell_reboot max 2 shell tests/shell/session-reboot.txt "$out/shell/disk.img"
            ;;
        # `userland install debian` at MyOS's prompt, as the shell
        # scenario boots (the test disk's state partition over the root)
        # with an address from QEMU's DHCP server, against the host's
        # copy of an archive (`make_userland_archive`, served by `net-peer
        # --serve`, whose port is put into the session); then a second
        # boot, as "shell", on the disk the first left.
        userland)
            local served="$out/userland/archive" serve_pid port_file="$out/userland/serve.port"
            mkdir -p "$out/userland"
            rm -f "$port_file" "$out/userland/serve.log"
            zig-out/bin/net-peer --serve "$served" "$port_file" "$out/userland/serve.log" &
            serve_pid=$!
            local waited=0
            while [[ ! -s "$port_file" ]] && ((waited++ < 100)); do sleep 0.05; done
            # A list fetched from an address is taken only with its
            # SHA-256 given: the host's, of the files it serves.
            local good_sha wrong_sha
            good_sha=$(sha256sum "$served/good.list" | cut -d' ' -f1)
            wrong_sha=$(sha256sum "$served/wrong.list" | cut -d' ' -f1)
            # MyOS's own fetcher over TLS, where the host has openssl
            # (session-userland-https.txt): the three packages and their
            # list below pool/ as the archive has them, served with a
            # certificate for 10.0.2.2, and a second server with one for
            # another name; both certificates typed in as the test's CA
            # bundle, a line at a time.
            local https_lines=/dev/null https_pid="" other_pid="" https_port="" www="$out/userland/https"
            rm -rf "$www" "$www.other" "$out/userland/https-on"
            mkdir -p "$www/pool" "$www.other"
            cp "$served"/*.deb "$www/pool/"
            cp "$served/good.list" "$www/"
            # And a small set of firmware for `firmware fetch`, as
            # linux-firmware has it at a commit (make_firmware_set).
            make_firmware_set "$www/fw"
            if serve_tls "$www"; then
                https_pid=$tls_pid https_port=$tls_port
                if serve_tls "$www.other" "DNS:not-this-host.invalid"; then
                    other_pid=$tls_pid
                    sed 's|.*|echo & >> /tmp/tls-bundle.pem|' "$www/scenario-ca.crt" "$www.other/scenario-ca.crt" >"$www/bundle.lines"
                    sed 's|.*|echo & >> /tmp/tls-other.pem|' "$www.other/scenario-ca.crt" >"$www/other.lines"
                    firmware_tables "$www/fw" "$https_port" "$tls_port" >"$www/fw.lines"
                    sed -e '/^@BUNDLE@$/{' -e "r $www/bundle.lines" -e 'd' -e '}' -e '/^@OTHER@$/{' -e "r $www/other.lines" -e 'd' -e '}' -e '/^@FWTABLES@$/{' -e "r $www/fw.lines" -e 'd' -e '}' \
                        -e "s/@TLSPORT@/$https_port/g" -e "s/@TLSOTHER@/$tls_port/g" tests/shell/session-userland-https.txt >"$www/session.txt"
                    https_lines="$www/session.txt"
                    : >"$out/userland/https-on"
                fi
            fi
            [[ -f "$out/userland/https-on" ]] || echo "note: the host has no openssl that serves: the userland scenario's fetch over https by MyOS's own fetcher is left out"
            sed -e '/^#https$/{' -e "r $https_lines" -e 'd' -e '}' tests/shell/session-userland.txt |
                sed -e "s/@PORT@/$(tr -d '\n' <"$port_file")/g" -e "s/@GOOD_SHA@/$good_sha/g" -e "s/@WRONG_SHA@/$wrong_sha/g" >"$out/userland/session.txt"
            boot_served userland max 2 userland "$out/userland/session.txt"
            echo "$status" >"$out/userland/first-status"
            local pid
            for pid in $https_pid $other_pid; do
                kill "$pid" 2>/dev/null || true
                wait "$pid" 2>/dev/null || true
            done
            tls_pid="" tls_port=""
            boot_served userland_reboot max 2 userland_cut tests/shell/session-userland-reboot.txt "$out/userland/disk.img"
            # With a seed: its packages, made into .deb files again
            # (`make_seed_archive`), on an empty state volume of 2 GiB (as
            # the seed scenario's, larger), the image without a seed: installed by
            # Debian's own dpkg in the tree; then a boot into it.
            rm -rf "$out/userland/dpkg-status" "$out/userland/alone-status" "$out/userland_alone" "$out/userland/debian-status" "$out/userland/restart-status" "$out/userland_restart" "$out/userland/removed-status" "$out/userland/again" "$out/userland_dpkg" "$out/userland_debian" "$out/userland_removed" "$out/userland_again"
            if [[ -f "$served/seed.list" ]]; then
                mem=1G
                # (The limits are well under the 30 minutes CI gives a job: a
                # step that hangs then fails here, with its serial log, and is
                # not cut off without one. A release build under the emulator
                # takes two and a half minutes over both boots in CI, and
                # here 2 min 17 s more with the archive, 2026-12-09.)
                local MYOS_PROMPT_TIMEOUT="${MYOS_PROMPT_TIMEOUT:-420}"
                local timeout_s="${MYOS_USERLAND_TIMEOUT:-600}"
                # On the host's CPU where KVM can be used, as the apt scenario:
                # dpkg's work is minutes under the emulator (MYOS_USERLAND_CPU=max
                # asks for that all the same).
                local dpkg_cpu="${MYOS_USERLAND_CPU:-max}"
                [[ -z "${MYOS_USERLAND_CPU:-}" && -w /dev/kvm ]] && dpkg_cpu=host
                rm -f "$out/userland/state.img"
                zig-out/bin/mkgpt --size 2G "$out/userland/state.img" "state:$seed_first_block:$userland_last_block" >/dev/null
                zig-out/bin/mkfs-myfs --offset "$seed_myfs_offset" --length "$userland_myfs_length" --time "$(date +%s)" "$out/userland/state.img" >/dev/null
                local seed_sha
                seed_sha=$(sha256sum "$served/seed.list" | cut -d' ' -f1)
                sed -e "s/@PORT@/$(tr -d '\n' <"$port_file")/g" -e "s/@SEED_SHA@/$seed_sha/g" tests/shell/session-userland-dpkg.txt >"$out/userland/session-dpkg.txt"
                boot_served userland_dpkg "$dpkg_cpu" 2 userland_install "$out/userland/session-dpkg.txt" "$out/userland/state.img"
                echo "$status" >"$out/userland/dpkg-status"
                # Between it and the boot into Debian: the same disk with
                # `userland=none` (the installed disk's "MyOS alone"),
                # MyOS's own root over a tree the link names.
                boot_served userland_alone "$dpkg_cpu" 2 userland_alone tests/shell/session-userland-alone.txt "$out/userland/state.img"
                echo "$status" >"$out/userland/alone-status"
                # The fourth boot's session: with the archive
                # (`make_debian_archive` unpacked it), the lines that have
                # `apt` install from it, and in them, where the host
                # answers with TLS (`serve_tls`), the ones that fetch
                # so. It has `apt` configure some 190 packages more,
                # so its limits are twice the other boots'. Debian is
                # marked to be removed at its end (the lines of
                # session-userland-mark.txt at #mark), or with the
                # archive in a boot after it, which shows that what apt
                # installed is there after a restart.
                local apt_lines=/dev/null tls_lines=/dev/null root_lines=/dev/null wifi_lines=/dev/null debian_timeout="$timeout_s" debian_prompt="$MYOS_PROMPT_TIMEOUT"
                local debian_mark=tests/shell/session-userland-mark.txt names
                names=$(grep -v '^#' tools/archive/names.txt)
                rm -f "$out/userland/debian-archive" "$out/userland/debian-updates" "$out/userland/tls" "$out/userland/root-more" "$out/userland/wifi"
                if [[ -d "$served/debian" ]]; then
                    apt_lines=tests/shell/session-userland-apt.txt
                    # Debian's own `dpkg --root` into a tree on the volume
                    # always; into one on a tmpfs and through a bind only
                    # when asked for (MYOS_USERLAND_ROOT=all), as the two
                    # take a minute and a half of CI's emulated boot.
                    if [[ "${MYOS_USERLAND_ROOT:-volume}" == all ]]; then
                        root_lines=tests/shell/session-userland-root-more.txt
                        : >"$out/userland/root-more"
                    fi
                    debian_timeout=$((timeout_s * 2))
                    debian_prompt=$((MYOS_PROMPT_TIMEOUT * 2))
                    debian_mark=/dev/null
                    grep -c '\.deb$' tools/archive/packages.list >"$out/userland/debian-archive"
                    grep -c '\.deb$' tools/archive/updates.list >"$out/userland/debian-updates"
                    # Debian's wpa_supplicant on the virtual radio pair
                    # (session-userland-wifi.txt): the archive must have
                    # every package of the list, or the scenario fails.
                    local wpa_deb in_pool listed
                    wpa_deb=$(awk '$1 == "wpasupplicant" {print $5}' tools/archive/packages.list)
                    in_pool=$(find "$served/debian/pool" -name '*.deb' | wc -l)
                    listed=$(grep -c '\.deb$' tools/archive/packages.list)
                    rm -f "$out/userland/archive-short"
                    if [[ -z "$wpa_deb" || ! -f "$served/debian/$wpa_deb" ]] || ((in_pool < listed)); then
                        echo "$in_pool of $listed, wpasupplicant ${wpa_deb:-not listed}" >"$out/userland/archive-short"
                    fi
                    wifi_lines=tests/shell/session-userland-wifi.txt
                    : >"$out/userland/wifi"
                    if serve_tls "$served"; then
                        tls_lines=tests/shell/session-userland-tls.txt
                        echo "$tls_port" >"$out/userland/tls"
                    else
                        echo "note: the host has no openssl that serves: the userland scenario's fetch over TLS is left out"
                    fi
                fi
                sed -e '/^#debian-archive$/{' -e "r $apt_lines" -e 'd' -e '}' tests/shell/session-userland-debian.txt |
                    sed -e '/^#tls$/{' -e "r $tls_lines" -e 'd' -e '}' |
                    sed -e '/^#wifi$/{' -e "r $wifi_lines" -e 'd' -e '}' |
                    sed -e '/^#root-more$/{' -e "r $root_lines" -e 'd' -e '}' |
                    sed -e '/^#mark$/{' -e "r $debian_mark" -e 'd' -e '}' |
                    sed -e "s/@PORT@/$(tr -d '\n' <"$port_file")/g" -e "s/@TLSPORT@/$tls_port/g" \
                        -e "s/@NAMES@/$(tr '\n' ' ' <<<"$names" | sed 's/ *$//')/" >"$out/userland/session-debian.txt"
                # The network of this boot as QEMU's card saw it (a pcap of
                # every frame, `filter-dump`), for what went wrong with a
                # fetch: kept only when a check of this boot fails.
                # MYOS_USERLAND_PCAP_MAXLEN keeps only the first bytes of
                # each frame (QEMU's `maxlen`): CI keeps 54, the
                # Ethernet, IP and TCP headers without the payload, so
                # that the capture it uploads holds no part of Debian's
                # packages.
                local args_before=("${scenario_args[@]}") pcap_maxlen=""
                [[ -n "${MYOS_USERLAND_PCAP_MAXLEN:-}" ]] && pcap_maxlen=",maxlen=$MYOS_USERLAND_PCAP_MAXLEN"
                mkdir -p "$out/userland_debian"
                scenario_args+=(-object "filter-dump,id=userland-net,netdev=net0,file=$out/userland_debian/net.pcap$pcap_maxlen")
                # With its lines, the virtual radio pair for Debian's
                # wpa_supplicant (session-userland-wifi.txt).
                if [[ -f "$out/userland/wifi" ]]; then scenario_args+=(-fw_cfg "name=opt/myos/wifi,string=1"); fi
                MYOS_PROMPT_TIMEOUT="$debian_prompt" timeout_s="$debian_timeout" boot_served userland_debian "$dpkg_cpu" 2 userland_installed "$out/userland/session-debian.txt" "$out/userland/state.img"
                scenario_args=("${args_before[@]}")
                if [[ -n "$tls_pid" ]]; then
                    kill "$tls_pid" 2>/dev/null || true
                    wait "$tls_pid" 2>/dev/null || true
                fi
                echo "$status" >"$out/userland/debian-status"
                # With the archive, the boot after it: the same disk,
                # what apt installed there after the restart, a removal
                # with apt, and Debian marked to be removed.
                if [[ -d "$served/debian" ]]; then
                    sed -e '/^#mark$/{' -e 'r tests/shell/session-userland-mark.txt' -e 'd' -e '}' tests/shell/session-userland-restart.txt >"$out/userland/session-restart.txt"
                    boot_served userland_restart "$dpkg_cpu" 2 userland_installed "$out/userland/session-restart.txt" "$out/userland/state.img"
                    echo "$status" >"$out/userland/restart-status"
                fi
                # The fifth: on the disk the fourth left, where Debian
                # was marked to be removed: MyOS's own root, the tree
                # deleted before the prompt, and an install anew. With
                # KVM that install is the whole of Debian again, and a
                # sixth boot goes into it; under the emulator, where it
                # is minutes, it is the three tiny packages (which shows
                # that a new tree is begun), and there is no sixth
                # (MYOS_USERLAND_AGAIN=full or =tiny asks for either).
                local again="${MYOS_USERLAND_AGAIN:-}"
                if [[ -z "$again" ]]; then
                    again=tiny
                    [[ "$dpkg_cpu" == host ]] && again=full
                fi
                echo "$again" >"$out/userland/again"
                local again_list=good.list
                [[ "$again" == full ]] && again_list=seed.list
                sed -e "s/@PORT@/$(tr -d '\n' <"$port_file")/g" -e "s/@LIST@/$again_list/g" -e "s/@LIST_SHA@/$(sha256sum "$served/$again_list" | cut -d' ' -f1)/g" \
                    tests/shell/session-userland-removed.txt >"$out/userland/session-removed.txt"
                boot_served userland_removed "$dpkg_cpu" 2 userland_install "$out/userland/session-removed.txt" "$out/userland/state.img"
                if [[ "$again" == full ]]; then
                    echo "$status" >"$out/userland/removed-status"
                    boot_served userland_again "$dpkg_cpu" 2 userland_installed tests/shell/session-userland-again.txt "$out/userland/state.img"
                fi
            fi
            kill "$serve_pid" 2>/dev/null || true
            wait "$serve_pid" 2>/dev/null || true
            ;;
        # Twice, the second time with the disk the first left.
        persist)
            boot persist max 1 persist_write
            echo "$status" >"$out/persist/first-status"
            # The myfs volume as the first boot left it, before the second
            # mounts it (and frees what a crash left on its orphan list).
            if fsck_myfs "$out/persist/disk.img" "$out/persist/fsck-first.txt"; then
                echo ok >"$out/persist/fsck-first"
            else
                echo bad >"$out/persist/fsck-first"
            fi
            boot persist_reboot max 1 persist_read "" "$out/persist/disk.img"
            ;;
        install) boot_install ;;
        # No IOMMU, and a USB controller besides: the controller and the
        # network card are left without drivers, and the boot log says
        # to turn the IOMMU on in the firmware.
        poweroff)
            iommu_device=()
            scenario_args+=(-device qemu-xhci -device usb-kbd)
            boot poweroff
            ;;
        image)
            boot image max 1 image_first
            echo "$status" >"$out/image/first-status"
            boot image_reboot max 1 image_second "" "$out/image/disk.img"
            ;;
        *) boot "$1" ;;
    esac
}

# The scenarios that boot, do one thing and end (a panic, a fault): they
# measure no time, so they may share the host's CPUs with each other.
# The suites and the shell session are booted one at a time: their cases
# time things, and a busy host would show in them.
is_short() {
    case "$1" in
        tests | tests_fxsave | tests_smp | tests_kvm | hpet_off | e1000e | e1000e_amd | shell | seed | userland | modetest | desktop | desktop_virtio | desktop_virgl | desktop_niri | apt | debian | install) return 1 ;;
        *) return 0 ;;
    esac
}

# Boot the short scenarios among "$@" at once, as many at a time as the
# host has CPUs, each leaving its QEMU exit status in a file next to its
# log; `run_scenario` then checks what it finds there instead of booting.
boot_short_scenarios() {
    local s running=0 max
    max=$(nproc 2>/dev/null || echo 2)
    for s in "$@"; do
        is_short "$s" || continue
        mkdir -p "$out/$s"
        rm -f "$out/$s/status"
        (
            boot_scenario "$s"
            echo "$status" >"$out/$s/status"
        ) &
        if ((++running >= max)); then
            wait -n || true
            running=$((running - 1))
        fi
    done
    wait || true
}

run_scenario() {
    scenario="$1"
    echo "=== QEMU scenario: $scenario"
    if [[ ("$scenario" == virgl || "$scenario" == desktop_virgl || "$scenario" == desktop_niri) ]] && ! has_render_node; then
        fail "no DRM render node (/dev/dri/renderD*) that this user can open: QEMU's OpenGL display needs one; on a machine with no GPU, 'modprobe vgem' gives one"
        return
    fi
    if [[ "$scenario" == tests_kvm && ! -w /dev/kvm ]]; then
        skip "/dev/kvm cannot be used here"
        return
    fi
    # The image with the seed is made only where there is a seed
    # (scripts/fetch-seed.sh, or MYOS_SEED): skipped without one, unless
    # MYOS_SEED_REQUIRED=1 says it must be there.
    if [[ ("$scenario" == seed || "$scenario" == apt || "$scenario" == modetest || "$scenario" == desktop || "$scenario" == desktop_virtio || "$scenario" == desktop_virgl || "$scenario" == desktop_niri) && ! -f "$out/os-seed.iso" ]]; then
        if [[ "${MYOS_SEED_REQUIRED:-}" == 1 ]]; then
            fail "there is no image with the seed ($out/os-seed.iso): run scripts/fetch-seed.sh before packaging"
        else
            skip "no seed (scripts/fetch-seed.sh fetches it; MYOS_SEED names a stand-in)"
        fi
        return
    fi
    if [[ "$scenario" == userland ]] && ! { make_userland_archive "$out/userland/archive" && make_apt_archive "$out/userland/archive"; }; then
        skip "the host lacks ar, tar, xz, zstd or gzip to make the packages with"
        return
    fi
    # The boots that install with Debian's own dpkg need the seed, as
    # the seed scenario does: left out without one, saying so, unless
    # MYOS_SEED_REQUIRED=1 says it must be there. Under UEFI they are
    # left out: the firmware has no part in them once the kernel runs,
    # they are minutes under the emulator, and the BIOS run has them.
    if [[ "$scenario" == userland ]] && ((uefi)); then
        echo "note: under UEFI the userland scenario's boots that install with Debian's dpkg are left out (the BIOS run has them)"
    elif [[ "$scenario" == userland && "${OPTIMIZE:-}" == Debug && ! -w /dev/kvm ]]; then
        # Under the emulator a Debug build takes 25 minutes over them (CI,
        # 2026-12-09; its job has 30), a release build a few: CI names
        # the build in OPTIMIZE and enables KVM for its Debug run, which
        # has them on the runner's own CPU; this is that run on a runner
        # without KVM. The release runs have them under the emulator
        # (MYOS_USERLAND_CPU=max there).
        echo "note: a Debug build without KVM: the userland scenario's boots that install with Debian's dpkg are left out (the release runs have them)"
    elif [[ "$scenario" == userland ]] && ! make_seed_archive "$out/userland/archive"; then
        if [[ "${MYOS_SEED_REQUIRED:-}" == 1 ]]; then
            fail "the seed's packages could not be made into .deb files (scripts/fetch-seed.sh fetches the seed): $(tail -1 "$out/userland/archive.seed-debs.log" 2>/dev/null)"
            return
        fi
        echo "note: no seed: the userland scenario's boots that install with Debian's dpkg are left out"
    fi
    # Where those boots run: the archive, for `apt` in the boot into the
    # installed Debian. Without it that part is left out, saying so;
    # with MYOS_SEED_REQUIRED=1 that is a failure, as the seed's absence
    # is, once an archive is pinned (tools/archive/archive.sha256 says
    # "none" until the "Seed" workflow has made the first).
    # MYOS_USERLAND_APT=0 leaves that part out on purpose, saying so, and
    # is no failure: CI runs it in one build's job alone (ReleaseSafe).
    if [[ "$scenario" == userland && -f "$out/userland/archive/seed.list" && "${MYOS_USERLAND_APT:-1}" == 0 ]]; then
        echo "note: MYOS_USERLAND_APT=0: what the userland scenario's apt installs from the archive of Debian's own packages is left out (CI runs it in the ReleaseSafe build's userland job)"
    elif [[ "$scenario" == userland && -f "$out/userland/archive/seed.list" ]] && ! make_debian_archive "$out/userland/archive"; then
        local pinned
        pinned="$(grep -v '^#' tools/archive/archive.sha256 | awk 'NF{print $1; exit}')"
        if [[ "${MYOS_SEED_REQUIRED:-}" == 1 && -n "$pinned" && "$pinned" != none ]]; then
            fail "there is no archive of Debian's packages for apt (zig-out/archive/archive.tar: scripts/fetch-seed.sh archive fetches it)"
            return
        fi
        echo "note: no archive of Debian's own packages (scripts/fetch-seed.sh archive fetches one once it is pinned; MYOS_ARCHIVE names one): what the userland scenario's apt installs from it is left out"
    fi
    # The list the image carries (app/userlands/debian.list), held
    # against Debian's own index in that archive, whose signature
    # tools/archive/make.sh checked and whose archive is pinned: every
    # one of its packages in the index at its version, with the index's
    # path, size and SHA-256.
    local signed_index="$out/userland/archive/debian/dists/trixie/main/binary-amd64/Packages.xz"
    if [[ "$scenario" == userland && "${MYOS_USERLAND_APT:-1}" != 0 && -f "$signed_index" ]]; then
        if ! zig-out/bin/userland-list --check app/userlands/debian.list "$signed_index" >"$out/userland/list-check.txt" 2>&1; then
            fail "app/userlands/debian.list is not what Debian's signed index has: $(tr '\n' ' ' <"$out/userland/list-check.txt")"
            return
        fi
        sed 's/^/note: /' "$out/userland/list-check.txt"
    fi
    # The modetest and desktop scenarios: Debian's packages come from the
    # archive, as the userland scenario's apt has them, and are left out
    # the same ways: under UEFI (the BIOS run has them), on purpose
    # (MYOS_USERLAND_APT=0), and without an archive, which with
    # MYOS_SEED_REQUIRED=1 is a failure once one is pinned.
    if [[ "$scenario" == modetest || "$scenario" == desktop || "$scenario" == desktop_virtio || "$scenario" == desktop_virgl || "$scenario" == desktop_niri ]]; then
        if ((uefi)); then
            skip "under UEFI (the BIOS run has it)"
            return
        fi
        if [[ "${MYOS_USERLAND_APT:-1}" == 0 ]]; then
            skip "MYOS_USERLAND_APT=0: Debian's packages from the archive are left out (CI runs it in the ReleaseSafe build's jobs)"
            return
        fi
        mkdir -p "$out/$scenario"
        rm -rf "$out/$scenario/archive"
        mkdir -p "$out/$scenario/archive"
        if ! make_debian_archive "$out/$scenario/archive"; then
            local pinned
            pinned="$(grep -v '^#' tools/archive/archive.sha256 | awk 'NF{print $1; exit}')"
            if [[ "${MYOS_SEED_REQUIRED:-}" == 1 && -n "$pinned" && "$pinned" != none ]]; then
                fail "there is no archive of Debian's packages for apt (zig-out/archive/archive.tar: scripts/fetch-seed.sh archive fetches it)"
            else
                skip "no archive of Debian's own packages (scripts/fetch-seed.sh archive fetches one once it is pinned; MYOS_ARCHIVE names one)"
            fi
            return
        fi
        if [[ "$scenario" == modetest && ! -f src/assets/font.psf ]]; then
            fail "there is no console font to read the panic's text with (src/assets/font.psf: scripts/fetch-font.sh)"
            return
        fi
        # niri, built from its pinned source (tools/niri/build.sh; CI
        # keeps it in a cache): a failure in CI or with
        # MYOS_NIRI_REQUIRED=1 without it, else a skip.
        if [[ "$scenario" == desktop_niri ]]; then
            niri_binary="${MYOS_NIRI:-zig-out/niri/niri}"
            if [[ ! -x "$niri_binary" ]]; then
                if [[ "${MYOS_NIRI_REQUIRED:-}" == 1 || (-z "${MYOS_NIRI_REQUIRED:-}" && "${CI:-}" == true) ]]; then
                    fail "there is no niri ($niri_binary: tools/niri/build.sh zig-out/niri builds it)"
                else
                    skip "no niri (tools/niri/build.sh zig-out/niri builds it; MYOS_NIRI names one)"
                fi
                return
            fi
        fi
    fi
    if [[ "$scenario" == install && ! -f "$out/os-install.iso" ]]; then
        fail "there is no image to install from ($out/os-install.iso): run scripts/build.sh --package-test"
        return
    fi
    if [[ -f "$out/$scenario/status" ]]; then
        # Booted already (`boot_short_scenarios`).
        status=$(<"$out/$scenario/status")
        log="$out/$scenario/serial-clean.log"
        rm -f "$out/$scenario/status"
    else
        boot_scenario "$scenario"
    fi
    local before=${#failures[@]}

    # The kernel does not run on a CPU that is affected by Meltdown. That
    # is its decision about the host, not a failure of the kernel.
    if [[ "$scenario" == tests_kvm ]] && grep -q 'affected by Meltdown, and MyOS has no page-table isolation' "$log"; then
        skip "the kernel refuses this host's CPU (Meltdown)"
        return
    fi

    case "$scenario" in
        tests | tests_fxsave | tests_smp | tests_kvm | hpet_off)
            expect_status 1
            if [[ "$scenario" == tests_fxsave ]]; then
                expect_line 'extended state: FXSAVE, 512 bytes \(no XSAVE; AVX off\)$'
                expect_line "APIC timer: count "
            elif [[ "$scenario" == tests_kvm ]]; then
                expect_line 'extended state: (XSAVE|FXSAVE), [0-9]+ bytes' # whatever the host has
                expect_line "APIC timer: tsc_deadline " # KVM's local APIC has it, and the host's TSC is invariant
            elif [[ "$scenario" == hpet_off ]]; then
                # The suite on a machine without an HPET: the clocks go
                # without it, and every case passes as on one with.
                expect_line '^info\(hpet\): no HPET; the clocks go without it$'
            else
                expect_line 'extended state: XSAVE, 832 bytes, AVX on, AVX-512 not supported$' # QEMU's emulated CPU has no AVX-512
            fi
            if [[ "$scenario" == tests_smp || "$scenario" == tests_kvm ]]; then
                expect_line 'info\(smp\): 4 of 4 CPUs online$'
            else
                expect_line 'info\(smp\): 1 of 1 CPUs online$'
            fi
            expect_line '^MyOS [^ ]+ booting$' # the banner names the version ("dev" unless -Dversion)
            # The card's driver, a process the kernel starts behind the
            # IOMMU, and started again after the case that kills it.
            expect_line '^info\(drivers\): virtio_net started for 0000:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7] \(process [0-9]+\)$'
            expect_line '^virtio_net: ([0-9a-f]{2}:){5}[0-9a-f]{2}, link up$'
            expect_line '^info\(pcinet\): virtio_net0: driver attached, ([0-9a-f]{2}:){5}[0-9a-f]{2}$'
            if [[ "$scenario" != tests_fxsave && -z "$cases_filter" ]]; then
                expect_line '^info\(drivers\): virtio_net started again for 0000:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7] \(process [0-9]+, start 2\)$'
            fi
            expect_line '^MYOS_TEST_PASS$'
            expect_line '^MYOS_TEST_SUMMARY passed=[1-9][0-9]* failed=0$'
            if grep -q '^\[FAIL\]' "$log"; then fail "failing test cases: $(grep '^\[FAIL\]' "$log" | tr '\n' ' ')"; fi
            # The deepest kernel stack use of the run is reported and under the warning level.
            expect_line '^MYOS_STACK_PEAK bytes=[1-9][0-9]* of=16384 limit=13312$'
            expect_line '^\[PASS\] kernel stack usage below the warning level$'
            [[ "$scenario" == tests_kvm ]] && note_stack_peak
            # And what it would have been had the allocation at the deepest
            # point been one that needs a new slab or grows the heap (the
            # case that measures the two is in every whole run, so not in
            # `tests_fxsave`, a part of the suite).
            if [[ "$scenario" != tests_fxsave && -z "$cases_filter" ]]; then
                expect_line '^MYOS_ALLOC_DEPTH ordinary=[1-9][0-9]* growing=[1-9][0-9]* large=[1-9][0-9]* large_growing=[1-9][0-9]*$'
                expect_line '^MYOS_STACK_PEAK_GROWING bytes=[1-9][0-9]* of=16384 limit=13312$'
                expect_line '^\[PASS\] kernel stack usage below the warning level had the deepest allocation grown the heap$'
            fi
            if grep -q 'of its kernel stack' "$log"; then fail "a thread came close to filling its kernel stack: $(grep 'of its kernel stack' "$log" | tr '\n' ' ')"; fi
            [[ "$scenario" == tests_fxsave || -n "$cases_filter" ]] || expect_case_output
            ;;
        e1000e | e1000e_amd)
            # The network cases through the real card's driver, a process
            # the kernel starts from the initrd for the card, which logs
            # through the driver interface under its name; killed in the
            # middle of a transfer, it is started again. Behind the IOMMU
            # the scenario names.
            expect_status 1
            expect_iommu
            expect_line '^info\(iommu\): translation on: '
            expect_line '^info\(drivers\): e1000e started for 0000:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7] \(process [0-9]+\)$'
            expect_line '^e1000e: ([0-9a-f]{2}:){5}[0-9a-f]{2}, link up$'
            expect_line '^info\(pcinet\): e1000e0: driver attached, ([0-9a-f]{2}:){5}[0-9a-f]{2}$'
            expect_line '^info\(drivers\): e1000e started again for 0000:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7] \(process [0-9]+, start 2\)$'
            if grep -q 'info(driver_load)' "$log"; then fail "a driver was loaded into the kernel"; fi
            expect_line '^MYOS_TEST_PASS$'
            expect_line '^MYOS_TEST_SUMMARY passed=[0-9]+ failed=0$'
            if grep -q '^\[FAIL\]' "$log"; then fail "failing test cases: $(grep '^\[FAIL\]' "$log" | tr '\n' ' ')"; fi
            ;;
        input)
            # The input cases: the devices found, their events read.
            expect_status 1
            expect_line '^info\(input\): event[0-9]+: QEMU Virtio Keyboard$'
            expect_line '^info\(input\): event[0-9]+: QEMU Virtio Tablet$'
            expect_line '^info\(input\): event[0-9]+: ImPS/2 Generic Wheel Mouse$'
            expect_line '^info\(input\): event[0-9]+: AT Translated Set 2 keyboard$'
            # Each virtio device's driver a process, the keyboard's killed
            # and started again before the keys are typed.
            expect_line '^info\(drivers\): virtio_input started for 0000:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7] \(process [0-9]+\)$'
            expect_line '^info\(drivers\): virtio_input started again for 0000:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7] \(process [0-9]+, start 2\)$'
            expect_line "^  virtio keyboard's driver killed and started again \\(start 2\\)\$"
            if grep -q '^info(driver_load)' "$log"; then fail "a driver was loaded into the kernel"; fi
            expect_line '^MYOS_INPUT_INJECT$'
            expect_line '^evdev: QEMU Virtio Tablet: type 3 code 0 value 100$'
            expect_line '^MYOS_INPUT_SEEN$'
            expect_line '^evdev: latency of the PS/2 keyboard: 40 events, '
            expect_line '^evdev: latency of the virtio keyboard: 40 events, '
            expect_line '^MYOS_TEST_PASS$'
            expect_line '^MYOS_TEST_SUMMARY passed=2 failed=0$'
            if grep -q '^\[FAIL\]' "$log"; then fail "failing test cases: $(grep '^\[FAIL\]' "$log" | tr '\n' ' ')"; fi
            ;;
        userdriver | userdriver_amd)
            # The units found, the device offered, translation turned on
            # with the first claim, the two faults the driver provokes,
            # the device taken back after the killed driver and after the
            # last.
            expect_status 1
            expect_iommu
            expect_line '^info\(pcidev\): 0000:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7] \(1234:11e8\) can be handed to a process$'
            expect_line '^info\(iommu\): translation on: '
            if [[ "$scenario" == *_amd ]]; then
                # QEMU's amd-iommu (11.1) tells neither the address nor
                # the kind of a fault (hw/i386/amd_iommu.c:
                # amdvi_encode_event writes the address with a shift by
                # 64, amdvi_page_fault puts the access in the wrong
                # flags): a page fault of the edu device's for each
                # DMA, a write's (reason 0x200a) and a read's (0x2009).
                expect_line '^warning\(iommu\): DMA fault: [0-9a-f]{2}:[0-9a-f]{2}\.[0-7] [a-z]+ 0x[0-9a-f]+: reason 0x200a$'
                expect_line '^warning\(iommu\): DMA fault: [0-9a-f]{2}:[0-9a-f]{2}\.[0-7] [a-z]+ 0x[0-9a-f]+: reason 0x2009$'
            else
                expect_line '^warning\(iommu\): DMA fault: [0-9a-f]{2}:[0-9a-f]{2}\.[0-7] writing 0x'
                expect_line '^warning\(iommu\): DMA fault: [0-9a-f]{2}:[0-9a-f]{2}\.[0-7] reading 0xf000000: '
            fi
            # The node its driver serves, made once, and served again by the
            # next driver after a kill.
            expect_line '^info\(pcnode\): /dev/edunode: a node of 0000:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7], served by its driver$'
            expect_line '^info\(pcnode\): /dev/edunode: driver attached again$'
            # The DRM node its driver serves, made once, and served again by
            # the next driver after a kill.
            expect_line '^info\(drm\): /dev/dri/renderD1[2-3][0-9]: a DRM node of 0000:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7] \(edu\), served by its driver$'
            expect_line '^info\(drm\): /dev/dri/renderD1[2-3][0-9]: driver attached again$'
            expect_line '^info\(pcidev\): 0000:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7] taken back$'
            # The radio of a process: attached three times, the station on it.
            # A second display device, its driver run by hand: refused
            # while the firmware's card is open, then given its display.
            expect_line '^warning\(pcgpu\): a driver attached a display while the firmware'"'"'s card is open: refused$'
            expect_line '^info\(pcgpu\): 0000:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]: a display of a driver run by hand$'
            expect_line '^info\(pcgpu\): the display'"'"'s driver is gone and nothing holds its card: DRM'"'"'s card is the firmware'"'"'s again$'
            expect_line '^info\(pcradio\): 0000:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]: radio driver attached, 02:00:00:00:02:00, wiphy [0-9]+$'
            expect_line '^MYOS_TEST_PASS$'
            expect_line '^MYOS_TEST_SUMMARY passed=8 failed=0$'
            if grep -q '^\[FAIL\]' "$log"; then fail "failing test cases: $(grep '^\[FAIL\]' "$log" | tr '\n' ' ')"; fi
            if grep -q '  skipped: no edu device' "$log"; then fail "the edu device was not offered"; fi
            if grep -q '  skipped: no second display device' "$log"; then fail "the second display device was not offered"; fi
            expect_line '^MYOS_STACK_PEAK bytes=[1-9][0-9]* of=16384 limit=13312$'
            ;;
        nvme_proc)
            # The second controller offered, its driver started and
            # serving it as nvme1n1; its
            # cases; the myfs volume on it, written while the driver was
            # killed, checked by fsck-myfs.
            expect_status 1
            expect_iommu
            expect_line '^info\(pcblock\): nvme1n1: driver attached, '
            expect_line '^info\(pcidev\): 0000:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7] \(1b36:0010\) can be handed to a process$'
            expect_line '^MYOS_NVME_PUMP_MAX_NS [0-9]+$'
            expect_line '^  [0-9]+ files written while the driver was killed 10 times$'
            expect_line '^MYOS_TEST_PASS$'
            expect_line '^MYOS_TEST_SUMMARY passed=12 failed=0$'
            if grep -q '^\[FAIL\]' "$log"; then fail "failing test cases: $(grep '^\[FAIL\]' "$log" | tr '\n' ' ')"; fi
            if grep -q '  skipped: no NVMe disk whose driver is a process' "$log"; then fail "the second NVMe controller had no driver process"; fi
            expect_line '^MYOS_STACK_PEAK bytes=[1-9][0-9]* of=16384 limit=13312$'
            if ! fsck_myfs "$out/nvme_proc/second.img" "$out/nvme_proc/fsck-second.txt"; then
                fail "fsck-myfs finds the second disk's volume wrong: $(head -5 "$out/nvme_proc/fsck-second.txt" | tr '\n' ' ')"
            fi
            ;;
        virtio_gpu)
            # The virtio-gpu case alone: the card, its two outputs, the
            # host turning on the second and resizing the first, its
            # driver killed and the display made again by the next.
            expect_status 1
            expect_line '^virtio_gpu: 2 output\(s\), EDID yes, 3D no$'
            expect_line '^info\(drivers\): virtio_gpu started for 0000:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7] \(process [0-9]+\)$'
            expect_line '^info\(drivers\): virtio_gpu started again for 0000:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7] \(process [0-9]+, start 2\)$'
            expect_line '^info\(pcgpu\): the display made again: [1-9][0-9]* resource\(s\), the outputs'"'"' scanouts set$'
            expect_line '^MYOS_VIRTIO_GPU_RESIZE$'
            expect_line '^MYOS_VIRTIO_GPU_RESIZED$'
            expect_line '^MYOS_VIRTIO_GPU_SHOWN$'
            expect_line '^MYOS_VIRTIO_GPU_DUMPED$'
            # What each output showed, as the device has it: the
            # pictures /test/drm_virtio drew last, at the sizes the host
            # asked for.
            local shot name k w h
            for shot in head0:3:1024:768 head1:5:800:600; do
                IFS=: read -r name k w h <<<"$shot"
                if [[ ! -s "$out/virtio_gpu/$name.ppm" ]]; then
                    fail "no picture of $name (QMP screendump)"
                elif ! zig-out/bin/screen-check drm "$out/virtio_gpu/$name.ppm" "$k" "$w" "$h" >"$out/virtio_gpu/$name.txt"; then
                    fail "$name: $(cat "$out/virtio_gpu/$name.txt")"
                fi
            done
            expect_line '^MYOS_TEST_PASS$'
            expect_line '^MYOS_TEST_SUMMARY passed=1 failed=0$'
            if grep -q '^\[FAIL\]' "$log"; then fail "failing test cases: $(grep '^\[FAIL\]' "$log" | tr '\n' ' ')"; fi
            ;;
        virgl)
            # The virgl case alone: the card with its 3D side, and the
            # program's commands drawn by the host's renderer.
            expect_status 1
            expect_line '^virtio_gpu: 1 output\(s\), EDID yes, 3D yes$'
            if grep -q 'skipped: no virtio-gpu with a 3D side' "$log"; then fail "the virgl case did not find the 3D side"; fi
            expect_line '^MYOS_TEST_PASS$'
            expect_line '^MYOS_TEST_SUMMARY passed=1 failed=0$'
            if grep -q '^\[FAIL\]' "$log"; then fail "failing test cases: $(grep '^\[FAIL\]' "$log" | tr '\n' ' ')"; fi
            ;;
        usb)
            # The usb case alone: the controller's driver, a process, the
            # devices, and the host's keys and pointer events getting
            # through (the tablet's report as the driver's line); the
            # driver killed and started again, binding the same devices.
            expect_status 1
            expect_line '^info\(drivers\): xhci started for 0000:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7] \(process [0-9]+\)$'
            expect_line '^xhci: [0-9]+ ports, [0-9]+ slots$'
            expect_line '^xhci: 3 device\(s\) bound$'
            expect_line '^xhci: slot [0-9]+: a report of [0-9]+ bytes from a HID device that is no keyboard or mouse$'
            expect_line '^info\(drivers\): xhci started again for 0000:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7] \(process [0-9]+, start 2\)$'
            expect_line '^  xHCI.s driver killed and started again \(start 2\)$'
            expect_line '^evdev: latency of the USB keyboard: 40 events, '
            if grep -q '^info(xhci)' "$log"; then fail "an xHCI driver in the kernel"; fi
            expect_line '^MYOS_USB_KEYS$'
            expect_line '^MYOS_TEST_PASS$'
            expect_line '^MYOS_TEST_SUMMARY passed=1 failed=0$'
            if grep -q '^\[FAIL\]' "$log"; then fail "failing test cases: $(grep '^\[FAIL\]' "$log" | tr '\n' ' ')"; fi
            expect_line '^MYOS_STACK_PEAK bytes=[1-9][0-9]* of=16384 limit=13312$'
            expect_line '^\[PASS\] kernel stack usage below the warning level$'
            if grep -q 'of its kernel stack' "$log"; then fail "a thread came close to filling its kernel stack: $(grep 'of its kernel stack' "$log" | tr '\n' ' ')"; fi
            ;;
        modetest)
            # The end is the panic the session forced, held until the
            # host had its picture.
            expect_status 3
            expect_line '^MYOS_SEED_HELD before=1$'
            expect_line "^seed: Debian's tree is unpacked: "
            expect_line '^modetest-update=0$'
            expect_line '^modetest-install=0$'
            # libdrm's drmGetDevices2 finds the card by /sys, on the
            # platform bus, named as Linux names simpledrm's device.
            expect_line '^--- Devices reported 1 ---$'
            expect_line '^\|   \+-> nodes\[0\] /dev/dri/card0$'
            expect_line '^\+-> bustype 0002$'
            expect_line $'^\\|       \\+-> fullname\tsimple-framebuffer$'
            expect_line '^--- Retrieving device info, for node /dev/dri/card0 ---$'
            expect_line '^drmdevice=0$'
            # Debian's udevd with no systemd: started, every device's
            # `add` event asked for through its `uevent` file and handled
            # by the workers it forks, the queue emptied.
            expect_line '^udevd=0$'
            expect_line '^trigger-subsystems=0$'
            expect_line '^trigger-devices=0$'
            expect_line '^settle=0$'
            # The rules' properties, which libinput takes: the virtio and
            # USB keyboards, the USB mouse.
            expect_line '^/dev/input/event[0-9]+: ID_INPUT=1 .*ID_INPUT_KEYBOARD=1 '
            expect_line '^/dev/input/event[0-9]+: ID_INPUT=1 .*ID_INPUT_MOUSE=1 '
            # udev's own look at the card: systemd's walk of its path in
            # /sys, each part opened as a name only (O_PATH) and a link
            # not followed, and what its rules added.
            expect_line '^P: /devices/platform/simple-framebuffer\.0/drm/card0$'
            expect_line '^E: DEVNAME=/dev/dri/card0$'
            expect_line '^E: SUBSYSTEM=drm$'
            expect_line '^E: ID_PATH=platform-simple-framebuffer\.0$'
            expect_line '^udevadm=0$'
            # The triggered card: the kernel's event and udev's after it,
            # seen by `udevadm monitor`; the monitor for drm alone got
            # nothing else.
            expect_line '^KERNEL add +/devices/platform/simple-framebuffer\.0/drm/card0 \(drm\)$'
            expect_line '^UDEV +add +/devices/platform/simple-framebuffer\.0/drm/card0 \(drm\)$'
            expect_line '^drm-monitor=[1-9][0-9]* others=0$'
            # modetest lists what the device has, then sets the mode.
            expect_line '^Encoders:$'
            expect_line $'^34\t0\tnone\t0x00000001\t0x00000001$'
            expect_line '^Connectors:$'
            expect_line $'^35\t0\tconnected\tUnknown-1 +\t338x211\t\t1\t34$'
            expect_line $'^  #0 1280x800 60\\.00 1280 1280 1280 1280 800 800 800 800 61440 flags: ; type: preferred, driver$'
            expect_line '^CRTCs:$'
            expect_line '^Planes:$'
            expect_line '^modetest-list=0$'
            expect_line '^setting mode [0-9]+x[0-9]+-60\.00Hz on connectors 35, crtc 33$'
            expect_line '^modetest-set=0$'
            expect_line '^freq: '
            expect_line '^modetest-flip=0$'
            expect_line '^PANIC: forced while DRM shows a picture: 1 DRM files open$'
            expect_line '^MYOS_HALT_HELD$'
            # The pictures, held to libdrm's patterns for their size.
            local shot
            for shot in smpte:smpte flipping:flipping before-panic:smpte; do
                if [[ ! -f "$out/modetest/${shot%%:*}.ppm" ]]; then
                    fail "no picture of the screen: ${shot%%:*}"
                elif ! zig-out/bin/screen-check "${shot##*:}" "$out/modetest/${shot%%:*}.ppm" >"$out/modetest/${shot%%:*}.txt"; then
                    fail "the screen is not modetest's pattern: $(cat "$out/modetest/${shot%%:*}.txt")"
                else
                    sed 's/^/note: /' "$out/modetest/${shot%%:*}.txt"
                fi
            done
            if [[ ! -f "$out/modetest/panic.ppm" ]]; then
                fail "no picture of the screen after the panic"
            elif ! zig-out/bin/screen-check panic "$out/modetest/panic.ppm" src/assets/font.psf >"$out/modetest/panic.txt"; then
                fail "the panic is not drawn over the pattern in the console's cells: $(head -1 "$out/modetest/panic.txt")"
            else
                # The panic's report scrolls over the screen: what is
                # left on it is the report's last lines, each as the
                # serial log has it after the panic began (the picture's
                # cells, '.', and the blanks right of a row's text left
                # out).
                local report rows=0 missing=""
                report="$(sed -n '/^PANIC: forced while DRM shows a picture/,$p' "$log" | sed 's/[ \r]*$//')"
                while IFS= read -r row; do
                    row="$(sed -e 's/^screen-check: row [0-9]*: //' -e 's/[ .]*$//' <<<"$row")"
                    [[ -n "$row" ]] || continue
                    rows=$((rows + 1))
                    grep -qxF -- "$row" <<<"$report" || missing="$row"
                done < <(grep '^screen-check: row ' "$out/modetest/panic.txt")
                if ((rows < 10)); then
                    fail "the panic's report is not on the screen: $rows rows of text"
                elif [[ -n "$missing" ]]; then
                    fail "a row on the screen is not a line of the panic's report: $missing"
                else
                    echo "note: $(head -1 "$out/modetest/panic.txt"), $rows rows of the panic's report"
                fi
            fi
            ;;
        desktop)
            expect_status 1
            expect_line '^MYOS_SEED_HELD before=1$'
            expect_line "^seed: Debian's tree is unpacked: "
            expect_line '^desktop-update=0$'
            expect_line '^desktop-install=0$'
            expect_mesa vulkan
            expect_line '^shm=1777$'
            expect_line '^udevd=0$'
            expect_line '^settle=0$'
            # evtest, unmodified, on each device the host injected into:
            # a key to the virtio keyboard (QMP addressed it to the
            # display it is bound to), Right Ctrl to the USB keyboard (to
            # none: a key with no character, as the USB keyboard types
            # into the console's terminal too), a move to the USB mouse;
            # each device had what was meant for it and nothing else.
            expect_line '^devices vk=event[0-9]+ uk=event[0-9]+ um=event[0-9]+$'
            expect_line '^evtest event[0-9]+ Input device name: "QEMU Virtio Keyboard": KEY_A=1 KEY_A=0 $'
            expect_line '^evtest event[0-9]+ Input device name: "QEMU QEMU USB Keyboard": KEY_RIGHTCTRL=1 KEY_RIGHTCTRL=0 $'
            expect_line '^evtest event[0-9]+ Input device name: "QEMU QEMU USB Mouse": REL_X=5 $'
            # A person made as Debian makes one, their password's hash
            # yescrypt with Debian's cost, the profiles loaded again for
            # their home; the seat without a virtual terminal, user 0's.
            expect_line '^useradd=0$'
            expect_line '^chpasswd=0 \$y\$j9T\$$'
            expect_line '^profiles=0$'
            expect_line '^seatd=0$'
            # The person logged in on the console: their session, their
            # runtime directory theirs alone, full at a tenth of the
            # memory, /run/user not theirs to change.
            expect_line '^session ana 1000 groups=ana,video runtime=/run/user/1000 700 ana type=tty loginuid=1000 same-session=yes$'
            expect_line "^head: error writing 'standard output': No space left on device$"
            expect_line '^fill=1 [0-9]+ KiB$'
            expect_line "^touch: cannot touch '/run/user/other': Read-only file system$"
            expect_line '^others=1$'
            # sway as that person, on the seat: an output with the
            # screen's mode, as sway and wlr-randr (the output-management
            # protocol) say it, and the globals.
            expect_line '^sway=0$'
            expect_line '^  Current mode: [0-9]+x[0-9]+ @ 60\.000 Hz$'
            expect_line '^  Enabled: yes$'
            expect_line '^    [0-9]+x[0-9]+ px, 60\.000000 Hz \(preferred, current\)$'
            expect_line '^wlr-randr=0$'
            expect_line "^wayland-info [1-9][0-9]* 'wl_compositor' 'wl_output' 'wl_seat' 'wl_shm' 'xdg_wm_base' 'zwlr_layer_shell_v1' 'zwlr_screencopy_manager_v1'$"
            # Two foot windows, the second focused, its shell's input
            # kept as it comes (`tee`, the terminal not by lines). The
            # command typed through the virtio keyboard came whole, a
            # key at a time as each arrived, and ran there; a reader of
            # the device beside sway had every key, pressed and let go,
            # and nothing dropped.
            expect_line '^foot-one=0$'
            expect_line '^foot-two=0 focused two$'
            expect_line '^foot-has 36$'
            expect_line '^typed=0 typed in foot$'
            expect_line '^keys-in-foot=0 36$'
            expect_line '^evtest-typing presses 37 releases 37 dropped 0$'
            # grim's picture through sway's screencopy, its size and the
            # bar's colour in it.
            expect_line '^grim=0 P6 [0-9]+ [0-9]+ 255 [0-9]+$'
            expect_line '^grim-bar 32 32 32$'
            # The focus moved to the first window, which is closed.
            expect_line '^focus=0 focused one$'
            expect_line '^kill=0 windows 1 focused two$'
            # Clients drawing with Mesa's CPU renderers: vkcube through
            # lavapipe (its device named after llvmpipe, the CPU's, Mesa's
            # llvmpipe driver as vulkaninfo says), glmark2's OpenGL ES
            # build through llvmpipe, which ends with its score.
            expect_line '^vkcube-window=0 focused vkcube$'
            expect_line '^Selected GPU 0: llvmpipe \(LLVM [0-9.]+, [0-9]+ bits\), type: Cpu$'
            expect_line '^vulkaninfo PHYSICAL_DEVICE_TYPE_CPU DRIVER_ID_MESA_LLVMPIPE$'
            expect_line '^glmark2-running=0 focused glmark2$'
            expect_line '^glmark2=0$'
            expect_line '^    GL_RENDERER: +llvmpipe \(LLVM [0-9.]+, [0-9]+ bits\)$'
            expect_line '^ +glmark2 Score: [0-9]+ *$'
            echo "note: glmark2 on llvmpipe: $(grep -a -m1 -o 'glmark2 Score: [0-9]*' "$log"); FPS $(grep -a -o '^\[[a-z]*\].*: FPS: [0-9]*' "$log" | sed 's/\].*FPS:/]/' | tr '\n' ' ')"
            expect_line '^sway-exit=0$'
            # Logged out: the runtime directory gone and no process of the
            # person's left, the one that left the session too.
            expect_line '^after-logout runtime=gone mounted=0 left=0$'
            expect_line '^ended$'
            expect_line '^MYOS_SEED_DONE status=0 held=0$'
            expect_stack_held "in the desktop boot"
            if grep -q '^waited out: ' "$log"; then fail "a wait in the session ran out: $(grep -m1 '^waited out: ' "$log")"; fi
            # QEMU's pictures: sway's bar, the two windows side by side
            # with the command and what it printed drawn in the focused
            # one, then the one window left.
            # (`${shot#*:}` unquoted: the windows and `echo`, two words.)
            local shot
            for shot in "desktop:2 echo" "one-window:1"; do
                if [[ ! -f "$out/desktop/${shot%%:*}.ppm" ]]; then
                    fail "no picture of the screen: ${shot%%:*}"
                elif ! zig-out/bin/screen-check desktop "$out/desktop/${shot%%:*}.ppm" ${shot#*:} >"$out/desktop/${shot%%:*}.txt"; then
                    fail "the screen is not sway's as it should be: $(tr '\n' ' ' <"$out/desktop/${shot%%:*}.txt")"
                else
                    sed 's/^/note: /' "$out/desktop/${shot%%:*}.txt"
                fi
            done
            # The clients' frames in the focused window: a rendered
            # picture, and one of three a second apart after it other
            # (vkcube's cube turns, glmark2's scenes move).
            client_frames "$out/desktop" vkcube
            client_frames "$out/desktop" glmark2
            if [[ -f "$out/desktop/desktop.png" ]]; then echo "note: sway's screen: $out/desktop/desktop.png"; fi
            ;;
        desktop_virtio)
            expect_status 1
            expect_line '^MYOS_SEED_HELD before=1$'
            expect_line '^desktop-update=0$'
            expect_line '^desktop-install=0$'
            expect_line '^udevd=0$'
            expect_line '^settle=0$'
            # udev finds the card on its PCI device, as on Linux.
            expect_line '^card DEVNAME=/dev/dri/card0 ID_PATH=pci-0000:00:[0-9a-f]{2}\.0$'
            expect_line '^useradd=0$'
            expect_line '^chpasswd=0$'
            expect_line '^profiles=0$'
            expect_line '^seatd=0$'
            # sway as a person logged in on the console.
            expect_line '^session ana runtime=/run/user/1000$'
            expect_line '^sway=0$'
            # sway on the one output the host shows, at its size; then
            # the second the host turned on, added on the hotplug event.
            expect_line '^outputs-first Virtual-1=1280x800$'
            expect_line '^foot-one=0$'
            expect_line '^outputs-two=0$'
            expect_line '^outputs-second Virtual-1=1280x800 Virtual-2=800x600$'
            expect_line '^connected$'
            expect_line '^foot-two=0$'
            # Each output named as its EDID says (wlroots reads it).
            expect_line '^Virtual-1 "Red Hat, Inc\. QEMU Monitor \(Virtual-1\)"$'
            expect_line '^Virtual-2 "Red Hat, Inc\. QEMU Monitor \(Virtual-2\)"$'
            expect_line '^wlr-randr=0$'
            expect_line '^focus=0$'
            # The first output resized by the host: the kernel prefers
            # the new size; sway keeps the mode it set, as wlroots does
            # on Linux (it looks again at a connector only when it
            # connects or goes), until told to take the new one.
            expect_line '^kernel-preferred=0 1024x768$'
            expect_line '^outputs-after-resize Virtual-1=1280x800 Virtual-2=800x600$'
            expect_line '^mode-set=0$'
            expect_line '^outputs-resized Virtual-1=1024x768 Virtual-2=800x600$'
            expect_line '^sway-exit=0$'
            expect_line '^after-logout runtime=gone$'
            expect_line '^ended$'
            expect_line '^MYOS_SEED_DONE status=0 held=0$'
            expect_stack_held "in the desktop_virtio boot"
            if grep -q '^waited out: ' "$log"; then fail "a wait in the session ran out: $(grep -m1 '^waited out: ' "$log")"; fi
            # Each output's picture as the device has it: sway's bar
            # and one window, on each output, and on the first again at
            # its new size.
            local shot
            for shot in first second resized; do
                if [[ ! -f "$out/desktop_virtio/$shot.ppm" ]]; then
                    fail "no picture of the output: $shot"
                elif ! zig-out/bin/screen-check desktop "$out/desktop_virtio/$shot.ppm" 1 >"$out/desktop_virtio/$shot.txt"; then
                    fail "the output is not sway's as it should be: $(tr '\n' ' ' <"$out/desktop_virtio/$shot.txt")"
                else
                    sed 's/^/note: /' "$out/desktop_virtio/$shot.txt"
                fi
            done
            ;;
        desktop_virgl)
            expect_status 1
            expect_line '^desktop-update=0$'
            expect_line '^desktop-install=0$'
            expect_mesa
            # The render node: root's until udev's rule gives it to group
            # render; user 1000 without that group is refused it.
            expect_line '^render-before 600 root root$'
            expect_line '^udevd=0$'
            expect_line '^settle=0$'
            expect_line '^render-after 660 root render$'
            expect_line '^render-without-group=[12]$'
            expect_line '^useradd=0$'
            expect_line '^chpasswd=0$'
            expect_line '^glmark2-profile=0$'
            expect_line '^profiles: 1 programs loaded$'
            expect_line '^profiles=0$'
            expect_line '^seatd=0$'
            # sway as a person logged in on the console, in groups video
            # and render, rendering through Mesa's virgl, its buffers
            # from GBM on the render node.
            expect_line '^session ana 1000 groups=ana,(video,render|render,video) runtime=/run/user/1000$'
            expect_line '^sway=0$'
            expect_line '^sway-renderer GL renderer: virgl '
            expect_line '^Using DRM node /dev/dri/renderD128$'
            expect_line '^sway-user 1000$'
            expect_line '^foot-one=0$'
            expect_line '^picture-desktop=0$'
            expect_line '^glmark2-running=0 focused glmark2$'
            expect_line '^picture-glmark2=0$'
            expect_line '^picture-glmark2-next1=0$'
            expect_line '^picture-glmark2-next2=0$'
            expect_line '^picture-glmark2-next3=0$'
            expect_line '^glmark2=0$'
            expect_line '^ +GL_RENDERER: +virgl '
            expect_line '^ +glmark2 Score: [0-9]+ *$'
            expect_line '^sway-exit=0$'
            expect_line '^after-logout runtime=gone$'
            expect_line '^ended$'
            expect_line '^MYOS_SEED_DONE status=0 held=0$'
            expect_stack_held "in the desktop_virgl boot"
            if grep -q '^waited out: ' "$log"; then fail "a wait in the session ran out: $(grep -m1 '^waited out: ' "$log")"; fi
            echo "note: glmark2 on virgl: $(grep -a -m1 -o 'glmark2 Score: [0-9]*' "$log")"
            # sway's output as grim reads it (QEMU's screendump has no
            # picture of an output the host draws with OpenGL), sent
            # through the serial line: sway's bar and the foot window,
            # then frames glmark2 rendered (`client_frames`).
            local shot d="$out/desktop_virgl"
            for shot in desktop glmark2 glmark2-next{1..3}; do
                sed -n "/^BEGIN PICTURE $shot\r*$/,/^END PICTURE $shot\r*$/p" "$log" | sed '1d;$d' | tr -d '\r' | base64 -d 2>/dev/null | gunzip >"$d/$shot.ppm" 2>/dev/null || rm -f "$d/$shot.ppm"
            done
            if [[ ! -s "$d/desktop.ppm" ]]; then
                fail "no picture of sway's output"
            elif ! zig-out/bin/screen-check desktop "$d/desktop.ppm" 1 >"$d/desktop.txt"; then
                fail "the output is not sway's as it should be: $(tr '\n' ' ' <"$d/desktop.txt")"
            else
                sed 's/^/note: /' "$d/desktop.txt"
            fi
            client_frames "$d" glmark2
            # With Venus (QEMU's and the host's Vulkan offer it): Debian's
            # vkcube draws through it, its device Venus's, and its frames
            # differ (`client_frames`). Without it: a failure in CI (or
            # with MYOS_VENUS_REQUIRED=1), else said as a skip of that
            # part.
            if [[ "$(cat "$d/venus" 2>/dev/null)" != 1 ]]; then
                if venus_required; then
                    fail "Venus is required here but not offered: $(cat "$d/venus-why" 2>/dev/null)"
                else
                    echo "SKIP: no host Vulkan, Venus not tested ($(cat "$d/venus-why" 2>/dev/null))"
                fi
            else
                expect_line '^venus-install=0$'
                expect_mesa vulkan
                expect_line '^vulkaninfo deviceName = Virtio-GPU Venus '
                expect_line '^vulkaninfo driverID = DRIVER_ID_MESA_VENUS$'
                if grep -a -q '^vkcube-ended=' "$log"; then
                    fail "vkcube ended before its window showed: $(sed -n '/^vkcube-ended=/,/^# /p' "$log" | grep -v '^# ' | grep -v '^$' | tr '\n' ' ')"
                fi
                expect_line '^vkcube-window=0 focused vkcube$'
                expect_line '^picture-vkcube=0$'
                expect_line '^picture-vkcube-next1=0$'
                expect_line '^picture-vkcube-next2=0$'
                expect_line '^picture-vkcube-next3=0$'
                expect_line '^vkcube-closed=0$'
                expect_line '^Selected GPU [0-9]+: Virtio-GPU Venus '
                echo "note: vkcube on $(grep -a -m1 -o 'Virtio-GPU Venus ([^)]*)' "$log")"
                for shot in vkcube vkcube-next{1..3}; do
                    sed -n "/^BEGIN PICTURE $shot\r*$/,/^END PICTURE $shot\r*$/p" "$log" | sed '1d;$d' | tr -d '\r' | base64 -d 2>/dev/null | gunzip >"$d/$shot.ppm" 2>/dev/null || rm -f "$d/$shot.ppm"
                done
                client_frames "$d" vkcube
            fi
            ;;
        desktop_niri)
            local d="$out/desktop_niri" brought before after
            # The first boot: `desktop install niri` into the seed's
            # Debian, from the host's archive and niri from its server.
            log="$out/desktop_niri_install/serial-clean.log"
            status=$(cat "$d/install-status" 2>/dev/null || echo none)
            expect_status 1
            expect_line '^sources-d=0$'
            expect_line '^packages-before=[0-9]+$'
            expect_line '^desktop: a desktop set up, started and taken away again, under Debian\.$'
            expect_line '^niri 26\.04: not installed$'
            # A first run whose archive for trixie-backports is not there:
            # niri fetched, then stopped at `apt-get update`.
            expect_line '^desktop-first=1 source=1$'
            expect_line '^desktop: fetching niri from http://10\.0\.2\.2:[0-9]+/file/niri$'
            expect_line '^desktop: /usr/local/bin/niri: [0-9]+ bytes, its SHA-256 [0-9a-f]{64}$'
            expect_line '^desktop: apt: error: The repository .http://10\.0\.2\.2:[0-9]+/file/nowhere trixie-backports Release. does not have a Release file\.$'
            expect_line '^desktop: stopped there; `desktop install niri` again goes on from there, `desktop remove niri` takes away what was done$'
            expect_line '^niri 26\.04: partly installed '
            # The same command with the right archive goes on.
            expect_line '^desktop-install=0$'
            expect_line '^desktop: /usr/local/bin/niri is there with its SHA-256, and kept$'
            expect_line '^desktop: trixie-backports added to apt.s sources \(/etc/apt/sources\.list\.d/myos-desktop-niri\.list\)$'
            expect_line '^deb \[check-valid-until=no\] http://10\.0\.2\.2:[0-9]+/file/debian trixie-backports main$'
            expect_line '^desktop: [0-9]+ packages installed \(their names in /var/lib/myos/desktop/niri/packages\)$'
            expect_line '^desktop: niri.s default configuration, with foot as its terminal, in /etc/niri/config\.kdl$'
            expect_line '^desktop: niri is installed\. '
            # A line for each package fetched, unpacked and set up.
            brought=$(grep -a -m1 -o '^mark=niri brought=[0-9]*' "$log" | cut -d= -f3)
            [[ -n "$brought" ]] || fail "the install kept no list of the packages it brought"
            [[ "$brought" -gt 0 ]] || fail "the install brought no package"
            expect_line "^desktop-progress fetched=[1-9][0-9]* unpacking=$brought setting-up=[1-9][0-9]*\$"
            # No script of a package started a service, and nothing is
            # left of what kept them from it.
            expect_line '^after-install udevd=0 seatd=0 guard=0 daemon=0$'
            expect_mesa
            expect_line '^niri-libs-missing=0$'
            expect_line '^niri-config foot=1 alacritty=0$'
            expect_line '^niri-validate=0$'
            expect_line '^niri 26\.04: installed \(/usr/local/bin/niri, [0-9]+ packages brought; udev and seatd start at boot\)$'
            expect_line '^desktop: niri is installed already '
            expect_line '^desktop-again=0$'
            expect_line '^grim=0$'
            expect_line '^useradd=0$'
            expect_line '^chpasswd=0$'
            expect_line '^useradd-bob=0$'
            expect_line '^MYOS_SEED_DONE status=0 held=0$'
            expect_stack_held "in the desktop_niri install boot"
            if grep -q '^desktop: udev and seatd' "$log"; then fail "the boot before the install started udev and seatd"; fi

            # The second: udev and seatd from the boot step, niri as a
            # person logged in on the console, rendering through Mesa's
            # virgl; then `desktop remove niri`.
            log="$out/desktop_niri/serial-clean.log"
            status=$(cat "$d/niri-status" 2>/dev/null || echo none)
            expect_status 1
            expect_line '^desktop: udev and seatd run$'
            expect_line '^boot-udevd=0$'
            expect_line '^boot-seatd=0 /usr/sbin/seatd -g video user 0$'
            expect_line '^seatd-log=there$'
            expect_line '^desktop: you are not in the groups video and render, which niri needs for the seat and the GPU: as root, `usermod -aG video,render bob`, then log in again$'
            expect_line '^start-bob=1$'
            expect_line '^session ana 1000 groups=ana,(video,render|render,video) runtime=/run/user/1000$'
            # With no configuration of the person's own: /etc/niri's,
            # waybar started by it, foot at Super+T, and SIGTERM passed on.
            expect_line '^niri-etc=0 loaded config from /etc/niri/config\.kdl own=none$'
            expect_line '^waybar-by-itself=0 windows 0$'
            expect_line '^super-t=0 App ID: foot$'
            expect_line '^niri-etc-exit=143 niri=0 waybar=0 foot=0$'
            expect_line '^desktop: niri ended, stopped by signal 15$'
            # With their own.
            expect_line '^niri=0$'
            expect_line '^desktop: starting niri; its log is /home/ana/\.local/state/niri\.log\. '
            expect_line '^niri-mode Current mode: [0-9]+x[0-9]+ '
            expect_line '^niri-renderer GL Renderer: virgl '
            expect_line '^using as the render node: "/dev/dri/renderD128"$'
            expect_line '^niri-user 1000 env DBUS_SESSION_BUS_ADDRESS LANG LIBSEAT_BACKEND$'
            expect_line '^foot-one=0 focused one$'
            expect_line '^foot-two=0 focused two windows 2$'
            # The second window in a column of its own to the right of
            # the first.
            expect_line '^niri-window Scrolling position: column 1, tile 1$'
            expect_line '^niri-window Scrolling position: column 2, tile 1$'
            expect_line '^typed=0 typed in foot$'
            expect_line '^keys-in-foot=0 36$'
            expect_line '^picture-niri=0$'
            # Every frame niri queued taken, none refused by the atomic
            # check (a plane's IN_FENCE_FD), and a click focusing.
            expect_line '^niri-frames-refused=0$'
            expect_line '^click-focus=0 focused one$'
            expect_line '^niri-exit=0$'
            expect_line '^desktop: niri ended$'
            expect_line '^after-logout runtime=gone$'
            expect_line 'desktop: nothing was done$'
            expect_line '^remove-no=1 mark=niri$'
            # A held package: apt will not purge it, so the removal
            # stops, with what the install kept left to go on from.
            expect_line '^remove-held=1 kept=there binary=there mark=gone$'
            expect_line '^desktop: the boot step is removed: the next boot starts neither udev nor seatd$'
            expect_line '^desktop: seatd is stopped$'
            expect_line '^desktop: udevd is stopped$'
            expect_line '^desktop: apt: error: Held packages were changed '
            expect_line '^desktop: stopped there; `desktop remove niri` again goes on$'
            expect_line '^niri 26\.04: partly installed '
            # The hold off: it goes on. grim, installed by name since,
            # stays with what it needs.
            expect_line '^desktop-remove=0$'
            expect_line '^desktop: [0-9]+ of the packages it brought stay: grim, which stays, needs them '
            expect_line '^desktop: niri is removed '
            expect_line "^desktop-removing=[1-9][0-9]* purges=[1-9][0-9]*\$"
            expect_line '^grim-stays=install-ok-installed$'
            expect_line '^grim-purged=0$'
            # What is installed is what was before the install: no name
            # more or less, and as many (so not two lists that both
            # failed to be made).
            expect_line '^packages-after=[0-9]+ packages-left= packages-gone=$'
            before=$(grep -a -m1 -o '^packages-before=[0-9]*' "$out/desktop_niri_install/serial-clean.log" | cut -d= -f2)
            after=$(grep -a -m1 -o '^packages-after=[0-9]*' "$log" | cut -d= -f2)
            if [[ -z "$before" || "$before" -lt 1 || "$after" != "$before" ]]; then
                fail "after desktop remove niri ${after:-no count of} packages are installed, before the install ${before:-no count}"
            fi
            expect_line '^removed-files=done$'
            if grep -q '^left /' "$log"; then fail "desktop remove niri left $(grep -a -m1 '^left /' "$log" | cut -d' ' -f2)"; fi
            expect_line '^stopped udevd=0 seatd=0 socket=gone$'
            expect_line '^niri 26\.04: not installed$'
            expect_line '^MYOS_SEED_DONE status=0 held=0$'
            expect_stack_held "in the desktop_niri boot"
            if grep -q '^waited out: ' "$log"; then fail "a wait in the session ran out: $(grep -m1 '^waited out: ' "$log")"; fi
            # niri's output as grim reads it: two windows side by side,
            # the focused one at the right and scrolled into view, the
            # first cut by the screen's left edge, the typed command and
            # what it printed in the focused one.
            sed -n "/^BEGIN PICTURE niri\r*$/,/^END PICTURE niri\r*$/p" "$log" | sed '1d;$d' | tr -d '\r' | base64 -d 2>/dev/null | gunzip >"$d/niri.ppm" 2>/dev/null || rm -f "$d/niri.ppm"
            if [[ ! -s "$d/niri.ppm" ]]; then
                fail "no picture of niri's output"
            elif ! zig-out/bin/screen-check niri "$d/niri.ppm" 2 echo >"$d/niri.txt"; then
                fail "the output is not niri's as it should be: $(tr '\n' ' ' <"$d/niri.txt")"
            else
                sed 's/^/note: /' "$d/niri.txt"
            fi

            # The third: no mark, so no boot step.
            log="$out/desktop_niri_removed/serial-clean.log"
            status=$(cat "$d/removed-status" 2>/dev/null || echo none)
            expect_status 1
            expect_line '^after-removal udevd=0 seatd=0 mark=gone niri=gone$'
            expect_line '^niri 26\.04: not installed$'
            if grep -q '^desktop: ' "$log"; then fail "the boot after the removal ran desktop: $(grep -m1 '^desktop: ' "$log")"; fi
            expect_line '^MYOS_SEED_DONE status=0 held=0$'
            expect_stack_held "in the desktop_niri boot after the removal"
            ;;
        panic)
            expect_status 3
            expect_line '^PANIC: scenario: assertion failed: deliberate test panic$'
            expect_line '^backtrace:$'
            expect_line "$frame_re"
            expect_line ' [^ ]*scenarioPanicInner\+0x'
            expect_line ' [^ ]*scenarioPanic\+0x'
            ;;
        panic_smp)
            expect_status 3
            expect_line '^chatter from thread [0-9]+$' # the other CPUs were busy printing
            expect_line '^PANIC: scenario: assertion failed: deliberate test panic$'
            expect_line '^backtrace:$'
            expect_line ' [^ ]*scenarioPanicSmp\+0x'
            # Everything from the panic on is the report: the others were stopped
            # first. (The report shows where each was: in `chatter`, by name.)
            if sed -n '/^PANIC: /,$p' "$log" | grep -q '^chatter from thread'; then fail "another CPU printed after the panic began"; fi
            expect_line '^CPU [0-9]+ was at:$' # where the others were when they stopped
            ;;
        fault)
            expect_status 3
            expect_line '^\*\*\* Page fault \(vector 14, error 0x[0-9a-f]+\)$'
            expect_line '^CR2=0xffffb00000000000 \(faulting address\)$'
            expect_line '^backtrace:$'
            expect_line '^  #0 0x[0-9a-f]{16} [^ ]*scenarioFault\+0x'
            ;;
        smap)
            # Error 0x1: protection violation on a supervisor read of a present page.
            expect_status 3
            expect_line '^\*\*\* Page fault \(vector 14, error 0x1\)$'
            expect_line '^CR2=0x400000 \(faulting address\)$'
            expect_line '^  #0 0x[0-9a-f]{16} [^ ]*scenarioSmap\+0x'
            if grep -q 'not enforced' "$log"; then fail "the kernel read user memory"; fi
            ;;
        smep)
            # Error 0x11: protection violation on a supervisor instruction fetch.
            expect_status 3
            expect_line '^\*\*\* Page fault \(vector 14, error 0x11\)$'
            expect_line '^RIP=0x400000 '
            expect_line '^CR2=0x400000 \(faulting address\)$'
            if grep -q 'not enforced' "$log"; then fail "the kernel executed user memory"; fi
            ;;
        double_fault)
            # A triple fault would stop QEMU (-no-reboot) with status 0 and no report.
            expect_status 3
            expect_line '^\*\*\* Double fault \(vector 8, error 0x0\)$'
            expect_line '^RSP=0xffffb00000001000 '
            expect_line '^CR2=0xffffb00000000ff8 \(last page-fault address\)$'
            expect_line '^thread [0-9]+ kernel stack 0x[0-9a-f]+-0x[0-9a-f]+; RSP is outside it: corrupt stack pointer$'
            expect_line '^backtrace:$'
            expect_line '^  #0 0x[0-9a-f]{16} [^ ]*doubleFaultThread\+0x'
            if grep -q 'no double fault' "$log"; then fail "the kernel survived losing its stack"; fi
            ;;
        stack_overflow)
            # The fault on the guard page cannot be delivered on the full stack,
            # so it arrives as a double fault on the emergency stack.
            expect_status 3
            expect_line '^\*\*\* Double fault \(vector 8, error 0x0\)$'
            expect_line '^CR2=0xffffc[0-9a-f]{11} \(last page-fault address\)$'
            expect_line '^CR2 is in a kernel stack guard page: kernel stack overflow$'
            expect_line '^thread [0-9]+ kernel stack 0xffffc[0-9a-f]{11}-0xffffc[0-9a-f]{11}; RSP is below it: stack overflow$'
            expect_line '^  #[0-9]+ 0x[0-9a-f]{16} [^ ]*recurseForever\+0x'
            if grep -q 'was not caught' "$log"; then fail "the kernel survived a stack overflow"; fi
            ;;
        reboot)
            # The reset request ends the machine (QEMU runs with
            # -no-reboot, so a reset becomes a shutdown): the sequence
            # before it must have run, and QEMU must have ended.
            expect_status 0
            expect_line '^info\(syscall\): ending the machine$'
            ;;
        poweroff)
            expect_status 0
            expect_line '^info\(syscall\): ending the machine$'
            expect_line "^warning\\(drivers\\): [0-9a-f]{2}:[0-9a-f]{2}\\.[0-7] \\(xhci\\) is left without a driver: no IOMMU is on\\. Enable the IOMMU in the firmware settings \\(AMD-Vi or VT-d, often named \"IOMMU\" or \"SVM/VT-d\"\\)\$"
            ;;
        halt)
            # HALT stops the CPU for good; the test kernel ends QEMU with
            # a failure status, as the panic scenarios do.
            expect_status 3
            expect_line '^info\(syscall\): ending the machine$'
            expect_line '^MYOS_HALT$'
            ;;
        shell)
            expect_status 1
            # (The first boot's log first; the second's after.)
            local shell_first_status
            shell_first_status=$(cat "$out/shell/first-status" 2>/dev/null || echo none)
            [[ "$shell_first_status" == 1 ]] || fail "the first boot ended with QEMU exit status $shell_first_status, expected 1"
            log="$out/shell/serial-clean.log"
            expect_line '^MYOS_SHELL_DONE status=0$'
            # The console's login: a wrong password refused, then root.
            expect_line '^[a-z0-9.-]+ login: root$'
            expect_line '^Login incorrect$'
            expect_line '^hello world$'
            expect_line '^profiles: 0 programs in the table loaded$' # by init at boot
            expect_line '^ +[1-9][0-9]*$' # ls /bin | wc -l
            expect_line '^ +17$' # the motd's bytes, counted in a pipeline
            expect_line '^ +3$' # words
            expect_line '^1$'
            expect_line '^/root$'
            expect_line '^/tmp$'
            expect_line '^there$'
            expect_line "^ls: cannot access '/nonexistent': No such file or directory$"
            expect_line '^status 2$'
            expect_line '^status-in-line 1$'
            expect_line '^late set-in-line$'
            expect_line '^sh: nosuch: command not found$'
            expect_line '^b$'
            expect_line '^or-branch$'
            expect_line '^and-branch$'
            expect_line '^single \$HOME double /root$'
            # nc over the loopback address, an HTTP request among it.
            expect_line '^served-over-tcp$'
            expect_line '^sent-by-the-client$'
            expect_line '^HTTP/1.0 200 OK$'
            expect_line '^Content-Type: text/plain$'
            expect_line '^page-over-http$'
            expect_line '^GET /some/page HTTP/1.0'
            # A client's input that comes after the listener's end is still sent.
            expect_line '^ *6 /tmp/late$'
            expect_line '^nc: 127\.0\.0\.1: Connection refused$'
            expect_line '^refused-status 1$'
            expect_line '^nc: a\.\.b: Name or service not known$'
            # ping: two requests to ourselves (by the name /etc/hosts has for us), both answered.
            expect_line '^64 bytes from 127\.0\.0\.1: icmp_seq=1 time=[0-9]+\.[0-9]{3} ms$'
            expect_line '^64 bytes from 127\.0\.0\.1: icmp_seq=2 time=[0-9]+\.[0-9]{3} ms$'
            expect_line '^2 packets transmitted, 2 received, 0% packet loss, time [0-9]+ms$'
            expect_line '^ping-status 0$'
            # /etc/resolv.conf: the kernel's stand-in gives way to a real
            # file, and is not one to remove.
            expect_line '^nameserver 192\.0\.2\.53$'
            expect_line '^resolv-removed 0$'
            expect_line '^resolv-stand-in [1-9][0-9]*$'
            expect_line '^PING localhost \(127\.0\.0\.1\) 56 bytes of data\.$'
            expect_line '^ping: a\.\.b: Name or service not known$'
            expect_line '^user root root /bin/sh /root /usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin$' # what login gives root's shell
            expect_line '^  PID  PPID S CMD$'
            expect_line '^hello editing$'
            expect_line '^after-kill$'
            expect_line '^after-ctrl-c 130$'
            expect_line '^\[1\]\+  Stopped +sleep 30$' # Ctrl+Z
            expect_line '^after-ctrl-z 148$'
            expect_line '^\[1\]   Stopped +sleep 30$' # jobs
            expect_line '^\[1\]\+ sleep 30 &$' # bg
            expect_line '^\[1\]   Running +sleep 30$'
            expect_line '^after-fg 130$' # fg, then Ctrl+C
            if grep -B1 '^no-jobs-left$' "$log" | grep -q '^\[1\]'; then fail "a job was left after fg"; fi
            expect_line '^\[1\] [0-9]+$' # sleep 1 &
            expect_line '^started-in-background$'
            expect_line '^\[1\]\+  Done +sleep 1$' # said before the next prompt
            expect_line '^echo is off$'
            expect_line '^\$ echo typed-after-noecho$' # echoed: the shell put the settings back
            expect_line '^argv\[1\]=from-shell$'
            expect_line '^init: the session ended \(status 5\); a new login$'
            expect_line '^second shell$'
            # Variables that last: /etc/environment, read by login for the
            # second session, and /root/.profile, run by its login shell;
            # each with a wrong line, said and passed over.
            expect_line "^login: /etc/environment: line 2: no '=' in it; passed over$"
            expect_line '^profile-sees set in /etc/environment$' # login's, before the profile ran
            expect_line '^sh: /root/.profile: line 2: a quote is not closed$'
            expect_line '^second set in /etc/environment yes set-in-profile$'
            expect_line '^FROM_ETC=set in /etc/environment$' # in env, a program the shell starts
            expect_line '^FROM_PROFILE=set-in-profile$'
            expect_line '^init: the session ended \(status 0\); done$'
            if grep -q 'garbage' "$log" && ! grep -q 'garbage.*echo after-kill' "$log"; then fail "Ctrl+U did not take the line back"; fi
            # The second boot, on the disk the first left: the test account
            # logs in, in its home, with its runtime directory and a
            # person's search path, and cannot write /etc; then root, and
            # the variables are there after a restart of the machine, in
            # login's environment and the login shell's.
            log="$out/shell_reboot/serial-clean.log"
            expect_line '^MYOS_SHELL_DONE status=0$'
            expect_line '^person test test /home/test /run/user/60100 /usr/local/bin:/usr/bin:/bin:/usr/games$'
            expect_line '^/home/test$'
            expect_line '^person-write [1-9][0-9]*$'
            expect_line '^init: the session ended \(status 5\); a new login$'
            expect_line "^login: /etc/environment: line 2: no '=' in it; passed over$"
            expect_line '^profile-sees set in /etc/environment$'
            expect_line '^rebooted set in /etc/environment yes set-in-profile$'
            # /run a tmpfs again at each boot: what the first boot left is gone.
            expect_line '^tmpfs /run tmpfs '
            expect_line '^cat: /run/left-by-the-first-boot: No such file or directory$'
            expect_line '^FROM_ETC=set in /etc/environment$'
            expect_line '^FROM_PROFILE=set-in-profile$'
            expect_line '^init: the session ended \(status 0\); done$'
            ;;
        install)
            # The first boot: the ISO, its root the image in memory.
            local s
            s=$(cat "$out/install/install.status" 2>/dev/null || echo none)
            [[ "$s" == 1 ]] || fail "the ISO's boot ended with QEMU exit status $s, expected 1"
            log="$out/install/serial-clean.log"
            # (The command line of a release's ISO, whole: no partition of
            # a disk, no state and no userland named.)
            expect_line '^MYOS_SYSTEM_CMDLINE root=boot-image$'
            expect_line '^MYOS_SYSTEM_USED root=1 state=0$'
            expect_line '^info\(block\): boot-image: [0-9]+ KiB in memory, read-only$'
            # It runs from memory and says so, before the prompt and to
            # who asks for Debian there.
            expect_line '^MyOS runs from memory: nothing written here is kept when the machine stops\. `myos-install` installs MyOS onto a disk\.$'
            # Its live system logs root in at the console without a password.
            expect_line '^[a-z0-9.-]+ login: root \(automatic login\)$'
            expect_line '^userland: MyOS runs from memory here \(no state volume is laid over the root\), so Debian.s tree could not be kept: nothing was done\.'
            expect_line '^userland status 1$'
            expect_line '^info\(pcblock\): nvme1n1: driver attached, '
            expect_line '^  nvme0n1  4 GiB  QEMU NVMe Ctrl$'
            expect_line 'myos-install: nvme9n1: no such disk$' # after the question
            expect_line 'Stopped: nothing was written\.$'
            expect_line '^status 3$'
            expect_line '^  nvme0n1p5  state  blocks [0-9]+\.\.[0-9]+  '
            expect_line '^  read back: the table, the image \(SHA-256, its superblock.s checksum\) and the state$'
            expect_line "^  root's password: in the state's /etc/shadow\$"
            expect_line '^MyOS is installed on nvme0n1\. '
            # What makes the disk start, after everything it starts was
            # read back: a disk an install stopped on half way starts
            # nothing.
            local read_back_at esp_at bios_at
            read_back_at=$(grep -n -m1 '^  read back: ' "$log" | cut -d: -f1)
            esp_at=$(grep -n -m1 '^  the EFI system partition: ' "$log" | cut -d: -f1)
            bios_at=$(grep -n -m1 '^  Limine for the BIOS: written$' "$log" | cut -d: -f1)
            if [[ -z "$read_back_at" || -z "$esp_at" || -z "$bios_at" ]] || ((esp_at < read_back_at || bios_at < esp_at)); then
                fail "the installer did not write the EFI system partition and then Limine for the BIOS after the read-back (lines $read_back_at, $esp_at, $bios_at)"
            fi
            expect_line '^status 0$'
            expect_line '^MYOS_SYSTEM_DONE status=0$'
            # What is on the disk, checked on the host: the table by
            # Linux's own tool where there is one, the EFI system
            # partition by fsck.fat, the state by fsck-myfs.
            if command -v sfdisk >/dev/null 2>&1; then
                sfdisk --verify "$install_disk" >"$out/install/sfdisk.txt" 2>&1 ||
                    fail "sfdisk finds the installed disk's table wrong: $(head -5 "$out/install/sfdisk.txt" | tr '\n' ' ')"
            fi
            local esp_first esp_last state_first state_last
            read -r esp_first esp_last < <(sed -nE 's/^  nvme0n1p2  esp  blocks ([0-9]+)\.\.([0-9]+) .*/\1 \2/p' "$log")
            read -r state_first state_last < <(sed -nE 's/^  nvme0n1p5  state  blocks ([0-9]+)\.\.([0-9]+) .*/\1 \2/p' "$log")
            if [[ -n "$esp_first" && "$have_fsck_fat" == true ]]; then
                dd if="$install_disk" of="$out/install/esp.img" bs=512 skip="$esp_first" count=$((esp_last - esp_first + 1)) conv=sparse status=none
                fsck.fat -n "$out/install/esp.img" >"$out/install/fsck-fat.txt" 2>&1 ||
                    fail "fsck.fat finds the EFI system partition damaged: $(head -5 "$out/install/fsck-fat.txt" | tr '\n' ' ')"
                rm -f "$out/install/esp.img"
            fi
            # The second boot: the disk alone, under a BIOS.
            s=$(cat "$out/install/install_bios.status" 2>/dev/null || echo none)
            [[ "$s" == 1 ]] || fail "the installed disk's boot under a BIOS ended with QEMU exit status $s, expected 1"
            log="$out/install_bios/serial-clean.log"
            # (The partitions by their unique GUIDs, which the installer
            # made: the first entry of the disk's limine.conf.)
            local guid_re='[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
            expect_line "^MYOS_SYSTEM_CMDLINE root=PARTUUID=$guid_re state=PARTUUID=$guid_re\$"
            expect_line '^MYOS_SYSTEM_USED root=1 state=1$'
            expect_line 'nvme0n1p5: the system.s state, over the whole tree$'
            expect_line '^Welcome to MyOS!$'
            if grep -q '^MyOS runs from memory' "$log"; then fail "the installed disk's boot says it runs from memory"; fi
            # root logs in with the password the install set.
            expect_line '^[a-z0-9.-]+ login: root$'
            if grep -q '^Login incorrect$' "$log"; then fail "the password the install set does not log root in"; fi
            expect_line '^installed-under-bios$'
            expect_line '^  nvme0n1  4 GiB  QEMU NVMe Ctrl  -- in use by the running system$'
            expect_line '^myos-install: nvme0n1: in use by the running system$'
            expect_line '^status 3$'
            expect_line '^MYOS_SYSTEM_DONE status=0$'
            # The third: under UEFI, finding what the second wrote.
            if [[ -f "$out/install/install_uefi.status" ]]; then
                s=$(cat "$out/install/install_uefi.status")
                [[ "$s" == 1 ]] || fail "the installed disk's boot under UEFI ended with QEMU exit status $s, expected 1"
                log="$out/install_uefi/serial-clean.log"
                expect_line '^MYOS_SYSTEM_USED root=1 state=1$'
                expect_line '^installed-under-bios$'
                expect_line '^MYOS_SYSTEM_DONE status=0$'
            else
                echo "note: no OVMF firmware: the installed disk is booted under UEFI by the run with MYOS_UEFI=1"
            fi
            if [[ -n "$state_first" ]]; then
                zig-out/bin/fsck-myfs --offset $((state_first * 512)) --length $(((state_last - state_first + 1) * 512)) "$install_disk" >"$out/install/fsck.txt" 2>&1 ||
                    fail "fsck-myfs finds the installed state damaged: $(head -5 "$out/install/fsck.txt" | tr '\n' ' ')"
            else
                fail "the installer did not say where the state is"
            fi
            # The other disk: not a byte changed.
            [[ "$(sha256sum "$install_other" | cut -d' ' -f1)" == "$(cat "$out/install/other.sum")" ]] ||
                fail "the second disk was changed"
            log="$out/install/serial-clean.log"
            status=1
            ;;
        seed)
            # The first boot: the empty state volume gets Debian's tree,
            # in a tree of its own laid over the root, before the shell,
            # which is Debian's then; the seed's memory is given back.
            expect_status 1 # (the third boot's; the others' below)
            log="$out/seed/serial-clean.log"
            expect_line '^MYOS_SEED_HELD before=1$'
            expect_line '^info\(boot\): [a-z0-9]+: the userland debian \(/var/lib/myos/userlands/debian\), over the whole tree$'
            expect_line "^seed: unpacking Debian's tree \([0-9]+ MiB\) onto /$"
            expect_line "^seed: Debian's tree is unpacked: [0-9]+ files \([0-9]+ MiB\), [0-9]+ directories, [0-9]+ symbolic links, [0-9]+ hard links, in [0-9.]+ s$"
            expect_line "^seed: the seed's [0-9]+ MiB of memory given back$"
            expect_line '^info\(seed\): seed\.tar: [0-9]+ KiB of memory given back$'
            if grep -q '^seed: .*not whole\|^init: .*seed.*not whole' "$log"; then fail "the seed was not all unpacked: $(grep '^seed: ' "$log" | head -20 | tr '\n' ' ')"; fi
            expect_line '^dash$' # /bin/sh is Debian's
            expect_line "^Debian 'dpkg' package management program version "
            expect_line '^dash-runs 42$'
            # MyOS's accounts carried into Debian's files: root's password
            # (root logged in with it), the test account.
            expect_line '^accounts root=1 test=1 shadow=1$'
            # bash's `<(...)` names a pipe `/dev/fd/<n>`, which is opened as the pipe; and
            # a working directory follows a rename of the directory above it.
            expect_line '^an-object-is-opened$'
            expect_line '^/tmp/mv2/in$'
            expect_line '^here$'
            expect_line '^-rwsr-xr-x root root$' # setuid and the owner kept
            expect_line "^Debian's first tree, unpacked from a seed of [0-9]+ bytes$"
            # The volume's /root and /home over the tree's.
            expect_line '^/dev/[a-z0-9]+ /root myfs rw,relatime 0 0$'
            expect_line '^/dev/[a-z0-9]+ /home myfs rw,relatime 0 0$'
            expect_line '^init: the session ended \(status 0\); done$'
            expect_line '^MYOS_SEED_DONE status=0 held=0$'
            # The kernel stacks held to the suites' limit, in each boot.
            expect_line '^\[PASS\] kernel stack usage below the warning level$'
            local first_status plain_status
            first_status=$(cat "$out/seed/first-status" 2>/dev/null || echo none)
            [[ "$first_status" == 1 ]] || fail "the first boot ended with QEMU exit status $first_status, expected 1"
            # The second boot, without the command line's words: no
            # userland named, MyOS's own prompt over the image, nothing
            # unpacked (the seed is not even read), and Debian's tree on
            # the volume where userland trees are.
            plain_status=$(cat "$out/seed/plain-status" 2>/dev/null || echo none)
            [[ "$plain_status" == 1 ]] || fail "the boot without the command line's words ended with QEMU exit status $plain_status, expected 1"
            log="$out/seed_plain/serial-clean.log"
            expect_line '^info\(boot\): [a-z0-9]+: the system.s state, over the whole tree$'
            if grep -q '^seed: ' "$log"; then fail "the image without the command line's words ran seed: $(grep '^seed: ' "$log" | head -3 | tr '\n' ' ')"; fi
            expect_line '^MYOS_SEED_HELD before=1$'
            expect_line '^dpkg-at-the-root [1-9][0-9]*$'
            expect_line '^debian$'
            expect_line '^/var/lib/myos/userlands/debian/usr/bin/dpkg$'
            expect_line "^Debian's first tree, unpacked from a seed of [0-9]+ bytes$"
            expect_line '^home-on-the-volume$'
            expect_line '^MYOS_SEED_LINKED$'
            expect_line '^MYOS_SEED_DONE status=0 held=1$'
            expect_line '^\[PASS\] kernel stack usage below the warning level$'
            # The third, with `-- seed` and no userland named on the
            # command line: the volume's link names the tree, which is
            # laid over the root; nothing unpacked.
            log="$out/seed_reboot/serial-clean.log"
            expect_line '^info\(boot\): [a-z0-9]+: the userland debian \(/var/lib/myos/userlands/debian\), over the whole tree$'
            expect_line "^seed: Debian's tree is unpacked already; nothing to do$"
            if grep -q "^seed: unpacking" "$log"; then fail "a boot after the first unpacked the seed again"; fi
            expect_line "^seed: the seed's [0-9]+ MiB of memory given back$"
            expect_line "^ls: cannot access '/var/lib/myos/userland': No such file or directory$"
            expect_line '^dash$'
            expect_line "^Debian 'dpkg' package management program version "
            expect_line '^home-on-the-volume$'
            expect_line '^MYOS_SEED_DONE status=0 held=0$'
            expect_line '^\[PASS\] kernel stack usage below the warning level$'
            # The state volume both left, checked whole.
            if ! zig-out/bin/fsck-myfs --offset "$seed_myfs_offset" --length "$seed_myfs_length" "$out/seed/state.img" >"$out/seed/fsck.txt" 2>&1; then
                fail "fsck-myfs found the seed's state volume damaged: $(head -5 "$out/seed/fsck.txt" | tr '\n' ' ')"
            fi
            ;;
        userland)
            expect_status 1 # (the second boot's; the first's below)
            local userland_first
            userland_first=$(cat "$out/userland/first-status" 2>/dev/null || echo none)
            [[ "$userland_first" == 1 ]] || fail "the first boot ended with QEMU exit status $userland_first, expected 1"
            log="$out/userland/serial-clean.log"
            # A list from an address without its SHA-256: refused, status
            # 2, before it is fetched; the right list with another's
            # SHA-256: fetched, refused with both said, status 1, and no
            # tree begun.
            expect_line '^userland: --list http://10\.0\.2\.2:[0-9]+/file/good\.list: a list from an address is taken only with its SHA-256 \(--sha256 HEX\)'
            expect_line '^no-sha-status 2$'
            expect_line '^userland: http://10\.0\.2\.2:[0-9]+/file/good\.list: its SHA-256 is [0-9a-f]{64}, --sha256 says [0-9a-f]{64}: the list is refused, and nothing was done$'
            expect_line '^list-sha-status 1$'
            expect_line "^ls: cannot access '/var/lib/myos/userlands/debian/var': No such file or directory$"
            # A list the host does not have: refused before anything is done.
            expect_line "^userland: http://10\\.0\\.2\\.2:[0-9]+/file/no-such\\.list: the server answers 404\$"
            expect_line '^no-list-status 1$'
            # The wrong list: the two right packages fetched and kept,
            # the third refused, nothing unpacked.
            expect_line '^userland: fetched alpha_1\.0_amd64\.deb \([0-9]+ KiB\)$'
            expect_line '^userland: fetched beta_1\.0_amd64\.deb \([0-9]+ KiB\)$'
            expect_line '^userland: gamma_1\.0_amd64\.deb: its SHA-256 is [0-9a-f]{64}, the list says [0-9a-f]{64}$'
            expect_line '^userland: gamma_1\.0_amd64\.deb is refused, and nothing is unpacked'
            expect_line '^refused-status 1$'
            expect_line "^ls: cannot access '/var/lib/myos/userlands/debian/usr': No such file or directory$"
            expect_line '^alpha_1\.0_amd64\.deb$'
            expect_line '^beta_1\.0_amd64\.deb$'
            # The right list: the third fetched, the two in the cache
            # checked and kept, all three unpacked.
            expect_line '^userland: fetched gamma_1\.0_amd64\.deb \([0-9]+ KiB\)$'
            expect_line '^userland: 1 packages fetched \([0-9]+ KiB\) in [0-9.]+ s, 2 in the cache already$'
            expect_line '^userland: unpacked 3 packages: 6 files '
            # These three are no Debian: there is no dpkg in the tree to
            # install them with, so the step that needs it fails, with
            # what was done kept and the tree not made the userland.
            expect_line '^userland: the tree has no usr/bin/dpkg to install its packages with'
            expect_line '^userland: stopped there\. What was done stays: .* The tree is not the userland yet: /var/lib/myos/userland is as it was, and MyOS starts as before\. '
            expect_line '^installed-status 1$'
            expect_line '^alpha from the archive$'
            expect_line '^beta from the archive$'
            expect_line '^gamma from the archive$'
            expect_line '^echo gamma$' # below /bin, through merged /usr's link
            expect_line '^amd64$'
            expect_line '^info$'
            # debootstrap's etc/fstab: "# UNCONFIGURED FSTAB FOR BASE SYSTEM".
            expect_line '^ +1 +6 +37 /var/lib/myos/userlands/debian/etc/fstab$'
            expect_line '^d +\+0 userlands$'
            if grep -q ' userland -> ' "$log"; then fail "the tree was made the userland though dpkg installed nothing in it"; fi
            # Once more: nothing fetched, and a tree unpacked whole is
            # not unpacked again.
            expect_line '^userland: 0 packages fetched \(0 KiB\) in [0-9.]+ s, 3 in the cache already$'
            expect_line '^userland: the tree was unpacked before \(it has var/lib/dpkg/status\), and is dpkg.s since: not unpacked again$'
            expect_line '^again-status 1$'
            # `userland remove debian`: said what goes and what stays,
            # and asked; "n" does nothing and the tree is there (its
            # file read: the second "amd64"); "y" deletes it, with the
            # room it took back on the volume, and the file in /root is
            # as it was; then there is nothing to remove.
            (($(grep -c "^userland: this deletes Debian's tree, /var/lib/myos/userlands/debian, with everything in it: .* What stays: /root and /home, which are the volume's own, and MyOS's own files\.$" "$log") == 2)) || fail "userland remove did not say twice what it deletes and what stays"
            if grep -q '/var/lib/myos/userland, which names it the userland, is removed' "$log"; then fail "userland remove spoke of a link where there was none"; fi
            expect_line '^Delete it\? \[y/N\] n$'
            expect_line '^userland: nothing was done$'
            expect_line '^declined-status 1$'
            (($(grep -c '^amd64$' "$log") == 2)) || fail "the tree was not whole after the removal that was answered with n"
            expect_line '^Delete it\? \[y/N\] y$'
            # The rest of an earlier removal beside the tree: deleted
            # first and counted apart (the tree's count is held below
            # against the second boot's, of the tree alone).
            expect_line '^userland: the rest of an earlier removal \(/var/lib/myos/userlands/debian\.removing\) is deleted: 2 files and links, 1 directories$'
            # (3 packages and the lock in the cache, 6 files of theirs,
            # dpkg's 3; the directories with merged /usr's links among
            # the files.)
            expect_line "^userland: Debian's tree is deleted: [0-9]+ files and links, [0-9]+ directories, in [0-9.]+ s$"
            expect_line '^userland: the volume has [0-9]+ KiB free, [1-9][0-9]* KiB more than before$'
            expect_line '^userland: Debian is removed\. /root, /home and MyOS.s own files are as they were; '
            expect_line '^removed-status 0$'
            expect_line "^ls: cannot access '/var/lib/myos/userlands/debian': No such file or directory$"
            expect_line "^ls: cannot access '/var/lib/myos/userlands/debian.removing': No such file or directory$"
            expect_line '^not-the-trees$'
            expect_line '^userland: there is no Debian here \(/var/lib/myos/userlands/debian is not there\): nothing to remove$'
            expect_line '^gone-status 0$'
            # The install again: a new tree, all three fetched and
            # unpacked (nothing was left in a cache, no tree "unpacked
            # before").
            expect_line '^userland: 3 packages fetched \([0-9]+ KiB\) in [0-9.]+ s, 0 in the cache already$'
            expect_line '^anew-status 1$'
            (($(grep -c '^gamma from the archive$' "$log") == 2)) || fail "the tree installed after the removal has no file of gamma's"
            # (A third time over https, below, where the host has openssl.)
            local unpacks=2
            [[ -f "$out/userland/https-on" ]] && unpacks=3
            if (($(grep -c '^userland: unpacked 3 packages' "$log") != unpacks)); then fail "the tree was not unpacked $unpacks times: once, once more after it was removed, and over https where the host has openssl"; fi
            # MyOS's own fetcher over TLS (session-userland-https.txt):
            # the list and the packages from the server whose certificate
            # the test's bundle has, into a tree on /tmp; the server whose
            # certificate is for another name, and the right one where the
            # bundle does not vouch for it, refused before the list is read.
            if [[ -f "$out/userland/https-on" ]]; then
                expect_line '^https-status 1$'
                expect_line '^ *23 /tmp/https-tree/usr/share/userland-test/gamma$'
                expect_line "^userland: https://10\\.0\\.2\\.2:[0-9]+/good\\.list: the server's certificate is not for this host\$"
                expect_line '^wrong-host-status 1$'
                expect_line '^userland: https://10\.0\.2\.2:[0-9]+/good\.list: the server.s certificate is not vouched for by the CA bundle \(TlsCertificateNotVerified\)$'
                expect_line '^untrusted-status 1$'
                # `firmware fetch` over TLS: the server for another name
                # refused and the next source taken; the package for
                # another device left alone; a second run keeps what is
                # in place; a wrong SHA-256 leaves nothing.
                expect_line '^firmware: test-nvidia for 10de:2c05$'
                expect_line "^firmware: https://10\\.0\\.2\\.2:[0-9]+/fw/0123abc/gsp/test-fw\\.bin\\?id=0123abc: the server's certificate is not for this host\$"
                expect_line '^firmware: fetched test/gsp/test-fw\.bin from 10\.0\.2\.2:[0-9]+$'
                expect_line '^firmware: fetched test/LICENCE\.test from 10\.0\.2\.2:[0-9]+$'
                expect_line '^firmware: fetched 2, in place already 0, not fetched 0 \(in /tmp/fw\)$'
                expect_line '^fw-status 0$'
                expect_line '^test firmware for 10de:2c05$'
                expect_line '^the test licence$'
                expect_line "^ls: cannot access '/tmp/fw/other': No such file or directory\$"
                if grep -q '^firmware: .*other\.bin' "$log"; then fail "firmware fetched the file of a device the machine was not given"; fi
                expect_line '^firmware: test/gsp/test-fw\.bin is in place$'
                expect_line '^firmware: fetched 0, in place already 2, not fetched 0 \(in /tmp/fw\)$'
                expect_line '^fw-again-status 0$'
                expect_line '^firmware: https://10\.0\.2\.2:[0-9]+/fw/0123abc/gsp/test-fw\.bin: its SHA-256 is [0-9a-f]{64}, not the table.s; refused$'
                expect_line '^firmware: test/gsp/test-fw\.bin: no source gave it as the table says; nothing of it is left$'
                expect_line '^fw-wrong-status 1$'
                expect_line "^ls: cannot access '/tmp/fw-wrong/test': No such file or directory\$"
                expect_line "^ls: cannot access '/tmp/fw-wrong/\\.firmware\\.part': No such file or directory\$"
            fi
            # Every PCI device in /sys, as Linux lays them out (the host
            # bridge's vendor and class), and `firmware` with its own
            # table: no device here needs it, nothing fetched.
            expect_line '0000:00:00\.0 -> \.\./\.\./\.\./devices/pci0000:00/0000:00:00\.0$'
            expect_line '^0x8086$'
            expect_line '^0x060000$'
            expect_line '^nvidia-gb20x-gsp: no device here$'
            expect_line '^  nvidia/gb202/gsp/gsp-570\.144\.bin: not in place$'
            expect_line '^firmware: no device here needs firmware of the table$'
            expect_line '^fw-none-status 0$'
            if (($(grep -c '^userland: the tree was unpacked before ' "$log") != 1)); then fail "the install after the removal found a tree unpacked before"; fi
            if grep -q '^userland: .*: \(no connection\|nothing came\|the connection\)' "$log"; then fail "a fetch failed on the way: $(grep '^userland: ' "$log" | head -5 | tr '\n' ' ')"; fi
            # What the host served, each through the redirect: the three
            # packages, and gamma once more after it was refused; nothing
            # in the third run; the three again after the removal, and a
            # third time where the fifth boot installs them.
            local serve_log="$out/userland/serve.log" tiny_installs=2 tiny_deleted
            tiny_deleted=$(grep -m1 -o "^userland: Debian's tree is deleted: [0-9]* files and links, [0-9]* directories" "$log" | sed 's/^.*deleted: //')
            [[ "$(cat "$out/userland/again" 2>/dev/null)" == tiny ]] && tiny_installs=3
            (($(grep -c '^serve: 302 /pool/[a-z]*_1\.0_amd64\.deb ' "$serve_log" 2>/dev/null) == 1 + 3 * tiny_installs)) || fail "the host did not redirect $((1 + 3 * tiny_installs)) fetches of the three packages ($serve_log: $(grep -a '_1\.0_amd64' "$serve_log" 2>/dev/null | tr '\n' ';'))"
            # (alpha is served once more, without a redirect, where the
            # fourth boot fetches it for apt.)
            (($(grep -c '^serve: 200 /file/\(beta\|gamma\)_1\.0_amd64\.deb ' "$serve_log" 2>/dev/null) == 1 + 2 * tiny_installs)) || fail "the host did not serve beta $tiny_installs times and gamma once more ($serve_log)"
            grep -q '^serve: 200 /file/alpha_1\.0_amd64\.deb ' "$serve_log" 2>/dev/null || fail "the host did not serve alpha ($serve_log)"
            # The second boot, where the test kernel gave the tree the
            # name of one whose removal was cut off: it was there (the
            # rename), `init` had the removal finished before the shell
            # (every file of the tree counted: it was whole after the
            # restart), and what is not the tree's is as it was.
            log="$out/userland_reboot/serial-clean.log"
            expect_line '^MYOS_USERLAND_CUT$'
            expect_line '^userland: a removal of Debian.s tree was begun before and not finished \(/var/lib/myos/userlands/debian\.removing is there\): going on with it$'
            expect_line "^userland: Debian's tree is deleted: $tiny_deleted, in [0-9.]+ s\$"
            expect_line '^userland: the volume has [0-9]+ KiB free, [1-9][0-9]* KiB more than before$'
            expect_line "^ls: cannot access '/var/lib/myos/userlands/debian': No such file or directory$"
            expect_line "^ls: cannot access '/var/lib/myos/userlands/debian.removing': No such file or directory$"
            expect_line '^userlands$'
            expect_line '^not-the-trees$'
            if grep -q '^init: .* remove --pending ended with status' "$log"; then fail "the removal init had finished failed: $(grep -a -m1 '^init: .* remove --pending' "$log")"; fi
            expect_line '^MYOS_SHELL_DONE status=0$'
            if ! fsck_myfs "$out/userland/disk.img" "$out/userland/fsck.txt"; then
                fail "fsck-myfs found the state volume damaged: $(head -5 "$out/userland/fsck.txt" | tr '\n' ' ')"
            fi
            # The boots with the seed's packages, where there is a seed.
            if [[ -f "$out/userland/archive/seed.list" ]]; then
            local userland_dpkg seed_packages
            userland_dpkg=$(cat "$out/userland/dpkg-status" 2>/dev/null || echo none)
            [[ "$userland_dpkg" == 1 ]] || fail "the boot that installs with dpkg ended with QEMU exit status $userland_dpkg, expected 1"
            seed_packages=$(grep -c '\.deb$' "$out/userland/archive/seed.list")
            # The third: every package fetched from the host and unpacked,
            # then installed and configured by Debian's own dpkg in the
            # tree, in debootstrap's order; apt's sources; the link; and
            # nothing left of what the step needed for itself.
            log="$out/userland_dpkg/serial-clean.log"
            if ! grep -Eq '^MYOS_APT_NET .*[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' "$log"; then fail "the network did not come up: $(grep -a -m1 '^MYOS_APT_NET' "$log")"; fi
            expect_line "^userland: [0-9]+ packages fetched \([0-9]+ KiB\) in [0-9.]+ s, [0-9]+ in the cache already$"
            expect_line "^userland: unpacked $seed_packages packages: "
            # The two cuts: the command ended with the signal's status,
            # saying so; at the prompt after each (and at the end) no
            # process of it is left (`ps` three times, with nothing of
            # dpkg's and no userland; a fourth while it is stopped),
            # nothing is mounted in the tree, the guards against
            # services are gone, the tree not the userland.
            expect_line '^cut-status 130$'
            expect_line '^configure-cut-status 130$'
            local cuts ps_runs
            # (Counted wherever it stands on a line: userland begins it on a
            # new one, and this does not depend on that.)
            cuts=$(grep -ao 'userland: cut off (signal 2)\. dpkg and everything it started in the tree were ended first' "$log" | wc -l)
            ((cuts == 2)) || fail "userland said $cuts times that it was cut off and had ended what it started, not twice"
            ps_runs=$(grep -Ec '^ *PID +PPID S CMD$' "$log" || true)
            ((ps_runs == 4)) || fail "ps ran $ps_runs times in the session, not 4"
            # (The `ps` between stopped-begin and stopped-end is the one
            # while the install is stopped, which is there.)
            local after_ps stopped_ps
            after_ps=$(sed '/^stopped-begin$/,/^stopped-end$/d' "$log")
            stopped_ps=$(sed -n '/^stopped-begin$/,/^stopped-end$/p' "$log")
            if grep -Eq '^ *[0-9]+ +[0-9]+ [A-Z] .*(dpkg|userland|/var/lib/dpkg|preinst|postinst)' <<<"$after_ps"; then
                fail "a process of the install was still there at a prompt after it: $(grep -aE -m1 '^ *[0-9]+ +[0-9]+ [A-Z] .*(dpkg|userland|/var/lib/dpkg|preinst|postinst)' <<<"$after_ps")"
            fi
            # Nor the one a hook started in a session of its own
            # (`setsid`), outside dpkg's process group.
            if grep -Eq '^ *[0-9]+ +[0-9]+ [A-Z] sleep 601' "$log"; then
                fail "a process the install started that left its process group (setsid) was still there after the cut: $(grep -aE -m1 '^ *[0-9]+ +[0-9]+ [A-Z] sleep 601' "$log")"
            fi
            # Ctrl+Z in the third run: userland stopped, and dpkg with it
            # (its hook did not go on, though its file was there).
            expect_line '^\[[0-9]+\]\+ +Stopped +userland install debian '
            grep -Eq '^ *[0-9]+ +[0-9]+ T userland install debian ' <<<"$stopped_ps" || fail "userland was not stopped by Ctrl+Z"
            grep -Eq '^ *[0-9]+ +[0-9]+ T /usr/bin/dpkg ' <<<"$stopped_ps" || fail "dpkg was not stopped with userland by Ctrl+Z: $(grep -aE -m1 '^ *[0-9]+ +[0-9]+ [A-Z] /usr/bin/dpkg ' <<<"$stopped_ps")"
            if grep -Eq '^ *[0-9]+ +[0-9]+ [RS] .*(/usr/bin/dpkg|sleep 0\.1)' <<<"$stopped_ps"; then
                fail "something of the install ran on while it was stopped: $(grep -aE -m1 '^ *[0-9]+ +[0-9]+ [RS] .*(/usr/bin/dpkg|sleep 0\.1)' <<<"$stopped_ps")"
            fi
            if grep -q 'still runs .* after it was killed' "$log"; then fail "something in the tree outlived SIGKILL: $(grep -a -m1 'still runs' "$log")"; fi
            if grep -q 'subprocess was interrupted' "$log"; then fail "dpkg saw the Ctrl+C itself (a script of it was interrupted)"; fi
            expect_line "^ls: cannot access '/var/lib/myos/userlands/debian/usr/sbin/start-stop-daemon.REAL': No such file or directory$"
            # A second one beside one that runs: refused, nothing done.
            # And a removal beside it: refused as well, nothing deleted
            # (the install goes on to its end below).
            (($(grep -c '^userland: another `userland` (or an apt) works in this tree now: ' "$log") == 2)) || fail "an install and a removal beside an install that runs were not both refused"
            expect_line '^beside-status 1$'
            expect_line '^remove-beside-status 1$'
            if grep -q "^userland: Debian's tree is deleted" "$log"; then fail "a removal beside an install that runs deleted the tree"; fi
            expect_line '^userlands$'
            if grep -q '^userland$' "$log"; then fail "the link was there after the run that was cut off"; fi
            expect_line "^userland: 0 packages fetched \(0 KiB\) in [0-9.]+ s, $seed_packages in the cache already$"
            expect_line '^userland: the tree was unpacked before '
            expect_userland_dpkg "$seed_packages" cut
            # The run where dpkg failed (its hook): said, with the log
            # named and its last lines, the hook's word among them.
            expect_line '^userland: /usr/bin/dpkg in the tree ended with status [1-9][0-9]*$'
            expect_line '^userland: what it said is in /var/lib/myos/userlands/debian/var/log/bootstrap\.log; its last lines:$'
            expect_line '^  the-session-hook-fails$'
            expect_line '^failed-status 1$'
            # The packages taken out of the cache once it is all done,
            # by Debian's own apt-get (the cache seen empty in the boot
            # into Debian).
            expect_line '^userland: apt-get clean: the installed packages taken out of var/cache/apt/archives$'
            if grep -q '^userland: the packages stay in ' "$log"; then fail "apt-get clean failed in the tree: $(grep -a -m1 '^userland: the packages stay in ' "$log")"; fi
            expect_line '^userland: apt fetches from http://archive\.invalid \(etc/apt/sources\.list\)$'
            expect_line "^userland: Debian is installed: $seed_packages packages, by its own dpkg, in /var/lib/myos/userlands/debian\. It is the userland from the next boot on "
            expect_line '^dpkg-status 0$'
            expect_line '^l +\+16 userland -> userlands/debian$'
            expect_line "^ls: cannot access '/usr/bin/dpkg': No such file or directory$"
            (($(grep -c "^ls: cannot access '/var/lib/myos/userlands/debian/usr/sbin/policy-rc.d': No such file or directory$" "$log") == 2)) || fail "policy-rc.d was in the tree after the cut in the configure run, or after the install"
            if grep -q ' /var/lib/myos/userlands/' "$log" && grep -Eq '^[a-z0-9]+ /var/lib/myos/userlands/debian/(proc|sys|dev)' "$log"; then fail "a filesystem is still mounted in the tree after the install"; fi
            expect_line '^userland: Debian is installed in /var/lib/myos/userlands/debian, and /var/lib/myos/userland names it: nothing to do\.'
            expect_line '^again-status 0$'
            expect_line '^MYOS_SEED_DONE status=0 held=0$'
            expect_stack_held "in the boot that installs with dpkg"
            # Then MyOS alone (`userland=none`): the link names the tree,
            # not marked, and none is laid over the root; the shell is
            # MyOS's own, where the removal asks to delete the tree and
            # its link (answered with n).
            log="$out/userland_alone/serial-clean.log"
            local userland_alone
            userland_alone=$(cat "$out/userland/alone-status" 2>/dev/null || echo none)
            [[ "$userland_alone" == 1 ]] || fail "the boot with userland=none ended with QEMU exit status $userland_alone, expected 1"
            expect_line '^info\(boot\): userland=none: no userland; the volume.s root is laid over the image, whatever it names$'
            expect_line "^info\(boot\): [a-z0-9]+: the system's state, over the whole tree$"
            if grep -q 'the userland debian (/var/lib/myos/userlands/debian), over the whole tree' "$log"; then fail "a userland was laid over the root with userland=none"; fi
            expect_line '^l +\+16 userland -> userlands/debian$'
            expect_line "^ls: cannot access '/usr/bin/dpkg': No such file or directory$"
            expect_line '^/var/lib/myos/userlands/debian/usr/bin/dpkg$'
            expect_line "^userland: this deletes Debian's tree, /var/lib/myos/userlands/debian, with everything in it: .* /var/lib/myos/userland, which names it the userland, is removed, and MyOS starts with its own prompt\."
            expect_line '^Delete it\? \[y/N\] n$'
            expect_line '^alone-declined 1$'
            expect_line '^MYOS_SEED_DONE status=0 held=0$'
            # The fourth: Debian laid over the root by the link alone,
            # every package installed, one more brought in by apt.
            log="$out/userland_debian/serial-clean.log"
            local failed_before_debian=${#failures[@]}
            expect_line '^info\(boot\): [a-z0-9]+: the userland debian \(/var/lib/myos/userlands/debian\), over the whole tree$'
            # The volume's /usr/lib/firmware/updates mounted into the
            # tree: what MyOS alone wrote there is seen under Debian.
            expect_line '^firmware-updates updates firmware-of-myos$'
            expect_line '^dash$'
            expect_line '^audit=0$'
            # The install's `apt-get clean`: nothing in apt's cache but
            # its lock and the empty partial/. And what dpkg said there,
            # in the tree's log: every package set up (some twice: the
            # runs that were cut off), the failing hook's word once,
            # and no script of dpkg's interrupted by a cut.
            expect_line '^apt-cache: archives / archives: lock partial / partial: 0$'
            local log_set_up
            log_set_up=$(sed -n 's/^bootstrap-log \([0-9]*\) 1 0$/\1/p' "$log" | head -1)
            if [[ -z "$log_set_up" ]] || ((log_set_up < seed_packages)); then fail "the tree's /var/log/bootstrap.log does not have what dpkg said: $(grep -a -m1 '^bootstrap-log' "$log")"; fi
            expect_line "^installed-packages $seed_packages of $seed_packages$"
            expect_line '^deb http://archive\.invalid trixie main$'
            expect_line "^ls: cannot access '/usr/sbin/policy-rc.d': No such file or directory$"
            expect_line "^ls: cannot access '/usr/sbin/start-stop-daemon.REAL': No such file or directory$"
            expect_line '^-rwxr-xr-x$'
            expect_line '^fetched=0$'
            expect_line '^install=0$'
            expect_line '^alpha$'
            expect_line '^Status: install ok installed$'
            # The machine's own name, as `sudo` and others look it up.
            expect_line '^127\.0\.1\.1 +myos$'
            # The tests' self-contained .NET program, as `dotnet publish -r
            # linux-x64 --self-contained` leaves it, under Debian's own C
            # library (libc6's dynamic loader): exit status 2 for its two
            # arguments.
            if [[ -e zig-out/test/initrd/fixtures/dotnet-hello-app/hello ]]; then
                expect_line '^dotnet-status=2$'
                expect_line '^hello from dotnet: 2 args$'
                expect_line '^GREETING=hi dotnet on debian$'
                expect_line '^libc6:amd64: /usr/lib/x86_64-linux-gnu/ld-linux-x86-64\.so\.2$'
            fi
            # Debian's `su` from user 0 to `nobody` (PAM, `initgroups`, the
            # `set*id` calls), and `nobody` not getting user 0 back.
            expect_line '^su-ids 65534 65534 65534 65534$'
            expect_line '^regain=[1-9][0-9]*$'
            expect_line '^su-back=[1-9][0-9]*$'
            expect_line '^su=0$'
            expect_line '^after-su 0$'
            # POSIX shared memory's place in Debian's tree: a tmpfs of
            # its own, anyone's to make files in, nobody's to remove
            # another's; and the three files of /proc LTP stops at.
            expect_line '^shm 1777 root directory tmpfs tmpfs rw,nosuid,nodev,relatime$'
            expect_line '^shared$'
            expect_line '^shm-made=0$'
            expect_line '^sticky=1$'
            expect_line '^root-removed=0$'
            if [[ -e zig-out/test/initrd/fixtures/glibc-shm-open-dynamic ]]; then
                expect_line '^shm_open: shared$'
                expect_line '^shm-open=0$'
            fi
            expect_line '^proc-files 1 4194304 0$'
            expect_line '^cmdline: .*state='
            # Capabilities through Debian's `setpriv` (libcap-ng): what
            # user 0 has, as Linux 6.1 says it; the bounding set dropped
            # from; `no_new_privs`; `nobody` with CAP_NET_RAW from the
            # ambient set (PR_CAP_AMBIENT, after PR_SET_KEEPCAPS and the
            # change of user) and with nothing without it.
            if grep -q '^setpriv: ' "$log"; then fail "setpriv failed: $(grep -m1 '^setpriv: ' "$log")"; fi
            expect_line '^no_new_privs: 0$'
            expect_line '^Ambient capabilities: \[none\]$'
            expect_line '^Capability bounding set: chown,dac_override,dac_read_search,fowner,fsetid,kill,setgid,setuid,setpcap,linux_immutable,net_bind_service,net_broadcast,net_admin,net_raw,ipc_lock,ipc_owner,sys_module,sys_rawio,sys_chroot,sys_ptrace,sys_pacct,sys_admin,sys_boot,sys_nice,sys_resource,sys_time,sys_tty_config,mknod,lease,audit_write,audit_control,setfcap,mac_override,mac_admin,syslog,wake_alarm,block_suspend,audit_read,perfmon,bpf,checkpoint_restore$'
            expect_line '^Securebits: \[none\]$'
            expect_line '^Parent death signal: \[none\]$'
            expect_line $'^CapBnd:\t000001ffffffdfff$'
            expect_line $'^NoNewPrivs:\t1$'
            expect_line $'^CapPrm:\t0000000000002000$'
            expect_line $'^CapEff:\t0000000000002000$'
            expect_line $'^CapAmb:\t0000000000002000$'
            expect_line $'^CapPrm:\t0000000000000000$'
            expect_line $'^CapEff:\t0000000000000000$'
            expect_line '^keep-groups=0$'
            # coreutils' `timeout`: its POSIX timer ends the `sleep 5` after a
            # second (1 or 2 by the clock's whole seconds), status 124.
            expect_line '^timeout-status=124 took=[12]$'
            # apt against the host's archive, through its own http
            # method: the index fetched and checked against Release,
            # delta 1.0 by name with epsilon it depends on (marked as
            # brought in for another; its script made the alternative),
            # the upgrade to 2.0, the removal, and epsilon purged as no
            # longer needed, its configuration file with it.
            expect_line '^update=0$'
            expect_line '^byname=0$'
            expect_line '^delta 1\.0$'
            expect_line '^epsilon by its alternative$'
            expect_line '^auto: epsilon$'
            expect_line '^upgrade=0$'
            expect_line '^delta 2\.0$'
            expect_line '^Version: 2\.0$'
            expect_line '^Version: 1\.0$'
            expect_line '^remove=0$'
            expect_line '^purge=0$'
            expect_line "^ls: cannot access '/etc/epsilon.conf': No such file or directory$"
            expect_line "^ls: cannot access '/usr/bin/scenario-word': No such file or directory$"
            expect_line "^ls: cannot access '/usr/bin/delta-tool': No such file or directory$"
            expect_line '^known=0$'
            local f
            for f in Release Packages delta_1.0_amd64.deb delta_2.0_amd64.deb epsilon_1.0_amd64.deb; do
                grep -Eq "^serve: 200 /file/(\./)?${f//./\\.} " "$serve_log" 2>/dev/null || fail "apt did not fetch $f from the host ($serve_log)"
            done
            # With the archive: apt against Debian's own packages. The
            # archive with a letter of its InRelease changed is refused
            # by the signature, and nothing more of it is asked for; from
            # the real one, the update (the index is the one InRelease
            # names: apt asks for it by its checksum), the packages by
            # name and what they need, which is every package of the
            # archive and no other (so the list the archive was made
            # from is apt's own choice); each program runs; dpkg has
            # nothing half done.
            if [[ -f "$out/userland/debian-archive" ]]; then
                local debian_debs
                debian_debs=$(<"$out/userland/debian-archive")
                expect_line '^changed-update=100$'
                expect_line '^changed-refused=[1-9]'
                expect_line '^debian-update=0$'
                expect_line '^1$' # apt-cache policy: curl's candidate is the archive's
                expect_line '^debian-install=0$'
                expect_line "^debian-packages $((seed_packages + 1 + debian_debs))\$" # (and alpha)
                expect_line '^curl 8\.[0-9.]+$'
                expect_line '^# The "userland" scenario.s packages '
                expect_line '^python says 42 True$'
                expect_line '^OpenSSH$'
                expect_line '^another line$'
                expect_line '^man$'
                # man-db's index, made through `setpriv` (PR_SET_KEEPCAPS).
                expect_line '^setpriv-failed=0$'
                expect_line '^/var/cache/man/index\.db$'
                expect_line '^certificates [1-9][0-9]+$'
                # Debian's curl held to a profile of its own (/etc/myos/profiles),
                # whoever starts it, user 0 too: the host's port, and no file
                # outside the ready "command" profile's; another port only, and
                # the host's is refused; apt, user 0's, still installs; with
                # the profile gone curl is free again.
                expect_line '^profiles: 1 programs loaded$'
                expect_line '^profiles-load=0$'
                expect_line '^held-curl: # The "userland" scenario.s packages '
                expect_line '^held-read=37$'
                expect_line '^held-write=23$'
                expect_line '^held-net=7$'
                expect_line '^held-apt=0$'
                expect_line '^free-curl=0$'
                expect_line '^debian-audit=0$'
                expect_line '^debian-install-took [0-9]+ s$'
                expect_line '^debian-volume [0-9]+ [0-9]+$'
                # Debian's wpa_supplicant on the virtual radio pair
                # (session-userland-wifi.txt): WPA2-PSK and WPA3-SAE
                # joined, wlan0's address then from the AP's server by the
                # kernel's DHCP (as wpa_cli tells it), a TCP echo across
                # from bash; with WPA3 the AP's anti-clogging token, and
                # its forged and unprotected deauthentications not
                # believed (an SA Query, the connection kept); a wrong
                # passphrase failing at the 4-way handshake, nothing
                # asked of DHCP; each time the AP's counts.
                # (Left out, saying so, with the archive pinned before it
                # had wpasupplicant; any other archive short of a package fails.)
                if [[ -f "$out/userland/archive-short" ]]; then fail "the archive served lacks packages of tools/archive/packages.list ($(<"$out/userland/archive-short")), and is not the one pinned before wpasupplicant"; fi
                if [[ -f "$out/userland/wifi" ]]; then
                    expect_line '^MYOS_WIFI_RADIOS wlan0 hwsim0$'
                    expect_line '^wpa_supplicant v2\.'
                    local wifi_net
                    # (Each AP set up before wpa_supplicant starts: below 120
                    # quarter seconds.)
                    for wifi_net in wpa2 wpa3 wrong; do expect_line "^ap-$wifi_net-ready=([0-9]|[1-9][0-9]|1[01][0-9])\$"; done
                    for wifi_net in wpa2 wpa3; do
                        expect_line "^wpa-$wifi_net-started=0\$"
                        expect_line "^wlan0-$wifi_net ip_address=192\\.168\\.50\\.2\$"
                        expect_line "^over-$wifi_net\$"
                        expect_line "^tcp-$wifi_net=0\$"
                        expect_line "^ap-$wifi_net-ended=0\$"
                        if grep -q "^wpa-$wifi_net-log" "$log"; then fail "wpa_supplicant did not join the $wifi_net network (its log follows wpa-$wifi_net-log in $log)"; fi
                    done
                    expect_line '^wpa-wpa2-state key_mgmt=WPA2-PSK pairwise_cipher=CCMP wpa_state=COMPLETED$'
                    # (A fresh lease, or one held over from the network before
                    # renewed: an AP of the same address answers either.)
                    expect_line '^wifi-ap auths=1 assocs=1 handshakes=1 bad_mic=0 arps=[0-9]+ echoes=0 dhcp_offers=[01] dhcp_acks=[1-9][0-9]* dhcp_releases=[01]$'
                    expect_line '^wifi-ap tcp_opened=1 tcp_echoed=[1-9][0-9]* tcp_closed=1 deauths_rx=1 protected_deauths_rx=0 rx_dropped=0$'
                    expect_line '^wpa-wpa3-state key_mgmt=SAE pairwise_cipher=CCMP pmf=2 wpa_state=COMPLETED$'
                    expect_line '^wpa-wpa3-after-state key_mgmt=SAE pairwise_cipher=CCMP pmf=2 wpa_state=COMPLETED$'
                    expect_line '^sa-query-sent=1 unprot=[1-9]'
                    expect_line '^wifi-ap tcp_opened=1 tcp_echoed=[1-9][0-9]* tcp_closed=1 deauths_rx=1 protected_deauths_rx=1 rx_dropped=0$'
                    expect_line '^wifi-ap sae_groups_refused=0 sae_tokens_asked=1 sae_tokens_back=1 sae_h2e=0 sa_query_requests=1 sa_query_answers=1 forged_sent=3 bip_sent=0$'
                    expect_line '^wpa-wrong-state wpa_state=(SCANNING|DISCONNECTED|ASSOCIATING|AUTHENTICATING|ASSOCIATED|4WAY_HANDSHAKE)$'
                    expect_line '^wrong-4way-failed=[1-9]'
                    expect_line '^ap-wrong-ended=0$'
                    expect_line '^wifi-ap auths=[1-9][0-9]* assocs=[1-9][0-9]* handshakes=0 bad_mic=[1-9][0-9]* arps=0 echoes=0 dhcp_offers=0 dhcp_acks=0 dhcp_releases=0$'
                fi
                # The first desktop's packages: each program runs, sway's
                # libraries are all found and Mesa's driver and LLVM are
                # not among them, and what the packages' scripts make
                # (fontconfig's, shared-mime-info's and gdk-pixbuf's
                # caches, seatd's run-level links) is there.
                expect_line '^foot version: [0-9.]+ '
                expect_line '^sway version [0-9.]+$'
                expect_line '^seatd version [0-9.]+$'
                expect_line '^evtest [0-9.]+$'
                expect_line '^Usage: grim '
                expect_line '^Usage: wayland-info '
                expect_line '^Usage: wtype '
                expect_line '^failed to connect to display$' # (wlr-randr, with no compositor)
                expect_line '^sway-libraries [1-9][0-9]* not-found 0 llvm 0 libEGL\.so\.1 libgbm\.so\.1 libwlroots-0\.18\.so$'
                expect_line '^desktop-caches [1-9][0-9]* 2 2$'
                # Debian's set-user-ID `su`: alice (not user 0) to user 0
                # and to bob with their passwords, refused with a wrong
                # one; user 0 to alice and back with root's password.
                expect_line '^useradd=0$'
                expect_line '^chpasswd=0$'
                expect_line '^su-mode -rwsr-xr-x root$'
                expect_line '^(Password: )?su-root 0 0 0$' # (su's prompt, on stderr)
                expect_line '^su-root=0$'
                expect_line '^su-wrong=1$'
                if grep -Eq '^(Password: )?su-wrong [0-9]' "$log"; then fail "su took a wrong password"; fi
                expect_line '^(Password: )?su-bob-is-bob$'
                expect_line '^su-bob=0$'
                expect_line '^alice alice$'
                expect_line '^(Password: )?back 0 0$'
                expect_line '^su-and-back=0$'
                # Debian's set-user-ID `sudo`: alice, whom a sudoers line
                # lets, gets user 0 on a pseudo-terminal with the
                # password typed (sudo's prompt there, the echo off) and
                # with it on her input, and is refused with a wrong one;
                # bob, whom none lets, is refused.
                expect_line '^sudo-mode -rwsr-xr-x root$'
                expect_line '^visudo=0$'
                expect_line '^\[sudo\] password for alice: $'
                expect_line '^sudo-root 0 0 0$'
                expect_line '^sudo-tty=0$'
                expect_line '^sudo-stdin-root 0 0$'
                expect_line '^sudo-stdin=0$'
                expect_line '^sudo-wrong=1$'
                if grep -q '^sudo-wrong-root' "$log"; then fail "sudo took a wrong password"; fi
                expect_line '^bob is not in the sudoers file\.$'
                expect_line '^sudo-bob=1$'
                if grep -q '^sudo-bob-root' "$log"; then fail "sudo let bob, whom no sudoers line names"; fi
                # D-Bus's own tests: its bus asked who a connection is
                # (SO_PEERCRED, SO_PEERGROUPS), and every case of the two
                # passing (or skipped by the test itself).
                expect_line '^dbus-daemon-test=0$'
                expect_line '^ok [0-9]+ /creds$'
                expect_line '^ok [0-9]+ /processid$'
                expect_line '^dbus-daemon ok [1-9][0-9]* not-ok 0$'
                expect_line '^dbus-uid-test=0$'
                expect_line '^dbus-uid ok [1-9][0-9]* not-ok 0$'
                # GLib's watch of a child (the GLib the install brought):
                # through a pidfd, polled and collected by it, with no
                # SIGCHLD handler, which GLib installs only without one.
                expect_line '^glib-child-watch pidfd=1 sigchld=default status=7$'
                expect_line '^glib-child-watch=0$'
                # A package with a service: openssh-server, with systemd
                # and dbus, installed; its user made by its scripts and
                # its configuration read (`sshd -G`); then what its units
                # do, systemd not running: the host keys made
                # (sshd-keygen.service), the configuration accepted, the
                # daemon started on a port of its own and answering
                # ssh-keyscan with the host's own key, and ended.
                expect_line '^service-packages 3$'
                expect_line '^sshd-user=0$'
                expect_line '^sshd-G=0 hostkeys [1-9]$'
                expect_line '^sshd-keygen=0$'
                expect_line '^sshd-config=0$'
                expect_line '^sshd-started=0$'
                expect_line '^sshd-answers=0$'
                expect_line '^sshd-ended=0$'
                # One with many files: git, a repository made, cloned,
                # committed to in both and pulled back, and whole.
                local git_files
                git_files=$(sed -n 's/^git-files \([0-9]*\)$/\1/p' "$log" | head -1)
                ((${git_files:-0} >= 500)) || fail "git's package has ${git_files:-no} files, not the many it is installed for"
                expect_line '^git-commit=0$'
                expect_line '^git-clone=0$'
                expect_line '^git-second=0$'
                expect_line '^git-pull=0$'
                expect_line '^git-log second first one two$'
                expect_line '^git-fsck=0$'
                # The C library upgraded under what runs, from trixie at
                # a later snapshot (its InRelease and index fetched, each
                # package of it once), and installed
                # again; a program started before lives on through both;
                # dpkg has nothing half done.
                local seed_libc6 newer_libc6
                seed_libc6=$(awk '$1 == "libc6" {print $2}' tools/seed/packages.txt)
                newer_libc6=$(awk '$1 == "libc6" {print $2}' tools/archive/updates.list)
                expect_line '^updates-update=0$'
                grep -q '^serve: 200 /file/debian-later/dists/trixie/InRelease ' "$serve_log" 2>/dev/null || fail "apt did not fetch the later snapshot's InRelease from the host ($serve_log)"
                grep -Eq '^serve: 200 /file/debian-later/dists/trixie/main/binary-amd64/by-hash/SHA256/[0-9a-f]{64} ' "$serve_log" 2>/dev/null || fail "apt did not fetch the later snapshot's index by its checksum from the host ($serve_log)"
                expect_line "^libc6-before ${seed_libc6//+/\\+}\$"
                expect_line '^libc6-upgrade=0$'
                expect_line "^libc6-after ${newer_libc6//+/\\+} ${newer_libc6//+/\\+}\$"
                expect_line '^sleeper-lives$'
                expect_line '^python on the new libc6 42$'
                expect_line '^libc6-reinstall=0$'
                expect_line '^sleeper-lives-again$'
                expect_line '^libc6-audit=0$'
                # Debian's own `dpkg --root` from outside, into a tree of
                # its own on the volume and one on a `tmpfs` mounted for
                # it: the seed's packages and vim-tiny with vim-common
                # from the archive; then vim again into the first through
                # a bind of it. Every maintainer script run
                # by `dpkg` in the tree with `chroot` (the libraries'
                # trigger made the tree's ld.so.cache, base-passwd its
                # passwd, vim-tiny's script its alternative, none of it
                # outside), vi run in the tree, removed (its
                # configuration kept, the alternative gone by its prerm)
                # and purged, `dpkg --audit` clean in each, and Debian's
                # own vi untouched.
                expect_line "^root-fetched=0 $seed_packages\$"
                expect_line '^root-vim=0 2$'
                # The tmpfs and the bind only when asked for
                # (MYOS_USERLAND_ROOT=all).
                local tree trees=(disk)
                if [[ -f "$out/userland/root-more" ]]; then
                    trees=(disk tmpfs bind)
                    expect_line '^root-tmpfs-mount=0 tmpfs$'
                    expect_line '^root-bind-mount=0$'
                fi
                for tree in "${trees[@]}"; do
                    if [[ $tree == bind ]]; then
                        expect_line "^root-bind-installed=0 /usr/bin/vim\\.tiny\$"
                    else
                        expect_line "^root-$tree-installed=0 in [0-9]+ ms\$"
                    fi
                    expect_line "^root-$tree audit 0 packages $((seed_packages + 2)) vi /etc/alternatives/vi /usr/bin/vim\\.tiny cache made root 1 null character special file\$"
                    expect_line "^root-$tree inside root 0 /usr/bin/vim\\.tiny 0\$"
                    expect_line "^root-$tree removed=0 deinstall ok config-files conf 1 vi gone\$"
                    expect_line "^root-$tree purged=0 known 0 left 0 audit 0\$"
                done
                (($(grep -c '^VIM - Vi IMproved 9\.' "$log") == ${#trees[@]})) || fail "vi did not run in each of the ${#trees[@]} trees dpkg --root installed: $(grep -c '^VIM - Vi IMproved' "$log") times"
                if [[ -f "$out/userland/root-more" ]]; then
                    expect_line '^root-through-bind /var/tmp/root-disk/usr/bin/dpkg outer-vi /usr/bin/vim\.tiny 0$'
                    expect_line '^root-tar=0 etc/debian_version$'
                    expect_line '^root-umount=0$'
                else
                    echo "note: MYOS_USERLAND_ROOT is not all: dpkg --root into a tree on a tmpfs and through a bind is left out"
                fi
                expect_line '^root-cleaned=0 in [0-9]+ ms$'
                grep -q '^serve: 200 /file/debian-changed/dists/trixie/InRelease ' "$serve_log" 2>/dev/null || fail "apt did not fetch the changed InRelease from the host ($serve_log)"
                grep -q '^serve: 200 /file/debian/dists/trixie/InRelease ' "$serve_log" 2>/dev/null || fail "apt did not fetch Debian's InRelease from the host ($serve_log)"
                grep -Eq '^serve: 200 /file/debian/dists/trixie/main/binary-amd64/by-hash/SHA256/[0-9a-f]{64} ' "$serve_log" 2>/dev/null || fail "apt did not fetch Debian's index by its checksum from the host ($serve_log)"
                if grep -q '^serve: [0-9]* /file/debian-changed/dists/trixie/main/' "$serve_log" 2>/dev/null; then fail "apt went on to the index of the archive whose InRelease was changed ($serve_log)"; fi
                (($(grep -c '^serve: 200 /file/debian/pool/.*\.deb ' "$serve_log" 2>/dev/null) == debian_debs)) || fail "apt did not fetch each of the archive's $debian_debs packages once, and no other: $(grep -c '^serve: 200 /file/debian/pool/' "$serve_log" 2>/dev/null) fetched, not there: $(grep '^serve: 404 /file/debian/pool/' "$serve_log" 2>/dev/null | cut -d' ' -f3 | tr '\n' ' ') ($serve_log, /tmp/debian-install.log in the machine)"
                # And the newer versions from the later snapshot, each once.
                local later_debs
                later_debs=$(<"$out/userland/debian-updates")
                (($(grep -c '^serve: 200 /file/debian-later/pool/.*\.deb ' "$serve_log" 2>/dev/null) == later_debs)) || fail "apt did not fetch each of the later snapshot's $later_debs packages once, and no other: $(grep -c '^serve: 200 /file/debian-later/pool/' "$serve_log" 2>/dev/null) fetched, not there: $(grep '^serve: 404 /file/debian-later/pool/' "$serve_log" 2>/dev/null | cut -d' ' -f3 | tr '\n' ' ') ($serve_log)"
                # Over TLS, where the host answers so: refused while the
                # host's certificate is unknown (curl's status 60), and
                # verified once update-ca-certificates has added it.
                if [[ -f "$out/userland/tls" ]]; then
                    expect_line '^tls-unknown=60$'
                    expect_line '^ca-fetched=0$'
                    expect_line '^ca-update=0 1$'
                    expect_line '^tls=200 verify=0$'
                    expect_line '^# The "userland" scenario.s$'
                fi
            fi
            expect_line '^userland: Debian is the userland here already '
            expect_line '^userland=1$'
            expect_line '^MYOS_SEED_DONE status=0 held=0$'
            expect_stack_held "in the boot into the installed Debian"
            local userland_debian again
            userland_debian=$(cat "$out/userland/debian-status" 2>/dev/null || echo none)
            [[ "$userland_debian" == 1 ]] || fail "the boot into the installed Debian ended with QEMU exit status $userland_debian, expected 1"
            # Its network's frames: thrown away when all went well, kept
            # (and named) when something of this boot failed.
            if ((${#failures[@]} == failed_before_debian)); then
                rm -f "$out/userland_debian/net.pcap"
            elif [[ -f "$out/userland_debian/net.pcap" ]]; then
                echo "note: the network of the boot into Debian is kept: $out/userland_debian/net.pcap, and what the server logged in it: $out/userland_debian/served.log" >&2
            fi
            # With the archive, the boot after it: everything apt
            # installed there after the restart (every package, libc6
            # at its newer version, the programs, git's repository);
            # then git removed with apt, its files gone and its
            # configuration kept, and dpkg's database whole.
            if [[ -f "$out/userland/debian-archive" ]]; then
                log="$out/userland_restart/serial-clean.log"
                local userland_restart archive_debs restart_libc6
                userland_restart=$(cat "$out/userland/restart-status" 2>/dev/null || echo none)
                [[ "$userland_restart" == 1 ]] || fail "the boot into Debian after the restart ended with QEMU exit status $userland_restart, expected 1"
                archive_debs=$(<"$out/userland/debian-archive")
                restart_libc6=$(awk '$1 == "libc6" {print $2}' tools/archive/updates.list)
                expect_line '^info\(boot\): [a-z0-9]+: the userland debian \(/var/lib/myos/userlands/debian\), over the whole tree$'
                expect_line '^dash$'
                expect_line '^restart-audit=0$'
                expect_line "^restart-packages $((seed_packages + 1 + archive_debs))\$" # (and alpha)
                expect_line "^restart-libc6 ${restart_libc6//+/\\+}\$"
                expect_line '^curl$'
                expect_line '^python after the restart 42$'
                expect_line '^restart-sshd=0$'
                expect_line '^restart-git second first one two$'
                expect_line '^git-removed=0$'
                expect_line "^ls: cannot access '/usr/bin/git': No such file or directory$"
                expect_line '^git-status deinstall ok config-files$'
                expect_line "^after-removal $((seed_packages + archive_debs))\$"
                expect_line '^removal-audit=0$'
                expect_line '^MYOS_SEED_DONE status=0 held=0$'
                expect_stack_held "in the boot into Debian after the restart"
            fi
            # `userland remove debian` under Debian (in the last boot
            # into it, $log): asked, and with "n" nothing marked; with
            # --yes the mark written in the tree, nothing else changed
            # (dpkg's audit after it); once more, marked already.
            expect_line '^userland: Debian is the userland that runs now, so it is removed at the next boot: '
            expect_line '^Delete it\? \[y/N\] n$'
            expect_line '^declined=1$'
            (($(grep -c "^ls: cannot access '/var/lib/myos/userland.remove': No such file or directory$" "$log") == 1)) || fail "the tree was marked to be removed after the answer n"
            expect_line '^userland: Debian is marked to be removed \(/var/lib/myos/userland\.remove\)\. Nothing has changed yet: '
            expect_line '^marked=0$'
            expect_line '^/var/lib/myos/userland\.remove$'
            expect_line '^userland: Debian is marked to be removed already '
            expect_line '^marked-again=0$'
            expect_line '^audit-after=0$'
            again=$(cat "$out/userland/again" 2>/dev/null || echo none)
            # The fifth: the marked tree not laid over the root, and
            # removed before the prompt, which is MyOS's own; the link
            # and the tree gone, Debian's files with them, the rest as
            # it was; the volume's room back.
            log="$out/userland_removed/serial-clean.log"
            expect_line '^info\(boot\): the userland debian is marked to be removed \(/var/lib/myos/userland\.remove in its tree\); the volume.s root is laid over the image$'
            expect_line "^info\(boot\): [a-z0-9]+: the system's state, over the whole tree$"
            if grep -q 'the userland debian (/var/lib/myos/userlands/debian), over the whole tree' "$log"; then fail "a tree marked to be removed was laid over the root"; fi
            expect_line "^userland: Debian's tree was marked to be removed before this boot "
            expect_line "^userland: Debian's tree is deleted: [0-9]{4,} files and links, [0-9]{3,} directories, in [0-9.]+ s$"
            expect_line '^userland: Debian is removed\. '
            if grep -q '^init: .* remove --pending ended with status' "$log"; then fail "the removal at boot failed: $(grep -a -m1 '^init: .* remove --pending' "$log")"; fi
            expect_line '^userlands$'
            if grep -q '^userland$' "$log"; then fail "the link was there after the removal"; fi
            expect_line "^ls: cannot access '/var/lib/myos/userlands/debian': No such file or directory$"
            expect_line "^ls: cannot access '/var/lib/myos/userlands/debian.removing': No such file or directory$"
            expect_line "^ls: cannot access '/usr/bin/dpkg': No such file or directory$"
            expect_line "^ls: cannot access '/etc/apt': No such file or directory$"
            expect_line "^ls: cannot access '/etc/debian-own-file': No such file or directory$"
            expect_line '^not-the-trees$'
            expect_line '^written-under-debian$'
            expect_line '^myos-own$'
            expect_line '^userland: there is no Debian here \(/var/lib/myos/userlands/debian is not there\): nothing to remove$'
            expect_line '^nothing-status 0$'
            # The room: what the empty volume had before the first
            # install (the third boot said it), what the removal said
            # it has now, and how much of that came back with it. The
            # tree was 108 MiB; what the volume keeps is the files in
            # /root and /etc and its own directories.
            local free_empty free_now free_back
            free_empty=$(sed -n 's/^userland: the volume has \([0-9]*\) KiB free$/\1/p' "$out/userland_dpkg/serial-clean.log" | head -1)
            free_now=$(sed -n 's/^userland: the volume has \([0-9]*\) KiB free, [0-9]* KiB more than before$/\1/p' "$log" | head -1)
            free_back=$(sed -n 's/^userland: the volume has [0-9]* KiB free, \([0-9]*\) KiB more than before$/\1/p' "$log" | head -1)
            if [[ -z "$free_empty" || -z "$free_now" || -z "$free_back" ]]; then
                fail "the volume's free room was not said before the first install and after the removal (empty: '$free_empty', now: '$free_now', back: '$free_back')"
            else
                ((free_back >= 64 * 1024)) || fail "the removal gave $free_back KiB back, less than 64 MiB of a tree of 108"
                ((free_now + 1024 >= free_empty)) || fail "after the removal the volume has $free_now KiB free, more than 1 MiB less than the $free_empty KiB it had empty"
            fi
            if [[ "$again" == full ]]; then
                # All of Debian again, as the first time; and the boot
                # into it.
                local userland_removed
                userland_removed=$(cat "$out/userland/removed-status" 2>/dev/null || echo none)
                [[ "$userland_removed" == 1 ]] || fail "the boot after the removal ended with QEMU exit status $userland_removed, expected 1"
                expect_line "^userland: $seed_packages packages fetched \([0-9]+ KiB\) in [0-9.]+ s, 0 in the cache already$"
                expect_line "^userland: unpacked $seed_packages packages: "
                expect_userland_dpkg "$seed_packages"
                expect_line "^userland: Debian is installed: $seed_packages packages, by its own dpkg, in /var/lib/myos/userlands/debian\. It is the userland from the next boot on "
                expect_line '^anew-status 0$'
                expect_line '^l +\+16 userland -> userlands/debian$'
                expect_line '^MYOS_SEED_DONE status=0 held=0$'
                expect_stack_held "in the boot after the removal"
                log="$out/userland_again/serial-clean.log"
                expect_line '^info\(boot\): [a-z0-9]+: the userland debian \(/var/lib/myos/userlands/debian\), over the whole tree$'
                expect_line '^dash$'
                expect_line '^audit=0$'
                expect_line '^apt-cache: archives / archives: lock partial / partial: 0$'
                expect_line "^installed-packages $seed_packages of $seed_packages$"
                expect_line "^ls: cannot access '/var/lib/myos/userland.remove': No such file or directory$"
                expect_line '^not-the-trees$'
                expect_line '^MYOS_SEED_DONE status=0 held=0$'
                expect_stack_held "in the boot into Debian installed again"
            else
                # The three tiny packages: a new tree, begun from
                # nothing (all three fetched, none in a cache, unpacked),
                # which has no dpkg to install them with.
                expect_line '^userland: 3 packages fetched \([0-9]+ KiB\) in [0-9.]+ s, 0 in the cache already$'
                expect_line '^userland: unpacked 3 packages: 6 files '
                expect_line '^userland: the tree has no usr/bin/dpkg to install its packages with'
                expect_line '^anew-status 1$'
                if grep -q ' userland -> ' "$log"; then fail "the tree of three packages was made the userland"; fi
                expect_line '^MYOS_SEED_DONE status=0 held=0$'
                expect_stack_held "in the boot after the removal"
            fi
            if ! zig-out/bin/fsck-myfs --offset "$seed_myfs_offset" --length "$userland_myfs_length" "$out/userland/state.img" >"$out/userland/fsck-state.txt" 2>&1; then
                fail "fsck-myfs found the state volume damaged after the install: $(head -5 "$out/userland/fsck-state.txt" | tr '\n' ' ')"
            fi
            fi
            ;;
        apt)
            # The second boot's session: Debian's dpkg and apt, each
            # step's exit status as the shell printed it.
            expect_status 1 # (the third boot's; the others' below)
            local seed_status first_status
            seed_status=$(cat "$out/apt/seed-status" 2>/dev/null || echo none)
            [[ "$seed_status" == 1 ]] || fail "the boot that unpacks the seed ended with QEMU exit status $seed_status, expected 1"
            first_status=$(cat "$out/apt/first-status" 2>/dev/null || echo none)
            [[ "$first_status" == 1 ]] || fail "the boot with apt's session ended with QEMU exit status $first_status, expected 1"
            log="$out/apt_seed/serial-clean.log"
            expect_line "^seed: Debian's tree is unpacked: [0-9]+ files "
            expect_line '^\[PASS\] kernel stack usage below the warning level$'
            log="$out/apt/serial-clean.log"
            # Without an address there is no archive to reach: said as
            # what it is, before the steps that fail for it.
            if ! grep -Eq '^MYOS_APT_NET .*[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' "$log"; then fail "the network did not come up: $(grep -a -m1 '^MYOS_APT_NET' "$log")"; fi
            expect_line "^seed: Debian's tree is unpacked already; nothing to do$"
            expect_line '^configure=0$'
            expect_line '^audit=0$'
            expect_line '^update=0$'
            expect_line '^ +Candidate: [0-9]'
            expect_line '^install=0$'
            # (after ESC and "=": the keypad sequence less sends first)
            expect_line '=a line through the pager$'
            expect_line '^/etc/apt/apt\.conf\.d$'
            expect_line '^curl-http=200$'
            expect_line '^curl-tls=200$'
            expect_line '^aptcase$'
            expect_line '^install-service=0$'
            expect_line '^sshd$'
            expect_line '^systemd-journal$'
            expect_line '^OpenSSH$'
            expect_line '^git version$'
            expect_line '^reinstall-libc6=0$'
            expect_line '^remove=0$'
            expect_line "^ls: cannot access '/usr/bin/tree': No such file or directory$"
            expect_line '^audit-after=0$'
            expect_line '^installed-packages [1-9][0-9]+$'
            expect_line '^init: the session ended \(status 0\); done$'
            expect_line '^MYOS_SEED_DONE status=0 held=0$'
            # The kernel stacks held to the suites' limit under apt's
            # work too: a failure here is said as that, not passed over.
            if ! grep -q '^\[PASS\] kernel stack usage below the warning level$' "$log"; then
                fail "the kernel stack went over the warning level under apt: $(grep -a -m1 '^MYOS_STACK_PEAK' "$log")"
            fi
            # The third boot: what was installed is there and runs.
            log="$out/apt_reboot/serial-clean.log"
            expect_line '^Status: install ok installed$'
            expect_line '=after a restart$'
            expect_line '^OpenSSH$'
            expect_line "^ls: cannot access '/usr/bin/tree': No such file or directory$"
            expect_line '^aptcase$'
            expect_line '^audit=0$'
            expect_line '^MYOS_SEED_DONE status=0 held=0$'
            if ! grep -q '^\[PASS\] kernel stack usage below the warning level$' "$log"; then
                fail "the kernel stack went over the warning level in the boot after apt: $(grep -a -m1 '^MYOS_STACK_PEAK' "$log")"
            fi
            if ! zig-out/bin/fsck-myfs --offset "$seed_myfs_offset" --length "$seed_myfs_length" "$out/apt/state.img" >"$out/apt/fsck.txt" 2>&1; then
                fail "fsck-myfs found the state volume damaged after apt: $(head -5 "$out/apt/fsck.txt" | tr '\n' ' ')"
            fi
            ;;
        debian)
            expect_status 1 # (the second boot's; the first's below)
            local install_status debian_packages
            install_status=$(cat "$out/debian/install-status" 2>/dev/null || echo none)
            [[ "$install_status" == 1 ]] || fail "the boot that installs Debian ended with QEMU exit status $install_status, expected 1"
            debian_packages=$(grep -c '\.deb$' app/userlands/debian.list)
            # The first boot: the image's list, from Debian's archive.
            log="$out/debian_install/serial-clean.log"
            if ! grep -Eq '^MYOS_APT_NET .*[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' "$log"; then fail "the network did not come up: $(grep -a -m1 '^MYOS_APT_NET' "$log")"; fi
            expect_line "^userland: Debian's tree in /var/lib/myos/userlands/debian: $debian_packages packages, [0-9]+ MiB, from http://snapshot\.debian\.org/archive/debian/[0-9TZ]+/$"
            expect_line "^userland: $debian_packages packages fetched \([0-9]+ KiB\) in [0-9.]+ s, 0 in the cache already$"
            expect_line "^userland: unpacked $debian_packages packages: "
            expect_userland_dpkg "$debian_packages"
            expect_line '^userland: apt fetches from http://snapshot\.debian\.org/archive/debian/[0-9TZ]+ \(etc/apt/sources\.list\)$'
            expect_line "^userland: Debian is installed: $debian_packages packages, by its own dpkg, in /var/lib/myos/userlands/debian\. It is the userland from the next boot on "
            expect_line '^install-status 0$'
            expect_line '^l +\+16 userland -> userlands/debian$'
            expect_line "^ls: cannot access '/usr/bin/dpkg': No such file or directory$"
            expect_line '^deb http://snapshot\.debian\.org/archive/debian/[0-9TZ]+ trixie main$'
            expect_line '^# deb http://deb\.debian\.org/debian trixie main$'
            expect_line "^ls: cannot access '/var/lib/myos/userlands/debian/usr/sbin/policy-rc.d': No such file or directory$"
            if grep -Eq '^[a-z0-9]+ /var/lib/myos/userlands/debian/(proc|sys|dev)' "$log"; then fail "a filesystem is still mounted in the tree after the install"; fi
            expect_line '^userland: Debian is installed in /var/lib/myos/userlands/debian, and /var/lib/myos/userland names it: nothing to do\.'
            expect_line '^again-status 0$'
            expect_line '^MYOS_SEED_DONE status=0 held=0$'
            expect_stack_held "in the boot that installs Debian"
            # The second: Debian, by the link alone; dpkg's database
            # whole, apt at work against the archive the sources name.
            log="$out/debian/serial-clean.log"
            expect_line '^info\(boot\): [a-z0-9]+: the userland debian \(/var/lib/myos/userlands/debian\), over the whole tree$'
            expect_line '^dash$'
            expect_line '^audit=0$'
            expect_line "^installed-packages $debian_packages of $debian_packages$"
            expect_line '^deb http://snapshot\.debian\.org/archive/debian/[0-9TZ]+ trixie main$'
            expect_line '^dns=0 [1-9]'
            expect_line '^update=0$'
            expect_line '^install=0$'
            # (after ESC and "=": the keypad sequence less sends first)
            expect_line '=a line through the pager$'
            expect_line '^userland: Debian is the userland here already '
            expect_line '^userland=1$'
            expect_line "^ls: cannot access '/usr/sbin/policy-rc.d': No such file or directory$"
            expect_line '^audit-after=0$'
            expect_line '^MYOS_SEED_DONE status=0 held=0$'
            expect_stack_held "in the boot into the installed Debian"
            if ! zig-out/bin/fsck-myfs --offset "$seed_myfs_offset" --length "$seed_myfs_length" "$out/debian/state.img" >"$out/debian/fsck.txt" 2>&1; then
                fail "fsck-myfs found the state volume damaged after the install: $(head -5 "$out/debian/fsck.txt" | tr '\n' ' ')"
            fi
            ;;
        use_after_free)
            expect_status 3
            expect_line '^PANIC: heap: freed memory at 0x[0-9a-f]+ was written to \(0x42 at offset 64 of a 128-byte block\)$'
            expect_line '^backtrace:$'
            expect_line ' [^ ]*writeAfterFree\+0x'
            if grep -q 'was not caught' "$log"; then fail "the kernel did not notice a write to freed memory"; fi
            ;;
        relro)
            # Error 0x3: protection violation on a supervisor write to a present page.
            expect_status 3
            expect_line '^\*\*\* Page fault \(vector 14, error 0x3\)$'
            expect_line '^CR2=0xffffffff[89a-f][0-9a-f]{7} \(faulting address\)$' # in the kernel image
            expect_line '^  #0 0x[0-9a-f]{16} [^ ]*writeRelocatedTable\+0x'
            if grep -q 'was not caught' "$log"; then fail "the kernel wrote to a relocated table"; fi
            ;;
        text_alias)
            expect_status 3
            expect_line '^\*\*\* Page fault \(vector 14, error 0x3\)$'
            expect_line '^CR2=0xffff8[0-9a-f]{11} \(faulting address\)$' # in the direct map
            expect_line '^  #0 0x[0-9a-f]{16} [^ ]*writeTextThroughDirectMap\+0x'
            if grep -q 'was not caught' "$log"; then fail "the kernel wrote to its own code through the direct map"; fi
            ;;
        lock_order)
            expect_status 3
            expect_line '^PANIC: spinlock: taking a condition lock while holding a timer lock \(docs/locking.md, lock order\)$'
            expect_line '^backtrace:$'
            expect_line ' [^ ]*takeLocksOutOfOrder\+0x'
            if grep -q 'was not caught' "$log"; then fail "the kernel took two locks in the wrong order"; fi
            ;;
        persist)
            expect_status 1
            # (The second boot's log is the one shown if this fails.)
            local first_log="$out/persist/serial-clean.log" first_status wrote got
            log="$out/persist_reboot/serial-clean.log"
            first_status=$(cat "$out/persist/first-status" 2>/dev/null || echo none)
            [[ "$first_status" == 1 ]] || fail "the first boot (writing) ended with QEMU exit status $first_status, expected 1"
            wrote=$(grep -aoE '^MYOS_PERSIST_WROTE [0-9a-f]{16}$' "$first_log" | cut -d' ' -f2 || true)
            got=$(grep -aoE '^MYOS_PERSIST_READ ([0-9a-f]{16}|none)$' "$log" | cut -d' ' -f2 || true)
            if [[ -z "$wrote" ]]; then
                fail "the first boot wrote nothing ($first_log)"
            elif [[ "$got" != "$wrote" ]]; then
                fail "the second boot read '$got' back, the first wrote $wrote"
            fi
            # Through the page cache: what was synced is there after the
            # reboot, what was not may be lost but damaged nothing; and
            # every crash point of the first boot's block writes keeps the
            # record (`tools/crash-replay`, ALICE's method).
            grep -aqE '^MYOS_PERSIST_CACHE_WROTE 6$' "$first_log" || fail "the first boot did not write through the page cache ($first_log)"
            got=$(grep -aoE '^MYOS_PERSIST_CACHE_READ .*$' "$log" | cut -d' ' -f2- || true)
            [[ "$got" =~ ^ok\ [67]$ ]] || fail "through the page cache the second boot read '$got', expected the synced data and record 6 or 7"
            local replayed
            if replayed=$(zig-out/bin/crash-replay "$test_disk" "$first_log" 2>&1); then
                echo "  $replayed" | head -1
            else
                fail "a crash state of the first boot's writes is inconsistent: $replayed"
            fi
            # The myfs volume: a ring-3 program wrote, renamed and synced
            # some of it in the first boot (`tests/kernel/myfs_persist.zig`);
            # the second found what was synced whole and nothing torn;
            # fsck-myfs found it whole after each boot; and every crash
            # state of the first boot's writes to it is whole too, with the
            # program's promises kept (`crash-replay --myfs`).
            grep -aqE '^MYOS_MYFS_PERSIST_WROTE 0$' "$first_log" || fail "the first boot's myfs program did not end well: $(grep -a 'MYOS_MYFS_PERSIST_WROTE' "$first_log" || echo nothing)"
            grep -aqE '^MYOS_MYFS_PERSIST_READ 0$' "$log" || fail "the second boot's myfs program found a promise broken: $(grep -a 'MYOS_MYFS_PERSIST_READ' "$log" || echo nothing)"
            # A .NET program that saves as .NET programs do (a temporary
            # file synced, then `File.Move` or `File.Replace`), if it was
            # built: its promises are among those the replay checks.
            if [[ -e zig-out/test/initrd/fixtures/dotnet-persist-static ]]; then
                grep -aqE '^MYOS_MYFS_PERSIST_NET_WROTE 0$' "$first_log" || fail "the first boot's .NET program did not end well: $(grep -a 'MYOS_MYFS_PERSIST_NET_WROTE\|dotnet-persist:' "$first_log" | tr '\n' ' ')"
                grep -aqE '^MYOS_MYFS_REC S nstate3$' "$first_log" || fail "the first boot's .NET program did not mark its last save"
                grep -aqE '^MYOS_MYFS_PERSIST_NET_READ 0$' "$log" || fail "the second boot's .NET program found something wrong: $(grep -a 'MYOS_MYFS_PERSIST_NET_READ\|dotnet-persist:' "$log" | tr '\n' ' ')"
            fi
            [[ "$(cat "$out/persist/fsck-first" 2>/dev/null)" == ok ]] || fail "fsck-myfs after the first boot: $(tr '\n' ' ' <"$out/persist/fsck-first.txt" 2>/dev/null)"
            if replayed=$(zig-out/bin/crash-replay --myfs "$myfs_offset" "$myfs_length" "$test_disk" "$first_log" 2>&1); then
                echo "  $replayed" | tail -1
            else
                fail "a crash state of the first boot's writes to the myfs volume is not whole: $(echo "$replayed" | tr '\n' ' ')"
            fi
            ;;
        image)
            expect_status 1
            # (The second boot's log is the one shown if this fails.)
            local image_first_log="$out/image/serial-clean.log" image_first_status
            log="$out/image_reboot/serial-clean.log"
            image_first_status=$(cat "$out/image/first-status" 2>/dev/null || echo none)
            [[ "$image_first_status" == 1 ]] || fail "the first boot ended with QEMU exit status $image_first_status, expected 1"
            grep -aqE '^MYOS_IMAGE_FIRST 0$' "$image_first_log" || fail "the first boot on the image: $(grep -a 'MYOS_IMAGE_FIRST' "$image_first_log" || echo nothing) ($image_first_log)"
            grep -aqE '^MYOS_IMAGE_SECOND 0$' "$log" || fail "the second boot on the image: $(grep -a 'MYOS_IMAGE_SECOND' "$log" || echo nothing)"
            ;;
        sleep_with_lock)
            expect_status 3
            expect_line '^PANIC: spinlock: assertion failed: blocking with 1 spinlocks held, not 0$'
            expect_line '^backtrace:$'
            expect_line ' [^ ]*sleepHoldingSpinlock\+0x'
            if grep -q 'was not caught' "$log"; then fail "the kernel slept while holding a spinlock"; fi
            ;;
        *)
            echo "unknown scenario: $scenario" >&2
            exit 2
            ;;
    esac

    # Whatever the scenario did to the disk, its myfs volume is whole
    # (`fsck-myfs on every image the QEMU tests leave behind`).
    if [[ -f "$out/$scenario/disk.img" ]] && ! fsck_myfs "$out/$scenario/disk.img" "$out/$scenario/fsck-myfs.txt"; then
        fail "fsck-myfs finds the myfs volume on the disk damaged: $(tr '\n' ' ' <"$out/$scenario/fsck-myfs.txt")"
    fi
    # And its FAT32 volume, which the tests write, is whole to Linux's eyes.
    if $have_fsck_fat && [[ -f "$out/$scenario/disk.img" ]] && ! fsck_fat "$out/$scenario/disk.img" "$out/$scenario/fsck-fat.txt"; then
        fail "fsck.fat finds the FAT32 volume on the disk damaged: $(tr '\n' ' ' <"$out/$scenario/fsck-fat.txt")"
    fi

    if ((${#failures[@]} > before)); then
        show_failure "$log"
    else
        echo "PASS [$scenario]"
    fi
}

all_scenarios=(tests tests_fxsave tests_smp tests_kvm hpet_off e1000e e1000e_amd usb input userdriver userdriver_amd nvme_proc virtio_gpu virgl panic panic_smp fault smap smep double_fault stack_overflow use_after_free relro text_alias lock_order sleep_with_lock persist image shell seed userland modetest desktop desktop_virtio desktop_virgl desktop_niri install reboot poweroff halt)
if [[ "${1:-}" == --except ]]; then
    # All but the ones named: CI runs the long suites in jobs of their own
    # and the rest with this, so a scenario added above is not missed.
    shift
    scenarios=()
    for s in "${all_scenarios[@]}"; do
        [[ " $* " == *" $s "* ]] || scenarios+=("$s")
    done
else
    scenarios=("$@")
    ((${#scenarios[@]})) || scenarios=("${all_scenarios[@]}")
fi
boot_short_scenarios "${scenarios[@]}"
for s in "${scenarios[@]}"; do run_scenario "$s"; done

# KASLR: the kernel reports where it was loaded in every boot. Seeing the
# same address in all of several boots means it is not being randomized.
if ((${#scenarios[@]} >= 4)); then
    scenario="kaslr"
    slides=$(for s in "${scenarios[@]}"; do grep -a -m1 '^MYOS_KERNEL_SLIDE ' "$out/$s/serial-clean.log" 2>/dev/null || true; done | sort -u | wc -l)
    if ((slides < 2)); then
        fail "the kernel was loaded at the same address in all ${#scenarios[@]} boots"
    else
        echo "PASS [kaslr]: $slides different kernel addresses in ${#scenarios[@]} boots"
    fi
fi

if [[ "${MYOS_SIMULATE_FAILURE:-}" == true ]]; then
    scenario="all"
    fail "simulated failure (MYOS_SIMULATE_FAILURE=true)"
fi

if ((${#failures[@]})); then
    echo "QEMU integration tests failed:" >&2
    printf '  %s\n' "${failures[@]}" >&2
    exit 1
fi
((${#skipped[@]})) && echo "Skipped: ${skipped[*]}"
echo "QEMU integration tests passed (${scenarios[*]})"
