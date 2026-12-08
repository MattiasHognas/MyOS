#!/usr/bin/env bash
# Fetch the seed (Debian's first tree, tools/seed/make.sh) into
# zig-out/seed/seed.tar, and check it against the checksum the repository
# keeps (tools/seed/seed.sha256). The seed is what CI's QEMU scenario
# `seed` runs on; no release carries it. It is made only by the "Seed"
# workflow (.github/workflows/seed.yml), which keeps it as the artifact
# seed-<the checksum's first 12 digits> of its run, with the archive
# compressed (seed.tar.zst). This takes the newest such artifact made on
# main, with GitHub's `gh` (logged in, or GH_TOKEN set: in CI, the job's
# token, which needs `actions: read`). So no build needs mmdebstrap, or a
# container.
#
# The archive is only used once it is checked: what was downloaded is
# untrusted until its SHA-256 is the pinned one.
#
# Where there is no such artifact (none made yet, or its 90 days are
# over) or no `gh`, it says what to do: start "Seed" by hand on main (a
# checksum that comes out different is then pinned by a commit), make
# the seed here (tools/seed/make.sh, which needs mmdebstrap), or name a
# stand-in with MYOS_SEED. That is a failure with MYOS_SEED_REQUIRED=1,
# and otherwise a notice: the QEMU scenario `seed` is then skipped.
#
# Usage: scripts/fetch-seed.sh     (does nothing if the seed is there and
#        right; with no seed pinned yet, says so and does nothing)
#
# MYOS_SEED_REPO=<owner>/<name> fetches from another copy of the
# repository on GitHub (default: CI's own, or the one `origin` names).
set -euo pipefail
cd "$(dirname "$0")/.."  # run from the repository root

# Nothing to use: a failure where the seed is required, else a notice.
none() {
    if [[ "${MYOS_SEED_REQUIRED:-0}" == 1 ]]; then
        echo "seed: $1" >&2
        exit 1
    fi
    echo "seed: $1; the QEMU scenario seed is skipped"
    exit 0
}

want="$(grep -v '^#' tools/seed/seed.sha256 | awk 'NF{print $1; exit}')"
dest="zig-out/seed"
mkdir -p "$dest"
if [[ -z "$want" || "$want" == none ]]; then
    none "none is pinned yet (tools/seed/seed.sha256)"
fi
if ! [[ "$want" =~ ^[0-9a-f]{64}$ ]]; then
    echo "seed: tools/seed/seed.sha256 holds no SHA-256: $want" >&2
    exit 1
fi
if [[ -f "$dest/seed.tar" ]] && echo "$want  $dest/seed.tar" | sha256sum -c --quiet --status; then
    echo "seed: $dest/seed.tar (up to date)"
    exit 0
fi

name="seed-${want:0:12}"
howto="start the \"Seed\" workflow by hand on main (Actions, Seed, Run workflow) and run this again; if the checksum it prints is not $want, pin the new one (tools/seed/seed.sha256 and tools/seed/packages.txt, from the run's summary) by a commit. Or make it here with tools/seed/make.sh (needs mmdebstrap) and copy seed.tar to $dest, or name another archive with MYOS_SEED=<tar>"

repo="${MYOS_SEED_REPO:-${GITHUB_REPOSITORY:-}}"
if [[ -z "$repo" ]]; then
    url="$(git remote get-url origin 2>/dev/null || true)"
    if [[ "$url" =~ github\.com[:/]([^/]+/[^/]+)$ ]]; then
        repo="${BASH_REMATCH[1]%.git}"
    else
        none "no GitHub repository to fetch $name from (set MYOS_SEED_REPO=<owner>/<name>); or $howto"
    fi
fi
if ! command -v gh >/dev/null || ! gh auth status >/dev/null 2>&1; then
    none "fetching $name from $repo needs GitHub's gh, logged in (or GH_TOKEN set); or $howto"
fi

# The newest artifact of that name that is not expired and was made on
# main (GitHub lists the newest first); its run, to download it from.
run="$(gh api -X GET "repos/$repo/actions/artifacts" -f name="$name" -f per_page=100 \
    --jq '[.artifacts[] | select(.expired == false and .workflow_run.head_branch == "main")][0].workflow_run.id // empty')"
if [[ -z "$run" ]]; then
    none "$repo has no artifact $name made on main (none made yet, or its 90 days are over): $howto"
fi
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
echo "seed: fetching $name from run $run of $repo"
gh run download "$run" --repo "$repo" --name "$name" --dir "$work"
zstd -q -d "$work/seed.tar.zst" -o "$work/seed.tar"
if ! echo "$want  $work/seed.tar" | sha256sum -c --quiet --status; then
    echo "seed: the archive of $name (run $run) is not the one tools/seed/seed.sha256 names; not used" >&2
    exit 1
fi
mv "$work/seed.tar" "$dest/seed.tar"
echo "seed: $dest/seed.tar ($(($(stat -c %s "$dest/seed.tar") / 1048576)) MiB)"
