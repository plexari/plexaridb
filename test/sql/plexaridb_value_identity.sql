-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0
-- ============================================================================
-- A value keeps its JSON type in every comparison and every key.
--
-- `properties->>'k'` is a property's text: the number 9 and the string '9'
-- both read '9'.  In Cypher '9' = 9 is false, and a string and a number
-- are different grouping and DISTINCT keys (9 and 9.0 are one).  Each
-- shape below is checked against SQL over the stored JSON, at the
-- defaults and with the switches that route it elsewhere:
--   - equality, inequality and range, in WHERE and as inline properties;
--   - grouped counts through the row aggregator and the aggregate
--     pushdown (whose translated filter is reached with four switches
--     off);
--   - count(DISTINCT) and collect(DISTINCT);
--   - n.k IN pdb_sql(...), which compares typed values;
--   - RETURN / WITH DISTINCT and UNION, against the same equivalence;
--   - two keys longer than a fixed buffer that agree in their first 600
--     bytes.
--
-- Fixture (label V82P, ids 982xxx): k is the number id % 10 for persons
-- 1..40; 41 "9", 42 "3", 43 null, 44 "", 45 no k, 46 and 47 strings of
-- 600 x's then 'a' or 'b', 48 9.0, 49 true, 50 [9].  Each person knows
-- the next two (mod 50), 41 also knows 33; k is a registered hot property.
-- ============================================================================
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET client_min_messages = warning;
SELECT pdb_store_register_hot_property('k', 'V82P');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 982000 + g, 'V82P', ARRAY['V82P'], jsonb_build_object('id', g, 'k', g % 10)
FROM generate_series(1, 40) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (982041, 'V82P', ARRAY['V82P'], '{"id": 41, "k": "9"}'),
  (982042, 'V82P', ARRAY['V82P'], '{"id": 42, "k": "3"}'),
  (982043, 'V82P', ARRAY['V82P'], '{"id": 43, "k": null}'),
  (982044, 'V82P', ARRAY['V82P'], '{"id": 44, "k": ""}'),
  (982045, 'V82P', ARRAY['V82P'], '{"id": 45}'),
  (982046, 'V82P', ARRAY['V82P'], jsonb_build_object('id', 46, 'k', repeat('x', 600) || 'a')),
  (982047, 'V82P', ARRAY['V82P'], jsonb_build_object('id', 47, 'k', repeat('x', 600) || 'b')),
  (982048, 'V82P', ARRAY['V82P'], '{"id": 48, "k": 9.0}'),
  (982049, 'V82P', ARRAY['V82P'], '{"id": 49, "k": true}'),
  (982050, 'V82P', ARRAY['V82P'], '{"id": 50, "k": [9]}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 983000 + g * 2 + d, 982000 + g, 982000 + ((g + d) % 50) + 1, 'V82K'
FROM generate_series(1, 50) g, generate_series(0, 1) d;
-- Person 41 also knows 33 (k 3), so walks from 38 reach both 3 and "3".
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
  (983200, 982041, 982033, 'V82K');
SELECT public.test_store_build() IS NOT NULL AS v82_built;
SET client_min_messages = notice;

-- A value's identity as text: its type, and a number without trailing
-- zeros (9 and 9.0 are one value).  Null for a null or missing value.
CREATE FUNCTION pg_temp.v82_id(v jsonb) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN v IS NULL OR jsonb_typeof(v) = 'null' THEN NULL
              WHEN jsonb_typeof(v) = 'number' THEN 'n:' || trim_scale(v::text::numeric)::text
              ELSE jsonb_typeof(v) || ':' || v::text END $$;
-- v82_p holds each person's id and k as stored.
CREATE TEMP TABLE v82_p AS
SELECT (properties->>'id')::int AS id, properties->'k' AS k
FROM pdb_nodes WHERE node_type = 'V82P';

-- Each case holds a shape name, its Cypher, and the expected answer computed
-- in SQL.
CREATE TEMP TABLE v82_case (shape text, cy text, want text);
INSERT INTO v82_case VALUES
  ('eq string',     $$MATCH (a:V82P) WHERE a.k = '9' RETURN a.id AS v$$,
   (SELECT string_agg(id::text, ',' ORDER BY id) FROM v82_p WHERE k = '"9"')),
  ('eq number',     $$MATCH (a:V82P) WHERE a.k = 9 RETURN a.id AS v$$,
   (SELECT string_agg(id::text, ',' ORDER BY id) FROM v82_p WHERE k = '9')),
  ('eq empty',      $$MATCH (a:V82P) WHERE a.k = '' RETURN a.id AS v$$,
   (SELECT string_agg(id::text, ',' ORDER BY id) FROM v82_p WHERE k = '""')),
  ('inline string', $$MATCH (a:V82P {k: '3'}) RETURN a.id AS v$$,
   (SELECT string_agg(id::text, ',' ORDER BY id) FROM v82_p WHERE k = '"3"')),
  ('inline number', $$MATCH (a:V82P {k: 3}) RETURN a.id AS v$$,
   (SELECT string_agg(id::text, ',' ORDER BY id) FROM v82_p WHERE k = '3')),
  ('count eq string', $$MATCH (a:V82P) WHERE a.k = '9' RETURN count(*) AS v$$,
   (SELECT count(*)::text FROM v82_p WHERE k = '"9"')),
  ('count ne string', $$MATCH (a:V82P) WHERE a.k <> '9' RETURN count(*) AS v$$,
   (SELECT count(*)::text FROM v82_p WHERE k IS NOT NULL AND jsonb_typeof(k) <> 'null' AND k <> '"9"')),
  ('count gt number', $$MATCH (a:V82P) WHERE a.k > 5 RETURN count(*) AS v$$,
   (SELECT count(*)::text FROM v82_p WHERE jsonb_typeof(k) = 'number' AND k::text::numeric > 5)),
  ('count gt string', $$MATCH (a:V82P) WHERE a.k > '5' RETURN count(*) AS v$$,
   (SELECT count(*)::text FROM v82_p WHERE jsonb_typeof(k) = 'string' AND (k #>> '{}') COLLATE "C" > '5')),
  ('pdb_sql number', $$MATCH (a:V82P) WHERE a.k IN pdb_sql('SELECT 9') RETURN a.id AS v$$,
   (SELECT string_agg(id::text, ',' ORDER BY id) FROM v82_p WHERE k = '9')),
  ('pdb_sql text',   $$MATCH (a:V82P) WHERE a.k IN pdb_sql("SELECT '9'::text") RETURN a.id AS v$$,
   (SELECT string_agg(id::text, ',' ORDER BY id) FROM v82_p WHERE k = '"9"')),
  ('pdb_sql not in', $$MATCH (a:V82P) WHERE NOT a.k IN pdb_sql('SELECT 9') RETURN count(*) AS v$$,
   (SELECT count(*)::text FROM v82_p WHERE k IS NOT NULL AND jsonb_typeof(k) <> 'null' AND k <> '9')),
  ('count distinct', $$MATCH (a:V82P) RETURN count(DISTINCT a.k) AS v$$,
   (SELECT count(DISTINCT pg_temp.v82_id(k))::text FROM v82_p)),
  ('group row path', $$MATCH (a:V82P) RETURN a.k AS k, count(*) AS v$$,
   (SELECT string_agg(coalesce(g, 'null') || '=' || n, ',' ORDER BY coalesce(g, 'null'))
    FROM (SELECT pg_temp.v82_id(k) AS g, count(*) AS n FROM v82_p GROUP BY 1) x)),
  ('group pushdown', $$MATCH (a:V82P)-[:V82K]->(b) RETURN a.k AS k, count(b) AS v$$,
   (SELECT string_agg(coalesce(g, 'null') || '=' || n, ',' ORDER BY coalesce(g, 'null'))
    FROM (SELECT pg_temp.v82_id(p.k) AS g, count(*) AS n
          FROM pdb_edges e JOIN v82_p p ON p.id = e.from_node - 982000
          WHERE e.edge_type = 'V82K' GROUP BY 1) x)),
  ('translated filter', $$MATCH (a:V82P {id: 38})-[:V82K*2..2]->(f)-[:V82K]->(c) WHERE c.k = 3 RETURN count(*) AS v$$,
   (SELECT count(*)::text
    FROM pdb_edges e1 JOIN pdb_edges e2 ON e2.from_node = e1.to_node AND e2.edge_type = 'V82K' AND e2.edge_id <> e1.edge_id
    JOIN pdb_edges e3 ON e3.from_node = e2.to_node AND e3.edge_type = 'V82K'
    JOIN v82_p c ON c.id = e3.to_node - 982000
    WHERE e1.edge_type = 'V82K' AND e1.from_node = 982038 AND c.k = '3'));

CREATE TEMP TABLE v82 (setting text, shape text, got text, want text);
CREATE FUNCTION pg_temp.v82_run(setting text) RETURNS void LANGUAGE plpgsql AS $F$
DECLARE c record; got text;
BEGIN
  FOR c IN SELECT * FROM v82_case LOOP
    -- IN pdb_sql(...) runs only pushed down; with pushdown off it raises by design.
    IF c.shape LIKE 'pdb_sql%' AND setting IN ('predicate pushdown off', 'four off') THEN
      CONTINUE;
    END IF;
    IF c.shape LIKE 'group%' THEN
      SELECT string_agg(coalesce(pg_temp.v82_id(r->'k'), 'null') || '=' || (r->>'v'), ','
                        ORDER BY coalesce(pg_temp.v82_id(r->'k'), 'null'))
        INTO got FROM pdb_cypher(c.cy) r;
    ELSE
      SELECT string_agg(r->>'v', ',' ORDER BY (r->>'v')::int) INTO got FROM pdb_cypher(c.cy) r;
    END IF;
    INSERT INTO v82 VALUES (setting, c.shape, got, c.want);
  END LOOP;
END $F$;
DO $D$
BEGIN
  PERFORM pg_temp.v82_run('defaults');
  PERFORM set_config('plexaridb.scan_probe', 'off', true);
  PERFORM pg_temp.v82_run('scan_probe off');
  PERFORM set_config('plexaridb.scan_probe', 'on', true);
  PERFORM set_config('plexaridb.optimizer_predicate_pushdown', 'off', true);
  PERFORM pg_temp.v82_run('predicate pushdown off');
  PERFORM set_config('plexaridb.count_store_paths', 'off', true);
  PERFORM set_config('plexaridb.cypher_lit_normalize', 'off', true);
  PERFORM set_config('plexaridb.optimizer_filter_through_project', 'off', true);
  PERFORM pg_temp.v82_run('four off');
END $D$;
SELECT shape, count(*) AS settings,
       count(*) FILTER (WHERE got IS NOT DISTINCT FROM want) AS matching
FROM v82 GROUP BY shape ORDER BY shape;
SELECT setting, shape, got, want FROM v82
WHERE got IS DISTINCT FROM want ORDER BY setting, shape;

-- collect(DISTINCT) keeps a value's first form: 9.0 is the same value as 9,
-- and '9' is a different one.
SELECT r->>'c' AS collect_distinct
FROM pdb_cypher($$UNWIND [9, 9.0, '9', ''] AS x RETURN collect(DISTINCT x) AS c$$) r;

-- DISTINCT projection, UNION, grouping and count(DISTINCT) share one
-- equivalence: 9 and 9.0 are one value at any depth of a list or map,
-- '9' is another, and the first row seen is the one kept.  The literal
-- answers are what Neo4j 5.26 returns for the same statements; the node
-- property counts are SQL's over the stored JSON (with the null row).
CREATE TEMP TABLE v82_dcase (shape text, cy text, kind text, want text);
INSERT INTO v82_dcase VALUES
  ('distinct scalars',  $$UNWIND [9, 9.0, '9'] AS x RETURN DISTINCT x AS v$$, 'set', '"9"|9'),
  ('with distinct',     $$UNWIND [9, 9.0, '9'] AS x WITH DISTINCT x RETURN count(*) AS v$$, 'one', '2'),
  ('count distinct',    $$UNWIND [9, 9.0, '9'] AS x RETURN count(DISTINCT x) AS v$$, 'one', '2'),
  ('distinct lists',    $$UNWIND [[9], [9.0], ['9']] AS x RETURN DISTINCT x AS v$$, 'set', '["9"]|[9]'),
  ('group lists',       $$UNWIND [[9], [9.0], ['9']] AS x RETURN x AS v, count(*) AS n$$, 'grp', '["9"]=1|[9]=2'),
  ('distinct maps',     $$UNWIND [{a: 9}, {a: 9.0}, {a: '9'}] AS x RETURN DISTINCT x AS v$$, 'set', '{"a": "9"}|{"a": 9}'),
  ('group maps',        $$UNWIND [{a: 9}, {a: 9.0}, {a: '9'}] AS x RETURN x AS v, count(*) AS n$$, 'grp', '{"a": "9"}=1|{"a": 9}=2'),
  ('count distinct nested', $$UNWIND [{a: [9]}, {a: [9.0]}] AS x RETURN count(DISTINCT x) AS v$$, 'one', '1'),
  ('distinct nested',   $$UNWIND [[1, 2.0], [1.0, 2]] AS x RETURN DISTINCT x AS v$$, 'set', '[1, 2.0]'),
  ('distinct mixed',    $$UNWIND [true, 'true', 1, 1.0, null, null] AS x RETURN DISTINCT x AS v$$, 'set', '"true"|1|null|true'),
  ('union',             $$UNWIND [9, 9.0] AS x RETURN x AS v UNION RETURN 9.0 AS v$$, 'set', '9'),
  ('distinct property', $$MATCH (a:V82P) RETURN DISTINCT a.k AS v$$, 'rows',
   (SELECT (count(DISTINCT pg_temp.v82_id(k)) + 1)::text FROM v82_p)),
  ('with distinct property', $$MATCH (a:V82P) WITH DISTINCT a.k AS k RETURN count(*) AS v$$, 'one',
   (SELECT (count(DISTINCT pg_temp.v82_id(k)) + 1)::text FROM v82_p));
CREATE TEMP TABLE v82_d (setting text, shape text, got text, want text);
CREATE FUNCTION pg_temp.v82_d_run(setting text) RETURNS void LANGUAGE plpgsql AS $F$
DECLARE c record; got text;
BEGIN
  FOR c IN SELECT * FROM v82_dcase LOOP
    IF c.kind = 'set' THEN
      SELECT string_agg(coalesce((r->'v')::text, 'null'), '|' ORDER BY coalesce((r->'v')::text, 'null') COLLATE "C")
        INTO got FROM pdb_cypher(c.cy) r;
    ELSIF c.kind = 'grp' THEN
      SELECT string_agg((r->'v')::text || '=' || (r->>'n'), '|' ORDER BY (r->'v')::text COLLATE "C")
        INTO got FROM pdb_cypher(c.cy) r;
    ELSIF c.kind = 'rows' THEN
      SELECT count(*)::text INTO got FROM pdb_cypher(c.cy) r;
    ELSE
      SELECT r->>'v' INTO got FROM pdb_cypher(c.cy) r;
    END IF;
    INSERT INTO v82_d VALUES (setting, c.shape, got, c.want);
  END LOOP;
END $F$;
DO $D$
BEGIN
  PERFORM pg_temp.v82_d_run('defaults');
  PERFORM set_config('plexaridb.optimizer_distinct_pushdown', 'off', true);
  PERFORM pg_temp.v82_d_run('distinct pushdown off');
END $D$;
SELECT shape, count(*) AS settings,
       count(*) FILTER (WHERE got IS NOT DISTINCT FROM want) AS matching
FROM v82_d GROUP BY shape ORDER BY shape;
SELECT setting, shape, got, want FROM v82_d
WHERE got IS DISTINCT FROM want ORDER BY setting, shape;

-- ============================================================================
-- DISTINCT compares every projected item, whatever their order.  A WITH's
-- Project writes its items at their positions and then each alias into its
-- variable's slot, so an item whose position is another variable's slot
-- (`WITH DISTINCT m, g` with m bound at slot 1) could be overwritten and the
-- rows deduplicated on fewer items than were projected.  The cases are pairs
-- of entities and values and triples of entities, in every item order, as
-- WITH DISTINCT and as RETURN DISTINCT, checked against SQL's DISTINCT over
-- the same paths, at the defaults and with the distinct pushdown off.
-- Setup: s -> m1..m4 (x 3, 7, 9, 7) -> g1, g2 -> h1, h2; the eight paths
-- repeat their pairs, and two of the m nodes share an x.
-- ============================================================================
SELECT pdb_cypher('CREATE (s:V318SP {id: 1}), (m1:V318SM {x: 3}), (m2:V318SM {x: 7}), (m3:V318SM {x: 9}), (m4:V318SM {x: 7}),
 (g1:V318SG {name: ''g1''}), (g2:V318SG {name: ''g2''}), (h1:V318SH {y: 1}), (h2:V318SH {y: 2}),
 (s)-[:V318T1]->(m1), (s)-[:V318T1]->(m2), (s)-[:V318T1]->(m3), (s)-[:V318T1]->(m4),
 (m1)-[:V318T2]->(g1), (m2)-[:V318T2]->(g1), (m2)-[:V318T2]->(g2), (m3)-[:V318T2]->(g2), (m4)-[:V318T2]->(g1),
 (g1)-[:V318T3]->(h1), (g1)-[:V318T3]->(h2), (g2)-[:V318T3]->(h2)') IS NOT NULL AS v318_fixture;
CREATE TEMP TABLE v318_item (k text, item text, ret text, sqlx text);
INSERT INTO v318_item VALUES
 ('m', 'm', 'id(m)', 'm.node_id'), ('g', 'g', 'id(g)', 'g.node_id'), ('h', 'h', 'id(h)', 'h.node_id'),
 ('mx', 'm.x AS mx', 'mx', 'm.properties->''x'''), ('gn', 'g.name AS gn', 'gn', 'g.properties->''name''');
-- The item lists are every ordered pair and every order of two triples.
CREATE TEMP TABLE v318_list (shape text, items text[]);
INSERT INTO v318_list
SELECT a.k || ',' || b.k, ARRAY[a.k, b.k] FROM v318_item a, v318_item b WHERE a.k <> b.k;
INSERT INTO v318_list
SELECT a || ',' || b || ',' || c, ARRAY[a, b, c]
FROM unnest(ARRAY['m', 'g', 'h']) a, unnest(ARRAY['m', 'g', 'h']) b, unnest(ARRAY['m', 'g', 'h']) c
WHERE a <> b AND b <> c AND a <> c;
INSERT INTO v318_list
SELECT a || ',' || b || ',' || c, ARRAY[a, b, c]
FROM unnest(ARRAY['m', 'gn', 'h']) a, unnest(ARRAY['m', 'gn', 'h']) b, unnest(ARRAY['m', 'gn', 'h']) c
WHERE a <> b AND b <> c AND a <> c;
CREATE TEMP TABLE v318_case (shape text, form text, cypher text, oracle text);
INSERT INTO v318_case
SELECT l.shape, 'with',
       'MATCH (s:V318SP)-[:V318T1]->(m:V318SM)-[:V318T2]->(g:V318SG)-[:V318T3]->(h:V318SH) WITH DISTINCT '
       || string_agg(i.item, ', ' ORDER BY o) || ' RETURN '
       || string_agg(i.ret || ' AS c' || o, ', ' ORDER BY o),
       'SELECT DISTINCT ' || string_agg(i.sqlx || ' AS c' || o, ', ' ORDER BY o)
FROM v318_list l, unnest(l.items) WITH ORDINALITY u(k, o) JOIN v318_item i ON i.k = u.k
GROUP BY l.shape;
INSERT INTO v318_case
SELECT l.shape, 'return',
       'MATCH (s:V318SP)-[:V318T1]->(m:V318SM)-[:V318T2]->(g:V318SG)-[:V318T3]->(h:V318SH) RETURN DISTINCT '
       || string_agg(CASE i.k WHEN 'mx' THEN 'm.x' WHEN 'gn' THEN 'g.name' ELSE i.ret END || ' AS c' || o, ', ' ORDER BY o),
       'SELECT DISTINCT ' || string_agg(i.sqlx || ' AS c' || o, ', ' ORDER BY o)
FROM v318_list l, unnest(l.items) WITH ORDINALITY u(k, o) JOIN v318_item i ON i.k = u.k
GROUP BY l.shape;
-- Two WITHs swap variable names: g AS m, m AS g, and h AS g, g AS h.
INSERT INTO v318_case VALUES
 ('swap g,m', 'with',
  'MATCH (s:V318SP)-[:V318T1]->(m:V318SM)-[:V318T2]->(g:V318SG)-[:V318T3]->(h:V318SH) WITH DISTINCT g AS m, m AS g RETURN id(m) AS c1, id(g) AS c2',
  'SELECT DISTINCT g.node_id AS c1, m.node_id AS c2'),
 ('swap h,g', 'with',
  'MATCH (s:V318SP)-[:V318T1]->(m:V318SM)-[:V318T2]->(g:V318SG)-[:V318T3]->(h:V318SH) WITH DISTINCT h AS g, g AS h RETURN id(g) AS c1, id(h) AS c2',
  'SELECT DISTINCT h.node_id AS c1, g.node_id AS c2');
-- Each function renders a result as text: every row's columns c1..c3 as JSON.
CREATE FUNCTION pg_temp.v318_cypher(q text) RETURNS text LANGUAGE plpgsql AS $F$
DECLARE r text;
BEGIN
  SELECT coalesce(string_agg(t, ' ' ORDER BY t), '') INTO r FROM (
    SELECT concat_ws('|', x->'c1', x->'c2', x->'c3') AS t FROM pdb_cypher(q) x) s;
  RETURN r;
EXCEPTION WHEN OTHERS THEN RETURN 'ERROR: ' || SQLERRM;
END $F$;
CREATE FUNCTION pg_temp.v318_sql(sel text) RETURNS text LANGUAGE plpgsql AS $F$
DECLARE r text;
BEGIN
  EXECUTE 'SELECT coalesce(string_agg(t, '' '' ORDER BY t), '''') FROM ('
       || 'SELECT concat_ws(''|'', j->''c1'', j->''c2'', j->''c3'') AS t FROM (SELECT to_jsonb(d) AS j FROM ('
       || sel
       || ' FROM pdb_nodes s JOIN pdb_edges e1 ON e1.from_node = s.node_id AND e1.edge_type = ''V318T1'''
       || ' JOIN pdb_nodes m ON m.node_id = e1.to_node JOIN pdb_edges e2 ON e2.from_node = m.node_id AND e2.edge_type = ''V318T2'''
       || ' JOIN pdb_nodes g ON g.node_id = e2.to_node JOIN pdb_edges e3 ON e3.from_node = g.node_id AND e3.edge_type = ''V318T3'''
       || ' JOIN pdb_nodes h ON h.node_id = e3.to_node WHERE ''V318SP'' = ANY(s.node_labels)) d) x) y' INTO r;
  RETURN r;
END $F$;
CREATE TEMP TABLE v318_run (setting text, shape text, form text, got text, want text);
INSERT INTO v318_run SELECT 'defaults', shape, form, pg_temp.v318_cypher(cypher), pg_temp.v318_sql(oracle) FROM v318_case;
SET plexaridb.optimizer_distinct_pushdown = off;
INSERT INTO v318_run SELECT 'distinct pushdown off', shape, form, pg_temp.v318_cypher(cypher), pg_temp.v318_sql(oracle) FROM v318_case;
RESET plexaridb.optimizer_distinct_pushdown;
SELECT form, count(*) AS cases,
       count(*) FILTER (WHERE got = want) AS v318_matching
FROM v318_run GROUP BY form ORDER BY form;
-- A mismatching case, if any, shows what it answered.
SELECT setting, form, shape, got, want FROM v318_run WHERE got IS DISTINCT FROM want ORDER BY form, shape, setting;
DROP TABLE v318_item, v318_list, v318_case, v318_run;
SELECT pdb_cypher('MATCH (n) WHERE n:V318SP OR n:V318SM OR n:V318SG OR n:V318SH DETACH DELETE n') IS NOT NULL AS v318_cleanup;

-- Cleanup (scoped; edges before nodes)
DELETE FROM pdb_edges WHERE edge_type = 'V82K';
DELETE FROM pdb_nodes WHERE node_type = 'V82P';
SELECT public.test_store_build() IS NOT NULL AS v82_cleanup_rebuild;
