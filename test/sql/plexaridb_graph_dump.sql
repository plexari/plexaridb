-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- pdb_graph_dump, the table pg_dump carries the graph through.
--
-- Reading it streams the graph as (kind, body) rows; writing it is a
-- restore, which the end row applies.  This file covers the stream's
-- shape, who may read and write it, and the refusals of a crafted or
-- broken stream.  test/tap/t/074_graph_dump_roundtrip.pl runs real
-- pg_dump and pg_restore round trips.
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w479_t, pdb_test_w479_b;
RESET client_min_messages;
CREATE ROLE pdb_test_w479_t;
CREATE ROLE pdb_test_w479_b BYPASSRLS;

SELECT r FROM pdb_cypher('CREATE (a:W479P {name: "a"})-[:W479K {w: 1}]->(b:W479P {name: "b"}),
                                 (b)-[:W479L]->(c:W479Q {name: "c"})') r;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (9479001, 'W479Q', ARRAY['W479Q', 'W479X'], '{"name": "explicit"}');
SELECT pdb_edge_type_id('W479_UNUSED') IS NOT NULL AS registered;

-- The stream: a header, the kinds in their order (this graph has no named
-- graph, so none of their kinds), and an end row whose counts match and
-- whose stream identity is the header's.
SELECT kind, count(*) FROM pdb_graph_dump GROUP BY kind
 ORDER BY array_position(ARRAY['header', 'graph', 'registration', 'node_map', 'change',
                               'property_graph', 'edge_type', 'node', 'membership', 'departure',
                               'relationship', 'scope', 'end'], kind);
WITH d AS (SELECT kind, body FROM pdb_graph_dump)
SELECT (SELECT body->>'format' FROM d WHERE kind = 'header') AS format,
       (SELECT body->'counts' FROM d WHERE kind = 'end') AS counts,
       (SELECT body->>'stream' FROM d WHERE kind = 'header')
         = (SELECT body->>'stream' FROM d WHERE kind = 'end') AS same_stream;
SELECT body->>'name' AS type, body->>'role' IS NOT NULL AS has_role
  FROM pdb_graph_dump WHERE kind = 'edge_type' AND body->>'name' LIKE 'W479%'
 ORDER BY 1;
SELECT body - 'created_at' - 'updated_at' AS body,
       body ? 'created_at' AND body ? 'updated_at' AS stamped
  FROM pdb_graph_dump
 WHERE kind = 'node' AND (body->>'node_id')::bigint = 9479001;
SELECT body->>'edge_type' AS type, body->'properties' AS properties
  FROM pdb_graph_dump WHERE kind = 'relationship' ORDER BY 1;

-- Who may read and write it.  PUBLIC holds no privilege on the table or
-- the park; a role granted the table is still refused: a read is a
-- superuser's, judged on the session's outer user as well, so a
-- security-definer function a superuser owns does not carry a caller
-- past it; a write is a superuser's too.
GRANT USAGE ON SCHEMA plexaridb TO pdb_test_w479_t, pdb_test_w479_b;
SET ROLE pdb_test_w479_t;
\set VERBOSITY terse
SELECT count(*) FROM pdb_graph_dump;
INSERT INTO pdb_graph_dump VALUES ('header', '{}');
SELECT count(*) FROM _pdb_graph_dump_park;
\set VERBOSITY default
RESET ROLE;
GRANT SELECT, INSERT ON pdb_graph_dump TO pdb_test_w479_t, pdb_test_w479_b;
CREATE FUNCTION public.w479_definer_count() RETURNS bigint
LANGUAGE sql SECURITY DEFINER AS 'SELECT count(*) FROM plexaridb.pdb_graph_dump';
SET ROLE pdb_test_w479_t;
SELECT count(*) FROM pdb_graph_dump;
INSERT INTO pdb_graph_dump VALUES ('header', '{}');
SELECT public.w479_definer_count();
RESET ROLE;
SET ROLE pdb_test_w479_b;
SELECT count(*) FROM pdb_graph_dump;
RESET ROLE;

-- A read inside a graph projection's restriction would carry only the
-- projection's part of the graph, so it is refused.
SET client_min_messages = warning;
SELECT jsonb_typeof(pdb_gds_graph_project('w479_proj', '{"W479P": {}}'::jsonb,
                                          '{"W479K": {}}'::jsonb)) AS projected;
RESET client_min_messages;
BEGIN;
SELECT _pdb_gds_projection_enter('pdb_proj_w479_proj_nodes', 'pdb_proj_w479_proj_edges');
SELECT count(*) FROM pdb_graph_dump;
ROLLBACK;

-- A cursor reads the stream forward.  A backward step is refused rather
-- than answered with the next rows, a rewind starts the stream again, and
-- a cursor held past its transaction keeps the rows it read.  The same
-- cursors over a plain table holding the stream's kinds are the reference.
CREATE TEMP TABLE w479_ref AS SELECT kind FROM pdb_graph_dump;
BEGIN;
DECLARE c SCROLL CURSOR FOR SELECT kind FROM pdb_graph_dump;
DECLARE r SCROLL CURSOR FOR SELECT kind FROM w479_ref;
FETCH 3 FROM c;
FETCH 3 FROM r;
MOVE ABSOLUTE 0 IN c;
MOVE ABSOLUTE 0 IN r;
FETCH 2 FROM c;
FETCH 2 FROM r;
-- A cursor whose backward step failed cannot run again: the refusal gets
-- a cursor of its own.
DECLARE b SCROLL CURSOR FOR SELECT kind FROM pdb_graph_dump;
FETCH 3 FROM b;
SAVEPOINT s;
FETCH BACKWARD 1 FROM b;
ROLLBACK TO SAVEPOINT s;
FETCH BACKWARD 1 FROM r;
COMMIT;
BEGIN;
DECLARE h SCROLL CURSOR WITH HOLD FOR SELECT kind FROM pdb_graph_dump;
DECLARE hr SCROLL CURSOR WITH HOLD FOR SELECT kind FROM w479_ref;
COMMIT;
FETCH ALL FROM h;
FETCH ALL FROM hr;
FETCH BACKWARD 2 FROM h;
FETCH BACKWARD 2 FROM hr;
CLOSE h;
CLOSE hr;

-- The table carries the graph and nothing else.
\set VERBOSITY terse
UPDATE pdb_graph_dump SET body = '{}';
DELETE FROM pdb_graph_dump;
SELECT * FROM pdb_graph_dump WHERE ctid = '(0,1)';
CREATE TABLE public.w479_other (kind text, body jsonb) USING pdb_graph_dump_am;
INSERT INTO pdb_graph_dump VALUES ('nonsense', '{}');
\set VERBOSITY default
VACUUM pdb_graph_dump;
ANALYZE pdb_graph_dump;
TRUNCATE pdb_graph_dump;

-- A restore into a database whose graph is not empty is refused.
CREATE TEMP TABLE w479_stream AS
SELECT row_number() OVER () AS pos, kind, body FROM pdb_graph_dump;
INSERT INTO pdb_graph_dump SELECT kind, body FROM w479_stream ORDER BY pos;
SELECT count(*) AS parked_after_refusal FROM _pdb_graph_dump_park;

-- Crafted and broken streams, each against an emptied graph inside one
-- transaction.  A header for these, with its stream identity, and an end
-- row maker that counts every kind it is not told as zero.
CREATE TEMP TABLE w479_h AS
SELECT '{"format": 3, "stream": "s1", "node_seq": 1, "edge_seq": 1, "graph_seq": 1,
         "mapping_seq": 1, "anchor_seq": 1, "partial": false}'::jsonb AS h;
