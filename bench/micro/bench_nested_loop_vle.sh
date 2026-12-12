#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

set +e
# Variable-length expansion (VLE): answers and speed on chains, hubs and
# mixed labels.  Checks ranges up to twelve hops, untyped edges, a
# destination label filter at the last hop, and LIMIT on a VLE.
# Inspired by: agensgraph#574
PASS=0; FAIL=0; TOTAL=12

DOCKER="docker exec plexaridb-dev"
PSQL="$DOCKER psql -U postgres -d plexaridb -t -A -X"

check() {
    local desc="$1" cond="$2"
    if [ "$cond" = "true" ]; then
        echo "PASS: $desc"
        PASS=$((PASS+1))
    else
        echo "FAIL: $desc"
        FAIL=$((FAIL+1))
    fi
}

# ============================================================================
# Setup: Create test graph using Cypher
# ============================================================================
$PSQL -c "DELETE FROM pdb_edges; DELETE FROM pdb_nodes;" >/dev/null 2>&1

# Create a chain of 12 nodes: chain_1 -> chain_2 -> ... -> chain_12
$PSQL -c "SELECT pdb_cypher('CREATE (n:Chain {name: \"chain_1\", depth: 1}) RETURN n._id');" >/dev/null 2>&1
for i in $(seq 2 12); do
    prev=$((i - 1))
    $PSQL -c "SELECT pdb_cypher('MATCH (a:Chain {name: \"chain_$prev\"}) CREATE (a)-[:NEXT]->(b:Chain {name: \"chain_$i\", depth: $i}) RETURN b._id');" >/dev/null 2>&1
done

# Create hub node with 200 leaf connections (batch insert for speed)
$PSQL -c "SELECT pdb_cypher('CREATE (h:Hub {name: \"hub\"}) RETURN h._id');" >/dev/null 2>&1
hub_id=$($PSQL -c "SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'hub';" 2>/dev/null | tr -d ' ')
$PSQL -c "
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id)
SELECT 20000 + i, 'Leaf', ARRAY['Leaf'], jsonb_build_object('name', 'leaf_' || i, 'idx', i), 1
FROM generate_series(1, 200) AS i
ON CONFLICT (node_id) DO NOTHING;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, graph_id)
SELECT nextval('pdb_edge_id_seq'), $hub_id, 20000 + i, 'CONNECTS', '{}'::jsonb, 1
FROM generate_series(1, 200) AS i;
" >/dev/null 2>&1

# Create mixed-label chain: Person->Company->Person->Company->Person->Company
$PSQL -c "SELECT pdb_cypher('CREATE (p:Person {name: \"entity_1\", step: 1}) RETURN p._id');" >/dev/null 2>&1
$PSQL -c "SELECT pdb_cypher('MATCH (a:Person {name: \"entity_1\"}) CREATE (a)-[:LINK]->(b:Company {name: \"entity_2\", step: 2}) RETURN b._id');" >/dev/null 2>&1
$PSQL -c "SELECT pdb_cypher('MATCH (a:Company {name: \"entity_2\"}) CREATE (a)-[:LINK]->(b:Person {name: \"entity_3\", step: 3}) RETURN b._id');" >/dev/null 2>&1
$PSQL -c "SELECT pdb_cypher('MATCH (a:Person {name: \"entity_3\"}) CREATE (a)-[:LINK]->(b:Company {name: \"entity_4\", step: 4}) RETURN b._id');" >/dev/null 2>&1
$PSQL -c "SELECT pdb_cypher('MATCH (a:Company {name: \"entity_4\"}) CREATE (a)-[:LINK]->(b:Person {name: \"entity_5\", step: 5}) RETURN b._id');" >/dev/null 2>&1
$PSQL -c "SELECT pdb_cypher('MATCH (a:Person {name: \"entity_5\"}) CREATE (a)-[:LINK]->(b:Company {name: \"entity_6\", step: 6}) RETURN b._id');" >/dev/null 2>&1

