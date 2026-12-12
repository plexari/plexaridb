-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- plexaridb_nonexistent_object.sql
-- Verifies: properties() on nonexistent/null objects after MERGE, DELETE,
-- OPTIONAL MATCH, CASE WHEN, EXISTS subquery

-- Setup
CREATE EXTENSION IF NOT EXISTS plexaridb;
ALTER SEQUENCE IF EXISTS pdb_edge_id_seq RESTART WITH 1;

SELECT pdb_create_node(1, 'Obj304', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(2, 'Obj304', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_node(3, 'Obj304', '{"name": "Charlie", "age": 35}'::jsonb);
SELECT pdb_create_edge(1, 2, 'KNOWS', '{"since": 2020}'::jsonb);

-- Test 1: MERGE + properties() in RETURN
SELECT * FROM pdb_cypher('
    MERGE (n:Merged304 {name: "Test1"})
    RETURN properties(n) AS props
', NULL);

-- Test 2: MERGE + ORDER BY with property access
SELECT * FROM pdb_cypher('
    MERGE (n:Merged304 {name: "Test2"})
    RETURN n.name AS name
    ORDER BY n.name
', NULL);

-- Test 3: OPTIONAL MATCH with properties() on unmatched node
SELECT * FROM pdb_cypher('
    MATCH (a:Obj304 {name: "Alice"})
    OPTIONAL MATCH (a)-[:LIKES]->(b:Obj304)
    RETURN a.name AS a_name, properties(b) AS b_props
', NULL);

-- Test 4: CASE WHEN with null node + properties
SELECT * FROM pdb_cypher('
    MATCH (a:Obj304)
    OPTIONAL MATCH (a)-[:LIKES]->(b)
    RETURN a.name AS name,
           CASE WHEN b IS NOT NULL THEN properties(b) ELSE null END AS b_props
    ORDER BY a.name
', NULL);

-- Test 5: MERGE multiple then ORDER BY
SELECT * FROM pdb_cypher('
    MERGE (a:Merged304 {name: "Z_last"})
    MERGE (b:Merged304 {name: "A_first"})
    RETURN a.name AS a_name, b.name AS b_name
    ORDER BY a.name
', NULL);

-- Test 6: DELETE then RETURN properties of deleted node
SELECT * FROM pdb_cypher('
    MATCH (n:Obj304 {name: "Charlie"})
    DELETE n
    RETURN n.name AS deleted_name
', NULL);

-- Test 7: CASE WHEN with EXISTS subquery
SELECT * FROM pdb_cypher('
    MATCH (a:Obj304)
    RETURN a.name AS name,
           CASE WHEN EXISTS { MATCH (a)-[:KNOWS]->() } THEN true ELSE false END AS has_friends
    ORDER BY a.name
', NULL);

-- Test 8: properties() on MATCH with empty result (no error)
SELECT * FROM pdb_cypher('
    MATCH (n:NonExistent304) // -- label-absent: a match that finds nothing
    RETURN properties(n) AS props
', NULL);

-- Test 9: OPTIONAL MATCH chain with properties on null
SELECT * FROM pdb_cypher('
    MATCH (a:Obj304 {name: "Alice"})
    OPTIONAL MATCH (a)-[:KNOWS]->(b)
    OPTIONAL MATCH (b)-[:KNOWS]->(c)
    RETURN a.name AS a_name, b.name AS b_name, properties(c) AS c_props
', NULL);

-- Test 10: MERGE with ON CREATE SET + properties in ORDER BY
SELECT * FROM pdb_cypher('
    MERGE (n:Merged304 {name: "OnCreateTest"})
    ON CREATE SET n.created = true
    RETURN properties(n) AS props
    ORDER BY n.name
', NULL);

-- Test 11: DELETE with WHERE condition and RETURN
SELECT * FROM pdb_cypher('
    MATCH (n:Merged304)
    WITH n, n.name AS name
    WHERE name = "Test1" OR name = "Test2"
    DELETE n
    RETURN name
    ORDER BY name
', NULL);

-- Test 12: UNWIND null + properties
SELECT * FROM pdb_cypher('
    WITH null AS items
    UNWIND items AS item
    RETURN properties(item) AS props
', NULL);

-- Test 13: collect after OPTIONAL MATCH with null nodes
SELECT * FROM pdb_cypher('
    MATCH (a:Obj304 {name: "Alice"})
    OPTIONAL MATCH (a)-[:LIKES]->(b)
    RETURN a.name AS name, collect(properties(b)) AS friend_props
', NULL);

-- Test 14: EXISTS in WHERE with properties
SELECT * FROM pdb_cypher('
    MATCH (a:Obj304)
    WHERE EXISTS { MATCH (a)-[:KNOWS]->(b) WHERE b.age > 20 }
    RETURN a.name AS name, properties(a) AS props
', NULL);

-- Cleanup