CREATE FUNCTION pg_temp.w479_end(stream text, counts jsonb) RETURNS jsonb
LANGUAGE sql AS $$
    SELECT jsonb_build_object('stream', stream, 'counts',
        '{"graph": 0, "registration": 0, "node_map": 0, "change": 0, "property_graph": 0,
          "edge_type": 0, "node": 0, "membership": 0, "departure": 0, "relationship": 0,
          "scope": 0}'::jsonb || counts)
$$;
BEGIN;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
SELECT count(*) AS partial_before FROM pdb_default_graph_partial;
\set VERBOSITY terse
SAVEPOINT s;
-- no header
INSERT INTO pdb_graph_dump VALUES
    ('node', '{"node_id": 1, "node_type": "W479P", "node_labels": ["W479P"], "graph_id": 1, "in_default": true}'),
    ('end', pg_temp.w479_end('s1', '{"node": 1}'));
ROLLBACK TO SAVEPOINT s;
-- kinds out of order
INSERT INTO pdb_graph_dump VALUES
    ('header', (SELECT h FROM w479_h)),
    ('node', '{"node_id": 1, "node_type": "W479P", "node_labels": ["W479P"], "graph_id": 1, "in_default": true}'),
    ('edge_type', '{"name": "W479K"}'),
    ('end', pg_temp.w479_end('s1', '{"edge_type": 1, "node": 1}'));
ROLLBACK TO SAVEPOINT s;
-- a departure after the relationships
INSERT INTO pdb_graph_dump VALUES
    ('header', (SELECT h FROM w479_h)),
    ('edge_type', '{"name": "W479K"}'),
    ('node', '{"node_id": 1, "node_type": "W479P", "node_labels": ["W479P"], "graph_id": 1, "in_default": true}'),
    ('relationship', '{"edge_id": 1, "from_node": 1, "to_node": 1, "edge_type": "W479K", "graph_id": 1, "in_default": true}'),
    ('departure', '{"node_id": 1, "in_default": false}'),
    ('end', pg_temp.w479_end('s1', '{"edge_type": 1, "node": 1, "relationship": 1, "departure": 1}'));
ROLLBACK TO SAVEPOINT s;
-- a value that is not of its column's type, holding a newline: the
-- conversion's own message quotes the value, and the restore shows it
-- with the newline escaped, in a number, a boolean and a list
INSERT INTO pdb_graph_dump VALUES
    ('header', (SELECT h FROM w479_h)),
    ('node', jsonb_build_object('node_id', E'1\nLOG:  forged', 'node_type', 'W479P',
                                'node_labels', jsonb_build_array('W479P'), 'graph_id', 1, 'in_default', true)),
    ('end', pg_temp.w479_end('s1', '{"node": 1}'));
ROLLBACK TO SAVEPOINT s;
INSERT INTO pdb_graph_dump VALUES
    ('header', (SELECT h FROM w479_h)),
    ('node', jsonb_build_object('node_id', 1, 'node_type', 'W479P',
                                'node_labels', jsonb_build_array('W479P'), 'graph_id', 1,
                                'in_default', E'yes\nLOG:  forged')),
    ('end', pg_temp.w479_end('s1', '{"node": 1}'));
ROLLBACK TO SAVEPOINT s;
INSERT INTO pdb_graph_dump VALUES
    ('header', (SELECT h FROM w479_h)),
    ('node', jsonb_build_object('node_id', 1, 'node_type', 'W479P',
                                'node_labels', E'{W479P\nLOG:  forged', 'graph_id', 1, 'in_default', true)),
    ('end', pg_temp.w479_end('s1', '{"node": 1}'));
ROLLBACK TO SAVEPOINT s;
-- a relationship type whose name holds a newline, registered by a role
-- this cluster lacks: the warning that names it shows it escaped
INSERT INTO pdb_graph_dump VALUES
    ('header', (SELECT h FROM w479_h)),
    ('edge_type', jsonb_build_object('name', E'W479K\nLOG:  forged', 'role', 'w479_no_such_role')),
    ('end', pg_temp.w479_end('s1', '{"edge_type": 1}'));
ROLLBACK TO SAVEPOINT s;
-- an end row that counts other rows than the stream holds
INSERT INTO pdb_graph_dump VALUES
    ('header', (SELECT h FROM w479_h)),
    ('node', '{"node_id": 1, "node_type": "W479P", "node_labels": ["W479P"], "graph_id": 1, "in_default": true}'),
    ('end', pg_temp.w479_end('s1', '{"node": 2}'));
ROLLBACK TO SAVEPOINT s;
-- an end row of another stream
INSERT INTO pdb_graph_dump VALUES
    ('header', (SELECT h FROM w479_h)),
    ('end', pg_temp.w479_end('s2', '{}'));
ROLLBACK TO SAVEPOINT s;
-- a format this build does not read: the first one, which carried the
-- default graph alone
INSERT INTO pdb_graph_dump VALUES
    ('header', '{"format": 1, "stream": "s1", "node_seq": 1, "edge_seq": 1}'),
    ('end', '{"stream": "s1", "counts": {"edge_type": 0, "node": 0, "relationship": 0}}');
ROLLBACK TO SAVEPOINT s;
-- a relationship to a node the stream does not hold
INSERT INTO pdb_graph_dump VALUES
    ('header', (SELECT h FROM w479_h)),
    ('edge_type', '{"name": "W479K"}'),
    ('node', '{"node_id": 1, "node_type": "W479P", "node_labels": ["W479P"], "graph_id": 1, "in_default": true}'),
    ('relationship', '{"edge_id": 1, "from_node": 1, "to_node": 2, "edge_type": "W479K", "graph_id": 1, "in_default": true}'),
    ('end', pg_temp.w479_end('s1', '{"edge_type": 1, "node": 1, "relationship": 1}'));
ROLLBACK TO SAVEPOINT s;
-- a relationship of a type the stream does not list
INSERT INTO pdb_graph_dump VALUES
    ('header', (SELECT h FROM w479_h)),
    ('node', '{"node_id": 1, "node_type": "W479P", "node_labels": ["W479P"], "graph_id": 1, "in_default": true}'),
    ('relationship', '{"edge_id": 1, "from_node": 1, "to_node": 1, "edge_type": "W479K", "graph_id": 1, "in_default": true}'),
    ('end', pg_temp.w479_end('s1', '{"node": 1, "relationship": 1}'));
ROLLBACK TO SAVEPOINT s;
-- a node listed twice
INSERT INTO pdb_graph_dump VALUES
    ('header', (SELECT h FROM w479_h)),
    ('node', '{"node_id": 1, "node_type": "W479P", "node_labels": ["W479P"], "graph_id": 1, "in_default": true}'),
    ('node', '{"node_id": 1, "node_type": "W479Q", "node_labels": ["W479Q"], "graph_id": 1, "in_default": true}'),
    ('end', pg_temp.w479_end('s1', '{"node": 2}'));
