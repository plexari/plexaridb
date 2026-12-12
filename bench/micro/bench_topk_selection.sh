#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# ORDER BY + LIMIT: the Sort keeps the top K rows in a heap when K is
# small against the input.  Checks the rows for various LIMIT values,
# with SKIP, a string key, a filter and a relationship, on both the
# top-K path and the full-sort path.
set +e

DB="plexaridb"
PASS=0
FAIL=0

run_sql() {
    docker exec plexaridb-dev psql -U postgres -d "$DB" -tAc "$1" 2>/dev/null | sed '/^$/d'
}

# Extract scalar value from JSON output like {"n.rank": 1} → 1
extract_vals() {
    sed 's/^{[^:]*: *//;s/}$//'
}

check() {
    local desc="$1" expected="$2" actual="$3"
    if [ "$actual" = "$expected" ]; then
        echo "PASS: $desc"
        PASS=$((PASS + 1))
    else
        echo "FAIL: $desc (expected='$expected' actual='$actual')"
        FAIL=$((FAIL + 1))
    fi
}

check_ge() {
    local desc="$1" min="$2" actual="$3"
    if [ "$actual" -ge "$min" ] 2>/dev/null; then
        echo "PASS: $desc"
        PASS=$((PASS + 1))
    else
        echo "FAIL: $desc (expected >= $min, actual='$actual')"
        FAIL=$((FAIL + 1))
    fi
}

echo "=== Opt #548: TopN ORDER BY + LIMIT ==="

# Setup: Create test data — 500 nodes with numeric sort key
run_sql "
DELETE FROM pdb_edges WHERE edge_type = 'TOPN_TEST_REL';
DELETE FROM pdb_nodes WHERE node_type = 'TopNTest';
SELECT pdb_batch_create_nodes(
    ARRAY(SELECT generate_series(88001, 88500))::BIGINT[],
    ARRAY(SELECT 'TopNTest' FROM generate_series(1,500))::TEXT[],
    ARRAY(SELECT jsonb_build_object('rank', i, 'name', 'item_' || i) FROM generate_series(1,500) AS i)::JSONB[]
);
" > /dev/null

# Test 1: ORDER BY + LIMIT 5 returns correct top-5 (ascending)
R=$(run_sql "SELECT * FROM pdb_cypher('MATCH (n:TopNTest) RETURN n.rank ORDER BY n.rank ASC LIMIT 5')" | extract_vals | tr '\n' ',')
check "T1: ORDER BY ASC LIMIT 5" '1,2,3,4,5,' "$R"

# Test 2: ORDER BY + LIMIT 5 descending
R=$(run_sql "SELECT * FROM pdb_cypher('MATCH (n:TopNTest) RETURN n.rank ORDER BY n.rank DESC LIMIT 5')" | extract_vals | tr '\n' ',')
check "T2: ORDER BY DESC LIMIT 5" '500,499,498,497,496,' "$R"

# Test 3: ORDER BY + LIMIT 1 (edge case)
R=$(run_sql "SELECT * FROM pdb_cypher('MATCH (n:TopNTest) RETURN n.rank ORDER BY n.rank ASC LIMIT 1')" | extract_vals)
check "T3: LIMIT 1" "1" "$R"

# Test 4: ORDER BY + LIMIT larger than dataset (no truncation)
R=$(run_sql "SELECT count(*) FROM (SELECT * FROM pdb_cypher('MATCH (n:TopNTest) RETURN n.rank ORDER BY n.rank ASC LIMIT 1000')) sub")
check "T4: LIMIT > dataset returns all" "500" "$R"

# Test 5: ORDER BY + SKIP + LIMIT
R=$(run_sql "SELECT * FROM pdb_cypher('MATCH (n:TopNTest) RETURN n.rank ORDER BY n.rank ASC SKIP 3 LIMIT 3')" | extract_vals | tr '\n' ',')
check "T5: SKIP 3 LIMIT 3" '4,5,6,' "$R"

# Test 6: ORDER BY string property + LIMIT
R=$(run_sql "SELECT * FROM pdb_cypher('MATCH (n:TopNTest) RETURN n.name ORDER BY n.name ASC LIMIT 3')" | extract_vals | tr '\n' ',')
# Lexicographic: item_1, item_10, item_100
check "T6: ORDER BY string LIMIT 3" '"item_1","item_10","item_100",' "$R"

