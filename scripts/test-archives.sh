#!/usr/bin/env bash
# The archives a host serves to the machine under test in place of
# Debian's (`tools/net-peer --serve`), as functions: sourced by
# scripts/test-qemu.sh (the scenario `userland`) and by
# scripts/test-release.sh (Debian installed on the disk a release's ISO
# installed MyOS onto). Each makes its files in the directory it is
# given, from the repository's root, and is false where it cannot.
# Nothing of what they make is kept or published.

# The "userland" scenario's copy of Debian's archive, in $1: three tiny
# packages (alpha, beta, gamma), their data.tar under xz, zstd and gzip,
# each with a file below /usr and one below /bin (merged /usr), made with
# the host's ar, tar and compressors; and two lists for them (`app/deb.zig`
# reads them), good.list and wrong.list, whose last checksum is wrong.
# False if the host lacks one of the tools.
make_userland_archive() {
    local a="$1" w="$1.work" spec name comp p file sum
    for t in ar tar xz zstd gzip sha256sum; do command -v "$t" >/dev/null || return 1; done
    rm -rf "$a" "$w"
    mkdir -p "$a" "$w"
    a="$(cd "$a" && pwd)" w="$(cd "$w" && pwd)"
    printf '# The "userland" scenario'\''s packages (scripts/test-qemu.sh)\narchive http://archive.invalid/\n' >"$a/good.list"
    for spec in alpha:xz beta:zst gamma:gz; do
        name=${spec%%:*} comp=${spec#*:} p="$w/$name"
        mkdir -p "$p/root/usr/share/userland-test" "$p/root/bin" "$p/control"
        echo "$name from the archive" >"$p/root/usr/share/userland-test/$name"
        printf '#!/bin/sh\necho %s\n' "$name" >"$p/root/bin/$name-tool"
        chmod 755 "$p/root/bin/$name-tool"
        printf 'Package: %s\nVersion: 1.0\nArchitecture: amd64\nMaintainer: nobody <nobody@localhost>\nDescription: a package of the userland scenario\n' "$name" >"$p/control/control"
        echo 2.0 >"$p/debian-binary"
        tar --format=gnu --numeric-owner --owner=0 --group=0 -cf "$p/data.tar" -C "$p/root" . || return 1
        tar --format=gnu --numeric-owner --owner=0 --group=0 -cf "$p/control.tar" -C "$p/control" . || return 1
        case "$comp" in
            xz) xz -6 "$p/data.tar" ;;
            zst) zstd -q -19 --rm "$p/data.tar" ;;
            gz) gzip -9n "$p/data.tar" ;;
        esac || return 1
        file="${name}_1.0_amd64.deb"
        (cd "$p" && ar rc "$a/$file" debian-binary control.tar "data.tar.$comp") || return 1
        sum=$(sha256sum "$a/$file" | cut -d' ' -f1)
        echo "$name 1.0 $(stat -c %s "$a/$file") $sum pool/$file" >>"$a/good.list"
    done
    # gamma's checksum with its first digit changed.
    sed -E '$ s/ ([0-9a-f])([0-9a-f]{63}) / \2\1 /' "$a/good.list" >"$a/wrong.list"
    rm -rf "$w"
}