ROLLBACK TO SAVEPOINT s;
-- a value not of its column's type
INSERT INTO pdb_graph_dump VALUES
    ('header', (SELECT h FROM w479_h)),
    ('node', '{"node_id": "one", "node_type": "W479P", "node_labels": ["W479P"], "graph_id": 1, "in_default": true}'),
    ('end', pg_temp.w479_end('s1', '{"node": 1}'));
ROLLBACK TO SAVEPOINT s;
-- a row after the end row
INSERT INTO pdb_graph_dump VALUES
    ('header', (SELECT h FROM w479_h)),
    ('end', pg_temp.w479_end('s1', '{}')),
    ('node', '{"node_id": 1, "node_type": "W479P", "node_labels": ["W479P"], "graph_id": 1, "in_default": true}');
ROLLBACK TO SAVEPOINT s;
-- an id that is not positive
INSERT INTO pdb_graph_dump VALUES
    ('header', (SELECT h FROM w479_h)),
    ('node', '{"node_id": -4, "node_type": "W479P", "node_labels": ["W479P"], "graph_id": 1, "in_default": true}'),
    ('end', pg_temp.w479_end('s1', '{"node": 1}'));
ROLLBACK TO SAVEPOINT s;
-- a header whose sequence values are not counts
INSERT INTO pdb_graph_dump VALUES
    ('header', '{"format": 3, "stream": "s1", "node_seq": -1, "edge_seq": 1, "graph_seq": 1, "mapping_seq": 1, "anchor_seq": 1, "partial": false}'),
    ('end', pg_temp.w479_end('s1', '{}'));
ROLLBACK TO SAVEPOINT s;
-- rows another login parked: an end row applies only its own login's
INSERT INTO pdb_graph_dump VALUES
    ('header', (SELECT h FROM w479_h)),
    ('node', '{"node_id": 1, "node_type": "W479P", "node_labels": ["W479P"], "graph_id": 1, "in_default": true}');
UPDATE _pdb_graph_dump_park SET parked_by = 'w479_someone_else' WHERE kind = 'node';
INSERT INTO pdb_graph_dump VALUES ('end', pg_temp.w479_end('s1', '{"node": 1}'));
ROLLBACK TO SAVEPOINT s;
-- a named graph that takes the default graph's id, or its name, or one
-- listed twice
INSERT INTO pdb_graph_dump VALUES
    ('header', (SELECT h FROM w479_h)),
    ('graph', '{"graph_id": 1, "graph_name": "w479_one"}'),
    ('end', pg_temp.w479_end('s1', '{"graph": 1}'));
ROLLBACK TO SAVEPOINT s;
INSERT INTO pdb_graph_dump VALUES
    ('header', (SELECT h FROM w479_h)),
    ('graph', '{"graph_id": 2, "graph_name": "default"}'),
    ('end', pg_temp.w479_end('s1', '{"graph": 1}'));
ROLLBACK TO SAVEPOINT s;
INSERT INTO pdb_graph_dump VALUES
    ('header', (SELECT h FROM w479_h)),
    ('graph', '{"graph_id": 2, "graph_name": "w479_g"}'),
    ('graph', '{"graph_id": 3, "graph_name": "w479_g"}'),
    ('end', pg_temp.w479_end('s1', '{"graph": 2}'));
