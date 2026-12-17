#!/usr/bin/env bash
# Run the benchmark (tools/bench/bench.zig, and the .NET workload of
# tools/bench/dotnet when there is a .NET SDK, and the web servers of the
# test fixtures where they were built) in a Linux guest and a MyOS
# guest under the same QEMU and KVM, with the same CPUs and memory, and
# print the two side by side. The same static program runs on both.
#
#   tools/bench/run.sh [--cpus N] [--save] [--only NAME] [--myos-only] [--busy N]
#
# BENCH_NIC=e1000e gives MyOS the e1000e instead of virtio-net, for the
# benchmarks through the card (`tcp_rx_host`, `udp_rtt_host`).
#
# MyOS's disk is driven by the NVMe driver that runs as a process
# (`drivers/nvme_driver.zig`, behind the IOMMU; its notes,
# `bench,note,nvme0n1`, say where a request's time went). With
# BENCH_BLOCK_ZERO_COPY=1, the disk maps every request's pages
# for the device, its small ones too, instead of copying those through a
# pool of its own (`kernel/pcblock.zig`, `poolWanted`), to measure the one
# against the other.
#
# --only runs the benchmarks whose name contains NAME (to profile one
# alone: MyOS's kernel then samples where its time goes, in
# zig-out/bench/myos-profile.txt); --myos-only leaves Linux out.
#
# --busy N keeps N threads of the benchmark's own busy on the CPUs (plain
# loops, at the same priority as the rest) while it runs: what a disk or
# a card gives under CPU load, its driver competing for the CPU.
#
# The Linux guest boots the host's own kernel image (/usr/lib/modules/
# $(uname -r)/vmlinuz, or $BENCH_LINUX_KERNEL) with the benchmark as its
# /init, twice: with its default mitigations and with mitigations=off.
# MyOS runs the benchmark from its test image (scenario "bench"), built
# ReleaseSafe with -Dbench: optimized, with its safety checks and
# assertions on, without the test kernel's poisoning: as it ships.
#
# Storage: both guests get the same NVMe disk, a raw file made here
# afresh for every boot (zig-out/bench/disk.img, a copy of
# storage.img), with four partitions: 1 myfs (`tools/mkfs-myfs`), 2 ext4
# (the host's `mkfs.ext4`), 3 FAT32 (`tools/mkfat`), 4 EROFS
# (`tools/mkerofs`, holding the files the read benchmarks read). MyOS
# measures myfs, FAT32 and EROFS; Linux ext4, FAT32 and EROFS (its NVMe
# driver, FAT, EROFS and overlayfs are modules of the host's kernel,
# which go into its image); and each an overlay of a new directory of
# its own filesystem over the EROFS volume (`overlay_*`: Linux mounts
# overlayfs itself; MyOS's test kernel lays the overlay and runs the
# benchmark a second time for it, `image_cases.benchOverlay`). The disk is `cache=none,aio=native`: QEMU opens the file
# with O_DIRECT, so the host's page cache is not a second cache under
# either guest (a "cold" read comes from the host's disk), and the
# emulated disk says it has a volatile write cache, so a guest's Flush
# command becomes an fdatasync of the file on the host: `fsync` means
# "on the host's disk" in both guests alike (as long as each kernel sends
# Flush for it, which both do). `cache=writeback` would serve cold reads
# from the host's memory; `cache=unsafe` would make Flush free;
# `writethrough` and `directsync` would make every write synchronous and
# tell the guests there is no cache to flush.
#
# Results go to zig-out/bench/; with --save also to
# tools/bench/results/<commit>.csv, the record kept per commit.
#
# For numbers that mean something: an idle host, the performance CPU
# governor and no turbo if you can set them; and look at the spread
# (min, max) as well as the median. Under KVM, timer and IPI exits weigh
# on the switching benchmarks for both kernels alike.
#
# Each virtual CPU is pinned to a physical core of the host's and the
# cores' sibling threads are left idle, for MyOS and Linux alike: two
# virtual CPUs on the two threads of one core run some 1.4 times slower,
# on and off from run to run (docs/development.md). The
# pinning is left out, saying so, without taskset or with fewer physical
# cores than CPUs plus one.
set -euo pipefail
cd "$(dirname "$0")/../.."  # the repository root

