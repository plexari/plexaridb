-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- =============================================================================
-- Every write is checked against every constraint in force
--
-- The checks live on the tables (graph_constraints.c): statement triggers on
-- pdb_nodes, pdb_edges_topology and pdb_edge_payload, and the store's
-- property primitives by id.  Each cell below is one write form against one
-- kind of declaration.  A refused write raises check_violation and writes
-- nothing; the cells before the positive ones are compared against a
-- snapshot taken before them.
--
-- Checks called by each Cypher write form itself would cover only what
-- that form remembers to check: a SET n += map or REMOVE that skips the
-- check, a label added to a node or a node's second label left unchecked,
-- IS NOT NULL never checked, and SQL writers that bypass everything.
-- This file therefore pins every cell.
-- =============================================================================

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;
SET search_path = plexaridb, public;

-- Scoped setup
DELETE FROM pdb_declared_constraints WHERE label LIKE 'Wc%' OR label = 'WC_R';
SELECT pdb_cypher('MATCH (n:WcP) DETACH DELETE n') IS NOT NULL AS clean_p;
SELECT pdb_cypher('MATCH (n:WcO) DETACH DELETE n') IS NOT NULL AS clean_o;
SELECT pdb_cypher('MATCH (n:WcQ) DETACH DELETE n') IS NOT NULL AS clean_q;

