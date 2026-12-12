#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Baseline benchmarks for graph views over the store, the projection
# store and the property filter.
#
# Establishes wall-clock baselines for:
#   - Projection build cost (SPI scan + reverse CSR + atomic publish)
#   - Read hot path (cache hit on shmem-registry generation counter)
#   - Algorithm cost (PageRank, WCC, Degree) on the disk-backed CSR
#   - Property-filter view construction overhead
#
# At three scales: 1K, 10K, 100K nodes / ~edge_factor edges.
#
# Output is a parseable summary table; keep it to track the baseline.
set +e

DB="plexaridb"
SCALES=(1000 10000 100000)
EDGE_FACTOR=10  # ~10x edges per node

PASS=0
FAIL=0
declare -A RESULTS

run_sql() {
    docker exec plexaridb-dev psql -U postgres -d "$DB" -tAc "$1" 2>/dev/null | sed '/^$/d'
}

# Run a SQL statement N times; print average wall-clock ms.
# Uses RAISE NOTICE so we need to keep stderr.
time_sql_ms() {
    local stmt="$1"
    local n="${2:-1}"
    local out
    out=$(docker exec plexaridb-dev psql -U postgres -d "$DB" -tAc "
        DO \$\$
        DECLARE
            i int;
            t0 timestamp;
            t1 timestamp;
            ms double precision;
        BEGIN
            t0 := clock_timestamp();
            FOR i IN 1..$n LOOP
                PERFORM ($stmt);
            END LOOP;
            t1 := clock_timestamp();
            ms := EXTRACT(epoch FROM (t1 - t0)) * 1000.0 / $n;
            RAISE NOTICE 'AVG_MS=%', ms;
        END;
        \$\$;
    " 2>&1)
    echo "$out" | sed -n 's/.*AVG_MS=\([0-9.]*\).*/\1/p' | head -1
}

note() { echo "  $*"; }
check_ge() {
    local desc="$1" min="$2" actual="$3"
    if awk "BEGIN{exit !($actual >= $min)}"; then
        echo "PASS: $desc (got $actual, expected >= $min)"
        PASS=$((PASS + 1))
    else
        echo "FAIL: $desc (got $actual, expected >= $min)"
        FAIL=$((FAIL + 1))
    fi
}

cleanup_scale() {
    local lo="$1" hi="$2"
    run_sql "
    SELECT pdb_projection_drop('bench_phase7') FROM pdb_projection_list() WHERE name = 'bench_phase7';
    DELETE FROM pdb_edges WHERE edge_id BETWEEN $lo AND $hi;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN $lo AND $hi;
    " > /dev/null
}

seed_graph() {
    local scale="$1"
    # ID range: 9_000_000 + scale_offset .. 9_000_000 + scale_offset + scale
    # (scale_offset just keeps each run's IDs disjoint from any leftover state)
    local base=9000000
    local lo=$((base + 1))
    local hi=$((base + scale))
    local edge_count=$((scale * EDGE_FACTOR))

    cleanup_scale "$lo" "$((hi + edge_count))"

    note "Seeding $scale nodes, ~$edge_count edges (Bench$scale)"

    # Bulk insert nodes
    run_sql "
        INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
        SELECT
            $base + g,
            'Bench$scale',
            ARRAY['Bench$scale'],
            jsonb_build_object(
                'status', CASE WHEN g % 3 = 0 THEN 'inactive' ELSE 'active' END,
                'score',  (g % 100)::float8 / 100.0
            )
        FROM generate_series(1, $scale) AS g;
    " > /dev/null

    # Bulk insert edges with random-looking sources/targets within range,
    # using a deterministic seeded function so runs are reproducible.
    run_sql "
        INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, weight)
        SELECT
            $((base * 2)) + g,
            $base + 1 + (g % $scale),
            $base + 1 + ((g * 7919) % $scale),
            CASE WHEN g % 5 = 0 THEN 'B_OWNS' ELSE 'B_FOLLOWS' END,
            ((g % 10) + 1)::float8 / 10.0
        FROM generate_series(1, $edge_count) AS g
        WHERE $base + 1 + (g % $scale) <> $base + 1 + ((g * 7919) % $scale);
    " > /dev/null

    # Rebuild the graph store so graphview_default() (used by the
    # property filter) sees the seeded nodes. Without this the filter's
    # intersection with base->get_all_nodes() is mostly empty.
    run_sql "SELECT pdb_graph_store_build();" > /dev/null
}

