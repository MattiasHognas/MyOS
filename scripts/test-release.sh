#!/usr/bin/env bash
# Test a release as it is published: the files scripts/build.sh --release
# writes, and its one ISO booted in QEMU with the release kernel (the
# QEMU scenarios boot the test kernel), an empty disk beside it.
#
# 1. The files: myos-<version>.iso, myos-<version>-kernel.elf and
#    SHA256SUMS, no other, and the checksums right. On the ISO: the
#    kernel, Limine, the system's image (boot/system.erofs) and an initrd
#    of only the drivers; no seed; a command line that names the image in
#    memory as the root and no disk's partition, state or userland.
# 2. That very ISO booted with an empty disk: it comes to MyOS's prompt
#    and says that it runs from memory; nothing of Debian's is there (no
#    dpkg, no C library: a dynamically linked program put in the image
#    for this, with MYOS_INITRD_EXTRA, cannot start, and the shell says
#    so); `userland install debian` refuses, since nothing would be kept;
#    `myos-install` installs MyOS onto the disk.
# 3. The disk alone, without the ISO: the prompt again, the state laid
#    over the image, a file written and read back, and no word of memory.
#
# The lines are typed into the shell over the serial line. Debian
# installed from the prompt of the installed disk, and `apt` there, are
# the QEMU scenarios `userland` (CI, from a served copy of the archive)
# and `debian` (by hand, from Debian's own).
#
# Needs what scripts/build.sh needs, QEMU, and the dynamically linked
# fixture (tests/fixtures/build.sh).
#
# Usage: scripts/test-release.sh       (exit 0 when it passes)
# Logs: zig-out/test/release/*.log
set -euo pipefail
cd "$(dirname "$0")/.."

program=tests/fixtures/bin/glibc-hello-dynamic
[[ -x "$program" ]] || bash tests/fixtures/build.sh >/dev/null
[[ -x "$program" ]] || { echo "release test: no $program (needs a C toolchain)" >&2; exit 2; }

version=0.0.0-test
out=zig-out/test/release
rel=zig-out/release
rm -rf "$out"
# The release build leaves zig-out/bin built for release (the test
# programs too); the ordinary build again afterwards, as the other
# commands expect it.
trap 'zig build >/dev/null 2>&1 || true' EXIT
mkdir -p "$out/extra/opt"
cp "$program" "$out/extra/opt/hello"
MYOS_INITRD_EXTRA="$out/extra" bash scripts/build.sh --release "$version" >"$out/build.log" 2>&1 || { cat "$out/build.log" >&2; exit 1; }
iso="$rel/myos-$version.iso"
disk="$out/disk.img"

failed=0
fail() {
    echo "FAIL: $*" >&2
    failed=1
}

# 1. The release's files, and what is on the ISO.
files="$(cd "$rel" && LC_ALL=C ls | tr '\n' ' ')"
[[ "$files" == "SHA256SUMS myos-$version-kernel.elf myos-$version.iso " ]] || fail "the release's files are: $files"
(cd "$rel" && sha256sum -c --quiet SHA256SUMS) || fail "SHA256SUMS does not fit the files"
[[ "$(grep -c . "$rel/SHA256SUMS")" == 2 ]] || fail "SHA256SUMS names other than the ISO and the kernel"
on_iso="$(xorriso -indev "$iso" -find / -type f 2>/dev/null | tr -d "'" | LC_ALL=C sort | tr '\n' ' ')"
want_on_iso="/EFI/BOOT/BOOTX64.EFI /boot/initrd.tar /boot/kernel.elf /boot/limine/limine-bios-cd.bin /boot/limine/limine-bios.sys /boot/limine/limine-uefi-cd.bin /boot/limine/limine.conf /boot/system.erofs "
[[ "$on_iso" == "$want_on_iso" ]] || fail "the ISO holds: $on_iso"
xorriso -osirrox on -indev "$iso" -extract /boot/limine/limine.conf "$out/limine.conf" -extract /boot/initrd.tar "$out/initrd.tar" >/dev/null 2>&1 || fail "the ISO's files cannot be read"
chmod u+w "$out/limine.conf" "$out/initrd.tar" 2>/dev/null || true
[[ "$(sed -n 's/^ *cmdline: *//p' "$out/limine.conf")" == "root=boot-image" ]] || fail "the ISO's command line is: $(grep cmdline "$out/limine.conf")"
if tar -tf "$out/initrd.tar" | grep -v '^\./$' | grep -qv '^\./drivers/'; then fail "the ISO's initrd holds more than the drivers: $(tar -tf "$out/initrd.tar" | tr '\n' ' ')"; fi
echo "release test: myos-$version.iso is $(stat -c %s "$iso") bytes"

