-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- LIMIT pushdown through Expand chains + dedup pushdown
-- Tests that LIMIT propagates through multi-hop Expand chains and
-- reduces intermediate result sizes.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Setup: Create a graph with multiple paths
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

-- Create nodes
SELECT pdb_create_node(1, 'Person', '{"name": "Alice"}'::jsonb);
SELECT pdb_create_node(2, 'Person', '{"name": "Bob"}'::jsonb);
SELECT pdb_create_node(3, 'Person', '{"name": "Charlie"}'::jsonb);
SELECT pdb_create_node(4, 'Person', '{"name": "Diana"}'::jsonb);
SELECT pdb_create_node(5, 'Person', '{"name": "Eve"}'::jsonb);
SELECT pdb_create_node(6, 'City', '{"name": "NYC"}'::jsonb);
SELECT pdb_create_node(7, 'City', '{"name": "LA"}'::jsonb);
SELECT pdb_create_node(8, 'City', '{"name": "SF"}'::jsonb);
SELECT pdb_create_node(9, 'Company', '{"name": "Acme"}'::jsonb);
SELECT pdb_create_node(10, 'Company', '{"name": "Beta"}'::jsonb);

-- Create edges
SELECT pdb_create_edge(1, 2, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(1, 3, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(2, 4, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(3, 4, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(2, 5, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(3, 5, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(1, 6, 'LIVES_IN', '{}'::jsonb);
SELECT pdb_create_edge(2, 6, 'LIVES_IN', '{}'::jsonb);
SELECT pdb_create_edge(3, 7, 'LIVES_IN', '{}'::jsonb);
SELECT pdb_create_edge(4, 6, 'LIVES_IN', '{}'::jsonb);
SELECT pdb_create_edge(5, 8, 'LIVES_IN', '{}'::jsonb);
SELECT pdb_create_edge(4, 9, 'WORKS_AT', '{}'::jsonb);
SELECT pdb_create_edge(5, 10, 'WORKS_AT', '{}'::jsonb);

-- ============================================================
-- Section 1: LIMIT with single-hop Expand
-- ============================================================
SELECT 'Section 1: LIMIT single-hop' AS section;

SELECT * FROM pdb_cypher('MATCH (a:Person)-[:KNOWS]->(b) RETURN b.name LIMIT 2');

-- ============================================================
-- Section 2: LIMIT with multi-hop Expand chain
-- ============================================================
SELECT 'Section 2: LIMIT multi-hop' AS section;

SELECT * FROM pdb_cypher('MATCH (a:Person {name: ''Alice''})-[:KNOWS]->(b)-[:KNOWS]->(c) RETURN c.name ORDER BY c.name LIMIT 2');

-- ============================================================
-- Section 3: LIMIT through Expand to destination properties
-- ============================================================
SELECT 'Section 3: LIMIT expand to properties' AS section;

SELECT * FROM pdb_cypher('MATCH (a:Person {name: ''Alice''})-[:KNOWS]->(b)-[:LIVES_IN]->(c:City) RETURN c.name ORDER BY c.name LIMIT 1');

-- ============================================================
-- Section 4: LIMIT with three-hop chain
-- ============================================================
SELECT 'Section 4: three-hop LIMIT' AS section;

SELECT * FROM pdb_cypher('MATCH (a:Person {name: ''Alice''})-[:KNOWS]->(b)-[:KNOWS]->(c)-[:WORKS_AT]->(d) RETURN d.name ORDER BY d.name LIMIT 2');

-- ============================================================
-- Section 5: LIMIT 1 with multi-hop
-- ============================================================
SELECT 'Section 5: LIMIT 1 multi-hop' AS section;

SELECT * FROM pdb_cypher('MATCH (a:Person {name: ''Alice''})-[:KNOWS]->(b)-[:KNOWS]->(c) RETURN c.name LIMIT 1');

-- ============================================================
-- Section 6: Single-hop DISTINCT (dedup pushdown)
-- ============================================================
SELECT 'Section 6: single-hop DISTINCT' AS section;

-- Multiple people live in NYC; DISTINCT should return it once
SELECT * FROM pdb_cypher('MATCH (a:Person)-[:LIVES_IN]->(c:City {name: ''NYC''}) RETURN DISTINCT c.name');

-- ============================================================
-- Section 7: Full result correctness (no LIMIT)
-- ============================================================
SELECT 'Section 7: full result correctness' AS section;

SELECT * FROM pdb_cypher('MATCH (a:Person)-[:LIVES_IN]->(c:City) RETURN a.name, c.name ORDER BY a.name, c.name');

-- ============================================================
-- Section 8: LIMIT with SKIP
-- ============================================================
SELECT 'Section 8: LIMIT with SKIP' AS section;

SELECT * FROM pdb_cypher('MATCH (a:Person)-[:KNOWS]->(b) RETURN b.name ORDER BY b.name SKIP 1 LIMIT 2');

-- Cleanup
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
