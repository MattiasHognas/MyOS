#!/usr/bin/env bash
# Build niri, the second desktop's compositor, for the QEMU scenario
# `desktop_niri`: niri is in no Debian release, so it is built here from
# its own pinned source release and served to the machine under test as
# the archive is (docs/development.md, "niri"). Nothing of MyOS's own
# depends on it, and no release carries it.
#
# What goes in, each pinned in tools.versions:
#
# - niri's source, GitHub's archive of the release's tag, and the crates
#   it is built with, niri's own archive of them beside that release
#   (`cargo vendor`, Smithay's git revision among them): both checked by
#   their SHA-256, and the build runs with no network (`--offline`), from
#   Cargo.lock as it is (`--locked`);
# - the container it is built in: Debian 13's image, by its digest;
# - Rust, the C compiler and the libraries' headers, from Debian's
#   snapshot archive at the archive's two snapshots
#   (tools/archive/packages.list and updates.list), so the libraries it
#   is linked against are the ones the archive the machine under test
#   installs from has.
#
# It is built without its default features (`--no-default-features`):
# no D-Bus, no systemd, no PipeWire. The binary is stripped.
#
# Needs podman (the build runs in a container with no rights of its own)
# and curl, sha256sum, tar. Does nothing if this version is already in
# <dir> (e.g. restored from the CI cache).
#
# Usage: tools/niri/build.sh <dir>   writes <dir>/niri and <dir>/niri-version
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../../tools.versions
source "$here/../../tools.versions"
version="$NIRI_VERSION"
src_url="https://github.com/niri-wm/niri/archive/refs/tags/v$version.tar.gz"
vendor_url="https://github.com/niri-wm/niri/releases/download/v$version/niri-$version-vendored-dependencies.tar.xz"
# The archive's two snapshots: the seed's, and the later one its newer
# libc6 is from (Debian's image has that one already).
snapshots=()
for list in packages.list updates.list; do
    at="$(awk '$1 == "archive" {print $2; exit}' "$here/../archive/$list")"
    at="${at%/}"
    [[ "$at" =~ ^http://snapshot\.debian\.org/archive/debian/[0-9]{8}T[0-9]{6}Z$ ]] || {
        echo "niri: tools/archive/$list names no snapshot: $at" >&2
        exit 1
    }
    snapshots+=("$at")
done

dir="${1:?usage: $0 <dir>}"
mkdir -p "$dir"
dir="$(cd "$dir" && pwd)"
stamp="$dir/niri-version"
if [[ -x "$dir/niri" && -f "$stamp" && "$(cat "$stamp")" == "$version" ]]; then
    echo "niri $version already built in $dir"
    exit 0
fi
command -v podman >/dev/null || { echo "niri: podman is needed to build it" >&2; exit 1; }

work="$(mktemp -d "$dir/build.XXXXXX")"
cid=""
trap '[[ -z "$cid" ]] || podman rm -f "$cid" >/dev/null 2>&1; rm -rf "${work:?}"' EXIT
curl -fsSL --retry 3 --connect-timeout 20 --max-time 600 -o "$work/niri.tar.gz" "$src_url"
echo "$NIRI_SHA256  $work/niri.tar.gz" | sha256sum -c --quiet
curl -fsSL --retry 3 --connect-timeout 20 --max-time 900 -o "$work/vendor.tar.xz" "$vendor_url"
echo "$NIRI_VENDOR_SHA256  $work/vendor.tar.xz" | sha256sum -c --quiet
tar -xzf "$work/niri.tar.gz" -C "$work"
src="$work/niri-$version"
tar -xJf "$work/vendor.tar.xz" -C "$src"
mkdir -p "$src/.cargo"
cat >"$src/.cargo/config.toml" <<'EOF'
[source.crates-io]
replace-with = "vendored-sources"

[source."git+https://github.com/Smithay/smithay.git?rev=ff5fa7df392cecfba049ffed55cdaa4e98a8e7ef"]
git = "https://github.com/Smithay/smithay.git"
rev = "ff5fa7df392cecfba049ffed55cdaa4e98a8e7ef"
replace-with = "vendored-sources"

[source.vendored-sources]
directory = "vendor"
EOF
# The git source above is the one Cargo.lock names; a release that moves
# Smithay must move it here too.
grep -qF 'git+https://github.com/Smithay/smithay.git?rev=ff5fa7df392cecfba049ffed55cdaa4e98a8e7ef#' "$src/Cargo.lock" || {
    echo "niri: Cargo.lock names another Smithay revision than tools/niri/build.sh" >&2
    exit 1
}

# In the container: Debian's sources replaced by the snapshot, the build's
# packages installed, then the build with no network to reach.
cat >"$work/inside.sh" <<EOF
set -eu
rm -f /etc/apt/sources.list.d/*
echo 'deb [check-valid-until=no] ${snapshots[0]} trixie main' >/etc/apt/sources.list
echo 'deb [check-valid-until=no] ${snapshots[1]} trixie main' >>/etc/apt/sources.list
apt-get -o Acquire::Retries=5 -o Acquire::http::Timeout=60 update -qq
DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=5 install -y -qq --no-install-recommends \\
    cargo rustc gcc libc6-dev pkg-config clang libudev-dev libgbm-dev libxkbcommon-dev libegl-dev \\
    libwayland-dev libinput-dev libseat-dev libpango1.0-dev libdisplay-info-dev libdrm-dev libpixman-1-dev >/dev/null
EOF
cat >"$work/build.sh" <<'EOF'
set -eu
cd /src
export CARGO_HOME=/src/.cargo-home
cargo build --release --locked --offline --no-default-features
strip -o /src/niri target/release/niri
EOF
image="niri-build-$version"
# The packages in a layer of its own, then the build with --network=none.
cid="$(podman create --network=host "docker.io/library/debian@$NIRI_IMAGE" sh /inside.sh)"
podman cp "$work/inside.sh" "$cid:/inside.sh"
podman start -a "$cid"
podman commit -q "$cid" "localhost/$image" >/dev/null
podman rm -f "$cid" >/dev/null
cid=""
podman run --rm --network=none -v "$src:/src:Z" -v "$work/build.sh:/build.sh:ro,Z" "localhost/$image" sh /build.sh
podman rmi -f "localhost/$image" >/dev/null || true
install -m 0755 "$src/niri" "$dir/niri"
echo "$version" >"$stamp"
echo "niri $version: $dir/niri ($(stat -c %s "$dir/niri") bytes, SHA-256 $(sha256sum "$dir/niri" | cut -d' ' -f1))"
