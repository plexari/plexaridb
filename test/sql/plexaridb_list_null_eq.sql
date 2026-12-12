-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test: List equality with null propagation
-- Verifies openCypher-compliant null propagation in list comparisons.
-- [null] = [null] is null, not true: comparing null with null gives null.

-- Load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- Section 1: lists of different lengths - [] = [null] is false
SELECT pdb_cypher('RETURN [] = [null] AS r', '{}');

-- Section 2: Null propagation - [null] = [null] should be null
SELECT pdb_cypher('RETURN [null] = [null] AS r', '{}');

-- Section 3: Mixed null propagation
SELECT pdb_cypher('RETURN [1, null] = [1, null] AS r', '{}');
SELECT pdb_cypher('RETURN [1, null] = [1, 2] AS r', '{}');
SELECT pdb_cypher('RETURN [1, null] = [2, null] AS r', '{}');

-- Section 4: Non-null list equality (should still work)
SELECT pdb_cypher('RETURN [1] = [1] AS r', '{}');
SELECT pdb_cypher('RETURN [] = [] AS r', '{}');
SELECT pdb_cypher('RETURN [1, 2] = [1, 2, 3] AS r', '{}');
SELECT pdb_cypher('RETURN [1, 2] = [1, 2] AS r', '{}');

-- Section 5: NEQ with null propagation
SELECT pdb_cypher('RETURN [null] <> [null] AS r', '{}');
SELECT pdb_cypher('RETURN [1] <> [2] AS r', '{}');

-- Section 6: Nested list null propagation
SELECT pdb_cypher('RETURN [[null]] = [[null]] AS r', '{}');

-- Section 7: nodes and relationships compare by identity.  A property
-- stored as JSON null (by a raw insert or an import) would make a
-- member-by-member comparison answer null; an entity still equals itself
-- and only itself.  Node 930001 and relationship 930001 share an id and are not
-- equal.  A map with a null member stays null.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (930001, 'EQ330', ARRAY['EQ330'], '{"k": 1, "born": null}'),
  (930002, 'EQ330', ARRAY['EQ330'], '{"k": 2, "born": null}'),
  (930003, 'EQ330', ARRAY['EQ330'], '{"k": 3, "born": 1990}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
  (930001, 930001, 930002, 'EQR330', '{"w": null}'),
  (930002, 930002, 930003, 'EQR330', '{"w": 1}');
CREATE TEMP TABLE eq330_form (f int, q text);
INSERT INTO eq330_form VALUES
 (1, 'MATCH (n:EQ330 {k: 1}) RETURN n = n AS same, n <> n AS differ, [n] = [n] AS lists, n IN [n] AS member, CASE n WHEN n THEN 1 ELSE 0 END AS cased'),
 (2, 'MATCH (n:EQ330 {k: 1}) WITH n MATCH (m:EQ330 {k: 1}) RETURN n = m AS same, n <> m AS differ'),
 (3, 'MATCH (n:EQ330 {k: 1}), (m:EQ330 {k: 2}) RETURN n = m AS same, n <> m AS differ'),
 (4, 'MATCH (a:EQ330 {k: 1})-[r:EQR330]->(b) RETURN r = r AS same, startNode(r) = a AS from_a, endNode(r) = b AS to_b, a = r AS node_rel, a = {k: 1, born: null} AS node_map'),
 (5, 'MATCH p = (a:EQ330 {k: 1})-[:EQR330]->(b)-[:EQR330]->(c) RETURN p = p AS same, nodes(p) = [a, b, c] AS nodes_of'),
 (6, 'MATCH (a:EQ330), (b:EQ330) WHERE a = b RETURN count(*) AS pairs'),
 (7, 'MATCH p = shortestPath((a:EQ330 {k: 1})-[:EQR330*..3]-(b:EQ330 {k: 3})) RETURN all(i IN range(0, length(p) - 1) WHERE startNode(relationships(p)[i]) = nodes(p)[i] AND endNode(relationships(p)[i]) = nodes(p)[i + 1]) AS joined'),
 (8, 'RETURN {a: null} = {a: null} AS maps, {a: 1, _id: 2} = {a: 1, _id: 2} AS id_maps');
SELECT 'unbuilt' AS way, f, r FROM eq330_form, pdb_cypher(q) r ORDER BY f;
SELECT public.test_store_build() IS NOT NULL AS eq330_built;
SELECT 'built' AS way, f, r FROM eq330_form, pdb_cypher(q) r ORDER BY f;
SET plexaridb.shortest_csr = off;
SELECT 'built, shortest_csr off' AS way, f, r FROM eq330_form, pdb_cypher(q) r WHERE f = 7;
RESET plexaridb.shortest_csr;
DROP TABLE eq330_form;
DELETE FROM pdb_edges WHERE edge_type = 'EQR330';
DELETE FROM pdb_nodes WHERE node_type = 'EQ330';
