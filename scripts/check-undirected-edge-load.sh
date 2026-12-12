#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-undirected-edge-load.sh -- an undirected edge load keeps an edge
# stored either way round.
#
# THE CLASS
#
# Algorithms that read pdb_edges as undirected load each row into a dense
# adjacency matrix and an edge list, and must take each edge once.
# Taking it once by keeping only rows with from index < to index
# (`fi < ti`) silently drops every edge stored high-to-low, so the
# algorithm (edge clustering, embeddedness, edge betweenness, bottleneck
# edges, percolation) answers for a different graph: a 4-cycle reads as a
# path.
#
# THE RULE
#
# No C source under src/ filters an edge load on the order of its two
# endpoint indices: `fi < ti`, `fi > ti`, `from_idx < to_idx` (and the
# reverse) never appear as a condition joined with `&&` or `||`.  Order the
# pair instead (`if (fi > ti) swap`) and let the adjacency test drop the
# duplicate.
#
# The behaviour is held by test/sql/plexaridb_algo_accuracy.sql, which loads
# the karate club with every other edge stored high-to-low.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

pat='(&&|\|\|)[[:space:]]*(fi|from_idx)[[:space:]]*[<>][[:space:]]*(ti|to_idx)\b|\b(fi|from_idx)[[:space:]]*[<>][[:space:]]*(ti|to_idx)[[:space:]]*(&&|\|\|)'
hits=$(git ls-files 'src/*.c' | xargs grep -nE "$pat" || true)
if [ -n "$hits" ]; then
    echo "check-undirected-edge-load: FAIL -- an edge load filters on endpoint order (see the header):"
    echo "$hits" | sed 's/^/  /'
    exit 1
fi
echo "check-undirected-edge-load: PASS"