bench_scale() {
    local scale="$1"

    echo ""
    echo "=== Scale: $scale nodes ==="

    seed_graph "$scale"

    # 1. Build cost — single run, time the create
    local build_ms
    build_ms=$(time_sql_ms "pdb_projection_create('bench_phase7', '{\"node_types\":\"Bench$scale\"}'::jsonb)" 1)
    RESULTS["${scale}_build_ms"]="$build_ms"
    note "build_ms = $build_ms"

    # 2. Persistent read — node_count is one atomic-cmp + cached read
    # Average over 1000 calls (so the per-call cost is in the noise floor)
    local node_count=$(run_sql "SELECT pdb_projection_node_count_persistent('bench_phase7')")
    local read_us
    read_us=$(time_sql_ms "pdb_projection_node_count_persistent('bench_phase7')" 1000)
    # Convert ms to µs for readability
    read_us=$(awk "BEGIN{printf \"%.3f\", $read_us * 1000.0}")
    RESULTS["${scale}_read_us"]="$read_us"
    note "read_us  = $read_us µs (node_count=$node_count)"

    # 3. Algorithm cost — PageRank (default 20 iter)
    local pr_ms
    pr_ms=$(time_sql_ms "(SELECT count(*) FROM pdb_mem_project_pagerank('bench_phase7'))" 1)
    RESULTS["${scale}_pr_ms"]="$pr_ms"
    note "pagerank_ms = $pr_ms"

    # 4. Algorithm cost — WCC
    local wcc_ms
    wcc_ms=$(time_sql_ms "(SELECT count(*) FROM pdb_mem_project_wcc('bench_phase7'))" 1)
    RESULTS["${scale}_wcc_ms"]="$wcc_ms"
    note "wcc_ms      = $wcc_ms"

    # 5. Algorithm cost — Degree (forward-only iteration; should be cheapest)
    local deg_ms
    deg_ms=$(time_sql_ms "(SELECT count(*) FROM pdb_mem_project_degree('bench_phase7', 'out'))" 1)
    RESULTS["${scale}_deg_ms"]="$deg_ms"
    note "degree_ms   = $deg_ms"

    # 6. Property-filter view — node-allowlist construction + count.
    #    Forces an SPI scan so we measure the filter's setup overhead.
    local filt_ms
    filt_ms=$(time_sql_ms "pdb_graphview_filter_node_count('{\"node\":{\"property\":\"status\",\"op\":\"=\",\"value\":\"active\"}}'::jsonb)" 1)
    RESULTS["${scale}_filter_ms"]="$filt_ms"
    note "filter_ms   = $filt_ms"

    # Sanity: filtered count should equal ~2/3 of nodes (status='active' for g%3 != 0)
    local active_n=$(run_sql "SELECT pdb_graphview_filter_node_count('{\"node\":{\"property\":\"status\",\"op\":\"=\",\"value\":\"active\"}}'::jsonb)")
    local expected_min=$((scale * 6 / 10))
    check_ge "filter_count plausible (active ≈ 2/3 of $scale)" "$expected_min" "$active_n"

    # Cleanup
    local base=9000000
    cleanup_scale "$((base + 1))" "$((base + scale + scale * EDGE_FACTOR))"
}

echo "=== Phase 7 baseline benchmarks ==="
note "Date: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
note "Container: plexaridb-dev"
note "Scales: ${SCALES[*]}"

for s in "${SCALES[@]}"; do
    bench_scale "$s"
done

echo ""
echo "=== Summary ==="
printf "%-10s %-10s %-12s %-10s %-10s %-10s %-12s\n" \
    "scale" "build_ms" "read_us" "pr_ms" "wcc_ms" "deg_ms" "filter_ms"
for s in "${SCALES[@]}"; do
    printf "%-10s %-10s %-12s %-10s %-10s %-10s %-12s\n" \
        "$s" \
        "${RESULTS[${s}_build_ms]:--}" \
        "${RESULTS[${s}_read_us]:--}" \
        "${RESULTS[${s}_pr_ms]:--}" \
        "${RESULTS[${s}_wcc_ms]:--}" \
        "${RESULTS[${s}_deg_ms]:--}" \
        "${RESULTS[${s}_filter_ms]:--}"
done

echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="
if [ "$FAIL" -gt 0 ]; then
    exit 1
fi
