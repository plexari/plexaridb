#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# ============================================================================
# Mapped Graph trigger overhead benchmark
#
# Measures the SUSTAINED INSERT throughput hit from running with
# freshness Mode 2 (statement-level triggers, refreshed incrementally) installed
# on the source tables. Two runs:
#
#   1. Baseline:    inserts to source table with NO graph triggers
#   2. With trigger: same insert load, with pdb_mapped_graph_install_triggers
#                   installed and the changelog-write trigger firing per row
#
# Reports:
#   - milliseconds + rows/sec for each run
#   - relative overhead (%)
#   - per-row overhead in microseconds
#   - changelog row count (sanity: did triggers actually fire?)
#
# Note: the graph + edge relation are registered against an EMPTY follows
# table BEFORE any inserts. Doing it after would force add_relation to
# bulk-process every existing row (a join of every follow row against
# the users, which wedges at scale). The bench is about steady-state
# trigger throughput, not
# initial-register cost.
#
# Usage:
#   ./bench/micro/bench_trigger_overhead.sh [rowcount]
#       rowcount = 10000 (default), 100000, 1000000
# ============================================================================
set -e
ROWS="${1:-10000}"
CONTAINER="${PDB_CONTAINER:-plexaridb-dev}"
DB="bench_trg"

echo "=== Trigger overhead benchmark @ $ROWS rows ==="

docker exec "$CONTAINER" psql -U postgres -tAc \
    "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname='$DB' AND pid <> pg_backend_pid();" \
    >/dev/null 2>&1 || true
docker exec "$CONTAINER" psql -U postgres -c "DROP DATABASE IF EXISTS $DB WITH (FORCE);" >/dev/null
docker exec "$CONTAINER" psql -U postgres -c "CREATE DATABASE $DB;" >/dev/null
docker exec "$CONTAINER" psql -U postgres -c "ALTER DATABASE \"$DB\" SET search_path = plexaridb, public, pg_catalog;" >/dev/null
docker exec "$CONTAINER" psql -U postgres -d "$DB" -c "CREATE EXTENSION plexaridb;" >/dev/null

docker exec -i "$CONTAINER" psql -U postgres -d "$DB" >/dev/null <<SETUP
SET search_path = plexaridb, public;

CREATE SCHEMA bench_app;
CREATE TABLE bench_app.users (
    id BIGINT PRIMARY KEY,
    name TEXT NOT NULL,
    email TEXT,
    created_at TIMESTAMPTZ DEFAULT NOW()
);
CREATE TABLE bench_app.follows (
    follower_id BIGINT REFERENCES bench_app.users(id),
    followee_id BIGINT REFERENCES bench_app.users(id),
    since TIMESTAMPTZ DEFAULT NOW(),
    PRIMARY KEY (follower_id, followee_id)
);

INSERT INTO bench_app.users(id, name, email)
SELECT i, 'user_' || i, 'u' || i || '@bench'
FROM generate_series(1, 1000) i;
SETUP

# ----------------------------------------------------------------------------
# Pre-register the graph against an EMPTY follows table.
# This avoids the O(N x users) work that add_relation would otherwise do
# if follows already had rows from the baseline run — a separate defect
# that wedges sync_edges at a hundred thousand rows and more.
# ----------------------------------------------------------------------------
docker exec -i "$CONTAINER" psql -U postgres -d "$DB" >/dev/null <<REGISTER
SET search_path = plexaridb, public;
SELECT pdb_mapped_graph_create('social', 'bench_app.users', ARRAY['id']);
SELECT pdb_mapped_graph_create('social', 'bench_app.follows',
                                 ARRAY['follower_id', 'followee_id']);
SELECT pdb_mapped_graph_add_relation('social', 'bench_app.follows',
                                        ARRAY['follower_id'], 'bench_app.users', 'FOLLOWS');
REGISTER

