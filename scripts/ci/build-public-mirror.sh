#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Build the publication copy of main in <out-dir>, then run the secret scan
# over it.  The working repository is never rewritten.
#
# The default is one fresh commit: main's committed tree (git archive, so
# nothing untracked enters), less the paths that stay private and any path
# named with --exclude.  The full history stays private.
#
# What stays private, so publishing needs no list to remember:
#   - .internal/ and .claude/;
#   - the specs tree (specs/, docs/SPECS-AND-CONTRIBUTION.md):
#     the requirements and work orders behind the code;
#   - every path whose name carries a work-order number (_wo<n>): the
#     benchmark runs behind a change, as opposed to the records the
#     documentation cites;
#   - the benchmark records nothing else in the copy cites
#     (scripts/ci/uncited_records.py: a record under bench/comparisons/ or a
#     run directory under its results/ that no shipped file names);
#   - paper/, research that is no part of the product, and docs/launch/,
#     the launch planning;
#   - the docs written for an earlier stage and kept for the record:
#     docs/blog/ and docs/reports/ (pre-release writing), docs/benchmarks/
#     (early measurements, the retracted first figures among them) and
#     docs/graphrag-sister-repo.md (the plan for libraries kept outside
#     this repository) and docs/MIGRATION-scope-unification.md (a note
#     for installs that predate the scope change, of which there are none,
#     kept because the specs cite it);
#   - init.sh, the agent workflow's session setup;
#   - HISTORY.md, the development history before the first release (the
#     copy's CHANGELOG.md starts at 0.1.0);
#   - the logs of benchmark runs (bench/comparisons/results/*/*.log): a run
#     ships its summary and its per-run JSON, which hold every figure the
#     docs quote, and not the harness's console output;
#   - the enterprise extension (enterprise/, LICENSE.enterprise) and the
#     tests that need it (test/enterprise-only.txt): the first public
#     release is the Apache 2.0 core only, the enterprise extension
#     available on request until a company exists to license it.
# --list-excludes prints that list, expanded over the tracked files, and
# exits; scripts/check_comment_hygiene.py and scripts/check-public-tree.sh
# read it to scan exactly what ships.  The built copy holds every tracked
# file the list keeps, the ones this repository's .gitignore matches
# included, and scripts/check-public-tree.sh runs on it after the secret
# scan.
#
# --history instead keeps the history, rewritten: a fresh clone whose
# commits drop the internal paths, with every license-test token the
# current tree no longer carries replaced (the old fixtures were signed by
# the production key).  Commit messages and every earlier version of every
# file come along, so this mode publishes the work-order numbers and the
# comments the tree has since cleaned.  It needs git-filter-repo.
#
# usage: scripts/ci/build-public-mirror.sh [--history] [--exclude <path>]...
#            [-m <message>] <out-dir>
#        scripts/ci/build-public-mirror.sh --list-excludes
set -euo pipefail
src="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
mode=fresh
message="Initial commit"
excludes=(.internal .claude specs docs/SPECS-AND-CONTRIBUTION.md
          paper docs/launch docs/blog docs/reports docs/benchmarks
          docs/graphrag-sister-repo.md docs/MIGRATION-scope-unification.md
          init.sh HISTORY.md
          enterprise LICENSE.enterprise test/enterprise-only.txt)
[ -f "$src/test/enterprise-only.txt" ] &&
    mapfile -t -O "${#excludes[@]}" excludes < <(grep -v '^#' "$src/test/enterprise-only.txt" | grep -v '^$')

# The tracked paths named by work order: the first component of each path
# that carries _wo<n>, so a run's directory goes whole.  $1 lists the files
# (git ls-tree for a branch, git ls-files for the index).
wo_named() {
    "$@" | { grep -oE '^([^/]+/)*[^/]*_wo[0-9]+[^/]*' || true; } | sort -u
}

# The records nothing in the copy cites, read from <root> over the files
# that remain once "${excludes[@]}" is applied; $2... lists the files.
uncited() {
    local root="$1" list
    shift
    list="$(mktemp)"
    "$@" | while IFS= read -r f; do
        keep=1
        for p in "${excludes[@]}"; do
            case "$f" in "$p"|"$p"/*) keep=0; break ;; esac
        done
        [ "$keep" = 1 ] && printf '%s\n' "$f"
    done > "$list"
    python3 "$src/scripts/ci/uncited_records.py" "$root" "$list"
    rm -f "$list"
}

if [ "${1:-}" = --list-excludes ]; then
    mapfile -t -O "${#excludes[@]}" excludes < <(wo_named git -C "$src" ls-files)
    printf '%s\n' "${excludes[@]}"
    git -C "$src" ls-files 'bench/comparisons/results/*/*.log'
    uncited "$src" git -C "$src" ls-files
    exit
fi
mapfile -t -O "${#excludes[@]}" excludes < <(wo_named git -C "$src" ls-tree -r --name-only main)
while [ $# -gt 1 ]; do
    case "$1" in
        --history) mode=history; shift ;;
        --exclude) excludes+=("$2"); shift 2 ;;
        -m) message="$2"; shift 2 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done
out="${1:?usage: build-public-mirror.sh [--history] [--exclude <path>]... [-m <message>] <out-dir>}"
mkdir -p "$(dirname "$out")"
out="$(cd "$(dirname "$out")" && pwd)/$(basename "$out")"

rm -rf "$out"
if [ "$mode" = fresh ]; then
    mkdir -p "$out"
    git -C "$src" archive --format=tar main | tar -x -C "$out"
    mapfile -t -O "${#excludes[@]}" excludes < <(uncited "$out" git -C "$src" ls-tree -r --name-only main)
    for p in "${excludes[@]}"; do
        rm -rf "${out:?}/$p"
    done
    find "$out/bench/comparisons/results" -name '*.log' -type f -delete 2>/dev/null || true
    cd "$out"
    git init -q -b main
    git add -A --force
    git commit -q -m "$message"
    echo "one commit, $(git ls-files | wc -l) files; scanning"
    "$src/scripts/ci/secret-scan.sh" "$out"
    bash "$src/scripts/check-public-tree.sh" "$out"
    exit
fi

command -v git-filter-repo >/dev/null || { echo "git-filter-repo not on PATH" >&2; exit 2; }
git clone -q --no-local --single-branch --branch main --no-tags "$src" "$out"
cd "$out"
paths=()
for p in "${excludes[@]}"; do
    paths+=(--path "$p")
done
while IFS= read -r p; do
    paths+=(--path "$p")
done < <(uncited "$src" git -C "$src" ls-tree -r --name-only main)
paths+=(--path-glob 'bench/comparisons/results/*/*.log')
git filter-repo --quiet --force "${paths[@]}" --invert-paths

files=(test/sql/plexaridb_license_check.sql test/expected/plexaridb_license_check.out)
pat='eyJ[A-Za-z0-9_-]+\.eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+'
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
git log -p -- "${files[@]}" | grep -oE "$pat" | sort -u > "$tmp/history"
cat "${files[@]}" | grep -oE "$pat" | sort -u > "$tmp/tree"
comm -23 "$tmp/history" "$tmp/tree" \
    | sed 's/$/==>REDACTED-LICENSE-TOKEN/' > "$tmp/replacements"
echo "replacing $(wc -l < "$tmp/replacements") retired license tokens"
git filter-repo --quiet --force --replace-text "$tmp/replacements"

echo "$(git rev-list --count HEAD) commits; scanning"
"$src/scripts/ci/secret-scan.sh" "$out"