ROLLBACK TO SAVEPOINT s;
-- a node whose graph the stream does not carry (a session graph's, say)
INSERT INTO pdb_graph_dump VALUES
    ('header', (SELECT h FROM w479_h)),
    ('node', '{"node_id": 1, "node_type": "W479P", "node_labels": ["W479P"], "graph_id": 5, "in_default": false}'),
    ('end', pg_temp.w479_end('s1', '{"node": 1}'));
ROLLBACK TO SAVEPOINT s;
-- a membership of a graph the stream does not carry, and one of a node
-- it does not hold
INSERT INTO pdb_graph_dump VALUES
    ('header', (SELECT h FROM w479_h)),
    ('node', '{"node_id": 1, "node_type": "W479P", "node_labels": ["W479P"], "graph_id": 1, "in_default": true}'),
    ('membership', '{"node_id": 1, "graph_id": 5}'),
    ('end', pg_temp.w479_end('s1', '{"node": 1, "membership": 1}'));
ROLLBACK TO SAVEPOINT s;
INSERT INTO pdb_graph_dump VALUES
    ('header', (SELECT h FROM w479_h)),
    ('graph', '{"graph_id": 2, "graph_name": "w479_g"}'),
    ('membership', '{"node_id": 8, "graph_id": 2}'),
    ('end', pg_temp.w479_end('s1', '{"graph": 1, "membership": 1}'));
ROLLBACK TO SAVEPOINT s;
-- a node's default-graph bit the stream claims without its departure
INSERT INTO pdb_graph_dump VALUES
    ('header', (SELECT h FROM w479_h)),
    ('node', '{"node_id": 1, "node_type": "W479P", "node_labels": ["W479P"], "graph_id": 1, "in_default": false}'),
    ('end', pg_temp.w479_end('s1', '{"node": 1}'));
ROLLBACK TO SAVEPOINT s;
-- a relationship's named-graph row its ends do not give it
INSERT INTO pdb_graph_dump VALUES
    ('header', '{"format": 3, "stream": "s1", "node_seq": 1, "edge_seq": 1, "graph_seq": 2, "mapping_seq": 1, "anchor_seq": 1, "partial": true}'),
    ('graph', '{"graph_id": 2, "graph_name": "w479_g"}'),
    ('edge_type', '{"name": "W479K"}'),
    ('node', '{"node_id": 1, "node_type": "W479P", "node_labels": ["W479P"], "graph_id": 1, "in_default": true}'),
    ('node', '{"node_id": 2, "node_type": "W479P", "node_labels": ["W479P"], "graph_id": 1, "in_default": true}'),
    ('relationship', '{"edge_id": 1, "from_node": 1, "to_node": 2, "edge_type": "W479K", "graph_id": 1, "in_default": true}'),
    ('scope', '{"edge_id": 1, "graph_id": 2}'),
    ('end', pg_temp.w479_end('s1', '{"graph": 1, "edge_type": 1, "node": 2, "relationship": 1, "scope": 1}'));
ROLLBACK TO SAVEPOINT s;
-- a relationship's named-graph row its ends give it, which the stream
-- leaves out
INSERT INTO pdb_graph_dump VALUES
    ('header', '{"format": 3, "stream": "s1", "node_seq": 1, "edge_seq": 1, "graph_seq": 2, "mapping_seq": 1, "anchor_seq": 1, "partial": true}'),
    ('graph', '{"graph_id": 2, "graph_name": "w479_g"}'),
    ('edge_type', '{"name": "W479K"}'),
    ('node', '{"node_id": 1, "node_type": "W479P", "node_labels": ["W479P"], "graph_id": 2, "in_default": false}'),
    ('node', '{"node_id": 2, "node_type": "W479P", "node_labels": ["W479P"], "graph_id": 2, "in_default": false}'),
    ('membership', '{"node_id": 1, "graph_id": 2}'),
    ('membership', '{"node_id": 2, "graph_id": 2}'),
    ('relationship', '{"edge_id": 1, "from_node": 1, "to_node": 2, "edge_type": "W479K", "graph_id": 2, "in_default": false}'),
    ('end', pg_temp.w479_end('s1', '{"graph": 1, "edge_type": 1, "node": 2, "membership": 2, "relationship": 1}'));
ROLLBACK TO SAVEPOINT s;
-- a relationship whose default-graph bit is not the one its ends give it
INSERT INTO pdb_graph_dump VALUES
    ('header', (SELECT h FROM w479_h)),
    ('edge_type', '{"name": "W479K"}'),
    ('node', '{"node_id": 1, "node_type": "W479P", "node_labels": ["W479P"], "graph_id": 1, "in_default": true}'),
    ('relationship', '{"edge_id": 1, "from_node": 1, "to_node": 1, "edge_type": "W479K", "graph_id": 1, "in_default": false}'),
    ('end', pg_temp.w479_end('s1', '{"edge_type": 1, "node": 1, "relationship": 1}'));
ROLLBACK TO SAVEPOINT s;
-- a departure marker the source did not have: rows outside the default
-- graph mark it, and the refused compare takes that mark back with the rest
INSERT INTO pdb_graph_dump VALUES
    ('header', '{"format": 3, "stream": "s1", "node_seq": 1, "edge_seq": 1, "graph_seq": 2, "mapping_seq": 1, "anchor_seq": 1, "partial": false}'),
    ('graph', '{"graph_id": 2, "graph_name": "w479_g"}'),
    ('node', '{"node_id": 1, "node_type": "W479P", "node_labels": ["W479P"], "graph_id": 2, "in_default": false}'),
    ('membership', '{"node_id": 1, "graph_id": 2}'),
    ('end', pg_temp.w479_end('s1', '{"graph": 1, "node": 1, "membership": 1}'));
ROLLBACK TO SAVEPOINT s;
SELECT count(*) AS partial_after_refusals,
       (SELECT count(*) FROM pdb_graphs WHERE graph_id <> 1) AS named_graphs,
       (SELECT count(*) FROM pdb_nodes) AS nodes
  FROM pdb_default_graph_partial;
\set VERBOSITY default
-- A stream without its end row writes nothing and stays parked; the next
-- header empties the park, and a whole stream then applies, setting the
-- id sequences past the ids it holds.  The restoring session's tenant is
-- set: the restore clears it, so no row is stamped or refused for it.
INSERT INTO pdb_graph_dump VALUES
    ('header', (SELECT h FROM w479_h)),
    ('node', '{"node_id": 1, "node_type": "W479P", "node_labels": ["W479P"], "graph_id": 1, "in_default": true}');
SELECT count(*) AS parked, (SELECT count(*) FROM pdb_nodes) AS nodes
  FROM _pdb_graph_dump_park;
SET LOCAL plexaridb.tenant_id = 'w479_restorer';
INSERT INTO pdb_graph_dump VALUES
    ('header', '{"format": 3, "stream": "s1", "node_seq": 1, "edge_seq": 1, "graph_seq": 4, "mapping_seq": 1, "anchor_seq": 1, "partial": true}'),
    ('graph', '{"graph_id": 4, "graph_name": "w479_g"}'),
    ('property_graph', '{"graph_name": "w479_pg", "vertex_labels": ["W479P"], "edge_labels": ["W479K"]}'),
    ('edge_type', '{"name": "W479K"}'),
    ('node', '{"node_id": 7, "node_type": "W479P", "node_labels": ["W479P"], "graph_id": 1, "in_default": true, "properties": {"n": 1, "tenant_id": "w479_src", "creator_id": "w479_u"}}'),
    ('node', '{"node_id": 8, "node_type": "W479P", "node_labels": ["W479P"], "graph_id": 1, "in_default": false}'),
    ('node', '{"node_id": 9479500, "node_type": "W479Q", "node_labels": ["W479Q"], "graph_id": 4, "in_default": false}'),
    ('membership', '{"node_id": 8, "graph_id": 4}'),
    ('membership', '{"node_id": 9479500, "graph_id": 4}'),
    ('departure', '{"node_id": 8, "in_default": false}'),
    ('relationship', '{"edge_id": 3, "from_node": 7, "to_node": 7, "edge_type": "W479K", "properties": {"w": 2}, "weight": 0.5, "graph_id": 1, "in_default": true}'),
    ('relationship', '{"edge_id": 4, "from_node": 8, "to_node": 9479500, "edge_type": "W479K", "graph_id": 4, "in_default": false}'),
    ('scope', '{"edge_id": 4, "graph_id": 4}'),
    ('end', pg_temp.w479_end('s1', '{"graph": 1, "property_graph": 1, "edge_type": 1, "node": 3, "membership": 2, "departure": 1, "relationship": 2, "scope": 1}'));
RESET plexaridb.tenant_id;
SELECT node_id, node_type, node_labels, properties, graph_id, in_default
  FROM pdb_nodes ORDER BY node_id;
SELECT node_id, graph_id FROM pdb_node_graphs ORDER BY 1, 2;
SELECT edge_id, from_node, to_node, edge_type, properties, weight, graph_id, in_default
  FROM pdb_edges ORDER BY edge_id;
SELECT edge_id, graph_id FROM pdb_edge_scope ORDER BY 1, 2;
SELECT graph_id, graph_name FROM pdb_graphs ORDER BY graph_id;
SELECT graph_name, vertex_labels, edge_labels FROM pdb_property_graphs ORDER BY graph_name;
SELECT (SELECT last_value FROM pdb_node_id_seq) >= 9479500 AS node_seq_past,
       (SELECT last_value FROM pdb_edge_id_seq) >= 4 AS edge_seq_past,
       (SELECT last_value FROM pdb_graphs_graph_id_seq) >= 4 AS graph_seq_past,
       (SELECT count(*) FROM pdb_default_graph_partial) AS partial,
       (SELECT count(*) FROM _pdb_graph_dump_park) AS parked;
ROLLBACK;

-- An emptied target, as pg_restore leaves one: the source tables, the
-- anchor views and the change-log triggers are there, the graph is not.
CREATE FUNCTION pg_temp.w479_empty() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM set_config('plexaridb.mapped_sync_in_progress', 'on', true);
    DELETE FROM plexaridb.pdb_mapped_node_map;
    DELETE FROM plexaridb.pdb_mapped_change_log;
    DELETE FROM plexaridb.pdb_mapped_refresh_state;
    DELETE FROM plexaridb.pdb_edges;
    DELETE FROM plexaridb.pdb_nodes;
    DELETE FROM plexaridb.pdb_node_graphs;
    DELETE FROM plexaridb.pdb_mapped_graph_mappings;
    DELETE FROM plexaridb.pdb_mapped_graph_owner;
    DELETE FROM plexaridb.pdb_graphs WHERE graph_id <> 1;
    DELETE FROM plexaridb.pdb_default_graph_partial;
    PERFORM set_config('plexaridb.mapped_sync_in_progress', 'off', true);
END $$;

-- A graph registered over the database's own tables travels with its
-- registration: the owner by role name, each mapping with its source,
-- anchor and key types by schema and name and no object ids, the node map,
-- and the changes no refresh has applied yet.  One copying graph over a
-- table with a pending change, and one topology graph over a table with a
-- composite key.
BEGIN;
CREATE TABLE public.w479_src (id int PRIMARY KEY, name text);
INSERT INTO public.w479_src VALUES (1, 'a'), (2, 'b'), (3, 'c');
CREATE TABLE public.w479_tsrc (k1 int, k2 text, v int, PRIMARY KEY (k1, k2));
INSERT INTO public.w479_tsrc VALUES (1, 'x', 10), (2, 'y', 20);
SELECT nodes_synced FROM pdb_mapped_graph_create('w479_copy', 'w479_src', 'id');
SET LOCAL client_min_messages = warning;
SELECT pdb_mapped_graph_install_triggers('w479_copy') AS sources_instrumented;
RESET client_min_messages;
SELECT nodes_synced FROM pdb_mapped_graph_create_topology('w479_topo', 'public.w479_tsrc',
                                                           ARRAY['k1', 'k2'], 'W479T');
UPDATE public.w479_src SET name = 'b2' WHERE id = 2;
CREATE TEMP TABLE w479_reg_stream AS
SELECT kind, body, row_number() OVER () AS n FROM pdb_graph_dump;
SELECT kind, count(*) FROM w479_reg_stream
 WHERE kind IN ('registration', 'node_map', 'change') GROUP BY kind ORDER BY kind;
SELECT r.body->>'owner' = current_user AS owner_by_name,
       m->>'source_nsp' AS source_nsp, m->>'source_rel' AS source_rel,
       m->>'source_relkind' AS relkind, m->>'storage' AS storage,
       m->>'anchor_nsp' AS anchor_nsp, m->'key_type_names' AS key_types,
       m ?| ARRAY['source_oid', 'anchor_oid', 'key_type', 'key_types', 'verified'] AS carries_oids
  FROM w479_reg_stream r, jsonb_array_elements(r.body->'mappings') m
 WHERE r.kind = 'registration' ORDER BY source_rel;
SELECT body->>'op' AS op, body->'source_pk' AS source_pk, body ? 'log_seq' AS has_seq
  FROM w479_reg_stream WHERE kind = 'change';

SELECT pg_temp.w479_empty();
INSERT INTO pdb_graph_dump SELECT kind, body FROM w479_reg_stream ORDER BY n;
SELECT current_setting('plexaridb.mapped_sync_in_progress') AS sync_flag_after;
SELECT graph_name, storage, verified, source_oid = 'public.w479_src'::regclass
                                      OR source_oid = 'public.w479_tsrc'::regclass AS source_resolved
  FROM pdb_mapped_graph_mappings ORDER BY graph_name;
SELECT (SELECT count(*) FROM pdb_mapped_node_map) AS node_map,
       (SELECT count(*) FROM pdb_mapped_change_log WHERE applied_at IS NULL) AS pending,
       (SELECT count(*) FROM pdb_mapped_refresh_state) AS refresh_states;
SELECT last_value >= (SELECT max(mapping_id) FROM pdb_mapped_graph_mappings) AS mapping_seq_past
  FROM pdb_mapped_graph_mappings_mapping_id_seq;

-- Until a superuser verifies it, nothing syncs the graph and nothing
-- reaches a topology graph's sources; a copying graph's rows read.
\set VERBOSITY terse
SAVEPOINT s;
SELECT * FROM pdb_mapped_graph_refresh('w479_copy');
ROLLBACK TO SAVEPOINT s;
SELECT * FROM pdb_mapped_graph_refresh_incremental('w479_copy');
ROLLBACK TO SAVEPOINT s;
SELECT pdb_mapped_refresh_pending() AS refreshed;
ROLLBACK TO SAVEPOINT s;
SET LOCAL plexaridb.current_graph = 'w479_topo';
SELECT * FROM pdb_cypher('MATCH (n:W479T) RETURN n.v ORDER BY n.v');
ROLLBACK TO SAVEPOINT s;
SET LOCAL plexaridb.current_graph = 'w479_topo';
SELECT * FROM pdb_cypher('MATCH (n:W479T) RETURN count(n)');
SET LOCAL plexaridb.current_graph = 'w479_copy';
SELECT * FROM pdb_cypher('MATCH (n:W479_src) RETURN n.name ORDER BY n.name');  -- label-absent: the mapped sync writes W479_src from the table w479_src
RESET plexaridb.current_graph;
-- A write to a source is logged and wakes nothing.
UPDATE public.w479_src SET name = 'c2' WHERE id = 3;
SELECT count(*) AS pending FROM pdb_mapped_change_log WHERE applied_at IS NULL;
-- Verify is a superuser's.
SET ROLE pdb_test_w479_t;
SELECT * FROM plexaridb.pdb_mapped_graph_verify('w479_copy', p_privileged_owner => true);
ROLLBACK TO SAVEPOINT s;
\set VERBOSITY default

-- Verify reports every mismatch and changes nothing: a source row with no
-- node (written with the change-log triggers off), a node-map row with no
-- source row, and an owner that is a superuser.
SET LOCAL session_replication_role = replica;
INSERT INTO public.w479_src VALUES (9, 'z');
DELETE FROM public.w479_tsrc WHERE k1 = 2;
RESET session_replication_role;
-- The owner here is the superuser running the test, which the verify
-- reports unless told to accept it.
SELECT * FROM pdb_mapped_graph_verify('w479_copy');
SELECT * FROM pdb_mapped_graph_verify('w479_topo', p_privileged_owner => true);
SELECT count(*) FILTER (WHERE verified) AS verified FROM pdb_mapped_graph_mappings;
SET LOCAL session_replication_role = replica;
DELETE FROM public.w479_src WHERE id = 9;
INSERT INTO public.w479_tsrc VALUES (2, 'y', 20);
RESET session_replication_role;
SELECT * FROM pdb_mapped_graph_verify('w479_copy', p_privileged_owner => true);
SELECT * FROM pdb_mapped_graph_verify('w479_topo', p_privileged_owner => true);
SELECT graph_name, verified FROM pdb_mapped_graph_mappings ORDER BY graph_name;
-- Verified, the graphs sync again: the carried change and the one made
-- since reach the copying graph, and the topology graph reads its values.
SELECT changes_processed FROM pdb_mapped_graph_refresh_incremental('w479_copy');
SET LOCAL plexaridb.current_graph = 'w479_copy';
SELECT * FROM pdb_cypher('MATCH (n:W479_src) RETURN n.name ORDER BY n.name');  -- label-absent: the mapped sync writes W479_src from the table w479_src
SET LOCAL plexaridb.current_graph = 'w479_topo';
SELECT * FROM pdb_cypher('MATCH (n:W479T) RETURN n.v ORDER BY n.v');
RESET plexaridb.current_graph;
ROLLBACK;

-- The carried change log is never replayed: a refresh reads each logged
-- key's row from the source as it is now.  A pending delete of a key the
-- source holds again leaves its node; a pending insert of a key already in
-- the node map makes no second node.
BEGIN;
CREATE TABLE public.w479_src (id int PRIMARY KEY, name text);
INSERT INTO public.w479_src VALUES (1, 'a'), (2, 'b');
SELECT nodes_synced FROM pdb_mapped_graph_create('w479_copy', 'w479_src', 'id');
SET LOCAL client_min_messages = warning;
SELECT pdb_mapped_graph_install_triggers('w479_copy') AS sources_instrumented;
RESET client_min_messages;
DELETE FROM public.w479_src WHERE id = 1;
SET LOCAL session_replication_role = replica;
INSERT INTO public.w479_src VALUES (1, 'a again');
RESET session_replication_role;
INSERT INTO pdb_mapped_change_log (graph_id, source_schema, source_table, source_pk, op)
SELECT graph_id, 'public', 'w479_src', '2', 'I' FROM pdb_mapped_graph_mappings
 WHERE graph_name = 'w479_copy';
CREATE TEMP TABLE w479_log_stream AS
SELECT kind, body, row_number() OVER () AS n FROM pdb_graph_dump;
SELECT body->>'op' AS op, body->>'source_pk' AS source_pk FROM w479_log_stream
 WHERE kind = 'change' ORDER BY n;
SELECT pg_temp.w479_empty();
INSERT INTO pdb_graph_dump SELECT kind, body FROM w479_log_stream ORDER BY n;
SELECT check_name FROM pdb_mapped_graph_verify('w479_copy', p_privileged_owner => true);
SELECT changes_processed FROM pdb_mapped_graph_refresh_incremental('w479_copy');
SELECT source_pk, deleted_at IS NULL AS live FROM pdb_mapped_node_map ORDER BY source_pk;
SET LOCAL plexaridb.current_graph = 'w479_copy';
SELECT * FROM pdb_cypher('MATCH (n:W479_src) RETURN n.name ORDER BY n.name');  -- label-absent: the mapped sync writes W479_src from the table w479_src
ROLLBACK;

-- Verify names each source by its registered name and by the table it now
-- reads, both escaped: a source whose name holds a newline, renamed since
-- the dump.
BEGIN;
CREATE TABLE public."w479
nl" (id int PRIMARY KEY);
INSERT INTO public."w479
nl" VALUES (1);
SELECT nodes_synced FROM pdb_mapped_graph_create('w479_nl', E'w479\nnl', 'id');
CREATE TEMP TABLE w479_nl_stream AS
SELECT kind, body, row_number() OVER () AS n FROM pdb_graph_dump;
SELECT pg_temp.w479_empty();
INSERT INTO pdb_graph_dump SELECT kind, body FROM w479_nl_stream ORDER BY n;
ALTER TABLE public."w479
nl" RENAME TO "w479
renamed";
SELECT * FROM pdb_mapped_graph_verify('w479_nl', p_privileged_owner => true);
ROLLBACK;

-- The restore writes the graph's rows with the sync flag on, and an error
-- in those writes, caught by the caller, leaves it off.  A trigger of the
-- test's own fails the second node's insert.
BEGIN;
CREATE TABLE public.w479_src (id int PRIMARY KEY, name text);
INSERT INTO public.w479_src VALUES (1, 'a'), (2, 'b');
SELECT nodes_synced FROM pdb_mapped_graph_create('w479_copy', 'w479_src', 'id');
CREATE TEMP TABLE w479_flag_stream AS
SELECT kind, body, row_number() OVER () AS n FROM pdb_graph_dump;
SELECT pg_temp.w479_empty();
CREATE FUNCTION pg_temp.w479_fail() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    RAISE NOTICE 'writing node %, sync flag %', NEW.properties->>'name',
        current_setting('plexaridb.mapped_sync_in_progress');
    IF NEW.properties->>'name' = 'b' THEN
        RAISE EXCEPTION 'w479: the second node fails';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER w479_fail BEFORE INSERT ON plexaridb.pdb_nodes
    FOR EACH ROW EXECUTE FUNCTION pg_temp.w479_fail();
DO $$
BEGIN
    INSERT INTO plexaridb.pdb_graph_dump SELECT kind, body FROM w479_flag_stream ORDER BY n;
    RAISE NOTICE 'not reached';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'caught: %; sync flag now %', SQLERRM,
        current_setting('plexaridb.mapped_sync_in_progress');
END $$;
SELECT current_setting('plexaridb.mapped_sync_in_progress') AS sync_flag_after;
ROLLBACK;

-- The user's graph hooks do not run for a restore's writes: they ran when
-- the dumped database wrote the rows.
BEGIN;
CREATE TABLE public.w479_hook_log (node_id bigint);
CREATE FUNCTION plexaridb.w479_hook(ctx jsonb) RETURNS void LANGUAGE sql AS $$
    INSERT INTO public.w479_hook_log VALUES ((ctx->>'node_id')::bigint)
$$;
SELECT pdb_register_hook('after_node_create', 'W479HK', 'w479_hook') IS NOT NULL AS registered;
SELECT r FROM pdb_cypher('CREATE (:W479HK {name: "h"})') r;
SELECT count(*) AS hook_rows FROM public.w479_hook_log;
CREATE TEMP TABLE w479_hook_stream AS
SELECT kind, body, row_number() OVER () AS n FROM pdb_graph_dump;
SELECT pg_temp.w479_empty();
INSERT INTO pdb_graph_dump SELECT kind, body FROM w479_hook_stream ORDER BY n;
SELECT count(*) AS hook_rows, (SELECT count(*) FROM pdb_nodes WHERE node_type = 'W479HK') AS nodes
  FROM public.w479_hook_log;
SELECT r FROM pdb_cypher('CREATE (:W479HK {name: "after"})') r;
SELECT count(*) AS hook_rows FROM public.w479_hook_log;
ROLLBACK;

-- A registration's names are resolved whole, each in its own schema, and
-- checked: each crafted stream is refused, and nothing is written.
BEGIN;
CREATE TABLE public.w479_src (id int PRIMARY KEY, name text);
INSERT INTO public.w479_src VALUES (1, 'a');
CREATE TABLE public.w479_tsrc (k1 int, k2 text, v int, PRIMARY KEY (k1, k2));
INSERT INTO public.w479_tsrc VALUES (1, 'x', 10);
CREATE VIEW public.w479_view AS SELECT * FROM public.w479_src;
CREATE TABLE public.w479_member (id int PRIMARY KEY, name text);
ALTER EXTENSION plexaridb ADD TABLE public.w479_member;
CREATE VIEW plexaridb_sources.w479_fake AS SELECT c.relname FROM pg_catalog.pg_class c WHERE false;
SELECT nodes_synced FROM pdb_mapped_graph_create('w479_copy', 'w479_src', 'id');
SELECT nodes_synced FROM pdb_mapped_graph_create_topology('w479_topo', 'public.w479_tsrc',
                                                           ARRAY['k1', 'k2'], 'W479T');
CREATE TEMP TABLE w479_res_stream AS
SELECT kind, body, row_number() OVER () AS n FROM pdb_graph_dump;
SELECT pg_temp.w479_empty();
-- The stream with one field of the copying graph's mapping, or of the
-- topology graph's, changed.
CREATE FUNCTION pg_temp.w479_with(storage text, field text, val jsonb) RETURNS SETOF record
LANGUAGE sql AS $$
    SELECT s.kind,
           CASE WHEN s.kind = 'registration' THEN
               jsonb_set(s.body, '{mappings}', (
                   SELECT jsonb_agg(CASE WHEN m->>'storage' = storage
                                         THEN jsonb_set(m, ARRAY[field], val) ELSE m END
                                    ORDER BY o)
                     FROM jsonb_array_elements(s.body->'mappings') WITH ORDINALITY x(m, o)))
           ELSE s.body END
      FROM w479_res_stream s ORDER BY s.n
$$;
\set VERBOSITY terse
SAVEPOINT s;
-- a system catalog
INSERT INTO pdb_graph_dump SELECT * FROM pg_temp.w479_with('copy', 'source_nsp', '"pg_catalog"')
    AS t(kind text, body jsonb);
ROLLBACK TO SAVEPOINT s;
INSERT INTO pdb_graph_dump SELECT * FROM pg_temp.w479_with('copy', 'source_nsp', '"plexaridb"')
    AS t(kind text, body jsonb);
ROLLBACK TO SAVEPOINT s;
-- a dotted name, not parsed into a schema and a table: it names a table
-- called that, which does not exist
INSERT INTO pdb_graph_dump SELECT * FROM pg_temp.w479_with('copy', 'source_rel', '"w479_src.w479_src"')
    AS t(kind text, body jsonb);
ROLLBACK TO SAVEPOINT s;
-- a quoted name, not unquoted
INSERT INTO pdb_graph_dump SELECT * FROM pg_temp.w479_with('copy', 'source_rel', '"\"w479_src\""')
    AS t(kind text, body jsonb);
ROLLBACK TO SAVEPOINT s;
-- an extension's member table
INSERT INTO pdb_graph_dump SELECT * FROM pg_temp.w479_with('copy', 'source_rel', '"w479_member"')
    AS t(kind text, body jsonb);
ROLLBACK TO SAVEPOINT s;
-- a relation of another kind than the dump's under the same name
INSERT INTO pdb_graph_dump SELECT * FROM pg_temp.w479_with('copy', 'source_rel', '"w479_view"')
    AS t(kind text, body jsonb);
ROLLBACK TO SAVEPOINT s;
-- a view under a topology graph, the kind matching
INSERT INTO pdb_graph_dump SELECT * FROM pg_temp.w479_with('topology', 'source_relkind', '"v"')
    AS t(kind text, body jsonb);
ROLLBACK TO SAVEPOINT s;
-- a key type the column is not of
INSERT INTO pdb_graph_dump SELECT * FROM pg_temp.w479_with('topology', 'key_type_names',
                                                           '[["pg_catalog", "int8"], ["pg_catalog", "text"]]')
    AS t(kind text, body jsonb);
ROLLBACK TO SAVEPOINT s;
-- an anchor outside plexaridb_sources, and one over another table
INSERT INTO pdb_graph_dump SELECT * FROM pg_temp.w479_with('topology', 'anchor_nsp', '"public"')
    AS t(kind text, body jsonb);
ROLLBACK TO SAVEPOINT s;
INSERT INTO pdb_graph_dump SELECT * FROM pg_temp.w479_with('topology', 'anchor_rel', '"w479_fake"')
    AS t(kind text, body jsonb);
ROLLBACK TO SAVEPOINT s;
-- a name holding a newline, which every message spells escaped, so a
-- stream cannot forge a line of the server log
INSERT INTO pdb_graph_dump SELECT * FROM pg_temp.w479_with('copy', 'source_rel', to_jsonb(E'w479\nLOG:  forged'::text))
    AS t(kind text, body jsonb);
ROLLBACK TO SAVEPOINT s;
INSERT INTO pdb_graph_dump
SELECT kind, CASE WHEN kind = 'registration' THEN jsonb_set(body, '{owner}', to_jsonb(E'w479\nrole'::text))
                  ELSE body END
  FROM w479_res_stream ORDER BY n;
ROLLBACK TO SAVEPOINT s;
-- an object id, which never travels
INSERT INTO pdb_graph_dump SELECT * FROM pg_temp.w479_with('copy', 'source_oid', '1259')
    AS t(kind text, body jsonb);
ROLLBACK TO SAVEPOINT s;
-- an owner that is no role here
INSERT INTO pdb_graph_dump
SELECT kind, CASE WHEN kind = 'registration' THEN jsonb_set(body, '{owner}', '"w479_no_such_role"')
                  ELSE body END
  FROM w479_res_stream ORDER BY n;
ROLLBACK TO SAVEPOINT s;
\set VERBOSITY default
SELECT count(*) AS mappings FROM pdb_mapped_graph_mappings;
-- The stream unchanged restores.
INSERT INTO pdb_graph_dump SELECT kind, body FROM w479_res_stream ORDER BY n;
SELECT graph_name, verified FROM pdb_mapped_graph_mappings ORDER BY graph_name;
ROLLBACK;

-- A restore is refused by a target holding any row of a table the stream
-- fills or any registration, each named.  The membership rows are made
-- without their node or relationship (the reference triggers off) so the
-- check meets them first.
BEGIN;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
\set VERBOSITY terse
INSERT INTO pdb_graphs (graph_id, graph_name) VALUES (9479101, 'w479_t');
SAVEPOINT s;
SET LOCAL session_replication_role = replica;
INSERT INTO pdb_node_graphs (node_id, graph_id) VALUES (9479101, 9479101);
RESET session_replication_role;
INSERT INTO pdb_graph_dump VALUES ('header', (SELECT h FROM w479_h)), ('end', pg_temp.w479_end('s1', '{}'));
ROLLBACK TO SAVEPOINT s;
SET LOCAL session_replication_role = replica;
INSERT INTO pdb_edge_scope (edge_id, graph_id) VALUES (9479101, 9479101);
RESET session_replication_role;
INSERT INTO pdb_graph_dump VALUES ('header', (SELECT h FROM w479_h)), ('end', pg_temp.w479_end('s1', '{}'));
ROLLBACK TO SAVEPOINT s;
INSERT INTO pdb_graph_dump VALUES ('header', (SELECT h FROM w479_h)), ('end', pg_temp.w479_end('s1', '{}'));
ROLLBACK TO SAVEPOINT s;
DELETE FROM pdb_graphs WHERE graph_id = 9479101;
INSERT INTO pdb_property_graphs (graph_name) VALUES ('w479_pg');
INSERT INTO pdb_graph_dump VALUES ('header', (SELECT h FROM w479_h)), ('end', pg_temp.w479_end('s1', '{}'));
ROLLBACK TO SAVEPOINT s;
DELETE FROM pdb_graphs WHERE graph_id = 9479101;
INSERT INTO pdb_mapped_graph_mappings (graph_name, graph_id, mapping_type, source_table)
VALUES ('w479_gone', 9479102, 'node', 'w479_nothing');
INSERT INTO pdb_graph_dump VALUES ('header', (SELECT h FROM w479_h)), ('end', pg_temp.w479_end('s1', '{}'));
ROLLBACK TO SAVEPOINT s;
\set VERBOSITY default
ROLLBACK;

-- A registration whose graph row is gone belongs to no carried graph and
-- is not carried.
BEGIN;
INSERT INTO pdb_mapped_graph_mappings (graph_name, graph_id, mapping_type, source_table)
VALUES ('w479_gone', 9479102, 'node', 'w479_nothing');
SELECT count(*) FILTER (WHERE kind = 'registration') AS registrations FROM pdb_graph_dump;
ROLLBACK;

-- What a dump leaves out, and the home graphs it gives in their place.
-- A session graph's node that belongs to no carried graph is left out; a
-- session graph's node that is in the default graph or in a carried named
-- graph is carried, homed there.  A registered graph is carried, with its
-- registration (here an owner and no mappings).  A node whose home graph's
-- row is gone (removed here with the reference
-- triggers off, as no write of the extension leaves it) is carried, homed
-- in the default graph, without its membership of the missing graph.
-- The stream, replayed into the emptied graph, restores: what the restore
-- derives agrees with what was carried.  The dumping session's graph,
-- tenant, predicate and search_path change nothing in the stream.
BEGIN;
SELECT pdb_create_graph('w479_ga') AS ga \gset
INSERT INTO pdb_graphs (graph_id, graph_name) VALUES
    (9479201, 'w479_tmp'), (9479202, 'w479_reg'), (9479203, 'w479_dropped');
INSERT INTO pdb_temp_graphs (graph_id, graph_name, session_id) VALUES (9479201, 'w479_tmp', 'w479');
INSERT INTO pdb_mapped_graph_owner VALUES (9479202, current_user::regrole, current_user);
INSERT INTO pdb_nodes (node_id, node_type, node_labels, graph_id) VALUES
    (9479211, 'W479H', ARRAY['W479H'], 9479201),
    (9479212, 'W479H', ARRAY['W479H'], 9479202),
    (9479213, 'W479H', ARRAY['W479H'], 9479202),
    (9479214, 'W479H', ARRAY['W479H'], 9479202),
    (9479215, 'W479H', ARRAY['W479H'], 9479203);
SELECT pdb_add_node_to_graph(9479213, 'default') IS NOT NULL AS added,
       pdb_add_node_to_graph(9479214, 'w479_ga') IS NOT NULL AS added,
       pdb_add_node_to_graph(9479215, 'default') IS NOT NULL AS added;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id) VALUES
    (9479221, 9479214, 9479214, 'W479K', 9479202),
    (9479222, 9479212, 9479212, 'W479K', 9479202),
    (9479223, 9479211, 9479211, 'W479K', 9479201);