-- A write that raises check_violation is 'refused' (and rolled back with
-- its subtransaction); any other error is raised.
CREATE FUNCTION pg_temp.wc(q text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE q;
    RETURN 'accepted';
EXCEPTION WHEN check_violation THEN
    RETURN 'refused';
END $$;

-- The data the cells touch, as text.
CREATE FUNCTION pg_temp.wc_state() RETURNS text LANGUAGE sql AS $$
    SELECT coalesce((SELECT string_agg(array_to_string(node_labels, ':') || properties::text,
                                       ' | ' ORDER BY properties::text, node_labels::text)
                       FROM pdb_nodes
                      WHERE node_labels && ARRAY['WcP', 'WcO', 'WcQ']::text[]), '')
        || ' || ' ||
        coalesce((SELECT string_agg(properties::text, ' | ' ORDER BY properties::text)
                    FROM pdb_edges WHERE edge_type = 'WC_R'), '')
$$;

-- The declarations: two constraints on one label, two on one type
SELECT pdb_cypher('CREATE CONSTRAINT wc_p_name FOR (n:WcP) REQUIRE n.name IS NOT NULL')::jsonb->>'status' AS c1;
SELECT pdb_cypher('CREATE CONSTRAINT wc_p_age FOR (n:WcP) REQUIRE n.age IS :: INTEGER')::jsonb->>'status' AS c2;
SELECT pdb_cypher('CREATE CONSTRAINT wc_r_since FOR ()-[r:WC_R]-() REQUIRE r.since IS NOT NULL')::jsonb->>'status' AS c3;
SELECT pdb_cypher('CREATE CONSTRAINT wc_r_since_int FOR ()-[r:WC_R]-() REQUIRE r.since IS :: INTEGER')::jsonb->>'status' AS c4;

-- The fixture, every node and edge valid
SELECT pdb_cypher('CREATE (:WcP {name: ''a'', age: 1}), (:WcP {name: ''b'', age: 2}),
                          (:WcO {x: 1}), (:WcO {x: 2, name: ''o'', age: 3}),
                          (:WcO {x: 3, name: ''z'', age: ''bad''})') IS NOT NULL AS fixture_nodes;
SELECT pdb_cypher('MATCH (a:WcP {name: ''a''}), (b:WcP {name: ''b''})
                   CREATE (a)-[:WC_R {since: 1}]->(b)') IS NOT NULL AS fixture_edge;

SELECT pg_temp.wc_state() AS before \gset

-- IS NOT NULL on a node label
SELECT cell, pg_temp.wc(q) AS result FROM (VALUES
  ('n01 CREATE without the property',        $q$SELECT pdb_cypher('CREATE (:WcP {age: 5})')$q$),
  ('n02 MERGE that creates without it',      $q$SELECT pdb_cypher('MERGE (:WcP {age: 6})')$q$),
  ('n03 SET n.p = null, batched',            $q$SELECT pdb_cypher('MATCH (n:WcP) SET n.name = null')$q$),
  ('n04 SET n.p = <null>, per row',          $q$SELECT pdb_cypher('MATCH (n:WcP {name: ''a''}) SET n.name = n.nothing')$q$),
  ('n05 REMOVE n.p',                         $q$SELECT pdb_cypher('MATCH (n:WcP {name: ''a''}) REMOVE n.name')$q$),
  ('n06 SET n = map without it',             $q$SELECT pdb_cypher('MATCH (n:WcP {name: ''a''}) SET n = {age: 1}')$q$),
  ('n07 SET n += {p: null}',                 $q$SELECT pdb_cypher('MATCH (n:WcP {name: ''a''}) SET n += {name: null}')$q$),
  ('n08 SET n:Label on a node without it',   $q$SELECT pdb_cypher('MATCH (n:WcO {x: 1}) SET n:WcP')$q$),
  ('n09 SQL INSERT',                         $q$INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels) VALUES (92320901, 'WcP', '{"age": 1}', ARRAY['WcP'])$q$),
  ('n10 SQL UPDATE',                         $q$UPDATE pdb_nodes SET properties = properties - 'name' WHERE node_labels @> ARRAY['WcP'] AND properties->>'name' = 'a'$q$),
  ('n11 pdb_create_node',                    $q$SELECT pdb_create_node(92320902, 'WcP', '{"age": 1}')$q$),
  ('n12 pdb_node_props_write',               $q$SELECT pdb_node_props_write((SELECT node_id FROM pdb_nodes WHERE node_labels @> ARRAY['WcP'] AND properties->>'name' = 'a'), '{"age": 1}')$q$),
  ('n13 the second label of a CREATE',       $q$SELECT pdb_cypher('CREATE (:WcQ:WcP {age: 1})')$q$),
  ('n14 MERGE ON MATCH SET n.p = null',      $q$SELECT pdb_cypher('MERGE (n:WcP {name: ''a''}) ON MATCH SET n.name = null')$q$)
) v(cell, q) ORDER BY cell;

-- IS :: INTEGER on a node label
SELECT cell, pg_temp.wc(q) AS result FROM (VALUES
  ('t01 CREATE with a string',               $q$SELECT pdb_cypher('CREATE (:WcP {name: ''t'', age: ''x''})')$q$),
  ('t02 SET n.p = <string>, batched',        $q$SELECT pdb_cypher('MATCH (n:WcP) SET n.age = ''x''')$q$),
  ('t03 SET n.p = <string>, per row',        $q$SELECT pdb_cypher('MATCH (n:WcP {name: ''a''}) SET n.age = n.name')$q$),
  ('t04 SET n += {p: <string>}',             $q$SELECT pdb_cypher('MATCH (n:WcP {name: ''a''}) SET n += {age: ''x''}')$q$),
  ('t05 SET n = map with a string',          $q$SELECT pdb_cypher('MATCH (n:WcP {name: ''a''}) SET n = {name: ''a'', age: ''x''}')$q$),
  ('t06 MERGE ON MATCH SET n.p = <string>',  $q$SELECT pdb_cypher('MERGE (n:WcP {name: ''a''}) ON MATCH SET n.age = ''x''')$q$),
  ('t07 SET n:Label on a string value',      $q$SELECT pdb_cypher('MATCH (n:WcO {x: 3}) SET n:WcP')$q$),
  ('t08 SQL UPDATE',                         $q$UPDATE pdb_nodes SET properties = properties || '{"age": "x"}' WHERE node_labels @> ARRAY['WcP'] AND properties->>'name' = 'a'$q$)
) v(cell, q) ORDER BY cell;

-- IS NOT NULL and IS :: INTEGER on a relationship type
SELECT cell, pg_temp.wc(q) AS result FROM (VALUES
  ('e01 CREATE without the property',        $q$SELECT pdb_cypher('MATCH (a:WcP {name: ''a''}), (b:WcP {name: ''b''}) CREATE (a)-[:WC_R]->(b)')$q$),
  ('e02 CREATE with a string',               $q$SELECT pdb_cypher('MATCH (a:WcP {name: ''a''}), (b:WcP {name: ''b''}) CREATE (a)-[:WC_R {since: ''x''}]->(b)')$q$),
  ('e03 MERGE that creates without it',      $q$SELECT pdb_cypher('MATCH (a:WcP {name: ''a''}), (b:WcP {name: ''b''}) MERGE (a)-[:WC_R {w: 9}]->(b)')$q$),
  ('e04 SET r.p = null',                     $q$SELECT pdb_cypher('MATCH ()-[r:WC_R]->() SET r.since = null')$q$),
  ('e05 REMOVE r.p',                         $q$SELECT pdb_cypher('MATCH ()-[r:WC_R]->() REMOVE r.since')$q$),
  ('e06 SET r += {p: <string>}',             $q$SELECT pdb_cypher('MATCH ()-[r:WC_R]->() SET r += {since: ''y''}')$q$),
  ('e07 SET r = map without it',             $q$SELECT pdb_cypher('MATCH ()-[r:WC_R]->() SET r = {w: 1}')$q$),
  ('e08 SQL INSERT through pdb_edges',       $q$INSERT INTO pdb_edges (from_node, to_node, edge_type, properties) SELECT a.node_id, b.node_id, 'WC_R', '{}' FROM pdb_nodes a, pdb_nodes b WHERE a.node_labels @> ARRAY['WcP'] AND a.properties->>'name' = 'a' AND b.node_labels @> ARRAY['WcP'] AND b.properties->>'name' = 'b'$q$),
  ('e09 SQL UPDATE through pdb_edges',       $q$UPDATE pdb_edges SET properties = '{}' WHERE edge_type = 'WC_R'$q$),
  ('e10 pdb_edge_props_write',               $q$SELECT pdb_edge_props_write((SELECT edge_id FROM pdb_edges WHERE edge_type = 'WC_R' LIMIT 1), '{}'::jsonb)$q$)
) v(cell, q) ORDER BY cell;

-- Nothing the refused writes touched was written
SELECT pg_temp.wc_state() = :'before' AS nothing_written;

-- Writes that keep every declaration are accepted
SELECT cell, pg_temp.wc(q) AS result FROM (VALUES
  ('p01 CREATE with both properties',       $q$SELECT pdb_cypher('CREATE (:WcP {name: ''c'', age: 3})')$q$),
  ('p02 SET n.p = <integer>',               $q$SELECT pdb_cypher('MATCH (n:WcP {name: ''c''}) SET n.age = 4')$q$),
  ('p03 SET n:Label on a node that keeps it', $q$SELECT pdb_cypher('MATCH (n:WcO {x: 2}) SET n:WcP')$q$),
  ('p04 CREATE an edge with the property',  $q$SELECT pdb_cypher('MATCH (a:WcP {name: ''a''}), (b:WcP {name: ''c''}) CREATE (a)-[:WC_R {since: 5}]->(b)')$q$)
) v(cell, q) ORDER BY cell;

-- The loader's check over data already written: every constrained group
SELECT pdb_graph_constraints_validate() >= 2 AS validate_groups;

-- ... and over a row written with the triggers off, as a large bulk
-- load writes it: validate refuses it (the transaction rolls back)
BEGIN;
ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_graph_constraints_nodes_ins;
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
VALUES (92320903, 'WcP', '{"age": 1}', ARRAY['WcP']);
ALTER TABLE pdb_nodes ENABLE TRIGGER pdb_graph_constraints_nodes_ins;
SELECT pg_temp.wc('SELECT pdb_graph_constraints_validate()') AS validate_after_triggers_off;
ROLLBACK;

-- Dropped, a constraint stops applying at once (the catalog invalidates
-- the cached constraints)
SELECT pdb_cypher('DROP CONSTRAINT wc_p_name')::jsonb->>'status' AS dropped;
SELECT pg_temp.wc($q$SELECT pdb_cypher('CREATE (:WcP {age: 7})')$q$) AS create_without_name_after_drop;

-- Cleanup (scoped)
DELETE FROM pdb_declared_constraints WHERE label LIKE 'Wc%' OR label = 'WC_R';
SELECT pdb_cypher('MATCH (n:WcP) DETACH DELETE n') IS NOT NULL AS clean_p;
SELECT pdb_cypher('MATCH (n:WcO) DETACH DELETE n') IS NOT NULL AS clean_o;
SELECT pdb_cypher('MATCH (n:WcQ) DETACH DELETE n') IS NOT NULL AS clean_q;
RESET search_path;
