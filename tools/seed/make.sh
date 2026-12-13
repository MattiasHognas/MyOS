#!/usr/bin/env bash
# Make the seed: Debian's first tree, the smallest one `apt` runs in, as
# the plain tar archive CI's QEMU scenario `seed` has MyOS unpack into a
# userland tree of an empty state volume (app/bin/seed.zig;
# docs/development.md, "The seed").
#
# It is `mmdebstrap`'s "apt" variant (the packages marked Essential, with
# what they need, and apt) of Debian 13 "trixie" for amd64, from the
# archive as snapshot.debian.org kept it at one moment (SNAPSHOT below),
# so that the same packages at the same versions come every time; what
# they were is written to packages.txt beside the archive. Only CI runs
# this (the "Seed" workflow, .github/workflows/seed.yml), on its Ubuntu
# runner, as root (mmdebstrap's "root" mode: Ubuntu does not let a user
# make namespaces of their own): every other build fetches the archive
# it kept as its run's artifact (scripts/fetch-seed.sh), by the checksum
# in tools/seed/seed.sha256. It is not published.
#
# Kept out of the tree: device nodes (MyOS's /dev is the kernel's), and
# the manuals, documentation other than the copyright files, and
# translations, through dpkg's path-exclude, which stays in the tree
# (/etc/dpkg/dpkg.cfg.d/99mmdebstrap), so packages installed later leave
# them out too, as Debian's own container images do. And the two files
# mmdebstrap copies from the host it runs on: /etc/resolv.conf (the
# runner's resolver, at an address MyOS has nothing at; without the file
# the kernel's own is seen there, with the name server DHCP gave) and
# /etc/hostname (the runner's name). Both differ from one runner to the
# next, so the archive's checksum would too.
#
# Usage: tools/seed/make.sh <dir>   writes <dir>/seed.tar, <dir>/packages.txt
#        and <dir>/SHA256SUMS, and prints the checksum to put in
#        tools/seed/seed.sha256.
set -euo pipefail
dir="${1:?Usage: $0 <dir>}"

# The archive's moment: the same one scripts/fetch-sysroot.sh takes the
# test images' C library at.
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

# The keys trixie is signed with, from Debian's own package of them at
# that moment (the runner's Ubuntu has an older one, without them): the
# package fetched, checked against the checksum here, and its keys
# unpacked for apt to verify the archive with. Where the checksum was
# taken from when it was pinned is not recorded: it anchors to the
# snapshot alone, not to a key held from elsewhere, so the trust in the
# seed's packages is the trust in snapshot.debian.org at that first
# fetch, and from then on the same bytes are required. It is the one
# app/userlands/debian.list has for the package, which the QEMU
# scenario `userland` holds against the index in the pinned archive
# (`userland-list --check`), whose InRelease is pinned the same way
# (tools/archive/make.sh) and verified with these keys by the installed
# Debian's apt: the three agree, none is checked against a key from
# outside the snapshot.
KEYRING_DEB=pool/main/d/debian-archive-keyring/debian-archive-keyring_2025.1_all.deb
KEYRING_SHA256=9ea7778e443144ca490668737a8ab22dd3e748bb99e805e22ec055abeb3c7fac
keys="$(mktemp -d)"
trap 'rm -rf "$keys"' EXIT
curl -fsSL --retry 5 --retry-all-errors -o "$keys/keyring.deb" "$mirror/$KEYRING_DEB"
echo "$KEYRING_SHA256  $keys/keyring.deb" | sha256sum -c --quiet -
dpkg-deb -x "$keys/keyring.deb" "$keys/root"
keyring="$keys/root/etc/apt/trusted.gpg.d"
chmod -R a+rX "$keys"
excludes=(
    --dpkgopt='path-exclude=/usr/share/man/*'
    --dpkgopt='path-exclude=/usr/share/info/*'
    --dpkgopt='path-exclude=/usr/share/doc/*'
    --dpkgopt='path-include=/usr/share/doc/*/copyright'
    --dpkgopt='path-exclude=/usr/share/locale/*'
    --dpkgopt='path-exclude=/usr/share/lintian/*'
)
# apt is told not to mind a Release file past its Valid-Until (the
# snapshot is pinned on purpose, and an old one of a suite that has the
# field would be refused), and to try a fetch again before it gives up.
# Whether trixie's own InRelease at this snapshot has a Valid-Until is
# not checked here: the installed Debian's `apt-get update` against the
# same InRelease passes without this option (the QEMU scenario
# `userland`, session-userland-apt.txt), so it is past none that apt
# minds; the option is a guard, not a need found.
mmdebstrap \
    --mode=root \
    --variant="$VARIANT" \
    --architectures="$ARCH" \
    --format=tar \
    --skip=output/dev \
    --keyring="$keyring" \
    --aptopt='Acquire::Check-Valid-Until "false"' \
    --aptopt='Acquire::Retries "5"' \
    --customize-hook='rm -f "$1/etc/resolv.conf" "$1/etc/hostname"' \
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
