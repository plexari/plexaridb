#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-store-gates.sh -- a tier (one of the strategies an operator tries,
# cheapest first) that the graph store serves may read the CSR (compressed
# sparse row) adjacency UNSCOPED only where pdb_scope_clause would emit
# nothing: the default graph of a SINGLE-graph catalog.  The store is one
# all-edges file per database, so `graph_id == 1` / `gid == 1` alone
# proves nothing -- in a multi-graph catalog the default graph is a
# projection, and a tier gated on the bare comparison serves another
# graph's edges.
#
# Rule: in the executor files that read the CSR, every `graph_id == 1` or
# `gid == 1` comparison must have pdb_use_junction_fastpath (the strict
# form) on its line or one of the two lines after it, or use
# pdb_ctx_default_graph(), which carries it.  Add
# `store-gate-check: allow` on a line to exempt a comparison that is provably
# not a store gate, with a reason.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.."

files=$(ls src/query/cypher/*.c src/query/cypher/*.h \
           src/engine/storage/graphview.c src/engine/storage/graph_analytics.c 2>/dev/null)
fail=0
for f in $files; do
    # comparison sites, excluding pure comment lines
    while IFS=: read -r ln rest; do
        [ -z "$ln" ] && continue
        line=$(sed -n "${ln}p" "$f")
        case "$line" in
            *"store-gate-check: allow"*) continue ;;
        esac
        # comment-only line?
        if printf '%s' "$line" | grep -qE '^[[:space:]]*(\*|/\*|//)'; then continue; fi
        win=$(sed -n "${ln},$((ln+2))p" "$f")
        if printf '%s' "$win" | grep -q "pdb_use_junction_fastpath"; then continue; fi
        echo "  $f:$ln: $(printf '%s' "$line" | sed 's/^[[:space:]]*//')"
        fail=1
    done < <(grep -nE '(graph_id|gid)[[:space:]]*==[[:space:]]*1([^0-9]|$)' "$f")
done
if [ $fail -ne 0 ]; then
    echo "check-store-gates: a store-serving tier is gated on the bare default-graph"
    echo "  comparison.  Use pdb_ctx_default_graph(ctx) (it carries the single-graph"
    echo "  proof), or add '&& pdb_use_junction_fastpath()' -- or mark the line"
    echo "  'store-gate-check: allow' with a reason if it is not a store gate."
    exit 1
fi
echo "check-store-gates: OK (every default-graph store gate carries the single-graph proof)"
