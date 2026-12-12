-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- PlexariDB Cypher Advanced Feature Tests
-- Tests variable-length paths, shortestPath and EXISTS subqueries.
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ==============================================================================
-- Setup: Create a graph for path traversal testing
-- ==============================================================================
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

-- Create a social network graph:
--   Alice -> Bob -> Charlie -> Diana
--          \               /
--           +-> Eve ------+
SELECT * FROM pdb_cypher('CREATE (n:Person {name: ''Alice''})');
SELECT * FROM pdb_cypher('CREATE (n:Person {name: ''Bob''})');
SELECT * FROM pdb_cypher('CREATE (n:Person {name: ''Charlie''})');
SELECT * FROM pdb_cypher('CREATE (n:Person {name: ''Diana''})');
SELECT * FROM pdb_cypher('CREATE (n:Person {name: ''Eve''})');

-- Create KNOWS edges: Alice->Bob, Bob->Charlie, Charlie->Diana, Alice->Eve, Eve->Diana
SELECT * FROM pdb_cypher(
    'MATCH (a:Person {name: ''Alice''}), (b:Person {name: ''Bob''}) CREATE (a)-[:KNOWS]->(b)'
);
SELECT * FROM pdb_cypher(
    'MATCH (a:Person {name: ''Bob''}), (b:Person {name: ''Charlie''}) CREATE (a)-[:KNOWS]->(b)'
);
SELECT * FROM pdb_cypher(
    'MATCH (a:Person {name: ''Charlie''}), (b:Person {name: ''Diana''}) CREATE (a)-[:KNOWS]->(b)'
);
SELECT * FROM pdb_cypher(
    'MATCH (a:Person {name: ''Alice''}), (b:Person {name: ''Eve''}) CREATE (a)-[:KNOWS]->(b)'
);
SELECT * FROM pdb_cypher(
    'MATCH (a:Person {name: ''Eve''}), (b:Person {name: ''Diana''}) CREATE (a)-[:KNOWS]->(b)'
);

-- The setup holds 5 nodes and 5 edges.
SELECT count(*) as node_count FROM pdb_nodes;
SELECT count(*) as edge_count FROM pdb_edges;

-- ==============================================================================
-- Variable-Length Paths: Basic 1..2 hops
-- ==============================================================================
SELECT 'Test: Variable-length path *1..2' as test_description;

-- Alice knows Bob and Eve directly (1 hop).
-- Alice reaches Charlie (through Bob) and Diana (through Eve) in 2 hops.
SELECT * FROM pdb_cypher(
    'MATCH (a:Person {name: ''Alice''})-[*1..2]->(b) RETURN b.name AS name ORDER BY name'
);

-- ==============================================================================
-- Variable-Length Paths: Exact hops
-- ==============================================================================
SELECT 'Test: Variable-length path *2..2 (exactly 2 hops)' as test_description;

-- Exactly 2 hops from Alice reach Charlie (Alice->Bob->Charlie) and Diana
-- (Alice->Eve->Diana).
SELECT * FROM pdb_cypher(
    'MATCH (a:Person {name: ''Alice''})-[*2..2]->(b) RETURN b.name AS name ORDER BY name'
);

-- ==============================================================================
-- Variable-Length Paths: 1..3 hops
-- ==============================================================================
SELECT 'Test: Variable-length path *1..3' as test_description;

-- 1 hop reaches Bob and Eve.
-- 2 hops reach Charlie and Diana.
-- 3 hops reach Diana again (through Bob->Charlie->Diana).
-- Diana appears twice, once for each path, because a variable-length
-- match returns one row per path.
SELECT * FROM pdb_cypher(
    'MATCH (a:Person {name: ''Alice''})-[*1..3]->(b) RETURN b.name AS name ORDER BY name'
);

-- ==============================================================================
-- Variable-Length Paths: With edge type filter
-- ==============================================================================
SELECT 'Test: Variable-length path with edge type' as test_description;

-- Add a WORKS_WITH edge from Bob to Eve.
SELECT * FROM pdb_cypher(
    'MATCH (a:Person {name: ''Bob''}), (b:Person {name: ''Eve''}) CREATE (a)-[:WORKS_WITH]->(b)'
);

-- Following only KNOWS edges from Bob for up to 2 hops reaches Charlie and
-- Diana, not Eve.
SELECT * FROM pdb_cypher(
    'MATCH (b:Person {name: ''Bob''})-[:KNOWS*1..2]->(c) RETURN c.name AS name ORDER BY name'
);

-- ==============================================================================
-- shortestPath Function
-- ==============================================================================
SELECT 'Test: shortestPath between nodes' as test_description;