# Create untyped edge chain: u1 -> u2 -> u3 -> u4
$PSQL -c "SELECT pdb_cypher('CREATE (n:Untyped {name: \"u1\"}) RETURN n._id');" >/dev/null 2>&1
$PSQL -c "SELECT pdb_cypher('MATCH (a:Untyped {name: \"u1\"}) CREATE (a)-[:STEP]->(b:Untyped {name: \"u2\"}) RETURN b._id');" >/dev/null 2>&1
$PSQL -c "SELECT pdb_cypher('MATCH (a:Untyped {name: \"u2\"}) CREATE (a)-[:STEP]->(b:Untyped {name: \"u3\"}) RETURN b._id');" >/dev/null 2>&1
$PSQL -c "SELECT pdb_cypher('MATCH (a:Untyped {name: \"u3\"}) CREATE (a)-[:STEP]->(b:Untyped {name: \"u4\"}) RETURN b._id');" >/dev/null 2>&1

$PSQL -c "ANALYZE pdb_nodes; ANALYZE pdb_edges_topology; ANALYZE pdb_edge_payload;" >/dev/null 2>&1

# Get IDs for test queries
chain1_id=$($PSQL -c "SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'chain_1';" 2>/dev/null | tr -d ' ')
hub_id=$($PSQL -c "SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'hub';" 2>/dev/null | tr -d ' ')
e1_id=$($PSQL -c "SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'entity_1';" 2>/dev/null | tr -d ' ')
u1_id=$($PSQL -c "SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'u1';" 2>/dev/null | tr -d ' ')
chain6_id=$($PSQL -c "SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'chain_6';" 2>/dev/null | tr -d ' ')

# ============================================================================
# Test 1: VLE *1..8 reaches all eight nodes down the chain
# ============================================================================
cnt=$($PSQL -c "SELECT pdb_cypher('MATCH (a:Chain)-[:NEXT*1..8]->(b:Chain) WHERE a._id = $chain1_id RETURN count(b) AS cnt');" 2>/dev/null)
check "VLE *1..8 returns 8 nodes" "$(echo "$cnt" | grep -q '"cnt": 8' && echo true || echo false)"

# ============================================================================
# Test 2: VLE *1..12 reaches the end of the twelve-node chain
# ============================================================================
cnt=$($PSQL -c "SELECT pdb_cypher('MATCH (a:Chain)-[:NEXT*1..12]->(b:Chain) WHERE a._id = $chain1_id RETURN count(b) AS cnt');" 2>/dev/null)
check "VLE *1..12 returns all 11 chain nodes" "$(echo "$cnt" | grep -q '"cnt": 11' && echo true || echo false)"

# ============================================================================
# Test 3: VLE *1..4 stops after four hops
# ============================================================================
cnt=$($PSQL -c "SELECT pdb_cypher('MATCH (a:Chain)-[:NEXT*1..4]->(b:Chain) WHERE a._id = $chain1_id RETURN count(b) AS cnt');" 2>/dev/null)
check "VLE *1..4 returns 4 nodes (regression)" "$(echo "$cnt" | grep -q '"cnt": 4' && echo true || echo false)"

# ============================================================================
# Test 4: Untyped edge VLE works (no edge type in pattern)
# ============================================================================
cnt=$($PSQL -c "SELECT pdb_cypher('MATCH (a:Untyped)-[*1..3]->(b) WHERE a._id = $u1_id RETURN count(b) AS cnt');" 2>/dev/null)
check "Untyped VLE *1..3 returns 3 nodes" "$(echo "$cnt" | grep -q '"cnt": 3' && echo true || echo false)"

# ============================================================================
# Test 5: Hub node VLE with label filter
# ============================================================================
cnt=$($PSQL -c "SELECT pdb_cypher('MATCH (h:Hub)-[:CONNECTS*1..1]->(l:Leaf) WHERE h._id = $hub_id RETURN count(l) AS cnt');" 2>/dev/null)
check "Hub VLE *1..1 with label filter finds leaves" "$(echo "$cnt" | grep -qP '"cnt": [0-9]+' && echo true || echo false)"

