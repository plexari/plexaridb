-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- =============================================================================
-- Path Traversal Correctness Tests
-- Tests: multi-hop path counting, edge property access, cycle handling,
--        aggregate pushdown multiplicity
-- =============================================================================

-- Load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
-- Move the id sequences past the largest id in the tables, so Cypher CREATE
-- cannot collide with an id some earlier statement inserted explicitly.  The
-- DO block keeps setval's return value out of the expected output.
DO $$ BEGIN
    PERFORM setval('pdb_edge_id_seq', GREATEST(1, (SELECT COALESCE(MAX(edge_id), 0) + 1 FROM pdb_edges)), false);
    PERFORM setval('pdb_node_id_seq', GREATEST(1, (SELECT COALESCE(MAX(node_id), 0) + 1 FROM pdb_nodes)), false);
END $$;
RESET client_min_messages;

-- Cleanup any existing data
-- Scoped cleanup: only our test labels
SET client_min_messages = warning;
DO $$ BEGIN PERFORM pdb_cypher('MATCH (n:Node) DETACH DELETE n');
            PERFORM pdb_cypher('MATCH (n:CNode) DETACH DELETE n');
            PERFORM pdb_cypher('MATCH (n:SNode) DETACH DELETE n'); END $$;
RESET client_min_messages;

-- =============================================================================
-- Section 1: Setup multi-edge graph (A->B, A->B, B->C, B->C)
-- =============================================================================
SELECT pdb_cypher('CREATE (a:Node {name: ''A''}) RETURN a.name') AS a_name;
SELECT pdb_cypher('CREATE (b:Node {name: ''B''}) RETURN b.name') AS b_name;
SELECT pdb_cypher('CREATE (c:Node {name: ''C''}) RETURN c.name') AS c_name;
SELECT pdb_cypher('MATCH (a:Node {name: ''A''}), (b:Node {name: ''B''}) CREATE (a)-[:EDGE {idx: 1}]->(b)');
SELECT pdb_cypher('MATCH (a:Node {name: ''A''}), (b:Node {name: ''B''}) CREATE (a)-[:EDGE {idx: 2}]->(b)');
SELECT pdb_cypher('MATCH (b:Node {name: ''B''}), (c:Node {name: ''C''}) CREATE (b)-[:EDGE {idx: 3}]->(c)');
SELECT pdb_cypher('MATCH (b:Node {name: ''B''}), (c:Node {name: ''C''}) CREATE (b)-[:EDGE {idx: 4}]->(c)');

-- =============================================================================
-- Section 2: Multi-hop path counting counts every parallel edge
-- =============================================================================

