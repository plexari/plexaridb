-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0
-- ============================================================================
-- A chain of hops planned backward from its last node starts from a seed:
-- the set of nodes matching the last node's pattern (the terminal).  That
-- terminal seed carries a containment test a GIN index can serve beside
-- its exact inline-property predicates.  The
-- containment is a pre-filter only: a property that is an ARRAY
-- containing the literal is contained by it and must still not match
-- {name: 'X'}; numeric and boolean literals keep their exact typing.
--
-- Fixture (label V55, ids 955xxx): S knows F1, F2; posts by the friends
-- carry tags T1 {name: 'X', n: 5, hot: true}, T2 {name: ['X', 'Y'], n: 5},
-- T3 {name: 'X', n: 5.0, hot: false}, T4 {name: 'x', n: 6}; each post also
-- carries an "other" tag so the co-occurring-tag query in (5) has
-- something to count.
-- ============================================================================
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('V55Knows', 'V55Creator', 'V55Tag');
DELETE FROM pdb_nodes WHERE node_type IN ('V55Person', 'V55Post', 'V55Topic');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (955000, 'V55Person', ARRAY['V55Person'], '{"id": 955000}'),
    (955001, 'V55Person', ARRAY['V55Person'], '{"id": 955001}'),
    (955002, 'V55Person', ARRAY['V55Person'], '{"id": 955002}'),
    (955101, 'V55Post', ARRAY['V55Post'], '{"n": 1}'),
    (955102, 'V55Post', ARRAY['V55Post'], '{"n": 2}'),
    (955103, 'V55Post', ARRAY['V55Post'], '{"n": 3}'),
    (955104, 'V55Post', ARRAY['V55Post'], '{"n": 4}'),
    (955201, 'V55Topic', ARRAY['V55Topic'], '{"name": "X", "n": 5, "hot": true}'),
    (955202, 'V55Topic', ARRAY['V55Topic'], '{"name": ["X", "Y"], "n": 5}'),
    (955203, 'V55Topic', ARRAY['V55Topic'], '{"name": "X", "n": 5.0, "hot": false}'),
    (955204, 'V55Topic', ARRAY['V55Topic'], '{"name": "x", "n": 6}'),
    (955209, 'V55Topic', ARRAY['V55Topic'], '{"name": "other"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (955001, 955000, 955001, 'V55Knows', '{}'),
    (955002, 955000, 955002, 'V55Knows', '{}'),
    (955011, 955101, 955001, 'V55Creator', '{}'),
    (955012, 955102, 955001, 'V55Creator', '{}'),
    (955013, 955103, 955002, 'V55Creator', '{}'),
    (955014, 955104, 955002, 'V55Creator', '{}'),
    (955021, 955101, 955201, 'V55Tag', '{}'), (955022, 955101, 955209, 'V55Tag', '{}'),
    (955023, 955102, 955202, 'V55Tag', '{}'), (955024, 955102, 955209, 'V55Tag', '{}'),
    (955025, 955103, 955203, 'V55Tag', '{}'), (955026, 955103, 955209, 'V55Tag', '{}'),
    (955027, 955104, 955204, 'V55Tag', '{}'), (955028, 955104, 955209, 'V55Tag', '{}');
SELECT public.test_store_build() IS NOT NULL AS built;
DO $$
BEGIN
    IF (SELECT delta_pending FROM pdb_graph_store_health()) > 0 THEN
        PERFORM public.test_store_build();
    END IF;
END $$;
SELECT loaded, stale, delta_pending FROM pdb_graph_store_health();
RESET client_min_messages;

-- Each shape runs with the native chain executor (the fast path for a
-- chain of hops, plexaridb.exec_native_chain) on and off; the rows must
-- match.
CREATE TEMP TABLE v55_tmp (x int);
CREATE OR REPLACE FUNCTION pg_temp.v55(q text) RETURNS TABLE(mode text, res jsonb)
LANGUAGE plpgsql AS $$
DECLARE before bigint; after bigint;
BEGIN
    PERFORM set_config('plexaridb.exec_native_chain', 'on', true);
    before := pdb_native_chain_hits();
    RETURN QUERY SELECT 'on'::text, r FROM pdb_cypher(q) r;
    after := pdb_native_chain_hits();
    RETURN QUERY SELECT 'native_chain_hits', to_jsonb(after - before);
    PERFORM set_config('plexaridb.exec_native_chain', 'off', true);
    RETURN QUERY SELECT 'off'::text, r FROM pdb_cypher(q) r;
    PERFORM set_config('plexaridb.exec_native_chain', 'on', true);
END $$;

-- (1) a string literal: T1 and T3 (name 'X'), never T2 (an array holding
--     'X') nor T4 ('x').
SELECT * FROM pg_temp.v55($$
    MATCH (s:V55Person {id: 955000})-[:V55Knows]-(f:V55Person)<-[:V55Creator]-(p:V55Post)-[:V55Tag]->(t:V55Topic {name: 'X'})
    RETURN p.n AS post ORDER BY post$$);

-- (2) a numeric literal: 5 matches 5 and 5.0 (T1, T2, T3), not 6.
SELECT * FROM pg_temp.v55($$
    MATCH (s:V55Person {id: 955000})-[:V55Knows]-(f:V55Person)<-[:V55Creator]-(p:V55Post)-[:V55Tag]->(t:V55Topic {n: 5})
    RETURN p.n AS post ORDER BY post$$);

-- (3) a boolean literal: only T1.
SELECT * FROM pg_temp.v55($$
    MATCH (s:V55Person {id: 955000})-[:V55Knows]-(f:V55Person)<-[:V55Creator]-(p:V55Post)-[:V55Tag]->(t:V55Topic {hot: true})
    RETURN p.n AS post ORDER BY post$$);

-- (4) two members: string and number together (T1, T3).
SELECT * FROM pg_temp.v55($$
    MATCH (s:V55Person {id: 955000})-[:V55Knows]-(f:V55Person)<-[:V55Creator]-(p:V55Post)-[:V55Tag]->(t:V55Topic {name: 'X', n: 5})
    RETURN p.n AS post ORDER BY post$$);

-- (5) a two-part query over the seed: the other tags on the 'X' posts,
--     counted.
SELECT * FROM pg_temp.v55($$
    MATCH (s:V55Person {id: 955000})-[:V55Knows]-(f:V55Person)<-[:V55Creator]-(p:V55Post)-[:V55Tag]->(t:V55Topic {name: 'X'})
    WITH p
    MATCH (p)-[:V55Tag]->(o:V55Topic)
    WHERE o.name <> 'X'
    RETURN o.name AS tagName, count(*) AS c ORDER BY c DESC, tagName LIMIT 5$$);

-- ============================================================================
-- The terminal seed carries the terminal's WHERE beside its inline
-- properties.  The backward walk takes the seed's nodes as the terminals
-- and never checks the last node's pattern again, so a WHERE the seed
-- left out would be ignored and a contradicting one would return rows.
-- Chains of two and three hops end at a terminal with an inline id and a
-- WHERE; each is checked against SQL over the edges at the defaults, with
-- the native chain executor off, with plexaridb.opt_reverse_collapse off,
-- and with both off.
--
-- Fixture (label V81, ids 981xxx): persons 1..12 each know two of the
-- twelve mids; mid m lives in city 101 + m % 3; cities 101..103 are in
-- regions 201 and 202.
-- ============================================================================
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 981000 + g, 'V81P', ARRAY['V81P'], jsonb_build_object('id', g)
FROM generate_series(1, 12) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 981100 + g, 'V81M', ARRAY['V81M'], jsonb_build_object('id', 100 + g)
FROM generate_series(1, 12) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (981201, 'V81C', ARRAY['V81C'], '{"id": 101, "name": "ann", "pop": 50}'),
  (981202, 'V81C', ARRAY['V81C'], '{"id": 102, "name": "bob", "pop": 20}'),
  (981203, 'V81C', ARRAY['V81C'], '{"id": 103, "name": "cal", "pop": 80}'),
  (981301, 'V81R', ARRAY['V81R'], '{"id": 201, "code": "north"}'),
  (981302, 'V81R', ARRAY['V81R'], '{"id": 202, "code": "south"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 981400 + g * 2 + d, 981000 + g, 981100 + ((g + d * 5) % 12) + 1, 'V81K'
FROM generate_series(1, 12) g, generate_series(0, 1) d;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 981500 + g, 981100 + g, 981201 + g % 3, 'V81L'
FROM generate_series(1, 12) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
  (981601, 981201, 981301, 'V81IN'),
  (981602, 981202, 981301, 'V81IN'),
  (981603, 981203, 981302, 'V81IN');
SELECT public.test_store_build() IS NOT NULL AS v81_built;
SET client_min_messages = notice;

-- (name, terminal's inline props, its WHERE, the WHERE over the terminal's
-- properties t in SQL) for the two-hop chain to a city
CREATE TEMP TABLE v81_case (hops int, name text, inline text, cy text, sq text);
INSERT INTO v81_case VALUES
  (2, 'contradicting', '{id: 101}', 'c.id < 100',               $$(t->>'id')::int < 100$$),
  (2, 'narrowing',     '{id: 101}', 'c.pop > 10',               $$(t->>'pop')::int > 10$$),
  (2, 'other key',     '{id: 101}', $$c.name = 'zzz'$$,         $$t->>'name' = 'zzz'$$),
  (2, 'range',         '{id: 101}', 'c.pop >= 50',              $$(t->>'pop')::int >= 50$$),
  (2, 'starts with',   '{id: 101}', $$c.name STARTS WITH 'b'$$, $$t->>'name' LIKE 'b%'$$),
  (3, 'contradicting', '{id: 201}', $$c.code = 'south'$$,       $$t->>'code' = 'south'$$),
  (3, 'narrowing',     '{id: 201}', $$c.code = 'north'$$,       $$t->>'code' = 'north'$$);

CREATE TEMP TABLE v81 (setting text, hops int, name text, got text, want text);
CREATE FUNCTION pg_temp.v81_run(setting text) RETURNS void LANGUAGE plpgsql AS $F$
DECLARE c record; q text; truth text; want text;
BEGIN
  FOR c IN SELECT * FROM v81_case LOOP
    IF c.hops = 2 THEN
      q := format('MATCH (a:V81P)-[:V81K]->(m:V81M)-[:V81L]->(c:V81C %s) WHERE %s RETURN a.id AS a, m.id AS m', c.inline, c.cy);
      truth := format($S$SELECT string_agg(a || ':' || m, ',' ORDER BY a, m) FROM (
        SELECT (pa.properties->>'id')::int AS a, (pm.properties->>'id')::int AS m
        FROM pdb_edges k JOIN pdb_edges l ON l.from_node = k.to_node AND l.edge_type = 'V81L'
        JOIN pdb_nodes pa ON pa.node_id = k.from_node JOIN pdb_nodes pm ON pm.node_id = k.to_node
        JOIN LATERAL (SELECT properties AS t FROM pdb_nodes WHERE node_id = l.to_node) tn ON true
        WHERE k.edge_type = 'V81K' AND (t->>'id')::int = 101 AND %s) x$S$, c.sq);
    ELSE
      q := format('MATCH (a:V81P)-[:V81K]->(m:V81M)-[:V81L]->(x:V81C)-[:V81IN]->(c:V81R %s) WHERE %s RETURN a.id AS a, m.id AS m', c.inline, c.cy);
      truth := format($S$SELECT string_agg(a || ':' || m, ',' ORDER BY a, m) FROM (
        SELECT (pa.properties->>'id')::int AS a, (pm.properties->>'id')::int AS m
        FROM pdb_edges k JOIN pdb_edges l ON l.from_node = k.to_node AND l.edge_type = 'V81L'
        JOIN pdb_edges i ON i.from_node = l.to_node AND i.edge_type = 'V81IN'
        JOIN pdb_nodes pa ON pa.node_id = k.from_node JOIN pdb_nodes pm ON pm.node_id = k.to_node
        JOIN LATERAL (SELECT properties AS t FROM pdb_nodes WHERE node_id = i.to_node) tn ON true
        WHERE k.edge_type = 'V81K' AND (t->>'id')::int = 201 AND %s) x$S$, c.sq);
    END IF;
    EXECUTE truth INTO want;
    INSERT INTO v81 SELECT setting, c.hops, c.name,
      (SELECT string_agg((r->>'a') || ':' || (r->>'m'), ',' ORDER BY (r->>'a')::int, (r->>'m')::int)
       FROM pdb_cypher(q) r),
      want;
  END LOOP;
END $F$;
DO $D$
BEGIN
  PERFORM pg_temp.v81_run('defaults');
  PERFORM set_config('plexaridb.exec_native_chain', 'off', true);
  PERFORM pg_temp.v81_run('native chain off');
  PERFORM set_config('plexaridb.opt_reverse_collapse', 'off', true);
  PERFORM pg_temp.v81_run('both off');
  PERFORM set_config('plexaridb.exec_native_chain', 'on', true);
  PERFORM pg_temp.v81_run('reverse collapse off');
END $D$;
-- every chain matches SQL at every setting (an empty answer is NULL both
-- ways)
SELECT hops, name, count(*) AS settings,
       count(*) FILTER (WHERE got IS NOT DISTINCT FROM want) AS matching,
       min(coalesce(want, '(none)')) AS want
FROM v81 GROUP BY hops, name ORDER BY hops, name;
SELECT setting, hops, name, got, want FROM v81
WHERE got IS DISTINCT FROM want ORDER BY setting, hops, name;

DELETE FROM pdb_edges WHERE edge_type IN ('V81K', 'V81L', 'V81IN');
DELETE FROM pdb_nodes WHERE node_type IN ('V81P', 'V81M', 'V81C', 'V81R');

-- Cleanup (scoped; edges before nodes)
DELETE FROM pdb_edges WHERE edge_type IN ('V55Knows', 'V55Creator', 'V55Tag');
DELETE FROM pdb_nodes WHERE node_type IN ('V55Person', 'V55Post', 'V55Topic');
SELECT public.test_store_build() IS NOT NULL AS v55_cleanup_rebuild;
