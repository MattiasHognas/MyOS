#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."  # run from the repository root

# Normal build: compile and package os.iso/disk.img as before, and
#   os-install.iso, the form a release's ISO has.
# Test packaging: use prebuilt artifacts and keep all files under zig-out/test/.
# Release: build an optimized kernel that reports <version> and write
#   zig-out/release/myos-<version>.iso (MyOS alone, the one ISO: it boots
#   to MyOS's prompt from memory and installs MyOS onto a disk),
#   myos-<version>-kernel.elf (with symbols, for symbolizing backtraces)
#   and SHA256SUMS. Nothing else is written there, and nothing of
#   Debian's is in any of them.
# What makes the ISO must be the pinned versions in CI; elsewhere a
# difference is a warning (scripts/check-tools.sh).
bash scripts/check-tools.sh zig limine xorriso

mode="${1:-normal}"
iso_name="os.iso"
case "$mode" in
    normal)
        zig build
        out_dir="."
        kernel="zig-out/bin/kernel.elf"
        ;;
    --package-test)
        out_dir="zig-out/test"
        kernel="zig-out/bin/kernel-test.elf"
        ;;
    --release)
        version="${2:?Usage: $0 --release <version>}"
        # ReleaseSafe: optimized, with Zig's safety checks still on.
        zig build -Doptimize=ReleaseSafe -Dversion="$version"
        out_dir="zig-out/release"
        kernel="zig-out/bin/kernel.elf"
        iso_name="myos-$version.iso"
        rm -rf "$out_dir"
        ;;
    *) echo "Usage: $0 [--package-test | --release <version>]" >&2; exit 2 ;;
esac

LIMINE="${LIMINE:-/usr/share/limine}"
iso_root="$out_dir/iso_root"
initrd="$out_dir/initrd"
mkdir -p "$out_dir"
rm -rf "$iso_root" "$initrd"
mkdir -p "$iso_root/boot/limine" "$iso_root/EFI/BOOT"

# The layout is Linux's (the Filesystem Hierarchy Standard), with /usr
# merged as Debian 13 has it: programs in /usr/bin and /usr/sbin,
# libraries in /usr/lib, and /bin, /sbin, /lib, /lib64 links to
# usr/bin, usr/sbin, usr/lib and usr/lib64, so that paths programs have
# written into them (/bin/sh, the loader in /lib64) lead there, and
# Debian's tree laid over the image (docs/persistence.md, part three) finds its own
# layout. docs/architecture.md says what goes where.
mkdir -p "$initrd/usr/bin" "$initrd/usr/sbin" "$initrd/usr/lib" "$initrd/usr/lib64" "$initrd/etc" \
    "$initrd/home" "$initrd/root" "$initrd/opt" "$initrd/var" "$initrd/mnt" "$initrd/media" "$initrd/run"
ln -s usr/bin "$initrd/bin"
ln -s usr/sbin "$initrd/sbin"
ln -s usr/lib "$initrd/lib"
ln -s usr/lib64 "$initrd/lib64"

# MyOS's own programs, Linux programs built with Zig's standard library.
for f in zig-out/bin/bin-*; do
    name=$(basename "$f")
    cp "$f" "$initrd/usr/bin/${name#bin-}"
