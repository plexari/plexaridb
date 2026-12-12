#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-edge-id-draw.sh -- a writer that draws a relationship id draws it
# with pdb_next_edge_id().
#
# THE CLASS
#
# An insert that names its edge ids (INSERT INTO pdb_edges (edge_id, ...))
# does not advance pdb_edge_id_seq.  A writer that then takes the
# sequence's next value as a new edge's id can draw one a live edge holds,
# and the insert fails with "duplicate key value violates edge identity".
#
# THE RULE
#
# No SQL or C source draws nextval on pdb_edge_id_seq except
# pdb_tam_next_edge_id() (src/engine/tam/graph_tam.c), behind
# pdb_next_edge_id(), which draws again past any id a live edge holds,
# including one committed since the statement began.  So no SQL names the
# draw, and only that one C function calls nextval_internal on an edge id.
# A guard in the writer's own statement (WHERE NOT EXISTS on the id) is no
# substitute: it reads the statement's snapshot and misses an id another
# session committed after it.  Nor is a planned probe, since the function
# runs per row and a plan made once can turn into a scan; the function's
# header says why it reads the store directly.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

hits=$(git ls-files 'src/*.c' 'src/*.h' 'sql/*.sql' 'enterprise/*.c' 'enterprise/*.sql' |
       grep -v '^sql/extension/versions/' |
       xargs grep -nE "nextval\('+(plexaridb\.)?pdb_edge_id_seq'+\)|nextval_internal\(" |
       grep -vE '^src/engine/tam/graph_tam\.c:.*nextval_internal\(seq, (true|false)\)' || true)
if [ -n "$hits" ]; then
    echo "check-edge-id-draw: FAIL -- draw a relationship id with pdb_next_edge_id() (see the header):"
    echo "$hits" | sed 's/^/  /'
    exit 1
fi
echo "check-edge-id-draw: PASS"
