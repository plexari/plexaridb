#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-janitor-off-harness.sh -- every test harness that preloads the
# library turns the CSR janitor off, in a way that takes effect.
#
# THE CLASS
#
# The suites drive their own store builds and assert what each returns.
# The janitor (on by default) builds a store whose delta overflowed, and a
# build that finds the build lock taken is skipped and returns false, so a
# test fails whenever its timing lines up with the janitor's.  Turning the
# janitor off with ALTER SYSTEM before the restart that loads the library
# does not work: ALTER SYSTEM refuses a plexaridb.* parameter until the
# library is loaded, so the setting never takes effect.
#
# THE RULE
#
# 1. A CI workflow that writes shared_preload_libraries into
#    postgresql.conf writes plexaridb.csr_janitor_enabled = off beside it.
# 2. scripts/ci/build-matrix.sh does not set the janitor with ALTER SYSTEM
#    before the library is loaded, and checks after the restart that SHOW
#    plexaridb.csr_janitor_enabled answers off.
# Pass a repository root to check another tree (the teeth do).
set -u
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
bad=0

for wf in "$root"/.github/workflows/*.yml; do
    [ -f "$wf" ] || continue
    if grep -q "shared_preload_libraries = 'plexaridb'" "$wf" &&
       ! grep -q "plexaridb.csr_janitor_enabled = off" "$wf"; then
        echo "check-janitor-off-harness: ${wf#$root/} preloads plexaridb without turning the janitor off"
        bad=1
    fi
done

bm="$root/scripts/ci/build-matrix.sh"
if grep -q 'ALTER SYSTEM SET plexaridb.csr_janitor_enabled' "$bm"; then
    echo "check-janitor-off-harness: build-matrix.sh sets the janitor with ALTER SYSTEM, which fails before the library is loaded"
    bad=1
fi
if ! grep -q 'SHOW plexaridb.csr_janitor_enabled' "$bm"; then
    echo "check-janitor-off-harness: build-matrix.sh does not check that the janitor is off after the restart"
    bad=1
fi

if [ "$bad" -ne 0 ]; then
    exit 1
fi
echo "check-janitor-off-harness: OK (every preloading harness turns the janitor off)"