-- A->B has 2 edges, B->C has 2 edges = 4 complete A->B->C paths
SELECT pdb_cypher('
  MATCH (a:Node {name: ''A''})-[:EDGE]->(b:Node {name: ''B''})
  MATCH (b)-[:EDGE]->(c:Node {name: ''C''})
  RETURN count(*)
') AS path_count_star;

-- Same but with count(expression)
SELECT pdb_cypher('
  MATCH (a:Node {name: ''A''})-[:EDGE]->(b:Node {name: ''B''})
  MATCH (b)-[:EDGE]->(c:Node {name: ''C''})
  RETURN count(c.name)
') AS path_count_expr;

-- Enumerate all 4 paths
SELECT pdb_cypher('
  MATCH (a:Node {name: ''A''})-[:EDGE]->(b:Node {name: ''B''})
  MATCH (b)-[:EDGE]->(c:Node {name: ''C''})
  RETURN a.name, b.name, c.name
');

-- =============================================================================
-- Section 3: Grouped count with multiplicity
-- =============================================================================

-- Each source node's count includes every parallel edge.
SELECT pdb_cypher('
  MATCH (a:Node)-[:EDGE]->(b)
  RETURN a.name, count(*) AS cnt ORDER BY a.name
');

-- Chain with grouped count
SELECT pdb_cypher('
  MATCH (a:Node {name: ''A''})-[:EDGE]->(b)
  MATCH (b)-[:EDGE]->(c)
  RETURN a.name, count(*) AS cnt
');

-- =============================================================================
-- Section 4: Edge property access
-- =============================================================================

-- Access edge properties via relationship variable
SELECT pdb_cypher('
  MATCH (a:Node {name: ''A''})-[r:EDGE]->(b:Node {name: ''B''})
  RETURN r.idx ORDER BY r.idx
');

-- Edge properties in chain
SELECT pdb_cypher('
  MATCH (a:Node {name: ''A''})-[r1:EDGE]->(b)
  MATCH (b)-[r2:EDGE]->(c)
  RETURN r1.idx, r2.idx ORDER BY r1.idx, r2.idx
');

-- =============================================================================
-- Section 5: VarExpand with cycles
-- =============================================================================

-- Cleanup and setup cycle graph
-- Scoped cleanup: only our test labels
SET client_min_messages = warning;
DO $$ BEGIN PERFORM pdb_cypher('MATCH (n:Node) DETACH DELETE n');
            PERFORM pdb_cypher('MATCH (n:CNode) DETACH DELETE n');
            PERFORM pdb_cypher('MATCH (n:SNode) DETACH DELETE n'); END $$;
RESET client_min_messages;
SELECT pdb_cypher('CREATE (a:CNode {name: ''X''})');
SELECT pdb_cypher('CREATE (b:CNode {name: ''Y''})');
SELECT pdb_cypher('CREATE (c:CNode {name: ''Z''})');
SELECT pdb_cypher('MATCH (a:CNode {name: ''X''}), (b:CNode {name: ''Y''}) CREATE (a)-[:LINK]->(b)');
SELECT pdb_cypher('MATCH (b:CNode {name: ''Y''}), (c:CNode {name: ''Z''}) CREATE (b)-[:LINK]->(c)');
SELECT pdb_cypher('MATCH (c:CNode {name: ''Z''}), (a:CNode {name: ''X''}) CREATE (c)-[:LINK]->(a)');

-- VarExpand with cycle should terminate and reach all nodes
SELECT pdb_cypher('
  MATCH (a:CNode {name: ''X''})-[:LINK*1..10]->(b)
  RETURN b.name ORDER BY b.name
');

-- =============================================================================
-- Section 6: Single-edge path counting (no multiplicity)
-- =============================================================================

-- Single A->B, B->C (1 path each) = 1 complete path
-- Scoped cleanup: only our test labels
SET client_min_messages = warning;
DO $$ BEGIN PERFORM pdb_cypher('MATCH (n:Node) DETACH DELETE n');
            PERFORM pdb_cypher('MATCH (n:CNode) DETACH DELETE n');
            PERFORM pdb_cypher('MATCH (n:SNode) DETACH DELETE n'); END $$;
RESET client_min_messages;
SELECT pdb_cypher('CREATE (a:SNode {name: ''P''})');
SELECT pdb_cypher('CREATE (b:SNode {name: ''Q''})');
SELECT pdb_cypher('CREATE (c:SNode {name: ''R''})');
SELECT pdb_cypher('MATCH (a:SNode {name: ''P''}), (b:SNode {name: ''Q''}) CREATE (a)-[:STEP]->(b)');
SELECT pdb_cypher('MATCH (b:SNode {name: ''Q''}), (c:SNode {name: ''R''}) CREATE (b)-[:STEP]->(c)');

SELECT pdb_cypher('
  MATCH (a:SNode {name: ''P''})-[:STEP]->(b)
  MATCH (b)-[:STEP]->(c)
  RETURN count(*)
') AS single_path_count;

-- The extension has no pdb_reverse_edges() or pdb_inbound_edges() function
-- and no pdb_reverse_edges table: a copy of every edge reversed would ignore
-- scope and duplicate edges.  Inbound edges are read with MATCH (n)<-[r]-().
SELECT count(*) AS removed_functions FROM pg_proc
 WHERE proname IN ('pdb_reverse_edges', 'pdb_inbound_edges');
SELECT to_regclass('plexaridb.pdb_reverse_edges') IS NULL AS removed_table;

-- The traversal utilities over the chain P -> Q -> R, by the ids the
-- Cypher CREATE gave the three nodes.
SELECT max(node_id) FILTER (WHERE properties->>'name' = 'P') AS p_id,
       max(node_id) FILTER (WHERE properties->>'name' = 'Q') AS q_id,
       max(node_id) FILTER (WHERE properties->>'name' = 'R') AS r_id
FROM pdb_nodes WHERE node_type = 'SNode' \gset

-- Breadth-first search (BFS) from P and from R, edges in either direction:
-- each source reaches the other two, at depths 1 and 2.
SELECT s.properties->>'name' AS source, n.properties->>'name' AS reached, b.depth
FROM pdb_multi_source_bfs(ARRAY[:p_id, :r_id]::bigint[], 3) b
JOIN pdb_nodes s ON s.node_id = b.source_id
JOIN pdb_nodes n ON n.node_id = b.node_id
ORDER BY 1, 3;

-- Q's neighbours with the direction of each edge; the second argument
-- filters by relationship type.
SELECT n.properties->>'name' AS neighbor, d.edge_type, d.direction
FROM pdb_neighbors_with_direction(:q_id) d
JOIN pdb_nodes n ON n.node_id = d.neighbor_id
ORDER BY 1;
SELECT count(*) AS other_type_neighbors FROM pdb_neighbors_with_direction(:q_id, 'LINK');

-- Q's adjacency list, outgoing and incoming
SELECT n.properties->>'name' AS out_neighbor, a.edge_type
FROM pdb_adjacency_list(:q_id) a JOIN pdb_nodes n ON n.node_id = a.neighbor_id;
SELECT n.properties->>'name' AS in_neighbor, a.edge_type
FROM pdb_adjacency_list(:q_id, 'in') a JOIN pdb_nodes n ON n.node_id = a.neighbor_id;

-- The degree distribution counts each relationship once at each end: on
-- the chain P -> Q -> R, P and R have degree 1 and Q degree 2.
SELECT degree, node_count FROM pdb_degree_distribution() ORDER BY degree;

-- Cleanup
-- Scoped cleanup: only our test labels
SET client_min_messages = warning;
DO $$ BEGIN PERFORM pdb_cypher('MATCH (n:Node) DETACH DELETE n');
            PERFORM pdb_cypher('MATCH (n:CNode) DETACH DELETE n');
            PERFORM pdb_cypher('MATCH (n:SNode) DETACH DELETE n'); END $$;
RESET client_min_messages;
