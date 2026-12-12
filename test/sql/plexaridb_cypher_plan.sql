-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- PlexariDB Cypher Planner Tests
-- Tests semantic analysis and query plan generation

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Helper: EXPLAIN output with the row estimates (est-rows), which vary
-- from run to run, replaced by N.
CREATE OR REPLACE FUNCTION _test_explain(q text) RETURNS text
LANGUAGE SQL AS $$
    SELECT regexp_replace(pdb_cypher_explain(q), '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g');
$$;

-- ==============================================================================
-- Basic Query Plans
-- ==============================================================================

SELECT 'Plan: simple MATCH RETURN' as test_description;
SELECT _test_explain('MATCH (n) RETURN n');

SELECT 'Plan: MATCH with label' as test_description;
SELECT _test_explain('MATCH (n:Person) RETURN n');

SELECT 'Plan: MATCH with WHERE' as test_description;
SELECT _test_explain('MATCH (n:Person) WHERE n.age > 30 RETURN n');

SELECT 'Plan: RETURN with alias' as test_description;
SELECT _test_explain('MATCH (n) RETURN n.name AS name');

SELECT 'Plan: RETURN *' as test_description;
SELECT _test_explain('MATCH (n) RETURN *');

-- ==============================================================================
-- Relationship Patterns
-- ==============================================================================

SELECT 'Plan: right relationship' as test_description;
SELECT _test_explain('MATCH (a)-[r:KNOWS]->(b) RETURN a, b');

SELECT 'Plan: left relationship' as test_description;
SELECT _test_explain('MATCH (a)<-[r:KNOWS]-(b) RETURN a, b');

SELECT 'Plan: undirected relationship' as test_description;
SELECT _test_explain('MATCH (a)-[r:KNOWS]-(b) RETURN a, b');

SELECT 'Plan: multi-hop path' as test_description;
SELECT _test_explain('MATCH (a)-[:KNOWS]->(b)-[:WORKS_AT]->(c) RETURN a, c');

-- ==============================================================================
-- Variable-Length Paths
-- ==============================================================================

SELECT 'Plan: variable-length path bounded' as test_description;
SELECT _test_explain('MATCH (a)-[*1..3]->(b) RETURN a, b');

SELECT 'Plan: variable-length path unbounded' as test_description;
SELECT _test_explain('MATCH (a)-[*]->(b) RETURN a, b');

-- ==============================================================================
-- Sorting and Pagination
-- ==============================================================================

SELECT 'Plan: ORDER BY' as test_description;
SELECT _test_explain('MATCH (n) RETURN n ORDER BY n.name');

SELECT 'Plan: ORDER BY DESC' as test_description;
SELECT _test_explain('MATCH (n) RETURN n ORDER BY n.age DESC');

SELECT 'Plan: SKIP and LIMIT' as test_description;
SELECT _test_explain('MATCH (n) RETURN n SKIP 5 LIMIT 10');

SELECT 'Plan: DISTINCT' as test_description;
SELECT _test_explain('MATCH (n) RETURN DISTINCT n.type');

-- ==============================================================================
-- Aggregation
-- ==============================================================================

SELECT 'Plan: count aggregation' as test_description;
SELECT _test_explain('MATCH (n) RETURN count(n)');

SELECT 'Plan: group by with aggregation' as test_description;
SELECT _test_explain('MATCH (n) RETURN n.type, count(n) AS cnt');

-- ==============================================================================
-- WITH Clause
-- ==============================================================================

SELECT 'Plan: WITH pipeline' as test_description;
SELECT _test_explain('MATCH (n) WITH n.name AS name RETURN name');

SELECT 'Plan: WITH WHERE' as test_description;
SELECT _test_explain('MATCH (n) WITH n, count(*) AS cnt WHERE cnt > 1 RETURN n');

-- ==============================================================================
-- Write Operations
-- ==============================================================================

SELECT 'Plan: CREATE node' as test_description;
SELECT _test_explain('CREATE (n:Person {name: ''Alice''})');

SELECT 'Plan: CREATE relationship' as test_description;
SELECT _test_explain('MATCH (a:Person), (b:Person) CREATE (a)-[:KNOWS]->(b)');

SELECT 'Plan: DELETE' as test_description;
SELECT _test_explain('MATCH (n) DELETE n');

