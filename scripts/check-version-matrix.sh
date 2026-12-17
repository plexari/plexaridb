#!/usr/bin/env bash
#
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-version-matrix.sh — the set of PostgreSQL versions this project
# claims to support must be the same set it actually tests.
#
# WHY THIS EXISTS
#
# The cross-version matrix drifts out of agreement with its own prose
# silently, and stays that way:
#
#   - A workflow disabled by a `_backup` suffix is not run, so a broken
#     one (say, looking for Dockerfile.pgN anywhere but docker/) fails
#     every leg at step one only once it is re-enabled.
#   - A version can be missing from every matrix, even one the
#     published benchmarks run on.
#   - Several documents enumerate the supported versions, and fixing one
#     list leaves the others stale.
#
# The class: an instrument silently stops verifying what the prose still
# claims. Nothing fails, because nothing compares the two.
#
# WHAT IT CHECKS
#
# One thing, mechanically: every version listed in the CI matrix has a
# Dockerfile, and build-matrix.sh's default list agrees with the CI
# matrix. Those are the two lists that decide what is actually built, so
# a version can never be "supported" by a workflow that cannot build it.
# The variant builds of a version (16-cassert, PostgreSQL 16 with
# assertions) are compared the same way, each with its own Dockerfile, so
# CI cannot drop the build that runs the isolation specs and TAP tests
# while the script keeps it.
# The lists that decide what ships agree with them too: the versions
# build-release.sh builds tarballs for, the versions the release workflow
# installs, and the Makefile's PG_MIN_VERSION (the matrix's lowest).
# And the workflow always reports.  Its summary job is the check a pull
# request must pass to merge, and a workflow that a `paths:` filter keeps
# from starting reports nothing, so a pull request outside the filter
# could never merge.  The workflow therefore starts on every pull request
# and its first job decides whether the builds run, by asking
# scripts/ci/cross-version-needed.sh.  The check refuses a path filter on
# the workflow's triggers, holds the summary job to waiting for both
# other jobs whatever their result, and runs the script on paths whose
# answer is known: the builds may be left out only for paths the matrix
# neither builds nor tests.
#
# WHAT IT DELIBERATELY DOES NOT CHECK
#
# Prose. A sentence like "green on PostgreSQL 15-18" is a range, not a
# list, and it may rightly cite runs that cover different subsets of
# it. Pattern-matching that would produce false failures
# on honest text, and a gate must state exactly what
# property it enforces rather than let its name imply more. Prose stays
# a review concern; this gate makes the MACHINERY consistent so prose
# has one true thing to describe.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

WORKFLOW=".github/workflows/cross-version.yml"
SCRIPT="scripts/ci/build-matrix.sh"
fail=0

if [ ! -f "$WORKFLOW" ]; then
    echo "FAIL: $WORKFLOW not found."
    echo "      If the cross-version matrix was intentionally retired,"
    echo "      retire this gate in the same change — a gate guarding"
    echo "      something that no longer exists is the drift it checks for."
    exit 1
fi

# The CI matrix line, such as `pg: [15, 16, 17, 18]`
# The matrix lists versions (16) and variant builds of a version
# (16-cassert, built from docker/Dockerfile.pg16-cassert); the script
# lists the versions in one VERSIONS line and appends the variants in
# another.  Each kind is compared with its own.
matrix_entries=$(grep -oE '^\s*pg:\s*\[[0-9A-Za-z, -]+\]' "$WORKFLOW" \
                 | sed -E 's/^[^[]*\[//; s/\]$//' | tr ',' '\n' | tr -d ' ')
matrix_versions=$(printf '%s\n' "$matrix_entries" | grep -xE '[0-9]+' \
                  | sort -n | tr '\n' ' ' | sed 's/ $//' || true)
matrix_variants=$(printf '%s\n' "$matrix_entries" | grep -xE '[0-9]+-[A-Za-z0-9-]+' \
                  | sort | tr '\n' ' ' | sed 's/ $//' || true)
