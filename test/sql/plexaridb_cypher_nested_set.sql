-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Nested property/array SET and SET +=
-- Tests: nested property paths, array subscripts, property merge

-- Load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Setup: clean slate
SELECT pdb_cypher('MATCH (n:NestTest) DETACH DELETE n');

-- ============================================================
-- Section 1: Nested property path SET
-- ============================================================

-- Create node with nested JSONB
SELECT pdb_cypher('CREATE (n:NestTest {name: "obj", data: {a: 1, b: 2, c: {x: 100, y: 200}}}) RETURN n.name');

-- SET nested property: n.data.a = 42
SELECT pdb_cypher('MATCH (n:NestTest {name: "obj"}) SET n.data.a = 42 RETURN n.data');

-- SET deeply nested property: n.data.c.x = 999
SELECT pdb_cypher('MATCH (n:NestTest {name: "obj"}) SET n.data.c.x = 999 RETURN n.data.c');

-- Verify both changes persisted
SELECT pdb_cypher('MATCH (n:NestTest {name: "obj"}) RETURN n.data');

-- ============================================================
-- Section 2: Array subscript SET
-- ============================================================

-- Create node with array property
SELECT pdb_cypher('CREATE (n:NestTest {name: "arr", items: [10, 20, 30, 40, 50]}) RETURN n.name');

-- SET array element: items[0] = 111
SELECT pdb_cypher('MATCH (n:NestTest {name: "arr"}) SET n.items[0] = 111 RETURN n.items');

-- SET array element: items[3] = 444
SELECT pdb_cypher('MATCH (n:NestTest {name: "arr"}) SET n.items[3] = 444 RETURN n.items');

-- Verify both changes persisted
SELECT pdb_cypher('MATCH (n:NestTest {name: "arr"}) RETURN n.items');

-- ============================================================
-- Section 3: SET += property merge
-- ============================================================

-- Create a simple node
SELECT pdb_cypher('CREATE (n:NestTest {name: "merge", age: 30}) RETURN n.name');

-- Merge new properties
SELECT pdb_cypher('MATCH (n:NestTest {name: "merge"}) SET n += {color: "blue", size: 10} RETURN n.color, n.size');

-- Verify original properties preserved
SELECT pdb_cypher('MATCH (n:NestTest {name: "merge"}) RETURN n.name, n.age, n.color, n.size');

-- Override existing property via merge
SELECT pdb_cypher('MATCH (n:NestTest {name: "merge"}) SET n += {age: 31, newprop: true} RETURN n.age, n.newprop');

-- ============================================================
-- Section 4: A top-level SET beside the nested forms
-- ============================================================

-- A top-level SET replaces one property
SELECT pdb_cypher('MATCH (n:NestTest {name: "merge"}) SET n.name = "simple" RETURN n.name');

-- Verify
SELECT pdb_cypher('MATCH (n:NestTest {name: "simple"}) RETURN n.name, n.age');

-- ============================================================
-- Section 5: Edge cases
-- ============================================================

-- SET nested path where intermediate exists
SELECT pdb_cypher('MATCH (n:NestTest {name: "obj"}) SET n.data.b = [1,2,3] RETURN n.data.b');

-- SET auto-creates missing intermediate objects (single level)
SELECT pdb_cypher('MATCH (n:NestTest {name: "obj"}) SET n.missing.deep = 42 RETURN n.missing');

-- SET auto-creates multiple missing intermediate objects (deep path)
SELECT pdb_cypher('MATCH (n:NestTest {name: "obj"}) SET n.deep.x.y.z = "leaf" RETURN n.deep');

-- Adding a sibling preserves the previously created intermediate
SELECT pdb_cypher('MATCH (n:NestTest {name: "obj"}) SET n.missing.other = "kept" RETURN n.missing');

-- Cleanup
SELECT pdb_cypher('MATCH (n:NestTest) DETACH DELETE n');