SELECT 'Plan: DETACH DELETE' as test_description;
SELECT _test_explain('MATCH (n) DETACH DELETE n');

SELECT 'Plan: SET property' as test_description;
SELECT _test_explain('MATCH (n) SET n.name = ''Bob''');

-- ==============================================================================
-- UNWIND
-- ==============================================================================

SELECT 'Plan: UNWIND' as test_description;
SELECT _test_explain('UNWIND [1, 2, 3] AS x RETURN x');

-- ==============================================================================
-- UNION
-- ==============================================================================

SELECT 'Plan: UNION' as test_description;
SELECT _test_explain('MATCH (n:A) RETURN n UNION MATCH (m:B) RETURN m');  -- label-absent: planned, never run

SELECT 'Plan: UNION ALL' as test_description;
SELECT _test_explain('MATCH (n:A) RETURN n UNION ALL MATCH (m:B) RETURN m');  -- label-absent: planned, never run

-- ==============================================================================
-- Complex Queries
-- ==============================================================================

SELECT 'Plan: full pipeline' as test_description;
SELECT _test_explain('MATCH (n:Person) WHERE n.age > 25 WITH n ORDER BY n.age DESC LIMIT 10 RETURN n.name, n.age');

SELECT 'Plan: multiple patterns (cartesian)' as test_description;
SELECT _test_explain('MATCH (a:Person), (b:Company) RETURN a, b');  -- label-absent: planned, never run

-- ==============================================================================
-- Semantic Analysis Errors
-- ==============================================================================

SELECT 'Error: undefined variable in WHERE' as test_description;
SELECT _test_explain('MATCH (n) WHERE x.age > 30 RETURN n');

SELECT 'Error: undefined variable in RETURN' as test_description;
SELECT _test_explain('MATCH (n) RETURN x');

SELECT 'Error: RETURN * with no vars' as test_description;
SELECT _test_explain('RETURN *');

-- ====================================================================
-- _id pushdown into ScanNodes (primary key filter)
-- WHERE n._id = X pushes down to ScanNodes as node_id = X.
-- ====================================================================

-- EXPLAIN shows [id=X] on ScanNodes for _id filter
SELECT _test_explain('MATCH (n) WHERE n._id = 5000 RETURN n')
    LIKE '%id=5000%' AS has_id_pushdown;

-- No [id=X] without _id filter
SELECT _test_explain('MATCH (n) RETURN count(n)')
    NOT LIKE '%[id=%' AS no_id_pushdown;

-- _id pushdown in path start pattern
SELECT _test_explain('MATCH (a)-[r]->(b) WHERE a._id = 1 RETURN b')
    LIKE '%id=1%' AS id_in_path_start;

-- _id pushdown in the start node of a variable-length pattern
SELECT _test_explain('MATCH (a)-[*1..3]->(b) WHERE a._id = 1 RETURN b')
    LIKE '%id=1%' AS id_in_vle_start;

-- ====================================================================
-- Edge queries filtered by relationship type and by an edge property
-- return the right rows.
-- ====================================================================

-- Setup: three E530P nodes joined by E530_KNOWS and E530_LIKES edges.
SELECT pdb_create_node(53001, 'E530P', '{"name": "Alice"}'::jsonb);
SELECT pdb_create_node(53002, 'E530P', '{"name": "Bob"}'::jsonb);
SELECT pdb_create_node(53003, 'E530P', '{"name": "Carol"}'::jsonb);
SELECT pdb_create_edge(53001, 53002, 'E530_KNOWS', '{"since": 2020}'::jsonb);
SELECT pdb_create_edge(53001, 53003, 'E530_LIKES', '{"since": 2021}'::jsonb);
SELECT pdb_create_edge(53002, 53003, 'E530_KNOWS', '{"since": 2019}'::jsonb);

-- Edge type filtering
SELECT * FROM pdb_cypher('MATCH (a:E530P)-[r:E530_KNOWS]->(b:E530P) RETURN a.name, b.name ORDER BY a.name, b.name') AS r;

-- Mixed edge types
SELECT * FROM pdb_cypher('MATCH (a:E530P)-[r]->(b:E530P) RETURN a.name, b.name, type(r) ORDER BY a.name, b.name') AS r;

