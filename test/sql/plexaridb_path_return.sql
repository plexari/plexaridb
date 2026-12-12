-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- plexaridb_path_return.sql
-- Tests for: Path return, named relationship variables, RETURN * with paths.
-- RETURN must carry a path value, and the variables beside it, intact.

-- ============================================================================
-- Setup
-- ============================================================================

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
-- Wipe ids we explicitly assign + any stray Person rows so MATCH (n:Person)
-- in the body sees only ours.  Reset the edge id sequence so the _id
-- fields in a returned path are deterministic.
DELETE FROM pdb_edge_scope WHERE edge_id IN (SELECT edge_id FROM pdb_edges WHERE from_node IN (1,2,3,4) OR to_node IN (1,2,3,4));
DELETE FROM pdb_edges WHERE from_node IN (1,2,3,4) OR to_node IN (1,2,3,4);
DELETE FROM pdb_node_graphs WHERE node_id IN (SELECT node_id FROM pdb_nodes WHERE node_labels @> ARRAY['Person']::text[]);
DELETE FROM pdb_nodes WHERE node_labels @> ARRAY['Person']::text[] OR node_id IN (1,2,3,4);
SELECT setval('pdb_edge_id_seq', 1, false);
RESET client_min_messages;

-- Create test graph
SELECT pdb_create_node(1, 'Person', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(2, 'Person', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_node(3, 'Person', '{"name": "Carol", "age": 35}'::jsonb);
SELECT pdb_create_node(4, 'Person', '{"name": "Dave", "age": 28}'::jsonb);
SELECT pdb_create_edge(1, 2, 'KNOWS', '{"since": 2020}'::jsonb);
SELECT pdb_create_edge(2, 3, 'KNOWS', '{"since": 2021}'::jsonb);
SELECT pdb_create_edge(3, 4, 'KNOWS', '{"since": 2022}'::jsonb);
SELECT pdb_create_edge(1, 3, 'LIKES', '{"weight": 0.8}'::jsonb);

-- ============================================================================
-- Section 1: Named path variable (RETURN p)
-- ============================================================================

-- 1a. Basic named path
SELECT pdb_cypher('MATCH p = (a:Person {name: "Alice"})-[:KNOWS]->(b:Person) RETURN p');

-- 1b. Named path with property access
SELECT pdb_cypher('MATCH p = (a:Person)-[:KNOWS]->(b:Person) RETURN p, a.name ORDER BY a.name');

-- 1c. Named path with nodes() and relationships()
SELECT pdb_cypher('MATCH p = (a:Person {name: "Alice"})-[:KNOWS]->(b:Person {name: "Bob"}) RETURN nodes(p) AS n, relationships(p) AS r');

-- 1d. length() on path
SELECT pdb_cypher('MATCH p = (a:Person {name: "Alice"})-[:KNOWS]->(b:Person) RETURN length(p) AS len, b.name ORDER BY b.name');

-- ============================================================================
-- Section 2: Named relationship variable with property access
-- ============================================================================

-- 2a. RETURN a.name, b.name alongside named relationship r
SELECT pdb_cypher('MATCH (a:Person)-[r:KNOWS]->(b:Person) RETURN a.name AS an, b.name AS bn, r.since ORDER BY a.name');

-- 2b. RETURN with different ordering: r first, then properties
SELECT pdb_cypher('MATCH (a:Person)-[r:KNOWS]->(b:Person) RETURN r.since AS since, a.name AS an, b.name AS bn ORDER BY a.name');

-- 2c. Multiple property accesses with named relationship
SELECT pdb_cypher('MATCH (a:Person)-[r:KNOWS]->(b:Person) RETURN a.name, a.age, b.name, b.age, r ORDER BY a.name');

-- 2d. Named relationship with different type
SELECT pdb_cypher('MATCH (a:Person)-[r:LIKES]->(b:Person) RETURN a.name, b.name, r.weight');

-- ============================================================================
-- Section 3: Variable-length path with relationship list
-- ============================================================================

-- 3a. Variable-length path returns relationship list
SELECT pdb_cypher('MATCH (a:Person {name: "Alice"})-[r:KNOWS*1..2]->(b:Person) RETURN b.name, r ORDER BY b.name');

-- 3b. Variable-length path with path variable AND relationship list
SELECT pdb_cypher('MATCH p = (a:Person {name: "Alice"})-[r:KNOWS*1..3]->(b:Person {name: "Dave"}) RETURN r, length(p) AS len');

-- 3c. RETURN * with variable-length path
SELECT pdb_cypher('MATCH p = (a:Person {name: "Alice"})-[:KNOWS*1..2]->(b:Person {name: "Carol"}) RETURN *');

-- ============================================================================
-- Section 4: RETURN * with named relationships
-- ============================================================================

-- 4a. RETURN * includes path, nodes, and relationship
SELECT pdb_cypher('MATCH p = (a:Person {name: "Alice"})-[r:KNOWS]->(b:Person {name: "Bob"}) RETURN *');

-- 4b. RETURN * without path variable
SELECT pdb_cypher('MATCH (a:Person)-[r:KNOWS]->(b:Person) RETURN * ORDER BY a.name LIMIT 1');

-- ============================================================================
-- Section 5: Edge cases
-- ============================================================================

-- 5a. Relationship variable used in WHERE
SELECT pdb_cypher('MATCH (a:Person)-[r:KNOWS]->(b:Person) WHERE r.since > 2020 RETURN a.name, b.name, r.since ORDER BY a.name');

-- 5b. Multiple patterns with named relationships
SELECT pdb_cypher('MATCH (a:Person)-[r1:KNOWS]->(b:Person)-[r2:KNOWS]->(c:Person) RETURN a.name, c.name, r1.since, r2.since ORDER BY a.name');

-- 5c. Named path with aggregation
SELECT pdb_cypher('MATCH p = (a:Person)-[:KNOWS]->(b:Person) RETURN a.name, count(p) AS path_count ORDER BY a.name');

-- ============================================================================
-- Cleanup
-- ============================================================================

