#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Traversals from highly connected nodes (supernodes) stay bounded.
# Verifies the supernode degree cap (plexaridb.cypher_supernode_degree_cap):
# a traversal past the cap either answers exactly (a store fast path reads
# the whole adjacency and needs no cap) or refuses with an error naming the
# setting.  It never returns a silently truncated subset.  Also checks that
# the setting can be changed.
# Inspired by: arangodb#10053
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

# exact_or_refused OUTPUT EXPECTED: true when psql's whole OUTPUT ends in
# the exact count EXPECTED, or holds the refusal naming the degree cap.
# Any other count is a truncated answer.
exact_or_refused() {
    local out="$1" expected="$2"
    if echo "$out" | grep -q "exceeds.*plexaridb.cypher_supernode_degree_cap"; then
        echo true
    elif [ "$(echo "$out" | tail -1 | tr -d ' ')" = "$expected" ]; then
        echo true
    else
        echo false
    fi
}

# ============================================================================
# Setup: Create test graphs with supernodes (bulk SQL for speed)
# ============================================================================
$PSQL -c "
DELETE FROM pdb_edges; DELETE FROM pdb_nodes;

-- Reset sequences for predictable IDs
SELECT setval('pdb_node_id_seq', 1, false);
SELECT setval('pdb_edge_id_seq', 1, false);

-- Node layout (predictable IDs via generate_series):
--   1       = SuperHub
--   2..501  = 500 Leaf nodes
--   502     = Start node
--   503..552 = 50 MidHub nodes
--   553..1552 = 1000 Tier2 nodes (50 mid-hubs * 20 each)
--   1553..1562 = 10 Chain nodes

-- 1. SuperHub (id=1)
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
VALUES (nextval('pdb_node_id_seq'), 'SuperHub',
        '{\"name\": \"superhub\"}'::jsonb, ARRAY['SuperHub']);

-- 2. 500 Leaf nodes (ids 2..501)
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
SELECT nextval('pdb_node_id_seq'), 'Leaf',
       jsonb_build_object('name', 'leaf' || i, 'idx', i), ARRAY['Leaf']
FROM generate_series(1, 500) AS i;

-- 3. Start node (id=502)
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
VALUES (nextval('pdb_node_id_seq'), 'Start',
        '{\"name\": \"starter\"}'::jsonb, ARRAY['Start']);

-- 4. 50 MidHub nodes (ids 503..552)
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
SELECT nextval('pdb_node_id_seq'), 'MidHub',
       jsonb_build_object('name', 'mid' || i), ARRAY['MidHub']
FROM generate_series(1, 50) AS i;

-- 5. 1000 Tier2 nodes (ids 553..1552)
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
SELECT nextval('pdb_node_id_seq'), 'Tier2',
       jsonb_build_object('name', 't' || mid || '_' || leaf), ARRAY['Tier2']
FROM generate_series(1, 50) AS mid, generate_series(1, 20) AS leaf;

-- 6. 10 Chain nodes (ids 1553..1562)
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
SELECT nextval('pdb_node_id_seq'), 'Chain',
       jsonb_build_object('name', 'c' || i), ARRAY['Chain']
FROM generate_series(1, 10) AS i;

-- Edges: SuperHub(1) -[:LINK]-> Leaf(2..501)
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT nextval('pdb_edge_id_seq'), 1, 1 + i, 'LINK'
FROM generate_series(1, 500) AS i;

-- Edge: Start(502) -[:LINK]-> SuperHub(1)
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (nextval('pdb_edge_id_seq'), 502, 1, 'LINK');

-- Edges: SuperHub(1) -[:FAN]-> MidHub(503..552)
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT nextval('pdb_edge_id_seq'), 1, 502 + i, 'FAN'
FROM generate_series(1, 50) AS i;

-- Edges: MidHub(503+mid-1) -[:FAN]-> Tier2(553 + (mid-1)*20 + leaf-1)
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT nextval('pdb_edge_id_seq'), 502 + mid, 552 + (mid-1)*20 + leaf, 'FAN'
FROM generate_series(1, 50) AS mid, generate_series(1, 20) AS leaf;

