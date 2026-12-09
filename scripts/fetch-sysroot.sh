#!/usr/bin/env bash
# Fetch the C library the test images' dynamically linked programs are
# loaded with, and unpack it to sysroot/, from where scripts/build.sh puts
# it into an image that is not a release's.
#
# A program built for Linux the ordinary way brings its own code and names
# the rest: the dynamic loader (/lib64/ld-linux-x86-64.so.2) and shared
# libraries (libc.so.6, libm.so.6, libstdc++.so.6, libgcc_s.so.1). The
# tests take them, unchanged, from Debian 13 (glibc 2.41, GCC 14), built
# for any x86-64 CPU. The packages are pinned by checksum
# (tests/fixtures/sysroot/packages.txt).
#
# They are for tests alone: not part of the repository (sysroot/ is
# ignored), and never published. They are licensed under the LGPL and the
# GPL with the GCC runtime exception, and an image that contains them
# passes them on, with what that asks for; a release's image carries
# none. On an installed MyOS the C library is Debian's own, which
# `userland install debian` brings from Debian's archive.
#
# Usage: scripts/fetch-sysroot.sh     (does nothing if sysroot/ is complete)
set -euo pipefail
cd "$(dirname "$0")/.."  # run from the repository root
dest=sysroot
stamp="$dest/.complete"
# <file in Debian's pool> <sha256>
mapfile -t packages < <(grep -v '^#' tests/fixtures/sysroot/packages.txt | grep -v '^$')
# The mirror drops a file when a newer one replaces it; the snapshot
# archive keeps every one.
mirrors=(
    "https://deb.debian.org/debian"
    "https://snapshot.debian.org/archive/debian/20261120T000000Z"
)
# What an image gets: the loader where programs name it, the libraries
# where that loader looks first.
libdir="lib/x86_64-linux-gnu"
libs=(libc.so.6 libm.so.6 libdl.so.2 libpthread.so.0 librt.so.1 libresolv.so.2 libgcc_s.so.1 libstdc++.so.6)

want="$(printf '%s\n' "${packages[@]}" "${libs[@]}" | sha256sum | cut -d' ' -f1)"
if [[ -f "$stamp" && "$(cat "$stamp")" == "$want" ]]; then
    echo "sysroot: $dest (up to date)"
    exit 0
fi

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
mkdir -p "$dest/lib64" "$dest/$libdir"
# Real files, not Debian's symbolic links: the initrd has none.
cp -L "$work/root/usr/lib64/ld-linux-x86-64.so.2" "$dest/lib64/" 2>/dev/null ||
    cp -L "$work/root/usr/$libdir/ld-linux-x86-64.so.2" "$dest/lib64/"
for lib in "${libs[@]}"; do
    cp -L "$work/root/usr/$libdir/$lib" "$dest/$libdir/"
done
echo "$want" >"$stamp"
echo "sysroot: $dest"
ls -l "$dest/lib64" "$dest/$libdir"
