#!/usr/bin/env bash
# Build the Mesa CI's GPU scenarios run on the host, from a pinned,
# checksum-verified source release: only the CPU renderers, llvmpipe for
# OpenGL (through EGL and GBM, as QEMU's OpenGL display and virglrenderer
# use it) and lavapipe for Vulkan (what Venus runs on), with no X11, no
# Wayland and no hardware drivers. Ubuntu 24.04's Mesa (25.2) crashes
# QEMU when Venus's buffers are shared through /dev/udmabuf; a newer one
# does not. It is installed into a prefix of its own, which nothing uses
# unless asked: scripts/test-qemu.sh runs QEMU on it when MYOS_MESA names
# that prefix (CI sets it where the GPU scenarios run). Does nothing if
# that version is already installed in <prefix> (e.g. restored from the
# CI cache).
#
# Mesa needs a newer meson than Ubuntu's (1.3): a pinned release of
# meson is run from its unpacked source, never installed.
#
# Build dependencies (Ubuntu): gcc g++ pkg-config ninja-build python3
#   python3-mako python3-yaml python3-packaging bison flex llvm-20-dev
#   libdrm-dev libglvnd-dev libexpat1-dev zlib1g-dev libzstd-dev glslang-tools
# What the build runs with (Ubuntu; scripts/ci-debs.sh): libllvm20
#   libdrm2 libglvnd0 libegl1 libexpat1 zlib1g libzstd1, and a DRM render
#   node (vgem's without a GPU).
#
# Usage: install-mesa.sh <prefix>
# Afterwards: MYOS_MESA=<prefix> scripts/test-qemu.sh virgl desktop_virgl
set -euo pipefail

# The versions and their checksums are in tools.versions.
# shellcheck source=../tools.versions
source "$(dirname "$0")/../tools.versions"
version="$MESA_VERSION"
url="https://archive.mesa3d.org/mesa-$version.tar.xz"
meson_url="https://github.com/mesonbuild/meson/releases/download/$MESON_VERSION/meson-$MESON_VERSION.tar.gz"
llvm_config="/usr/lib/llvm-$MESA_LLVM_VERSION/bin/llvm-config"

prefix="${1:?usage: $0 <prefix>}"
mkdir -p "$prefix"
prefix="$(cd "$prefix" && pwd)"
stamp="$prefix/share/mesa-version"
if [[ -f "$stamp" && "$(cat "$stamp")" == "$version" ]] &&
    compgen -G "$prefix/lib/libgallium-*.so" >/dev/null &&
    [[ -e "$prefix/lib/libvulkan_lvp.so" && -e "$prefix/lib/libgbm.so.1" ]]; then
    echo "Mesa $version already installed in $prefix"
    exit 0
fi
[[ -x "$llvm_config" ]] || {
    echo "install-mesa.sh: no $llvm_config (Ubuntu: llvm-$MESA_LLVM_VERSION-dev)" >&2
    exit 1
}

work="$(mktemp -d)"
trap 'rm -rf "${work:?}"' EXIT

curl -fsSL --retry 3 --connect-timeout 20 --max-time 900 -o "$work/mesa.tar.xz" "$url"
echo "$MESA_SHA256  $work/mesa.tar.xz" | sha256sum -c --quiet
curl -fsSL --retry 3 --connect-timeout 20 --max-time 300 -o "$work/meson.tar.gz" "$meson_url"
echo "$MESON_SHA256  $work/meson.tar.gz" | sha256sum -c --quiet
tar -xzf "$work/meson.tar.gz" -C "$work"
tar -xJf "$work/mesa.tar.xz" -C "$work"
meson=(python3 "$work/meson-$MESON_VERSION/meson.py")

# The LLVM to build with is named, not found: a runner has several.
printf '[binaries]\nllvm-config = %s\n' "'$llvm_config'" >"$work/native.ini"

# OpenGL (desktop and ES 2 on) through EGL and GBM on a render node,
# registered with libglvnd as a vendor of its own; Vulkan's lavapipe.
# Nothing downloaded beside the release (no subprojects), no tools, no
# tests, no shader cache on disk (each QEMU run starts afresh anyway).
cd "$work/mesa-$version"
"${meson[@]}" setup build --native-file "$work/native.ini" --wrap-mode=nodownload \
    --prefix="$prefix" --libdir=lib --buildtype=release -Db_ndebug=true \
    -Dplatforms= -Dgallium-drivers=llvmpipe -Dvulkan-drivers=swrast \
    -Degl=enabled -Dgbm=enabled -Dglx=disabled -Dglvnd=enabled -Dopengl=true -Dgles1=disabled -Dgles2=enabled \
    -Dllvm=enabled -Dshared-llvm=enabled -Dllvm-orcjit=false \
    -Dgallium-va=disabled -Dgallium-rusticl=false -Dvideo-codecs= -Dvulkan-layers= -Dtools= \
    -Dbuild-tests=false -Dvalgrind=disabled -Dlibunwind=disabled -Dlmsensors=disabled \
    -Dxmlconfig=disabled -Dperfetto=false -Dteflon=false -Dshader-cache=disabled \
    -Dvulkan-icd-dir="$prefix/share/vulkan/icd.d" >"$work/setup.log" ||
    { tail -n 40 "$work/setup.log" >&2; exit 1; }
ninja -C build >/dev/null
ninja -C build install >/dev/null
rm -rf "${prefix:?}/include" "${prefix:?}/lib/pkgconfig"
# lavapipe's manifest names its library relative to itself, as the
# Vulkan loader allows, so that <prefix> can be moved; EGL's names its
# library alone, found through LD_LIBRARY_PATH.
sed -i "s|\"$prefix/lib/|\"../../../lib/|" "$prefix"/share/vulkan/icd.d/lvp_icd.*.json
grep -q '"../../../lib/libvulkan_lvp.so"' "$prefix"/share/vulkan/icd.d/lvp_icd.*.json
echo "$version" >"$stamp"
echo "Mesa $version in $prefix: $(du -sh "$prefix" | cut -f1)"
ls "$prefix/lib" "$prefix/share/vulkan/icd.d" "$prefix/share/glvnd/egl_vendor.d"
