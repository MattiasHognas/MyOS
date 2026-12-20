#!/usr/bin/env bash
# Put the device firmware MyOS's drivers load where the build ships it
# (firmware/, into /usr/lib/firmware): from upstream linux-firmware at a
# pinned commit, each file's checksum verified, its licence beside it.
# Never from a distribution's packages.
#
# Now: the RTL8922AE's (rtw89), its firmware and Realtek's licence.
set -euo pipefail

dest="$(dirname "$0")/../firmware"
# linux-firmware's tag 20261124.
commit="c46910a4cbd8332ac45205424c5383dfbcb99ac5"
base="https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain"

# Each: the path in linux-firmware, where it goes under firmware/, sha256.
files=(
    "rtw89/rtw8922a_fw-4.bin rtw89/rtw8922a_fw-4.bin d11927f593c82879bd0437435475d7915a60932374747984b3dc906a23009dea"
    "LICENSES/LICENCE.rtlwifi_firmware.txt rtw89/LICENCE.rtlwifi_firmware.txt a61351665b4f264f6c631364f85b907d8f8f41f8b369533ef4021765f9f3b62e"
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
