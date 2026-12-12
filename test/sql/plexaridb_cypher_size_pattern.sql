-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Load extension
CREATE EXTENSION IF NOT EXISTS plexaridb;

-- ==============================================================================
-- PlexariDB Cypher size((pattern)) test
-- ==============================================================================
-- Tests OpenCypher-compatible size() with inline pattern expressions
-- for computing node degree: size((n)-[:TYPE]->())
-- ==============================================================================

SET client_min_messages TO warning;

-- Clean slate
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- Create test graph:
--   Alice -[:KNOWS]-> Bob
--   Alice -[:KNOWS]-> Carol
--   Bob   -[:LIKES]-> Carol
--   Bob   -[:WORKS_AT]-> TechCorp
SELECT pdb_create_node(1, 'Person', '{"name": "Alice"}'::jsonb);
SELECT pdb_create_node(2, 'Person', '{"name": "Bob"}'::jsonb);
SELECT pdb_create_node(3, 'Person', '{"name": "Carol"}'::jsonb);
SELECT pdb_create_node(4, 'Company', '{"name": "TechCorp"}'::jsonb);
SELECT pdb_create_edge(1, 2, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(1, 3, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(2, 3, 'LIKES', '{}'::jsonb);
SELECT pdb_create_edge(2, 4, 'WORKS_AT', '{}'::jsonb);

RESET client_min_messages;

-- ==============================================================================
-- Test 1: size() with outgoing typed pattern
-- ==============================================================================
SELECT 'Test 1: size((p)-[:KNOWS]->())' AS test;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    RETURN p.name AS name, size((p)-[:KNOWS]->()) AS knows_out
    ORDER BY name
');

-- ==============================================================================
-- Test 2: size() with any outgoing edge
-- ==============================================================================
SELECT 'Test 2: size((p)-[]->())' AS test;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    RETURN p.name AS name, size((p)-[]->()) AS out_degree
    ORDER BY name
');

-- ==============================================================================
-- Test 3: size() with incoming edges
-- ==============================================================================
SELECT 'Test 3: size((p)<-[]-())' AS test;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    RETURN p.name AS name, size((p)<-[]-()) AS in_degree
    ORDER BY name
');

-- ==============================================================================
-- Test 4: size() equivalent to COUNT {} (same results)
-- ==============================================================================
SELECT 'Test 4: size() == COUNT {}' AS test;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    RETURN p.name AS name,
           size((p)-[:KNOWS]->()) AS sz,
           COUNT { (p)-[:KNOWS]->() } AS cnt
    ORDER BY name
');

-- ==============================================================================
-- Test 5: size() in WHERE clause for filtering
-- ==============================================================================
SELECT 'Test 5: WHERE size((p)-[:KNOWS]->()) > 0' AS test;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    WHERE size((p)-[:KNOWS]->()) > 0
    RETURN p.name AS name
    ORDER BY name
');

-- ==============================================================================
-- Test 6: length() alias works too
-- ==============================================================================
SELECT 'Test 6: length((p)-[:KNOWS]->())' AS test;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    RETURN p.name AS name, length((p)-[:KNOWS]->()) AS knows_out
    ORDER BY name
');

-- ==============================================================================
-- Test 7: size() with multi-hop pattern
-- ==============================================================================
SELECT 'Test 7: size((p)-[:KNOWS]->()-[:LIKES]->())' AS test;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    RETURN p.name AS name, size((p)-[:KNOWS]->()-[:LIKES]->()) AS knows_likes
    ORDER BY name
');

-- ==============================================================================
-- Test 8: size(string) still counts characters
-- ==============================================================================
SELECT 'Test 8: size(string) regression' AS test;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    RETURN p.name AS name, size(p.name) AS name_len
    ORDER BY name
');

-- ==============================================================================
-- Test 9: size(list) still counts elements
-- ==============================================================================
SELECT 'Test 9: size(list) regression' AS test;
SELECT * FROM pdb_cypher('
    RETURN size([1, 2, 3]) AS list_size
');

-- ==============================================================================
-- Test 10: size() of a parenthesized expression that is not a pattern
-- ==============================================================================
SELECT 'Test 10: size((list)) parenthesized expr regression' AS test;
SELECT * FROM pdb_cypher('
    RETURN size(([1, 2, 3, 4, 5])) AS list_size
');

-- ==============================================================================
-- Test 11: size() with label filter on target node
-- ==============================================================================
SELECT 'Test 11: size((p)-[:KNOWS]->(:Person))' AS test;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    RETURN p.name AS name, size((p)-[]->(:Company)) AS works_at
    ORDER BY name
');

-- ==============================================================================
-- Cleanup
-- ==============================================================================
SET client_min_messages TO warning;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
RESET client_min_messages;
