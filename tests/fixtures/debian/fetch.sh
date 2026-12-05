#!/usr/bin/env bash
# Fetch the real programs the compatibility checks run, unchanged, from
# Debian 13: `script` (util-linux), tmux with the libraries it names and
# the terminal descriptions, and a static busybox. The packages are pinned
# by checksum (packages.txt beside this script), as the C library's are
# (tools/add-glibc/fetch.sh), and are not part of the repository.
#
# Usage: fetch.sh <dest>
#
# <dest> becomes a tree laid out as Debian installs them (usr/bin,
# usr/lib/x86_64-linux-gnu, usr/share/terminfo, usr/lib/locale), which
# scripts/build.sh copies over the root of a test image, beside the C
# library. Only the files the checks use are kept: no manuals, no
# documentation, none of a package's other programs.
#
# Run by tests/fixtures/build.sh (dest bin/debian). Their licences: GPL
# (script, busybox), ISC (tmux), BSD (libevent, jemalloc), MIT-style
# (ncurses), LGPL (libsystemd), BSD or GPL (libcap). A test image that
# holds them passes them on, as it does the C library; a release image
# holds none.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
dest="${1:?Usage: $0 <dest>}"
mapfile -t packages < <(grep -v '^#' "$here/packages.txt" | grep -v '^$')
# The mirror drops a file when a newer one replaces it; the snapshot
# archive keeps every one.
mirrors=(
    "https://deb.debian.org/debian"
    "https://snapshot.debian.org/archive/debian/20261201T000000Z"
)
libdir="usr/lib/x86_64-linux-gnu"
# What is kept, as paths in the packages.
keep=(
    usr/bin/script usr/bin/tmux usr/bin/busybox
    "$libdir"/libevent_core-2.1.so.7 "$libdir"/libtinfo.so.6 "$libdir"/libjemalloc.so.2
    "$libdir"/libsystemd.so.0 "$libdir"/libcap.so.2
    usr/share/terminfo usr/lib/locale/C.utf8
)

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/root"
for entry in "${packages[@]}"; do
    read -r file sha256 <<<"$entry"
    deb="$work/$(basename "$file")"
    for mirror in "${mirrors[@]}"; do
        curl -fsSL --retry 2 --connect-timeout 20 --max-time 300 -o "$deb" "$mirror/$file" && break
    done
    echo "$sha256  $deb" | sha256sum -c --quiet
    # A .deb is an ar archive; its files are in data.tar.*
    (cd "$work" && ar x "$deb" && tar -xf data.tar.* -C root && rm -f data.tar.* control.tar.* debian-binary)
done

rm -rf "$dest"
mkdir -p "$dest"
for path in "${keep[@]}"; do
    mkdir -p "$dest/$(dirname "$path")"
    # A library's name is a link to its file, as Debian has it: both go.
    if [[ -L "$work/root/$path" ]]; then
        cp -a "$work/root/$(dirname "$path")/$(readlink "$work/root/$path")" "$dest/$(dirname "$path")/"
    fi
    cp -a "$work/root/$path" "$dest/$path"
done