-- The shortest path from Alice to Diana.
-- Two paths exist: Alice->Eve->Diana (three nodes) and
-- Alice->Bob->Charlie->Diana (four nodes).
-- shortestPath returns the shorter one as node ids: [Alice, Eve, Diana].
SELECT * FROM pdb_cypher(
    'MATCH (a:Person {name: ''Alice''}), (d:Person {name: ''Diana''}) RETURN shortestPath(a, d) AS path'
);

-- ==============================================================================
-- shortestPath: Same node
-- ==============================================================================
SELECT 'Test: shortestPath same node' as test_description;

SELECT * FROM pdb_cypher(
    'MATCH (a:Person {name: ''Alice''}) RETURN shortestPath(a, a) AS path'
);

-- ==============================================================================
-- shortestPath: Direct neighbors
-- ==============================================================================
SELECT 'Test: shortestPath direct neighbor' as test_description;

SELECT * FROM pdb_cypher(
    'MATCH (a:Person {name: ''Alice''}), (b:Person {name: ''Bob''}) RETURN shortestPath(a, b) AS path'
);

-- ==============================================================================
-- EXISTS Subquery: Basic
-- ==============================================================================
SELECT 'Test: EXISTS subquery - has outgoing KNOWS' as test_description;

-- Find the persons who have at least one outgoing KNOWS edge.
SELECT * FROM pdb_cypher(
    'MATCH (n:Person) WHERE EXISTS { (n)-[:KNOWS]->() } RETURN n.name AS name ORDER BY name'
);

-- ==============================================================================
-- EXISTS Subquery: Negative test
-- ==============================================================================
SELECT 'Test: EXISTS subquery - no outgoing' as test_description;

-- Diana is the only person with no outgoing KNOWS edge.
SELECT * FROM pdb_cypher(
    'MATCH (n:Person) WHERE NOT EXISTS { (n)-[:KNOWS]->() } RETURN n.name AS name ORDER BY name'
);

-- ==============================================================================
-- Verify final state
-- ==============================================================================
SELECT 'Test: Final state verification' as test_description;

SELECT count(*) as total_nodes FROM pdb_nodes;
SELECT count(*) as total_edges FROM pdb_edges;

-- A variable-length match with a zero-hop lower bound includes the start
-- node itself.
SELECT * FROM pdb_cypher('CREATE (:Adv365 {name: "A"})-[:KNOWS]->(:Adv365 {name: "B"})-[:KNOWS]->(:Adv365 {name: "C"})');
SELECT count(*) AS zero_hop FROM pdb_cypher('MATCH (a:Adv365 {name: "A"})-[:KNOWS*0..2]->(b) RETURN b.name');
SELECT count(*) AS one_hop_plus FROM pdb_cypher('MATCH (a:Adv365 {name: "A"})-[:KNOWS*1..2]->(b) RETURN b.name');
SELECT count(*) AS self_only FROM pdb_cypher('MATCH (a:Adv365 {name: "A"})-[:KNOWS*0..0]->(b) RETURN b.name');

-- A label disjunction in WHERE (n:A|B) matches nodes carrying either label.
SELECT * FROM pdb_cypher('CREATE (:Movie385 {title: "Matrix"}), (:Car385 {model: "Tesla"})');
SELECT count(*) AS label_disj FROM pdb_cypher('MATCH (n) WHERE n:Adv365|Movie385 RETURN n');

-- The *dfs hint asks for a depth-first walk; it reaches Y and Z, the same
-- two nodes a breadth-first walk reaches.
SELECT * FROM pdb_cypher('CREATE (:Dfs374 {name: "X"})-[:NEXT]->(:Dfs374 {name: "Y"})-[:NEXT]->(:Dfs374 {name: "Z"})');
SELECT count(*) AS dfs_result FROM pdb_cypher('MATCH (a:Dfs374 {name: "X"})-[*dfs1..2]->(b) RETURN b.name');

SELECT * FROM pdb_cypher('MATCH (n:Adv365) DETACH DELETE n RETURN count(*) AS d');
SELECT * FROM pdb_cypher('MATCH (n:Movie385) DETACH DELETE n RETURN count(*) AS d');
SELECT * FROM pdb_cypher('MATCH (n:Car385) DETACH DELETE n RETURN count(*) AS d');
SELECT * FROM pdb_cypher('MATCH (n:Dfs374) DETACH DELETE n RETURN count(*) AS d');

-- ==============================================================================
-- Cleanup
-- ==============================================================================
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
SELECT 'plexaridb_cypher_advanced tests completed' as status;