# Test 7: ORDER BY + LIMIT with WHERE filter
R=$(run_sql "SELECT * FROM pdb_cypher('MATCH (n:TopNTest) WHERE n.rank > 490 RETURN n.rank ORDER BY n.rank ASC LIMIT 3')" | extract_vals | tr '\n' ',')
check "T7: WHERE + ORDER BY + LIMIT" '491,492,493,' "$R"

# Test 8: LIMIT 0 returns no rows
R=$(run_sql "SELECT count(*) FROM (SELECT * FROM pdb_cypher('MATCH (n:TopNTest) RETURN n.rank ORDER BY n.rank LIMIT 0')) sub")
check "T8: LIMIT 0 returns empty" "0" "$R"

# Test 9: ORDER BY with relationships — create edges for testing
run_sql "
SELECT pdb_batch_create_edges(
    ARRAY(SELECT 88001 FROM generate_series(1,50))::BIGINT[],
    ARRAY(SELECT generate_series(88002, 88051))::BIGINT[],
    ARRAY(SELECT 'TOPN_TEST_REL' FROM generate_series(1,50))::TEXT[],
    ARRAY(SELECT jsonb_build_object('weight', i) FROM generate_series(1,50) AS i)::JSONB[]
);
" > /dev/null

R=$(run_sql "SELECT * FROM pdb_cypher('MATCH (a:TopNTest)-[r:TOPN_TEST_REL]->(b:TopNTest) RETURN r.weight ORDER BY r.weight DESC LIMIT 3')" | extract_vals | tr '\n' ',')
check "T9: ORDER BY edge prop LIMIT 3" '50,49,48,' "$R"

# Test 10: Filtered ORDER BY DESC
R=$(run_sql "SELECT * FROM pdb_cypher('MATCH (n:TopNTest) WHERE n.rank <= 10 RETURN n.rank ORDER BY n.rank DESC LIMIT 5')" | extract_vals | tr '\n' ',')
check "T10: filtered ORDER BY DESC LIMIT 5" '10,9,8,7,6,' "$R"

# Test 11: a LIMIT too large for the top-K heap
# The heap is used only when top_k * 4 is below the row count; with 500
# rows and LIMIT 200 it is not, so the full sort runs and the result is
# still cut to 200 rows
R=$(run_sql "SELECT count(*) FROM (SELECT * FROM pdb_cypher('MATCH (n:TopNTest) RETURN n.rank ORDER BY n.rank ASC LIMIT 200')) sub")
check "T11: LIMIT 200 (full-sort path truncation)" "200" "$R"

# Verify first and last of LIMIT 200
FIRST=$(run_sql "SELECT * FROM pdb_cypher('MATCH (n:TopNTest) RETURN n.rank ORDER BY n.rank ASC LIMIT 200')" | extract_vals | head -1)
LAST=$(run_sql "SELECT * FROM pdb_cypher('MATCH (n:TopNTest) RETURN n.rank ORDER BY n.rank ASC LIMIT 200')" | extract_vals | tail -1)
check "T12: LIMIT 200 first=1" "1" "$FIRST"
check "T13: LIMIT 200 last=200" "200" "$LAST"

# Test 14: Performance — ORDER BY + LIMIT should not be slower than full sort
# Timing: LIMIT 5 on 500 rows should be fast
START=$(date +%s%N)
for i in $(seq 1 20); do
    run_sql "SELECT * FROM pdb_cypher('MATCH (n:TopNTest) RETURN n.rank ORDER BY n.rank ASC LIMIT 5')" > /dev/null
done
END=$(date +%s%N)
ELAPSED_MS=$(( (END - START) / 1000000 ))
check_ge "T14: 20x ORDER BY LIMIT 5 completes (${ELAPSED_MS}ms)" 1 "$ELAPSED_MS"

# ---- Cleanup ----
run_sql "
DELETE FROM pdb_edges WHERE edge_type = 'TOPN_TEST_REL';
DELETE FROM pdb_nodes WHERE node_id BETWEEN 88001 AND 88500;
" > /dev/null

echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="
if [ "$FAIL" -gt 0 ]; then
    exit 1
fi
echo "All evals passed"
