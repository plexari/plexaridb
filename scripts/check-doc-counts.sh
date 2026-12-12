#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-doc-counts.sh — the test-suite and source counts the docs state
# must equal the counts derived from the filesystem.
#
# A hand-typed count goes stale the moment a test lands.  This gate
# derives each count from the tree and fails on any mismatch, so a count
# is never typed, only regenerated.
#
# Scope: the suite and source counts asserted in CONTRIBUTING.md,
# CLAUDE.md, docs/ARCHITECTURE.md, docs/launch/plan.md (when present), and
# the docs site's generated figures in docs/src/data/stats.json, which its
# pages template in as %%stats.*%%.  A count that names a directory is
# derived from the whole directory: the Bolt figure counts every
# drivers/python/tests/test_*.py, since the docs give it for
# `pytest tests/`.

set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.."

fail=0
note() { echo "check-doc-counts: $*" >&2; }

# Count what `run_regress.sh all` actually executes — the six schedules it
# reads.  A schedule nobody runs is a trap: a test added only there sits
# unexecuted, and a count derived from it has the docs assert tests the
# suite never runs.
# Count TESTS, not schedule lines: a pg_regress schedule line may list
# several tests ("test: a b c" runs three).
derived_regress=$(for s in main hardening extended cypher_extra algorithms features; do
                      grep -h '^test:' "test/schedule/$s.schedule" 2>/dev/null
                  done | sed 's/^test://' | wc -w | tr -d ' ')
