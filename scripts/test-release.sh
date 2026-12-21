#!/usr/bin/env bash
# Test a release as scripts/build.sh --release makes it: the files it
# writes, and its one ISO booted in QEMU with the release kernel (the
# QEMU scenarios boot the test kernel), an empty disk beside it. Built
# here with one program more in its image (MYOS_INITRD_EXTRA: the
# dynamically linked program of 2.), so the ISO booted is not byte for
# byte the one a release publishes: everything else on it is the same.
#
# 1. The files: myos-<version>.iso, myos-<version>-kernel.elf and
#    SHA256SUMS, no other, and the checksums right. On the ISO: the
#    kernel, Limine, the system's image (boot/system.erofs) and an initrd
#    of only the drivers; no seed; a command line that names the image in
#    memory as the root and no disk's partition, state or userland.
# 2. That ISO booted with an empty disk: it comes to MyOS's prompt (its
#    console logs root in without a password) and says that it runs
#    from memory; nothing of Debian's is there (no
#    dpkg, no C library: a dynamically linked program put in the image
#    for this, with MYOS_INITRD_EXTRA, cannot start, and the shell says
#    so); `userland install debian` refuses, since nothing would be kept;
#    `myos-install` installs MyOS onto the disk, with root's password
#    from a file.
# 3. The disk alone, without the ISO: root logs in at the console with
#    that password, the state laid over the image, a file written and
#    read back, and no word of memory.
#
# 4. The disk again, with the network: `userland install debian` at its
#    prompt installs Debian with Debian's own dpkg, from the host (the
#    seed's packages made into .deb files again and served, as the QEMU
#    scenario `userland` has them: Debian's archive is not asked), and
#    makes it the userland of the next boot.
# 5. The disk once more: root logs in with the same password, carried
#    into Debian's tree, and the shell is Debian's, dpkg has every package
#    installed, the file from 3. is there, the dynamically linked program
#    of 2. runs now, and `apt` installs a package by name from the host
#    (a small one made here, with one it depends on), which runs.
#
# So one run takes a release's ISO (with that one program more) from an
# empty disk to a program `apt` installed. 4. and 5. need the seed
# (zig-out/seed/seed.tar, scripts/fetch-seed.sh; MYOS_SEED names
# another): without one they are left out, saying so, which is a failure
# with MYOS_SEED_REQUIRED=1. They take 1 min 43 s under the emulator on
# a development machine (2026-12-09), nearly all of it dpkg in 4.;
# MYOS_RELEASE_TIMEOUT is the limit of each of the two boots, and of a
# line in them, in seconds (900).
#
# The lines are typed into the shell over the serial line. The same from
# Debian's own archive is the QEMU scenario `debian`, run by hand; the
# scenario `userland` has more cases of it, with the test kernel.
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
serve_pid="" # (the host's server of packages, where there is a seed)
trap '[[ -z "$serve_pid" ]] || kill "$serve_pid" 2>/dev/null || true; zig build >/dev/null 2>&1 || true' EXIT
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
if tar -tf "$out/initrd.tar" | grep -qv '^\./usr/lib/myos/drivers/'; then fail "the ISO's initrd holds more than the drivers: $(tar -tf "$out/initrd.tar" | tr '\n' ' ')"; fi
echo "release test: myos-$version.iso is $(stat -c %s "$iso") bytes"

# Wait (up to $3 seconds) until the serial log $1 ends with the shell's
# prompt ("$ ", or "# " of Debian's shell) and has grown past $2 bytes:
# the shell asks for a line, and it is not the prompt the last line was
# typed at.
wait_for_prompt() {
    local raw="$1" typed_at="$2" tries=$(($3 * 20))
    while ((tries-- > 0)); do
        if (($(stat -c %s "$raw" 2>/dev/null || echo 0) > typed_at)) &&
            [[ "$(tail -c 2 "$raw")" == '$ ' || "$(tail -c 2 "$raw")" == '# ' ]]; then
            return 0
        fi
        sleep 0.05
    done
    return 0
}

