-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Closed-walk proof depth: the anchor of an undirected
-- variable-length pattern is a destination exactly when a
-- relationship-distinct closed trail of admissible length exists, and
-- the proof that decides it enters the BFS no deeper than max_hops / 2.
-- Cycles of length 3, 4, 5, 6 and 8 through the anchor, plus a deep
-- open branch that never closes: each window admits the anchor at its
-- cycle's length and not one hop short, so the half-depth bound is
-- exact for even and odd lengths up to the proof's ceiling.
-- ============================================================================
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file

DELETE FROM pdb_edges WHERE edge_type = 'V52C';
DELETE FROM pdb_nodes WHERE node_type = 'V52N';

-- One anchor per cycle (995x01), cycle nodes 995x02..; the open branch
-- hangs off anchor 995901 and runs nine hops away without returning.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 995000 + c * 100 + i, 'V52N', ARRAY['V52N'],
       jsonb_build_object('id', 995000 + c * 100 + i)
FROM (VALUES (3), (4), (5), (6), (8)) cyc(c), generate_series(1, 8) i
WHERE i <= c;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 995900 + i, 'V52N', ARRAY['V52N'], jsonb_build_object('id', 995900 + i)
FROM generate_series(1, 10) i;

-- cycle c: node i -> node i+1, closing from node c back to node 1
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 996000 + c * 100 + i,
       995000 + c * 100 + i,
       995000 + c * 100 + (i % c) + 1,
       'V52C'
FROM (VALUES (3), (4), (5), (6), (8)) cyc(c), generate_series(1, 8) i
WHERE i <= c;
-- the open branch: 995901 - 995902 - ... - 995910
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 996900 + i, 995900 + i, 995901 + i, 'V52C' FROM generate_series(1, 9) i;

SELECT public.test_store_build() IS NOT NULL AS v52_built;

-- (cycle length, window) -> does the anchor appear among the distinct
-- destinations?  Expected: yes at window >= length, no one hop short.
CREATE TEMP TABLE v52 (cyc int, win int, anchor_in bool, n int);
DO $D$
DECLARE c int; w int; a bigint; hit bool; cnt int;
BEGIN
  FOR c IN SELECT unnest(ARRAY[3,4,5,6,8]) LOOP
    FOR w IN SELECT unnest(ARRAY[c - 1, c]) LOOP
      a := 995000 + c * 100 + 1;
      SELECT bool_or((r->>'fid')::bigint = a), count(*) INTO hit, cnt
      FROM pdb_cypher(format(
        'MATCH (x:V52N {id: %s})-[:V52C*1..%s]-(f) RETURN DISTINCT f.id AS fid',
        a, w)) r;
      INSERT INTO v52 VALUES (c, w, hit, cnt);
    END LOOP;
  END LOOP;
END $D$;
SELECT cyc, win, anchor_in, n, anchor_in = (win >= cyc) AS as_expected
FROM v52 ORDER BY cyc, win;

-- the open branch: never the anchor, at any window up to the ceiling
SELECT bool_or((r->>'fid')::bigint = 995901) AS v52_branch_anchor_in,
       count(*) AS v52_branch_n
FROM pdb_cypher($Q$MATCH (x:V52N {id: 995901})-[:V52C*1..8]-(f) RETURN DISTINCT f.id AS fid$Q$) r;

-- count(DISTINCT f) agrees with the distinct destinations of the
-- enumerated rows on the four-cycle and the five-cycle at their own
-- length: the walk that counts distinct destinations level by level and
-- the depth-first search over trails answer the same question
SELECT (SELECT r->>'n' FROM pdb_cypher($Q$MATCH (x:V52N {id: 995401})-[:V52C*1..4]-(f) RETURN count(DISTINCT f) AS n$Q$) r) AS v52_sq_count,
       (SELECT count(DISTINCT r->>'fid') FROM pdb_cypher($Q$MATCH (x:V52N {id: 995401})-[:V52C*1..4]-(f) RETURN f.id AS fid$Q$) r) AS v52_sq_rows,
       (SELECT r->>'n' FROM pdb_cypher($Q$MATCH (x:V52N {id: 995501})-[:V52C*1..5]-(f) RETURN count(DISTINCT f) AS n$Q$) r) AS v52_pent_count,
       (SELECT count(DISTINCT r->>'fid') FROM pdb_cypher($Q$MATCH (x:V52N {id: 995501})-[:V52C*1..5]-(f) RETURN f.id AS fid$Q$) r) AS v52_pent_rows;

-- Cleanup (scoped; edges before nodes)
DELETE FROM pdb_edges WHERE edge_type = 'V52C';
DELETE FROM pdb_nodes WHERE node_type = 'V52N';
SELECT public.test_store_build() IS NOT NULL AS v52_cleanup_rebuild;