done
# `init`, which the kernel starts, at a path of MyOS's own that no
# package of Debian's has (src/main.zig, `init_path`): a package that
# brings an `init` of its own, or a state that hides /sbin/init, does
# not change what the machine starts. /sbin/init (Debian's place for
# it) and /usr/bin/init stay names for it, for anything that names it.
mkdir -p "$initrd/usr/lib/myos"
mv "$initrd/usr/bin/init" "$initrd/usr/lib/myos/init"
# `seed`, which unpacks Debian's first tree at the first boot (init runs
# it), beside it: a program for init alone.
mv "$initrd/usr/bin/seed" "$initrd/usr/lib/myos/seed"
ln -s ../lib/myos/init "$initrd/usr/sbin/init"
ln -s ../lib/myos/init "$initrd/usr/bin/init"
# `userland`, which brings Debian's tree from Debian's archive, there too
# (under Debian's tree it is still found, and no package of Debian's has
# that name), with /usr/bin/userland the name it is called by.
mv "$initrd/usr/bin/userland" "$initrd/usr/lib/myos/userland"
ln -s ../lib/myos/userland "$initrd/usr/bin/userland"
# `desktop`, which sets a desktop up under Debian and which init runs at
# boot while one is installed, beside it, the same way.
mv "$initrd/usr/bin/desktop" "$initrd/usr/lib/myos/desktop"
ln -s ../lib/myos/desktop "$initrd/usr/bin/desktop"
# `profiles`, which loads the kernel's table of profiles (init runs it at
# every boot; user 0 again when one changed), beside them, with
# /usr/sbin/profiles the name it is called by; the ready profiles MyOS
# brings in /usr/share/myos/profiles, and the machine's own directory,
# which wins, in /etc/myos/profiles.
mv "$initrd/usr/bin/profiles" "$initrd/usr/lib/myos/profiles"
ln -s ../lib/myos/profiles "$initrd/usr/sbin/profiles"
mkdir -p "$initrd/usr/share/myos/profiles" "$initrd/etc/myos/profiles"
cp -r app/profiles/. "$initrd/usr/share/myos/profiles/"
# `login`, which gives a person a session on a terminal, beside them,
# with /usr/sbin/login the name user 0 calls it by (Debian's own login,
# where it is installed, is /usr/bin/login, and not used).
mv "$initrd/usr/bin/login" "$initrd/usr/lib/myos/login"
ln -s ../lib/myos/login "$initrd/usr/sbin/login"

# Limine, as `myos-install` puts it on a disk: its UEFI program, its
# BIOS stages (limine-bios-hdd.bin: the boot sector and the second stage,
# as `limine bios-install` writes them) and the BIOS's third stage.
# limine-bios-hdd.bin is not one of the files Limine ships beside its
# tool (the tool carries it), so it is taken from what the pinned tool
# writes: onto a disk image of a BIOS boot partition alone, whose block 0
# is the boot sector and whose first 64 KiB the second stage (the rest
# must be zeros; `myos-install` writes the whole partition, zeros after
# the stage, as the tool leaves it).
mkdir -p "$initrd/usr/lib/myos/boot"
cp "$LIMINE/BOOTX64.EFI" "$LIMINE/limine-bios.sys" "$initrd/usr/lib/myos/boot/"
bios_tmp="$(mktemp -d)"
zig-out/bin/mkgpt --size 4M "$bios_tmp/disk.img" bios-boot:2048:4095:bios >/dev/null
limine bios-install --quiet "$bios_tmp/disk.img"
if [[ "$(dd if="$bios_tmp/disk.img" bs=512 skip=2176 count=1920 status=none | tr -d '\0' | wc -c)" != 0 ]]; then
    echo "build.sh: Limine's second stage is larger than 64 KiB: limine-bios-hdd.bin would be cut short" >&2
    rm -rf "$bios_tmp"
    exit 1
fi
{
    dd if="$bios_tmp/disk.img" bs=512 count=1 status=none
    dd if="$bios_tmp/disk.img" bs=512 skip=2048 count=128 status=none
} >"$initrd/usr/lib/myos/boot/limine-bios-hdd.bin"
rm -rf "$bios_tmp"

# The drivers that run as processes (src/kernel/driver_programs.zig): the
# kernel finds them here, reads what each matches from its `.myos_driver`
# section, and starts one for each device that can be handed to a process.
mkdir -p "$initrd/usr/lib/myos/drivers"
for f in zig-out/bin/driver-*.elf; do
    name=$(basename "$f" .elf)
    cp "$f" "$initrd/usr/lib/myos/drivers/${name#driver-}"
