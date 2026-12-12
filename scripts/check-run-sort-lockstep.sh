#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-run-sort-lockstep.sh — every per-entry section of the store's
# adjacency is permuted by the build's run sort.
#
# THE CLASS
#
# graph_store_build_pg fills each node's adjacency run in collection
# order, then sorts the run by (type, direction, neighbor type, neighbor)
# and permutes the parallel per-entry arrays in lockstep
# (gs_permute_run).  An array the sort leaves out keeps its fill-order
# values while every other array moves: each entry reads another edge's
# value.  Left out of the sort, the membership arrays (per-entry graph_id
# and default-graph bit) would move an edge's in_default and graph_id onto
# another edge of the same run, the outgoing and incoming entries of one
# edge would disagree, and a read of the default graph would admit an
# edge written outside it.
#
# WHAT IT FLAGS
#
#   A per-entry section the build maps into the new file
#   (file_nbr_<name> = (T *)((char *)base + offset), or file_neighbors)
#   that no gs_permute_run(file_nbr_<name> ...) call in graph_store.c
#   names.  Add the section to the run sort when adding it to the layout.
#
# Exit 0 when clean, 1 with the missing sections otherwise.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

src=src/engine/csr/graph_store.c
sections=$(grep -oE '\bfile_(nbr_[a-z_]+|neighbors) = \([A-Za-z0-9_]+ \*\)\(\(char \*\)base \+ offset\)' "$src" \
             | sed -E 's/ = .*//' | sort -u)
if [ -z "$sections" ]; then
    echo "check-run-sort-lockstep: no per-entry section found in $src (layout moved or renamed? update this check)"
    exit 1
fi
if [ "$(grep -c 'qsort(keys, (size_t) n, sizeof(TypedRunKey), typed_run_key_cmp);' "$src")" != "1" ]; then
    echo "check-run-sort-lockstep: the build's run sort not found in $src (moved or renamed? update this check)"
    exit 1
fi
missing=""
for s in $sections; do
    if ! grep -qE "gs_permute_run\($s \+ s," "$src"; then
        missing="$missing $s"
    fi
done
if [ -n "$missing" ]; then
    echo "check-run-sort-lockstep: per-entry sections the build's run sort does not permute (each entry would read another edge's value):$missing"
    exit 1
fi
echo "check-run-sort-lockstep: the run sort permutes all $(echo "$sections" | wc -l) per-entry sections"
