#!/usr/bin/env bash
# The packages from Ubuntu that CI's jobs run with (not the ones tools are
# built with): fetched once by the tools job and kept in a cache, then
# installed from there by every job, so that a run whose tools are cached
# does not fetch anything from Ubuntu's mirror (each fetch is a chance for
# a mirror to fail the job, as it did 2026-12-01).
#
#   dosfstools, mtools  fsck.fat, mdir and mtype check the FAT32 volumes
#                       MyOS writes (QEMU tests and host tests)
#   libslirp0, libpixman-1-0, libglib2.0-0t64
#                       shared libraries of the QEMU build CI caches
#   libepoxy0, libgbm1, libdrm2, libvulkan1, libopengl0 and what they need
#                       shared libraries of the QEMU build CI caches, beside
#                       the virglrenderer built into it
#   libegl1, libegl-mesa0, libgl1-mesa-dri, mesa-libgallium, libllvm20,
#   mesa-vulkan-drivers and what they need
#                       Mesa's OpenGL and Vulkan on the CPU (llvmpipe,
#                       lavapipe) on a runner with no GPU; libllvm20,
#                       libglvnd0 and libegl1 are also what the Mesa CI
#                       builds (scripts/install-mesa.sh), which the virgl
#                       scenarios' QEMU draws with, runs with
#   libdw1t64, libelf1t64
#                       shared libraries of the kcov build CI caches
#   erofs-utils         mkfs.erofs, fsck.erofs and dump.erofs: the host tests
#                       read the compressed images Linux's tool makes and
#                       check those tools/mkerofs makes (tests/host/erofs_z_test.zig)
#
# Usage: ci-debs.sh fetch <dir>     download the packages into <dir>
#        ci-debs.sh install <dir>   install those of them that are not
#                                   installed; if that fails, install them
#                                   from the mirror instead
# The CI cache of <dir> is keyed on this file: changing the list fetches
# them again.
set -euo pipefail

packages=(dosfstools mtools libslirp0 libpixman-1-0 libglib2.0-0t64 libdw1t64 libelf1t64 erofs-utils
    libepoxy0 libgbm1 libdrm2 libdrm-common libdrm-amdgpu1 libdrm-intel1 libpciaccess0 libvulkan1 libopengl0 libglvnd0
    libegl1 libegl-mesa0 libgl1-mesa-dri mesa-libgallium libllvm20 mesa-vulkan-drivers libwayland-client0
    libx11-6 libx11-data libx11-xcb1 libxau6 libxdmcp6 libxcb1 libxcb-dri3-0 libxcb-present0 libxcb-randr0 libxcb-sync1
    libxcb-xfixes0 libxcb-shm0 libxshmfence1 libsensors5 libsensors-config libedit2 libbsd0 libxml2 libicu74 libexpat1)
apt_opts=(-o Acquire::Retries=5 -o Acquire::http::Timeout=30)

from_mirror() {
    sudo apt-get "${apt_opts[@]}" update
    # (-f: also mends what a failed dpkg -i of the cached ones left half done)
    sudo apt-get "${apt_opts[@]}" install -y -f --no-install-recommends "${packages[@]}"
}

dir="${2:?usage: $0 fetch|install <dir>}"
case "$1" in
    fetch)
        mkdir -p "$dir"
        sudo apt-get "${apt_opts[@]}" update
        (cd "$dir" && apt-get "${apt_opts[@]}" download "${packages[@]}")
        ls -l "$dir"
        ;;
    install)
        # Only the ones the runner does not have: one it has (perhaps a
        # newer version) is left alone.
        missing=() found=0
        for deb in "$dir"/*.deb; do
            [[ -e "$deb" ]] || continue
            found=$((found + 1))
            name="$(dpkg-deb -f "$deb" Package)"
            if [[ "$(dpkg-query -W -f '${Status}' "$name" 2>/dev/null)" != "install ok installed" ]]; then
                missing+=("$deb")
            fi
        done
        if ((found == 0)); then
            echo "warning: no packages in $dir; installing from the mirror" >&2
            from_mirror
        elif ((${#missing[@]} == 0)); then
            echo "all of ${packages[*]} installed already"
        elif sudo dpkg -i "${missing[@]}"; then
            echo "installed from the cache: ${missing[*]##*/}"
        else
            echo "warning: the cached packages did not install; installing from the mirror" >&2
            from_mirror
        fi
        ;;
    *)
        echo "usage: $0 fetch|install <dir>" >&2
        exit 2
        ;;
esac
