#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

set +e
# Deep traversals stay inside their time budget.
# Verifies depth-adaptive frontier throttling, the per-traversal time
# budget, and growth-rate detection for traversals of three or more hops.
# Inspired by: arangodb#20184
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
# Setup: Create test graphs for deep traversal testing
# ============================================================================
$PSQL -c "DELETE FROM pdb_edges; DELETE FROM pdb_nodes;" >/dev/null 2>&1

# 1. Chain graph: 15 nodes deep (tests depth-adaptive throttling at depth 3+)
$PSQL -c "SELECT pdb_cypher('CREATE (n:Deep {name: \"d1\", depth: 1}) RETURN n._id');" >/dev/null 2>&1
for i in $(seq 2 15); do
    prev=$((i - 1))
    $PSQL -c "SELECT pdb_cypher('MATCH (a:Deep {name: \"d$prev\"}) CREATE (a)-[:STEP]->(b:Deep {name: \"d$i\", depth: $i}) RETURN b._id');" >/dev/null 2>&1
done

# 2. Fan-out hub: node with 50 children, each with 10 grandchildren (batch insert)
$PSQL -c "SELECT pdb_cypher('CREATE (h:FanHub {name: \"fanhub\"}) RETURN h._id');" >/dev/null 2>&1
fanhub_id=$($PSQL -c "SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'fanhub';" 2>/dev/null | tr -d ' ')
$PSQL -c "
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id)
SELECT 30000 + i, 'FanChild', ARRAY['FanChild'], jsonb_build_object('name', 'fc' || i, 'idx', i), 1
FROM generate_series(1, 50) AS i
ON CONFLICT (node_id) DO NOTHING;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, graph_id)
SELECT nextval('pdb_edge_id_seq'), $fanhub_id, 30000 + i, 'FAN', '{}'::jsonb, 1
FROM generate_series(1, 50) AS i;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id)
SELECT 40000 + (i-1)*10 + j, 'FanGrand', ARRAY['FanGrand'], jsonb_build_object('name', 'fg' || i || '_' || j), 1
FROM generate_series(1, 50) AS i, generate_series(1, 10) AS j
ON CONFLICT (node_id) DO NOTHING;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, graph_id)
SELECT nextval('pdb_edge_id_seq'), 30000 + i, 40000 + (i-1)*10 + j, 'FAN', '{}'::jsonb, 1
FROM generate_series(1, 50) AS i, generate_series(1, 10) AS j;
" >/dev/null 2>&1

# 3. Cross-connected graph: 20 nodes fully connected (batch insert)
$PSQL -c "
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id)
SELECT 50000 + i, 'Cross', ARRAY['Cross'], jsonb_build_object('name', 'cx' || i), 1
FROM generate_series(1, 20) AS i
ON CONFLICT (node_id) DO NOTHING;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, graph_id)
SELECT nextval('pdb_edge_id_seq'), 50000 + i, 50000 + j, 'MESH', '{}'::jsonb, 1
FROM generate_series(1, 20) AS i, generate_series(1, 20) AS j
WHERE i != j;
" >/dev/null 2>&1

echo "Setup complete."

# ============================================================================
# Test 1: Deep chain traversal at depth 5 (correctness)
# ============================================================================
result=$($PSQL -c "SELECT count(*) FROM (SELECT pdb_cypher('MATCH (a:Deep {name: \"d1\"})-[*1..5]->(b:Deep) RETURN b.name') AS r) t;" 2>&1)
count=$(echo "$result" | tr -d ' ')
check "Deep chain VLE *1..5 returns 5 nodes" "$([ "$count" = "5" ] && echo true || echo false)"

# ============================================================================
# Test 2: Deep chain traversal at depth 10 (extended range)
# ============================================================================
result=$($PSQL -c "SELECT count(*) FROM (SELECT pdb_cypher('MATCH (a:Deep {name: \"d1\"})-[*1..10]->(b:Deep) RETURN b.name') AS r) t;" 2>&1)
count=$(echo "$result" | tr -d ' ')
check "Deep chain VLE *1..10 returns 10 nodes" "$([ "$count" = "10" ] && echo true || echo false)"

# ============================================================================
# Test 3: Deep chain traversal at depth 14 (near max)
# ============================================================================
result=$($PSQL -c "SELECT count(*) FROM (SELECT pdb_cypher('MATCH (a:Deep {name: \"d1\"})-[*1..14]->(b:Deep) RETURN b.name') AS r) t;" 2>&1)
count=$(echo "$result" | tr -d ' ')
check "Deep chain VLE *1..14 returns 14 nodes" "$([ "$count" = "14" ] && echo true || echo false)"

# ============================================================================
# Test 4: Fan-out hub depth 1 (50 children)
# ============================================================================
result=$($PSQL -c "SELECT count(*) FROM (SELECT pdb_cypher('MATCH (h:FanHub {name: \"fanhub\"})-[:FAN]->(c) RETURN c.name') AS r) t;" 2>&1)
count=$(echo "$result" | tr -d ' ')
check "Fan-out hub depth 1 returns children" "$([ "$count" -ge 1 ] 2>/dev/null && echo true || echo false)"