done
# The firmware those drivers load, from upstream linux-firmware at a
# pinned commit (scripts/fetch-firmware.sh), with its licence beside it:
# the RTL8922AE's only (NVIDIA's GSP firmware is fetched for the host
# tests, and by the machine that uses it: docs/using.md). Without a
# network the image is built without it, with a warning: only the driver
# that needs it fails. Not in the test image, which has no use for it.
if [[ "$mode" != --package-test ]]; then
    if bash scripts/fetch-firmware.sh >/dev/null; then
        mkdir -p "$initrd/usr/lib/firmware"
        cp -r firmware/rtw89 "$initrd/usr/lib/firmware/"
        # NVIDIA's too where the builder asks (MYOS_NVIDIA_FIRMWARE=1),
        # for trying its driver on a card given to QEMU without an
        # installation first (docs/using.md): 61 MiB, never in a release.
        if [[ "${MYOS_NVIDIA_FIRMWARE:-0}" == 1 ]]; then
            [[ "$mode" == normal ]] || { echo "MYOS_NVIDIA_FIRMWARE=1 is for the plain build only, not $mode" >&2; exit 1; }
            cp -r firmware/nvidia "$initrd/usr/lib/firmware/"
        fi
    else
        echo "warning: could not fetch the device firmware (scripts/fetch-firmware.sh): the RTL8922AE's driver will not start" >&2
    fi
fi
# The CA bundle MyOS's own fetcher checks https:// against (Mozilla's
# roots as curl publishes them, pinned by scripts/fetch-ca-bundle.sh),
# with its licence beside it, at Linux's path: in every image. Debian's
# ca-certificates writes its own there, in Debian's tree, which lies over
# the image's while Debian is the userland. Without a network the image
# is built without it, with a warning, but never a release.
if bash scripts/fetch-ca-bundle.sh >/dev/null; then
    mkdir -p "$initrd/etc/ssl/certs"
    cp certs/ca-certificates.crt certs/LICENSE.ca-certificates.txt "$initrd/etc/ssl/certs/"
elif [[ "$mode" == --release ]]; then
    echo "build.sh: could not fetch the CA bundle (scripts/fetch-ca-bundle.sh): a release must have it" >&2
    exit 1
else
    echo "warning: could not fetch the CA bundle (scripts/fetch-ca-bundle.sh): https:// cannot be fetched" >&2
fi