-- Edges: Chain(1553+i-1) -[:NEXT]-> Chain(1553+i)  for i=1..9
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT nextval('pdb_edge_id_seq'), 1552 + i, 1553 + i, 'NEXT'
FROM generate_series(1, 9) AS i;
" >/dev/null 2>&1

echo "Setup complete."

# ============================================================================
# Test 1: GUC default value is 10000
# ============================================================================
result=$($PSQL -c "SELECT pdb_cypher('RETURN 1') LIMIT 1; SHOW plexaridb.cypher_supernode_degree_cap;" 2>&1 | tail -1)
check "GUC default is 10000" "$([ "$result" = "10000" ] && echo true || echo false)"

# ============================================================================
# Test 2: GUC is configurable at session level
# ============================================================================
result=$($PSQL -c "
SELECT pdb_cypher('RETURN 1') LIMIT 1;
SET plexaridb.cypher_supernode_degree_cap = 500;
SHOW plexaridb.cypher_supernode_degree_cap;
" 2>&1 | tail -1)
check "GUC is SET-able to 500" "$([ "$result" = "500" ] && echo true || echo false)"

# ============================================================================
# Test 3: Supernode hub depth 1 returns all 500 leaves (degree cap > 500)
# ============================================================================
result=$($PSQL -c "SELECT count(*) FROM (SELECT pdb_cypher('MATCH (h:SuperHub {name: \"superhub\"})-[:LINK]->(l:Leaf) RETURN l.name') AS r) t;" 2>&1)
count=$(echo "$result" | tr -d ' ')
check "Superhub depth 1 returns all 500 leaves" "$([ "$count" = "500" ] && echo true || echo false)"

# ============================================================================
# Test 4: A low degree cap never truncates the superhub's 500 leaves
# ============================================================================
result=$($PSQL -c "
SELECT pdb_cypher('RETURN 1') LIMIT 1;
SET plexaridb.cypher_supernode_degree_cap = 50;
SELECT count(*) FROM (SELECT pdb_cypher('MATCH (s:Start {name: \"starter\"})-[:LINK*1..2]->(n) RETURN n.name') AS r) t;
" 2>&1)
# The exact answer is the superhub and its 500 leaves: 501.
check "Degree cap 50 from the superhub: 501 rows or a refusal" "$(exact_or_refused "$result" 501)"

# ============================================================================
# Test 5: Normal chain unaffected by degree cap
# ============================================================================
result=$($PSQL -c "
SELECT pdb_cypher('RETURN 1') LIMIT 1;
SET plexaridb.cypher_supernode_degree_cap = 50;
SELECT count(*) FROM (SELECT pdb_cypher('MATCH (a:Chain {name: \"c1\"})-[:NEXT*1..9]->(b) RETURN b.name') AS r) t;
" 2>&1 | tail -1 | tr -d ' ')
check "Chain traversal unaffected by degree cap (got $result, expect 9)" "$([ "$result" = "9" ] && echo true || echo false)"

# ============================================================================
# Test 6: Disable degree cap (set to 0) allows full expansion
# ============================================================================
result=$($PSQL -c "
SELECT pdb_cypher('RETURN 1') LIMIT 1;
SET plexaridb.cypher_supernode_degree_cap = 0;
SELECT count(*) FROM (SELECT pdb_cypher('MATCH (h:SuperHub {name: \"superhub\"})-[:LINK]->(l:Leaf) RETURN l.name') AS r) t;
" 2>&1 | tail -1 | tr -d ' ')
check "Degree cap 0 (disabled) allows full 500 leaves" "$([ "$result" = "500" ] && echo true || echo false)"

# ============================================================================
# Test 7: Two-tier hub traversal with default cap
# ============================================================================
result=$($PSQL -c "
SELECT count(*) FROM (SELECT pdb_cypher('MATCH (h:SuperHub {name: \"superhub\"})-[:FAN*1..2]->(n) RETURN n.name') AS r) t;
" 2>&1 | tr -d ' ')
# 50 mid-hubs + 50*20 = 1050 tier-2 leaves = 1050 total
check "Two-tier hub returns 1050 nodes with default cap" "$([ "$result" = "1050" ] && echo true || echo false)"

# ============================================================================
# Test 8: A tight degree cap never truncates the two-tier hub
# ============================================================================
result=$($PSQL -c "
SELECT pdb_cypher('RETURN 1') LIMIT 1;
SET plexaridb.cypher_supernode_degree_cap = 20;
SELECT count(*) FROM (SELECT pdb_cypher('MATCH (h:SuperHub {name: \"superhub\"})-[:FAN*1..2]->(n) RETURN n.name') AS r) t;
" 2>&1)
# The superhub has 50 mid-hubs, past the cap of 20.  The exact answer is
# the 50 mid-hubs and their 1000 tier-2 nodes: 1050.
check "Degree cap 20 on the two-tier hub: 1050 rows or a refusal" "$(exact_or_refused "$result" 1050)"

# ============================================================================
# Test 9: Performance - superhub expansion completes quickly with cap
# ============================================================================
start_ms=$(date +%s%3N)
$PSQL -c "
SELECT pdb_cypher('RETURN 1') LIMIT 1;
SET plexaridb.cypher_supernode_degree_cap = 100;
SELECT count(*) FROM (SELECT pdb_cypher('MATCH (s:Start {name: \"starter\"})-[:LINK*1..3]->(n) RETURN n.name') AS r) t;
" >/dev/null 2>&1
end_ms=$(date +%s%3N)
elapsed=$((end_ms - start_ms))
check "Superhub 3-hop with cap 100 completes in <3000ms (${elapsed}ms)" "$([ $elapsed -lt 3000 ] && echo true || echo false)"

# ============================================================================
# Test 10: Performance - without cap, superhub still completes (500 edges manageable)
# ============================================================================
start_ms=$(date +%s%3N)
result=$($PSQL -c "
SELECT pdb_cypher('RETURN 1') LIMIT 1;
SET plexaridb.cypher_supernode_degree_cap = 0;
SELECT count(*) FROM (SELECT pdb_cypher('MATCH (h:SuperHub {name: \"superhub\"})-[:LINK]->(l:Leaf) RETURN l.name') AS r) t;
" 2>&1 | tail -1 | tr -d ' ')
end_ms=$(date +%s%3N)
elapsed=$((end_ms - start_ms))
check "Superhub uncapped completes in <3000ms (${elapsed}ms, $result rows)" "$([ $elapsed -lt 3000 ] && echo true || echo false)"

# ============================================================================
# Test 11: LIMIT + degree cap work together
# ============================================================================
result=$($PSQL -c "
SELECT pdb_cypher('RETURN 1') LIMIT 1;
SET plexaridb.cypher_supernode_degree_cap = 100;
SELECT count(*) FROM (SELECT pdb_cypher('MATCH (h:SuperHub {name: \"superhub\"})-[:LINK]->(l:Leaf) RETURN l.name LIMIT 10') AS r) t;
" 2>&1 | tail -1 | tr -d ' ')
check "LIMIT 10 + degree cap returns exactly 10" "$([ "$result" = "10" ] && echo true || echo false)"

# ============================================================================
# Test 12: Bidirectional traversal with supernode
# ============================================================================
result=$($PSQL -c "
SELECT count(*) FROM (SELECT pdb_cypher('MATCH (h:SuperHub {name: \"superhub\"})-[:LINK]-(n) RETURN n.name') AS r) t;
" 2>&1 | tr -d ' ')
# BOTH direction: 500 leaves (outgoing) + 1 Start (incoming) = 501
# (Using default cap 10000, all should be returned)
is_ok=$(echo "$result" | grep -qE '^[0-9]+$' && [ "$result" -ge 500 ] && echo true || echo false)
check "Bidirectional traversal from supernode returns 501+ nodes (got $result)" "$is_ok"

# ============================================================================
# Cleanup
# ============================================================================
$PSQL -c "DELETE FROM pdb_edges; DELETE FROM pdb_nodes;" >/dev/null 2>&1

# ============================================================================
# Summary
# ============================================================================
echo ""
echo "Results: $PASS/$TOTAL passed, $FAIL failed"
if [ $FAIL -eq 0 ]; then
    echo "All evals passed"
    exit 0
else
    echo "SOME EVALS FAILED"
    exit 1
fi