script_variants=$(grep -oE '^\s*VERSIONS="\$VERSIONS [0-9A-Za-z -]+"' "$SCRIPT" \
                  | sed -E 's/^[^"]*"\$VERSIONS //; s/"$//' | tr ' ' '\n' \
                  | grep -xE '[0-9]+-[A-Za-z0-9-]+' | sort | tr '\n' ' ' | sed 's/ $//' || true)

# build-matrix.sh's default, such as `VERSIONS="15 16 17 18"`
script_versions=$(grep -oE '^\s*VERSIONS="[0-9 ]+"' "$SCRIPT" \
                  | grep -oE '[0-9]+' | sort -n | tr '\n' ' ' | sed 's/ $//')

if [ -z "$matrix_versions" ]; then
    echo "FAIL: could not read the version matrix from $WORKFLOW."
    echo "      Expected a line of the form:  pg: [14, 15, 16, 17, 18]"
    exit 1
fi

if [ -z "$script_versions" ]; then
    echo "FAIL: could not read VERSIONS from $SCRIPT."
    echo "      Expected a line of the form:  VERSIONS=\"14 15 16 17 18\""
    exit 1
fi

echo "CI matrix:        $matrix_versions${matrix_variants:+ + $matrix_variants}"
echo "build-matrix.sh:  $script_versions${script_variants:+ + $script_variants}"

if [ "$matrix_versions" != "$script_versions" ]; then
    echo "FAIL: the CI matrix and the local script disagree."
    echo "      They are meant to be ONE instrument — when they diverge,"
    echo "      'the matrix passed' means something different locally"
    echo "      than it does in CI, under the same name."
    fail=1
fi

# Every matrixed version needs an image to build from. build-matrix.sh
# already exits 1 on a missing Dockerfile, but only when someone runs
# it; this catches the mismatch at commit time.
if [ "$matrix_variants" != "$script_variants" ]; then
    echo "FAIL: the CI matrix's variant builds ($matrix_variants) are not build-matrix.sh's ($script_variants)."
    fail=1
fi

for v in $matrix_versions $matrix_variants; do
    if [ ! -f "docker/Dockerfile.pg${v}" ]; then
        echo "FAIL: PG $v is in the matrix but docker/Dockerfile.pg${v} does not exist."
        echo "      Add the Dockerfile or remove the version. A version"
        echo "      listed but unbuildable is a support claim with nothing"
        echo "      behind it."
        fail=1
    fi
done

# The reverse direction: a Dockerfile nobody builds is dead weight, and
# more importantly it looks like coverage that is not happening.
#
# A Dockerfile named for a version and a variant (pg16-cassert, the
# assertion-enabled server) is built only when the matrix script is given
# that name, so it is not a default matrix entry.  It is accepted when
# the version it is a variant of is in the matrix; a variant of a version
# the matrix does not build fails like any other unused image.
for f in docker/Dockerfile.pg*; do
    [ -e "$f" ] || continue
    v="${f##*/Dockerfile.pg}"
    case "$v" in
        *-*) v="${v%%-*}" ;;
    esac
    case " $matrix_versions " in
        *" $v "*) ;;
        *)
            echo "FAIL: docker/Dockerfile.pg${v} exists but PG $v is not in the matrix."
            echo "      Either add it to $WORKFLOW (and $SCRIPT), or delete"
            echo "      the Dockerfile. An unused per-version image reads as"
            echo "      coverage to anyone who lists the directory."
            fail=1
            ;;
    esac
done

# What a release is built for and what the build accepts are the same
# set: build-release.sh's PG_VERSIONS, the release workflow's package loop,
# and the Makefile's PG_MIN_VERSION (the lowest of them).
release_versions=$(grep -oE '^PG_VERSIONS="[0-9 ]+"' build-release.sh \
                   | grep -oE '[0-9]+' | sort -n | tr '\n' ' ' | sed 's/ $//')
if [ "$release_versions" != "$matrix_versions" ]; then
    echo "FAIL: build-release.sh's PG_VERSIONS ($release_versions) is not the matrix ($matrix_versions)."
    fail=1
fi
package_versions=$(grep -oE '^\s*for v in [0-9 ]+; do' .github/workflows/release-artifacts.yml \
                   | grep -oE '[0-9]+' | sort -n | tr '\n' ' ' | sed 's/ $//')
