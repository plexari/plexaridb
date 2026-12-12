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

if [ "$fail" -eq 0 ]; then
    echo "OK: every matrixed PG version has a Dockerfile, and the CI matrix"
    echo "    agrees with build-matrix.sh, build-release.sh, the release"
    echo "    workflow and the Makefile's PG_MIN_VERSION."
fi

exit "$fail"
