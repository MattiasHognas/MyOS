#!/usr/bin/env bash
# Put the device firmware MyOS's drivers load in firmware/: from
# upstream linux-firmware at a pinned commit, each file's checksum
# verified, its licence beside it.
# Never from a distribution's packages.
#
# - The RTL8922AE's (rtw89) and Realtek's licence: the build ships them
#   in /usr/lib/firmware (scripts/build.sh).
# - The NVIDIA GB20x's GSP firmware 570.144 (nvidia/gb202/gsp, which
#   every GB20x shares) and NVIDIA's licence: for the host tests only;
#   no image ships them (docs/using.md says how a machine fetches them).
set -euo pipefail

dest="$(dirname "$0")/../firmware"
# linux-firmware's tag 20261124.
commit="c46910a4cbd8332ac45205424c5383dfbcb99ac5"
base="https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain"

# Each: the path in linux-firmware, where it goes under firmware/, sha256.
files=(
    "rtw89/rtw8922a_fw-4.bin rtw89/rtw8922a_fw-4.bin d11927f593c82879bd0437435475d7915a60932374747984b3dc906a23009dea"
    "LICENSES/LICENCE.rtlwifi_firmware.txt rtw89/LICENCE.rtlwifi_firmware.txt a61351665b4f264f6c631364f85b907d8f8f41f8b369533ef4021765f9f3b62e"
    "nvidia/gb202/gsp/fmc-570.144.bin nvidia/gb202/gsp/fmc-570.144.bin cb59a35c1d4bd1274d7267fd10243c29f843ff41c851b9cbd59f5af2ddd7fece"
    "nvidia/gb202/gsp/bootloader-570.144.bin nvidia/gb202/gsp/bootloader-570.144.bin d40b48e431d1707dc77af3605db358ed7a32ebfc2830eb74de2eddb4d3025071"
    "nvidia/ga102/gsp/gsp-570.144.bin nvidia/gb202/gsp/gsp-570.144.bin a8c3ebeed280323aedb51c061f321e73379cce7a9ae643a33dd03915df027f7f"
    "LICENSES/LICENCE.nvidia nvidia/LICENCE.nvidia bc5225a57f49c5249dcf238e4ae6437811677a2a8a7f579c3d839e058653ee44"
)

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
for entry in "${files[@]}"; do
    read -r src out sha256 <<<"$entry"
    target="$dest/$out"
    if [[ -f "$target" ]] && echo "$sha256  $target" | sha256sum -c --quiet 2>/dev/null; then
        continue
    fi
    mkdir -p "$(dirname "$target")"
    curl -fsSL --retry 3 --retry-all-errors --connect-timeout 20 --max-time 300 \
        -o "$tmp" "$base/$src?id=$commit"
    echo "$sha256  $tmp" | sha256sum -c --quiet
    chmod 644 "$tmp"
    mv "$tmp" "$target"
done
echo "firmware: $dest"
