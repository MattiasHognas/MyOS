#!/usr/bin/env bash
# Run the benchmark (tools/bench/bench.zig, and the .NET workload of
# tools/bench/dotnet when there is a .NET SDK, and the web servers of the
# test fixtures where they were built) in a Linux guest and a MyOS
# guest under the same QEMU and KVM, with the same CPUs and memory, and
# print the two side by side. The same static program runs on both.
#
#   tools/bench/run.sh [--cpus N] [--save] [--only NAME] [--myos-only]
#
# --only runs the benchmarks whose name contains NAME (to profile one
# alone: MyOS's kernel then samples where its time goes, in
# zig-out/bench/myos-profile.txt); --myos-only leaves Linux out.
#
# The Linux guest boots the host's own kernel image (/usr/lib/modules/
# $(uname -r)/vmlinuz, or $BENCH_LINUX_KERNEL) with the benchmark as its
# /init, twice: with its default mitigations and with mitigations=off.
# MyOS runs the benchmark from its test image (scenario "bench"), built
# ReleaseSafe with -Dbench: optimized, with its safety checks and
# assertions on, without the test kernel's poisoning: as it ships.
#
# Results go to zig-out/bench/; with --save also to
# tools/bench/results/<commit>.csv, the record kept per commit.
#
# For numbers that mean something: an idle host, the performance CPU
# governor and no turbo if you can set them; and look at the spread
# (min, max) as well as the median. Under KVM, timer and IPI exits weigh
# on the switching benchmarks for both kernels alike.
set -euo pipefail
cd "$(dirname "$0")/../.."  # the repository root

cpus=4
save=false
only=""
linux=true
while (($#)); do
    case "$1" in
        --cpus) cpus="$2"; shift 2 ;;
        --save) save=true; shift ;;
        --only) only="$2"; shift 2 ;;
        --myos-only) linux=false; shift ;;
        *) echo "Usage: $0 [--cpus N] [--save] [--only NAME] [--myos-only]" >&2; exit 2 ;;
    esac
done
[[ -w /dev/kvm ]] || { echo "bench: needs KVM (/dev/kvm)" >&2; exit 1; }
memory=1G
out=zig-out/bench
mkdir -p "$out"

# --- Build: the programs, MyOS's kernel and its test image.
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
    ZIG_LINK_TARGET=x86_64-linux-musl dotnet publish "$work/bench.csproj" -c Release -r linux-musl-x64 \
        -p:PublishAot=true -p:StaticExecutable=true -p:PositionIndependentExecutable=false \
        -p:CppCompilerAndLinker="$PWD/tests/fixtures/zig-link" -p:LinkerFlavor=lld -o "$work/out" >/dev/null
    cp "$work/out/dotnet-bench" "$extra/usr/bin/dotnet-bench"
else
    echo "bench: no dotnet: the .NET workload is left out" >&2
fi
MYOS_INITRD_EXTRA="$extra" bash scripts/build.sh --package-test >/dev/null

# --- Linux: the host's kernel, the benchmark as /init.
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
(cd "$cpio_dir" && find . | cpio -o -H newc --quiet) >"$out/linux-initramfs.cpio"

qemu_common=(-machine q35 -enable-kvm -cpu host,+invtsc -smp "$cpus" -m "$memory"
    -display none -monitor none -serial stdio -no-reboot)

run_linux() { # $1: extra kernel arguments; $2: the output file
    timeout 600 qemu-system-x86_64 "${qemu_common[@]}" \
        -kernel "$kernel" -initrd "$out/linux-initramfs.cpio" \
        -append "console=ttyS0 rdinit=/init quiet loglevel=0 $1 -- $only" \
        </dev/null | tr -d '\r' >"$2" || true
}

# MyOS also gets a network card on QEMU's user networking, and the host
# the test suite's peer (`tools/net-peer`) for it to receive from
# (`tcp_rx_host`); the Linux guest has no card (its kernel's virtio-net
# is a module, not in the benchmark's initramfs).
run_myos() { # $1: the output file
    local net=() peer_pid=""
    if [[ -x zig-out/bin/net-peer ]]; then
        rm -f "$out/peer.ports" "$out/peer.log"
        zig-out/bin/net-peer "$out/peer.ports" "$out/peer.log" &
        peer_pid=$!
        local waited=0
        while [[ ! -s "$out/peer.ports" ]] && ((waited++ < 100)); do sleep 0.05; done
        if [[ -s "$out/peer.ports" ]]; then
            local echo_port
            read -r echo_port _ <"$out/peer.ports"
            net=(-netdev user,id=net0,ipv6=off -device virtio-net-pci,netdev=net0
                -fw_cfg "name=opt/myos/tcp_echo_port,string=$echo_port")
        fi
    fi
    timeout 600 qemu-system-x86_64 "${qemu_common[@]}" \
        -cdrom zig-out/test/os.iso -boot d \
        -device isa-debug-exit,iobase=0xf4,iosize=0x04 \
        -fw_cfg name=opt/myos/scenario,string="bench${only:+:$only}" \
        "${net[@]}" </dev/null | tr -d '\r' >"$1" || true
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

# --- Side by side: the median ns per operation, and MyOS against Linux.
commit=$(git rev-parse --short HEAD)
{
    echo "# $(date -u +%Y-%m-%dT%H:%MZ) commit $commit, $cpus CPUs under KVM ($(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2 | sed 's/^ *//'))"
    # What MyOS ran with: its protections stay on when it is measured
    # (`docs/design-beyond-linux.md`, measuring fairly), as its boot says.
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
# --- Against the last results kept (tools/bench/results, newest first by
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