SET LOCAL session_replication_role = replica;
DELETE FROM pdb_graphs WHERE graph_id = 9479203;
RESET session_replication_role;
SELECT n.node_id, n.graph_id, n.in_default,
       (SELECT array_agg(g.graph_id ORDER BY g.graph_id) FROM pdb_node_graphs g
         WHERE g.node_id = n.node_id) AS memberships
  FROM pdb_nodes n WHERE n.node_type = 'W479H' ORDER BY n.node_id;
-- The carrier streams its rows in order.
CREATE TEMP TABLE w479_omit_stream AS
SELECT kind, body, row_number() OVER () AS n FROM pdb_graph_dump;
SELECT kind, body - 'created_at' - 'updated_at' - 'properties' - 'node_type' - 'node_labels'
           - 'weight' - 'from_node' - 'to_node' - 'edge_type' AS body
  FROM w479_omit_stream
 WHERE (kind IN ('node', 'departure', 'membership') AND (body->>'node_id')::bigint BETWEEN 9479211 AND 9479215)
    OR (kind IN ('relationship', 'scope') AND (body->>'edge_id')::bigint BETWEEN 9479221 AND 9479223)
    OR (kind = 'graph' AND body->>'graph_name' LIKE 'w479%')
 ORDER BY n;
SELECT count(*) AS omitted_graph_rows FROM w479_omit_stream
 WHERE (body->>'graph_id')::int IN (9479201, 9479203);
