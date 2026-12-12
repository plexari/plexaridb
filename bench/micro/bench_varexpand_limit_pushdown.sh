#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Multi-hop queries: answers at five to seven hops, LIMIT pushed into
# VarExpand, and the frontier-size cutoff setting.
set +e

PASS=0
FAIL=0

# Trigger extension load (GUCs available only after _PG_init)
docker exec plexaridb-dev psql -U postgres plexaridb -c "SELECT pdb_cypher('RETURN 1');" > /dev/null 2>&1

check() {
    local desc="$1"
    local query="$2"
    local expected="$3"
    local result
    result=$(docker exec plexaridb-dev psql -U postgres plexaridb -t -A -c "$query" 2>&1 | tr -d '[:space:]')
    expected_clean=$(echo "$expected" | tr -d '[:space:]')
    if echo "$result" | grep -qF "$expected_clean"; then
        echo "PASS: $desc"
        PASS=$((PASS + 1))
    else
        echo "FAIL: $desc"
        echo "  Expected (contains): $expected_clean"
        echo "  Got: $result"
        FAIL=$((FAIL + 1))
    fi
}

check_rowcount() {
    local desc="$1"
    local query="$2"
    local expected="$3"
    local result
    result=$(docker exec plexaridb-dev psql -U postgres plexaridb -t -A -c "$query" 2>&1 | wc -l)
    if [ "$result" -eq "$expected" ]; then
        echo "PASS: $desc (rows=$result)"
        PASS=$((PASS + 1))
    else
        echo "FAIL: $desc (rows=$result, expected $expected)"
        FAIL=$((FAIL + 1))
    fi
}

check_timing() {
    local desc="$1"
    local query="$2"
    local max_ms="$3"
    local start end elapsed
    start=$(date +%s%N)
    docker exec plexaridb-dev psql -U postgres plexaridb -t -A -c "$query" > /dev/null 2>&1
    end=$(date +%s%N)
    elapsed=$(( (end - start) / 1000000 ))
    if [ "$elapsed" -le "$max_ms" ]; then
        echo "PASS: $desc (${elapsed}ms <= ${max_ms}ms)"
        PASS=$((PASS + 1))
    else
        echo "FAIL: $desc (${elapsed}ms > ${max_ms}ms)"
        FAIL=$((FAIL + 1))
    fi
}

# Setup: Create a chain graph: A -> B -> C -> D -> E -> F -> G
docker exec plexaridb-dev psql -U postgres plexaridb -c "
    SELECT pdb_cypher('MATCH (n:Opt106) DETACH DELETE n RETURN count(n)');
" > /dev/null 2>&1 || true

