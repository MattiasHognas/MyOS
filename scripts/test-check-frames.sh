#!/usr/bin/env bash
# Test scripts/check-frames.sh against hand-written disassembly.
set -euo pipefail
script="$(cd "$(dirname "$0")" && pwd)/check-frames.sh"

dir="$(mktemp -d)"
trap 'rm -rf "$dir"' EXIT

failures=0
# expect <name> <exit status> <regex the output must match> <disassembly>
expect() {
    local name="$1" want_status="$2" want_re="$3" got status=0
    printf '%s\n' "$4" >"$dir/$name.txt"
    got="$(bash "$script" --disasm "$dir/$name.txt" 2>&1)" || status=$?
    if [[ "$status" != "$want_status" ]]; then
        echo "FAIL: $name: exit status $status, want $want_status; output: $got" >&2
        failures=$((failures + 1))
    elif ! grep -Eq -- "$want_re" <<<"$got"; then
        echo "FAIL: $name: output does not match '$want_re': $got" >&2
        failures=$((failures + 1))
    fi
}

# Small frames pass; the largest one is reported.
expect small 0 'largest in use: 512 bytes \(big\)' \
'ffffffff80000000 <small>:
ffffffff80000000:	push   %rbp
ffffffff80000001:	sub    $0x40,%rsp
ffffffff80000005:	call   ffffffff80000100 <big>
ffffffff8000000a:	ret
ffffffff80000100 <big>:
ffffffff80000100:	sub    $0x200,%rsp
ffffffff80000107:	ret'

# A frame over the soft limit warns but passes.
expect soft 0 '^warning .*: medium has a 3000-byte stack frame \(over 2048\)$' \
'ffffffff80000000 <medium>:
ffffffff80000000:	sub    $0xbb8,%rsp
ffffffff80000007:	ret'

# The kernel's own code has a lower limit: the same frame fails there.
expect kernel_code 1 '^FAIL .*: kernel.syscall.medium has a 3000-byte stack frame \(limit 2048 for the kernel' \
'ffffffff80000000 <kernel.syscall.medium>:
ffffffff80000000:	sub    $0xbb8,%rsp
ffffffff80000007:	ret'
expect kernel_code_at_limit 0 'largest in use: 2048 bytes \(arch.x86_64.vmm.edge\)' \
'ffffffff80000000 <arch.x86_64.vmm.edge>:
ffffffff80000000:	sub    $0x800,%rsp
ffffffff80000007:	ret'

# A called function over the hard limit fails.
expect hard 1 '^FAIL .*: huge has a 4248-byte stack frame \(limit 4088\)' \
'ffffffff80000000 <caller>:
ffffffff80000000:	sub    $0x18,%rsp
ffffffff80000004:	call   ffffffff80000100 <huge>
ffffffff80000009:	ret
ffffffff80000100 <huge>:
ffffffff80000100:	sub    $0x1098,%rsp
ffffffff80000107:	ret'

# 4088 bytes is still allowed, 4096 is not.
expect at_limit 0 'largest in use: 4088 bytes \(edge\)' \
'ffffffff80000000 <caller>:
ffffffff80000000:	sub    $0x18,%rsp
ffffffff80000004:	call   ffffffff80000100 <edge>
ffffffff80000100 <edge>:
ffffffff80000100:	sub    $0xff8,%rsp'
expect page 1 '^FAIL .*: page has a 4096-byte stack frame' \
'ffffffff80000000 <caller>:
ffffffff80000000:	sub    $0x18,%rsp
ffffffff80000004:	call   ffffffff80000100 <page>
ffffffff80000100 <page>:
ffffffff80000100:	sub    $0x1000,%rsp'

# An oversized function nothing refers to is only noted.
expect dead 0 '^note .*: __divei4 has a 16424-byte stack frame but nothing refers to it$' \
'ffffffff80000000 <small>:
ffffffff80000000:	sub    $0x40,%rsp
ffffffff80000004:	ret
ffffffff80000100 <__divei4>:
ffffffff80000100:	sub    $0x4028,%rsp
ffffffff80000107:	call   ffffffff80000100 <__divei4>
ffffffff8000010c:	ret'

