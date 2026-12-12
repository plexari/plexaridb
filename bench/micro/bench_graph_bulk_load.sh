#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# pdb_graph_bulk_load throughput.
#
# The target this measures: bulk-loading 10M edges from a staging table
# completes in seconds, not minutes.
#
# This bench stages N edges (default 10M) in a relational table, calls
# pdb_graph_bulk_load with that staging table as the source, and
# measures wall-clock end-to-end (Postgres INSERT + CSR rebuild).
#
# The bench is destructive on the bulk_bench graph (mode='replace'
# scopes the truncate to that graph); other graphs in the database
# are untouched.
#
# Usage:
#   ./bench/micro/bench_graph_bulk_load.sh [edge_count] [node_count]
# Defaults: 10,000,000 edges over 1,000,000 nodes.

set +e

CONTAINER="${PDB_CONTAINER:-plexaridb-dev}"
DB="${PDB_DB:-plexaridb}"
EDGE_COUNT="${1:-10000000}"
NODE_COUNT="${2:-1000000}"

PSQL=(docker exec "$CONTAINER" psql -U postgres "$DB" -t -A -X)

echo "=== Phase C.2 — pdb_graph_bulk_load throughput ==="
echo "Edges     : $EDGE_COUNT"
echo "Nodes     : $NODE_COUNT"
echo

# Stage source rows in plain SQL tables.  We rely on Postgres
# parallel-aware INSERT when bulk-loading.  generate_series + hash-mod
# produces a connected enough graph to be representative without
# requiring a real workload generator.

echo "[1/3] Staging $NODE_COUNT nodes + $EDGE_COUNT edges..."
STAGE_START=$(date +%s%N)
"${PSQL[@]}" -c "
DROP TABLE IF EXISTS bulk_bench_stage_nodes;
DROP TABLE IF EXISTS bulk_bench_stage_edges;
CREATE UNLOGGED TABLE bulk_bench_stage_nodes AS
SELECT (1000000000 + i) AS node_id,
       ARRAY['BulkUser']::text[] AS node_labels,
       NULL::text AS node_type,
       '{}'::jsonb AS properties,
       NULL::real[] AS vector_embedding
FROM generate_series(1, $NODE_COUNT) AS i;
-- Cast i to bigint before the multiplications so the i*7919 product
-- doesn't overflow int4 (i can go up to 10M; 10M*7919 = 7.9e10).
CREATE UNLOGGED TABLE bulk_bench_stage_edges AS
SELECT (1000000000 + ((i::bigint * 31)        % $NODE_COUNT) + 1) AS from_node,
       (1000000000 + ((i::bigint * 7919 + 13) % $NODE_COUNT) + 1) AS to_node,
       'BULK_KNOWS' AS edge_type,
       NULL::bigint AS edge_id,
       NULL::jsonb  AS properties,
       NULL::real   AS weight
FROM generate_series(1, $EDGE_COUNT) AS i;
ANALYZE bulk_bench_stage_nodes;
ANALYZE bulk_bench_stage_edges;
" > /dev/null
STAGE_END=$(date +%s%N)
STAGE_MS=$(( (STAGE_END - STAGE_START) / 1000000 ))
echo "  staging took ${STAGE_MS} ms"

# Make sure the bulk_bench graph row exists; pdb_graph_bulk_load
# auto-creates if missing, but explicit is clearer in the bench output.
"${PSQL[@]}" -c "
INSERT INTO pdb_graphs (graph_name)
SELECT 'bulk_bench'
WHERE NOT EXISTS (SELECT 1 FROM pdb_graphs WHERE graph_name='bulk_bench');
" > /dev/null

echo "[2/3] SQL-only load..."
SQL_ONLY=$("${PSQL[@]}" -c "
SELECT pdb_graph_bulk_load(
    edges_query := 'SELECT * FROM bulk_bench_stage_edges',
    nodes_query := 'SELECT * FROM bulk_bench_stage_nodes',
    graph_name  := 'bulk_bench',
    mode        := 'replace',
    rebuild_csr := false
);
")
echo "  $SQL_ONLY"

echo "[3/3] Full load (with the store build)..."
LOAD_RESULT=$("${PSQL[@]}" -c "
SELECT pdb_graph_bulk_load(
    edges_query        := 'SELECT * FROM bulk_bench_stage_edges',
    nodes_query        := 'SELECT * FROM bulk_bench_stage_nodes',
    graph_name         := 'bulk_bench',
    mode               := 'replace',
    rebuild_csr        := true
);
")
echo "  $LOAD_RESULT"

# Cleanup the staging tables (bulk_bench graph stays for inspection).
"${PSQL[@]}" -c "
DROP TABLE bulk_bench_stage_nodes;
DROP TABLE bulk_bench_stage_edges;
" > /dev/null

echo
echo "=== RESULTS ==="
echo "  SQL-only:              $(echo "$SQL_ONLY"    | grep -oE 'elapsed_ms[^,}]*' | head -1)"
echo "  With the store build:  $(echo "$LOAD_RESULT" | grep -oE 'elapsed_ms[^,}]*' | head -1)"
