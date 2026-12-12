#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# The per-Expand SPI plan cache: per-pattern wall-clock with the cache on
# against plexaridb.expand_force_path='dynamic' (no cache).
#
# Companion to bench/micro/bench_expand_cache_shape_distribution.sh
# (the shape distribution measurement).
#
# Workload: 5 closure-heavy patterns inspired by real LDBC-adjacent
# use cases (entity resolution, RAG path validation, customer-360 link
# check, fraud ring expansion, recommendation neighbor scoring).  These
# are the patterns the per-Expand cache, with its parameterized
# closures, targets.
#
# For each pattern:
#   - Warm: 5 calls (build + warm cache)
#   - Hot:  20 calls in cache-on mode, 20 calls in forced-dynamic mode
#   - Report median wall-clock (more robust than mean to container
#     scheduler noise)
#
# Output: per-pattern markdown table on stdout + summary line.
#
# Usage: ./bench/micro/bench_expand_cache_perf.sh

set +e

CONTAINER="${PDB_CONTAINER:-plexaridb-dev}"
LABEL_PREFIX="ECPERF_$$"
HOT_RUNS="${HOT_RUNS:-20}"

run_psql() {
    docker exec -i "$CONTAINER" gosu postgres psql -d plexaridb -v ON_ERROR_STOP=0 "$@"
}

echo "=== Rung 1 M5 (lightweight): cache-on vs forced-dynamic per-pattern timing ==="
echo "Container: $CONTAINER"
echo "Label prefix: $LABEL_PREFIX"
echo "Hot runs per mode per pattern: $HOT_RUNS"
echo ""

# Cleanup
run_psql -c "
DELETE FROM pdb_edges WHERE from_node IN (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['${LABEL_PREFIX}_Person', '${LABEL_PREFIX}_Account']);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['${LABEL_PREFIX}_Person', '${LABEL_PREFIX}_Account'];
" > /dev/null 2>&1

# Build a slightly larger graph than the shape-distribution bench: 200
# Persons, ~800 KNOWS edges,
# 100 Accounts, ~300 OWNS edges.  Big enough that timing differences
# between cache and dynamic show up above noise floor.
echo "Loading synthetic graph (200 Persons, ~800 KNOWS, 100 Accounts, ~300 OWNS)..."
run_psql -q <<EOF > /dev/null 2>&1
DO \$\$
DECLARE
    i int;
    j int;
    p2 int;
    a int;
BEGIN
    FOR i IN 1..200 LOOP
        PERFORM pdb_cypher('CREATE (p:${LABEL_PREFIX}_Person {id: ' || i || ', name: "P' || i || '"})');
    END LOOP;

    FOR i IN 1..200 LOOP
        FOR j IN 1..4 LOOP
            p2 := ((i + j * 7) % 200) + 1;
            IF p2 != i THEN
                PERFORM pdb_cypher('MATCH (a:${LABEL_PREFIX}_Person {id: ' || i || '}), (b:${LABEL_PREFIX}_Person {id: ' || p2 || '}) CREATE (a)-[:${LABEL_PREFIX}_KNOWS]->(b)');
            END IF;
        END LOOP;
    END LOOP;

    FOR i IN 1..100 LOOP
        PERFORM pdb_cypher('CREATE (a:${LABEL_PREFIX}_Account {id: ' || (1000 + i) || '})');
    END LOOP;

    FOR i IN 1..200 LOOP
        FOR j IN 1..2 LOOP
            a := 1000 + ((i + j * 13) % 100) + 1;
            PERFORM pdb_cypher('MATCH (p:${LABEL_PREFIX}_Person {id: ' || i || '}), (a:${LABEL_PREFIX}_Account {id: ' || a || '}) CREATE (p)-[:${LABEL_PREFIX}_OWNS]->(a)');
        END LOOP;
    END LOOP;
END;
\$\$;
EOF

echo "Graph loaded.  Measuring..."
echo ""

# A pattern is a parameterized Cypher template: $aid and $bid are
# Cypher params (passed via pdb_cypher's JSONB params arg) so the
# query text stays constant across iterations.  This is how real
# production Cypher gets called (parameterized, not concatenated),
# and is the workload shape the per-Expand cache is designed for —
# every iteration hits both the Cypher plan cache AND the per-Expand
# SPI plan cache, isolating the per-Expand contribution.
#
# Without this, varying literals in the query text would force a
# Cypher-level reparse on every call, dwarfing any per-Expand savings.
declare -a PATTERNS=(
    # name|cypher_template
    "closure_RIGHT_friend|MATCH (a:${LABEL_PREFIX}_Person {id: \$aid}), (b:${LABEL_PREFIX}_Person {id: \$bid}) MATCH (a)-[:${LABEL_PREFIX}_KNOWS]->(b) RETURN b.id"
    "closure_BOTH_friend|MATCH (a:${LABEL_PREFIX}_Person {id: \$aid}), (b:${LABEL_PREFIX}_Person {id: \$bid}) MATCH (a)-[:${LABEL_PREFIX}_KNOWS]-(b) RETURN b.id"
    "closure_RIGHT_owns|MATCH (a:${LABEL_PREFIX}_Person {id: \$aid}), (b:${LABEL_PREFIX}_Account {id: \$bid}) MATCH (a)-[:${LABEL_PREFIX}_OWNS]->(b) RETURN b.id"
    "noclosure_BOTH_friend|MATCH (a:${LABEL_PREFIX}_Person {id: \$aid}) MATCH (a)-[:${LABEL_PREFIX}_KNOWS]-(b:${LABEL_PREFIX}_Person) RETURN b.id LIMIT 5"
    "noclosure_BOTH_owns|MATCH (a:${LABEL_PREFIX}_Person {id: \$aid}) MATCH (a)-[:${LABEL_PREFIX}_OWNS]-(b:${LABEL_PREFIX}_Account) RETURN b.id LIMIT 5"
)

