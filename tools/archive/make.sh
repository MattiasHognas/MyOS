#!/usr/bin/env bash
# Make the archive: the part of Debian's own archive that CI's `apt`
# installs from, as one tar archive the QEMU scenario `userland` unpacks
# on the host and serves to the machine under test (`tools/net-peer
# --serve`; docs/development.md, "The archive").
#
# In it, below debian/, as Debian's archive has them at the seed's
# snapshot (the `archive` line of tools/archive/packages.list):
#
# - dists/trixie/InRelease: Debian's own, with its signature, which the
#   `apt` of the installed Debian checks with the keys the seed's
#   debian-archive-keyring brought. Checked here against the checksum
#   below.
# - dists/trixie/main/binary-amd64/Packages.xz: Debian's own index, all
#   of it (9.7 MiB, some 70 000 packages), since it is the file
#   InRelease's signature covers: one cut down to the packages here would
#   be an index of ours, which `apt` could only be told to trust. Checked
#   against the checksum InRelease has for it, and also there under the
#   name `apt` asks for (by-hash/SHA256/<its checksum>, a hard link).
# - pool/...: the `.deb` files of tools/archive/packages.list, byte for
#   byte, each checked against its size and checksum there. They are the
#   packages of tools/archive/names.txt and what those need beyond the
#   seed's (`tools/userland-list --needed-by` makes the list). The seed's
#   own 69 packages are not in it.
#
# Only CI runs this (the "Seed" workflow, .github/workflows/seed.yml),
# which keeps the archive as its run's artifact; every other build
# fetches that (`scripts/fetch-seed.sh archive`), by the checksum in
# tools/archive/archive.sha256. It is not published: it is Debian's
# binaries, which no release carries. It can be run by hand: it needs
# curl, sha256sum and GNU tar, and no rights.
#
# The same bytes come every time: the files are the snapshot's, and they
# are packed in name order, with one time and no owner's name.
#
# What it asks of Debian's snapshot archive are plain fetches by curl,
# which say nothing but curl's own name and version.
#
# Usage: tools/archive/make.sh <dir>   writes <dir>/archive.tar and
#        <dir>/SHA256SUMS, and prints the checksum to put in
#        tools/archive/archive.sha256.
set -euo pipefail
dir="${1:?Usage: $0 <dir>}"
here="$(cd "$(dirname "$0")" && pwd)"
list="$here/packages.list"

SUITE=trixie
INRELEASE_SHA256=0584fba32e13e0ab8285fb16c27adea1ec03a73669c18702821094fd6ca86675
index=main/binary-amd64/Packages.xz

mirror="$(awk '$1 == "archive" {print $2; exit}' "$list")"
mirror="${mirror%/}"
[[ "$mirror" =~ ^http://snapshot\.debian\.org/archive/debian/([0-9]{8})T[0-9]{6}Z$ ]] || {
    echo "archive: $list names no snapshot of Debian's archive: $mirror" >&2
    exit 1
}
# One time for every file: the snapshot's day.
day="${BASH_REMATCH[1]}"
stamp="$(date -u -d "${day:0:4}-${day:4:2}-${day:6:2}" +%s)"

mkdir -p "$dir"
dir="$(cd "$dir" && pwd)"
tree="$dir/tree"
rm -rf "$tree" "$dir/archive.tar" "$dir/SHA256SUMS"
mkdir -p "$tree/debian/dists/$SUITE/$(dirname "$index")/by-hash/SHA256"

# Fetch $1 (a path below the snapshot) to $2. The snapshot archive
# answers slowly at times and refuses now and then: tried again.
fetch() {
    mkdir -p "$(dirname "$2")"
    curl -fsSL --retry 5 --retry-all-errors --connect-timeout 20 --max-time 600 -o "$2" "$mirror/$1"
}
# $1 is the file $2 of $3 bytes with the SHA-256 $4, or this ends.
check() {
    [[ "$(stat -c %s "$2")" == "$3" ]] || { echo "archive: $1 is $(stat -c %s "$2") bytes, not $3" >&2; exit 1; }
    echo "$4  $2" | sha256sum -c --quiet --status || { echo "archive: $1 has not the SHA-256 $4" >&2; exit 1; }
}

dists="$tree/debian/dists/$SUITE"
fetch "dists/$SUITE/InRelease" "$dists/InRelease"
check InRelease "$dists/InRelease" "$(stat -c %s "$dists/InRelease")" "$INRELEASE_SHA256"
# The index's line among InRelease's SHA-256 ones (64 digits; the MD5
# lines before them have 32).
read -r index_sum index_size _ < <(awk -v f="$index" '$3 == f && length($1) == 64' "$dists/InRelease")
[[ -n "${index_sum:-}" ]] || { echo "archive: InRelease has no SHA-256 for $index" >&2; exit 1; }
fetch "dists/$SUITE/$index" "$dists/$index"
check "$index" "$dists/$index" "$index_size" "$index_sum"
ln "$dists/$index" "$dists/$(dirname "$index")/by-hash/SHA256/$index_sum"

packages=0
bytes=0
while read -r name version size sum path; do
    [[ -z "$name" || "$name" == \#* || "$name" == archive ]] && continue
    [[ "$path" == pool/*.deb && "$path" != *..* ]] || { echo "archive: $list: a path that is no package's: $path" >&2; exit 1; }
    fetch "$path" "$tree/debian/$path"
    check "$name $version" "$tree/debian/$path" "$size" "$sum"
    packages=$((packages + 1))
    bytes=$((bytes + size))
done <"$list"
((packages > 0)) || { echo "archive: $list names no package" >&2; exit 1; }

tar --format=gnu --sort=name --mtime="@$stamp" --owner=0 --group=0 --numeric-owner --mode=u=rwX,go=rX \
    -cf "$dir/archive.tar" -C "$tree" debian
rm -rf "$tree"
(cd "$dir" && sha256sum archive.tar >SHA256SUMS)
echo "archive: $packages packages ($((bytes / 1048576)) MiB), InRelease and $index ($((index_size / 1048576)) MiB): $(($(stat -c %s "$dir/archive.tar") / 1048576)) MiB packed"
echo "archive: sha256 $(cut -d' ' -f1 "$dir/SHA256SUMS")"
