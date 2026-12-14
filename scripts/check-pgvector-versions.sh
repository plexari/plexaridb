#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-pgvector-versions.sh -- the tests that use pgvector run on two of
# its releases, and the tree says which.
#
# THE CLASS
#
# pgvector is not built with the tree: an image installs it.  An image
# that takes "the current package" holds whatever release was current on
# the day it was built, so a dev image built last month and one built
# today can differ, and a test whose expected output depends on the
# release passes on one and fails on the other.  Where the tests that
# use pgvector run on a single image, nobody chose the release they
# prove anything about, and a new pgvector release is first met by
# whoever next rebuilds an image.
#
# THE RULE
#
# Two releases are covered on purpose, and each of these keeps that true:
#
#   1. The images that build pgvector from source name one release
#      between them (PGVECTOR_VERSION in docker/Dockerfile and in
#      docker/Dockerfile.pg16-cassert): the oldest one tested, which
#      scripts/ci/build-matrix.sh holds every entry to.
#   2. The images the cross-version run builds for each PostgreSQL
#      version install the package with no version given, so they hold
#      the release a user installing today gets.
#   3. scripts/ci/build-matrix.sh, which every cross-version job runs,
#      runs each test that installs pgvector, and finds them by the line
#      "CREATE EXTENSION IF NOT EXISTS vector SCHEMA public;".  Every
#      test that installs pgvector does it with exactly that line, so
#      none is left out.
#   4. The installation page names the release of (1).
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

rc=0
bad() {
    echo "check-pgvector-versions: $*"
    rc=1
}
LINE='CREATE EXTENSION IF NOT EXISTS vector SCHEMA public;'

# 1. One named release.
pins=$(grep -hE '^ARG PGVECTOR_VERSION=' docker/Dockerfile docker/Dockerfile.pg16-cassert | sort -u)
pin=${pins#ARG PGVECTOR_VERSION=}
for f in docker/Dockerfile docker/Dockerfile.pg16-cassert; do
    if ! grep -qE '^ARG PGVECTOR_VERSION=[0-9]+\.[0-9]+\.[0-9]+$' "$f"; then
        bad "$f names no pgvector release to build (ARG PGVECTOR_VERSION=x.y.z)"
    fi
done
if [ "$(grep -c . <<< "$pins")" -ne 1 ]; then
    bad "docker/Dockerfile and docker/Dockerfile.pg16-cassert build different pgvector releases: $(tr '\n' ' ' <<< "$pins")"
fi

# 2. The per-version images take the current package.
for v in 15 16 17 18; do
    f="docker/Dockerfile.pg$v"
    if ! grep -qE "^[[:space:]]*postgresql-$v-pgvector[[:space:]]*[\\]?$" "$f"; then
        bad "$f does not install the package postgresql-$v-pgvector with no version given, so it no longer holds the current release"
    fi
done

# 3. The cross-version run finds and runs the tests that install pgvector.
if ! grep -qF "grep -lE \"^$LINE\" sql/*.sql" scripts/ci/build-matrix.sh; then
    bad "scripts/ci/build-matrix.sh does not look for the tests that install pgvector (the line '$LINE')"
fi
if ! grep -qF 'for t in $main $also; do' scripts/ci/build-matrix.sh; then
    bad "scripts/ci/build-matrix.sh does not run the tests that install pgvector after its main schedule"
fi
if ! grep -qF '"$(printf '"'"'%s\n'"'"' "$PGVECTOR_OLDEST" "${PGVECTOR[$V]}" | sort -V | sed -n 1p)" != "$PGVECTOR_OLDEST"' scripts/ci/build-matrix.sh; then
    bad "scripts/ci/build-matrix.sh does not fail an entry whose pgvector is older than the release named as the oldest tested"
fi
n=0
while IFS=: read -r f line text; do
    n=$((n + 1))
    if [ "$text" != "$LINE" ]; then
        bad "$f:$line installs pgvector with a line the cross-version run does not look for; write it as: $LINE"
    fi
done < <(grep -nEi '^[^-]*CREATE[[:space:]]+EXTENSION[^;]*[[:space:]"]vector([[:space:];"]|$)' test/sql/*.sql)
if [ "$n" -eq 0 ]; then
    bad "no test under test/sql installs pgvector, so nothing runs on either release"
fi

# 4. The docs name the release that is built from source.
if ! grep -qF "pgvector $pin, built from source" docs/src/content/docs/getting-started/installation.md; then
    bad "docs/src/content/docs/getting-started/installation.md does not name pgvector $pin as the release built from source"
fi

[ $rc -eq 0 ] && echo "check-pgvector-versions: ok (pgvector $pin from source and the current package; $n tests install pgvector, each found by the cross-version run)"
exit $rc