docker exec plexaridb-dev psql -U postgres plexaridb -c "
    SELECT pdb_cypher('
        CREATE (a:Opt106 {name: \"A\"}),
               (b:Opt106 {name: \"B\"}),
               (c:Opt106 {name: \"C\"}),
               (d:Opt106 {name: \"D\"}),
               (e:Opt106 {name: \"E\"}),
               (f:Opt106 {name: \"F\"}),
               (g:Opt106 {name: \"G\"}),
               (a)-[:LINK]->(b),
               (b)-[:LINK]->(c),
               (c)-[:LINK]->(d),
               (d)-[:LINK]->(e),
               (e)-[:LINK]->(f),
               (f)-[:LINK]->(g)
    ');
" > /dev/null 2>&1

# ============================================================================
# 1. 5-hop traversal correctness
# ============================================================================
check "5-hop chain traversal finds endpoint F" \
    "SELECT * FROM pdb_cypher('MATCH (a:Opt106 {name: \"A\"})-[:LINK*5]->(b) RETURN b.name');" \
    '"b.name": "F"'

# 2. 6-hop chain traversal reaches the last node
check "6-hop chain traversal finds endpoint G" \
    "SELECT * FROM pdb_cypher('MATCH (a:Opt106 {name: \"A\"})-[:LINK*6]->(b) RETURN b.name');" \
    '"b.name": "G"'

# 3. Variable-length *1..6 returns all 6 reachable nodes
check_rowcount "VarExpand *1..6 returns 6 rows" \
    "SELECT * FROM pdb_cypher('MATCH (a:Opt106 {name: \"A\"})-[:LINK*1..6]->(b) RETURN b.name');" \
    6

# 4. LIMIT pushdown: only 2 result rows from *1..6
check_rowcount "LIMIT 2 on *1..6 returns exactly 2 rows" \
    "SELECT * FROM pdb_cypher('MATCH (a:Opt106 {name: \"A\"})-[:LINK*1..6]->(b) RETURN b.name LIMIT 2');" \
    2

# 5. LIMIT 1 returns single result
check_rowcount "LIMIT 1 returns exactly 1 row" \
    "SELECT * FROM pdb_cypher('MATCH (a:Opt106 {name: \"A\"})-[:LINK*1..6]->(b) RETURN b.name LIMIT 1');" \
    1

# 6. EXPLAIN shows limit hint pushed into VarExpand
check "EXPLAIN shows VarExpand [limit=N] hint" \
    "SELECT * FROM pdb_cypher_explain('MATCH (a:Opt106 {name: \"A\"})-[:LINK*3..5]->(b) RETURN b.name LIMIT 10');" \
    '[limit=10]'

# 7. GUC for frontier size is accessible (trigger extension load first)
check "GUC cypher_max_frontier_size default is 100000" \
    "SELECT pdb_cypher('RETURN 1'); SHOW plexaridb.cypher_max_frontier_size;" \
    "100000"

# 8. GUC can be set per-session
docker exec plexaridb-dev psql -U postgres plexaridb -t -A -c "
    SET plexaridb.cypher_max_frontier_size = 50;
    SHOW plexaridb.cypher_max_frontier_size;
" 2>&1 | grep -q "50"
if [ $? -eq 0 ]; then
    echo "PASS: GUC max_frontier_size is settable"
    PASS=$((PASS + 1))
else
    echo "FAIL: GUC max_frontier_size is not settable"
    FAIL=$((FAIL + 1))
fi

# 9. 7-hop finds nothing in a 6-edge chain
check "7-hop exceeds chain length, returns 0 results" \
    "SELECT * FROM pdb_cypher('MATCH (a:Opt106 {name: \"A\"})-[:LINK*7]->(b) RETURN count(b) AS cnt');" \
    '"cnt": 0'

# 10. SKIP + LIMIT adjusts hint (SKIP 2 LIMIT 2 skips first 2, returns next 2)
check_rowcount "SKIP 2 LIMIT 2 returns exactly 2 rows" \
    "SELECT * FROM pdb_cypher('MATCH (a:Opt106 {name: \"A\"})-[:LINK*1..6]->(b) RETURN b.name SKIP 2 LIMIT 2');" \
    2

# 11. Performance: LIMIT on multi-hop is fast (3s budget includes Docker overhead)
check_timing "LIMIT on 5-hop chain completes quickly" \
    "SELECT * FROM pdb_cypher('MATCH (a:Opt106 {name: \"A\"})-[:LINK*1..5]->(b) RETURN b.name LIMIT 5');" \
    3000

# 12. Untyped edges at depth 5+ (BFS fallback) still work
check_rowcount "Untyped *1..6 returns 6 rows" \
    "SELECT * FROM pdb_cypher('MATCH (a:Opt106 {name: \"A\"})-[*1..6]->(b) RETURN b.name');" \
    6

# Cleanup
docker exec plexaridb-dev psql -U postgres plexaridb -c "
    SELECT pdb_cypher('MATCH (n:Opt106) DETACH DELETE n RETURN count(n)');
" > /dev/null 2>&1 || true

echo ""
echo "Results: $PASS passed, $FAIL failed out of $((PASS + FAIL)) checks"

if [ "$FAIL" -gt 0 ]; then
    echo "SOME EVALS FAILED"
    exit 1
fi

echo "All evals passed"