if [ "$package_versions" != "$matrix_versions" ]; then
    echo "FAIL: release-artifacts.yml installs PG ($package_versions), not the matrix ($matrix_versions)."
    fail=1
fi
min_version=$(sed -n 's/^PG_MIN_VERSION = \([0-9]*\)$/\1/p' Makefile)
if [ "$min_version" != "${matrix_versions%% *}" ]; then
    echo "FAIL: the Makefile's PG_MIN_VERSION ($min_version) is not the matrix's lowest (${matrix_versions%% *})."
    fail=1
fi

# The workflow always starts, and decides inside whether the builds run.
if sed -n '/^"\{0,1\}on"\{0,1\}:/,/^jobs:/p' "$WORKFLOW" | grep -cE '^\s*paths(-ignore)?:' >/dev/null; then
    echo "FAIL: $WORKFLOW filters its triggers by path.  Its summary job is a"
    echo "      required check: outside the filter the workflow does not start,"
    echo "      reports nothing, and the pull request cannot merge.  Leave the"
    echo "      choice to its first job (scripts/ci/cross-version-needed.sh)."
    fail=1
fi
summary_job=$(sed -n '/^  summary:/,$p' "$WORKFLOW")
if ! printf '%s\n' "$summary_job" | grep -cE '^\s*if:.*always\(\)' >/dev/null ||
   ! printf '%s\n' "$summary_job" | grep -cE '^\s*needs:\s*\[changes, matrix-version\]' >/dev/null; then
    echo "FAIL: the summary job of $WORKFLOW must run always() and need both"
    echo "      the changes job and matrix-version, or it reports before they end"
    echo "      or not at all."
    fail=1
fi
if ! grep -qF "bash scripts/ci/cross-version-needed.sh" "$WORKFLOW"; then
    echo "FAIL: $WORKFLOW does not ask scripts/ci/cross-version-needed.sh"
    echo "      whether the builds run."
    fail=1
fi
# A rename read as one path, the new one, would let a source file renamed
# to a skippable name leave the builds out.
if ! grep -qF -- 'git diff --name-only --no-renames "$base" "$head"' scripts/ci/cross-version-needed.sh; then
    echo "FAIL: scripts/ci/cross-version-needed.sh does not list a rename as the"
    echo "      path removed and the path added (git diff --no-renames)."
    fail=1
fi
# The arguments: a list of paths separated by spaces, and the answer the
# script must give for a change to exactly those paths.
needed_case() {
    local got
    got=$(printf '%s\n' "$1" | tr ' ' '\n' | bash scripts/ci/cross-version-needed.sh --paths 2>&1)
    if [ "$got" != "$2" ]; then
        echo "FAIL: scripts/ci/cross-version-needed.sh answers '$got' for the"
        echo "      paths ($1), not '$2'."
        fail=1
    fi
}
needed_case "src/engine/csr/graph_store.c" true
needed_case "sql/modules/utilities/audit.sql" true
needed_case "test/sql/plexaridb_edge_cases.sql" true
needed_case "test/isolation/specs/store_truncate_floor.spec" true
needed_case "test/tap/t/013_streaming_replica.pl" true
needed_case "Makefile" true
needed_case "plexaridb.control" true
needed_case "docker/Dockerfile.pg16" true
needed_case "tools/build_extension_sql.sh" true
needed_case "scripts/ci/build-matrix.sh" true
needed_case "scripts/load_runtime_modules.sh" true
needed_case ".github/workflows/cross-version.yml" true
needed_case "docs/src/content/docs/index.mdx src/include/plexaridb.h" true
needed_case "docs/src/content/docs/index.mdx README.md .github/workflows/ci.yml" false
needed_case "bench/README.md drivers/python/tests/test_driver.py" false

if [ "$fail" -eq 0 ]; then
    echo "OK: every matrixed PG version has a Dockerfile, and the CI matrix"
    echo "    agrees with build-matrix.sh, build-release.sh, the release"
    echo "    workflow and the Makefile's PG_MIN_VERSION.  The workflow always"
    echo "    starts, and leaves the builds out only for paths they do not read."
fi

exit "$fail"
