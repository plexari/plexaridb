-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Two behaviours: (1) concatenating lists whose elements have different
-- types returns the combined list; (2) a pattern comprehension starts its
-- match from whichever end is already bound (its anchor), so it reads
-- that node's relationships instead of scanning every node.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Setup: clear and create test data
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

SELECT pdb_create_node(1, 'Movie', '{"title": "The Matrix", "released": 1999}'::jsonb);
SELECT pdb_create_node(2, 'Movie', '{"title": "Inception", "released": 2010}'::jsonb);
SELECT pdb_create_node(3, 'Movie', '{"title": "Interstellar", "released": 2014}'::jsonb);
SELECT pdb_create_node(10, 'Actor', '{"name": "Keanu", "age": 59}'::jsonb);
SELECT pdb_create_node(11, 'Actor', '{"name": "Leo", "age": 49}'::jsonb);

SELECT pdb_create_edge(10, 1, 'ACTED_IN', '{}'::jsonb);
SELECT pdb_create_edge(10, 2, 'ACTED_IN', '{}'::jsonb);
SELECT pdb_create_edge(11, 2, 'ACTED_IN', '{}'::jsonb);
SELECT pdb_create_edge(11, 3, 'ACTED_IN', '{}'::jsonb);

-- ============================================================
-- Section 1: Mixed-type list concatenation returns the combined list
-- ============================================================
SELECT 'Section 1: Mixed-type list concat' AS section;

-- String list + integer list
SELECT * FROM pdb_cypher('RETURN ["hello", "world"] + [1, 2, 3] AS mixed');

-- Integer list + boolean list
SELECT * FROM pdb_cypher('RETURN [1, 2] + [true, false] AS mixed');

-- String + integer + null + float
SELECT * FROM pdb_cypher('RETURN ["a"] + [1] + [null] + [3.14] AS mixed');

-- Empty list concat
SELECT * FROM pdb_cypher('RETURN [] + [1, "two", true] AS mixed');

-- ============================================================
-- Section 2: Pattern comp mixed-type concat from query results
-- ============================================================
SELECT 'Section 2: Pattern comp mixed-type concat' AS section;

-- Concat pattern comps returning different types (titles:string + released:int).
-- Each comprehension is sorted before the concatenation: the Expand
-- feeding them returns rows in no fixed order, which depends on the plan,
-- and what is under test is the mixed-type concatenation, which sorting
-- each half leaves intact.
SELECT * FROM pdb_cypher(
    'MATCH (a:Actor) WHERE a.name = ''Keanu'' RETURN apoc.coll.sort([(a)-[:ACTED_IN]->(m) | m.title]) + apoc.coll.sort([(a)-[:ACTED_IN]->(m) | m.released]) AS mixed'
);

-- ============================================================
-- Section 3: Normal pattern comprehension (start bound)
-- ============================================================
SELECT 'Section 3: Normal anchor (start bound)' AS section;

SELECT * FROM pdb_cypher(
    -- sorted, because the Expand's row order is not fixed (see Section 2)
    'MATCH (a:Actor) WHERE a.name = ''Keanu'' RETURN a.name AS actor, apoc.coll.sort([(a)-[:ACTED_IN]->(m) | m.title]) AS movies'
);

-- ============================================================
-- Section 4: Flipped anchor (end node bound, start unbound)
-- ============================================================
SELECT 'Section 4: Flipped anchor (end bound)' AS section;

-- m is bound from MATCH, a is unbound — should anchor from m and traverse backwards
SELECT * FROM pdb_cypher(
    'MATCH (m:Movie) WHERE m.title = ''Inception'' RETURN m.title AS movie, [(a)-[:ACTED_IN]->(m) | a.name] AS actors'
);

-- ============================================================
-- Section 5: Flipped anchor with left-direction
-- ============================================================
SELECT 'Section 5: Flipped anchor left-direction' AS section;

-- [(m)<-[:ACTED_IN]-(a) | a.name]: m is bound and written first, so the
-- match starts at m and follows its incoming ACTED_IN relationships
SELECT * FROM pdb_cypher(
    'MATCH (m:Movie) WHERE m.title = ''Inception'' RETURN m.title AS movie, [(m)<-[:ACTED_IN]-(a) | a.name] AS actors'
);

-- ============================================================
-- Section 6: Flipped anchor with WHERE filter
-- ============================================================
SELECT 'Section 6: Flipped anchor with WHERE' AS section;

SELECT * FROM pdb_cypher(
    'MATCH (m:Movie) WHERE m.title = ''Inception'' RETURN m.title AS movie, [(a)-[:ACTED_IN]->(m) WHERE a.age > 50 | a.name] AS older_actors'
);

-- ============================================================
-- Section 7: Flipped anchor with label filter on destination
-- ============================================================
SELECT 'Section 7: Flipped anchor with label filter' AS section;

SELECT * FROM pdb_cypher(
    'MATCH (m:Movie) WHERE m.title = ''Inception'' RETURN m.title AS movie, [(a:Actor)-[:ACTED_IN]->(m) | a.name] AS actors'
);

-- ============================================================
-- Section 8: Both variables unbound: the whole pattern, once per outer row
-- ============================================================
SELECT 'Section 8: Both unbound' AS section;

-- Neither end is bound, so the comprehension is the full pattern match:
-- every ACTED_IN edge's actor (a name per edge), not an empty list.
SELECT * FROM pdb_cypher('RETURN apoc.coll.sort([(x)-[:ACTED_IN]->(y) | x.name]) AS result');

-- ============================================================
-- Section 9: Size of mixed list
-- ============================================================
SELECT 'Section 9: Mixed list size' AS section;

SELECT * FROM pdb_cypher('RETURN size(["hello"] + [42] + [true, null]) AS sz');

-- Cleanup
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