-- The same stream read under a confined session.
SET LOCAL plexaridb.current_graph = 'w479_ga';
SET LOCAL plexaridb.tenant_id = 'w479_tenant';
SET LOCAL plexaridb.allowed_labels = 'W479P';
SET LOCAL plexaridb.acl_node_predicate = 'false';
SET LOCAL search_path = public, pg_temp;
SELECT (SELECT count(*) FROM (SELECT kind, body FROM plexaridb.pdb_graph_dump
                               WHERE kind NOT IN ('header', 'end')
                              EXCEPT ALL SELECT kind, body FROM w479_omit_stream
                               WHERE kind NOT IN ('header', 'end')) d) AS extra,
       (SELECT count(*) FROM (SELECT kind, body FROM w479_omit_stream WHERE kind NOT IN ('header', 'end')
                              EXCEPT ALL SELECT kind, body FROM plexaridb.pdb_graph_dump
                               WHERE kind NOT IN ('header', 'end')) d) AS missing;
RESET search_path;
RESET plexaridb.acl_node_predicate;
RESET plexaridb.allowed_labels;
RESET plexaridb.tenant_id;
RESET plexaridb.current_graph;
-- Replayed into the emptied graph.
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
DELETE FROM pdb_node_graphs;
DELETE FROM pdb_mapped_graph_owner;
DELETE FROM pdb_graphs WHERE graph_id <> 1;
DELETE FROM pdb_default_graph_partial;
INSERT INTO pdb_graph_dump SELECT kind, body FROM w479_omit_stream ORDER BY n;
SELECT node_id, graph_id = :ga AS in_ga, graph_id = 1 AS in_default_home, in_default
  FROM pdb_nodes WHERE node_type = 'W479H' ORDER BY node_id;
