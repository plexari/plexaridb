-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Load extension
CREATE EXTENSION IF NOT EXISTS plexaridb;

-- ==============================================================================
-- PlexariDB Cypher Duplicate Alias Detection Test
-- ==============================================================================
-- Checks that two explicit aliases with one name in a RETURN or WITH are
-- refused.  The projection keeps one slot per output name, so a second
-- column under the same name would silently replace the first one's value.
-- ==============================================================================

SET client_min_messages TO warning;

-- Clean slate
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

SELECT pdb_create_node(1, 'Person', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(2, 'Person', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_edge(1, 2, 'KNOWS', '{}'::jsonb);

RESET client_min_messages;

-- ==============================================================================
-- Test 1: Duplicate alias in RETURN → error
-- ==============================================================================
SELECT 'Test 1: RETURN duplicate alias → error' AS test;
SELECT * FROM pdb_cypher('RETURN 1 AS a, 2 AS a');

-- ==============================================================================
-- Test 2: Triple duplicate alias in RETURN → error
-- ==============================================================================
SELECT 'Test 2: RETURN triple duplicate → error' AS test;
SELECT * FROM pdb_cypher('RETURN 1 AS x, 2 AS x, 3 AS x');

-- ==============================================================================
-- Test 3: Duplicate alias in WITH → error
-- ==============================================================================
SELECT 'Test 3: WITH duplicate alias → error' AS test;
SELECT * FROM pdb_cypher('MATCH (n:Person) WITH n.name AS x, n.age AS x RETURN x');

-- ==============================================================================
-- Test 4: Distinct explicit aliases → OK
-- ==============================================================================
SELECT 'Test 4: distinct aliases' AS test;
SELECT * FROM pdb_cypher('RETURN 1 AS a, 2 AS b, 3 AS c');

-- ==============================================================================
-- Test 5: Prefix aliases (a, ab, abc) → OK (no false positive)
-- ==============================================================================
SELECT 'Test 5: prefix aliases no collision' AS test;
SELECT * FROM pdb_cypher('RETURN 1 AS a, 2 AS ab, 3 AS abc');

-- ==============================================================================
-- Test 6: Two properties with the same key and no alias → OK
-- (RETURN a.name, b.name names its columns "a.name" and "b.name")
-- ==============================================================================
SELECT 'Test 6: implicit property aliases OK' AS test;
SELECT * FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b:Person)
    RETURN a.name, b.name
');

-- ==============================================================================
-- Test 7: Two explicit aliases with one name over different expressions → error
-- ==============================================================================
SELECT 'Test 7: explicit dup with different expr → error' AS test;
SELECT * FROM pdb_cypher('MATCH (n:Person) RETURN n.name AS val, n.age AS val');

-- ==============================================================================
-- Test 8: Same var different props with explicit aliases → OK
-- ==============================================================================
SELECT 'Test 8: same var different props explicit aliases' AS test;
SELECT * FROM pdb_cypher('
    MATCH (n:Person {name: "Alice"})
    RETURN n.name AS name, n.age AS age
');

-- ==============================================================================
-- Cleanup
-- ==============================================================================
SET client_min_messages TO warning;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
RESET client_min_messages;