# Taking its address (a function pointer) or a tail call counts as a reference;
# a jump into the middle of another function does not hide the size either.
expect address_taken 1 '^FAIL .*: huge has a 8192-byte stack frame' \
'ffffffff80000000 <small>:
ffffffff80000000:	sub    $0x40,%rsp
ffffffff80000004:	lea    0xf5(%rip),%rdi        # ffffffff80000100 <huge>
ffffffff80000100 <huge>:
ffffffff80000100:	sub    $0x2000,%rsp'
expect tail_call 1 '^FAIL .*: huge has a 8192-byte stack frame' \
'ffffffff80000000 <small>:
ffffffff80000000:	sub    $0x40,%rsp
ffffffff80000004:	jmp    ffffffff80000100 <huge>
ffffffff80000100 <huge>:
ffffffff80000100:	sub    $0x2000,%rsp'

# A frame allocated through the stack-probe routine is measured too, and the
# probe routine itself (which moves RSP a page at a time) is not a frame.
expect probed 1 '^FAIL .*: probed has a 8200-byte stack frame' \
'ffffffff80000000 <caller>:
ffffffff80000000:	sub    $0x18,%rsp
ffffffff80000004:	call   ffffffff80000100 <probed>
ffffffff80000100 <probed>:
ffffffff80000100:	push   %rbp
ffffffff80000101:	mov    $0x2008,%eax
ffffffff80000106:	call   ffffffff80000200 <__zig_probe_stack>
ffffffff8000010b:	sub    %rax,%rsp
ffffffff80000200 <__zig_probe_stack>:
ffffffff80000200:	sub    $0x1000,%rsp
ffffffff80000207:	ret'
expect probe_only 0 'largest in use: 24 bytes \(caller\)' \
'ffffffff80000000 <caller>:
ffffffff80000000:	sub    $0x18,%rsp
ffffffff80000004:	mov    $0x10,%eax
ffffffff80000009:	call   ffffffff80000200 <__zig_probe_stack>
ffffffff80000200 <__zig_probe_stack>:
ffffffff80000200:	sub    $0x1000,%rsp'

# Input without any frame is an error, not a silent pass.
expect empty 2 'no stack frames found' 'not a disassembly'

# The limits can be changed from the environment.
printf '%s\n' 'ffffffff80000000 <f>:' 'ffffffff80000000:	sub    $0x200,%rsp' \
    'ffffffff80000004:	call   ffffffff80000000 <g>' 'ffffffff80000010 <g>:' \
    'ffffffff80000010:	sub    $0x200,%rsp' 'ffffffff80000014:	call   ffffffff80000000 <f>' >"$dir/env.txt"
if MYOS_FRAME_HARD_LIMIT=256 bash "$script" --disasm "$dir/env.txt" >/dev/null 2>&1; then
    echo "FAIL: MYOS_FRAME_HARD_LIMIT=256 did not fail a 512-byte frame" >&2
    failures=$((failures + 1))
fi

# Ceilings for the functions on the deepest paths: a frame at its ceiling
# passes, one over it fails naming the function, its frame and its
# ceiling; a generic instance (`__func_N`) counts as the function; a listed
# function that is not there fails; lines of another build are not read.
# expect_ceiling <name> <mode> <exit status> <regex> <list> <disassembly>
expect_ceiling() {
    local name="$1" mode="$2" want_status="$3" want_re="$4" got status=0
    printf '%s\n' "$5" >"$dir/$name.list"
    printf '%s\n' "$6" >"$dir/$name.txt"
    got="$(bash "$script" --ceilings "$dir/$name.list" --mode "$mode" --disasm "$dir/$name.txt" 2>&1)" || status=$?
    if [[ "$status" != "$want_status" ]]; then
        echo "FAIL: $name: exit status $status, want $want_status; output: $got" >&2
        failures=$((failures + 1))
    elif ! grep -Eq -- "$want_re" <<<"$got"; then
        echo "FAIL: $name: output does not match '$want_re': $got" >&2
        failures=$((failures + 1))
    fi
}
deep='ffffffff80000000 <kernel.syscall.openNamed>:
ffffffff80000000:	sub    $0x110,%rsp
ffffffff80000007:	call   ffffffff80000100 <kernel.vfs.eachMountIn__func_12>
ffffffff80000100 <kernel.vfs.eachMountIn__func_12>:
ffffffff80000100:	sub    $0x1d0,%rsp
ffffffff80000107:	call   ffffffff80000200 <kernel.heap_free.FreeList(true,kernel.heap.ListHooks).insertRaw>
ffffffff80000200 <kernel.heap_free.FreeList(true,kernel.heap.ListHooks).insertRaw>:
ffffffff80000200:	sub    $0x50,%rsp
ffffffff80000204:	call   ffffffff80000300 <kernel.leaf>
ffffffff80000300 <kernel.leaf>:
ffffffff80000300:	ret'
# 272, 464 and 80 bytes; the leaf has no frame of its own.
expect_ceiling under Debug 0 '^ceilings .*: 4 of 4 functions on the deepest paths at or under their ceilings \(Debug\)$' \
'# a comment, then a blank line

