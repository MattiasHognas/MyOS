#!/usr/bin/env bash
# Make the seed: Debian's first tree, the smallest one `apt` runs in, as
# the plain tar archive MyOS unpacks onto an empty state volume at its
# first boot (app/bin/seed.zig; docs/development.md, "The seed").
#
# It is `mmdebstrap`'s "apt" variant (the packages marked Essential, with
# what they need, and apt) of Debian 13 "trixie" for amd64, from the
# archive as snapshot.debian.org kept it at one moment (SNAPSHOT below),
# so that the same packages at the same versions come every time; what
# they were is written to packages.txt beside the archive. Only CI runs
# this (the "Seed" workflow, .github/workflows/seed.yml), on its Ubuntu
# runner, as root (mmdebstrap's "root" mode: Ubuntu does not let a user
# make namespaces of their own): every other build fetches the archive
# it published (scripts/fetch-seed.sh), by the checksum in
# tools/seed/seed.sha256.
#
# Kept out of the tree: device nodes (MyOS's /dev is the kernel's), and
# the manuals, documentation other than the copyright files, and
# translations, through dpkg's path-exclude, which stays in the tree
# (/etc/dpkg/dpkg.cfg.d/99mmdebstrap), so packages installed later leave
# them out too, as Debian's own container images do.
#
# Usage: tools/seed/make.sh <dir>   writes <dir>/seed.tar, <dir>/packages.txt
#        and <dir>/SHA256SUMS, and prints the checksum to put in
#        tools/seed/seed.sha256.
set -euo pipefail
dir="${1:?Usage: $0 <dir>}"

# The archive's moment: the same one tools/add-glibc pins its packages at.
SNAPSHOT=20261120T000000Z
SUITE=trixie
ARCH=amd64
VARIANT=apt

mkdir -p "$dir"
dir="$(cd "$dir" && pwd)"
tar="$dir/seed.tar"
rm -f "$tar" "$dir/packages.txt" "$dir/SHA256SUMS"

# Times in the tree no later than the snapshot (mmdebstrap clamps them),
# so the archive does not say when it was made.
SOURCE_DATE_EPOCH="$(date -u -d "${SNAPSHOT:0:4}-${SNAPSHOT:4:2}-${SNAPSHOT:6:2}" +%s)"
export SOURCE_DATE_EPOCH

mirror="http://snapshot.debian.org/archive/debian/$SNAPSHOT"
excludes=(
    --dpkgopt='path-exclude=/usr/share/man/*'
    --dpkgopt='path-exclude=/usr/share/info/*'
    --dpkgopt='path-exclude=/usr/share/doc/*'
    --dpkgopt='path-include=/usr/share/doc/*/copyright'
    --dpkgopt='path-exclude=/usr/share/locale/*'
    --dpkgopt='path-exclude=/usr/share/lintian/*'
)
# The snapshot's Release files are past their Valid-Until: apt is told
# not to mind (the snapshot is pinned on purpose), and to try a fetch
# again before it gives up.
mmdebstrap \
    --mode=root \
    --variant="$VARIANT" \
    --architectures="$ARCH" \
    --format=tar \
    --skip=output/dev \
    --aptopt='Acquire::Check-Valid-Until "false"' \
    --aptopt='Acquire::Retries "5"' \
    "${excludes[@]}" \
    "$SUITE" "$tar" "deb $mirror $SUITE main"

# What is in it: each package and its version, from the tree's own dpkg
# database, in name order.
tar -xOf "$tar" ./var/lib/dpkg/status |
    awk '/^Package: /{p=$2} /^Version: /{v=$2} /^$/{if(p!="")print p, v; p=""; v=""} END{if(p!="")print p, v}' |
    sort >"$dir/packages.txt"

(cd "$dir" && sha256sum seed.tar >SHA256SUMS)
sum="$(cut -d' ' -f1 "$dir/SHA256SUMS")"
packed=$(stat -c %s "$tar")
unpacked=$(tar -tvf "$tar" | awk '{s+=$3} END{print s}')
echo "seed: $(wc -l <"$dir/packages.txt") packages, $((packed / 1048576)) MiB packed, $((unpacked / 1048576)) MiB in its files"
echo "seed: sha256 $sum"