printf 'Welcome to MyOS!\n' > "$initrd/etc/motd"
# The accounts: root, whose password is in /etc/shadow (`x`), which the
# image does not have: the console's `login` has one chosen at the first
# login, and `myos-install` writes the installed system's. C libraries
# look users up here (`getpwuid`): the .NET runtime does, for a named
# Mutex.
printf 'root:x:0:0:root:/root:/bin/sh\n' > "$initrd/etc/passwd"
printf 'root:x:0:\n' > "$initrd/etc/group"
# Names of hosts: this file first, then the name server of
# /etc/resolv.conf, which the kernel makes from what the network was told
# (DHCP); glibc reads the order here.
printf 'passwd: files\ngroup: files\nhosts: files dns\n' > "$initrd/etc/nsswitch.conf"
# The machine's own name (`uname`'s) as Debian's installer writes it:
# `sudo` and others look their host up and complain without it.
printf '127.0.0.1 localhost\n127.0.1.1 myos\n' > "$initrd/etc/hosts"
printf 'myos\n' > "$initrd/etc/hostname"
# The C library dynamically linked Linux programs expect on the system:
# the loader and shared libraries of scripts/fetch-sysroot.sh, fetched the
# first time (and checked against pinned checksums) so that a program
# built with plain gcc or cargo runs without anything else to do. Without
# a network the image is built without them, with a warning. Never in a
# release image: nothing of Debian's is published (passing them on has
# licence terms of its own, see that script). On a released MyOS the C
# library is Debian's own, brought by `userland install debian`.
if [[ "$mode" != --release ]]; then
    # Every build asks the script, which does nothing when the stamp in
    # sysroot/.complete is the pinned list's, and fetches again when it
    # is not: a sysroot of an older list (one without libresolv.so.2,
    # copied from another checkout) was taken as it was while any stamp
    # was there. Without a network an older one stays, with the warning.
    bash scripts/fetch-sysroot.sh >/dev/null || echo "warning: could not fetch the C library (scripts/fetch-sysroot.sh): dynamically linked programs will not start, or find an older library" >&2
    if [[ -f sysroot/.complete ]]; then
        # Where Debian has them: the libraries and the loader in
        # /usr/lib/x86_64-linux-gnu, and the loader's name in /usr/lib64
        # (which /lib64 is) a link to it.
        mkdir -p "$initrd/usr/lib/x86_64-linux-gnu"
        cp sysroot/lib/x86_64-linux-gnu/* "$initrd/usr/lib/x86_64-linux-gnu/"
        cp sysroot/lib64/ld-linux-x86-64.so.2 "$initrd/usr/lib/x86_64-linux-gnu/"
        ln -s ../lib/x86_64-linux-gnu/ld-linux-x86-64.so.2 "$initrd/usr/lib64/ld-linux-x86-64.so.2"
    fi
fi
if [[ "$mode" == --package-test ]]; then
    # User-mode test programs: zig-out/bin/test-<name>.elf -> /test/<name>
    mkdir -p "$initrd/test"
    # A file of about 100 KiB with known contents, for tests that map or
    # read something larger than a page: "1\n2\n3\n...".
    seq 1 20000 >"$initrd/test/data"
    for f in zig-out/bin/test-*.elf; do
        name="$(basename "$f" .elf)"
        cp "$f" "$initrd/test/${name#test-}"
    done
    # Programs for Linux built from tests/fixtures/src with other
    # toolchains (tests/fixtures/build.sh, which builds what this machine
    # has toolchains for, and only when something changed): /fixtures/<name>.
    # Only in test images: they are not MyOS's to hand out.
    # MYOS_FIXTURES_PREBUILT=1 takes tests/fixtures/bin as it is, without
    # building or checking it: CI builds the fixtures once, in its setup
    # job, and its build jobs have no toolchains for them.
    [[ "${MYOS_FIXTURES_PREBUILT:-}" == 1 ]] || bash tests/fixtures/build.sh >/dev/null
    mkdir -p "$initrd/fixtures"
    cp -r tests/fixtures/bin/. "$initrd/fixtures/"
    rm -rf "$initrd/fixtures/.stamp" "$initrd/fixtures/debian"
    # Debian's programs for the compatibility checks (`script`, tmux,
    # busybox: tests/fixtures/debian) where Debian installs them, beside
    # the C library they are linked against.
    if [[ -d tests/fixtures/bin/debian ]]; then
        cp -a tests/fixtures/bin/debian/. "$initrd/"
    fi
    # The checks those programs run (tests/compat): /test/compat/<name>.sh
    mkdir -p "$initrd/test/compat"
    cp tests/compat/*.sh "$initrd/test/compat/"
    # The test image's accounts, root and `test`, with passwords the
    # QEMU scenarios log in with at the console (tests/image/passwords).
    # A release's image has root without a password: the console's login
    # has one chosen (docs/decisions.md, "A login on the console").
    cp tests/image/etc/passwd tests/image/etc/group tests/image/etc/shadow "$initrd/etc/"
    chmod 600 "$initrd/etc/shadow"
fi
# Anything else the image is to hold: the tree under MYOS_INITRD_EXTRA is
# copied over the root, so <dir>/app/hello becomes /app/hello. This is how
# a program built elsewhere (a `dotnet publish` folder, say) gets into an
# image until there is a disk to copy it to.
if [[ -n "${MYOS_INITRD_EXTRA:-}" ]]; then
    cp -rL "$MYOS_INITRD_EXTRA"/. "$initrd/"
fi
# In name order, so that every machine builds the same image (the order
# of a directory listing otherwise comes from the build machine's own
# filesystem).
tar --format=ustar --sort=name -cf "$iso_root/boot/initrd.tar" -C "$initrd" .

# Limine config always refers to /boot/kernel.elf.
cp "$kernel" "$iso_root/boot/kernel.elf"
# MYOS_KASLR=no loads the kernel at its link address, for debuggers, which
# read symbol addresses from the ELF file (docs/debugging.md).
if [[ "${MYOS_KASLR:-yes}" == no ]]; then
    sed 's/kaslr: yes/kaslr: no/' limine.conf >"$iso_root/boot/limine/limine.conf"
else
    cp limine.conf "$iso_root/boot/limine/limine.conf"
fi
cp "$LIMINE"/limine-{bios.sys,bios-cd.bin,uefi-cd.bin} "$iso_root/boot/limine/"
cp "$LIMINE/BOOTX64.EFI" "$iso_root/EFI/BOOT/"

# The state is laid over the whole tree (src/kernel/fs/overlay.zig), and
# /var, /home and /root are the machine's own: the image has them empty,
# so that nothing of the image shows among what the machine wrote there.
for d in var home root; do
    if [[ -n "$(ls -A "$initrd/$d")" ]]; then
        echo "build.sh: the image's /$d must be empty: it holds $(ls -A "$initrd/$d" | tr '\n' ' ')" >&2
        exit 1
    fi
done

# The NVMe disk scripts/run-qemu.sh starts the machine with: a partition
# "root" (128 MiB) holding the system's image, the same tree as the initrd,
# as an EROFS volume, and a partition "state" (126 MiB) holding a myfs
# volume, the machine's own files. The kernel's command line (limine.conf)
# names both: the image becomes the root and the state is laid over the
# whole of it (src/kernel/fs/sysdisk.zig). The disk and its
# state are made once and kept; the image is written again by every build.
# A disk.img without that partition table (an older one, or the user's
# own) is left alone, and the system runs from the initrd.
if [[ "$mode" == normal ]]; then
    if [[ ! -f disk.img ]]; then
        # 256 MiB, or MYOS_DISK_GIB whole GiB where the state is to hold
        # more (a Debian userland): the image's partition stays as it is,
        # the state has the rest.
        disk_sectors=524288
        if [[ -n "${MYOS_DISK_GIB:-}" ]]; then
            [[ "$MYOS_DISK_GIB" =~ ^[1-9][0-9]{0,2}$ ]] || { echo "MYOS_DISK_GIB=$MYOS_DISK_GIB is no whole number of GiB (1 to 999)" >&2; exit 1; }
            disk_sectors=$((MYOS_DISK_GIB * 2097152))
        fi
        state_last=$((disk_sectors - 2049))
        zig-out/bin/mkgpt --size "$((disk_sectors / 2048))M" disk.img root:2048:264191 "state:264192:$state_last"
        zig-out/bin/mkfs-myfs --offset 135266304 --length "$(((state_last - 264191) * 512))" --time "$(date +%s)" disk.img
    fi
    # (Its first partition is "root", at the blocks above: the entry's first
    # and last block, and its name in UTF-16.)
    if [[ "$(od -An -tu8 -j1056 -N16 disk.img | tr -s ' ')" == " 2048 264191" && "$(dd if=disk.img bs=1 skip=1080 count=10 2>/dev/null | tr -d '\0')" == root ]]; then
        zig-out/bin/mkerofs --offset 1048576 --length 134217728 --label root --host-modes disk.img "$initrd"
    fi
fi

# The ISO of $iso_root as it is, at $1, bootable through the BIOS and UEFI.
make_iso() {
    xorriso -as mkisofs -R -r -J \
        -b boot/limine/limine-bios-cd.bin \
        -no-emul-boot -boot-load-size 4 -boot-info-table -hfsplus \
        -apm-block-size 2048 --efi-boot boot/limine/limine-uefi-cd.bin \
        -efi-boot-part --efi-boot-image --protective-msdos-label \
        "$iso_root" -o "$1"
    limine bios-install "$1"
}

# The image a second way, the one MyOS is installed from
# (`myos-install`), which is the form of a release's ISO: the system's
# image as an EROFS volume the boot loader
# puts in memory (system.erofs, the kernel's /dev/boot-image) and the
# root mounted from it (`root=boot-image`), beside an archive of only
# what the kernel reads before it mounts its root (its drivers). So the
# tree is on the ISO and in memory once. No state: a disk's partitions
# are not named, so the disk MyOS is installed onto is not in use.
# At $1, from $iso_root (whose kernel and Limine files it shares).
make_install_iso() {
    local root="$out_dir/install_root"
    rm -rf "$root"
    mkdir -p "$root"
    cp -r "$iso_root/." "$root/"
    rm -f "$root/boot/seed.tar"
    tar --format=ustar --sort=name -cf "$root/boot/initrd.tar" -C "$initrd" ./usr/lib/myos/drivers
    zig-out/bin/mkerofs --size 4G --fit --label root --host-modes "$root/boot/system.erofs" "$initrd"
    sed -e 's/^\( *cmdline:\).*/\1 root=boot-image/' -e '/seed\.tar/d' "$iso_root/boot/limine/limine.conf" >"$root/boot/limine/limine.conf"
    printf '    module_path: boot():/boot/system.erofs\n' >>"$root/boot/limine/limine.conf"
    local saved="$iso_root"
    iso_root="$root"
    make_iso "$1"
    iso_root="$saved"
    rm -rf "$root"
}
# A release has one ISO, and it is of that form: MyOS alone, which boots
# to its prompt from memory, with no disk's partitions named, and
# installs MyOS onto a disk. The other builds make both: os.iso, which
# boots from its initrd with the whole tree in it and names a disk's
# partitions (the developer's disk.img, the tests' disk), and
# os-install.iso, the release's form, which the QEMU scenario `install`
# boots.
if [[ "$mode" == --release ]]; then
    make_install_iso "$out_dir/$iso_name"
