-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- STARTS WITH, ENDS WITH and CONTAINS in a MATCH are pushed down into the
-- SQL the executor writes.  The tests check the answers, that LIKE's
-- metacharacters in the operand are escaped, and the EXPLAIN output.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Helper: strip non-deterministic est-rows from EXPLAIN output
CREATE OR REPLACE FUNCTION _test_explain(q text) RETURNS text
LANGUAGE SQL AS $$
    SELECT regexp_replace(pdb_cypher_explain(q), '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g');
$$;

-- ====================================================================
-- Setup
-- ====================================================================
SELECT pdb_cypher('CREATE (n:SW297 {name: "hello_world"})');
SELECT pdb_cypher('CREATE (n:SW297 {name: "hello%test"})');
SELECT pdb_cypher('CREATE (n:SW297 {name: "helloXtest"})');
SELECT pdb_cypher('CREATE (n:SW297 {name: "goodbye_world"})');

-- ====================================================================
-- Test 1: STARTS WITH basic
-- ====================================================================
SELECT pdb_cypher('MATCH (n:SW297) WHERE n.name STARTS WITH "hello" RETURN n.name AS name ORDER BY n.name');

-- ====================================================================
-- Test 2: STARTS WITH with % metachar — must match only literal %
-- ====================================================================
SELECT pdb_cypher('MATCH (n:SW297) WHERE n.name STARTS WITH "hello%" RETURN n.name AS name ORDER BY n.name');

-- ====================================================================
-- Test 3: STARTS WITH with _ metachar — must match only literal _
-- ====================================================================
SELECT pdb_cypher('MATCH (n:SW297) WHERE n.name STARTS WITH "hello_" RETURN n.name AS name ORDER BY n.name');

-- ====================================================================
-- Test 4: ENDS WITH basic
-- ====================================================================
SELECT pdb_cypher('MATCH (n:SW297) WHERE n.name ENDS WITH "world" RETURN n.name AS name ORDER BY n.name');

-- ====================================================================
-- Test 5: ENDS WITH with % metachar
-- ====================================================================
SELECT pdb_cypher('MATCH (n:SW297) WHERE n.name ENDS WITH "%test" RETURN n.name AS name ORDER BY n.name');

-- ====================================================================
-- Test 6: CONTAINS basic
-- ====================================================================
SELECT pdb_cypher('MATCH (n:SW297) WHERE n.name CONTAINS "lo" RETURN n.name AS name ORDER BY n.name');

-- ====================================================================
-- Test 7: CONTAINS with % metachar
-- ====================================================================
SELECT pdb_cypher('MATCH (n:SW297) WHERE n.name CONTAINS "lo%" RETURN n.name AS name ORDER BY n.name');

-- ====================================================================
-- Test 8: CONTAINS with _ metachar — only literal _ matches
-- ====================================================================
SELECT pdb_cypher('MATCH (n:SW297) WHERE n.name CONTAINS "o_w" RETURN n.name AS name ORDER BY n.name');

-- ====================================================================
-- Test 9: EXPLAIN shows pushdown
-- ====================================================================
SELECT pdb_cypher('EXPLAIN MATCH (n:SW297) WHERE n.name STARTS WITH "hello" RETURN n.name');

-- ====================================================================
-- Cleanup
-- ====================================================================
SELECT pdb_cypher('MATCH (n:SW297) DELETE n');

-- ====================================================================
-- CONTAINS expression pushdown for index usage
-- CONTAINS, STARTS WITH, ENDS WITH predicates pushed to SQL WHERE.
-- ====================================================================

-- Setup: SW525 nodes and SW525_ACT edges
SELECT pdb_create_node(52501, 'SW525', '{"title": "The Matrix", "year": 1999}'::jsonb);
SELECT pdb_create_node(52502, 'SW525', '{"title": "Matrix Reloaded", "year": 2003}'::jsonb);
SELECT pdb_create_node(52503, 'SW525', '{"title": "Matrix Revolutions", "year": 2003}'::jsonb);
SELECT pdb_create_node(52504, 'SW525', '{"title": "Batman Begins", "year": 2005}'::jsonb);
SELECT pdb_create_node(52505, 'SW525', '{"title": "Batman Returns", "year": 1992}'::jsonb);
SELECT pdb_create_node(52506, 'SW525A', '{"name": "Keanu"}'::jsonb);
SELECT pdb_create_edge(52506, 52501, 'SW525_ACT', '{"character": "Neo Anderson"}'::jsonb);
SELECT pdb_create_edge(52506, 52502, 'SW525_ACT', '{"character": "Neo"}'::jsonb);

-- CONTAINS on ScanNodes
SELECT pdb_cypher('MATCH (m:SW525) WHERE m.title CONTAINS "Matrix" RETURN m.title ORDER BY m.title');

-- CONTAINS case-sensitive (no match)
SELECT pdb_cypher('MATCH (m:SW525) WHERE m.title CONTAINS "matrix" RETURN m.title');

-- STARTS WITH
SELECT pdb_cypher('MATCH (m:SW525) WHERE m.title STARTS WITH "Bat" RETURN m.title ORDER BY m.title');

-- ENDS WITH
SELECT pdb_cypher('MATCH (m:SW525) WHERE m.title ENDS WITH "turns" RETURN m.title');

-- EXPLAIN: CONTAINS pushdown
SELECT _test_explain('MATCH (m:SW525) WHERE m.title CONTAINS "Matrix" RETURN m.title')
    LIKE '%pushdown%' AS contains_pushdown;

-- CONTAINS on Expand destination
SELECT pdb_cypher('MATCH (p:SW525A)-[:SW525_ACT]->(m:SW525) WHERE m.title CONTAINS "Reload" RETURN m.title');

-- CONTAINS on edge property
SELECT pdb_cypher('MATCH (p:SW525A)-[r:SW525_ACT]->(m:SW525) WHERE r.character CONTAINS "Neo" RETURN p.name, r.character ORDER BY r.character');

-- CONTAINS + equality combined
SELECT pdb_cypher('MATCH (m:SW525) WHERE m.title CONTAINS "Matrix" AND m.year = 2003 RETURN m.title ORDER BY m.title');

-- Non-matching CONTAINS returns empty
SELECT pdb_cypher('MATCH (m:SW525) WHERE m.title CONTAINS "Spiderman" RETURN m.title');

-- Cleanup of the SW525 rows
DELETE FROM pdb_edges WHERE from_node BETWEEN 52501 AND 52506;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 52501 AND 52506;
