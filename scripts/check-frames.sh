#!/usr/bin/env bash
# Check that no function in a kernel ELF has a stack frame that could step
# over a kernel stack's guard page.
#
# A kernel stack has one unmapped 4 KiB guard page below it (src/kernel/
# kstack.zig). A function whose frame is smaller than a page cannot move the
# stack pointer past the guard without touching it, so an overflow always
# faults. A larger frame could land in the stack below. Zig has no
# alloca or variable-length arrays, so the fixed frame sizes in the function
# prologues are the whole story.
#
# Usage: scripts/check-frames.sh [--ceilings <list> --mode <build>] <elf>...
#        scripts/check-frames.sh [--ceilings <list> --mode <build>] --disasm <file>...
#                                       (objdump -d output; for tests)
#
# For every function the frame size is the largest `sub $N,%rsp`, or the size
# passed to the stack-probe routine. The script
#   - fails if a frame is larger than MYOS_FRAME_HARD_LIMIT (default 4088: a
#     page minus the return address the next call pushes) and anything in the
#     disassembly refers to the function,
#   - notes such a function if nothing refers to it (dead library code that
#     the linker kept, e.g. compiler-rt's big-integer division),
#   - fails if a function of the kernel's own code (named kernel.*, arch.*,
#     drivers.*, firmware.*, boot.*, or of myfs: volume.*, tree.*, space.*,
#     format.*, check.*) has a frame larger than MYOS_FRAME_KERNEL_LIMIT
#     (default 2048): frames add up along a call chain, and the kernel's
#     deepest paths are a dozen frames of its own; one that grows past
#     this is split before it is on such a path (docs/testing.md),
#   - warns if a frame is larger than MYOS_FRAME_SOFT_LIMIT (default 2048),
#   - with --ceilings, fails if a function the list names for the build
#     --mode names has a frame over its ceiling there, or is not in the
#     file at all (renamed or inlined: the list would rot otherwise). The
#     list (scripts/frame-ceilings.txt) holds the functions on the deepest
#     paths; lines for other builds are not read. A generic instance
#     (`name__func_1234`) counts as the function.
#
# Limits: a reference from a data table (a function pointer in .rodata) is
# not seen, and hand-written assembly that moves RSP by a computed amount is
# not understood. Exits 1 on a failure, 2 on a usage error.
set -euo pipefail
shopt -s extglob

hard="${MYOS_FRAME_HARD_LIMIT:-4088}"
soft="${MYOS_FRAME_SOFT_LIMIT:-2048}"
kernel="${MYOS_FRAME_KERNEL_LIMIT:-2048}"
kernel_re='^(kernel|arch|drivers|firmware|boot|volume|tree|space|format|check)\.'
objdump="${OBJDUMP:-objdump}"

