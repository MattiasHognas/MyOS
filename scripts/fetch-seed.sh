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
# With `archive`, the same for the other thing that workflow makes: the
# part of Debian's own archive CI's `apt` installs from
# (tools/archive/make.sh), into zig-out/archive/archive.tar, by the
# checksum in tools/archive/archive.sha256, from the artifact
# archive-<its first 12 digits> (archive.tar as it is: what is in it is
# compressed already). The QEMU scenario `userland` serves it; no release
# carries it either.
#
# The archive is only used once it is checked: what was downloaded is
# untrusted until its SHA-256 is the pinned one.
#
# Where there is no such artifact (none made yet, or its 90 days are
# over) or no `gh`, it says what to do: start "Seed" by hand on main (a
# checksum that comes out different is then pinned by a commit), make
# it here (tools/seed/make.sh, which needs mmdebstrap;
# tools/archive/make.sh, which needs only curl), or name a stand-in with
# MYOS_SEED (MYOS_ARCHIVE). That is a failure with MYOS_SEED_REQUIRED=1,
# and otherwise a notice: the QEMU scenario `seed` is then skipped (and
# `userland` leaves out what it does with the archive). While the
# checksum's file says "none", nothing is pinned: a notice, never a
# failure, since there is nothing that could be fetched.
#
# Usage: scripts/fetch-seed.sh [seed | archive]    (does nothing if the
#        file is there and right; with none pinned yet, says so and does
#        nothing)
#
# MYOS_SEED_REPO=<owner>/<name> fetches from another copy of the
# repository on GitHub (default: CI's own, or the one `origin` names).
set -euo pipefail
cd "$(dirname "$0")/.."  # run from the repository root

what="${1:-seed}"
case "$what" in
    seed)
        pin=tools/seed/seed.sha256 dest=zig-out/seed file=seed.tar packed=seed.tar.zst
        skipped="the QEMU scenario seed is skipped"
        make="tools/seed/make.sh (needs mmdebstrap)" stand_in=MYOS_SEED pins="$pin and tools/seed/packages.txt"
        ;;
    archive)
        pin=tools/archive/archive.sha256 dest=zig-out/archive file=archive.tar packed=archive.tar
        skipped="the QEMU scenario userland leaves out what apt installs from it"
        make="tools/archive/make.sh (needs curl)" stand_in=MYOS_ARCHIVE pins="$pin"
        ;;
    *) echo "Usage: $0 [seed | archive]" >&2; exit 2 ;;
esac

# Nothing to use: a failure where the seed is required, else a notice.
none() {
    if [[ "${MYOS_SEED_REQUIRED:-0}" == 1 ]]; then
        echo "$what: $1" >&2
        exit 1
    fi
    echo "$what: $1; $skipped"
    exit 0
}

want="$(grep -v '^#' "$pin" | awk 'NF{print $1; exit}')"
mkdir -p "$dest"
if [[ -z "$want" || "$want" == none ]]; then
    # (The seed has been pinned since it was first made, and a job that
    # needs it says so with MYOS_SEED_REQUIRED; the archive is not
    # pinned until the "Seed" workflow has made it once.)
    [[ "$what" == seed ]] && none "none is pinned yet ($pin)"
    echo "$what: none is pinned yet ($pin); $skipped"
    exit 0
fi
if ! [[ "$want" =~ ^[0-9a-f]{64}$ ]]; then
    echo "$what: $pin holds no SHA-256: $want" >&2
    exit 1
fi
if [[ -f "$dest/$file" ]] && echo "$want  $dest/$file" | sha256sum -c --quiet --status; then
    echo "$what: $dest/$file (up to date)"
    exit 0
fi

name="$what-${want:0:12}"
howto="start the \"Seed\" workflow by hand on main (Actions, Seed, Run workflow) and run this again; if the checksum it prints is not $want, pin the new one ($pins, from the run's summary) by a commit. Or make it here with $make and copy $file to $dest, or name another with $stand_in=<tar>"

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
echo "$what: fetching $name from run $run of $repo"
gh run download "$run" --repo "$repo" --name "$name" --dir "$work"
[[ "$packed" == *.zst ]] && zstd -q -d "$work/$packed" -o "$work/$file"
if ! echo "$want  $work/$file" | sha256sum -c --quiet --status; then
    echo "$what: the archive of $name (run $run) is not the one $pin names; not used" >&2
    exit 1
fi
mv "$work/$file" "$dest/$file"
echo "$what: $dest/$file ($(($(stat -c %s "$dest/$file") / 1048576)) MiB)"