cpus=4
save=false
only=""
busy=0
linux=true
while (($#)); do
    case "$1" in
        --cpus) cpus="$2"; shift 2 ;;
        --save) save=true; shift ;;
        --only) only="$2"; shift 2 ;;
        --myos-only) linux=false; shift ;;
        --busy) busy="$2"; shift 2 ;;
        *) echo "Usage: $0 [--cpus N] [--save] [--only NAME] [--myos-only] [--busy N]" >&2; exit 2 ;;
    esac
done
# The busy threads go to the benchmark as the first word of its selection.
((busy > 0)) && only="busy=$busy${only:+|$only}"
[[ -w /dev/kvm ]] || { echo "bench: needs KVM (/dev/kvm)" >&2; exit 1; }
memory=1G
out=zig-out/bench
mkdir -p "$out"

# Build: the programs, MyOS's kernel and its test image.
# The release build replaces zig-out/bin (the test programs and the test
# kernel too); the ordinary build again when this ends, as the other
# commands (scripts/test-qemu.sh) expect it.
trap 'zig build >/dev/null 2>&1; zig build test-kernel >/dev/null 2>&1 || true' EXIT
zig build -Doptimize=ReleaseSafe
# The test kernel only for its "bench" scenario: built as a release kernel
# is (no poisoning, no stack measuring), so MyOS is measured as it ships.
zig build test-kernel -Doptimize=ReleaseSafe -Dbench=true ${BENCH_KERNEL_FLAGS:-}
# The .NET workload, ahead of time and static (as the fixture
# dotnet-hello-static is built), if there is a .NET SDK.
extra="$out/extra"
rm -rf "$extra"
mkdir -p "$extra/usr/bin"
if command -v dotnet >/dev/null; then
    work="$out/dotnet"
    rm -rf "$work"
    mkdir -p "$work"
    cp tools/bench/dotnet/bench.csproj tools/bench/dotnet/Program.cs "$work/"
    # (No build servers left behind: they would keep what this script
    # inherited open, a lock its caller holds among it.)
    MSBUILDDISABLENODEREUSE=1 DOTNET_CLI_USE_MSBUILD_SERVER=0 ZIG_LINK_TARGET=x86_64-linux-musl dotnet publish "$work/bench.csproj" -c Release -r linux-musl-x64 \
        -p:UseSharedCompilation=false -p:PublishAot=true -p:StaticExecutable=true -p:PositionIndependentExecutable=false \
        -p:CppCompilerAndLinker="$PWD/tests/fixtures/zig-link" -p:LinkerFlavor=lld -o "$work/out" >/dev/null
    cp "$work/out/dotnet-bench" "$extra/usr/bin/dotnet-bench"
else
    echo "bench: no dotnet: the .NET workload is left out" >&2
fi
MYOS_INITRD_EXTRA="$extra" bash scripts/build.sh --package-test >/dev/null

# The storage disk (see the top): made once here, copied for each boot.
# Partitions in blocks of 512 bytes: three of 768 MiB from 1 MiB, then
# 448 MiB for EROFS.
part_blocks=1572864
p1=2048 p2=$((2048 + part_blocks)) p3=$((2048 + 2 * part_blocks)) p4=$((2048 + 3 * part_blocks))
p4_blocks=917504
template="$out/storage.img"
rm -f "$template"
zig-out/bin/mkgpt --size 2756M "$template" \
    myfs:$p1:$((p2 - 1)) ext4:$p2:$((p3 - 1)) vfat:$p3:$((p4 - 1)) erofs:$p4:$((p4 + p4_blocks - 1)) >/dev/null
zig-out/bin/mkfs-myfs --offset $((p1 * 512)) --length $((part_blocks * 512)) "$template" >/dev/null
# ext4 as Linux's own tools make it, its tables written now (no lazy
# initialization running in the background while Linux is measured).
if command -v mkfs.ext4 >/dev/null; then
    mkfs.ext4 -q -F -L bench -E offset=$((p2 * 512)),lazy_itable_init=0,lazy_journal_init=0,nodiscard "$template" $((part_blocks / 2))K
else
    echo "bench: no mkfs.ext4: Linux's native_* storage benchmarks are left out" >&2
fi
zig-out/bin/mkfat --offset $((p3 * 512)) --length $((part_blocks * 512)) --label BENCH "$template" >/dev/null
# What the EROFS volume holds: the files the read benchmarks read
# (`bench.zig`, storage), by the same names as on the volumes they write.
tree="$out/erofs-tree"
rm -rf "$tree"
mkdir -p "$tree/bench/big"
for ((j = 0; j < 10000; j++)); do
    printf -v name 'B%07d' $j
    : >"$tree/bench/big/$name"
