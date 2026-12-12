-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Load extension
CREATE EXTENSION IF NOT EXISTS plexaridb;

-- ==============================================================================
-- Writes to a deleted node or relationship, and UNION de-duplication
-- ==============================================================================
-- A SET or REMOVE on a node or relationship the same statement deleted
-- raises an error, as does a MERGE that rebinds a deleted variable.
-- UNION compares the returned columns only, so equal rows from two
-- branches that bind different variables collapse into one.
-- ==============================================================================

SET client_min_messages TO warning;

-- Clean slate
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- Test graph: Alice -[:KNOWS]-> Bob -[:KNOWS]-> Charlie
SELECT pdb_create_node(400, 'Person', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(401, 'Person', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_node(402, 'Person', '{"name": "Charlie", "age": 35}'::jsonb);
SELECT pdb_create_edge(400, 401, 'KNOWS', '{"since": 2020}'::jsonb);
SELECT pdb_create_edge(401, 402, 'KNOWS', '{"since": 2021}'::jsonb);

RESET client_min_messages;

-- ==============================================================================
-- Test 1: DETACH DELETE node + SET property on same node → ERROR
-- ==============================================================================
-- Neo4j: "Trying to set properties on a deleted object"
SELECT pdb_cypher('
  MATCH (n:Person {name: "Alice"})
  DETACH DELETE n
  SET n.age = 99
  RETURN n.name AS name
');

-- The statement above failed and rolled back: Alice is unchanged and
-- keeps her one relationship to Bob.
SELECT properties->>'age' AS alice_age,
       (SELECT count(*) FROM pdb_edges WHERE from_node = 400 AND to_node = 401) AS alice_knows_bob
FROM pdb_nodes WHERE node_id = 400;

-- ==============================================================================
-- Test 2: DELETE edge + SET property on edge → ERROR
-- ==============================================================================
SELECT pdb_cypher('
  MATCH (a:Person {name: "Alice"})-[r:KNOWS]->(b:Person {name: "Bob"})
  DELETE r
  SET r.since = 2025
  RETURN r
');

-- The statement above rolled back: the relationship is still there, with
-- its old value.
SELECT properties->>'age' AS alice_age,
       (SELECT count(*) FROM pdb_edges WHERE from_node = 400 AND to_node = 401) AS alice_knows_bob
FROM pdb_nodes WHERE node_id = 400;
SELECT properties->>'since' AS since FROM pdb_edges WHERE from_node = 400 AND to_node = 401;

-- ==============================================================================
-- Test 3: DETACH DELETE node + REMOVE property → ERROR
-- ==============================================================================
SELECT pdb_cypher('
  MATCH (n:Person {name: "Alice"})
  DETACH DELETE n
  REMOVE n.age
  RETURN n.name AS name
');

-- The statement above rolled back: Alice keeps her age and relationship.
SELECT properties->>'age' AS alice_age,
       (SELECT count(*) FROM pdb_edges WHERE from_node = 400 AND to_node = 401) AS alice_knows_bob
FROM pdb_nodes WHERE node_id = 400;

-- ==============================================================================
-- Test 4: DETACH DELETE node + MERGE same variable → ERROR
-- ==============================================================================
SELECT pdb_cypher('
  MATCH (n:Person {name: "Alice"})
  DETACH DELETE n
  MERGE (n:Person {name: "Alice"})
  RETURN n.name AS name
');

-- The statement above rolled back: Alice keeps her age and relationship.
SELECT properties->>'age' AS alice_age,
       (SELECT count(*) FROM pdb_edges WHERE from_node = 400 AND to_node = 401) AS alice_knows_bob
FROM pdb_nodes WHERE node_id = 400;

-- ==============================================================================
-- Test 5: DETACH DELETE one node, SET another → succeeds
-- ==============================================================================
SELECT pdb_cypher('
  MATCH (a:Person {name: "Alice"}), (b:Person {name: "Bob"})
  DETACH DELETE a
  SET b.updated = true
  RETURN b.name AS name, b.updated AS updated
');

-- Test 5 deleted Alice and her relationship, so this finds no row.  She
-- is created again for the tests below, which read only nodes.
SELECT properties->>'age' AS alice_age,
       (SELECT count(*) FROM pdb_edges WHERE from_node = 400 AND to_node = 401) AS alice_knows_bob
FROM pdb_nodes WHERE node_id = 400;

SET client_min_messages TO warning;
SELECT pdb_create_node(400, 'Person', '{"name": "Alice", "age": 30}'::jsonb);
RESET client_min_messages;

-- ==============================================================================
-- Test 6: UNION (which is UNION DISTINCT) returns equal rows once
-- Both branches return the row {name: "Alice"}, so the result is one row.
-- The comparison covers the returned columns only, not the variables
-- each branch binds (`n` in the first branch, `m` in the second).
-- ==============================================================================
SELECT pdb_cypher('
  MATCH (n:Person {name: "Alice"})
  RETURN n.name AS name
  UNION
  MATCH (m:Person {name: "Alice"})
  RETURN m.name AS name
');

-- ==============================================================================
-- Test 7: SET on a node nothing deleted succeeds and returns the new value
-- ==============================================================================
SELECT pdb_cypher('
  MATCH (n:Person {name: "Bob"})
  SET n.visited = true
  RETURN n.name AS name, n.visited AS visited
');

-- ==============================================================================
-- Test 8: Alice, Bob and Charlie all exist after the tests above
-- ==============================================================================
SELECT pdb_cypher('
  MATCH (n:Person)
  RETURN n.name AS name
  ORDER BY n.name
');

-- ====================================================================
-- The indexes a delete by label uses
-- Checks that the graph tables carry the pdb_graph_idx indexes that a
-- delete by label reads its nodes and relationships through.
-- ====================================================================

-- The node table carries no B-tree: the graph store keeps it as a
-- pdb_graph_am table, and its key index is a pdb_graph_idx index.
SELECT count(*) >= 1 AS has_node_id_gidx
FROM pg_indexes WHERE tablename = 'pdb_nodes' AND indexdef LIKE '%pdb_graph_idx%';

-- The topology carries no B-tree (it is a pdb_graph_am table, out of
-- the heap); the store's pdb_graph_idx indexes serve the topology,
-- edge_id included.
SELECT count(*) >= 1 AS has_edge_id_gidx
FROM pg_indexes WHERE tablename = 'pdb_edges_topology' AND indexdef LIKE '%pdb_graph_idx%';

-- A delete by label finds its nodes through pdb_nodes_labels, a
-- pdb_graph_idx index that answers label containment on node_labels
-- from the store's nodes grouped by label.
SELECT count(*) >= 1 AS has_label_gidx
FROM pg_indexes WHERE tablename = 'pdb_nodes' AND indexname = 'pdb_nodes_labels'
  AND indexdef LIKE '%pdb_graph_idx%' AND indexdef LIKE '%node_labels%';

-- DETACH DELETE by label: two D433P nodes and one D433C node, with a
-- relationship from the first D433P node to each of the others.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT v.* FROM (VALUES
    (43301, 'Person', ARRAY['D433P'], '{"name": "A"}'::jsonb),
    (43302, 'Person', ARRAY['D433P'], '{"name": "B"}'::jsonb),
    (43303, 'Company', ARRAY['D433C'], '{"name": "C"}'::jsonb))
    AS v (node_id, node_type, node_labels, properties)
WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = v.node_id);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (43301, 43301, 43302, 'D433K'), (43302, 43301, 43303, 'D433W');

-- DETACH DELETE by label
SELECT pdb_cypher('MATCH (n:D433P) DETACH DELETE n');

-- Only the D433C node remains.
SELECT count(*) AS remaining FROM pdb_nodes WHERE node_id BETWEEN 43301 AND 43303;

-- Both relationships went with the deleted nodes.
SELECT count(*) AS remaining_edges FROM pdb_edges WHERE edge_id BETWEEN 43301 AND 43302;

-- Cleanup: remove the D433C node.
DELETE FROM pdb_nodes WHERE node_id BETWEEN 43301 AND 43303;

-- ==============================================================================
-- A write checks the type of the value it writes and of its target
--
-- SET n = / += take a map, a node or a relationship (copying its
-- properties); anything else -- null, a number, a string, a list, a path
-- -- raises 42804 rather than becoming the node's properties.  A node, a
-- relationship or a path anywhere in a property value raises 42804, since
-- stored it would be a map carrying the internal keys a node or
-- relationship value is built with (`_id`, `_labels`, ...); a map stays a
-- property value, and so does one that merely names `_id`.  SET n.p
-- refuses a list of maps (openCypher TCK feature Set1, scenario 10); a map
-- entry may hold one.  DELETE
-- of a path deletes its nodes and relationships, of a list each element,
-- and of anything else raises; a SET or REMOVE on a target that is no
-- node or relationship raises.  On a null target each is a no-op.  Each
-- form runs in a rolled-back block from the same graph: a W392B node
-- joined by a W392R relationship to a W392O node, and a W392C node.
-- ==============================================================================
SELECT count(*) FROM pdb_cypher('CREATE (:W392B {k: 1})-[:W392R {w: 3}]->(:W392O {q: 2}), (:W392C {k: 9})');

CREATE FUNCTION v392_try(q text, setup text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE st text;
BEGIN
  BEGIN
    IF setup IS NOT NULL THEN
      PERFORM count(*) FROM pdb_cypher(setup);
    END IF;
    PERFORM count(*) FROM pdb_cypher(q);
    SELECT coalesce(string_agg(node_labels[1] || '=' || properties::text, ' ' ORDER BY node_labels[1], properties::text), '')
           || ' | ' || coalesce((SELECT string_agg(edge_type || '=' || properties::text, ' ' ORDER BY edge_type, properties::text)
                                 FROM pdb_edges WHERE edge_type LIKE 'W392%'), '')
      INTO st FROM pdb_nodes WHERE node_labels[1] LIKE 'W392%';
    RAISE EXCEPTION 'v392 state: %', st;
  EXCEPTION WHEN others THEN
    IF SQLERRM LIKE 'v392 state: %' THEN
      RETURN substr(SQLERRM, 13);
    END IF;
    RETURN SQLSTATE || ': ' || regexp_replace(split_part(SQLERRM, ' at line', 1), 'node [0-9]+', 'node N');
  END;
END $$;

CREATE TEMP TABLE v392_form (k text, form text, q text, setup text);
INSERT INTO v392_form VALUES
 ('S1', 'SET b = a node copies its properties', 'MATCH (b:W392B), (o:W392O) SET b = o', NULL),
 ('S2', 'SET b += a relationship adds its properties', 'MATCH (b:W392B)-[r:W392R]->() SET b += r', NULL),
 ('S3', 'SET b = a map', 'MATCH (b:W392B) SET b = {x: 1}', NULL),
 ('S4', 'SET b += a map with a null entry', 'MATCH (b:W392B) SET b += {k: null, x: 1}', NULL),
 ('S5', 'SET b = null', 'MATCH (b:W392B) SET b = null', NULL),
 ('S6', 'SET b += null', 'MATCH (b:W392B) SET b += null', NULL),
 ('S7', 'SET b += a null variable', 'MATCH (b:W392B) OPTIONAL MATCH (z:W392None) SET b += z', NULL),  -- label-absent: W392None is never written; the OPTIONAL MATCH binds null
 ('S8', 'SET b = a number', 'MATCH (b:W392B) SET b = 5', NULL),
 ('S9', 'SET b = a string', 'MATCH (b:W392B) SET b = ''x''', NULL),
 ('S10', 'SET b = a list', 'MATCH (b:W392B) SET b = [1, 2]', NULL),
 ('S11', 'SET b += a list of maps', 'MATCH (b:W392B) SET b += [{a: 1}]', NULL),
 ('S12', 'SET b = a boolean', 'MATCH (b:W392B) SET b = true', NULL),
 ('S13', 'SET b = a path', 'MATCH p = (b:W392B)-[:W392R]->() SET b = p', NULL),
 ('S14', 'SET b = a number from UNWIND', 'MATCH (b:W392B) UNWIND [5] AS m SET b = m', NULL),
 ('S15', 'SET r = a number (a relationship)', 'MATCH ()-[r:W392R]->() SET r = 5', NULL),
 ('S16', 'SET r += null (a relationship)', 'MATCH ()-[r:W392R]->() SET r += null', NULL),
 ('P1', 'SET b.p = a node', 'MATCH (b:W392B), (o:W392O) SET b.p = o', NULL),
 ('P2', 'SET b.p = a relationship', 'MATCH (b:W392B)-[r:W392R]->() SET b.p = r', NULL),
 ('P3', 'SET b.p = a path', 'MATCH p = (b:W392B)-[:W392R]->() SET b.p = p', NULL),
 ('P4', 'SET b.p = a list holding a node', 'MATCH (b:W392B), (o:W392O) SET b.p = [o]', NULL),
 ('P5', 'SET b.p = a map holding a node', 'MATCH (b:W392B), (o:W392O) SET b.p = {q: o}', NULL),
 ('P6', 'SET b.p = a map (stays allowed)', 'MATCH (b:W392B) SET b.p = {a: 1}', NULL),
 ('P7', 'SET b.p = a list of maps (Set1 [10])', 'MATCH (b:W392B) SET b.p = [{a: 1}]', NULL),
 ('P8', 'SET b[''p''] = a node', 'MATCH (b:W392B), (o:W392O) SET b[''p''] = o', NULL),
 ('P9', 'SET r.p = a node', 'MATCH (b:W392B)-[r:W392R]->(o) SET r.p = o', NULL),
 ('P10', 'SET b.p = a null removes', 'MATCH (b:W392B) SET b.k = null', NULL),
 ('P11', 'SET b.p = a map naming _id (data, not a node)', 'MATCH (b:W392B) SET b.p = {q: {_id: 1}}', NULL),
 ('C1', 'CREATE with a node property', 'MATCH (o:W392O) CREATE (:W392X {p: o})', NULL),
 ('C2', 'CREATE a relationship with a node property', 'MATCH (b:W392B), (o:W392O) CREATE (b)-[:W392R {p: o}]->(o)', NULL),
 ('C3', 'CREATE with a map property (stays allowed)', 'CREATE (:W392X {p: {a: 1}})', NULL),
 ('C4', 'CREATE with a list of maps (a map entry: stays allowed)', 'CREATE (:W392X {p: [{a: 1}]})', NULL),
 ('C5', 'MERGE with a node property', 'MATCH (o:W392O) MERGE (:W392X {p: o})', NULL),
 ('C6', 'MERGE a relationship with a node property', 'MATCH (b:W392B), (o:W392O) MERGE (b)-[:W392R {p: o}]->(o)', NULL),
 ('M1', 'ON MATCH SET b += null', 'MERGE (b:W392B {k: 1}) ON MATCH SET b += null', NULL),
 ('M2', 'ON MATCH SET b = a number', 'MERGE (b:W392B {k: 1}) ON MATCH SET b = 5', NULL),
 ('M3', 'ON CREATE SET n += a list', 'MERGE (n:W392N {k: 7}) ON CREATE SET n += [1]', NULL),
 ('M4', 'ON MATCH SET b.p = a node', 'MATCH (o:W392O) MERGE (b:W392B {k: 1}) ON MATCH SET b.p = o', NULL),
 ('M5', 'ON MATCH SET b.p = a map (stays allowed)', 'MERGE (b:W392B {k: 1}) ON MATCH SET b.p = {a: 1}', NULL),
 ('M6', 'ON MATCH SET b.p = a list of maps (Set1 [10])', 'MERGE (b:W392B {k: 1}) ON MATCH SET b.p = [{a: 1}]', NULL),
 ('D1', 'DETACH DELETE a path', 'MATCH p = (b:W392B)-[:W392R]->() DETACH DELETE p', NULL),
 ('D2', 'DELETE a path', 'MATCH p = (b:W392B)-[:W392R]->() DELETE p', NULL),
 ('D3', 'DETACH DELETE a path from a list', 'MATCH p = (b:W392B)-[:W392R]->() UNWIND [p] AS x DETACH DELETE x', NULL),
 ('D4', 'DELETE a list held in a variable', 'MATCH (c:W392C) WITH [c] AS l DELETE l', NULL),
 ('D5', 'DELETE nodes(p)''s relationships and nodes', 'MATCH p = (b:W392B)-[:W392R]->() DELETE relationships(p)[0], nodes(p)[0], nodes(p)[1]', NULL),
 ('D6', 'DELETE a number', 'WITH 5 AS x DELETE x', NULL),
 ('D7', 'DELETE a number from UNWIND', 'UNWIND [5] AS x DELETE x', NULL),
 ('D8', 'DELETE a property', 'MATCH (c:W392C) DELETE c.k', NULL),
 ('D9', 'DELETE a map', 'UNWIND [{a: 1}] AS m DELETE m', NULL),
 ('D10', 'DELETE a null path', 'OPTIONAL MATCH p = (z:W392None)-->() DELETE p', NULL),  -- label-absent: W392None is never written; the OPTIONAL MATCH binds null
 ('D11', 'DELETE a path whose node has another relationship', 'MATCH (b:W392B), (c:W392C) CREATE (c)-[:W392Q]->(b) WITH 1 AS one MATCH p = (:W392B)-[:W392R]->() DELETE p', NULL),
 ('R1', 'REMOVE on a map', 'WITH {a: 1} AS m REMOVE m.a', NULL),
 ('R2', 'REMOVE on a number', 'UNWIND [5] AS x REMOVE x.p', NULL),
 ('R3', 'SET on a map', 'UNWIND [{a: 1}] AS m SET m.a = 2', NULL),
 ('R4', 'SET a label on a map', 'UNWIND [{a: 1}] AS m SET m:W392L', NULL),
 ('R5', 'REMOVE a label from a number', 'UNWIND [5] AS x REMOVE x:W392L', NULL),
 ('R6', 'SET on a null target stays a no-op', 'OPTIONAL MATCH (z:W392None) SET z.p = 1, z += {a: 1}, z:W392L', NULL),  -- label-absent: W392None is never written; the OPTIONAL MATCH binds null
 ('R7', 'REMOVE on a null target stays a no-op', 'OPTIONAL MATCH (z:W392None) REMOVE z.p, z:W392L', NULL),  -- label-absent: W392None is never written; the OPTIONAL MATCH binds null
 ('R8', 'SET on a JSON null stays a no-op', 'UNWIND [null] AS z SET z.p = 1', NULL),
 ('A1', 'apoc.create.setProperty with a node', 'MATCH (b:W392B), (o:W392O) CALL apoc.create.setProperty(b, ''p'', o) YIELD node RETURN node', NULL),
 ('A2', 'apoc.create.setProperties with a list of maps (stays allowed)', 'MATCH (b:W392B) CALL apoc.create.setProperties(b, [''p''], [[{a: 1}]]) YIELD node RETURN node', NULL),
 ('A3', 'apoc.create.node with a node property', 'MATCH (o:W392O) CALL apoc.create.node([''W392X''], {p: o}) YIELD node RETURN node', NULL),
 ('A4', 'apoc.create.setRelProperty with a node', 'MATCH (b:W392B)-[r:W392R]->(o) CALL apoc.create.setRelProperty(r, ''p'', o) YIELD rel RETURN rel', NULL),
 ('A5', 'apoc.create.setProperty with a map (stays allowed)', 'MATCH (b:W392B) CALL apoc.create.setProperty(b, ''p'', {a: 1}) YIELD node RETURN node', NULL),
 ('T1', 'Delete3 [1]: detach deleting a path', 'MATCH (x:W392Y)-[:W392S]->() WHERE NOT ()-[:W392S]->(x) MATCH p = (x)-->()-->()-->() DETACH DELETE p', 'CREATE (x:W392Y), (n1:W392Y), (n2:W392Y), (n3:W392Y), (x)-[:W392S]->(n1), (n1)-[:W392S]->(n2), (n2)-[:W392S]->(n3)'),
 ('T2', 'Delete5 [7]: deleting paths from a nested map and list', 'MATCH p = (:W392U)-[r]->(:W392U) WITH {key: collect(p)} AS pathColls DELETE pathColls.key[0], pathColls.key[1]', 'CREATE (a:W392U), (b:W392U), (a)-[:W392T]->(b), (b)-[:W392T]->(a)');
SELECT k, form, v392_try(q, setup) AS answer FROM v392_form
ORDER BY left(k, 1), substr(k, 2)::int;
-- Whatever the forms did, no node or relationship holds properties that
-- are not an object, or a node, relationship or path in a property value.
SELECT count(*) AS not_an_object FROM (
  SELECT properties FROM pdb_nodes UNION ALL SELECT properties FROM pdb_edges) x
WHERE jsonb_typeof(properties) <> 'object'
   OR jsonb_path_exists(properties, 'strict $.*.** ? ((exists(@."_id") && exists(@."_labels")) || (exists(@."_id") && exists(@."_type") && exists(@."_start") && exists(@."_end")) || @."_path".type() == "array")');

DROP TABLE v392_form;
DROP FUNCTION v392_try(text, text);
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('MATCH (n) WHERE n:W392B OR n:W392O OR n:W392C DETACH DELETE n');
RESET client_min_messages;

-- ==============================================================================
-- Cleanup
-- ==============================================================================
SET client_min_messages TO warning;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
RESET client_min_messages;
