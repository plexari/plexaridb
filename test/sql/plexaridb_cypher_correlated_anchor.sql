-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Anchors on bound variables: a scan whose inline properties or WHERE
-- reference a variable bound before its MATCH (UNWIND, WITH, an earlier
-- clause) is planned as a CORRELATED nested loop -- the scan re-runs per
-- input row with the row's value in its SQL -- instead of an independent
-- CartesianProduct over the whole label with a Filter above.
--
-- Every shape runs with the rewrite on and off (the setting
-- plexaridb.plan_correlated_anchor) and the two row sets are compared
-- with EXCEPT ALL; the explain marker "[correlated]" shows the rewrite
-- applied.
-- ============================================================================
CREATE EXTENSION IF NOT EXISTS plexaridb;
SET search_path = plexaridb, public;
DELETE FROM pdb_edges WHERE edge_type = 'V86K';
DELETE FROM pdb_nodes WHERE node_type IN ('V86P','V86Q');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 860000+g, 'V86P', ARRAY['V86P'],
       jsonb_build_object('id', 860000+g, 'name', 'p' || g, 'grp', g % 3)
FROM generate_series(1,6) g;
-- A node whose property id equals another node's, so {id: 860002} (the
-- property, never the node id) matches both.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (860101,'V86Q',ARRAY['V86Q'],'{"id":860002,"name":"q"}'),
 (860102,'V86Q',ARRAY['V86Q'],'{"id":860999,"name":"q2"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (865001, 860001, 860002, 'V86K'), (865002, 860001, 860003, 'V86K'),
 (865003, 860002, 860003, 'V86K'), (865004, 860003, 860004, 'V86K'),
 (865005, 860004, 860005, 'V86K');

-- The helper returns a query's rows as text, for the comparison.
CREATE OR REPLACE FUNCTION v86_rows(q text) RETURNS SETOF text
LANGUAGE sql AS $$ SELECT r::text FROM pdb_cypher(q) r $$;

-- ---------------------------------------------------------------------------
-- 1. The plan: an inline anchor driven by UNWIND is a correlated lookup
-- ---------------------------------------------------------------------------
SELECT position('[correlated]' IN pdb_cypher_explain(
  'UNWIND [860001, 860003] AS pid MATCH (p:V86P {id: pid})-[:V86K]-(f) RETURN pid, count(f) AS n')) > 0
  AS unwind_inline_correlated;
-- The WHERE form correlates too: the planner attaches the predicate with
-- a bound right-hand side to the scan, which marks the scan correlated
-- (correlated_nl) and lets the emitted SQL take the value from each input
-- row (the bound-value WHERE section at the end of this file checks the
-- rows).
SELECT position('[correlated]' IN pdb_cypher_explain(
  'UNWIND [860001, 860003] AS pid MATCH (p:V86P) WHERE p.id = pid RETURN p.name AS n')) > 0
  AS where_form_correlated;
-- A WITH alias of an expression (never a node binding) still correlates.
SELECT position('[correlated]' IN pdb_cypher_explain(
  'MATCH (a:V86P {id: 860001})-[:V86K]-(f) WITH f.id AS fid MATCH (p:V86P {id: fid}) RETURN p.name AS n')) > 0
  AS with_alias_correlated;
-- A scan with no reference to the input stays an independent cartesian
SELECT position('[correlated]' IN pdb_cypher_explain(
  'UNWIND [1, 2] AS x MATCH (p:V86P {id: 860001}) RETURN x, p.name AS n')) > 0
  AS independent_still_independent;
SET plexaridb.plan_correlated_anchor = off;
SELECT position('[correlated]' IN pdb_cypher_explain(
  'UNWIND [860001, 860003] AS pid MATCH (p:V86P {id: pid})-[:V86K]-(f) RETURN pid, count(f) AS n')) > 0
  AS off_not_correlated;
SET plexaridb.plan_correlated_anchor = on;

-- ---------------------------------------------------------------------------
-- 2. The same row sets with the rewrite on and off
-- ---------------------------------------------------------------------------
-- Regular tables (not TEMP), because the off pass runs in a fresh session.
CREATE TABLE v86_shapes (nm text, q text);
INSERT INTO v86_shapes VALUES
 ('unwind inline + hop count',
  'UNWIND [860001, 860003, 860003, 869999, null] AS pid MATCH (p:V86P {id: pid})-[:V86K]-(f) RETURN pid, count(f) AS n ORDER BY pid'),
 ('unwind inline, two nodes hold the id',
  'UNWIND [860002] AS pid MATCH (p {id: pid}) RETURN id(p) AS nid, p.name AS name ORDER BY nid'),
 ('with-driven inline',
  'MATCH (a:V86P {id: 860001})-[:V86K]-(f) WITH f.id AS fid MATCH (p:V86P {id: fid}) RETURN p.name AS name ORDER BY name'),
 ('where form',
  'UNWIND [860001, 860004] AS pid MATCH (p:V86P) WHERE p.id = pid RETURN p.name AS name ORDER BY name'),
 ('property map from a bound node',
  'MATCH (a:V86P {id: 860001}) MATCH (b:V86P {grp: a.grp}) RETURN b.name AS name ORDER BY name'),
 ('optional match keeps the null row',
  'UNWIND [860001, 869999] AS pid OPTIONAL MATCH (p:V86P {id: pid}) RETURN pid, p.name AS name ORDER BY pid'),
 ('optional match, entity plus scalar input',
  'MATCH (a:V86P {id: 860001}) UNWIND [860002, 869999] AS pid OPTIONAL MATCH (b:V86P {id: pid}) RETURN a.name AS a, pid, b.name AS b ORDER BY pid'),
 ('var-length hop after the anchor',
  'UNWIND [860001, 860005] AS pid MATCH (p:V86P {id: pid})-[:V86K*1..2]-(f) RETURN pid, count(DISTINCT f) AS n ORDER BY pid'),
 ('two keys, one bound one literal',
  'UNWIND [0, 1, 2] AS g MATCH (p:V86P {grp: g, name: ''p3''}) RETURN g, p.id AS id ORDER BY g'),
 ('anonymous anchor with a bound reference',
  'UNWIND [860001, 860002] AS pid MATCH ({id: pid})-[:V86K]->(f) RETURN pid, f.id AS fid ORDER BY pid, fid'),
 ('foreach body unchanged',
  'UNWIND [860001] AS pid MATCH (p:V86P {id: pid}) FOREACH (x IN [1] | SET p.touched = x) RETURN p.name AS name'),
 ('multi-source dedup proof (no correlation)',
  'MATCH (x:V86Q) MATCH (p:V86P {id: 860001})-[:V86K*1..2]-(f) RETURN x.name AS x, count(DISTINCT f) AS n'),
 ('distinct projection with a distinguishing var',
  'UNWIND [860001, 860005] AS pid MATCH (p:V86P {id: pid})-[:V86K*1..2]-(f) RETURN DISTINCT pid, f.id AS fid ORDER BY pid, fid');

CREATE TABLE v86_on AS SELECT nm, v86_rows(q) AS r FROM v86_shapes;
-- Settings that change the plan are part of the plan cache key; the fresh
-- session guards the comparison as well.
\connect contrib_regression
SET search_path = plexaridb, public;
SET plexaridb.plan_correlated_anchor = off;
CREATE TABLE v86_off AS SELECT nm, v86_rows(q) AS r FROM v86_shapes;
SET plexaridb.plan_correlated_anchor = on;
SET plexaridb.plan_correlated_anchor = on;
-- Every row must be the same on and off.  The anonymous anchor's map reads
-- the input row in both modes: the correlated plan resolves it from the
-- row, and without the rewrite the anchor is named for the planning and
-- its map peeled onto the WHERE as a named anchor's is (3 rows, matching
-- the named spelling).  The rows for the deduplication across sources and
-- for the distinct projection check that deduplication in both modes.
SELECT s.nm,
       (SELECT count(*) FROM v86_on o WHERE o.nm = s.nm) AS rows_on,
       (SELECT count(*) FROM v86_off f WHERE f.nm = s.nm) AS rows_off,
       (SELECT count(*) FROM (SELECT r FROM v86_on o WHERE o.nm = s.nm EXCEPT ALL SELECT r FROM v86_off f WHERE f.nm = s.nm) d) AS only_on,
       (SELECT count(*) FROM (SELECT r FROM v86_off f WHERE f.nm = s.nm EXCEPT ALL SELECT r FROM v86_on o WHERE o.nm = s.nm) d) AS only_off
