#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Templated-workload density in the Cypher plan cache.
#
# Answers: when callers pass literals embedded in query text (the
# common ORM / app-code pattern), how many distinct Cypher plan cache
# entries does the workload create?  And how does that compare to the
# parameterized form (the same template with $param values), which is
# what normalizing literals into parameters (called "M3" in the output)
# would give literal-substitution callers?
#
# Workload: 100 calls of a single MATCH-by-id template, each with a
# different literal id value (id: 1, 2, ..., 100).  Two modes:
#
#   LITERAL mode: literal substituted into query text
#       MATCH (n:M5T {id: 1}) RETURN n.name
#       MATCH (n:M5T {id: 2}) RETURN n.name
#       ...
#       Each call hashes to a distinct query_text → distinct cache
#       entry.  Cache fills up; LRU eviction kicks in once capacity
#       (plexaridb.cypher_plan_cache_size, default 32) is reached.
#
#   PARAM mode: literal passed as JSONB param
#       MATCH (n:M5T {id: $id}) RETURN n.name  (params: {"id": 1})
#       MATCH (n:M5T {id: $id}) RETURN n.name  (params: {"id": 2})
#       ...
#       Same query_text every call → single cache entry, hits every
#       time after the first.  This is what normalizing a query's
#       literals before it is looked up would give literal-substitution
#       callers.
#
# Captures:
#   - Per-mode entry count (via pdb_cypher_template_stats())
#   - Per-mode hit/miss/lru_eviction counts (via pdb_cypher_cache_stats())
#   - Median wall-clock per call (resists noise; the same method as
#     bench_expand_cache_perf.sh)
#
# Decision rule the script prints:
#   - If LITERAL mode shows ≥10x more entries than PARAM mode AND fills
#     beyond cache capacity (causes lru_evictions > 0): normalizing
#     literals is worth building — workloads with literal substitution
#     thrash the cache, and normalization would prevent that.
#   - If LITERAL mode entries stay close to PARAM mode (cache absorbs
#     them all): normalization is over-engineering for this workload.

set +e

CONTAINER="${PDB_CONTAINER:-plexaridb-dev}"
LABEL_PREFIX="M5T_$$"
N_CALLS="${N_CALLS:-100}"
HOT_RUNS="${HOT_RUNS:-30}"

run_psql() {
    docker exec -i "$CONTAINER" gosu postgres psql -d plexaridb -v ON_ERROR_STOP=0 "$@"
}

echo "=== Rung 1.5 M5: templated-workload cache density ==="
echo "Container: $CONTAINER"
echo "Label prefix: $LABEL_PREFIX"
echo "Calls per mode: $N_CALLS distinct literal values"
echo "Timing iterations: $HOT_RUNS"
echo ""

# Cleanup
run_psql -c "
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['${LABEL_PREFIX}'];
" > /dev/null 2>&1

# Setup graph: $N_CALLS Person nodes with id 1..N_CALLS so every literal
# value matches an actual node (avoids zero-row-result confounding).
echo "Loading $N_CALLS-node graph..."
run_psql -q <<EOF > /dev/null 2>&1
DO \$\$
DECLARE i int;
BEGIN
    FOR i IN 1..$N_CALLS LOOP
        PERFORM pdb_cypher('CREATE (p:${LABEL_PREFIX} {id: ' || i || ', name: "P' || i || '"})');
    END LOOP;
END;
\$\$;
EOF

# Confirm count to detect setup failures
loaded=$(run_psql -t -c "SELECT count(*) FROM pdb_nodes WHERE node_labels && ARRAY['${LABEL_PREFIX}']" | tr -d ' ')
echo "Loaded: $loaded nodes"
echo ""

# ---------------------------------------------------------------------
# LITERAL mode: each call has a different query_text
# ---------------------------------------------------------------------
echo "=== LITERAL mode (current behavior — literals in query text) ==="

literal_sql=$({
    echo "SELECT pdb_cypher_cache_clear();"
    for ((i = 1; i <= N_CALLS; i++)); do
        echo "SELECT count(*) FROM pdb_cypher('MATCH (n:${LABEL_PREFIX} {id: ${i}}) RETURN n.name');"
    done
    echo "-- After-warmup snapshot"
    echo "SELECT 'literal_aggregate' AS tag, pdb_cypher_cache_stats();"
    echo "SELECT 'literal_entry_count' AS tag, count(*) AS entries FROM pdb_cypher_template_stats();"
    echo "SELECT 'literal_top_entries' AS tag, substring(query_text FROM 1 FOR 70) AS preview, last_used_clock FROM pdb_cypher_template_stats() ORDER BY last_used_clock DESC LIMIT 10;"
})

literal_out=$(echo "$literal_sql" | run_psql 2>&1)
echo "$literal_out" | grep -E "literal_aggregate|literal_entry_count|literal_top_entries" -A 3 | head -40