Debug 304 kernel.syscall.openNamed
Debug 512 kernel.vfs.eachMountIn
Debug 112 kernel.heap_free.FreeList(true,kernel.heap.ListHooks).insertRaw
Debug 16 kernel.leaf' "$deep"
expect_ceiling at Debug 0 '4 of 4 functions' \
'Debug 272 kernel.syscall.openNamed
Debug 464 kernel.vfs.eachMountIn
Debug 80 kernel.heap_free.FreeList(true,kernel.heap.ListHooks).insertRaw
Debug 0 kernel.leaf' "$deep"
expect_ceiling over Debug 1 '^FAIL .*: kernel.syscall.openNamed has a 272-byte stack frame, over its ceiling of 256 \(.*over\.list\)' \
'Debug 256 kernel.syscall.openNamed
Debug 512 kernel.vfs.eachMountIn' "$deep"
expect_ceiling over_generic Debug 1 '^FAIL .*: kernel.vfs.eachMountIn has a 464-byte stack frame, over its ceiling of 448 ' \
'Debug 448 kernel.vfs.eachMountIn' "$deep"
expect_ceiling over_parenthesized Debug 1 '^FAIL .*: kernel.heap_free.FreeList\(true,kernel.heap.ListHooks\).insertRaw has a 80-byte stack frame, over its ceiling of 64 ' \
'Debug 64 kernel.heap_free.FreeList(true,kernel.heap.ListHooks).insertRaw' "$deep"
expect_ceiling missing Debug 1 '^FAIL .*: kernel.vfs.gone has a ceiling in .*missing\.list but is not in the file: renamed or inlined\?' \
'Debug 304 kernel.syscall.openNamed
Debug 512 kernel.vfs.gone' "$deep"
# A prefix of a function's name is not the function.
expect_ceiling prefix Debug 1 'kernel.syscall.open has a ceiling .* not in the file' \
'Debug 304 kernel.syscall.open' "$deep"
# Lines for other builds: not read, so neither too small nor missing fails.
expect_ceiling other_mode ReleaseSafe 0 '^ceilings .*: none in .*other_mode\.list for a ReleaseSafe build$' \
'Debug 16 kernel.syscall.openNamed
Debug 512 kernel.vfs.gone' "$deep"
expect_ceiling other_option Debug+bench 0 'none in .* for a Debug\+bench build' \
'Debug 16 kernel.syscall.openNamed' "$deep"
expect_ceiling per_mode ReleaseSafe 1 'openNamed has a 272-byte stack frame, over its ceiling of 128 ' \
'Debug 304 kernel.syscall.openNamed
ReleaseSafe 128 kernel.syscall.openNamed' "$deep"
# A list line that is not three fields, or a list without a build, is a usage error.
expect_ceiling malformed Debug 2 'not .<build> <bytes> <function>.' \
'Debug lots kernel.syscall.openNamed' "$deep"
status=0
bash "$script" --ceilings "$dir/under.list" --disasm "$dir/under.txt" >/dev/null 2>&1 || status=$?
if [[ "$status" != 2 ]]; then
    echo "FAIL: --ceilings without --mode: exit status $status, want 2" >&2
    failures=$((failures + 1))
fi

# No arguments is a usage error.
status=0
bash "$script" >/dev/null 2>&1 || status=$?
if [[ "$status" != 2 ]]; then
    echo "FAIL: no arguments: exit status $status, want 2" >&2
    failures=$((failures + 1))
fi

if ((failures)); then exit 1; fi
echo "check-frames tests passed"
