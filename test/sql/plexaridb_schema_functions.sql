-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Tests for schema functions: type() and EXISTS(expr)
-- type() on single relationships and on relationship lists, and EXISTS() as a
-- scalar property predicate beside the EXISTS { } subquery.

-- Setup
CREATE EXTENSION IF NOT EXISTS plexaridb;

SELECT pdb_create_node(1, 'Person', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(2, 'Person', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_node(3, 'Person', '{"name": "Carol"}'::jsonb);
SELECT pdb_create_node(4, 'Animal', '{"species": "Dog"}'::jsonb);
SELECT pdb_create_edge(1, 2, 'KNOWS', '{"since": 2020}'::jsonb);
SELECT pdb_create_edge(2, 3, 'LIKES', '{"since": 2021}'::jsonb);
SELECT pdb_create_edge(3, 4, 'OWNS', '{"year": 2023}'::jsonb);

-- 1. type() on single relationship
SELECT * FROM pdb_cypher('MATCH (a:Person {name: "Alice"})-[r:KNOWS]->(b) RETURN type(r) AS t');

-- 2. type() on variable-length path relationship list (2-hop chain)
SELECT * FROM pdb_cypher('MATCH (a:Person {name: "Alice"})-[r*1..2]->(c:Person {name: "Carol"}) RETURN type(r) AS types');

-- 3. type() on longer path (3-hop chain)
SELECT * FROM pdb_cypher('MATCH (a:Person {name: "Alice"})-[r*1..3]->(d:Animal) RETURN type(r) AS types');

-- 4. type() on null returns null
SELECT * FROM pdb_cypher('RETURN type(null) AS t');

-- 5. EXISTS(n.property) scalar - existing property
SELECT * FROM pdb_cypher('MATCH (n:Person) WHERE EXISTS(n.name) RETURN n.name ORDER BY n.name');

-- 6. EXISTS(n.property) scalar - non-existent property (no results)
SELECT * FROM pdb_cypher('MATCH (n:Person) WHERE EXISTS(n.email) RETURN n.name ORDER BY n.name');

-- 7. EXISTS(n.property) scalar - partial property (only some nodes have age)
SELECT * FROM pdb_cypher('MATCH (n:Person) WHERE EXISTS(n.age) RETURN n.name ORDER BY n.name');

-- 8. EXISTS { subquery } works beside the scalar form
SELECT * FROM pdb_cypher('MATCH (a:Person) WHERE EXISTS { (a)-[:KNOWS]->() } RETURN a.name ORDER BY a.name');

-- 9. NOT EXISTS(n.property)
SELECT * FROM pdb_cypher('MATCH (n:Person) WHERE NOT EXISTS(n.age) RETURN n.name ORDER BY n.name');

-- 10. type() combined with EXISTS
SELECT * FROM pdb_cypher('MATCH (a)-[r]->(b) WHERE EXISTS(a.name) RETURN a.name, type(r) AS t ORDER BY a.name, t');

-- Cleanup