FROM v86_shapes s ORDER BY s.nm COLLATE "C";
-- The values themselves, for the reader.
SELECT r FROM v86_on WHERE nm = 'unwind inline + hop count' ORDER BY r COLLATE "C";
SELECT r FROM v86_on WHERE nm = 'unwind inline, two nodes hold the id' ORDER BY r COLLATE "C";
SELECT r FROM v86_on WHERE nm = 'optional match keeps the null row' ORDER BY r COLLATE "C";
SELECT r FROM v86_on WHERE nm = 'optional match, entity plus scalar input' ORDER BY r COLLATE "C";
SELECT r FROM v86_on WHERE nm = 'where form' ORDER BY r COLLATE "C";
SELECT r FROM v86_on WHERE nm = 'property map from a bound node' ORDER BY r COLLATE "C";
SELECT r FROM v86_on WHERE nm = 'anonymous anchor with a bound reference' ORDER BY r COLLATE "C";

-- Clean up this section's rows, edges before nodes.
DROP TABLE v86_shapes, v86_on, v86_off;
DROP FUNCTION v86_rows(text);
DELETE FROM pdb_edges WHERE edge_type = 'V86K';
DELETE FROM pdb_nodes WHERE node_type IN ('V86P','V86Q');

-- ============================================================================
-- WHERE with a bound value pushed into the scan.  On a correlated
-- scan, WHERE p.k = <bound var>, p.k IN <bound list>, and
-- id(p) = <bound var> put each input row's value into the scan's
-- SQL, as the literal spellings do; anything that cannot be resolved
-- (a null or unbound variable, a non-scalar, the scan's own variable)
-- stays in the Filter above the scan.  plexaridb.scan_bound_where acts at
-- execution (the SQL is rebuilt per execution; the plan is the same on and
-- off), so
-- switching it within one session gives a sound comparison, unlike the
-- planner settings above, which need a fresh session.
-- ============================================================================
DELETE FROM pdb_nodes WHERE node_type = 'W90T';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (997001,'W90T',ARRAY['W90T'],'{"id":11,"nm":"ann","k":5}'),
 (997002,'W90T',ARRAY['W90T'],'{"id":12,"nm":"bob","k":7}'),
 (997003,'W90T',ARRAY['W90T'],'{"id":13,"nm":"cat"}');
CREATE TEMP TABLE w90 (nm text, mode text, r jsonb);
CREATE TEMP TABLE w90_shapes (nm text, q text);
-- The shapes live in a table so that shapes returning no rows still appear
-- in the comparison: an empty result must be empty on both sides.
INSERT INTO w90_shapes VALUES
    ('eq_num',  'UNWIND [5,7,99] AS kv MATCH (p:W90T) WHERE p.k = kv RETURN kv, p.nm AS nm'),
    ('eq_str',  'UNWIND ["ann","cat","zz"] AS nv MATCH (p:W90T) WHERE p.nm = nv RETURN p.id AS pid'),
    -- A string value against a numeric property matches nothing.
    ('eq_type_mismatch', 'UNWIND ["five"] AS sv MATCH (p:W90T) WHERE p.k = sv RETURN p.nm AS nm'),
    ('in_list', 'WITH [5,7] AS ks MATCH (p:W90T) WHERE p.k IN ks RETURN p.nm AS nm'),
    ('in_empty','WITH [] AS ks MATCH (p:W90T) WHERE p.k IN ks RETURN p.nm AS nm'),
    -- Null elements can only turn a non-match into null: the same rows.
    ('in_mixed','WITH [5,"ann",null] AS ks MATCH (p:W90T) WHERE p.k IN ks RETURN p.nm AS nm'),
    ('id_fn',   'UNWIND [997001,997003] AS nid MATCH (p:W90T) WHERE id(p) = nid RETURN p.nm AS nm'),
    -- WHERE p.id compares the property named id, as the inline map {id: N}
    -- does: 11 matches ann's property, and the node id 997001 nothing.
    ('prop_id_pin', 'UNWIND [11,997001] AS iv MATCH (p:W90T) WHERE p.id = iv RETURN iv, p.nm AS nm'),
    ('null_var','WITH null AS kv MATCH (p:W90T) WHERE p.k = kv RETURN p.nm AS nm'),
    -- A right-hand side naming the scan's own variable never resolves (a
    -- node is not a scalar); the Filter answers in both modes.
    ('self_rhs','MATCH (p:W90T) WHERE p.nm = p RETURN p.nm AS nm');
