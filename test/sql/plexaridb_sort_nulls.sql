-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test: ORDER BY null handling for vertices/edges with missing properties
-- Checks the order of vertices and edges sorted on a property some lack.
--
-- Cypher orders null after every other value, and DESC is the exact reverse
-- of ASC: nulls sort last ascending and first descending.  Every path agrees:
-- the executor's Sort, and the SQL a pushdown writes (which must not use
-- PostgreSQL's NULLS LAST under DESC).
--
-- Verifies:
-- 1. UNWIND with nulls: last ascending, first descending
-- 2. Nodes with missing properties: the same, through the sort pushdown
-- 3. Edges with missing properties: the same
-- 4. Multi-key ORDER BY with nulls in different positions
-- 5. Mixed types with nulls
-- 6. All-null and empty result sets
-- 7. ORDER BY with LIMIT and nulls
-- 8. ORDER BY aggregate with null groups

-- ============================================================================
-- Setup
-- ============================================================================

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

-- Create nodes: some have "score", some have "rank", some have both, some have neither
-- Missing properties return null when accessed via n.prop
SELECT pdb_cypher('CREATE (:Item278 {name: "Alpha", score: 10, rank: 3})');
SELECT pdb_cypher('CREATE (:Item278 {name: "Bravo", score: 30})');
SELECT pdb_cypher('CREATE (:Item278 {name: "Charlie", rank: 1})');
SELECT pdb_cypher('CREATE (:Item278 {name: "Delta"})');
SELECT pdb_cypher('CREATE (:Item278 {name: "Echo", score: 20, rank: 5})');

-- Create edges with varying weight property
SELECT pdb_cypher('MATCH (a:Item278 {name: "Alpha"}), (b:Item278 {name: "Bravo"}) CREATE (a)-[:LINK {weight: 5}]->(b)');
SELECT pdb_cypher('MATCH (a:Item278 {name: "Bravo"}), (b:Item278 {name: "Charlie"}) CREATE (a)-[:LINK]->(b)');
SELECT pdb_cypher('MATCH (a:Item278 {name: "Charlie"}), (b:Item278 {name: "Delta"}) CREATE (a)-[:LINK {weight: 2}]->(b)');
SELECT pdb_cypher('MATCH (a:Item278 {name: "Delta"}), (b:Item278 {name: "Echo"}) CREATE (a)-[:LINK {weight: 8}]->(b)');

-- ============================================================================
-- Section 1: UNWIND with nulls — ASC (baseline, nulls last)
-- ============================================================================

SELECT 'Section 1: UNWIND nulls ASC' AS section;