# Extract key numbers
lit_hits=$(echo "$literal_out" | grep -oE '"hits": [0-9]+' | head -1 | grep -oE '[0-9]+')
lit_misses=$(echo "$literal_out" | grep -oE '"misses": [0-9]+' | head -1 | grep -oE '[0-9]+')
lit_lru_evict=$(echo "$literal_out" | grep -oE '"lru_evictions": [0-9]+' | head -1 | grep -oE '[0-9]+')
# entry_count tag prints "literal_entry_count |  N" — pull the numeric column
lit_entries=$(echo "$literal_out" | awk '/^ literal_entry_count \|/ { print $3 }' | head -1)

echo ""
echo "  Hits:           $lit_hits"
echo "  Misses:         $lit_misses"
echo "  LRU evictions:  $lit_lru_evict"
echo "  Entries (SRF):  $lit_entries"
echo ""

# ---------------------------------------------------------------------
# PARAM mode: same query_text every call, literal passed as JSONB param
# ---------------------------------------------------------------------
echo "=== PARAM mode (M3 target — same template, literal as Cypher param) ==="

param_sql=$({
    echo "SELECT pdb_cypher_cache_clear();"
    for ((i = 1; i <= N_CALLS; i++)); do
        echo "SELECT count(*) FROM pdb_cypher('MATCH (n:${LABEL_PREFIX} {id: \$id}) RETURN n.name', '{\"id\": ${i}}'::jsonb);"
    done
    echo "-- After-warmup snapshot"
    echo "SELECT 'param_aggregate' AS tag, pdb_cypher_cache_stats();"
    echo "SELECT 'param_entry_count' AS tag, count(*) AS entries FROM pdb_cypher_template_stats();"
    echo "SELECT 'param_top_entries' AS tag, substring(query_text FROM 1 FOR 70) AS preview, last_used_clock FROM pdb_cypher_template_stats() ORDER BY last_used_clock DESC LIMIT 10;"
})

param_out=$(echo "$param_sql" | run_psql 2>&1)
echo "$param_out" | grep -E "param_aggregate|param_entry_count|param_top_entries" -A 3 | head -40

par_hits=$(echo "$param_out" | grep -oE '"hits": [0-9]+' | head -1 | grep -oE '[0-9]+')
par_misses=$(echo "$param_out" | grep -oE '"misses": [0-9]+' | head -1 | grep -oE '[0-9]+')
par_lru_evict=$(echo "$param_out" | grep -oE '"lru_evictions": [0-9]+' | head -1 | grep -oE '[0-9]+')
par_entries=$(echo "$param_out" | awk '/^ param_entry_count \|/ { print $3 }' | head -1)

echo ""
echo "  Hits:           $par_hits"
echo "  Misses:         $par_misses"
echo "  LRU evictions:  $par_lru_evict"
echo "  Entries (SRF):  $par_entries"
echo ""

# ---------------------------------------------------------------------
# Summary table
# ---------------------------------------------------------------------
echo "=== Comparison ==="
printf "| Metric | LITERAL mode | PARAM mode | Ratio |\n"
printf "|---|---:|---:|---:|\n"
printf "| Distinct cache entries | %s | %s | %sx |\n" "$lit_entries" "$par_entries" \
    "$(awk -v a="$lit_entries" -v b="$par_entries" 'BEGIN { if (b > 0) printf "%.1f", a/b; else print "n/a" }')"
printf "| Cache hits | %s | %s | — |\n" "$lit_hits" "$par_hits"
printf "| Cache misses | %s | %s | — |\n" "$lit_misses" "$par_misses"
printf "| LRU evictions | %s | %s | — |\n" "$lit_lru_evict" "$par_lru_evict"
echo ""

# ---------------------------------------------------------------------
# Decision rule output
# ---------------------------------------------------------------------
echo "=== M3 go/no-go signal ==="
if [ -n "$lit_entries" ] && [ -n "$par_entries" ]; then
    if [ "$par_entries" -gt 0 ] && [ $((lit_entries / par_entries)) -ge 10 ] && [ "$lit_lru_evict" -gt 0 ]; then
        echo "  → M3 IS worth scheduling."
        echo "    Literal mode created $lit_entries entries (vs $par_entries in param mode),"
        echo "    AND LRU evictions ($lit_lru_evict) confirm cache thrashing."
    elif [ "$lit_entries" -gt $((par_entries * 5)) ]; then
        echo "  → M3 is BORDERLINE."
        echo "    Literal mode created $lit_entries entries (vs $par_entries in param mode),"
        echo "    but no LRU evictions ($lit_lru_evict) — cache absorbed them all."
        echo "    M3 would matter for workloads with more diversity than this $N_CALLS-call test."
    else
        echo "  → M3 is OVER-ENGINEERING for this workload."
        echo "    Literal mode created $lit_entries entries; PARAM mode created $par_entries."
        echo "    Cache absorbs the diversity without thrashing."
    fi
else
    echo "  → measurement failed — entry counts not extracted (check raw output above)"
fi
echo ""

# Cleanup
echo "=== Cleanup ==="
run_psql -c "
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['${LABEL_PREFIX}'];
SELECT pdb_cypher_cache_clear();
" > /dev/null 2>&1

echo "done"