# Wait (up to $4 seconds) until the serial log $1 ends with the text $3
# (what `login` asks) and has grown past $2 bytes.
wait_for_text() {
    local raw="$1" typed_at="$2" text="$3" tries=$(($4 * 20))
    while ((tries-- > 0)); do
        if (($(stat -c %s "$raw" 2>/dev/null || echo 0) > typed_at)) &&
            [[ "$(tail -c "${#text}" "$raw")" == "$text" ]]; then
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
# Where `login` is set ("NAME PASSWORD"), the console's login is answered
# with it first: the ISO's live system logs root in itself, the installed
# disk asks.
# The machine's memory is $run_mem, a line is waited for $line_wait
# seconds, and the whole boot is ended after $run_limit.
run_mem=256M run_limit=300 line_wait=120 login=""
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
    timeout "${run_limit}s" qemu-system-x86_64 \
        -machine q35 -cpu max -smp 2 -m "$run_mem" "${media[@]}" \
        -device intel-iommu,intremap=off \
        -drive file="$disk",if=none,id=target,format=raw \
        -device "nvme,serial=myos-target,drive=target${index[0]}" \
        -netdev user,id=net0,ipv6=off -device virtio-net-pci,netdev=net0,disable-legacy=on,iommu_platform=on \
        -display none -monitor none -serial stdio -no-reboot <"$keys" >"$log.raw" 2>&1 &
    pid=$!
    exec 3>"$keys"
    typed_at=0
    if [[ -n "$login" ]]; then
        wait_for_text "$log.raw" 0 "login: " "${MYOS_BOOT_WAIT:-60}"
        typed_at=$(stat -c %s "$log.raw")
        printf '%s\r' "${login%% *}" >&3
        wait_for_text "$log.raw" "$typed_at" "Password: " 60
        typed_at=$(stat -c %s "$log.raw")
        printf '%s\r' "${login#* }" >&3
    fi
    wait_for_prompt "$log.raw" "$typed_at" "${MYOS_BOOT_WAIT:-60}"
    for line in "$@" poweroff; do
        typed_at=$(stat -c %s "$log.raw")
        printf '%s\r' "$line" >&3
        [[ "$line" == poweroff ]] || wait_for_prompt "$log.raw" "$typed_at" "$line_wait"
    done
    local waited=0
    while kill -0 "$pid" 2>/dev/null && ((waited++ < 400)); do sleep 0.05; done
    exec 3>&-
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    rm -f "$keys"
    # (Without the terminal's escapes: bash, root's shell under Debian,
    # sends some around each line, as `test-qemu.sh` takes them off.)
    tr -d '\r' <"$log.raw" | sed -E 's/\x1b\[[0-9;?]*[a-zA-Z]//g' >"$log"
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
    'ls /usr/lib/firmware/rtw89/rtw8922a_fw-4.bin' \
    'ls /usr/lib/firmware/rtw89/LICENCE.rtlwifi_firmware.txt' \
    'ls /usr/lib/firmware/nvidia' \
    'ls /etc/ssl/certs/ca-certificates.crt' \
    'ls /etc/ssl/certs/LICENSE.ca-certificates.txt' \
    '/opt/hello from-release' \
    'userland install debian' \
    'echo status $?' \
    'echo release-pw > /tmp/pw' \
    'myos-install --disk nvme0n1 --yes-erase --root-password-file /tmp/pw' \
    'echo status $?'
expect "$log" "MyOS $version"
expect "$log" '^MyOS runs from memory: nothing written here is kept'
expect "$log" ' login: root \(automatic login\)$'
if grep -q '^argv\[1\]=from-release$' "$log"; then fail "a dynamically linked program ran from the ISO: it has a C library"; fi
expect "$log" "^ls: cannot access '/usr/bin/dpkg': "
expect "$log" "^ls: cannot access '/usr/lib/x86_64-linux-gnu': "
expect "$log" '^/opt/hello$' # the program is there; what it names is not
# The device firmware, upstream's, ships with its licence beside it.
expect "$log" '^/usr/lib/firmware/rtw89/rtw8922a_fw-4\.bin$'
expect "$log" '^/usr/lib/firmware/rtw89/LICENCE\.rtlwifi_firmware\.txt$'
# NVIDIA's GSP firmware does not: the machine fetches it.
expect "$log" "^ls: cannot access '/usr/lib/firmware/nvidia': "
# The CA bundle MyOS's own fetcher checks https:// against, Mozilla's
# roots, with its licence beside it, at Linux's path.
expect "$log" '^/etc/ssl/certs/ca-certificates\.crt$'
expect "$log" '^/etc/ssl/certs/LICENSE\.ca-certificates\.txt$'
expect "$log" '^sh: /opt/hello: '
expect "$log" '^userland: MyOS runs from memory here '
expect "$log" '^status 1$'
expect "$log" "^  root's password: in the state's /etc/shadow\$"
expect "$log" '^MyOS is installed on nvme0n1\. '
expect "$log" '^status 0$'

# 3. The disk alone: root logs in with the password the install set.
login="root release-pw"
log="$out/disk.log"
run none "$log" \
    'cat /proc/mounts' \
    'echo kept-on-the-disk > /root/mark' \
    'cat /root/mark'
expect "$log" "MyOS $version"
expect "$log" '^overlay / overlay '
expect "$log" '^kept-on-the-disk$'
if grep -q '^MyOS runs from memory' "$log"; then fail "the installed disk says it runs from memory ($log)"; fi

# 4. and 5. Debian from the prompt of the installed disk, and `apt` in
# it: with a seed, whose packages the host makes into .deb files again
# and serves (scripts/test-archives.sh, as the QEMU scenario `userland`).
seed="${MYOS_SEED:-zig-out/seed/seed.tar}"
if [[ ! -f "$seed" ]]; then
    if [[ "${MYOS_SEED_REQUIRED:-}" == 1 ]]; then
        fail "there is no seed ($seed: scripts/fetch-seed.sh fetches it), so Debian was not installed on the disk"
    else
        echo "release test: no seed (scripts/fetch-seed.sh fetches it): Debian is not installed on the disk, and apt not run"
    fi
else
    . scripts/test-archives.sh
    served="$out/archive"
    mkdir -p "$served"
    if ! make_apt_archive "$served" || ! make_seed_archive "$served"; then
        fail "the packages to serve could not be made ($(tail -1 "$served.seed-debs.log" 2>/dev/null))"
    else
        packages=$(grep -c '\.deb$' "$served/seed.list")
        rm -f "$out/serve.port"
        zig-out/bin/net-peer --serve "$served" "$out/serve.port" "$out/serve.log" &
        serve_pid=$!
        waited=0
        while [[ ! -s "$out/serve.port" ]] && ((waited++ < 100)); do sleep 0.05; done
        port="$(tr -d '\n' <"$out/serve.port")"
        host="http://10.0.2.2:$port"
        # dpkg's work is minutes under the emulator: a line may take that
        # long, and Debian's tree wants the memory the scenario gives it.
        run_mem=1G run_limit="${MYOS_RELEASE_TIMEOUT:-900}" line_wait="${MYOS_RELEASE_TIMEOUT:-900}"

        # 4. The disk alone: Debian installed with its own dpkg.
        log="$out/debian-install.log"
        s=$(date +%s)
        run none "$log" \
            "userland install debian --archive $host/ --list $host/file/seed.list --sha256 $(sha256sum "$served/seed.list" | cut -d' ' -f1)" \
            'echo install-status $?' \
            'ls -l /var/lib/myos' \
            'ls /usr/bin/dpkg'
        echo "release test: Debian installed from the prompt in $(($(date +%s) - s)) s"
        expect "$log" "MyOS $version"
        expect "$log" "^userland: unpacked $packages packages: "
        expect "$log" "^userland: Debian is installed: $packages packages, by its own dpkg, in /var/lib/myos/userlands/debian\. "
        expect "$log" '^install-status 0$'
        expect "$log" ' userland -> userlands/debian$'
        expect "$log" "^ls: cannot access '/usr/bin/dpkg': " # MyOS's own until the restart

        # 5. The disk again: Debian's shell, and a package `apt` brings
        # by name from the host, with the one it depends on, and runs.
        log="$out/debian.log"
        s=$(date +%s)
        run none "$log" \
            'readlink /bin/sh' \
            'dpkg --audit; echo audit=$?' \
            "echo installed-packages \$(dpkg -l | grep -c '^ii')" \
            'cat /root/mark' \
            '/opt/hello from-debian' \
            "echo 'deb [trusted=yes] $host/file ./' >/tmp/host.list" \
            "echo 'Dir::Etc::sourcelist \"/tmp/host.list\"; Dir::Etc::sourceparts \"-\";' >/tmp/apt.conf" \
            'APT_CONFIG=/tmp/apt.conf apt-get -qq update; echo update=$?' \
            'APT_CONFIG=/tmp/apt.conf apt-get -qq install -y delta >/tmp/delta.log 2>&1; echo install=$?' \
            'delta-tool; scenario-word' \
            "dpkg -s delta epsilon | grep -c '^Status: install ok installed'" \
            'dpkg --audit; echo audit-after=$?' \
            'sync'
        echo "release test: the boot into Debian, with apt, took $(($(date +%s) - s)) s"
        kill "$serve_pid" 2>/dev/null || true
        wait "$serve_pid" 2>/dev/null || true
        expect "$log" "MyOS $version"
        expect "$log" '^dash$'
        expect "$log" '^audit=0$'
        expect "$log" "^installed-packages $packages\$"
        expect "$log" '^kept-on-the-disk$' # written before Debian was there
        expect "$log" '^argv\[1\]=from-debian$' # the program the ISO could not start: the C library is Debian's
        expect "$log" '^update=0$'
        expect "$log" '^install=0$'
        expect "$log" '^delta 2\.0$'
        expect "$log" '^epsilon by its alternative$'
        expect "$log" '^2$'
        expect "$log" '^audit-after=0$'
        for f in Release Packages delta_2.0_amd64.deb epsilon_1.0_amd64.deb; do
            grep -Eq "^serve: 200 /file/(\./)?${f//./\\.} " "$out/serve.log" 2>/dev/null || fail "apt did not fetch $f from the host ($out/serve.log)"
        done
    fi
fi

((failed == 0)) && echo "release test: passed"
exit "$failed"