else
    make_iso "$out_dir/$iso_name"
    make_install_iso "$out_dir/os-install.iso"
fi

# The test image a second time, with Debian's first tree beside it (the
# seed: a module the boot loader puts in memory, as the initrd is;
# docs/development.md), for the QEMU scenario `seed`:
# zig-out/test/os-seed.iso. The seed is the one scripts/fetch-seed.sh
# fetched and checked, or the tar archive MYOS_SEED names (a stand-in, to
# try the scenario with). With neither there is no such image, and the
# scenario is skipped. Its command line names the userland the seed is
# unpacked into and laid over the root (`userland=debian`:
# src/kernel/fs/sysdisk.zig) and asks init to unpack it (`-- seed`:
# app/bin/init.zig); a release's image has neither, nor a seed.
if [[ "$mode" == --package-test ]]; then
    seed="${MYOS_SEED:-zig-out/seed/seed.tar}"
    rm -f "$out_dir/os-seed.iso"
    if [[ -f "$seed" ]]; then
        cp "$seed" "$iso_root/boot/seed.tar"
        conf="$iso_root/boot/limine/limine.conf"
        cp "$conf" "$conf.plain"
        sed -i -E 's/^(    cmdline: .*)$/\1 userland=debian -- seed/' "$conf"
        printf '    module_path: boot():/boot/seed.tar\n' >>"$conf"
        make_iso "$out_dir/os-seed.iso"
        mv "$conf.plain" "$conf"
        rm "$iso_root/boot/seed.tar"
    fi
fi

if [[ "$mode" == --release ]]; then
    cp "$kernel" "$out_dir/myos-$version-kernel.elf"
    rm -rf "$iso_root" "$initrd" # only the release files stay in $out_dir
    (cd "$out_dir" && sha256sum myos-* >SHA256SUMS)
    # What a release is: these three files and no other.
    if [[ "$(cd "$out_dir" && LC_ALL=C ls | tr '\n' ' ')" != "SHA256SUMS myos-$version-kernel.elf myos-$version.iso " ]]; then
        echo "build.sh: $out_dir holds something a release does not have: $(ls "$out_dir" | tr '\n' ' ')" >&2
        exit 1
    fi
    echo "release files in $out_dir:"
    ls -l "$out_dir"
fi
