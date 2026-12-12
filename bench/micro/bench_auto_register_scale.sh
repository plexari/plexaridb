#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# ============================================================================
# Mapped-graph auto_register scale bench
#
# Checks that pdb_mapped_graph_auto_register's cost per source row
# grows slowly, with no cliff, across 100K, 500K and 1M source rows.
# The scenario: a schema with 3 related
# tables (users, orders, items) with FKs between them; auto_register
# discovers the FKs and turns them into edges in a single call.
#
# What we measure:
#   - Time for auto_register to complete (includes all sync_nodes + sync_edges)
#   - Resulting node/edge counts
#   - Per-row cost (ms / row)
#
# Why this matters: this is the customer-facing onboarding path. If it
# wedges at 100K or its per-row cost climbs steeply with scale, customers
# can't load real data.  The per-edge costs to watch are sync_edges'
# trigger overhead and its planner statistics.  Index builds dominate,
# so the per-row cost should grow about as log N does.
#
# Usage:
#   ./bench/micro/bench_auto_register_scale.sh [scale]
#       scale = 100000 (default), 500000, 1000000, or "all"
# ============================================================================
set +e

SCALE="${1:-100000}"
CONTAINER="${PDB_CONTAINER:-plexaridb-dev}"
DB="bench_autoreg"

run_one_scale() {
    local rows=$1
    echo ""
    echo "=== auto_register @ $rows users / $rows orders / $rows items ==="

    docker exec "$CONTAINER" psql -U postgres -tAc \
        "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname='$DB' AND pid <> pg_backend_pid();" \
        >/dev/null 2>&1
    docker exec "$CONTAINER" psql -U postgres -c "DROP DATABASE IF EXISTS $DB WITH (FORCE);" >/dev/null
    docker exec "$CONTAINER" psql -U postgres -c "CREATE DATABASE $DB;" >/dev/null
    docker exec "$CONTAINER" psql -U postgres -d "$DB" -c "CREATE EXTENSION plexaridb;" >/dev/null

    docker exec -i "$CONTAINER" psql -U postgres -d "$DB" >/dev/null <<SQL
SET search_path = plexaridb, public;
CREATE SCHEMA app;
CREATE TABLE app.users  (id BIGINT PRIMARY KEY, name TEXT);
CREATE TABLE app.orders (id BIGINT PRIMARY KEY, user_id BIGINT REFERENCES app.users(id), placed_at TIMESTAMPTZ DEFAULT NOW());
CREATE TABLE app.items  (id BIGINT PRIMARY KEY, order_id BIGINT REFERENCES app.orders(id), sku TEXT);

INSERT INTO app.users  SELECT i, 'u'||i FROM generate_series(1, $rows) i;
INSERT INTO app.orders SELECT i, ((i % $rows) + 1) FROM generate_series(1, $rows) i;
INSERT INTO app.items  SELECT i, ((i % $rows) + 1), 'sku'||i FROM generate_series(1, $rows) i;
ANALYZE app.users; ANALYZE app.orders; ANALYZE app.items;
SQL

    local start_ms=$(date +%s%3N)
    local result=$(docker exec "$CONTAINER" psql -U postgres -d "$DB" -tAc \
        "SET search_path = plexaridb, public;
         SELECT total_tables, total_fks, total_nodes, total_edges
         FROM pdb_mapped_graph_auto_register('autograph', ARRAY['app']);" 2>&1)
    local end_ms=$(date +%s%3N)
    local elapsed=$((end_ms - start_ms))
    local per_row_us=$(( elapsed * 1000 / (rows * 3) ))

    echo "  tables/fks/nodes/edges:  $result"
    echo "  elapsed:                 ${elapsed} ms"
    echo "  per-row cost:            ~${per_row_us} µs (across $((rows*3)) source rows)"

    docker exec "$CONTAINER" psql -U postgres -c "DROP DATABASE IF EXISTS $DB WITH (FORCE);" >/dev/null
}

if [ "$SCALE" = "all" ]; then
    for r in 100000 500000 1000000; do
        run_one_scale $r
    done
else
    run_one_scale $SCALE
fi
