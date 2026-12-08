#!/usr/bin/env bash
# Fetch the seed (Debian's first tree, tools/seed/make.sh) into
# zig-out/seed/seed.tar, and check it against the checksum the repository
# keeps (tools/seed/seed.sha256). Every build takes it from here, CI's
# too: it is made only by the "Seed" workflow, which publishes it as the
# GitHub release seed-<the checksum's first 12 digits>, with the archive
# compressed (seed.tar.zst). So no build needs mmdebstrap, or a container.
#
# The archive is only used once it is checked: what was downloaded is
# untrusted until its SHA-256 is the pinned one.
#
# Usage: scripts/fetch-seed.sh     (does nothing if the seed is there and
#        right; with no seed pinned yet, says so and does nothing)
#
# MYOS_SEED_REPO=<owner>/<name> fetches from another copy of the
# repository on GitHub (default: CI's own, or the one `origin` names).
set -euo pipefail
cd "$(dirname "$0")/.."  # run from the repository root

want="$(grep -v '^#' tools/seed/seed.sha256 | awk 'NF{print $1; exit}')"
dest="zig-out/seed"
mkdir -p "$dest"
if [[ -z "$want" || "$want" == none ]]; then
    echo "seed: none is pinned yet (tools/seed/seed.sha256); the QEMU scenario seed is skipped"
    exit 0
fi
if ! [[ "$want" =~ ^[0-9a-f]{64}$ ]]; then
    echo "seed: tools/seed/seed.sha256 holds no SHA-256: $want" >&2
    exit 1
fi
if [[ -f "$dest/seed.tar" ]] && echo "$want  $dest/seed.tar" | sha256sum -c --quiet --status; then
    echo "seed: $dest/seed.tar (up to date)"
    exit 0
fi

repo="${MYOS_SEED_REPO:-${GITHUB_REPOSITORY:-}}"
if [[ -z "$repo" ]]; then
    url="$(git remote get-url origin 2>/dev/null || true)"
    if [[ "$url" =~ github\.com[:/]([^/]+/[^/]+)$ ]]; then
        repo="${BASH_REMATCH[1]%.git}"
    else
        echo "seed: no GitHub repository to fetch it from: set MYOS_SEED_REPO=<owner>/<name>" >&2
        exit 1
    fi
fi
tag="seed-${want:0:12}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
echo "seed: fetching $tag from $repo"
curl -fsSL --retry 3 --connect-timeout 20 --max-time 900 -o "$work/seed.tar.zst" \
    "https://github.com/$repo/releases/download/$tag/seed.tar.zst"
zstd -q -d "$work/seed.tar.zst" -o "$work/seed.tar"
if ! echo "$want  $work/seed.tar" | sha256sum -c --quiet --status; then
    echo "seed: the archive of $tag is not the one tools/seed/seed.sha256 names; not used" >&2
    exit 1
fi
mv "$work/seed.tar" "$dest/seed.tar"
echo "seed: $dest/seed.tar ($(($(stat -c %s "$dest/seed.tar") / 1048576)) MiB)"