-- Edge property predicate
SELECT * FROM pdb_cypher('MATCH (a:E530P)-[r:E530_KNOWS]->(b:E530P) WHERE r.since > 2019 RETURN a.name, b.name') AS r;

-- Cleanup of the E530P nodes and their edges.
DELETE FROM pdb_edges WHERE from_node BETWEEN 53001 AND 53003;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 53001 AND 53003;

-- ====================================================================
-- WHERE id(n) = X, id(n) IN [...] and n._id IN [...] return the right nodes.
-- ====================================================================

-- Setup: three ID561 nodes.
SELECT pdb_create_node(56101, 'ID561', '{"name": "Alice"}'::jsonb);
SELECT pdb_create_node(56102, 'ID561', '{"name": "Bob"}'::jsonb);
SELECT pdb_create_node(56103, 'ID561', '{"name": "Carol"}'::jsonb);

-- id(n) = X correctness
SELECT * FROM pdb_cypher('MATCH (n:ID561) WHERE id(n) = 56101 RETURN n.name') AS r;

-- id(n) IN [list] correctness
SELECT * FROM pdb_cypher('MATCH (n:ID561) WHERE id(n) IN [56101, 56103] RETURN n.name ORDER BY n.name') AS r;

-- n._id IN [list] correctness
SELECT * FROM pdb_cypher('MATCH (n:ID561) WHERE n._id IN [56101, 56103] RETURN n.name ORDER BY n.name') AS r;

-- Cleanup of the ID561 nodes.
DELETE FROM pdb_nodes WHERE node_id BETWEEN 56101 AND 56103;

-- ====================================================================
-- Cartesian products: the same two patterns written in either order
-- return the same rows.
-- ====================================================================

-- Setup: two Cart662P nodes and two Cart662M nodes.
SELECT pdb_cypher('CREATE (a:Cart662P {name: "Alice", age: 30})');
SELECT pdb_cypher('CREATE (b:Cart662P {name: "Bob", age: 25})');
SELECT pdb_cypher('CREATE (m1:Cart662M {title: "Matrix"})');
SELECT pdb_cypher('CREATE (m2:Cart662M {title: "Inception"})');

-- Two-pattern Cartesian (Person, Movie) both orderings
SELECT * FROM pdb_cypher('MATCH (a:Cart662P), (b:Cart662M) RETURN a.name, b.title ORDER BY a.name, b.title') AS r;

SELECT * FROM pdb_cypher('MATCH (b:Cart662M), (a:Cart662P) RETURN a.name, b.title ORDER BY a.name, b.title') AS r;

-- Cartesian with inline property filter
SELECT * FROM pdb_cypher('MATCH (a:Cart662P {name: "Alice"}), (b:Cart662M) RETURN a.name, b.title ORDER BY b.title') AS r;

-- WHERE predicate with Cartesian
SELECT * FROM pdb_cypher('MATCH (a:Cart662P), (b:Cart662M) WHERE a.age > 28 RETURN a.name, b.title ORDER BY a.name, b.title') AS r;

-- EXPLAIN: the plan scans the nodes with ScanNodes.
SELECT _test_explain('MATCH (b:Cart662M), (a:Cart662P {name: "Alice"}) RETURN a.name, b.title')
    LIKE '%ScanNodes%' AS has_scan;

-- Cleanup of the Cart662P and Cart662M nodes.
SELECT pdb_cypher('MATCH (n:Cart662P) DELETE n');
SELECT pdb_cypher('MATCH (n:Cart662M) DELETE n');

-- ====================================================================
-- Multi-hop patterns
-- A two-hop pattern plans as Expand operators.
-- ====================================================================

-- EXPLAIN: multi-hop path plan
SELECT _test_explain('MATCH (a)-[:KNOWS]->(b)-[:WORKS_AT]->(c) RETURN a, c')
    LIKE '%Expand%' AS has_expand_multihop;

-- ====================================================================
-- Relationship types in the plan
-- The plan text names the relationship type the pattern asks for.
-- ====================================================================

-- EXPLAIN: the relationship type KNOWS appears in the plan.
SELECT _test_explain('MATCH (a)-[:KNOWS]->(b) RETURN a, b')
    LIKE '%KNOWS%' AS has_edge_literal;

SELECT 'plexaridb_cypher_plan tests completed' as status;
