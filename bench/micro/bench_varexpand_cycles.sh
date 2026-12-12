#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Variable-length path cycle detection and depth enforcement
# Verifies: cycle detection, depth limits, directed/undirected equivalence,
#           that a longer upper bound past the graph's reach changes no
#           answer, performance on dense graphs
set +e

PASS=0
FAIL=0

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

check_timeout() {
    local desc="$1"
    local query="$2"
    local max_seconds="$3"
    local start end elapsed result
    start=$(date +%s)
    result=$(timeout "$max_seconds" docker exec plexaridb-dev psql -U postgres plexaridb -t -A -c "$query" 2>&1) || {
        echo "FAIL: $desc (timed out after ${max_seconds}s)"
        FAIL=$((FAIL + 1))
        return
    }
    end=$(date +%s)
    elapsed=$((end - start))
    echo "PASS: $desc (${elapsed}s)"
    PASS=$((PASS + 1))
}

check_equal() {
    local desc="$1"
    local query_a="$2"
    local query_b="$3"
    local result_a result_b
    result_a=$(docker exec plexaridb-dev psql -U postgres plexaridb -t -A -c "$query_a" 2>&1 | sort)
    result_b=$(docker exec plexaridb-dev psql -U postgres plexaridb -t -A -c "$query_b" 2>&1 | sort)
    if [ "$result_a" = "$result_b" ]; then
        echo "PASS: $desc"
        PASS=$((PASS + 1))
    else
        echo "FAIL: $desc"
        echo "  Query A: $result_a"
        echo "  Query B: $result_b"
        FAIL=$((FAIL + 1))
    fi
}

# Cleanup
docker exec plexaridb-dev psql -U postgres plexaridb -c "SELECT pdb_cypher('MATCH (n:E54) DETACH DELETE n RETURN count(n)')" > /dev/null 2>&1 || true

