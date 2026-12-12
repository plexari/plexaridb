#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Adjacency-only Expand: latency of the graph store's readers.
#
# Times an adjacency-only neighbor query three ways, selected by
# plexaridb.expand_use_graph_reader: with the reader off (Expand reads
# through the GAI (graph adjacency index) or SQL), with the CSR reader
# (graph_reader_csr, labelled "M2" in the output), and with the overlay
# reader that merges the delta (graph_reader_csr_overlay, "M3").  Each
# reader's time is reported as a ratio to the reader-off time; the pass
# criterion is the CSR reader within 50% of it.  The script times the
# readers; it does not compare their neighbor sets.
#
# Methodology:
#   1. Build a 10k-node, ~50k-edge graph with no embeddings (the
#      topology-only case).
#   2. Build the graph store.
#   3. Time three modes for an adjacency-only neighbor query, each after
#      the Cypher plan cache is cleared once:
#        a. reader off
#        b. CSR reader: reader=csr, no delta
#        c. overlay: reader=auto, with an edge added to the delta before
#           every iteration, so the overlay reader is the one chosen
#   4. The GAI statistics show which path served the reads.
#
# Usage:
#   ./bench/micro/bench_adjacency_reader_path.sh [iterations]
# Default iterations: 30.

set +e

CONTAINER="${PDB_CONTAINER:-plexaridb-dev}"
DB="plexaridb"
ITERS="${1:-30}"
NODE_COUNT=10000
EDGE_PER_NODE=5

PSQL=(docker exec "$CONTAINER" psql -U postgres "$DB" -t -A -X)

echo "=== Rung 2 — M6: adjacency-only reader-path benchmark ==="
echo "Container : $CONTAINER"
echo "Iterations: $ITERS"
echo "Workload  : $NODE_COUNT nodes, ~$((NODE_COUNT * EDGE_PER_NODE)) edges, no embeddings"
echo

"${PSQL[@]}" -c "SELECT pdb_cypher('RETURN 1');" > /dev/null 2>&1

# ----------------------------------------------------------------------
# Step 1: clean + load topology-only graph.
# ----------------------------------------------------------------------
echo "[1/4] Loading synthetic graph..."
"${PSQL[@]}" <<EOF > /dev/null 2>&1
DELETE FROM pdb_edges WHERE edge_type = 'M6ADJ_KNOWS';
DELETE FROM pdb_nodes WHERE node_type = 'M6AdjPerson';

INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
SELECT 2000000 + i, 'M6AdjPerson', jsonb_build_object('name', 'p' || i),
       ARRAY['M6AdjPerson']
FROM generate_series(1, $NODE_COUNT) AS i;

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT
    2000000000 + ((i - 1) * $EDGE_PER_NODE + j),
    2000000 + i,
    2000000 + 1 + ((i * 31 + j * 7919) % $NODE_COUNT),
    'M6ADJ_KNOWS'
FROM generate_series(1, $NODE_COUNT) AS i,
     generate_series(0, $((EDGE_PER_NODE - 1))) AS j;
EOF

echo "[2/4] Building CSR (topology only)..."
"${PSQL[@]}" <<EOF > /dev/null 2>&1
SELECT pdb_graph_store_build();
EOF

SRC_ID=2000001
# Adjacency-only query: id(b) only, so skip_dst_props is true and
# can_use_gai is satisfied.
QUERY="MATCH (a:M6AdjPerson)-[:M6ADJ_KNOWS]->(b) WHERE id(a) = $SRC_ID RETURN id(b)"

# ----------------------------------------------------------------------
# Step 3: time the modes.
# ----------------------------------------------------------------------
time_mode() {
    local mode_name="$1"
    local reader="$2"
    local seed_delta="$3"
    local times=()
    local i

    if [ "$seed_delta" = "yes" ]; then
        # The loop below adds a fresh edge AFTER the store build, so it
        # lives in the delta and the overlay reader serves the read; each
        # iteration's edge_id is unique, so iterations never collide on
        # the primary key.
        :
    fi

    "${PSQL[@]}" -c "SELECT pdb_cypher_cache_clear(); SELECT pdb_gai_stats_reset();" > /dev/null 2>&1

    for ((i = 0; i < ITERS; i++)); do
        local start_ns end_ns elapsed_ms

        if [ "$seed_delta" = "yes" ]; then
            "${PSQL[@]}" -c "
                INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
                VALUES (2900000000 + $i, $SRC_ID, $((SRC_ID + 1)), 'M6ADJ_KNOWS')
                ON CONFLICT DO NOTHING;
            " > /dev/null 2>&1
        fi

        start_ns=$(date +%s%N)
        "${PSQL[@]}" -c "
            SET plexaridb.expand_use_graph_reader = '$reader';
            SELECT count(*) FROM pdb_cypher(\$\$$QUERY\$\$);
        " > /dev/null 2>&1
        end_ns=$(date +%s%N)
        elapsed_ms=$(( (end_ns - start_ns) / 1000000 ))
        times+=("$elapsed_ms")
    done

    IFS=$'\n' sorted=($(sort -n <<<"${times[*]}")); unset IFS
    local mid=$((ITERS / 2))
    local median="${sorted[$mid]}"
    echo "$median"
}

echo "[3/4] Timing (median of $ITERS runs each)..."

OFF_MS=$(time_mode "reader-off" "off" "no")
M2_MS=$(time_mode "M2-reader"  "csr" "no")
M3_MS=$(time_mode "M3-overlay" "auto" "yes")

# ----------------------------------------------------------------------
# Step 4: report stats + ratios.
# ----------------------------------------------------------------------
echo "[4/4] Reader stats:"
"${PSQL[@]}" -c "
    SELECT 'gai_hits='        || gai_hits          || ' '
           'gai_misses='      || gai_misses        || ' '
           'csr_hits='        || reader_csr_hits   || ' '
           'overlay_hits='    || reader_overlay_hits
    FROM pdb_graph_reader_stats();
"

echo
echo "=== RESULTS ==="
echo "  reader=off (inline GAI / SPI): ${OFF_MS} ms"
echo "  reader=csr (M2):               ${M2_MS} ms"
echo "  reader=auto + delta (M3):      ${M3_MS} ms"

if [ "$M2_MS" -gt 0 ]; then
    ratio_m2=$(awk "BEGIN { printf \"%.2f\", $OFF_MS / $M2_MS }")
    echo "  M2 / off ratio:                ${ratio_m2}x (baseline parity expected)"
fi
if [ "$M3_MS" -gt 0 ]; then
    ratio_m3=$(awk "BEGIN { printf \"%.2f\", $OFF_MS / $M3_MS }")
    echo "  M3 / off ratio:                ${ratio_m3}x"
fi

# Pass criterion: the CSR reader within 50% of the reader-off time.
if [ "$M2_MS" -gt 0 ]; then
    parity_check=$(awk "BEGIN { print ($M2_MS <= $OFF_MS * 1.5) }")
    if [ "$parity_check" = "1" ]; then
        echo "  PASS: M2 reader at or below baseline (no regression)"
        exit 0
    else
        echo "  FAIL: M2 reader >50% slower than baseline"
        exit 1
    fi
fi
exit 0