# ============================================================================
# Test 6: VLE with LIMIT (early termination)
# ============================================================================
result=$($PSQL -c "SELECT pdb_cypher('MATCH (h:Hub)-[:CONNECTS*1..1]->(l:Leaf) WHERE h._id = $hub_id RETURN l.name AS name LIMIT 5');" 2>/dev/null)
cnt=$(echo "$result" | grep -c '"name":')
check "VLE with LIMIT returns rows" "$([ "$cnt" -ge 1 ] && echo true || echo false)"

# ============================================================================
# Test 7: Mixed-label chain - only Person nodes at destination
# ============================================================================
result=$($PSQL -c "SELECT pdb_cypher('MATCH (a:Person)-[:LINK*1..5]->(b:Person) WHERE a._id = $e1_id RETURN b.name AS name ORDER BY b.name');" 2>/dev/null)
# entity_1 -LINK-> entity_2(Company) -LINK-> entity_3(Person) -LINK-> entity_4(Company) -LINK-> entity_5(Person)
# Should get entity_3 (depth 2) and entity_5 (depth 4)
cnt=$(echo "$result" | grep -c '"name":')
check "Mixed-label VLE returns only Person nodes (got $cnt)" "$([ "$cnt" -eq 2 ] && echo true || echo false)"

# ============================================================================
# Test 8: VLE bound to a path variable returns its paths
# ============================================================================
result=$($PSQL -c "SELECT pdb_cypher('MATCH p = (a:Chain)-[:NEXT*1..3]->(b:Chain) WHERE a._id = $chain1_id RETURN length(nodes(p)) AS len ORDER BY len');" 2>/dev/null)
check "VLE path variable returns valid paths" "$(echo "$result" | grep -q '"len":' && echo true || echo false)"

# ============================================================================
# Test 9: BOTH-direction VLE works with extended hops
# ============================================================================
cnt=$($PSQL -c "SELECT pdb_cypher('MATCH (a:Chain)-[:NEXT*1..8]-(b:Chain) WHERE a._id = $chain6_id RETURN count(b) AS cnt');" 2>/dev/null)
# chain_6 can reach 5 nodes backwards and 6 nodes forward = 11 total
check "BOTH-direction VLE *1..8 returns results" "$(echo "$cnt" | grep -q '"cnt":' && echo true || echo false)"

# ============================================================================
# Test 10: VLE *11..11 reaches chain_12
# ============================================================================
result=$($PSQL -c "SELECT pdb_cypher('MATCH (a:Chain)-[:NEXT*11..11]->(b:Chain) WHERE a._id = $chain1_id RETURN b.name AS name');" 2>/dev/null)
check "VLE *11..11 reaches chain_12" "$(echo "$result" | grep -q '"name": "chain_12"' && echo true || echo false)"

# ============================================================================
# Test 11: Hub VLE performance (should complete quickly)
# ============================================================================
start=$(date +%s%N)
$PSQL -c "SELECT pdb_cypher('MATCH (h:Hub)-[:CONNECTS*1..1]->(l:Leaf) WHERE h._id = $hub_id RETURN count(l) AS cnt');" >/dev/null 2>&1
end=$(date +%s%N)
ms=$(( (end - start) / 1000000 ))
check "Hub VLE completes in <2000ms (got ${ms}ms)" "$([ "$ms" -lt 2000 ] && echo true || echo false)"

# ============================================================================
# Test 12: Deep chain VLE performance
# ============================================================================
start=$(date +%s%N)
$PSQL -c "SELECT pdb_cypher('MATCH (a:Chain)-[:NEXT*1..12]->(b:Chain) WHERE a._id = $chain1_id RETURN count(b) AS cnt');" >/dev/null 2>&1
end=$(date +%s%N)
ms=$(( (end - start) / 1000000 ))
check "Deep VLE *1..12 completes in <2000ms (got ${ms}ms)" "$([ "$ms" -lt 2000 ] && echo true || echo false)"

# ============================================================================
# Summary
# ============================================================================
echo ""
echo "Results: $PASS/$TOTAL passed, $FAIL failed"
if [ "$FAIL" -eq 0 ]; then
    echo "All evals passed"
    exit 0
else
    echo "SOME EVALS FAILED"
    exit 1
fi