done
for ((a = 0; a < 16; a++)); do
    for ((b = 0; b < 16; b++)); do
        printf -v dir '%s/bench/tree/D%02d/E%02d' "$tree" $a $b
        mkdir -p "$dir"
        for ((c = 0; c < 16; c++)); do
            printf -v name '%s/F%02d' "$dir" $c
            : >"$name"
        done
    done
done
# The image's own names in the two directories `overlay_ls_*` lists (a
# userland's /usr/bin and /usr/lib/x86_64-linux-gnu over MyOS's image:
# 29 and 18 names, 20 and 10 of them the userland's too).
mkdir -p "$tree/bench/deb/bin" "$tree/bench/deb/lib"
for ((j = 0; j < 29; j++)); do
    if ((j < 20)); then printf -v name 'f%04d' $j; else printf -v name 'i%04d' $j; fi
    : >"$tree/bench/deb/bin/$name"
done
for ((j = 0; j < 18; j++)); do
    if ((j < 10)); then printf -v name 'f%04d' $j; else printf -v name 'i%04d' $j; fi
    : >"$tree/bench/deb/lib/$name"
done
patterns=()
for i in 0 1 2 3; do patterns+=(--pattern "bench/seq$i:64M" --pattern "bench/rnd$i:32M"); done
zig-out/bin/mkerofs --offset $((p4 * 512)) --length $((p4_blocks * 512)) --label bench "${patterns[@]}" "$template" "$tree" >/dev/null
disk="$out/disk.img"
fresh_disk() { # a fresh copy of the storage disk for one boot
    rm -f "$disk"
    cp --reflink=auto --sparse=always "$template" "$disk"
}

# Linux: the host's kernel, the benchmark as /init.
kernel="${BENCH_LINUX_KERNEL:-/usr/lib/modules/$(uname -r)/vmlinuz}"
[[ -r "$kernel" ]] || { echo "bench: cannot read a Linux kernel at $kernel (set BENCH_LINUX_KERNEL)" >&2; exit 1; }
cpio_dir="$out/linux-initramfs"
rm -rf "$cpio_dir"
mkdir -p "$cpio_dir"
cp zig-out/bin/bin-bench "$cpio_dir/init"
[[ -f "$extra/usr/bin/dotnet-bench" ]] && cp "$extra/usr/bin/dotnet-bench" "$cpio_dir/dotnet-bench"
# The web servers of the test fixtures, where they were built, at the
# paths MyOS's image has them at, with the C library the .NET one is
# linked against (the same files as in MyOS's image).
image=zig-out/test/initrd
if [[ -e "$image/fixtures/go-httpd-static" || -e "$image/fixtures/dotnet-webapi/webapi" ]]; then
    mkdir -p "$cpio_dir/fixtures" "$cpio_dir/usr"
    [[ -e "$image/fixtures/go-httpd-static" ]] && cp "$image/fixtures/go-httpd-static" "$cpio_dir/fixtures/"
    if [[ -e "$image/fixtures/dotnet-webapi/webapi" && -e "$image/usr/lib64" ]]; then
        cp -r "$image/fixtures/dotnet-webapi" "$cpio_dir/fixtures/"
        cp -r "$image/usr/lib" "$image/usr/lib64" "$cpio_dir/usr/"
        ln -s usr/lib "$cpio_dir/lib"
        ln -s usr/lib64 "$cpio_dir/lib64"
        mkdir -p "$cpio_dir/etc"
        cp "$image/etc/passwd" "$image/etc/group" "$image/etc/nsswitch.conf" "$cpio_dir/etc/" 2>/dev/null || true
    fi
fi
# Halt polling, which a distribution's Linux guest has and MyOS does too:
# a module of the host's kernel, loaded by the benchmark as /init.
haltpoll="$(dirname "$kernel")/kernel/drivers/cpuidle/cpuidle-haltpoll.ko.zst"
[[ -r "$haltpoll" ]] && cp "$haltpoll" "$cpio_dir/" || echo "bench: no cpuidle-haltpoll module at $haltpoll: Linux will halt without polling" >&2
# The storage benchmarks' modules of the host's kernel (ext4 is built
# into it): the NVMe driver with what it needs, FAT, EROFS and overlayfs.
mkdir -p "$cpio_dir/modules"
for m in drivers/nvme/common/nvme-keyring drivers/nvme/common/nvme-auth drivers/nvme/host/nvme-core \
    drivers/nvme/host/nvme fs/fat/fat fs/fat/vfat fs/erofs/erofs fs/overlayfs/overlay; do
    f="$(dirname "$kernel")/kernel/$m.ko.zst"
    [[ -r "$f" ]] && cp "$f" "$cpio_dir/modules/" || echo "bench: no module at $f: Linux may not see the disk or that filesystem" >&2