-- ============================================================================
-- The walk behind plexaridb.varexpand_csr_friends answers an undirected
-- variable-length hop over one relationship type, with a filter on the
-- destination, from pdb_friends_within(): that returns the destination
-- SET, each node once and the anchor never.  A variable-length pattern
-- yields one row per trail, so the walk answers only a read that ignores
-- repeats, and the anchor joins the set when a closed trail reaches it.  Each read is checked at the
-- defaults and with the switch off against the trails enumerated in SQL
-- over the edges: persons 1..8 (age 20 + 5 * id), a 1-2-3-4-1 cycle with
-- a reciprocal 2->1 beside 1->2, a tail 4-5-6 and an island 7-8.
-- ============================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 975000 + g, 'V75Person', ARRAY['V75Person'],
       jsonb_build_object('id', g, 'age', 20 + 5 * g)
FROM generate_series(1, 8) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
  (976001, 975001, 975002, 'V75KNOWS'),
  (976002, 975003, 975002, 'V75KNOWS'),
  (976003, 975003, 975004, 'V75KNOWS'),
  (976004, 975001, 975004, 'V75KNOWS'),
  (976005, 975004, 975005, 'V75KNOWS'),
  (976006, 975006, 975005, 'V75KNOWS'),
  (976007, 975007, 975008, 'V75KNOWS'),
  (976008, 975002, 975001, 'V75KNOWS');
SELECT public.test_store_build() IS NOT NULL AS v75_built;

-- trails of one and two distinct edges from person 1, to a person younger
-- than 40: (dst id, trails ending there)
CREATE TEMP TABLE v75_trails AS
WITH e AS (
  SELECT edge_id, from_node AS u, to_node AS v FROM pdb_edges WHERE edge_type = 'V75KNOWS'
  UNION ALL
  SELECT edge_id, to_node, from_node FROM pdb_edges WHERE edge_type = 'V75KNOWS'),
t AS (
  SELECT e1.v AS dst, 1 AS len FROM e e1 WHERE e1.u = 975001
  UNION ALL
  SELECT e2.v, 2 FROM e e1 JOIN e e2 ON e2.u = e1.v AND e2.edge_id <> e1.edge_id
  WHERE e1.u = 975001)
SELECT (n.properties->>'id')::int AS id, t.len
FROM t JOIN pdb_nodes n ON n.node_id = t.dst
WHERE (n.properties->>'age')::int < 40;

CREATE TEMP TABLE v75 (setting text, shape text, got text, want text);
DO $D$
DECLARE s text;
BEGIN
  FOREACH s IN ARRAY ARRAY['on', 'off'] LOOP
    PERFORM set_config('plexaridb.varexpand_csr_friends', s, true);
    -- one row per trail: the walk does not answer this read
    INSERT INTO v75 SELECT s, 'rows',
      (SELECT string_agg(r->>'id', ',' ORDER BY (r->>'id')::int)
       FROM pdb_cypher('MATCH (a:V75Person {id: 1})-[:V75KNOWS*1..2]-(b:V75Person) WHERE b.age < 40 RETURN b.id AS id') r),
      (SELECT string_agg(id::text, ',' ORDER BY id) FROM v75_trails);
    -- DISTINCT: the walk answers it, and the anchor comes back over the
    -- reciprocal pair 1->2, 2->1
    INSERT INTO v75 SELECT s, 'distinct',
      (SELECT string_agg(r->>'id', ',' ORDER BY (r->>'id')::int)
       FROM pdb_cypher('MATCH (a:V75Person {id: 1})-[:V75KNOWS*1..2]-(b:V75Person) WHERE b.age < 40 RETURN DISTINCT b.id AS id') r),
      (SELECT string_agg(DISTINCT id::text, ',') FROM v75_trails);
    INSERT INTO v75 SELECT s, 'count distinct',
      (SELECT r->>'n'
       FROM pdb_cypher('MATCH (a:V75Person {id: 1})-[:V75KNOWS*1..2]-(b:V75Person) WHERE b.age < 40 RETURN count(DISTINCT b) AS n') r),
      (SELECT count(DISTINCT id)::text FROM v75_trails);
    -- one hop: the reciprocal pair is not a closed trail of length 1, so
    -- the anchor is absent
    INSERT INTO v75 SELECT s, 'one hop distinct',
      (SELECT string_agg(r->>'id', ',' ORDER BY (r->>'id')::int)
       FROM pdb_cypher('MATCH (a:V75Person {id: 1})-[:V75KNOWS*1]-(b:V75Person) WHERE b.age < 40 RETURN DISTINCT b.id AS id') r),
      (SELECT string_agg(DISTINCT id::text, ',') FROM v75_trails WHERE len = 1);
  END LOOP;
END $D$;
SELECT setting, shape, got, want, got = want AS matches_sql
FROM v75 ORDER BY shape, setting;

