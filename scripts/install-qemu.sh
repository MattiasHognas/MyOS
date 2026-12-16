#!/usr/bin/env bash
# Build the QEMU version MyOS is developed and tested with, from a pinned,
# checksum-verified source release: only the x86-64 system emulator, with
# no audio and no display but VNC and headless OpenGL ones. Ubuntu's
# package is several major versions older. virglrenderer, pinned too, is
# built first into the same prefix: it is what a virtio-gpu's 3D commands
# (`-device virtio-gpu-gl`, virgl and Venus) are run by on the host, on
# the host's OpenGL and Vulkan (Mesa's llvmpipe and lavapipe where there
# is no GPU). Does nothing if that version is already installed in
# <prefix>, with virglrenderer, and runs (e.g. restored from the CI cache).
# Build dependencies (Ubuntu):
#   ninja-build meson pkg-config python3-venv python3-yaml libglib2.0-dev
#   libpixman-1-dev libslirp-dev libepoxy-dev libdrm-dev libgbm-dev libvulkan-dev
# What the build runs with (Ubuntu; scripts/ci-debs.sh): libglib2.0-0t64
#   libpixman-1-0 libslirp0 libepoxy0 libgbm1 libdrm2 libvulkan1 libopengl0,
#   and for the 3D side Mesa's libegl1 libegl-mesa0 libgl1-mesa-dri
#   mesa-vulkan-drivers, and a DRM render node (without a GPU, the
#   kernel's vgem gives one).
#
# Usage: install-qemu.sh <prefix>
# Afterwards: add <prefix>/bin to PATH.
set -euo pipefail

# The versions and their checksums are in tools.versions.
source "$(dirname "$0")/../tools.versions"
version="$QEMU_VERSION"
sha256="$QEMU_SHA256"
url="https://download.qemu.org/qemu-$version.tar.xz"
virgl_version="$VIRGLRENDERER_VERSION"
virgl_sha256="$VIRGLRENDERER_SHA256"
virgl_url="https://gitlab.freedesktop.org/virgl/virglrenderer/-/archive/$virgl_version/virglrenderer-$virgl_version.tar.bz2"

prefix="${1:?usage: $0 <prefix>}"
mkdir -p "$prefix"
prefix="$(cd "$prefix" && pwd)"
qemu="$prefix/bin/qemu-system-x86_64"
if [[ -x "$qemu" ]] && "$qemu" --version 2>/dev/null | head -n 1 | grep -qF "version $version" &&
    [[ -e "$prefix/lib/libvirglrenderer.so.1" ]] && "$qemu" -device help 2>/dev/null | grep -qF '"virtio-gpu-gl-pci"'; then
    echo "QEMU $version with virglrenderer $virgl_version already installed in $prefix"
    exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "${work:?}"' EXIT

curl -fsSL --retry 3 --connect-timeout 20 --max-time 900 -o "$work/qemu.tar.xz" "$url"
echo "$sha256  $work/qemu.tar.xz" | sha256sum -c --quiet
curl -fsSL --retry 3 --connect-timeout 20 --max-time 900 -o "$work/virglrenderer.tar.bz2" "$virgl_url"
echo "$virgl_sha256  $work/virglrenderer.tar.bz2" | sha256sum -c --quiet

# virglrenderer: OpenGL through EGL (no GLX, no X), and Venus, the
# Vulkan side, whose commands a render server of its own runs (in
# <prefix>/libexec). No video, no native contexts, no tests.
tar -xjf "$work/virglrenderer.tar.bz2" -C "$work"
(
    cd "$work/virglrenderer-$virgl_version"
    meson setup build --prefix="$prefix" --libdir=lib --buildtype=release \
        -Dplatforms=egl -Dvenus=true -Dvideo=false -Dtests=false -Ddrm-renderers=[] >/dev/null
    ninja -C build >/dev/null
    ninja -C build install >/dev/null
)

tar -xJf "$work/qemu.tar.xz" -C "$work"
cd "$work/qemu-$version"
# Everything optional is off, then what is used is named: TCG is what the
# tests run on, KVM costs nothing to keep for local use, and slirp is the
# user networking the tests' network card is on (libslirp's package),
# and VNC, through which the virtio_gpu scenario resizes an output as a
# viewer's window does (it needs no library). OpenGL (with GBM, which it
# finds by itself) and virglrenderer give `-device virtio-gpu-gl`, and the
# D-Bus display with OpenGL (`-display dbus,gl=on,p2p=on`, which needs no
# bus and no client) is what it draws on in the tests: `egl-headless`
# would do too, but with Mesa 26.3 the emulator crashes in Mesa as it
# ends with it. The emulator finds virglrenderer in
# <prefix>/lib wherever <prefix> is.
PKG_CONFIG_PATH="$prefix/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}" \
    ./configure --prefix="$prefix" --target-list=x86_64-softmmu \
    --without-default-features --enable-tcg --enable-kvm --enable-pixman --enable-slirp --enable-vnc \
    --enable-opengl --enable-virglrenderer --enable-gio --enable-dbus-display \
    --extra-ldflags='-Wl,-rpath,$ORIGIN/../lib' \
    --disable-docs --disable-werror >/dev/null
make -j"$(nproc)" >/dev/null
make install >/dev/null
rm -rf "${prefix:?}/share/doc" "${prefix:?}/share/man" "${prefix:?}/include" "${prefix:?}/lib/pkgconfig"
# Firmware for other architectures is most of the install (and of the CI
# cache). Keep what a PC needs: the BIOS, the VGA BIOSes and option ROMs,
# and the keymaps VNC loads.
find "${prefix:?}/share/qemu" -mindepth 1 -maxdepth 1 \
    ! -name 'bios*.bin' ! -name 'vgabios*.bin' ! -name '*.rom' \
    ! -name 'kvmvapic.bin' ! -name 'linuxboot*.bin' ! -name 'multiboot*.bin' ! -name 'pvh.bin' ! -name 'keymaps' \
    -exec rm -rf {} +
"$qemu" --version | head -n 1
"$qemu" -device help | grep -F '"virtio-gpu-gl-pci"'
