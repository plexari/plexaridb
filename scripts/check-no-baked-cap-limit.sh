#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-no-baked-cap-limit.sh — a safety-cap setting (GUC) is never
# written into generated SQL as a LIMIT; a cap is applied as an SPI tcount
# of cap+1, and the statement refuses when the extra row comes back.
#
# WHY THIS EXISTS
#
# A cap written into SQL text ("LIMIT <cap>") truncates invisibly: the
# statement's own result carries no signal that rows were cut, so every
# downstream answer is silently computed over an arbitrary subset.  A
# variable-length expansion written as one recursive CTE (common table
# expression) with cypher_supernode_degree_cap as a LIMIT on each hop
# would cut a large expansion to the cap and keep going.  The breadth-first
# search and the Expand sites apply a cap the safe way: they run the query
# with an SPI tcount of cap+1 and refuse when that extra row comes back
# (cap_truncation_refuse, or the breadth-first search's per-level budget
# refusal).  A LIMIT taken from the query itself (limit_hint, an
# algorithm's parameters) may be written into SQL: bounding the result to
# what the query asked for is the query's meaning, not a silent subset.
#
# This check fails the gate when an appendStringInfo-emitted "LIMIT %"
# takes its value from a safety-cap GUC.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

CAP_GUCS='plexaridb_cypher_supernode_degree_cap|plexaridb_cypher_max_frontier_size|plexaridb_cypher_max_visited_nodes|plexaridb_cypher_max_result_rows'

# An emitted-LIMIT line is an appendStringInfo* whose format string
# contains "LIMIT %".  The value argument usually sits on the same line;
# allow two continuation lines for wrapped calls.
bad=$(grep -rnE -A 2 'appendStringInfo[^(]*\(.*LIMIT %' \
      src/query/ src/engine/ src/services/ src/runtime/ \
      --include='*.c' --include='*.h' \
      | grep -E "$CAP_GUCS" || true)

if [ -n "$bad" ]; then
    echo "check-no-baked-cap-limit: FAIL — a safety-cap GUC is baked into"
    echo "emitted SQL as a LIMIT.  Baked caps truncate with no signal; use"
    echo "an SPI tcount of cap+1 and refuse on overflow instead (see"
    echo "cap_truncation_refuse and the BFS per-level budget refusal in"
    echo "src/query/cypher/cypher_exec_traverse.c)."
    echo
    echo "$bad"
    exit 1
fi

echo "check-no-baked-cap-limit: OK"
