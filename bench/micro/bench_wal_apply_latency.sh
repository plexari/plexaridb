#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# ============================================================================
# WAL-apply end-to-end latency benchmark
#
# Measures end-to-end latency from "source-table INSERT committed" to
# "row visible in pdb_nodes" — the latency a customer actually experiences
# when querying the graph.
#
# Pipeline:
#   source INSERT → WAL flush → bgworker drain → refresh_incremental → pdb_nodes
#
# Three mechanisms keep the latency low:
#   1. Adaptive drain — productive drains loop without sleeping
#   2. LSN short-circuit — skip sleep when GetFlushRecPtr() advanced
#   3. Configurable idle floor — plexaridb.wal_apply_idle_interval_ms
#
# And auto-refresh: the bgworker calls refresh_incremental
# in the same SPI transaction as the drain, so the row is queryable the
# moment the worker commits.
#
# Reports: samples / min / p50 / p95 / p99 / max in milliseconds.
#
# Method: feeds a stream of (INSERT; SELECT-poll-loop) statements into
# a single long-lived psql session via stdin pipe. No per-iteration
# docker exec overhead.
#
# Usage:
#   ./bench/micro/bench_wal_apply_latency.sh [rows]
#       rows = 50 (default)
# ============================================================================
set -e
ROWS="${1:-50}"
CONTAINER="${PDB_CONTAINER:-plexaridb-dev}"
DB="waltest"

echo "=== WAL-apply end-to-end latency benchmark (rows=$ROWS) ==="
IDLE_MS=$(docker exec "$CONTAINER" psql -U postgres -d "$DB" -tAc "SHOW plexaridb.wal_apply_idle_interval_ms" 2>/dev/null | tr -d ' ')
INTERVAL_MS=$(docker exec "$CONTAINER" psql -U postgres -d "$DB" -tAc "SHOW plexaridb.wal_apply_interval_ms" 2>/dev/null | tr -d ' ')
AUTO_REFRESH=$(docker exec "$CONTAINER" psql -U postgres -d "$DB" -tAc "SHOW plexaridb.wal_apply_auto_refresh" 2>/dev/null | tr -d ' ')
echo "  idle_interval_ms = $IDLE_MS"
echo "  interval_ms      = $INTERVAL_MS"
echo "  auto_refresh     = $AUTO_REFRESH"
echo ""

WORKER_PID=$(docker exec "$CONTAINER" bash -c "ps -ef | grep 'pdb_wal_apply' | grep -v grep | awk '{print \$2}'" | head -1)
if [ -z "$WORKER_PID" ]; then
    echo "ERROR: pdb_wal_apply bgworker is not running."
    exit 1
fi
echo "bgworker PID: $WORKER_PID"

# Setup
docker exec -i "$CONTAINER" psql -U postgres -d "$DB" >/dev/null 2>&1 <<SETUP || true
SET search_path = plexaridb, public;
DROP SCHEMA IF EXISTS bench_lat CASCADE;
DELETE FROM pdb_mapped_change_log;
DELETE FROM pdb_mapped_graph_mappings WHERE graph_name='bench_lat_graph';
CREATE SCHEMA bench_lat;
CREATE TABLE bench_lat.target (id BIGINT PRIMARY KEY);
SELECT pdb_mapped_graph_create('bench_lat_graph', 'bench_lat.target', ARRAY['id']);
SETUP

# Build the SQL: for each iteration emit a timestamped INSERT and poll loop
# against pdb_nodes (end-to-end, not just changelog).
GEN_SQL=$(mktemp)
{
    echo "SET search_path = plexaridb, public;"
    echo "SET client_min_messages = warning;"
    echo "CREATE TEMP TABLE bench_results (id BIGINT, t_insert_us BIGINT, t_visible_us BIGINT);"
    for i in $(seq 1 $ROWS); do
        ID=$((90000 + i))
        cat <<INSERT
INSERT INTO bench_results VALUES ($ID, (extract(epoch from clock_timestamp()) * 1000000)::bigint, NULL);
INSERT INTO bench_lat.target VALUES ($ID);
DO \$\$
DECLARE
    seen BOOLEAN := false;
    poll_count INT := 0;
BEGIN
    WHILE NOT seen AND poll_count < 200 LOOP
        seen := EXISTS (
            SELECT 1 FROM pdb_nodes n
            JOIN pdb_mapped_node_map vnm ON vnm.node_id = n.node_id
            WHERE vnm.source_table='target' AND vnm.source_pk = ARRAY['$ID']
        );
        IF NOT seen THEN
            PERFORM pg_sleep(0.005);
            poll_count := poll_count + 1;
        END IF;
    END LOOP;
END \$\$;
UPDATE bench_results SET t_visible_us = (extract(epoch from clock_timestamp()) * 1000000)::bigint
 WHERE id = $ID AND t_visible_us IS NULL;
INSERT
    done
    cat <<REPORT
SELECT
    'samples=' || count(*)
        || ' min=' || min((t_visible_us - t_insert_us))
        || ' p50=' || percentile_cont(0.50) WITHIN GROUP (ORDER BY (t_visible_us - t_insert_us))
        || ' p95=' || percentile_cont(0.95) WITHIN GROUP (ORDER BY (t_visible_us - t_insert_us))
        || ' p99=' || percentile_cont(0.99) WITHIN GROUP (ORDER BY (t_visible_us - t_insert_us))
        || ' max=' || max((t_visible_us - t_insert_us))
    AS results_us
FROM bench_results
WHERE t_visible_us IS NOT NULL;
REPORT
} > "$GEN_SQL"

RESULT=$(docker exec -i "$CONTAINER" psql -U postgres -d "$DB" -tA < "$GEN_SQL" 2>&1 | grep "^samples=" | tail -1)

if [ -z "$RESULT" ]; then
    echo "ERROR: no samples collected"
    exit 1
fi

echo ""
echo "============================================================================="
echo "RESULTS — end-to-end (source INSERT → row visible in pdb_nodes)"
echo "============================================================================="
echo "$RESULT" | python3 -c "
import sys
line = sys.stdin.read().strip()
parts = dict(p.split('=') for p in line.split())
print(f\"Samples:        {parts['samples']}\")
print(f\"Min latency:    {int(parts['min'])/1000.0:.1f} ms\")
print(f\"p50 latency:    {float(parts['p50'])/1000.0:.1f} ms\")
print(f\"p95 latency:    {float(parts['p95'])/1000.0:.1f} ms\")
print(f\"p99 latency:    {float(parts['p99'])/1000.0:.1f} ms\")
print(f\"Max latency:    {int(parts['max'])/1000.0:.1f} ms\")
"

rm -f "$GEN_SQL"
echo ""
echo "Floor = WAL flush + slot decode + drain + refresh_incremental cycle."
echo "Tune plexaridb.wal_apply_idle_interval_ms (10-60000ms, SIGHUP-reloadable)"
echo "to trade CPU for first-write latency on idle systems."