# Build the timing harness as a single SQL script run in one psql session
# (per-backend cache state stays consistent).  For each pattern, we time
# HOT_RUNS calls in 'auto' mode then HOT_RUNS in 'dynamic' mode.  psql
# \timing reports per-statement ms; we extract median client-side.

build_calls() {
    local template="$1"
    local mode="$2"
    local label="$3"
    local i src dst

    echo "SET plexaridb.expand_force_path = '$mode';"
    echo "SELECT pdb_expand_cache_clear();"
    # 5 warmup iterations (no timing capture).  Same template, varying
    # JSONB params — populates both the Cypher plan cache and the
    # per-Expand SPI cache.
    echo "\\timing off"
    for ((i = 0; i < 5; i++)); do
        src=$((1 + i))
        dst=$((1 + ((i * 31 + 7) % 200)))
        echo "SELECT count(*) FROM pdb_cypher('${template}', '{\"aid\": ${src}, \"bid\": ${dst}}'::jsonb);"
    done
    # Hot runs with timing.  Use \echo so the marker actually reaches
    # the output stream — bare SQL comments don't echo.
    echo "\\timing on"
    for ((i = 0; i < HOT_RUNS; i++)); do
        src=$((1 + ((i * 13 + 3) % 200)))
        dst=$((1 + ((i * 23 + 11) % 200)))
        echo "\\echo MARK_${label}_${i}"
        echo "SELECT count(*) FROM pdb_cypher('${template}', '{\"aid\": ${src}, \"bid\": ${dst}}'::jsonb);"
    done
    echo "\\timing off"
    echo "SELECT '$label' AS pattern, '$mode' AS mode, pdb_expand_cache_stats();"
}

# Compute median of a numeric list (one per line)
median() {
    sort -n | awk '
        { a[NR] = $1 }
        END {
            n = NR
            if (n == 0) { print "0"; exit }
            if (n % 2) print a[(n + 1) / 2]
            else print (a[n / 2] + a[n / 2 + 1]) / 2
        }
    '
}

# Header
printf "| Pattern | Auto median (ms) | Dynamic median (ms) | Speedup | Cache hits/builds |\n"
printf "|---|---:|---:|---:|---|\n"

# Run each pattern; capture timing per mode; compute medians.
for entry in "${PATTERNS[@]}"; do
    name="${entry%%|*}"
    template="${entry#*|}"

    sql=$(
        build_calls "$template" "auto"    "${name}_auto"
        build_calls "$template" "dynamic" "${name}_dynamic"
    )

    out=$(echo "$sql" | run_psql 2>&1)

    # Extract per-call timing (psql \timing prints "Time: XXXXX.YYY ms")
    # The MARK_<name>_<mode>_<i> markers from \echo delimit which mode's
    # call each timing line belongs to.
    auto_times=$(echo "$out" | awk '
        /^MARK_.*_auto_/     { capture = 1; next }
        /^MARK_.*_dynamic_/  { capture = 0; next }
        capture && /^Time: / { gsub(/Time: |ms/, "", $0); print $0 + 0 }
    ')
    dyn_times=$(echo "$out" | awk '
        /^MARK_.*_dynamic_/  { capture = 1; next }
        /^MARK_.*_auto_/     { capture = 0; next }
        capture && /^Time: / { gsub(/Time: |ms/, "", $0); print $0 + 0 }
    ')

    auto_med=$(echo "$auto_times" | median)
    dyn_med=$(echo "$dyn_times"  | median)

    # Speedup: dynamic / auto.  >1.0 means the cached run took less time.
    speedup=$(awk -v a="$auto_med" -v d="$dyn_med" 'BEGIN { if (a > 0) printf "%.2fx", d/a; else print "n/a" }')

    # Final cache stats line for the auto run (printed last in build_calls)
    cache_summary=$(echo "$out" | awk -v p="$name" '
        $0 ~ p"_auto" && /pdb_expand_cache_stats/ { found = 1 }
        found && /hits/ {
            match($0, /\{[^}]*\}/, m)
            print m[0]
            exit
        }
    ' | sed -E 's/.*"hits": ([0-9]+).*"builds": ([0-9]+).*"misses": ([0-9]+).*"entries": ([0-9]+).*/h=\1 b=\2 m=\3 e=\4/')

    printf "| %s | %.3f | %.3f | %s | %s |\n" \
        "$name" "$auto_med" "$dyn_med" "$speedup" "$cache_summary"
done

echo ""
echo "=== Cleanup ==="
run_psql -c "
DELETE FROM pdb_edges WHERE from_node IN (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['${LABEL_PREFIX}_Person', '${LABEL_PREFIX}_Account']);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['${LABEL_PREFIX}_Person', '${LABEL_PREFIX}_Account'];
" > /dev/null 2>&1

echo ""
echo "=== Interpretation ==="
echo "  Auto median  : wall-clock per call with cache enabled."
echo "  Dynamic median: wall-clock per call with cache forced off (parses SQL each call)."
echo "  Speedup      : dynamic / auto.  Cache adds value when >1.05x."
echo "  Cache hits   : confirms the cache fired (h ≥ HOT_RUNS - 1 means warmup built + all hot calls hit)."
echo ""
echo "  Note: synthetic graph (200 Persons / 100 Accounts) is small.  Per-call"
echo "  totals are dominated by Cypher parser, planner, and surrounding"
echo "  Postgres overhead — the cache trims the per-Expand parse/plan slice"
echo "  specifically.  Larger graphs amplify the cache's win on the Expand"
echo "  step but other overheads stay constant."
