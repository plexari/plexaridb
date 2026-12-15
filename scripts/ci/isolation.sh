#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Run PostgreSQL isolation (concurrency) tests.
#
# usage: scripts/ci/isolation.sh [<spec>...]
# With no argument every spec under test/isolation/specs/ runs; with names
# (cypher_mvcc, or cypher_mvcc.spec) only those run.
set -e
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

echo "=== Isolation Tests ==="

# Discover all spec files; do not hardcode a subset.  A spec left off a
# hardcoded list never runs, so its breakage (missing modules, stale
# signatures, spec-lexer issues with } in strings) goes unnoticed.
ALL_SPECS=$(ls test/isolation/specs/*.spec 2>/dev/null | xargs -I{} basename {} .spec | tr '\n' ' ')

# Named specs only, each checked to exist so a typo fails instead of
# running nothing.
if [[ $# -gt 0 ]]; then
    SPECS=""
    for name in "$@"; do
        name=$(basename "$name" .spec)
        if [[ ! -f "test/isolation/specs/$name.spec" ]]; then
            echo "FAIL: no spec test/isolation/specs/$name.spec"
            exit 1
        fi
        SPECS="$SPECS $name"
    done
# --fast mode: 3 representative specs
elif [[ "${EVAL_FAST:-0}" == "1" ]]; then
    SPECS="graph_mutation write_conflict cypher_concurrent"
    echo "Fast mode: running 3 of $(echo $ALL_SPECS | wc -w) isolation specs"
else
    SPECS="$ALL_SPECS"
fi

run_isolation "$SPECS" 2>&1 || {
    echo "FAIL: Isolation tests failed"
    run_in_pg "cat test/isolation/output_iso/regression.diffs 2>/dev/null" 2>/dev/null || true
    exit 1
}

echo "PASS: Isolation tests passed"