DO $D$
DECLARE nm text; q text; m text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM w90_shapes s ORDER BY s.nm
  LOOP
    FOREACH m IN ARRAY ARRAY['on','off'] LOOP
      IF m = 'on' THEN SET plexaridb.scan_bound_where = on;
      ELSE SET plexaridb.scan_bound_where = off; END IF;
      INSERT INTO w90 SELECT nm, m, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.scan_bound_where = on;
SELECT nm,
       (SELECT count(*) FROM w90 o WHERE o.nm = x.nm AND mode = 'on') AS n_on,
       (SELECT count(*) FROM w90 f WHERE f.nm = x.nm AND mode = 'off') AS n_off,
       (SELECT count(*) FROM (SELECT r FROM w90 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r FROM w90 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on,
       (SELECT count(*) FROM (SELECT r FROM w90 f WHERE f.nm = x.nm AND mode = 'off' EXCEPT ALL SELECT r FROM w90 o WHERE o.nm = x.nm AND mode = 'on') d) AS only_off
FROM w90_shapes x ORDER BY nm;
-- The values, for the reader.
SELECT r FROM w90 WHERE nm = 'eq_num' AND mode = 'on' ORDER BY r::text;
SELECT r FROM w90 WHERE nm = 'id_fn' AND mode = 'on' ORDER BY r::text;
SELECT r FROM w90 WHERE nm = 'prop_id_pin' AND mode = 'on' ORDER BY r::text;
-- The bound-WHERE spelling correlates, as the inline-properties spelling
-- does.
SELECT position('[correlated]' IN pdb_cypher_explain(
  'UNWIND [997001] AS nid MATCH (p:W90T) WHERE id(p) = nid RETURN p.nm AS n')) > 0
  AS w90_id_where_correlated;
-- Clean up this section's rows.
DROP TABLE w90, w90_shapes;
DELETE FROM pdb_nodes WHERE node_type = 'W90T';

-- ---------------------------------------------------------------------------
-- A key that is an expression of the input row's values (a call, an
-- operator) is the correlated lookup a bare reference is, and so is a WHERE
-- equality on one: `{id: toInteger(r.a)}` and `WHERE p.id = r.a` (the
-- import idioms).  The plan: those correlate; a key with rand(), or one
-- naming the MATCH's own node, does not; neither does any shape with the
-- setting off (plexaridb.plan_correlated_expressions).  The rows: each
-- shape runs with the setting on and off (a fresh session each), in both
-- spellings, over each kind of value a key holds -- a number by value (9 is
-- 9.0), a
-- string by bytes ('9' is not 9), a list and a map whole, a boolean, null
-- matching nothing -- and the row sets agree.  A reserved key (`p._id`)
-- reads a system field in the WHERE, which a pattern map refuses: it stays.
-- ---------------------------------------------------------------------------
DELETE FROM pdb_edges WHERE edge_type = 'W459XR';
DELETE FROM pdb_nodes WHERE node_type = 'W459X';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (946201,'W459X',ARRAY['W459X'],'{"id": 946201, "k": 9}'),
 (946202,'W459X',ARRAY['W459X'],'{"id": 946202, "k": 9.0}'),
 (946203,'W459X',ARRAY['W459X'],'{"id": 946203, "k": "9"}'),
 (946204,'W459X',ARRAY['W459X'],'{"id": 946204, "k": [1, 2]}'),
 (946205,'W459X',ARRAY['W459X'],'{"id": 946205, "k": [1, 2, 3]}'),
 (946206,'W459X',ARRAY['W459X'],'{"id": 946206, "k": {"a": 1}}'),
 (946207,'W459X',ARRAY['W459X'],'{"id": 946207, "k": {"a": 1, "b": 2}}'),
 (946208,'W459X',ARRAY['W459X'],'{"id": 946208, "k": true}'),
 (946209,'W459X',ARRAY['W459X'],'{"id": 946209, "k": null}'),
 (946210,'W459X',ARRAY['W459X'],'{"id": 946210}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (946251, 946201, 946203, 'W459XR'), (946252, 946201, 946204, 'W459XR');
SELECT position('[correlated]' IN pdb_cypher_explain(
  'UNWIND [{a: ''946201''}] AS r MATCH (p:W459X {id: toInteger(r.a)}) RETURN p.k AS k')) > 0
  AS w459x_call_correlated,
       position('[correlated]' IN pdb_cypher_explain(
  'UNWIND [{a: 946201}] AS r MATCH (p:W459X) WHERE p.id = r.a RETURN p.k AS k')) > 0
  AS w459x_where_correlated,
       position('[correlated]' IN pdb_cypher_explain(
  'UNWIND [{a: 946201}] AS r MATCH (p:W459X) WHERE r.a = p.id RETURN p.k AS k')) > 0
  AS w459x_reversed_correlated,
       position('[correlated]' IN pdb_cypher_explain(
  'UNWIND [{a: 946201}] AS r MATCH (p:W459X {id: r.a + toInteger(rand() * 0)}) RETURN p.k AS k')) > 0
  AS w459x_rand_correlated,
       position('[correlated]' IN pdb_cypher_explain(
  'UNWIND [0] AS x MATCH (p:W459X) WHERE p.id = p.k + x RETURN p.k AS k')) > 0
  AS w459x_own_node_correlated;
SET plexaridb.plan_correlated_expressions = off;
SELECT position('[correlated]' IN pdb_cypher_explain(
  'UNWIND [{a: ''946201''}] AS r MATCH (p:W459X {id: toInteger(r.a)}) RETURN p.k AS k')) > 0
  AS w459x_off_call_correlated,
       position('[correlated]' IN pdb_cypher_explain(
  'UNWIND [{a: 946201}] AS r MATCH (p:W459X) WHERE p.id = r.a RETURN p.k AS k')) > 0
  AS w459x_off_where_correlated;
RESET plexaridb.plan_correlated_expressions;

CREATE OR REPLACE FUNCTION w459x_rows(q text) RETURNS SETOF text
LANGUAGE sql AS $$ SELECT r::text FROM pdb_cypher(q) r $$;
CREATE TABLE w459x_shapes (nm text, q text);
INSERT INTO w459x_shapes VALUES
 ('number map',     'UNWIND [{v: 4}] AS r MATCH (p:W459X {k: r.v + 5}) RETURN p.id AS id'),
 ('number where',   'UNWIND [{v: 4}] AS r MATCH (p:W459X) WHERE p.k = r.v + 5 RETURN p.id AS id'),
 ('float map',      'UNWIND [{v: 4}] AS r MATCH (p:W459X {k: toFloat(r.v) + 5.0}) RETURN p.id AS id'),
 ('float where',    'UNWIND [{v: 4}] AS r MATCH (p:W459X) WHERE p.k = toFloat(r.v) + 5.0 RETURN p.id AS id'),
 ('string map',     'UNWIND [{v: 4}] AS r MATCH (p:W459X {k: toString(r.v + 5)}) RETURN p.id AS id'),
 ('string where',   'UNWIND [{v: 4}] AS r MATCH (p:W459X) WHERE p.k = toString(r.v + 5) RETURN p.id AS id'),
 ('toInteger map',  'UNWIND [{s: ''9''}] AS r MATCH (p:W459X {k: toInteger(r.s)}) RETURN p.id AS id'),
 ('toInteger where','UNWIND [{s: ''9''}] AS r MATCH (p:W459X) WHERE p.k = toInteger(r.s) RETURN p.id AS id'),
 ('list map',       'UNWIND [{l: [1]}] AS r MATCH (p:W459X {k: r.l + [2]}) RETURN p.id AS id'),
 ('list where',     'UNWIND [{l: [1]}] AS r MATCH (p:W459X) WHERE p.k = r.l + [2] RETURN p.id AS id'),
 ('map map',        'UNWIND [{m: {a: 1}}] AS r MATCH (p:W459X {k: r.m}) RETURN p.id AS id'),
 ('map where',      'UNWIND [{m: {a: 1}}] AS r MATCH (p:W459X) WHERE p.k = r.m RETURN p.id AS id'),
 ('boolean map',    'UNWIND [{b: false}] AS r MATCH (p:W459X {k: NOT r.b}) RETURN p.id AS id'),
 ('boolean where',  'UNWIND [{b: false}] AS r MATCH (p:W459X) WHERE p.k = (NOT r.b) RETURN p.id AS id'),
 ('null map',       'UNWIND [{v: 1}] AS r MATCH (p:W459X {k: toInteger(r.missing)}) RETURN p.id AS id'),
 ('null where',     'UNWIND [{v: 1}] AS r MATCH (p:W459X) WHERE p.k = toInteger(r.missing) RETURN p.id AS id'),
 ('coalesce map',   'UNWIND [{v: null}] AS r MATCH (p:W459X {k: coalesce(r.v, 9)}) RETURN p.id AS id'),
 ('coalesce where', 'UNWIND [{v: null}] AS r MATCH (p:W459X) WHERE p.k = coalesce(r.v, 9) RETURN p.id AS id'),
 ('subscript map',  'UNWIND [{ids: [946205, 946206]}] AS r MATCH (p:W459X {id: r.ids[1]}) RETURN p.id AS id'),
 ('two nodes, two keys',
  'UNWIND [{a: 946201, b: 946203}, {a: 946204, b: 946299}] AS r MATCH (a:W459X), (b:W459X) WHERE a.id = r.a AND b.id = r.b RETURN a.id AS a, b.id AS b'),
 ('one moved, one kept',
  'UNWIND [{a: 946201}, {a: 946203}] AS r MATCH (p:W459X) WHERE p.id = r.a AND p.k = 9 RETURN p.id AS id'),
 ('key already in the map',
  'UNWIND [{a: 946202}, {a: 946201}] AS r MATCH (p:W459X {id: 946201}) WHERE p.id = r.a RETURN p.id AS id'),
 ('reversed',       'UNWIND [{a: 946208}] AS r MATCH (p:W459X) WHERE r.a = p.id RETURN p.k AS k'),
 ('reserved key',   'UNWIND [{a: 946201}, {a: 946299}] AS r MATCH (p:W459X) WHERE p._id = r.a RETURN p.id AS id'),
 ('optional where', 'UNWIND [{a: 946201}, {a: 946299}] AS r OPTIONAL MATCH (p:W459X) WHERE p.id = r.a RETURN r.a AS a, p.id AS id'),
 ('hop after a call',
  'UNWIND [{a: ''946201''}, {a: ''946204''}] AS r MATCH (p:W459X {id: toInteger(r.a)})-[:W459XR]->(f) RETURN p.id AS p, f.id AS f'),
 ('repeated and missing keys',
  'UNWIND [{a: ''946201''}, {a: ''946201''}, {a: ''x''}, {a: ''946299''}] AS r MATCH (p:W459X {id: toInteger(r.a)}) RETURN p.id AS id');
CREATE TABLE w459x_on AS SELECT nm, w459x_rows(q) AS r FROM w459x_shapes;
\connect contrib_regression
SET search_path = plexaridb, public;
SET plexaridb.plan_correlated_expressions = off;
CREATE TABLE w459x_off AS SELECT nm, w459x_rows(q) AS r FROM w459x_shapes;
RESET plexaridb.plan_correlated_expressions;
SELECT s.nm,
       (SELECT count(*) FROM w459x_on o WHERE o.nm = s.nm) AS rows_on,
       (SELECT count(*) FROM (SELECT r FROM w459x_on o WHERE o.nm = s.nm EXCEPT ALL SELECT r FROM w459x_off f WHERE f.nm = s.nm) d) AS only_on,
       (SELECT count(*) FROM (SELECT r FROM w459x_off f WHERE f.nm = s.nm EXCEPT ALL SELECT r FROM w459x_on o WHERE o.nm = s.nm) d) AS only_off,
       (SELECT string_agg(r, ' ' ORDER BY r) FROM w459x_on o WHERE o.nm = s.nm) AS rows
  FROM w459x_shapes s ORDER BY s.nm;
-- Clean up this section's rows.
DROP TABLE w459x_shapes, w459x_on, w459x_off;
DROP FUNCTION w459x_rows(text);
DELETE FROM pdb_edges WHERE edge_type = 'W459XR';
DELETE FROM pdb_nodes WHERE node_type = 'W459X';