# ----------------------------------------------------------------------------
# Run 1: Baseline (triggers NOT installed yet)
# ----------------------------------------------------------------------------
echo ""
echo "--- Run 1: BASELINE (no graph triggers installed) ---"
B1_MS=$(docker exec -i "$CONTAINER" psql -U postgres -d "$DB" -tAc "
TRUNCATE bench_app.follows;
DO \$run\$
DECLARE t0 TIMESTAMPTZ; t1 TIMESTAMPTZ;
BEGIN
    t0 := clock_timestamp();
    INSERT INTO bench_app.follows(follower_id, followee_id)
    SELECT (random()*999+1)::bigint, (random()*999+1)::bigint
    FROM generate_series(1, $ROWS)
    ON CONFLICT DO NOTHING;
    t1 := clock_timestamp();
    RAISE NOTICE '%', extract(epoch from (t1-t0))*1000;
END \$run\$;
" 2>&1 | grep -oE '[0-9]+\.[0-9]+' | tail -1)
echo "Baseline INSERT: ${B1_MS} ms for $ROWS rows"

# ----------------------------------------------------------------------------
# Run 2: With graph triggers (Mode 2)
# ----------------------------------------------------------------------------
echo ""
echo "--- Run 2: WITH trigger-based incremental graph (Mode 2) ---"
docker exec -i "$CONTAINER" psql -U postgres -d "$DB" >/dev/null <<INSTALL
SET search_path = plexaridb, public;
SELECT pdb_mapped_graph_install_triggers('social');
TRUNCATE bench_app.follows;
DELETE FROM pdb_mapped_change_log;
INSTALL

B2_MS=$(docker exec -i "$CONTAINER" psql -U postgres -d "$DB" -tAc "
DO \$run\$
DECLARE t0 TIMESTAMPTZ; t1 TIMESTAMPTZ;
BEGIN
    t0 := clock_timestamp();
    INSERT INTO bench_app.follows(follower_id, followee_id)
    SELECT (random()*999+1)::bigint, (random()*999+1)::bigint
    FROM generate_series(1, $ROWS)
    ON CONFLICT DO NOTHING;
    t1 := clock_timestamp();
    RAISE NOTICE '%', extract(epoch from (t1-t0))*1000;
END \$run\$;
" 2>&1 | grep -oE '[0-9]+\.[0-9]+' | tail -1)
echo "With trigger INSERT: ${B2_MS} ms for $ROWS rows"

CHANGELOG_COUNT=$(docker exec "$CONTAINER" psql -U postgres -d "$DB" -tAc \
    "SELECT count(*) FROM pdb_mapped_change_log;" | tr -d ' ')
echo "Changelog rows captured: $CHANGELOG_COUNT (sanity: should be > 0)"

# ----------------------------------------------------------------------------
# Report
# ----------------------------------------------------------------------------
echo ""
echo "============================================================================="
echo "RESULTS"
echo "============================================================================="
B1_RPS=$(awk "BEGIN { printf \"%.0f\", $ROWS / ($B1_MS / 1000) }")
B2_RPS=$(awk "BEGIN { printf \"%.0f\", $ROWS / ($B2_MS / 1000) }")
OVERHEAD_PCT=$(awk "BEGIN { printf \"%.1f\", ($B2_MS - $B1_MS) / $B1_MS * 100 }")
OVERHEAD_US=$(awk "BEGIN { printf \"%.1f\", ($B2_MS - $B1_MS) * 1000 / $ROWS }")

printf "Baseline:         %10s ms total | %10s rows/sec\n" "$B1_MS" "$B1_RPS"
printf "With trigger:     %10s ms total | %10s rows/sec\n" "$B2_MS" "$B2_RPS"
printf "Overhead:         %10s%% | %10s us/row\n" "$OVERHEAD_PCT" "$OVERHEAD_US"
printf "Changelog rows:   %10s\n" "$CHANGELOG_COUNT"