usage() {
    echo "Usage: $0 [--ceilings <list> --mode <build>] [--disasm] <file>..." >&2
    exit 2
}
from_disasm=false
ceilings_file=""
mode=""
while (($#)); do
    case "$1" in
        --disasm) from_disasm=true ;;
        --ceilings) (($# >= 2)) || usage; ceilings_file="$2"; shift ;;
        --mode) (($# >= 2)) || usage; mode="$2"; shift ;;
        *) break ;;
    esac
    shift
done
if (($# == 0)) || [[ -n "$ceilings_file" && -z "$mode" ]]; then usage; fi

# The ceilings that apply to this build: function -> bytes.
declare -A ceiling=()
if [[ -n "$ceilings_file" ]]; then
    if [[ ! -r "$ceilings_file" ]]; then
        echo "$0: cannot read $ceilings_file" >&2
        exit 2
    fi
    line_no=0
    while read -r l_mode l_bytes l_fn l_rest || [[ -n "${l_mode:-}" ]]; do
        line_no=$((line_no + 1))
        [[ -z "$l_mode" || "$l_mode" == \#* ]] && continue
        if [[ ! "$l_bytes" =~ ^[0-9]+$ || -z "$l_fn" || -n "$l_rest" ]]; then
            echo "$0: $ceilings_file:$line_no: not '<build> <bytes> <function>'" >&2
            exit 2
        fi
        [[ "$l_mode" == "$mode" ]] && ceiling["$l_fn"]=$l_bytes
    done <"$ceilings_file"
fi

# Print "F <hex size> <function>" for each frame allocation,
# "R <function>" for each function something refers to and, with
# ceilings to check, "D <function>" for each function there is.
scan() {
    awk -v defs="${#ceiling[@]}" '
        /^[0-9a-f]+ <[^>]+>:$/ {
            fn = $2; sub(/^</, "", fn); sub(/>:$/, "", fn)
            if (defs > 0) print "D", fn
            imm = ""
            next
        }
        fn == "" { next }
        {
            # References: call/jmp targets and address-of comments, "<name>" without an offset.
            line = $0
            while (match(line, /<[^>+]+>/)) {
                ref = substr(line, RSTART + 1, RLENGTH - 2)
                if (ref != fn && !(ref in seen)) { seen[ref] = 1; print "R", ref }
                line = substr(line, RSTART + RLENGTH)
            }
        }
        /sub +\$0x[0-9a-f]+,%rsp/ {
            match($0, /\$0x[0-9a-f]+/)
            print "F", substr($0, RSTART + 1, RLENGTH - 1), fn
        }
        # Probed frames: the size goes to the probe routine in eax/rax.
        /mov[a-z]* +\$0x[0-9a-f]+,%[er]ax/ {
            match($0, /\$0x[0-9a-f]+/)
            imm = substr($0, RSTART + 1, RLENGTH - 1)
            next
        }
        /call.*<(__zig_probe_stack|__chkstk|___chkstk_ms)>/ {
            if (imm != "") print "F", imm, fn
        }
        { imm = "" }
    '
}

status=0
for file in "$@"; do
    if [[ ! -r "$file" ]]; then
        echo "$0: cannot read $file" >&2
        exit 2
    fi
    if $from_disasm; then
        records="$(scan <"$file")"
    else
        records="$("$objdump" -d --no-show-raw-insn "$file" | scan)"
    fi

    declare -A frame=() referenced=() defined=() listed_frame=()
    functions=0
    while read -r kind a b; do
        case "$kind" in
            R) referenced["$a"]=1 ;;
            D) defined["${a%__func_+([0-9])}"]=1 ;;
            F)
                # The probe routine itself moves RSP a page at a time; that is not a frame.
                [[ "$b" == __zig_probe_stack || "$b" == __chkstk || "$b" == ___chkstk_ms ]] && continue
                size=$((a))
                if ((size > ${frame["$b"]:-0})); then frame["$b"]=$size; fi
                if ((${#ceiling[@]})); then
                    base="${b%__func_+([0-9])}"
                    if ((size > ${listed_frame["$base"]:-0})); then listed_frame["$base"]=$size; fi
                fi
                ;;
        esac
    done <<<"$records"

    # The functions on the deepest paths, each under its ceiling.
    if ((${#ceiling[@]})); then
        held=0
        for fn in "${!ceiling[@]}"; do
            if [[ -z "${defined["$fn"]:-}" ]]; then
                echo "FAIL [$file]: $fn has a ceiling in $ceilings_file but is not in the file: renamed or inlined? change its line" >&2
                status=1
                continue
            fi
            size=${listed_frame["$fn"]:-0}
            limit=${ceiling["$fn"]}
            if ((size > limit)); then
                echo "FAIL [$file]: $fn has a $size-byte stack frame, over its ceiling of $limit ($ceilings_file): it is on one of the deepest paths; split it, or raise the ceiling on purpose (docs/testing.md)" >&2
                status=1
            else
                held=$((held + 1))
            fi
        done
        echo "ceilings [$file]: $held of ${#ceiling[@]} functions on the deepest paths at or under their ceilings ($mode)"
    elif [[ -n "$ceilings_file" ]]; then
        echo "ceilings [$file]: none in $ceilings_file for a $mode build"
    fi

    largest=0
    largest_fn="(none)"
    for fn in "${!frame[@]}"; do
        size=${frame["$fn"]}
        functions=$((functions + 1))
        if ((size > hard)); then
            if [[ -n "${referenced["$fn"]:-}" ]]; then
                echo "FAIL [$file]: $fn has a $size-byte stack frame (limit $hard): it can step over a stack guard page" >&2
                status=1
            else
                echo "note [$file]: $fn has a $size-byte stack frame but nothing refers to it"
            fi
            continue
        fi
        if ((size > kernel)) && [[ "$fn" =~ $kernel_re ]]; then
            echo "FAIL [$file]: $fn has a $size-byte stack frame (limit $kernel for the kernel's own code): split it (docs/testing.md)" >&2
            status=1
        elif ((size > soft)); then
            echo "warning [$file]: $fn has a $size-byte stack frame (over $soft)"
        fi
        if ((size > largest)); then
            largest=$size
            largest_fn=$fn
        fi
    done
    if ((functions == 0)); then
        echo "$0: no stack frames found in $file (not a disassembly objdump understands?)" >&2
        exit 2
    fi
    echo "frames [$file]: $functions functions with a frame, largest in use: $largest bytes ($largest_fn)"
    unset frame referenced defined listed_frame
done
exit $status
