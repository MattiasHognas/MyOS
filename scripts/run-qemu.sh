#!/usr/bin/env bash
# Run os.iso (built by scripts/build.sh) in QEMU with serial output on the terminal.
#
# Usage: scripts/run-qemu.sh [--gdb] [--bios] [--no-kvm] [--smp N] [--vfio ADDR] [-- extra QEMU args]
#   --gdb     start paused and wait for GDB on localhost:1234 (see docs/debugging.md)
#   --bios    boot with legacy BIOS instead of UEFI (OVMF)
#   --no-kvm  use software emulation even if KVM is available
#   --smp N   give the machine N CPUs (default 1)
#   --vfio ADDR  give the machine the host's PCI device ADDR (as `lspci`
#             names it: 01:00.0), which the host has bound to vfio-pci: a
#             real card for its driver process. Its option ROM is not
#             run, so the firmware's framebuffer stays QEMU's own VGA and
#             the card can be handed out; the machine has 4G then, and
#             its IOMMU shadows the card's mappings on the host's
#             (`caching-mode=on`). May be given more than once (a
#             card's functions all, so that QEMU may reset the card).
#             Ctrl+C at the terminal then goes to MyOS, where it ends
#             the program that runs, and not to QEMU, which would end
#             with the card's firmware still running: Ctrl+A, then X,
#             ends QEMU.
set -euo pipefail
cd "$(dirname "$0")/.."  # run from the repository root

gdb=0
bios=0
kvm=1
smp=1
vfio=()
extra=()
while (($#)); do
    case "$1" in
        --gdb) gdb=1 ;;
        --bios) bios=1 ;;
        --no-kvm) kvm=0 ;;
        --smp) smp="${2:?--smp needs a number of CPUs}"; shift ;;
        --vfio) vfio+=("${2:?--vfio needs a PCI address (01:00.0)}"); shift ;;
        --) shift; extra=("$@"); break ;;
        *) echo "unknown option: $1 (see the header of $0)" >&2; exit 2 ;;
    esac
    shift
done

[[ -f os.iso ]] || { echo "os.iso not found; run scripts/build.sh first" >&2; exit 1; }
[[ -f disk.img ]] || { echo "disk.img not found; run scripts/build.sh first" >&2; exit 1; }

mem=2G
iommu=intel-iommu,intremap=off
serial=stdio
if ((${#vfio[@]})); then
    mem=4G
    iommu+=,caching-mode=on
    serial=mon:stdio
fi
# Room above 4 GiB for a card's large BARs (a 16 GiB BAR 1), where the
# firmware is OVMF.
big_bars=()
((${#vfio[@]})) && big_bars=(-fw_cfg name=opt/ovmf/X-PciMmio64Mb,string=65536)

args=(
    -M q35 -m "$mem" -smp "$smp" -cdrom os.iso
    -serial "$serial" -no-reboot -no-shutdown
    # The disk's driver is a process, which drives a device only behind
    # an IOMMU.
    -device "$iommu"
    -drive file=disk.img,if=none,id=nvm,format=raw
    -device nvme,serial=myos0001,drive=nvm
)

if ((!bios)); then
    ovmf=""
    for f in /usr/share/edk2/x64/OVMF.4m.fd /usr/share/OVMF/OVMF_CODE.fd /usr/share/ovmf/OVMF.fd; do
        [[ -f "$f" ]] && { ovmf="$f"; break; }
    done
    [[ -n "$ovmf" ]] || { echo "OVMF firmware not found; install edk2-ovmf or use --bios" >&2; exit 1; }
    args+=(-bios "$ovmf" "${big_bars[@]}")
fi

if ((kvm)) && [[ -w /dev/kvm ]]; then
    args+=(-enable-kvm -cpu host)
else
    args+=(-cpu max)
fi

for addr in "${vfio[@]}"; do
    # An address as `lspci` writes it, with or without its domain:
    # nothing else goes into a path or QEMU's option.
    [[ "$addr" =~ ^([0-9a-f]{4}:)?[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]] || { echo "--vfio: \"$addr\" is no PCI address (01:00.0 or 0000:01:00.0, in lower case)" >&2; exit 2; }
    [[ "$addr" == *:*:* ]] || addr="0000:$addr"
    [[ -e "/sys/bus/pci/devices/$addr" ]] || { echo "no PCI device $addr on this host" >&2; exit 1; }
    drv=
    [[ -e "/sys/bus/pci/devices/$addr/driver" ]] && drv=$(basename "$(readlink -f "/sys/bus/pci/devices/$addr/driver")")
    if [[ -z "$drv" ]]; then
        echo "$addr is bound to no driver: it must be bound to vfio-pci (see docs/using.md)" >&2
        exit 1
    fi
    [[ "$drv" == vfio-pci ]] || { echo "$addr is bound to $drv, not vfio-pci (see docs/using.md)" >&2; exit 1; }
    args+=(-device "vfio-pci,host=$addr,rombar=0")
done

if ((gdb)); then
    # -s: GDB server on tcp::1234, -S: don't start the CPU until GDB continues.
    args+=(-s -S)
    echo "QEMU is waiting for GDB: gdb -x scripts/kernel.gdb (see docs/debugging.md)" >&2
fi

exec qemu-system-x86_64 "${args[@]}" "${extra[@]}"