# An archive as `apt` reads one, beside them in $1, for the scenario's
# boot into the installed Debian: delta (1.0 and 2.0; it depends on
# epsilon) and epsilon (a configuration file, and a script that makes an
# alternative), with the `Packages` that lists them and the `Release`
# that has its checksum, all in one directory (`deb http://host/file ./`).
# `apt-get` there updates from it, installs by name, upgrades, removes
# and purges, through its own http method. False if a tool is missing.
make_apt_archive() {
    local a="$1" w="$1.apt-work" spec name version depends p file
    rm -rf "$w"
    mkdir -p "$w"
    a="$(cd "$a" && pwd)" w="$(cd "$w" && pwd)"
    : >"$a/Packages"
    for spec in delta:1.0:epsilon delta:2.0:epsilon epsilon:1.0:; do
        IFS=: read -r name version depends <<<"$spec"
        p="$w/$name-$version"
        mkdir -p "$p/root/usr/share/userland-test" "$p/root/usr/bin" "$p/control"
        printf '#!/bin/sh\necho %s %s\n' "$name" "$version" >"$p/root/usr/bin/$name-tool"
        chmod 755 "$p/root/usr/bin/$name-tool"
        {
            printf 'Package: %s\nVersion: %s\nArchitecture: amd64\nMaintainer: nobody <nobody@localhost>\n' "$name" "$version"
            [[ -n "$depends" ]] && printf 'Depends: %s\n' "$depends"
            printf 'Description: a package of the userland scenario, for apt\n'
        } >"$p/control/control"
        if [[ "$name" == epsilon ]]; then
            mkdir -p "$p/root/etc"
            echo 'word=kept' >"$p/root/etc/epsilon.conf"
            echo /etc/epsilon.conf >"$p/control/conffiles"
            printf '#!/bin/sh\necho epsilon by its alternative\n' >"$p/root/usr/share/userland-test/epsilon-word"
            chmod 755 "$p/root/usr/share/userland-test/epsilon-word"
            printf '#!/bin/sh\nset -e\nupdate-alternatives --quiet --install /usr/bin/scenario-word scenario-word /usr/share/userland-test/epsilon-word 10\n' >"$p/control/postinst"
            printf '#!/bin/sh\nset -e\n[ "$1" = remove ] && update-alternatives --quiet --remove scenario-word /usr/share/userland-test/epsilon-word\nexit 0\n' >"$p/control/prerm"
            chmod 755 "$p/control/postinst" "$p/control/prerm"
        fi
        echo 2.0 >"$p/debian-binary"
        tar --format=gnu --numeric-owner --owner=0 --group=0 -cf "$p/data.tar" -C "$p/root" . || return 1
        tar --format=gnu --numeric-owner --owner=0 --group=0 -cf "$p/control.tar" -C "$p/control" . || return 1
        xz -6 "$p/data.tar" || return 1
        file="${name}_${version}_amd64.deb"
        (cd "$p" && ar rc "$a/$file" debian-binary control.tar data.tar.xz) || return 1
        {
            cat "$p/control/control"
            printf 'Filename: ./%s\nSize: %s\nSHA256: %s\n\n' "$file" "$(stat -c %s "$a/$file")" "$(sha256sum "$a/$file" | cut -d' ' -f1)"
        } >>"$a/Packages"
    done
    printf 'Origin: the userland scenario\nSuite: scenario\nDate: %s\nSHA256:\n %s %s Packages\n' \
        "$(LC_ALL=C date -Ru)" "$(sha256sum "$a/Packages" | cut -d' ' -f1)" "$(stat -c %s "$a/Packages")" >"$a/Release"
    rm -rf "$w"
}

# The seed's packages beside them in $1, for the scenario's boots that
# install with Debian's own dpkg: the seed holds no .deb (it is a tree,
# installed), so `tools/seed-debs` makes each package again from the
# tree and dpkg's database in it, with their list, seed.list. Nothing of
# it leaves this machine. False without a seed, or with one that is no
# installed Debian tree (a stand-in).
make_seed_archive() {
    local seed="${MYOS_SEED:-zig-out/seed/seed.tar}"
    [[ -f "$seed" && -x zig-out/bin/seed-debs ]] || return 1
    zig-out/bin/seed-debs "$seed" "$1" >"$1.seed-debs.log" 2>&1
}

# The archive (tools/archive/make.sh, fetched by `scripts/fetch-seed.sh
# archive`): Debian's own InRelease and index of the seed's snapshot and
# the packages of tools/archive/packages.list, byte for byte, unpacked
# beside them in $1 as debian/, for the `apt` of the installed Debian
# (`deb http://host/file/debian trixie main`), with trixie-backports'
# InRelease, index and Mesa beside them (tools/archive/backports.list:
# `deb http://host/file/debian trixie-backports main`, the desktop
# scenarios'); and debian-later/, the
# same of a later snapshot with the newer versions of the seed's
# packages (tools/archive/updates.list). And debian-changed/ with
# that InRelease alone, one letter of it another: what `apt` must refuse.
# Nothing of it leaves this machine. False without the archive.
make_debian_archive() {
    local tar="${MYOS_ARCHIVE:-zig-out/archive/archive.tar}"
    [[ -f "$tar" ]] || return 1
    tar -xf "$tar" -C "$1" debian debian-later || return 1
    mkdir -p "$1/debian-changed/dists/trixie"
    sed '0,/^Suite: stable$/s//Suite: stabel/' "$1/debian/dists/trixie/InRelease" >"$1/debian-changed/dists/trixie/InRelease"
    ! cmp -s "$1/debian/dists/trixie/InRelease" "$1/debian-changed/dists/trixie/InRelease"
}