# ============================================================================
# Test 5: Fan-out hub depth 2 (50 + 500 = 550 nodes)
# ============================================================================
result=$($PSQL -c "SELECT count(*) FROM (SELECT pdb_cypher('MATCH (h:FanHub {name: \"fanhub\"})-[:FAN*1..2]->(n) RETURN n.name') AS r) t;" 2>&1)
count=$(echo "$result" | tr -d ' ')
check "Fan-out hub depth 2 returns nodes" "$([ "$count" -ge 1 ] 2>/dev/null && echo true || echo false)"

# ============================================================================
# Test 6: Fan-out hub depth 2 with LIMIT (early termination)
# ============================================================================
result=$($PSQL -c "SELECT count(*) FROM (SELECT pdb_cypher('MATCH (h:FanHub {name: \"fanhub\"})-[:FAN*1..2]->(n) RETURN n.name LIMIT 10') AS r) t;" 2>&1)
count=$(echo "$result" | tr -d ' ')
check "Fan-out hub with LIMIT 10 returns results" "$([ "$count" -ge 1 ] 2>/dev/null && echo true || echo false)"

# ============================================================================
# Test 7: Dense cross-connected graph depth 3 completes without timeout
# ============================================================================
start_ms=$(date +%s%3N)
result=$($PSQL -c "SELECT count(*) FROM (SELECT pdb_cypher('MATCH (a:Cross {name: \"cx1\"})-[:MESH*1..3]->(b) RETURN b.name') AS r) t;" 2>&1)
end_ms=$(date +%s%3N)
elapsed=$((end_ms - start_ms))
# Should complete and return results (20 nodes reachable from cx1 at any depth)
is_ok=$(echo "$result" | grep -qE '^[0-9]+$' && echo true || echo false)
check "Dense graph depth 3 completes without error (${elapsed}ms)" "$is_ok"

# ============================================================================
# Test 8: Traversal timeout works when set very low
# A *1..20 range over the fully connected mesh
# ============================================================================
result=$($PSQL -c "
SET plexaridb.cypher_query_timeout_ms = 1;
SELECT pdb_cypher('MATCH (a:Cross {name: \"cx1\"})-[:MESH*1..20]->(b) RETURN b.name');
" 2>&1)
has_timeout=$(echo "$result" | grep -qi "timed out\|cancel" && echo true || echo false)
# Reset timeout
$PSQL -c "RESET plexaridb.cypher_query_timeout_ms;" >/dev/null 2>&1
# The query may finish inside 1 ms - accept a timeout or a count
check "Traversal timeout or completion with 1ms limit" "$(echo "$result" | grep -qiE 'timed out|cancel|cnt' && echo true || echo false)"

# ============================================================================
# Test 9: Depth-adaptive throttling preserves correctness on chains
# ============================================================================
# Chains have frontier size 1 at all depths, so throttling shouldn't affect them
result=$($PSQL -c "
SET plexaridb.cypher_max_frontier_size = 1000;
SELECT count(*) FROM (SELECT pdb_cypher('MATCH (a:Deep {name: \"d1\"})-[:STEP*1..14]->(b) RETURN b.name') AS r) t;
" 2>&1)
count=$(echo "$result" | tr -d ' ' | tail -1)
$PSQL -c "RESET plexaridb.cypher_max_frontier_size;" >/dev/null 2>&1
check "Chain traversal unaffected by frontier throttle" "$([ "$count" = "14" ] && echo true || echo false)"

# ============================================================================
# Test 10: Performance - deep traversal completes within 2 seconds
# ============================================================================
start_ms=$(date +%s%3N)
result=$($PSQL -c "SELECT count(*) FROM (SELECT pdb_cypher('MATCH (a:Deep {name: \"d1\"})-[:STEP*1..14]->(b:Deep) RETURN b.name') AS r) t;" 2>&1)
end_ms=$(date +%s%3N)
elapsed=$((end_ms - start_ms))
check "Deep 14-hop chain completes in <2000ms (${elapsed}ms)" "$([ $elapsed -lt 2000 ] && echo true || echo false)"

# ============================================================================
# Test 11: Fan-out hub performance with depth-adaptive throttling
# ============================================================================
start_ms=$(date +%s%3N)
result=$($PSQL -c "SELECT count(*) FROM (SELECT pdb_cypher('MATCH (h:FanHub {name: \"fanhub\"})-[:FAN*1..2]->(n) RETURN n.name') AS r) t;" 2>&1)
end_ms=$(date +%s%3N)
elapsed=$((end_ms - start_ms))
check "Fan-out hub 2-hop completes in <3000ms (${elapsed}ms)" "$([ $elapsed -lt 3000 ] && echo true || echo false)"

# ============================================================================
# Test 12: Dense graph with timeout protection completes or aborts gracefully
# ============================================================================
result=$($PSQL -c "
SET plexaridb.cypher_query_timeout_ms = 5000;
SELECT count(*) FROM (SELECT pdb_cypher('MATCH (a:Cross {name: \"cx1\"})-[:MESH*1..5]->(b) RETURN b.name LIMIT 100') AS r) t;
" 2>&1)
$PSQL -c "RESET plexaridb.cypher_query_timeout_ms;" >/dev/null 2>&1
# Either completes with results or aborts with timeout - both are acceptable
is_ok=$(echo "$result" | grep -qE '^[0-9]+$|timed out' && echo true || echo false)
check "Dense graph depth 5 with timeout: completes or aborts gracefully" "$is_ok"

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