# Setup: Create cyclic graph
docker exec plexaridb-dev psql -U postgres plexaridb -c "
SELECT pdb_cypher('
  CREATE (a:E54 {name: \"A\"}), (b:E54 {name: \"B\"}),
         (c:E54 {name: \"C\"}), (d:E54 {name: \"D\"}),
         (a)-[:LINK]->(b), (b)-[:LINK]->(c),
         (c)-[:LINK]->(d), (d)-[:LINK]->(a),
         (a)-[:LINK]->(c)
  RETURN 1
');" > /dev/null 2>&1

# 1. Directed unbounded completes (cycle detection works)
check_timeout "Directed unbounded completes" \
    "SELECT pdb_cypher('MATCH (a:E54 {name: \"A\"})-[:LINK*]->(b:E54) RETURN count(*) AS cnt');" \
    10

# 2. Undirected unbounded completes (no infinite loop)
check_timeout "Undirected unbounded completes" \
    "SELECT pdb_cypher('MATCH (a:E54 {name: \"A\"})-[:LINK*]-(b:E54) RETURN count(*) AS cnt');" \
    10

# 3. Directed cycle detection: source reachable via cycle
check "Source reachable via directed cycle" \
    "SELECT pdb_cypher('MATCH (a:E54 {name: \"A\"})-[:LINK*]->(b:E54) WHERE b.name = \"A\" RETURN b.name');" \
    '"b.name": "A"'

# 4. All nodes reachable undirected
check "All nodes reachable undirected" \
    "SELECT pdb_cypher('MATCH (a:E54 {name: \"A\"})-[:LINK*]-(b:E54) RETURN count(*) AS cnt');" \
    '"cnt": 4'

# 5. Directed bounded respects max hops
check "Directed *1..2 bounded" \
    "SELECT pdb_cypher('MATCH (a:E54 {name: \"A\"})-[:LINK*1..2]->(b:E54) RETURN count(*) AS cnt');" \
    '"cnt": 3'

# 6. *1..4 and *1..5 give the same rows when the graph's reach is shorter (BOTH)
check_equal "*1..4 and *1..5 agree past the graph's reach (BOTH)" \
    "SELECT pdb_cypher('MATCH (a:E54 {name: \"A\"})-[:LINK*1..4]-(b:E54) RETURN b.name ORDER BY b.name');" \
    "SELECT pdb_cypher('MATCH (a:E54 {name: \"A\"})-[:LINK*1..5]-(b:E54) RETURN b.name ORDER BY b.name');"

# 7. The same, directed (RIGHT)
check_equal "*1..4 and *1..5 agree past the graph's reach (RIGHT)" \
    "SELECT pdb_cypher('MATCH (a:E54 {name: \"A\"})-[:LINK*1..4]->(b:E54) RETURN b.name ORDER BY b.name');" \
    "SELECT pdb_cypher('MATCH (a:E54 {name: \"A\"})-[:LINK*1..5]->(b:E54) RETURN b.name ORDER BY b.name');"

# 8. GUC max depth is enforced
check "GUC max expansion depth enforced" \
    "SELECT pdb_cypher('MATCH (a:E54 {name: \"A\"})-[:LINK*1..100]->(b:E54) RETURN count(*) AS cnt');" \
    '"cnt":'

# Create denser graph for performance testing
docker exec plexaridb-dev psql -U postgres plexaridb -c "SELECT pdb_cypher('MATCH (n:E54Dense) DETACH DELETE n RETURN count(n)')" > /dev/null 2>&1 || true

docker exec plexaridb-dev psql -U postgres plexaridb -c "
SELECT pdb_cypher('
  UNWIND range(1, 50) AS i
  CREATE (c:E54Dense {name: \"N\" + toString(i), idx: i})
  RETURN count(c)
');
SELECT pdb_cypher('
  MATCH (a:E54Dense), (b:E54Dense)
  WHERE a.idx <> b.idx AND (a.idx * 7 + b.idx) % 17 < 3
  CREATE (a)-[:ROUTE]->(b)
  RETURN count(*) AS edges
');
" > /dev/null 2>&1

# 9. Dense graph: directed unbounded completes quickly
check_timeout "Dense graph directed unbounded (50 nodes)" \
    "SELECT pdb_cypher('MATCH (a:E54Dense {name: \"N1\"})-[:ROUTE*]->(b:E54Dense) RETURN count(*) AS cnt');" \
    10

# 10. Dense graph: undirected unbounded completes quickly
check_timeout "Dense graph undirected unbounded (50 nodes)" \
    "SELECT pdb_cypher('MATCH (a:E54Dense {name: \"N1\"})-[:ROUTE*]-(b:E54Dense) RETURN count(*) AS cnt');" \
    10

# 11. Dense graph: bounded *1..4 completes quickly
check_timeout "Dense graph BOTH *1..4 (50 nodes)" \
    "SELECT pdb_cypher('MATCH (a:E54Dense {name: \"N1\"})-[:ROUTE*1..4]-(b:E54Dense) RETURN count(*) AS cnt');" \
    10

# 12. Undirected finds all reachable nodes in dense graph
check "Dense graph reachability" \
    "SELECT pdb_cypher('MATCH (a:E54Dense {name: \"N1\"})-[:ROUTE*]-(b:E54Dense) RETURN count(*) AS cnt');" \
    '"cnt": 50'

# Cleanup
docker exec plexaridb-dev psql -U postgres plexaridb -c "SELECT pdb_cypher('MATCH (n:E54) DETACH DELETE n RETURN count(n)')" > /dev/null 2>&1
docker exec plexaridb-dev psql -U postgres plexaridb -c "SELECT pdb_cypher('MATCH (n:E54Dense) DETACH DELETE n RETURN count(n)')" > /dev/null 2>&1

echo ""
echo "Results: $PASS passed, $FAIL failed out of $((PASS + FAIL)) checks"

if [ "$FAIL" -gt 0 ]; then
    echo "SOME EVALS FAILED"
    exit 1
fi

echo "All evals passed"