SELECT * FROM pdb_cypher('
  UNWIND [3, null, 1, null, 2] AS val
  RETURN val ORDER BY val ASC
');

-- ============================================================================
-- Section 2: UNWIND with nulls — DESC (nulls first)
-- ============================================================================

SELECT 'Section 2: UNWIND nulls DESC' AS section;

SELECT * FROM pdb_cypher('
  UNWIND [3, null, 1, null, 2] AS val
  RETURN val ORDER BY val DESC
');

-- ============================================================================
-- Section 3: Node property ORDER BY ASC — missing properties sort last
-- ============================================================================

SELECT 'Section 3: Node missing property ASC' AS section;

-- "score" missing on Charlie and Delta — should sort last
SELECT * FROM pdb_cypher('
  MATCH (n:Item278)
  RETURN n.name AS name, n.score AS score
  ORDER BY n.score ASC
');

-- ============================================================================
-- Section 4: Node property ORDER BY DESC — missing properties sort first
-- ============================================================================

SELECT 'Section 4: Node missing property DESC' AS section;

SELECT * FROM pdb_cypher('
  MATCH (n:Item278)
  RETURN n.name AS name, n.score AS score
  ORDER BY n.score DESC
');

-- ============================================================================
-- Section 5: Edge property ORDER BY — missing weights
-- ============================================================================

SELECT 'Section 5: Edge missing property sort' AS section;

-- weight: 5, missing, 2, 8 — missing weight sorts last ascending, first descending
SELECT * FROM pdb_cypher('
  MATCH (a:Item278)-[r:LINK]->(b:Item278)
  RETURN a.name AS src, b.name AS dst, r.weight AS weight
  ORDER BY r.weight ASC
');

SELECT * FROM pdb_cypher('
  MATCH (a:Item278)-[r:LINK]->(b:Item278)
  RETURN a.name AS src, b.name AS dst, r.weight AS weight
  ORDER BY r.weight DESC
');

-- ============================================================================
-- Section 6: Multi-key ORDER BY with nulls
-- ============================================================================

SELECT 'Section 6: Multi-key ORDER BY with nulls' AS section;

-- Sort by score ASC (nulls last), then by name ASC
SELECT * FROM pdb_cypher('
  MATCH (n:Item278)
  RETURN n.name AS name, n.score AS score
  ORDER BY n.score ASC, n.name ASC
');

-- Sort by score DESC (nulls first), then by name DESC
SELECT * FROM pdb_cypher('
  MATCH (n:Item278)
  RETURN n.name AS name, n.score AS score
  ORDER BY n.score DESC, n.name DESC
');

-- ============================================================================
-- Section 7: Mixed types with nulls in ORDER BY
-- ============================================================================

SELECT 'Section 7: Mixed types with nulls' AS section;

-- Cypher type ordering: STRING < BOOLEAN < NUMBER < null; DESC reverses it
SELECT * FROM pdb_cypher('
  UNWIND [42, null, "hello", true, null, false, 7] AS val
  RETURN val ORDER BY val ASC
');

SELECT * FROM pdb_cypher('
  UNWIND [42, null, "hello", true, null, false, 7] AS val
  RETURN val ORDER BY val DESC
');

-- ============================================================================
-- Section 8: All-null ORDER BY
-- ============================================================================

SELECT 'Section 8: All-null ORDER BY' AS section;

SELECT * FROM pdb_cypher('
  UNWIND [null, null, null] AS val
  RETURN val ORDER BY val
');

-- ============================================================================
-- Section 9: ORDER BY with LIMIT and nulls
-- ============================================================================

SELECT 'Section 9: ORDER BY with LIMIT and nulls' AS section;

-- Top 3 by score ASC — should get 3 lowest non-null scores
SELECT * FROM pdb_cypher('
  MATCH (n:Item278)
  RETURN n.name AS name, n.score AS score
  ORDER BY n.score ASC
  LIMIT 3
');

-- Top 3 by score DESC — the nulls first, then the highest score
SELECT * FROM pdb_cypher('
  MATCH (n:Item278)
  RETURN n.name AS name, n.score AS score
  ORDER BY n.score DESC
  LIMIT 3
');

-- ============================================================================
-- Section 10: Second property with nulls (rank)
-- ============================================================================

SELECT 'Section 10: Second property with nulls' AS section;

-- "rank" missing on Bravo and Delta — both sort last ascending, first descending
SELECT * FROM pdb_cypher('
  MATCH (n:Item278)
  RETURN n.name AS name, n.rank AS rank
  ORDER BY n.rank ASC
');

SELECT * FROM pdb_cypher('
  MATCH (n:Item278)
  RETURN n.name AS name, n.rank AS rank
  ORDER BY n.rank DESC
');

-- ============================================================================
-- Section 11: ORDER BY aggregate with null groups
-- ============================================================================

SELECT 'Section 11: Aggregate ORDER BY with nulls' AS section;

-- count per score group — missing-score nodes grouped under null
SELECT * FROM pdb_cypher('
  MATCH (n:Item278)
  RETURN n.score AS score, count(n) AS cnt
  ORDER BY n.score ASC
');

-- ============================================================================
-- Section 12: Single null among non-nulls DESC
-- ============================================================================

SELECT 'Section 12: Single null DESC' AS section;

SELECT * FROM pdb_cypher('
  UNWIND [10, null, 5] AS val
  RETURN val ORDER BY val DESC
');

-- ============================================================================
-- Cleanup
-- ============================================================================

SELECT * FROM pdb_cypher('MATCH (n:Item278) DETACH DELETE n');
