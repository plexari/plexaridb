#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-glibc-floor.sh -- the release's C library floor decides correctly.
#
# THE CLASS
#
# build-release.sh stops a release whose binaries need a newer C library
# than the oldest supported system has (scripts/glibc-floor.sh).  That test
# runs only on the day of a release.  Were its comparison wrong it would
# either stop every release or pass a binary that does not start on the
# systems the tarballs are for, and nothing would say so beforehand.
#
# WHAT IT CHECKS
#
# glibc-floor.sh, given symbol tables in the form objdump prints, passes a
# binary at the floor and below it, refuses one above it, compares versions
# as versions (2.4 is older than 2.34), and refuses a binary that names no
# versioned symbol.  And build-release.sh still calls it for both binaries.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
fail() { echo "check-glibc-floor: $*" >&2; exit 1; }

table() {    # symbol-table lines for the versions given
    for v in "$@"; do
        echo "0000000000000000      DF *UND*  0000000000000000 (GLIBC_$v) memcpy"
    done
}
expect() {   # <pass|refuse> <floor> <versions...>
    local want="$1" floor="$2"; shift 2
    if table "$@" | bash scripts/glibc-floor.sh --symbols "$floor" probe >/dev/null 2>&1; then
        got=pass
    else
        got=refuse
    fi
    [ "$got" = "$want" ] || fail "floor $floor, symbols [$*]: expected $want, got $got"
}

expect pass   2.34 2.2.5 2.17 2.34
expect pass   2.34 2.2.5 2.33
expect refuse 2.34 2.2.5 2.35
expect refuse 2.34 2.38 2.4
expect pass   2.34 2.4 2.14
expect refuse 2.34 2.34.1
expect pass   2.34 2.4
expect refuse 2.4  2.34
expect refuse 2.34

grep -q 'bash scripts/glibc-floor.sh "\$GLIBC_FLOOR" plexaridb.so plexaridb-bolt' build-release.sh \
    || fail "build-release.sh no longer holds both binaries to the floor"
echo "check-glibc-floor: OK"
