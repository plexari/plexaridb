-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test: Array index optimization
-- Tests: reversed IN pushdown (GIN @> array containment), enumerate() function,
--        and a WHERE filter on one array element by subscript.

-- Load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Helper: strip est-rows from Cypher EXPLAIN output for deterministic tests
CREATE OR REPLACE FUNCTION _test_cypher_explain(q text) RETURNS SETOF jsonb
LANGUAGE SQL AS $$
    SELECT regexp_replace(r::text, '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g')::jsonb
    FROM pdb_cypher(q) AS r;
$$;


-- ============================================================================
-- Setup: create nodes with array-valued properties
-- ============================================================================
SELECT pdb_create_node(34301, 'Arr343', '{"title": "The Matrix", "genres": ["sci-fi", "action"], "scores": [9, 8, 10]}'::jsonb);
SELECT pdb_create_node(34302, 'Arr343', '{"title": "Inception", "genres": ["sci-fi", "thriller"], "scores": [10, 9, 8]}'::jsonb);
SELECT pdb_create_node(34303, 'Arr343', '{"title": "Die Hard", "genres": ["action", "thriller"], "scores": [7, 8, 6]}'::jsonb);
SELECT pdb_create_node(34304, 'Arr343', '{"title": "Blade Runner", "genres": ["sci-fi", "noir"], "scores": [9, 10, 9]}'::jsonb);
SELECT pdb_create_node(34305, 'TagArr', '{"name": "popular", "values": [1, 2, 3]}'::jsonb);

-- ============================================================================
-- Section 1: Basic reversed IN — string in array property
-- ============================================================================
SELECT pdb_cypher('MATCH (m:Arr343) WHERE "sci-fi" IN m.genres RETURN m.title ORDER BY m.title');

-- ============================================================================
-- Section 2: Reversed IN — different string value
-- ============================================================================
SELECT pdb_cypher('MATCH (m:Arr343) WHERE "thriller" IN m.genres RETURN m.title ORDER BY m.title');

-- ============================================================================
-- Section 3: Reversed IN — no match
-- ============================================================================
SELECT pdb_cypher('MATCH (m:Arr343) WHERE "comedy" IN m.genres RETURN m.title ORDER BY m.title');

-- ============================================================================
-- Section 4: Reversed IN — integer in array property
-- ============================================================================
SELECT pdb_cypher('MATCH (m:TagArr) WHERE 2 IN m.values RETURN m.name');

-- ============================================================================
-- Section 5: EXPLAIN shows array containment pushdown
-- ============================================================================
SELECT _test_cypher_explain('EXPLAIN MATCH (m:Arr343) WHERE "sci-fi" IN m.genres RETURN m.title');

-- ============================================================================
-- Section 6: Reversed IN combined with other predicates
-- ============================================================================
SELECT pdb_cypher('MATCH (m:Arr343) WHERE "action" IN m.genres AND m.title STARTS WITH "Die" RETURN m.title');

-- ============================================================================
-- Section 7: enumerate() basic usage
-- ============================================================================
SELECT pdb_cypher('RETURN enumerate(["a", "b", "c"]) AS result');

-- ============================================================================
-- Section 8: enumerate() with UNWIND for index access
-- ============================================================================
SELECT pdb_cypher('WITH ["apple", "banana", "cherry"] AS fruits UNWIND enumerate(fruits) AS pair RETURN pair[0] AS idx, pair[1] AS fruit');

-- ============================================================================
-- Section 9: enumerate() on node array property
-- ============================================================================
SELECT pdb_cypher('MATCH (m:Arr343) WHERE m.title = "The Matrix" UNWIND enumerate(m.genres) AS pair RETURN pair[0] AS idx, pair[1] AS genre');

-- ============================================================================
-- Section 10: enumerate() with empty list
-- ============================================================================
SELECT pdb_cypher('RETURN enumerate([]) AS empty_result');

-- ============================================================================
-- Section 11: A WHERE filter on one array element by subscript
-- ============================================================================
SELECT pdb_cypher('MATCH (m:Arr343) WHERE m.scores[0] > 8 RETURN m.title ORDER BY m.title');

-- ============================================================================
-- Section 12: Forward IN (property IN a literal list) still filters
-- ============================================================================
SELECT pdb_cypher('MATCH (m:Arr343) WHERE m.title IN ["The Matrix", "Inception"] RETURN m.title ORDER BY m.title');

-- ============================================================================
-- Cleanup
-- ============================================================================
DELETE FROM pdb_nodes WHERE node_id BETWEEN 34301 AND 34305;

-- ====================================================================
-- Reversed IN / array containment
-- 'value' IN n.array_property pushed down using GIN @> operator.
-- ====================================================================

-- Setup: three RI531 nodes with a tags array
SELECT pdb_create_node(53101, 'RI531', '{"name": "Alice", "tags": ["admin", "dev"]}'::jsonb);
SELECT pdb_create_node(53102, 'RI531', '{"name": "Bob", "tags": ["dev", "ops"]}'::jsonb);
SELECT pdb_create_node(53103, 'RI531', '{"name": "Carol", "tags": ["ops", "mgr"]}'::jsonb);

-- Reversed IN: string in array property
SELECT pdb_cypher('MATCH (n:RI531) WHERE "admin" IN n.tags RETURN n.name ORDER BY n.name');

-- Reversed IN: different value
SELECT pdb_cypher('MATCH (n:RI531) WHERE "ops" IN n.tags RETURN n.name ORDER BY n.name');

-- Reversed IN: no match
SELECT pdb_cypher('MATCH (n:RI531) WHERE "qa" IN n.tags RETURN n.name');

-- EXPLAIN shows array containment pushdown
SELECT _test_cypher_explain('EXPLAIN MATCH (n:RI531) WHERE "dev" IN n.tags RETURN n.name');

-- Combined: reversed IN + other predicate
SELECT pdb_cypher('MATCH (n:RI531) WHERE "dev" IN n.tags AND n.name STARTS WITH "A" RETURN n.name');

-- Cleanup of the RI531 nodes
DELETE FROM pdb_nodes WHERE node_id BETWEEN 53101 AND 53103;