derived_main=$(grep -h '^test:' test/schedule/main.schedule | sed 's/^test://' | wc -w | tr -d ' ')
# The enterprise-only tests (test/enterprise-only.txt) do not ship in the
# public tree, so the counts the docs assert leave them out: the same
# figure in both trees.
ent_only() { grep -v '^#' test/enterprise-only.txt 2>/dev/null; }
derived_iso=$(ls test/isolation/specs/*.spec 2>/dev/null | grep -vxF -f <(ent_only) | wc -l | tr -d ' ')
derived_tap=$(ls test/tap/t/*.pl 2>/dev/null | grep -vxF -f <(ent_only) | wc -l | tr -d ' ')
derived_rest=$(grep -cE '^[[:space:]]*def test_' test/test_rest_api.py)
derived_bolt=$(cat drivers/python/tests/test_*.py | grep -cE '^[[:space:]]*def test_')
derived_sql_files=$(ls test/sql/*.sql 2>/dev/null | grep -vxF -f <(ent_only) | wc -l | tr -d ' ')
derived_c=$(git ls-files 'src/*.c' | wc -l | tr -d ' ')
derived_h=$(git ls-files 'src/*.h' | wc -l | tr -d ' ')
# distinct pdb_ names the tracked bundle declares (the docs site counts
# what a default install documents instead: docs/scripts/shipped.mjs)
derived_funcs=$(grep -oiE 'CREATE[[:space:]]+(OR[[:space:]]+REPLACE[[:space:]]+)?FUNCTION[[:space:]]+([a-z_]+\.)?pdb_[a-z0-9_]+[[:space:]]*\(' \
                    sql/extension/versions/plexaridb--0.1.0.sql \
                | sed -E 's/.*FUNCTION[[:space:]]+([a-zA-Z_]+\.)?//; s/[[:space:]]*\($//' | tr 'A-Z' 'a-z' | sort -u | wc -l | tr -d ' ')

# check_in FILE LABEL DERIVED PATTERN: the first number PATTERN matches in
# FILE must equal DERIVED.
check_in() {
    local file="$1" label="$2" derived="$3" pattern="$4"
    local asserted
    asserted=$(grep -oE "$pattern" "$file" | grep -oE '[0-9]+' | head -1)
    if [ -z "$asserted" ]; then
        note "$label: $file assertion not found (pattern: $pattern)"
        fail=1
    elif [ "$asserted" != "$derived" ]; then
        note "$label: $file says $asserted, filesystem says $derived — regenerate the number"
        fail=1
    fi
}
check() { check_in CONTRIBUTING.md "$@"; }

check "regress"        "$derived_regress" '[0-9]+ pg_regress tests'
check "regress (cmd)"  "$derived_regress" 'full pg_regress \([0-9]+ tests'
check "smoke"          "$derived_main"    '\([0-9]+ core tests'
check "isolation"      "$derived_iso"     '[0-9]+ isolation tests'
check "TAP"            "$derived_tap"     '[0-9]+ TAP tests'
check "metrics"        "$derived_rest"    '[0-9]+ Python health/metrics tests'
check "Bolt"           "$derived_bolt"    '[0-9]+ Bolt driver tests'

check_in CLAUDE.md "CLAUDE smoke"     "$derived_main" '[0-9]+ core tests'
check_in CLAUDE.md "CLAUDE isolation" "$derived_iso"  '[0-9]+ concurrency specs'
check_in CLAUDE.md "CLAUDE Bolt"      "$derived_bolt" '[0-9]+ Bolt-driver tests'
check_in CLAUDE.md "CLAUDE metrics"   "$derived_rest" '[0-9]+ health/metrics tests'

arch=docs/ARCHITECTURE.md
check_in $arch "ARCH C files"     "$derived_c"       '\*\*[0-9]+\*\* C source files'
check_in $arch "ARCH headers"     "$derived_h"       '\*\*[0-9]+\*\* headers'
check_in $arch "ARCH functions"   "$derived_funcs"   '\*\*[0-9]+\*\* distinct public'
check_in $arch "ARCH regress"     "$derived_regress" '\*\*[0-9]+\*\* pg_regress tests'
check_in $arch "ARCH isolation"   "$derived_iso"     '\*\*[0-9]+\*\* isolation specs'
check_in $arch "ARCH TAP"         "$derived_tap"     '\*\*[0-9]+\*\* TAP tests'
check_in $arch "ARCH metrics"     "$derived_rest"    '\*\*[0-9]+\*\* Python health/metrics tests'
check_in $arch "ARCH Bolt"        "$derived_bolt"    '\*\*[0-9]+\*\* Bolt-driver tests'
check_in $arch "ARCH sql files"   "$derived_sql_files" '[0-9]+ pg_regress test inputs'
check_in $arch "ARCH iso tree"    "$derived_iso"     '[0-9]+ concurrent-safety specs'
check_in $arch "ARCH TAP tree"    "$derived_tap"     '[0-9]+ TAP lifecycle'
check_in $arch "ARCH metrics tree" "$derived_rest"   '[0-9]+ Python health/metrics tests'
check_in $arch "ARCH Bolt tree"   "$derived_bolt"    '[0-9]+ Bolt-driver conformance tests'

# The docs site's figures (docs/scripts/generate-stats.mjs writes them; the
# gate's docs build regenerates and fails on a stale one, late in the gate):
# read here too, so a stale count fails with the others.
stats=docs/src/data/stats.json
check_in $stats "site C files"    "$derived_c"       '"cSourceFiles": [0-9]+'
check_in $stats "site headers"    "$derived_h"       '"headerFiles": [0-9]+'
check_in $stats "site regress"    "$derived_regress" '"regressSuites": [0-9]+'
check_in $stats "site isolation"  "$derived_iso"     '"isolationSpecs": [0-9]+'
check_in $stats "site TAP"        "$derived_tap"     '"tapScripts": [0-9]+'
check_in $stats "site metrics"    "$derived_rest"    '"restTests": [0-9]+'
check_in $stats "site Bolt"       "$derived_bolt"    '"boltTests": [0-9]+'

plan=docs/launch/plan.md
# docs/launch/ stays private (scripts/ci/build-public-mirror.sh)
[ -f "$plan" ] && check_in $plan "plan regress"     "$derived_regress" '[0-9]+ pg_regress tests, '
[ -f "$plan" ] && check_in $plan "plan isolation"   "$derived_iso"     '[0-9]+ isolation specs, '
[ -f "$plan" ] && check_in $plan "plan TAP"         "$derived_tap"     '[0-9]+ TAP scripts'
[ -f "$plan" ] && check_in $plan "plan metrics"     "$derived_rest"    '[0-9]+ health/metrics tests'
[ -f "$plan" ] && check_in $plan "plan Bolt"        "$derived_bolt"    '[0-9]+ Bolt driver tests, '

if [ "$fail" = 0 ]; then
    echo "check-doc-counts: OK (regress=$derived_regress main=$derived_main iso=$derived_iso tap=$derived_tap metrics=$derived_rest bolt=$derived_bolt c=$derived_c h=$derived_h funcs=$derived_funcs)"
fi
exit $fail