SELECT edge_id, graph_id = :ga AS in_ga, in_default FROM pdb_edges
 WHERE edge_id BETWEEN 9479221 AND 9479223 ORDER BY edge_id;
SELECT g.graph_name FROM pdb_graphs g ORDER BY g.graph_id;
ROLLBACK;

-- A bulk load's nodes waiting in pdb_nodes_staging for a store build are
-- in neither pdb_nodes nor the store: a dump refuses while they wait, and
-- so does a restore into a database holding them.
BEGIN;
INSERT INTO pdb_nodes_staging (node_id, node_type, node_labels) VALUES (9677201, 'W677S', ARRAY['W677S']);
\set VERBOSITY terse
SAVEPOINT s;
SELECT count(*) FROM pdb_graph_dump;
ROLLBACK TO SAVEPOINT s;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
INSERT INTO pdb_graph_dump VALUES ('header', (SELECT h FROM w479_h)), ('end', pg_temp.w479_end('s1', '{}'));
ROLLBACK TO SAVEPOINT s;
\set VERBOSITY default
ROLLBACK;

-- The header's graph id sequence is at least the highest graph id the
-- database holds, a left-out session graph made with an explicit id
-- included, so a graph made after the restore never takes a left-out
-- graph's id.
BEGIN;
INSERT INTO pdb_graphs (graph_id, graph_name) VALUES (9677100, 'w677_left');
INSERT INTO pdb_temp_graphs (graph_id, graph_name, session_id) VALUES (9677100, 'w677_left', 'w677');
CREATE TEMP TABLE w677_stream AS
SELECT kind, body, row_number() OVER () AS n FROM pdb_graph_dump;
SELECT (body->>'graph_seq')::bigint >= 9677100 AS covers_left_out
  FROM w677_stream WHERE kind = 'header';
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
DELETE FROM pdb_node_graphs;
DELETE FROM pdb_temp_graphs;
DELETE FROM pdb_graphs WHERE graph_id <> 1;
DELETE FROM pdb_default_graph_partial;
INSERT INTO pdb_graph_dump SELECT kind, body FROM w677_stream ORDER BY n;
SELECT pdb_create_graph('w677_after') > 9677100 AS new_id_past;
ROLLBACK;

-- The janitor's sweep empties a park nothing has written to for a day.
INSERT INTO pdb_graph_dump VALUES ('header', (SELECT h FROM w479_h));
SELECT _pdb_graph_dump_park_sweep() AS swept_fresh;
UPDATE _pdb_graph_dump_park SET parked_at = parked_at - interval '2 days';
SELECT _pdb_graph_dump_park_sweep() AS swept_stale;

DROP FUNCTION public.w479_definer_count();
REVOKE ALL ON pdb_graph_dump FROM pdb_test_w479_t, pdb_test_w479_b;
REVOKE ALL ON SCHEMA plexaridb FROM pdb_test_w479_t, pdb_test_w479_b;
DROP ROLE pdb_test_w479_t, pdb_test_w479_b;