done
(cd "$cpio_dir" && find . | cpio -o -H newc --quiet) >"$out/linux-initramfs.cpio"

# MyOS's network card: virtio-net, or with BENCH_NIC=e1000e the e1000e.
# Either driver is a process, as the disk's is, which drives a device
# only behind an IOMMU: MyOS's machine has QEMU's intel-iommu, before
# the card and the disk (virtio
# takes its DMA's way when it is plugged in), and virtio-net sends its
# DMA through it (`iommu_platform=on`, which a modern-only device has).
# The e1000e's run has interrupt remapping too, which wants the
# interrupt controller split. The Linux guest has neither a card nor an
# IOMMU.
nic=${BENCH_NIC:-virtio-net-pci}
machine=q35
nic_device="$nic,disable-legacy=on,iommu_platform=on"
myos_iommu=(-device intel-iommu,intremap=off)
if [[ "$nic" == e1000e ]]; then
    machine=q35,kernel-irqchip=split
    nic_device="$nic"
    myos_iommu=(-device intel-iommu,intremap=on)
fi

qemu_common=(-machine "$machine" -enable-kvm -cpu host,+invtsc -smp "$cpus" -m "$memory"
    -display none -monitor none -serial stdio -no-reboot
    -pidfile "$out/qemu.pid"
    -drive file="$disk",if=none,id=disk,format=raw,cache=none,aio=native
    -device nvme,serial=bench,drive=disk)

# Each virtual CPU on a core of its own. The physical cores of the
# host, one logical CPU of each (the first of its thread_siblings_list), in
# order; the cores' sibling threads are the ones left idle, nothing run
# there.
declare -a host_cores=()
if command -v taskset >/dev/null 2>&1; then
    while IFS= read -r c; do
        [[ -n "$c" ]] && host_cores+=("$c")
    done < <(
        for f in /sys/devices/system/cpu/cpu[0-9]*/topology/thread_siblings_list; do
            [[ -r "$f" ]] || continue
            list=$(<"$f")
            printf '%s\n' "${list%%[,-]*}"
        done | sort -n -u
    )
fi

