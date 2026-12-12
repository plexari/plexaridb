#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-materialization-alloc.sh — result-set row arrays must be allocated
# through cypher_rs_reserve/cypher_rs_shrink, never plain palloc/repalloc.
#
# WHY THIS EXISTS
#
# CypherResultSet.rows scales with result cardinality, and plain palloc is
# capped at MaxAllocSize (1 GB less a byte), far below what
# plexaridb.cypher_max_result_rows permits (100 million rows by default).
# A query that materializes tens of millions of rows inside the statement
# timeout, which a fast expand makes reachable, fails on "invalid memory
# alloc request size 1073741824" if its rows array came from plain palloc.
# So every rows-array allocation goes through the huge-capable
# cypher_rs_reserve in cypher_exec.c, the one function that grows it.  A
# new expand or projection path that pre-sizes its rows array with plain
# palloc brings back the ceiling; this check makes that a gate failure
# rather than something found only at a large scale.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

# A rows-array allocation is any palloc/palloc0/repalloc whose size involves
# sizeof(CypherExecRow).  The huge-capable variants (palloc_extended,
# repalloc_huge, MemoryContextAllocHuge) live inside the reserve/shrink
# helpers and do not match the word-boundary patterns below.
bad=$(grep -rnE '\b(palloc|palloc0|repalloc)\(.*sizeof\(CypherExecRow\)' \
      src/query/ src/engine/ src/services/ src/runtime/ \
      --include='*.c' --include='*.h' || true)

if [ -n "$bad" ]; then
    echo "check-materialization-alloc: FAIL — plain palloc/repalloc of a"
    echo "CypherExecRow array.  Route it through cypher_rs_reserve() /"
    echo "cypher_rs_shrink() (cypher_exec.c) instead: plain allocation dies"
    echo "at MaxAllocSize (1 GB = 33.5M rows) while cypher_max_result_rows"
    echo "permits 100M — the ic5-at-SF30 failure class."
    echo ""
    echo "$bad"
    exit 1
fi

echo "check-materialization-alloc: OK (rows arrays allocate through the reserve door)"