DELETE FROM pdb_edges WHERE edge_type = 'V75KNOWS';
DELETE FROM pdb_nodes WHERE node_type = 'V75Person';
SELECT public.test_store_build() IS NOT NULL AS v75_cleanup_rebuild;

-- ============================================================================
-- Two anchors of one walk each reach the other.  When a walk ignores
-- repeats (count(DISTINCT b), DISTINCT rows), one anchor's expansion of a
-- node may stand in for another's only when it covers it: the first walk
-- expanded the middle node without the relationship it came by, and the
-- second needs exactly that relationship to reach the first anchor.
--   A: 995952 -> 995951, 995953 -> 995952; anchors 995951, 995953.
--   B: the path 995961 - 995962 - 995963 - 995964; anchors the two ends.
-- Each case runs before a build, after a build, and after a build that
-- writes every run from the rows instead of copying unchanged runs from
-- the old base (plexaridb.csr_build_carry_runs off).
-- ============================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT i, 'V420N', ARRAY['V420N'], jsonb_build_object('id', i)
FROM (VALUES (995951), (995953), (995961), (995962), (995963), (995964)) v(i);
-- A's middle node carries a second label, so the label on the far end
-- does not name exactly one node type: the store's level-by-level walk
-- does not answer A, and the general executor walks it before and after
-- each build, as it does wherever that walk cannot prove a shape
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (995952, 'V420N', ARRAY['V420N', 'V420X'], '{"id": 995952}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (996951, 995952, 995951, 'V420R'), (996952, 995953, 995952, 'V420R'),
    (996961, 995962, 995961, 'V420R'), (996962, 995963, 995962, 'V420R'),
    (996963, 995964, 995963, 'V420R');

CREATE TABLE v420_cases (ord int, shape text, q text, want text);
INSERT INTO v420_cases VALUES
 (1, 'A, both ways, distinct count',
  $q$MATCH (a:V420N) WHERE a.id IN [995951, 995953] MATCH (a)-[:V420R*1..2]-(b:V420N) RETURN count(DISTINCT b) AS n$q$, '3'),
 (2, 'A, the other anchor first',
  $q$MATCH (a:V420N) WHERE a.id IN [995953, 995951] MATCH (a)-[:V420R*1..2]-(b:V420N) RETURN count(DISTINCT b) AS n$q$, '3'),
 (3, 'A, distinct rows',
  $q$MATCH (a:V420N) WHERE a.id IN [995951, 995953] MATCH (a)-[:V420R*1..2]-(b:V420N) RETURN DISTINCT b.id AS n$q$, '995951,995952,995953'),
 (4, 'A, every path',
  $q$MATCH (a:V420N) WHERE a.id IN [995951, 995953] MATCH (a)-[:V420R*1..2]-(b:V420N) RETURN count(*) AS n$q$, '4'),
 (5, 'A, directed',
  $q$MATCH (a:V420N) WHERE a.id IN [995951, 995953] MATCH (a)-[:V420R*1..2]->(b:V420N) RETURN count(DISTINCT b) AS n$q$, '2'),
 (6, 'B, three hops',
  $q$MATCH (a:V420N) WHERE a.id IN [995961, 995964] MATCH (a)-[:V420R*1..3]-(b) RETURN count(DISTINCT b) AS n$q$, '4'),
 (7, 'B, by id',
  $q$MATCH (a) WHERE id(a) IN [995961, 995964] MATCH (a)-[:V420R*1..3]-(b) RETURN count(DISTINCT b) AS n$q$, '4');

CREATE FUNCTION v420_run(q text) RETURNS text LANGUAGE sql AS $$
    SELECT string_agg(coalesce(r->>'n', r::text), ',' ORDER BY (r->>'n'))
    FROM pdb_cypher(q) r
$$;

-- before a build: the base does not hold these rows yet
SELECT ord, shape, v420_run(q) AS got, want, v420_run(q) = want AS right
FROM v420_cases ORDER BY ord;

SELECT public.test_store_build() IS NOT NULL AS built;
SELECT ord, shape, v420_run(q) AS got, want, v420_run(q) = want AS right
FROM v420_cases ORDER BY ord;

SET plexaridb.csr_build_carry_runs = off;
SELECT public.test_store_build() IS NOT NULL AS built_collecting;
RESET plexaridb.csr_build_carry_runs;
SELECT ord, shape, v420_run(q) AS got, want, v420_run(q) = want AS right
FROM v420_cases ORDER BY ord;

DROP FUNCTION v420_run(text);
DROP TABLE v420_cases;
DELETE FROM pdb_edges WHERE edge_type = 'V420R';
DELETE FROM pdb_nodes WHERE node_type = 'V420N';
SELECT public.test_store_build() IS NOT NULL AS v420_cleanup_rebuild;