pin_qemu_threads() { # $1: the QEMU process's pid; its vCPU threads pinned
                     # to cores of their own, its other threads to one beyond
    local pid=$1 i tid name attempt found
    if [[ ${#host_cores[@]} -lt $((cpus + 1)) ]]; then
        echo "bench: fewer physical cores than CPUs plus one (${#host_cores[@]} of $((cpus + 1)) needed): the vCPUs are not pinned to cores of their own" >&2
        return 0
    fi
    # QEMU's vCPU threads, "CPU 0" and "CPU 0/KVM" under KVM, are made as
    # QEMU starts; retry while it does so.
    for ((attempt = 1; attempt <= 40; attempt++)); do
        found=0
        for ((i = 0; i < cpus; i++)); do
            for tid in /proc/"$pid"/task/*; do
                name=$(cat "$tid/comm" 2>/dev/null) || continue
                if [[ "$name" == "CPU $i" || "$name" == "CPU $i/KVM" ]]; then
                    found=$((found + 1))
                    break
                fi
            done
        done
        if ((found == cpus)); then break; fi
        sleep 0.1
    done
    if ((found < cpus)); then
        echo "bench: only $found of $cpus vCPU threads in QEMU $pid: its threads are not pinned" >&2
        return 0
    fi
    for ((i = 0; i < cpus; i++)); do
        for tid in /proc/"$pid"/task/*; do
            name=$(cat "$tid/comm" 2>/dev/null) || continue
            if [[ "$name" == "CPU $i" || "$name" == "CPU $i/KVM" ]]; then
                taskset -p -c "${host_cores[$i]}" "${tid##*/}" >/dev/null \
                    || echo "bench: could not pin 'CPU $i' to core ${host_cores[$i]}" >&2
                break
            fi
        done
    done
    # QEMU's other threads (its main one, call_rcu, kvm-nx-lpage-re...) go
    # to the core after the last vCPU's, and stay off the ones the vCPUs
    # have. Threads QEMU makes later are not pinned; a benchmark makes none.
    local helper="${host_cores[$cpus]}"
    for tid in /proc/"$pid"/task/*; do
        name=$(cat "$tid/comm" 2>/dev/null) || continue
        if [[ "$name" == CPU* ]]; then continue; fi
        taskset -p -c "$helper" "${tid##*/}" >/dev/null || true
    done
    echo "bench: each vCPU on a core of its own (${host_cores[*]:0:$cpus}), QEMU's other threads on $helper, the cores' siblings idle" >&2
}

# Starts QEMU with qemu_common and the given arguments, pins its threads
# once it has started, and waits for it; a QEMU that fails or runs out of
# its time is said, and the run goes on (the results show what it gave).
# $1: the output file; the rest: QEMU's arguments beyond qemu_common.
start_qemu() {
    local logfile=$1; shift
    rm -f "$out/qemu.pid"
    { timeout 1800 qemu-system-x86_64 "${qemu_common[@]}" "$@" </dev/null | tr -d '\r' >"$logfile"; } &
    local job=$! waited=0
    while [[ ! -s "$out/qemu.pid" ]] && ((waited++ < 200)); do sleep 0.05; done
    if [[ -s "$out/qemu.pid" ]]; then
        pin_qemu_threads "$(cat "$out/qemu.pid")"
    else
        echo "bench: QEMU left no pid file: its threads are not pinned" >&2
    fi
    local status=0
    wait "$job" || status=$?
    if ((status == 124)); then
        echo "bench: QEMU ran out of its time (1800 s): $logfile is cut short" >&2
    elif ((status > 1)); then # (MyOS ends through isa-debug-exit: its 0 is QEMU's 1)
        echo "bench: QEMU ended with status $status: $logfile may be incomplete" >&2
    fi
}

# (A whole run, with the storage benchmarks, takes some minutes a guest.)
run_linux() { # $1: extra kernel arguments; $2: the output file
    fresh_disk
    start_qemu "$2" \
        -kernel "$kernel" -initrd "$out/linux-initramfs.cpio" \
        -append "console=ttyS0 rdinit=/init quiet loglevel=0 $1 -- $only"
}

# MyOS also gets a network card on QEMU's user networking, and the host
# the test suite's peer (`tools/net-peer`) for it to receive from
# (`tcp_rx_host`); the Linux guest has no card (its kernel's virtio-net
# is a module, not in the benchmark's initramfs).
run_myos() { # $1: the output file
    local net=() peer_pid=""
    fresh_disk
    if [[ -x zig-out/bin/net-peer ]]; then
        rm -f "$out/peer.ports" "$out/peer.log"
        zig-out/bin/net-peer "$out/peer.ports" "$out/peer.log" &
        peer_pid=$!
        local waited=0
        while [[ ! -s "$out/peer.ports" ]] && ((waited++ < 100)); do sleep 0.05; done
        if [[ -s "$out/peer.ports" ]]; then
            local echo_port
            read -r echo_port _ <"$out/peer.ports"
            net=(-netdev user,id=net0,ipv6=off -device "$nic_device,netdev=net0"
                -fw_cfg "name=opt/myos/tcp_echo_port,string=$echo_port")
        fi
    fi
    local disk_driver=()
    [[ "${BENCH_BLOCK_ZERO_COPY:-}" == 1 ]] && disk_driver=(-fw_cfg name=opt/myos/block_zero_copy,string=1)
    start_qemu "$1" "${myos_iommu[@]}" \
        -cdrom zig-out/test/os.iso -boot d \
        -device isa-debug-exit,iobase=0xf4,iosize=0x04 \
        -fw_cfg name=opt/myos/scenario,string="bench${only:+:$only}" \
        "${net[@]}" "${disk_driver[@]}"
    if [[ -n "$peer_pid" ]]; then
        kill "$peer_pid" 2>/dev/null || true
        wait "$peer_pid" 2>/dev/null || true
    fi
}

if $linux; then
    echo "bench: Linux ($(basename "$(dirname "$kernel")")), default mitigations" >&2
    run_linux "" "$out/linux.log"
    echo "bench: Linux, mitigations=off" >&2
    run_linux "mitigations=off" "$out/linux-nomit.log"
fi
echo "bench: MyOS" >&2
run_myos "$out/myos.log"
if ! $linux; then
    grep '^bench,' "$out/myos.log" | grep -v '^bench,kernel' | column -t -s,
    grep '^counters,/proc/profile,' "$out/myos.log" | cut -d, -f3- >"$out/myos-profile.txt" || true
    echo "bench: where MyOS's time went in $out/myos-profile.txt" >&2
    exit 0
fi

grep -h '^bench,note,' "$out/linux.log" | cut -d, -f3- | sed 's/^/bench: Linux: /' >&2 || true
for f in linux linux-nomit myos; do
    grep -q '^BENCH_DONE' "$out/$f.log" || { echo "bench: the $f run did not finish; see $out/$f.log" >&2; exit 1; }
    grep '^bench,' "$out/$f.log" | grep -v '^bench,kernel\|^bench,note' >"$out/$f.csv"
done

# Side by side: the median ns per operation, and MyOS against Linux.
commit=$(git rev-parse --short HEAD)
{
    echo "# $(date -u +%Y-%m-%dT%H:%MZ) commit $commit, $cpus CPUs under KVM ($(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2 | sed 's/^ *//'))"
    # What MyOS ran with: its protections stay on when it is measured
    # (`docs/research.md`, "Measuring fairly"), as its boot says.
    echo "# MyOS: ReleaseSafe; $(grep -m1 -o 'UMIP [a-z]*, SMEP [a-z]*, SMAP [a-z]*' "$out/myos.log" || echo 'protections not reported'); guard pages, user-copy checks, KASLR"
    # The 99th percentile of one call (Linux with its mitigations, MyOS),
    # where the benchmark has one: after the medians, so the columns
    # before stay where they were.
    echo "name,copies,linux_ns,linux_nomit_ns,myos_ns,myos_vs_linux,linux_p99_ns,myos_p99_ns,p99_vs_linux"
    join -t, -j1 \
        <(awk -F, '{print $2":"$3","$4","($7 == "" ? "-" : $7)}' "$out/linux.csv" | sort) \
        <(awk -F, '{print $2":"$3","$4}' "$out/linux-nomit.csv" | sort) |
        join -t, -j1 - <(awk -F, '{print $2":"$3","$4","($7 == "" ? "-" : $7)}' "$out/myos.csv" | sort) |
        awk -F, '{ split($1, k, ":"); r = ($3 == "-" || $6 == "-") ? "-" : sprintf("%.2f", $6 / $3); printf "%s,%s,%s,%s,%s,%.2f,%s,%s,%s\n", k[1], k[2], $2, $4, $5, $5 / $2, $3, $6, r }' |
        sort -t, -k1,1 -k2,2n
} >"$out/compare.csv"
column -t -s, <"$out/compare.csv"
# Where MyOS's time went during its run (its always-on counters).
grep '^counters,/proc/lockstat,' "$out/myos.log" | cut -d, -f3- >"$out/myos-lockstat.txt" || true
grep '^counters,/proc/syscalls,' "$out/myos.log" | cut -d, -f3- >"$out/myos-syscalls.txt" || true
grep '^counters,/proc/profile,' "$out/myos.log" | cut -d, -f3- >"$out/myos-profile.txt" || true
echo "bench: MyOS's lock contention in $out/myos-lockstat.txt, system calls in $out/myos-syscalls.txt, where its time went in $out/myos-profile.txt" >&2
# Against the last results kept (tools/bench/results, newest first by
# the date in their first line), as MyOS / Linux, which takes the host's
# own drift out: a benchmark more than 10% worse than there is a
# regression to look at. The runs vary by some 10% on a busy host, so it
# is a hint, not a verdict.
last=$(for f in tools/bench/results/*.csv; do
    [[ -f "$f" ]] || continue
    grep -q "^# .*, $cpus CPUs" "$f" || continue
    echo "$(head -1 "$f" | awk '{print $2}') $f"
done | sort -r | head -1 | cut -d' ' -f2)
if [[ -n "$last" ]]; then
    echo "bench: against $last (MyOS / Linux there and now):" >&2
    worse=$(join -t, -j1 \
        <(grep -v '^#\|^name' "$last" | awk -F, '{print $1":"$2","$6}' | sort) \
        <(grep -v '^#\|^name' "$out/compare.csv" | awk -F, '{print $1":"$2","$6}' | sort) |
        awk -F, '$3 > $2 * 1.10 { split($1, k, ":"); printf "  %s with %s: %.2f, was %.2f\n", k[1], k[2], $3, $2 }')
    if [[ -n "$worse" ]]; then
        echo "bench: more than 10% worse:" >&2
        echo "$worse" >&2
    else
        echo "bench: nothing more than 10% worse" >&2
    fi
fi
if $save; then
    mkdir -p tools/bench/results
    cp "$out/compare.csv" "tools/bench/results/$commit.csv"
    echo "bench: saved tools/bench/results/$commit.csv" >&2
fi