# Wait (up to $3 seconds) until the serial log $1 ends with the shell's
# prompt ("$ ") and has grown past $2 bytes: the shell asks for a line,
# and it is not the prompt the last line was typed at.
wait_for_prompt() {
    local raw="$1" typed_at="$2" tries=$(($3 * 20))
    while ((tries-- > 0)); do
        if (($(stat -c %s "$raw" 2>/dev/null || echo 0) > typed_at)) &&
            [[ "$(tail -c 2 "$raw")" == '$ ' ]]; then
            return 0
        fi
        sleep 0.05
    done
    return 0
}

# Boot the machine (from the ISO $1, or with `none` from the disk alone),
# type the lines after $2 into the shell, each when it asks for one, and
# log the serial line to $2. The last line typed is `poweroff`; QEMU is
# ended after a while if the machine is not (the checks read the log).
run() {
    local from="$1" log="$2" keys="$out/keys.fifo" pid typed_at line
    shift 2
    local -a media=() index=(",bootindex=1")
    if [[ "$from" != none ]]; then
        media=(-cdrom "$from" -boot d)
        index=("")
    fi
    rm -f "$keys"
    mkfifo "$keys"
    : >"$log.raw"
    timeout 300s qemu-system-x86_64 \
        -machine q35 -cpu max -smp 2 -m 256M "${media[@]}" \
        -drive file="$disk",if=none,id=target,format=raw \
        -device "nvme,serial=myos-target,drive=target${index[0]}" \
        -netdev user,id=net0,ipv6=off -device virtio-net-pci,netdev=net0 \
        -display none -monitor none -serial stdio -no-reboot <"$keys" >"$log.raw" 2>&1 &
    pid=$!
    exec 3>"$keys"
    wait_for_prompt "$log.raw" 0 "${MYOS_BOOT_WAIT:-60}"
    for line in "$@" poweroff; do
        typed_at=$(stat -c %s "$log.raw")
        printf '%s\r' "$line" >&3
        [[ "$line" == poweroff ]] || wait_for_prompt "$log.raw" "$typed_at" 120
    done
    local waited=0
    while kill -0 "$pid" 2>/dev/null && ((waited++ < 400)); do sleep 0.05; done
    exec 3>&-
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    rm -f "$keys"
    tr -d '\r' <"$log.raw" >"$log"
    if grep -q '^PANIC' "$log"; then fail "the kernel panicked ($log)"; fi
}
expect() {
    grep -Eq -- "$2" "$1" || fail "missing in $1: $2"
}

# 2. The ISO, with an empty disk (4 GiB, sparse).
truncate -s 4G "$disk"
log="$out/iso.log"
run "$iso" "$log" \
    'ls /usr/bin/dpkg /usr/lib/x86_64-linux-gnu' \
    'ls /opt/hello' \
    '/opt/hello from-release' \
    'userland install debian' \
    'echo status $?' \
    'myos-install --disk nvme0n1 --yes-erase' \
    'echo status $?'
expect "$log" "MyOS $version"
expect "$log" '^MyOS runs from memory: nothing written here is kept'
if grep -q '^argv\[1\]=from-release$' "$log"; then fail "a dynamically linked program ran from the ISO: it has a C library"; fi
expect "$log" "^ls: cannot access '/usr/bin/dpkg': "
expect "$log" "^ls: cannot access '/usr/lib/x86_64-linux-gnu': "
expect "$log" '^/opt/hello$' # the program is there; what it names is not
expect "$log" '^sh: /opt/hello: '
expect "$log" '^userland: MyOS runs from memory here '
expect "$log" '^status 1$'
expect "$log" '^MyOS is installed on nvme0n1\. '
expect "$log" '^status 0$'

# 3. The disk alone.
log="$out/disk.log"
run none "$log" \
    'cat /proc/mounts' \
    'echo kept-on-the-disk > /root/mark' \
    'cat /root/mark'
expect "$log" "MyOS $version"
expect "$log" '^overlay / overlay '
expect "$log" '^kept-on-the-disk$'
if grep -q '^MyOS runs from memory' "$log"; then fail "the installed disk says it runs from memory ($log)"; fi

((failed == 0)) && echo "release test: passed"
exit "$failed"
