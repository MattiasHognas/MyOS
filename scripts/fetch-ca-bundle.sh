#!/usr/bin/env bash
# Put the CA bundle MyOS's own fetcher (app/http_get.zig) checks https://
# against where the build ships it (certs/, into /etc/ssl/certs): Mozilla's
# root certificates as curl's cacert.pem of a pinned date, its checksum
# verified, with its licence (MPL-2.0) beside it. Never from a
# distribution's packages.
set -euo pipefail

dest="$(dirname "$0")/../certs"

# Each: the address, the name under certs/, sha256.
files=(
    "https://curl.se/ca/cacert-2026-12-03.pem ca-certificates.crt e356a5219f234da64b8589947e3a6f1ed9fc0906358c8d354d804bf3c0ff2f12"
    "https://www.mozilla.org/media/MPL/2.0/index.txt LICENSE.ca-certificates.txt 3f3d9e0024b1921b067d6f7f88deb4a60cbe7a78e76c64e3f1d7fc3b779b9d04"
)

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
for entry in "${files[@]}"; do
    read -r url out sha256 <<<"$entry"
    target="$dest/$out"
    if [[ -f "$target" ]] && echo "$sha256  $target" | sha256sum -c --quiet 2>/dev/null; then
        continue
    fi
    mkdir -p "$dest"
    curl -fsSL --retry 3 --retry-all-errors --connect-timeout 20 --max-time 300 -o "$tmp" "$url"
    echo "$sha256  $tmp" | sha256sum -c --quiet
    chmod 644 "$tmp"
    mv "$tmp" "$target"
done
echo "CA bundle: $dest"
