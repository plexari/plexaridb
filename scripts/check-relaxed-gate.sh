#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-relaxed-gate.sh — a tier (one of the strategies an operator tries,
# cheapest first) that serves while the delta holds edge changes checks
# every node it reads.
#
# THE CLASS
#
# A tier that reads the graph store may serve while the delta holds edge
# changes the base does not (the overlay, which the regress test
# plexaridb_cypher_expand_cache holds) on the condition that every node
# whose base run it reads is checked against the view's set of nodes whose
# edges changed: such a touched node's run is not its adjacency, and the
# tier either reads the view's copy (the _view accessors) or declines
# (returns no result, so the next tier runs).  A gate relaxed WITHOUT that
# per-node check answers from the out-of-date base, silently.  Regress
# tests reach most tiers, not all (a tally over a hub needs a node of
# degree over 100), so this check holds the rule without depending on a
# test reaching the tier.
#
# WHAT IT FLAGS
#
#   A. A function that calls agg_touched_begin() (loads the touched set
#      for a tally) but never reads agg_touched_hit: the set is loaded
#      and nothing declines on it.
#   B. A function that gates on the overlay (graph_store_edge_overlay_ready,
#      fused_csr_edges_overlayable, fused_csr_topology_overlayable) AND
#      reads base runs through a raw accessor
#      (graph_store_get_raw_neighbors_full, graph_store_get_neighbor_run,
#      graph_store_neighbor_run_at) with no touched check in the same
#      function (agg_run_of_*, agg_touched_*, lw_etouched_*, csr_etouched_*,
#      gs_etouched_*, native_etouched_*, or a _view accessor).
#
#   C. Per read: inside such a function -- one that gates on the
#      overlay or calls agg_touched_begin() -- every raw base-run read must
#      have its own touched check within the 8 lines above it (agg_run_of_*,
#      an etouched set, a *_touched() test), or carry a `base-only: <why>`
#      comment there.  Rule B asks only whether the function checks SOME
#      node: a tally that checks the nodes at two hops but reads the
#      starting node's run from the base misses an edge written since the
#      build and serves a short count.
#
# A function is the text up to a closing brace in column 0.  Optional
# argument: the tree to scan (default: this checkout).
#
# EXIT: 0 clean, 1 with the offending file:function lines printed.

set -u
ROOT="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
cd "$ROOT" || exit 2

C_FILES="$(find src/engine src/query src/services src/runtime -name '*.c' 2>/dev/null | sort)"
rc=0
for f in $C_FILES; do
    out=$(awk '
        function flush() {
            if (chunk == "") return
            name = fname; if (name == "") name = "?"
            a = (chunk ~ /agg_touched_begin\(\)/) && !(chunk ~ /agg_touched_hit/)
            gated = chunk ~ /graph_store_edge_overlay_ready\(\)|fused_csr_edges_overlayable\(\)|fused_csr_topology_overlayable\(\)/
            raw = chunk ~ /graph_store_get_raw_neighbors_full\(|graph_store_get_neighbor_run\(|graph_store_neighbor_run_at\(/
            checked = chunk ~ /agg_run_of_|agg_touched|lw_etouched|csr_etouched|gs_etouched|native_etouched|_view\(/
            b = gated && raw && !checked
            if (a) printf("%s:%s: A: agg_touched_begin() without agg_touched_hit\n", FILENAME, name)
            if (b) printf("%s:%s: B: overlay gate with a raw base-run read and no touched check\n", FILENAME, name)
            if (gated || chunk ~ /agg_touched_begin\(\)/)
                for (i = 1; i <= nl; i++)
                    if (L[i] ~ /graph_store_get_raw_neighbors_full\(|graph_store_get_neighbor_run\(|graph_store_neighbor_run_at\(/ &&
                        L[i] !~ /^[ \t]*\*|^[ \t]*\/\*/) {
                        hit = 0
                        for (j = (i > 8 ? i - 8 : 1); j <= i; j++)
                            if (L[j] ~ /agg_run_of_|etouched|_touched\(|touched_live|base-only:/) hit = 1
                        if (!hit)
                            printf("%s:%d:%s: C: a raw base-run read with no touched check of its own\n",
                                   FILENAME, first + i - 1, name)
                    }
            chunk = ""; fname = ""; sig = ""; nl = 0
        }
        {
            if ($0 ~ /^[a-zA-Z_][a-zA-Z0-9_]*\(/) sig = $0
            if ($0 ~ /^\{/ && fname == "") { fname = sig; sub(/\(.*/, "", fname) }
            if (nl == 0) first = NR
            nl++; L[nl] = $0
            chunk = chunk $0 "\n"
            if ($0 ~ /^\}/) flush()
        }
        END { flush() }
    ' "$f")
    if [ -n "$out" ]; then echo "$out"; rc=1; fi
done
if [ $rc -eq 0 ]; then
    echo "check-relaxed-gate: every overlay-admitting tier checks the nodes it reads"
fi
exit $rc
