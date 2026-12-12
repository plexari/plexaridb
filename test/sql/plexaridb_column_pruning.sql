-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Column pruning — skip unused edge/node properties in SPI queries
-- When edge variables are anonymous or unreferenced downstream, skip fetching
-- e.properties (uses NULL::jsonb). When source nodes are only used as traversal
-- anchors, skip fetching node properties.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Helper: replaces the estimated row counts in EXPLAIN output with N, so
-- the output does not depend on table statistics.
CREATE OR REPLACE FUNCTION _test_explain(q text) RETURNS text
LANGUAGE SQL AS $$
    SELECT regexp_replace(pdb_cypher_explain(q), '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g');
$$;

-- Setup
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

-- Create nodes with properties
SELECT pdb_create_node(1, 'Person', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(2, 'Person', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_node(3, 'Company', '{"name": "Acme", "size": 100}'::jsonb);
SELECT pdb_create_node(4, 'City', '{"name": "NYC", "pop": 8000000}'::jsonb);
SELECT pdb_create_node(5, 'Person', '{"name": "Charlie", "age": 35}'::jsonb);

-- Create edges with properties
SELECT pdb_create_edge(1, 2, 'KNOWS', '{"since": 2020, "weight": 0.9}'::jsonb);
SELECT pdb_create_edge(2, 3, 'WORKS_AT', '{"role": "engineer"}'::jsonb);
SELECT pdb_create_edge(3, 4, 'LOCATED_IN', '{"type": "hq"}'::jsonb);
SELECT pdb_create_edge(1, 5, 'KNOWS', '{"since": 2018}'::jsonb);
SELECT pdb_create_edge(5, 3, 'WORKS_AT', '{"role": "manager"}'::jsonb);

-- ============================================================
-- Section 1: Edge property pruning — anonymous edge
-- Anonymous edges have no variable, so edge properties are never
-- accessed and the generated SQL does not fetch them.
-- ============================================================

-- Anonymous edge: properties should be pruned
SELECT pdb_cypher('MATCH (a:Person {name: "Alice"})-->(b) RETURN b.name')
    AS result ORDER BY result;

-- ============================================================
-- Section 2: Edge property pruning — named but unreferenced edge
-- Edge variable r is bound but never used in RETURN or WHERE.
-- ============================================================

SELECT pdb_cypher('MATCH (a:Person {name: "Alice"})-[r:KNOWS]->(b) RETURN b.name')
    AS result ORDER BY result;

-- ============================================================
-- Section 3: Edge properties NOT pruned — edge variable referenced
-- Edge variable r is used in RETURN, so properties must be fetched.
-- ============================================================

SELECT pdb_cypher('MATCH (a:Person {name: "Alice"})-[r:KNOWS]->(b) RETURN r.since, b.name')
    AS result ORDER BY result;

-- ============================================================
-- Section 4: Source node property pruning
-- Source node a is only used as traversal anchor, not in RETURN.
-- ============================================================

SELECT pdb_cypher('MATCH (a:Person)-[:KNOWS]->(b) RETURN b.name')
    AS result ORDER BY result;

-- ============================================================
-- Section 5: Source node NOT pruned — node variable referenced
-- Source node a is used in RETURN.
-- ============================================================

SELECT pdb_cypher('MATCH (a:Person)-[:KNOWS]->(b) RETURN a.name, b.name')
    AS result ORDER BY result;

-- ============================================================
-- Section 6: Multi-hop with both edge and node pruning
-- Only final destination properties matter.
-- ============================================================

SELECT pdb_cypher('MATCH (a:Person {name: "Alice"})-[:KNOWS]->()-[:WORKS_AT]->(c) RETURN c.name')
    AS result ORDER BY result;

-- ============================================================
-- Section 7: Path variable prevents edge pruning
-- Named path p requires full edge JSONB for path construction.
-- ============================================================

SELECT pdb_cypher('MATCH p = (a:Person {name: "Alice"})-[:KNOWS]->(b) RETURN length(p)')
    AS result ORDER BY result;

-- ============================================================
-- Section 8: GUC toggle — disable column pruning
-- Results should be identical with pruning disabled.
-- ============================================================

SET plexaridb.optimizer_column_pruning = off;

SELECT pdb_cypher('MATCH (a:Person {name: "Alice"})-->(b) RETURN b.name')
    AS result ORDER BY result;

SELECT pdb_cypher('MATCH (a:Person)-[:KNOWS]->(b) RETURN b.name')
    AS result ORDER BY result;

SET plexaridb.optimizer_column_pruning = on;

-- ============================================================
-- Section 9: WHERE on edge prevents pruning
-- Edge variable used in WHERE must retain properties.
-- ============================================================

SELECT pdb_cypher('MATCH (a:Person)-[r:KNOWS]->(b) WHERE r.since > 2019 RETURN b.name')
    AS result ORDER BY result;

-- ============================================================
-- Section 10: WITH clause — source node pruned after WITH
-- After WITH, source variable a is no longer in scope.
-- ============================================================

SELECT pdb_cypher('MATCH (a:Person)-[:KNOWS]->(b) WITH b MATCH (b)-[:WORKS_AT]->(c) RETURN c.name')
    AS result ORDER BY result;

-- ====================================================================
-- Dead variable elimination in WITH projections
-- Unused WITH items pruned, identity WITH eliminated.
-- ====================================================================

-- Setup: three DVE513 nodes in a chain
SELECT pdb_create_node(51301, 'DVE513', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(51302, 'DVE513', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_node(51303, 'DVE513', '{"name": "Charlie", "age": 35}'::jsonb);
SELECT pdb_create_edge(51301, 51302, 'DVE513K', '{}'::jsonb);
SELECT pdb_create_edge(51302, 51303, 'DVE513K', '{}'::jsonb);

-- EXPLAIN: dead variable eliminated
SELECT _test_explain('MATCH (n:DVE513) WITH n.name AS name, n.age AS age RETURN name')
    LIKE '%Project%' AS has_project;

-- Correctness: unused WITH item doesn't affect result
SELECT * FROM pdb_cypher('MATCH (n:DVE513) WITH n.name AS name, n.age AS age RETURN name ORDER BY name') AS r;

-- Identity WITH elimination
SELECT * FROM pdb_cypher('MATCH (n:DVE513) WITH n RETURN n.name ORDER BY n.name') AS r;

-- Cleanup: the DVE513 nodes and edges
DELETE FROM pdb_edges WHERE from_node BETWEEN 51301 AND 51303;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 51301 AND 51303;

-- ====================================================================
-- Alias step overhead elimination
-- WITH projections with dead vars + identity live vars eliminated.
-- ====================================================================

-- Setup: two AS514 nodes and one edge
SELECT pdb_create_node(51401, 'AS514', '{"name": "Alice", "score": 95}'::jsonb);
SELECT pdb_create_node(51402, 'AS514', '{"name": "Bob", "score": 88}'::jsonb);
SELECT pdb_create_edge(51401, 51402, 'AS514K', '{}'::jsonb);

-- Semantically equivalent queries should produce same results
SELECT * FROM pdb_cypher('MATCH (a:AS514)-[:AS514K]->(b:AS514) RETURN a.name, b.name') AS r;

SELECT * FROM pdb_cypher('MATCH (a:AS514)-[:AS514K]->(b:AS514) WITH a, b RETURN a.name, b.name') AS r;

-- Cleanup: the AS514 nodes and edge
DELETE FROM pdb_edges WHERE from_node BETWEEN 51401 AND 51402;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 51401 AND 51402;

-- ====================================================================
-- Cross-Project Column Pruning
-- Column pruning propagates through Project (WITH) node boundaries.
-- ====================================================================

-- Setup: CP669 people, a CP669C company and the edges between them
SELECT pdb_create_node(66901, 'CP669', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(66902, 'CP669', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_node(66903, 'CP669C', '{"name": "Acme"}'::jsonb);
SELECT pdb_create_edge(66901, 66902, 'CP669K', '{}'::jsonb);
SELECT pdb_create_edge(66902, 66903, 'CP669W', '{}'::jsonb);

-- WITH scope: source node pruned after WITH
SELECT * FROM pdb_cypher('MATCH (a:CP669)-[:CP669K]->(b) WITH b MATCH (b)-[:CP669W]->(c) RETURN c.name') AS r;

-- Multi-hop with WITH: only final destination matters
SELECT * FROM pdb_cypher('MATCH (a:CP669 {name: "Alice"})-[:CP669K]->(b) WITH b MATCH (b)-[:CP669W]->(c) RETURN c.name') AS r;

-- Cleanup: the CP669 nodes and edges
DELETE FROM pdb_edges WHERE from_node BETWEEN 66901 AND 66903;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 66901 AND 66903;

-- ====================================================================
-- A property read only by an UNWIND, a correlated MATCH's inline map, a
-- FOREACH or a procedure's arguments keeps the Expand's properties.  If
-- pruning missed such a read, the relationship or destination would be
-- fetched without properties, and the query would return no rows or
-- nulls, or create nothing.  Each shape is compared with the same query
-- with column pruning off.
-- W266PrnP/W266PrnPost/W266PrnQ/W266PrnX/W266PrnC and the 92665xx-92666xx ids
-- are this section's.
-- ====================================================================
DELETE FROM pdb_edges WHERE edge_type = 'W266PrnC';
DELETE FROM pdb_nodes WHERE node_type IN ('W266PrnP', 'W266PrnPost', 'W266PrnQ', 'W266PrnX');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (9266501, 'W266PrnP', ARRAY['W266PrnP'], '{"n": 1}'),
  (9266511, 'W266PrnPost', ARRAY['W266PrnPost'], '{"t": "a"}'),
  (9266521, 'W266PrnQ', ARRAY['W266PrnQ'], '{"t": "a"}'),
  (9266522, 'W266PrnQ', ARRAY['W266PrnQ'], '{"t": "b"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
  (9266601, 9266511, 9266501, 'W266PrnC', '{"t": "b", "year": "2015"}');
CREATE TEMP TABLE w266_q (o int, q text);
INSERT INTO w266_q VALUES
  (1, 'MATCH ()-[r:W266PrnC]-() UNWIND keys(r) AS x RETURN DISTINCT x AS k ORDER BY k'),
  (2, 'MATCH (a:W266PrnP)<-[:W266PrnC]-(p) UNWIND keys(p) AS k RETURN k'),
  (3, 'MATCH (a:W266PrnP)<-[:W266PrnC]-(p) UNWIND [p] AS x RETURN x.t AS t'),
  (4, 'MATCH (a:W266PrnP)<-[:W266PrnC]-(p) MATCH (q:W266PrnQ {t: p.t}) RETURN q.t AS t'),
  (5, 'MATCH (a:W266PrnP)<-[r:W266PrnC]-(p) MATCH (q:W266PrnQ {t: r.t}) RETURN q.t AS t'),
  (6, 'MATCH (a:W266PrnP)<-[r:W266PrnC]-(p) CALL apoc.convert.toJson(r) YIELD value RETURN value CONTAINS ''"year"'' AS has_year'),
  (7, 'MATCH (a:W266PrnP)<-[:W266PrnC]-(p) CALL apoc.convert.toJson(p) YIELD value RETURN value CONTAINS ''"t"'' AS has_t');
CREATE TEMP TABLE w266_on AS
SELECT q.o, r::text AS r FROM w266_q q, LATERAL pdb_cypher(q.q) r;
SET plexaridb.optimizer_column_pruning = off;
CREATE TEMP TABLE w266_off AS
SELECT q.o, r::text AS r FROM w266_q q, LATERAL pdb_cypher(q.q) r;
RESET plexaridb.optimizer_column_pruning;
SELECT o, r FROM w266_on ORDER BY o, r;
SELECT (SELECT count(*) FROM (SELECT * FROM w266_on EXCEPT ALL SELECT * FROM w266_off) d)
     + (SELECT count(*) FROM (SELECT * FROM w266_off EXCEPT ALL SELECT * FROM w266_on) d)
       AS w266_differ;
-- FOREACH: over the relationship's keys, and reading one in its body
SELECT count(*) AS w266_foreach FROM pdb_cypher('MATCH (a:W266PrnP)<-[r:W266PrnC]-(p) FOREACH (k IN keys(r) | CREATE (:W266PrnX {k: k}))');
SELECT count(*) AS w266_foreach_body FROM pdb_cypher('MATCH (a:W266PrnP)<-[r:W266PrnC]-(p) FOREACH (i IN [1] | CREATE (:W266PrnX {t: r.t}))');
SELECT array_agg(coalesce(properties->>'k', 't=' || (properties->>'t')) ORDER BY 1) AS w266_foreach_made
  FROM pdb_nodes WHERE node_type = 'W266PrnX';
-- the pruning stays where nothing reads the properties
SELECT bool_or(l ~ 'W266PrnC.*\[skip-dst-props\]') AS w266_id_only_bare
  FROM regexp_split_to_table(pdb_cypher_explain('MATCH (a:W266PrnP)<-[:W266PrnC]-(p) UNWIND [id(p)] AS i RETURN i'), E'\n') l;
SELECT bool_or(l ~ 'W266PrnC.*\[skip-dst-props\]') AS w266_whole_bare
  FROM regexp_split_to_table(pdb_cypher_explain('MATCH (a:W266PrnP)<-[:W266PrnC]-(p) UNWIND [p] AS x RETURN x.t AS t'), E'\n') l;
DROP TABLE w266_q, w266_on, w266_off;
DELETE FROM pdb_edges WHERE edge_type = 'W266PrnC';
DELETE FROM pdb_nodes WHERE node_type IN ('W266PrnP', 'W266PrnPost', 'W266PrnQ', 'W266PrnX');

-- ====================================================================
-- collect(m) AS ms is pruned only when everything above reads ms by
-- count or identity.  Each shape below reads the collected nodes'
-- properties some other way, and each must answer what it answers with
-- pruning off:
--   1 a property filter inside the comprehension
--   2 head()
--   3 a map projection
--   4 UNWIND
--   5 a subscript after a WITH
--   6 a pattern whose other node carries a property
--   7 the list returned under a later WITH
--   8 a rename
--   9 an equality and reverse()
--  10 a subscript under a filtering WITH
--  11 identity only (it may prune)
--  12 a procedure argument
-- W267ColP/W267ColM/W267ColW and the 92675xx-92678xx ids are this
-- section's.
-- ====================================================================
DELETE FROM pdb_edges WHERE edge_type = 'W267ColW';
DELETE FROM pdb_nodes WHERE node_type IN ('W267ColP', 'W267ColM');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9267500 + g, 'W267ColP', ARRAY['W267ColP'], jsonb_build_object('id', g) FROM generate_series(0, 3) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9267600 + g, 'W267ColM', ARRAY['W267ColM'], jsonb_build_object('id', g, 'v', g % 4, 'name', 'm' || g) FROM generate_series(0, 11) g;
-- message g belongs to person g % 4, and points at message g + 1 (mod 12)
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 9267700 + g, 9267600 + g, 9267500 + (g % 4), 'W267ColW', '{}' FROM generate_series(0, 11) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 9267800 + g, 9267600 + g, 9267600 + ((g + 1) % 12), 'W267ColW', '{}' FROM generate_series(0, 11) g;
\set w267_base 'MATCH (p:W267ColP) OPTIONAL MATCH (p)<-[:W267ColW]-(m:W267ColM) WITH p, collect(m) AS ms '
CREATE TEMP TABLE w267_q (o int, q text);
INSERT INTO w267_q VALUES
 (1, :'w267_base' || 'RETURN p.id AS id, size([e IN ms WHERE e.v > 1]) AS n ORDER BY id'),
 (2, :'w267_base' || 'RETURN p.id AS id, head(ms).name AS h ORDER BY id'),
 (3, :'w267_base' || 'RETURN p.id AS id, [e IN ms | e.name] AS names ORDER BY id'),
 (4, :'w267_base' || 'UNWIND ms AS e RETURN p.id AS id, e.name AS n ORDER BY id, n'),
 (5, :'w267_base' || 'WITH p, ms RETURN p.id AS id, ms[0].v AS v ORDER BY id'),
 (6, :'w267_base' || 'RETURN p.id AS id, size([e IN ms WHERE (e)-[:W267ColW]->(:W267ColM {v: 2})]) AS n ORDER BY id'),
 (7, :'w267_base' || 'WITH p, size(ms) AS n, ms RETURN p.id AS id, n, ms ORDER BY id'),
 (8, :'w267_base' || 'WITH p, ms AS other RETURN p.id AS id, [e IN other | e.v] AS vs ORDER BY id'),
 (9, :'w267_base' || 'RETURN p.id AS id, size([e IN ms WHERE e = e]) AS n, reverse(ms)[0].name AS r ORDER BY id'),
 (10, :'w267_base' || 'WITH p, ms WHERE size(ms) > 2 RETURN p.id AS id, size(ms) AS n, ms[1].id AS second ORDER BY id'),
 (11, :'w267_base' || 'RETURN p.id AS id, size([e IN ms WHERE e IS NOT NULL AND id(e) > 9267603]) AS n ORDER BY id'),
 (12, :'w267_base' || 'CALL apoc.convert.toJson(ms) YIELD value RETURN p.id AS id, value CONTAINS ''name'' AS has ORDER BY id');
CREATE TEMP TABLE w267_on AS SELECT q.o, r::text AS r FROM w267_q q, LATERAL pdb_cypher(q.q) r;
SET plexaridb.optimizer_skip_dst_props = off;
SET plexaridb.optimizer_column_pruning = off;
CREATE TEMP TABLE w267_off AS SELECT q.o, r::text AS r FROM w267_q q, LATERAL pdb_cypher(q.q) r;
RESET plexaridb.optimizer_skip_dst_props;
RESET plexaridb.optimizer_column_pruning;
SELECT q.o, (SELECT count(*) FROM w267_on a WHERE a.o = q.o) AS w267_rows,
       (SELECT count(*) FROM (SELECT r FROM w267_on a WHERE a.o = q.o EXCEPT ALL SELECT r FROM w267_off b WHERE b.o = q.o) d)
     + (SELECT count(*) FROM (SELECT r FROM w267_off b WHERE b.o = q.o EXCEPT ALL SELECT r FROM w267_on a WHERE a.o = q.o) d) AS w267_differ
  FROM w267_q q ORDER BY q.o;
-- the answers the property reads give
SELECT o, r FROM w267_on WHERE o IN (1, 2, 6, 11) ORDER BY o, r;
-- identity alone prunes; a property read does not
SELECT bool_or(l ~ 'W267ColW.*\[skip-dst-props\]') AS w267_identity_bare
  FROM regexp_split_to_table(pdb_cypher_explain((SELECT q FROM w267_q WHERE o = 11)), E'\n') l;
SELECT bool_or(l ~ 'W267ColW.*\[skip-dst-props\]') AS w267_filter_bare
  FROM regexp_split_to_table(pdb_cypher_explain((SELECT q FROM w267_q WHERE o = 1)), E'\n') l;
DROP TABLE w267_q, w267_on, w267_off;
DELETE FROM pdb_edges WHERE edge_type = 'W267ColW';
DELETE FROM pdb_nodes WHERE node_type IN ('W267ColP', 'W267ColM');

-- ====================================================================
-- A destination's properties are pruned only when nothing reads
-- them -- nothing above the operator, and none of its own predicates the
-- executor evaluates in C.  An undirected Expand applies its destination
-- WHERE in C (its SQL cannot say which endpoint is the destination) and
-- may take a source row's value as the destination; a var-length expand
-- re-checks its destination WHERE in C.  Each shape answers what it
-- answers with pruning off; the write sets every matching edge.
-- W273P/W273T/W273K/W273L and the 92730xx ids are this section's.
-- ====================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (9273001, 'W273P', ARRAY['W273P'], '{"id": 1, "name": "ia"}'),
 (9273002, 'W273P', ARRAY['W273P'], '{"id": 2, "name": "ib"}'),
 (9273003, 'W273P', ARRAY['W273P'], '{"id": 3, "name": "x1"}'),
 (9273004, 'W273P', ARRAY['W273P'], '{"id": 4, "name": "x2"}'),
 (9273005, 'W273P', ARRAY['W273P'], '{"id": 5, "name": "iz"}'),
 (9273006, 'W273P', ARRAY['W273P'], '{"id": 6, "name": "y"}'),
 (9273011, 'W273T', ARRAY['W273T'], '{"id": 11, "name": "it"}'),
 (9273012, 'W273T', ARRAY['W273T'], '{"id": 12, "name": "zz"}');
-- a cycle of W273K edges, a chord and a self-loop; W273L edges from W273P
-- nodes to W273T nodes
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 9273100 + g, 9273000 + g, 9273000 + (g % 6) + 1, 'W273K', '{"w": 1}' FROM generate_series(1, 6) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
 (9273107, 9273003, 9273001, 'W273K', '{"w": 1}'),
 (9273108, 9273002, 9273002, 'W273K', '{"w": 1}'),
 (9273111, 9273001, 9273011, 'W273L', '{"w": 1}'),
 (9273112, 9273004, 9273011, 'W273L', '{"w": 1}'),
 (9273113, 9273006, 9273012, 'W273L', '{"w": 1}');
CREATE TEMP TABLE w273_q (o int, q text, params jsonb);
INSERT INTO w273_q VALUES
 (1, 'MATCH (a:W273P)-[r1]-(n2) WHERE n2.name STARTS WITH "i" RETURN count(*) AS n', '{}'),
 (2, 'MATCH (a:W273P)-[r1]-(n2) WHERE n2.name STARTS WITH "i" RETURN a.id AS a, n2.id AS b ORDER BY a, b', '{}'),
 (3, 'MATCH (a:W273P)-[r1]-(n2) WHERE n2.name STARTS WITH "i" UNWIND keys(n2) AS k RETURN count(k) AS n', '{}'),
 (4, 'MATCH (a:W273P {id: 1})--(n1) MATCH (q:W273P {name: n1.name}) RETURN count(*) AS n', '{}'),
 (5, 'MATCH (a:W273P)--({name: "it"}) RETURN count(*) AS n', '{}'),
 (6, 'MATCH (a:W273P {id: $p0})-[:W273K*0..2]-(b) WHERE b.name STARTS WITH $p1 RETURN count(DISTINCT b) AS n', '{"p0": 1, "p1": "i"}'),
 (7, 'MATCH (a:W273P {id: 1})-[:W273K*0..2]-(b) WHERE b.name STARTS WITH "i" RETURN count(DISTINCT b) AS n', '{}');
CREATE TEMP TABLE w273_on AS SELECT q.o, r::text AS r FROM w273_q q, LATERAL pdb_cypher(q.q, q.params) r;
SET plexaridb.optimizer_skip_dst_props = off;
SET plexaridb.optimizer_column_pruning = off;
CREATE TEMP TABLE w273_off AS SELECT q.o, r::text AS r FROM w273_q q, LATERAL pdb_cypher(q.q, q.params) r;
RESET plexaridb.optimizer_skip_dst_props;
RESET plexaridb.optimizer_column_pruning;
SELECT q.o, (SELECT string_agg(r, ' ' ORDER BY r) FROM w273_on a WHERE a.o = q.o) AS w273_rows,
       (SELECT count(*) FROM (SELECT r FROM w273_on a WHERE a.o = q.o EXCEPT ALL SELECT r FROM w273_off b WHERE b.o = q.o) d)
     + (SELECT count(*) FROM (SELECT r FROM w273_off b WHERE b.o = q.o EXCEPT ALL SELECT r FROM w273_on a WHERE a.o = q.o) d) AS w273_differ
  FROM w273_q q ORDER BY q.o;
-- the undirected read's rows by SQL over the edges: each edge once per
-- endpoint that is a person (a self-loop once), its other end named i...
CREATE TEMP TABLE w273_match AS
SELECT e.edge_id
FROM pdb_edges e
JOIN pdb_nodes a ON a.node_id IN (e.from_node, e.to_node) AND a.node_type = 'W273P'
JOIN pdb_nodes n ON n.node_id = CASE WHEN a.node_id = e.from_node THEN e.to_node ELSE e.from_node END
WHERE e.edge_type IN ('W273K', 'W273L') AND n.properties->>'name' LIKE 'i%';
SELECT count(*) AS w273_sql_rows, count(DISTINCT edge_id) AS w273_sql_edges FROM w273_match;
-- the write over the same match sets every matching edge and no other
SELECT r AS w273_write FROM pdb_cypher('MATCH (a:W273P)-[r1]-(n2) WHERE n2.name STARTS WITH "i" SET r1.w = 7 RETURN count(*) AS n') r;
SELECT count(*) FILTER (WHERE properties->>'w' = '7') AS w273_edges_set,
       count(*) FILTER (WHERE properties->>'w' = '7' AND edge_id NOT IN (SELECT edge_id FROM w273_match)) AS w273_edges_extra,
       count(*) FILTER (WHERE properties->>'w' <> '7' AND edge_id IN (SELECT edge_id FROM w273_match)) AS w273_edges_missed
FROM pdb_edges WHERE edge_type IN ('W273K', 'W273L');
DROP TABLE w273_match;
DROP TABLE w273_q, w273_on, w273_off;
DELETE FROM pdb_edges WHERE edge_type IN ('W273K', 'W273L');
DELETE FROM pdb_nodes WHERE node_type IN ('W273P', 'W273T');

-- ====================================================================
-- A matched node read only by identity fetches no properties: the
-- endpoints of a CREATE, id(n), count(n), n IS NULL.  Anything that
-- reads the node itself or its properties keeps them, and so does a node
-- whose labels a statement writes: SET n:L publishes the row's value as
-- n's new one, and every other slot holding n takes it, so the other
-- end of a self-loop must still carry n's properties.
-- ====================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (9459001, 'W459IP', ARRAY['W459IP'], '{"id": 1, "name": "one"}'),
 (9459002, 'W459IP', ARRAY['W459IP'], '{"id": 2, "name": "two"}'),
 (9459003, 'W459IP', ARRAY['W459IP'], '{"id": 3, "name": "three"}'),
 (9459004, 'W459IP', ARRAY['W459IP'], '{"id": 4, "name": "four"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
 (9459101, 9459001, 9459001, 'W459IR', '{}');
-- which scans fetch no properties (the explain marks them)
CREATE TEMP TABLE w459_x (o int, q text, scan text);
INSERT INTO w459_x VALUES
 (1, 'MATCH (a:W459IP {id: 1}), (b:W459IP {id: 2}) CREATE (a)-[:W459IC]->(b)', 'a'),
 (2, 'MATCH (a:W459IP {id: 1}), (b:W459IP {id: 2}) CREATE (a)-[:W459IC]->(b)', 'b'),
 (3, 'MATCH (a:W459IP {id: 1}), (b:W459IP {id: 2}) CREATE (a)-[:W459IC]->(b) RETURN a.name, b', 'a'),
 (4, 'MATCH (a:W459IP {id: 1}), (b:W459IP {id: 2}) CREATE (a)-[:W459IC]->(b) RETURN a.name, b', 'b'),
 (5, 'MATCH (a:W459IP {id: 1}) RETURN id(a)', 'a'),
 (6, 'MATCH (a:W459IP) RETURN count(a)', 'a'),
 (7, 'MATCH (a:W459IP {id: 1}) WITH a AS z RETURN z.name', 'a'),
 (8, 'MATCH (a:W459IP {id: 1}) SET a:W459IX RETURN id(a)', 'a'),
 (9, 'MATCH (a:W459IP {id: 1}), (b:W459IP {id: 2}) CREATE (a)-[:W459IC]->(b) SET a.copy = b.name', 'b');
SELECT x.o, x.scan,
       bool_or(l ~ ('ScanNodes\(' || x.scan || ':.*\[skip-props\]')) AS w459_skip_props
  FROM w459_x x, LATERAL regexp_split_to_table(pdb_cypher_explain(x.q), E'\n') l
 GROUP BY x.o, x.scan ORDER BY x.o;
DROP TABLE w459_x;
-- the same answers with the pruning off: reads, then writes run once each
-- way (each write's second run meets the first's result, and agrees)
CREATE TEMP TABLE w459_q (o int, q text);
INSERT INTO w459_q VALUES
 (1, 'MATCH (a:W459IP) RETURN count(a) AS n'),
 (2, 'MATCH (a:W459IP {id: 1}) RETURN id(a) = 9459001 AS same'),
 (3, 'MATCH (a:W459IP), (b:W459IP) WHERE id(a) < id(b) RETURN count(*) AS n'),
 (4, 'MATCH (a:W459IP {id: 1}), (b:W459IP {id: 2}) RETURN a.name AS a, b'),
 (5, 'MATCH (a:W459IP {id: 1}) WITH a AS z RETURN z.name AS name'),
 (6, 'OPTIONAL MATCH (a:W459IP {id: 99}) RETURN a IS NULL AS missing'),
 (7, 'MATCH (a:W459IP {id: 1}), (b:W459IP {id: 2}) CREATE (a)-[:W459IC]->(b)'),
 (8, 'MATCH (a:W459IP {id: 3}), (b:W459IP {id: 4}) CREATE (a)-[:W459IC]->(b) SET a.copy = b.name RETURN a.copy AS c, id(b) = 9459004 AS b'),
 (9, 'MATCH (a:W459IP {id: 1})-[:W459IR]->(b) SET b:W459IX RETURN a.name AS name, a'),
 (10, 'MATCH (a:W459IP {id: 2}), (b:W459IP {id: 2}) SET a:W459IX RETURN b.name AS name, b'),
 (11, 'MATCH (a:W459IP {id: 1})-[:W459IR]->(b) REMOVE b:W459IX RETURN a.name AS name, a');
CREATE TEMP TABLE w459_on (o int, r text);
CREATE TEMP TABLE w459_off (o int, r text);
DO $$
DECLARE q record;
BEGIN
    FOR q IN SELECT * FROM w459_q ORDER BY o LOOP
        INSERT INTO w459_on SELECT q.o, r::text FROM pdb_cypher(q.q) r;
        SET LOCAL plexaridb.optimizer_skip_dst_props = off;
        SET LOCAL plexaridb.optimizer_column_pruning = off;
        INSERT INTO w459_off SELECT q.o, r::text FROM pdb_cypher(q.q) r;
        RESET plexaridb.optimizer_skip_dst_props;
        RESET plexaridb.optimizer_column_pruning;
    END LOOP;
END $$;
SELECT q.o, (SELECT string_agg(r, ' ' ORDER BY r) FROM w459_on a WHERE a.o = q.o) AS w459_rows,
       (SELECT count(*) FROM (SELECT r FROM w459_on a WHERE a.o = q.o EXCEPT ALL SELECT r FROM w459_off b WHERE b.o = q.o) d)
     + (SELECT count(*) FROM (SELECT r FROM w459_off b WHERE b.o = q.o EXCEPT ALL SELECT r FROM w459_on a WHERE a.o = q.o) d) AS w459_differ
  FROM w459_q q ORDER BY q.o;
-- the relationships made, and every node's properties as they were,
-- with the copy key that a SET wrote shown in its own column
SELECT f.properties->>'id' AS w459_from, t.properties->>'id' AS w459_to, count(*) AS w459_made
  FROM pdb_edges e JOIN pdb_nodes f ON f.node_id = e.from_node JOIN pdb_nodes t ON t.node_id = e.to_node
 WHERE e.edge_type = 'W459IC' GROUP BY 1, 2 ORDER BY 1, 2;
SELECT node_id, properties - 'copy' AS w459_props, properties->>'copy' AS w459_copy
  FROM pdb_nodes WHERE node_type = 'W459IP' ORDER BY node_id;
DROP TABLE w459_q, w459_on, w459_off;
DELETE FROM pdb_edges WHERE edge_type IN ('W459IR', 'W459IC');
DELETE FROM pdb_nodes WHERE node_type = 'W459IP';

-- Cleanup
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- A self-loop pattern with a LIMIT, served by the fused scan and hop: the
-- relationships that are not loops come first, and the limit must count
-- loops only.  The row path (the fusion off) gives the reference answer.
BEGIN;
SELECT pdb_cypher('UNWIND range(1, 6) AS i CREATE (:W672 {id: i})') IS NOT NULL AS w672_nodes;
SELECT pdb_cypher('MATCH (a:W672), (b:W672) WHERE a.id < b.id CREATE (a)-[:W672K]->(b)') IS NOT NULL AS w672_edges;
SELECT pdb_cypher('MATCH (a:W672) WHERE a.id >= 4 CREATE (a)-[:W672K]->(a)') IS NOT NULL AS w672_loops;
SELECT count(*) AS w672_fused_rows,
       bool_and((r->>'id')::int >= 4) AS w672_fused_all_loops
FROM pdb_cypher('MATCH (a:W672)-[r:W672K]->(a) RETURN a.id AS id LIMIT 2') AS t(r);
SET LOCAL plexaridb.scan_expand_fusion = off;
SELECT count(*) AS w672_row_path_rows
FROM pdb_cypher('MATCH (a:W672)-[r:W672K]->(a) RETURN a.id AS id LIMIT 2') AS t(r);
ROLLBACK;

-- A fused scan and hop that carries a LIMIT is planned with just-in-time
-- compilation off (compiling a statement built to stop early costs more
-- than running it), and the session's own setting is back afterwards:
-- with compilation forced for every statement the rows are the row
-- path's, and the setting reads as the session left it.
BEGIN;
SELECT pdb_cypher('UNWIND range(1, 6) AS i CREATE (:W682 {id: i})') IS NOT NULL AS w682_nodes;
SELECT pdb_cypher('MATCH (a:W682), (b:W682) WHERE a.id < b.id CREATE (a)-[:W682K]->(b)') IS NOT NULL AS w682_edges;
SET LOCAL jit = on;
SET LOCAL jit_above_cost = 0;
SELECT count(*) AS w682_fused_rows
FROM pdb_cypher('MATCH (a:W682)-[:W682K]->(b:W682) RETURN b.id AS id LIMIT 4') AS t(r);
SELECT current_setting('jit') AS w682_jit_after_limited;
SELECT count(*) AS w682_fused_unlimited_rows
FROM pdb_cypher('MATCH (a:W682)-[:W682K]->(b:W682) RETURN b.id AS id') AS t(r);
-- The setting comes back when the limited statement raises, too.  A scope
-- predicate that divides by zero is composed into the fused statement, so
-- the error is raised inside it; the block catches it and reads the
-- setting in the same transaction.
SAVEPOINT w682_raise;
SET LOCAL plexaridb.acl_node_predicate = '(1 / (node_id - node_id)) > 0';
DO $$
BEGIN
    PERFORM count(*) FROM pdb_cypher('MATCH (a:W682)-[:W682K]->(b:W682) RETURN b.id AS id LIMIT 4');
    RAISE NOTICE 'w682: the limited statement did not raise';
EXCEPTION WHEN division_by_zero THEN
    RAISE NOTICE 'w682: raised; jit reads %', current_setting('jit');
END $$;
ROLLBACK TO SAVEPOINT w682_raise;
SELECT current_setting('jit') AS w682_jit_after_error;
SET LOCAL plexaridb.scan_expand_fusion = off;
SELECT count(*) AS w682_row_path_rows
FROM pdb_cypher('MATCH (a:W682)-[:W682K]->(b:W682) RETURN b.id AS id LIMIT 4') AS t(r);
ROLLBACK;
