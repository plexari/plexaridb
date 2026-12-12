-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- LIMIT pushed into the Expand and VarExpand operators: a path query stops
-- once it has the rows the LIMIT asks for, and returns the right ones.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Helper: strip non-deterministic est-rows from EXPLAIN output
CREATE OR REPLACE FUNCTION _test_explain(q text) RETURNS text
LANGUAGE SQL AS $$
    SELECT regexp_replace(pdb_cypher_explain(q), '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g');
$$;

-- Setup: star graph — Alice -> {Bob, Charlie, Diana, Eve, Frank}
SELECT pdb_cypher('CREATE (a:Lim210 {name: "Alice"})');
SELECT pdb_cypher('CREATE (b:Lim210 {name: "Bob", age: 25})');
SELECT pdb_cypher('CREATE (c:Lim210 {name: "Charlie", age: 35})');
SELECT pdb_cypher('CREATE (d:Lim210 {name: "Diana", age: 28})');
SELECT pdb_cypher('CREATE (e:Lim210 {name: "Eve", age: 40})');
SELECT pdb_cypher('CREATE (f:Lim210 {name: "Frank", age: 22})');

SELECT pdb_cypher('MATCH (a:Lim210 {name: "Alice"}), (b:Lim210 {name: "Bob"}) CREATE (a)-[:L210_K]->(b)');
SELECT pdb_cypher('MATCH (a:Lim210 {name: "Alice"}), (c:Lim210 {name: "Charlie"}) CREATE (a)-[:L210_K]->(c)');
SELECT pdb_cypher('MATCH (a:Lim210 {name: "Alice"}), (d:Lim210 {name: "Diana"}) CREATE (a)-[:L210_K]->(d)');
SELECT pdb_cypher('MATCH (a:Lim210 {name: "Alice"}), (e:Lim210 {name: "Eve"}) CREATE (a)-[:L210_K]->(e)');
SELECT pdb_cypher('MATCH (a:Lim210 {name: "Alice"}), (f:Lim210 {name: "Frank"}) CREATE (a)-[:L210_K]->(f)');

-- Chain for VarExpand: Bob -> Charlie -> Diana -> Eve
SELECT pdb_cypher('MATCH (b:Lim210 {name: "Bob"}), (c:Lim210 {name: "Charlie"}) CREATE (b)-[:L210_K]->(c)');
SELECT pdb_cypher('MATCH (c:Lim210 {name: "Charlie"}), (d:Lim210 {name: "Diana"}) CREATE (c)-[:L210_K]->(d)');
SELECT pdb_cypher('MATCH (d:Lim210 {name: "Diana"}), (e:Lim210 {name: "Eve"}) CREATE (d)-[:L210_K]->(e)');

-- ====================================================================
-- Test 1: Expand LIMIT 2 returns exactly 2 rows
-- ====================================================================
SELECT count(*) AS cnt
FROM pdb_cypher('
    MATCH (a:Lim210 {name: "Alice"})-[:L210_K]->(b:Lim210)
    RETURN b.name LIMIT 2
') AS result;

-- ====================================================================
-- Test 2: Expand LIMIT larger than result set returns all
-- ====================================================================
SELECT count(*) AS cnt
FROM pdb_cypher('
    MATCH (a:Lim210 {name: "Alice"})-[:L210_K]->(b:Lim210)
    RETURN b.name LIMIT 100
') AS result;

-- ====================================================================
-- Test 3: No LIMIT returns all 5 neighbors
-- ====================================================================
SELECT count(*) AS cnt
FROM pdb_cypher('
    MATCH (a:Lim210 {name: "Alice"})-[:L210_K]->(b:Lim210)
    RETURN b.name
') AS result;

-- ====================================================================
-- Test 4: EXPLAIN shows limit= on Expand
-- ====================================================================
SELECT result->>'plan' LIKE '%[limit=3]%' AS has_limit_hint
FROM pdb_cypher('
    EXPLAIN MATCH (a:Lim210 {name: "Alice"})-[:L210_K]->(b:Lim210)
    RETURN b.name LIMIT 3
') AS result;

-- ====================================================================
-- Test 5: ORDER BY + LIMIT does NOT push limit to Expand
-- ====================================================================
SELECT result->>'plan' NOT LIKE '%Expand%limit=%' AS no_expand_limit
FROM pdb_cypher('
    EXPLAIN MATCH (a:Lim210 {name: "Alice"})-[:L210_K]->(b:Lim210)
    RETURN b.name ORDER BY b.name LIMIT 2
') AS result;

-- ====================================================================
-- Test 6: ORDER BY + LIMIT still returns correct sorted results
-- ====================================================================
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (a:Lim210 {name: "Alice"})-[:L210_K]->(b:Lim210)
    RETURN b.name AS name ORDER BY b.name LIMIT 2
') AS result;

-- ====================================================================
-- Test 7: VarExpand LIMIT 2 returns exactly 2 rows
-- ====================================================================
SELECT count(*) AS cnt
FROM pdb_cypher('
    MATCH (a:Lim210 {name: "Alice"})-[:L210_K*1..3]->(b)
    RETURN b.name LIMIT 2
') AS result;

-- ====================================================================
-- Test 8: EXPLAIN shows limit= on VarExpand
-- ====================================================================
SELECT result->>'plan' LIKE '%VarExpand%limit=%' AS has_var_limit
FROM pdb_cypher('
    EXPLAIN MATCH (a:Lim210 {name: "Alice"})-[:L210_K*1..3]->(b)
    RETURN b.name LIMIT 4
') AS result;

-- ====================================================================
-- Test 9: LIMIT 1 returns exactly 1 row
-- ====================================================================
SELECT count(*) AS cnt
FROM pdb_cypher('
    MATCH (a:Lim210 {name: "Alice"})-[:L210_K]->(b:Lim210)
    RETURN b.name LIMIT 1
') AS result;

-- ====================================================================
-- Test 10: LIMIT with SKIP — pushdown should NOT apply (SKIP changes semantics)
-- ====================================================================
SELECT count(*) AS cnt
FROM pdb_cypher('
    MATCH (a:Lim210 {name: "Alice"})-[:L210_K]->(b:Lim210)
    RETURN b.name SKIP 2 LIMIT 2
') AS result;

-- Cleanup
SELECT pdb_cypher('MATCH (n:Lim210) DETACH DELETE n');

-- ====================================================================
-- LIMIT 0
-- LIMIT 0 returns no row, and a read under it is not run.  (A write under
-- LIMIT 0 still runs; plexaridb_cypher_write checks that.)
-- ====================================================================

-- Setup: three Lim1524 nodes
SELECT pdb_cypher('CREATE (:Lim1524 {idx: 1, val: "original"})');
SELECT pdb_cypher('CREATE (:Lim1524 {idx: 2, val: "original"})');
SELECT pdb_cypher('CREATE (:Lim1524 {idx: 3, val: "original"})');

-- LIMIT 0 returns empty
SELECT count(*) AS cnt FROM pdb_cypher('RETURN 1 LIMIT 0') AS r;

-- LIMIT 0 on MATCH returns no rows
SELECT count(*) AS cnt FROM pdb_cypher('MATCH (n:Lim1524) RETURN n.idx LIMIT 0') AS r;

-- LIMIT 0 with ORDER BY returns empty
SELECT count(*) AS cnt FROM pdb_cypher('MATCH (n:Lim1524) RETURN n.idx ORDER BY n.idx LIMIT 0') AS r;

-- LIMIT 0 with SKIP returns empty
SELECT count(*) AS cnt FROM pdb_cypher('MATCH (n:Lim1524) RETURN n.idx SKIP 1 LIMIT 0') AS r;

-- LIMIT 1 still returns data (sanity)
SELECT count(*) AS cnt FROM pdb_cypher('MATCH (n:Lim1524) RETURN n.idx LIMIT 1') AS r;

-- LIMIT 0 multi-column RETURN is empty
SELECT count(*) AS cnt FROM pdb_cypher('MATCH (n:Lim1524) RETURN n.idx, n.val LIMIT 0') AS r;

-- Cleanup: the Lim1524 nodes
SELECT pdb_cypher('MATCH (n:Lim1524) DELETE n');

-- ====================================================================
-- LIMIT pushdown into MATCH execution
-- A variable-length expand (VLE) under a LIMIT returns that many rows,
-- and EXPLAIN shows the limit hint.  The checks are of rows, not speed.
-- ====================================================================

-- Setup: a chain of 10 Lim167 nodes
SELECT pdb_create_node(16701 + i, 'Lim167', jsonb_build_object('idx', i))
FROM generate_series(0, 9) AS i;
SELECT pdb_create_edge(16701 + i, 16702 + i, 'LIM167_NEXT', '{}'::jsonb)
FROM generate_series(0, 8) AS i;

-- VLE with LIMIT 3 returns exactly 3 rows
SELECT count(*) AS cnt
FROM pdb_cypher('MATCH (n:Lim167)-[:LIM167_NEXT*1..5]->(m) WHERE n._id = 16701 RETURN m.idx LIMIT 3') AS r;

-- EXPLAIN shows limit hint on VarExpand
SELECT _test_explain('MATCH (n:Lim167)-[:LIM167_NEXT*1..5]->(m) WHERE n._id = 16701 RETURN m.idx LIMIT 5')
    LIKE '%limit=%' AS has_limit_hint;

-- LIMIT 1 returns exactly 1 row
SELECT count(*) AS cnt
FROM pdb_cypher('MATCH (n:Lim167)-[:LIM167_NEXT]->(m) RETURN n.idx, m.idx LIMIT 1') AS r;

-- Cleanup: the Lim167 chain
DELETE FROM pdb_edges WHERE from_node BETWEEN 16701 AND 16711;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 16701 AND 16711;

-- ====================================================================
-- An Expand whose destination an earlier MATCH already bound, under a
-- pushed LIMIT.
--
-- exec_expand (src/query/cypher/cypher_exec_traverse.c) adds the
-- predicate that ties the destination to its bound node before the LIMIT,
-- so the SQL reads "... AND e.to_node IN (...) LIMIT N"; the other order
-- is a syntax error.  Only a single Expand reaches that code: the
-- multi-hop collapse needs a chain of at least two hops, and writes the
-- tie inside its own SQL, so a triangle pattern does not exercise it.
-- ====================================================================
SELECT pdb_cypher('CREATE (a:LimClosure218 {name: "a"})');
SELECT pdb_cypher('CREATE (b:LimClosure218 {name: "b"})');
SELECT pdb_cypher('MATCH (a:LimClosure218 {name: "a"}), (b:LimClosure218 {name: "b"}) CREATE (a)-[:LC218_LINK]->(b)');

-- A single Expand to a bound destination under a pushed LIMIT succeeds
-- (a misplaced LIMIT would be a SQL syntax error).
SELECT pdb_cypher('
    MATCH (a:LimClosure218 {name: "a"}), (b:LimClosure218 {name: "b"})
    MATCH (a)-[:LC218_LINK]->(b)
    RETURN b.name AS bname
    LIMIT 5
');

-- Cleanup LimClosure218
DELETE FROM pdb_edges WHERE from_node IN (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['LimClosure218']);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['LimClosure218'];

-- ====================================================================
-- A LIMIT over a chain bounds the rows of the last hop and nothing below
-- it.
--
-- 300 nodes each lead to a node with no relationship of its own; 5 more
-- start a path of two hops.  A first hop that stopped once it had as many
-- rows as the LIMIT asks for (or the few hundred its SQL keeps) would
-- hold dead ends only, and the statement would return nothing.
-- PostgreSQL's join over the relationships is the reference: 5 paths.
-- Each shape runs as the chain's own join and hop by hop.
-- ====================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 16800000 + g, 'LimDead', ARRAY['LimDead'], jsonb_build_object('n', g) FROM generate_series(1, 615) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 16800000 + g, 16800000 + g, 16800300 + g, 'LIMDEAD_E' FROM generate_series(1, 300) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 16800300 + g, 16800600 + g, 16800605 + g, 'LIMDEAD_E' FROM generate_series(1, 5) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 16800400 + g, 16800605 + g, 16800610 + g, 'LIMDEAD_E' FROM generate_series(1, 5) g;
SELECT count(*) AS paths_by_sql
  FROM pdb_edges e1 JOIN pdb_edges e2 ON e2.from_node = e1.to_node
 WHERE e1.edge_type = 'LIMDEAD_E' AND e2.edge_type = 'LIMDEAD_E';
CREATE TEMP TABLE limdead_shapes (shape text, q text);
INSERT INTO limdead_shapes VALUES
  ('typed',       'MATCH (a:LimDead)-[:LIMDEAD_E]->(b:LimDead)-[:LIMDEAD_E]->(c:LimDead) RETURN id(c) AS x LIMIT %s'),
  ('path',        'MATCH p = (a:LimDead)-[:LIMDEAD_E]->(b:LimDead)-[:LIMDEAD_E]->(c:LimDead) RETURN length(p) AS x LIMIT %s'),
  ('untyped',     'MATCH (a:LimDead)-[r1]->(b:LimDead)-[r2]->(c:LimDead) RETURN id(c) AS x LIMIT %s'),
  ('varlen',      'MATCH (a:LimDead)-[:LIMDEAD_E*1..1]->(b:LimDead)-[:LIMDEAD_E]->(c:LimDead) RETURN id(c) AS x LIMIT %s'),
  ('skip',        'MATCH (a:LimDead)-[:LIMDEAD_E]->(b:LimDead)-[:LIMDEAD_E]->(c:LimDead) RETURN id(c) AS x SKIP 1 LIMIT %s'),
  ('with',        'MATCH (a:LimDead)-[:LIMDEAD_E]->(b:LimDead)-[:LIMDEAD_E]->(c:LimDead) WITH c LIMIT %s RETURN id(c) AS x');
SELECT s.shape, k AS "limit", (SELECT count(*) FROM pdb_cypher(format(s.q, k))) AS rows
  FROM limdead_shapes s, (VALUES (3), (150)) AS l(k) ORDER BY 1, 2;
SET plexaridb.opt_multihop_collapse = off;
SELECT s.shape, k AS "limit", (SELECT count(*) FROM pdb_cypher(format(s.q, k))) AS rows_hop_by_hop
  FROM limdead_shapes s, (VALUES (3), (150)) AS l(k) ORDER BY 1, 2;
RESET plexaridb.opt_multihop_collapse;
-- The plan: the last hop carries the limit, the first hop and the scan do not.
SELECT (regexp_matches(_test_explain('MATCH p = (a:LimDead)-[:LIMDEAD_E]->(b:LimDead)-[:LIMDEAD_E]->(c:LimDead) RETURN length(p) LIMIT 3'), 'limit=3', 'g')) IS NOT NULL AS one_hop_limited;
DROP TABLE limdead_shapes;
DELETE FROM pdb_edges WHERE edge_type = 'LIMDEAD_E';
DELETE FROM pdb_nodes WHERE node_type = 'LimDead';

-- ====================================================================
-- A LIMIT over a chain closed by a pattern in its WHERE.
--
-- The planner folds WHERE (a)-->(c) into the last hop of (a)-->(b)-->(c);
-- run hop by hop, the predicate is tested on the hop's rows after the hop
-- has produced them.  A hop that stopped at the LIMIT's count would hand
-- the predicate its first rows only.  300 paths of two hops, of which the
-- last 5 are closed; PostgreSQL's join is the reference.
-- ====================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 16810000 + g, 'LimTri', ARRAY['LimTri'], jsonb_build_object('n', g) FROM generate_series(1, 900) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 16810000 + g, 16810000 + g, 16810300 + g, 'LIMTRI_E' FROM generate_series(1, 300) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 16810300 + g, 16810300 + g, 16810600 + g, 'LIMTRI_E' FROM generate_series(1, 300) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 16810600 + g, 16810000 + g, 16810600 + g, 'LIMTRI_C' FROM generate_series(296, 300) g;
SELECT count(*) AS closed_by_sql
  FROM pdb_edges e1 JOIN pdb_edges e2 ON e2.from_node = e1.to_node
  JOIN pdb_edges e3 ON e3.from_node = e1.from_node AND e3.to_node = e2.to_node
 WHERE e1.edge_type = 'LIMTRI_E' AND e2.edge_type = 'LIMTRI_E' AND e3.edge_type = 'LIMTRI_C';
CREATE TEMP TABLE limtri_shapes (shape text, q text);
INSERT INTO limtri_shapes VALUES
  ('typed',   'MATCH (a:LimTri)-[:LIMTRI_E]->(b:LimTri)-[:LIMTRI_E]->(c:LimTri) WHERE (a)-[:LIMTRI_C]->(c) RETURN id(c) AS x LIMIT %s'),
  ('path',    'MATCH p = (a:LimTri)-[:LIMTRI_E]->(b:LimTri)-[:LIMTRI_E]->(c:LimTri) WHERE (a)-[:LIMTRI_C]->(c) RETURN length(p) AS x LIMIT %s'),
  ('ordered', 'MATCH p = (a:LimTri)-[:LIMTRI_E]->(b:LimTri)-[:LIMTRI_E]->(c:LimTri) WHERE (a)-[:LIMTRI_C]->(c) RETURN c.n AS x ORDER BY c.n LIMIT %s');
SELECT s.shape, k AS "limit", (SELECT count(*) FROM pdb_cypher(format(s.q, k))) AS rows
  FROM limtri_shapes s, (VALUES (3), (150)) AS l(k) ORDER BY 1, 2;
SET plexaridb.opt_multihop_collapse = off;
SELECT s.shape, k AS "limit", (SELECT count(*) FROM pdb_cypher(format(s.q, k))) AS rows_hop_by_hop
  FROM limtri_shapes s, (VALUES (3), (150)) AS l(k) ORDER BY 1, 2;
RESET plexaridb.opt_multihop_collapse;
DROP TABLE limtri_shapes;
DELETE FROM pdb_edges WHERE edge_type IN ('LIMTRI_E', 'LIMTRI_C');
DELETE FROM pdb_nodes WHERE node_type = 'LimTri';

-- ====================================================================
-- Two statements of one shape that differ only in their LIMIT, in one
-- session.
--
-- A hop's SQL statement is prepared once for its shape and kept.  Its
-- text holds a row limit worked out from the LIMIT (twice the count, at
-- least 100), so the second statement must not run the first one's plan:
-- with LIMIT 5 prepared first, LIMIT 700 would stop at 100 rows.  10
-- nodes each lead to 80: PostgreSQL counts 800 relationships.
-- ====================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 16830000 + g, 'LimPair', ARRAY['LimPair'], jsonb_build_object('n', g) FROM generate_series(1, 90) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 16830000 + a * 100 + b, 16830000 + a, 16830010 + b, 'LIMPAIR_E' FROM generate_series(1, 10) a, generate_series(1, 80) b;
SELECT count(*) AS relationships_by_sql FROM pdb_edges WHERE edge_type = 'LIMPAIR_E';
SELECT count(*) AS path_limit_5 FROM pdb_cypher('MATCH p = (b:LimPair)-[:LIMPAIR_E]->(c:LimPair) RETURN length(p) AS x LIMIT 5');
SELECT count(*) AS path_limit_700 FROM pdb_cypher('MATCH p = (b:LimPair)-[:LIMPAIR_E]->(c:LimPair) RETURN length(p) AS x LIMIT 700');
SELECT count(*) AS path_limit_150 FROM pdb_cypher('MATCH p = (b:LimPair)-[:LIMPAIR_E]->(c:LimPair) RETURN length(p) AS x LIMIT 150');
SELECT count(*) AS path_no_limit FROM pdb_cypher('MATCH p = (b:LimPair)-[:LIMPAIR_E]->(c:LimPair) RETURN length(p) AS x');
SET plexaridb.scan_expand_fusion = off;
SELECT count(*) AS hop_limit_5 FROM pdb_cypher('MATCH (b:LimPair)-[:LIMPAIR_E]->(c:LimPair) RETURN id(c) AS x LIMIT 5');
SELECT count(*) AS hop_limit_700 FROM pdb_cypher('MATCH (b:LimPair)-[:LIMPAIR_E]->(c:LimPair) RETURN id(c) AS x LIMIT 700');
RESET plexaridb.scan_expand_fusion;
SELECT count(*) AS ordered_limit_5 FROM pdb_cypher('MATCH p = (b:LimPair)-[:LIMPAIR_E]->(c:LimPair) RETURN c.n AS x ORDER BY c.n LIMIT 5');
SELECT count(*) AS ordered_limit_700, min((pdb_cypher->>'x')::int) AS lowest, max((pdb_cypher->>'x')::int) AS highest
  FROM pdb_cypher('MATCH p = (b:LimPair)-[:LIMPAIR_E]->(c:LimPair) RETURN c.n AS x ORDER BY c.n LIMIT 700');
DELETE FROM pdb_edges WHERE edge_type = 'LIMPAIR_E';
DELETE FROM pdb_nodes WHERE node_type = 'LimPair';

-- ====================================================================
-- A chain under a LIMIT stops when it has its rows.
--
-- 20 nodes each lead to the same 20, and each of those to 20 more: 8,000
-- paths of two hops.  Walked in the store, a LIMIT with no order and no
-- DISTINCT ends the walk at that many paths: the run entries examined
-- stay near the limit, where the whole pattern examines every one.  The
-- row counts are checked against PostgreSQL's join; a LIMIT past the
-- paths that exist returns them all.
-- ====================================================================
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 16820000 + g, 'LimWalk', ARRAY['LimWalk'], jsonb_build_object('n', g) FROM generate_series(1, 60) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 16820000 + a * 100 + b, 16820000 + a, 16820020 + b, 'LIMWALK_E' FROM generate_series(1, 20) a, generate_series(1, 20) b;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 16825000 + b * 100 + c, 16820020 + b, 16820040 + c, 'LIMWALK_E' FROM generate_series(1, 20) b, generate_series(1, 20) c;
SELECT public.test_store_build() IS NOT NULL AS limwalk_built;
SELECT count(*) AS paths_by_sql
  FROM pdb_edges e1 JOIN pdb_edges e2 ON e2.from_node = e1.to_node
 WHERE e1.edge_type = 'LIMWALK_E' AND e2.edge_type = 'LIMWALK_E';
SELECT pdb_native_chain_hits() AS hits0, pdb_csr_scan_entries() AS scans0 \gset
SELECT count(*) AS limited FROM pdb_cypher('MATCH (a:LimWalk)-[:LIMWALK_E]->(b:LimWalk)-[:LIMWALK_E]->(c:LimWalk) RETURN id(c) AS x LIMIT 5');
SELECT pdb_native_chain_hits() - :hits0 AS walked_in_store,
       pdb_csr_scan_entries() - :scans0 < 200 AS stopped_at_the_limit;
SELECT pdb_csr_scan_entries() AS scans1 \gset
SELECT count(*) AS whole FROM pdb_cypher('MATCH (a:LimWalk)-[:LIMWALK_E]->(b:LimWalk)-[:LIMWALK_E]->(c:LimWalk) RETURN id(c) AS x');
SELECT pdb_csr_scan_entries() - :scans1 >= 800 AS whole_reads_every_entry;
SELECT count(*) AS limit_past_the_end FROM pdb_cypher('MATCH (a:LimWalk)-[:LIMWALK_E]->(b:LimWalk)-[:LIMWALK_E]->(c:LimWalk) RETURN id(c) AS x LIMIT 9000');
-- DISTINCT and ORDER BY see every path: the walk takes no bound.
SELECT count(*) AS distinct_ends FROM pdb_cypher('MATCH (a:LimWalk)-[:LIMWALK_E]->(b:LimWalk)-[:LIMWALK_E]->(c:LimWalk) RETURN DISTINCT id(c) AS x LIMIT 15');
SELECT string_agg(pdb_cypher->>'x', ',') AS top3 FROM pdb_cypher('MATCH (a:LimWalk)-[:LIMWALK_E]->(b:LimWalk)-[:LIMWALK_E]->(c:LimWalk) RETURN c.n AS x ORDER BY c.n DESC LIMIT 3');
-- Hop by hop (a bound path), the first hop runs under a bound that widens
-- until the last hop has its rows; the answers are the same.
SELECT count(*) AS path_limited FROM pdb_cypher('MATCH p = (a:LimWalk)-[:LIMWALK_E]->(b:LimWalk)-[:LIMWALK_E]->(c:LimWalk) RETURN length(p) AS x LIMIT 5');
SELECT count(*) AS path_past_the_end FROM pdb_cypher('MATCH p = (a:LimWalk)-[:LIMWALK_E]->(b:LimWalk)-[:LIMWALK_E]->(c:LimWalk) RETURN length(p) AS x LIMIT 9000');
-- With the early stop off every hop below the last is read whole: the
-- same rows, every entry examined.
SET plexaridb.opt_limit_early_stop = off;
SELECT pdb_csr_scan_entries() AS scans2 \gset
SELECT count(*) AS limited_switch_off FROM pdb_cypher('MATCH (a:LimWalk)-[:LIMWALK_E]->(b:LimWalk)-[:LIMWALK_E]->(c:LimWalk) RETURN id(c) AS x LIMIT 5');
SELECT pdb_csr_scan_entries() - :scans2 >= 800 AS switch_off_reads_every_entry;
SELECT count(*) AS path_limited_switch_off FROM pdb_cypher('MATCH p = (a:LimWalk)-[:LIMWALK_E]->(b:LimWalk)-[:LIMWALK_E]->(c:LimWalk) RETURN length(p) AS x LIMIT 5');
RESET plexaridb.opt_limit_early_stop;
-- A statement that writes reads the hop below whole, once: a bounded run
-- that came back short would be run again, and its writes with it.  The
-- LIMIT asks for more rows than the pattern has, which is what makes a
-- bounded run short.  One node is created, and one counter is raised by
-- one on each of the 20 start nodes.
SELECT count(*) AS rows_after_create FROM pdb_cypher('CREATE (m:LimWalkMade {n: 1}) WITH m MATCH p = (a:LimWalk {n: 1})-[:LIMWALK_E]->(b:LimWalk)-[:LIMWALK_E]->(c:LimWalk) RETURN length(p) AS x LIMIT 9000');
SELECT count(*) AS made_once FROM pdb_nodes WHERE node_type = 'LimWalkMade';
SELECT count(*) AS rows_after_set FROM pdb_cypher('MATCH (s:LimWalk) WHERE s.n <= 20 SET s.hits = coalesce(s.hits, 0) + 1 WITH s MATCH p = (s)-[:LIMWALK_E]->(b:LimWalk)-[:LIMWALK_E]->(c:LimWalk) RETURN length(p) AS x LIMIT 9000');
SELECT count(*) AS raised, min((properties->>'hits')::int) AS lowest, max((properties->>'hits')::int) AS highest
  FROM pdb_nodes WHERE node_type = 'LimWalk' AND properties ? 'hits';
DELETE FROM pdb_nodes WHERE node_type = 'LimWalkMade';
-- Dead ends past the first bound: 2,500 nodes lead to nodes with nothing
-- beyond them, and 5 more start a path of two hops.  The first bounded
-- run of the hop below holds dead ends only, so the pair runs again
-- wider.  PostgreSQL's join counts 5 paths.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 16840000 + g, 'LimFar', ARRAY['LimFar'], jsonb_build_object('n', g) FROM generate_series(1, 5015) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 16840000 + g, 16840000 + g, 16842500 + g, 'LIMFAR_E' FROM generate_series(1, 2500) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 16845000 + g, 16845000 + g, 16845005 + g, 'LIMFAR_E' FROM generate_series(1, 5) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 16845100 + g, 16845005 + g, 16845010 + g, 'LIMFAR_E' FROM generate_series(1, 5) g;
SELECT count(*) AS far_paths_by_sql
  FROM pdb_edges e1 JOIN pdb_edges e2 ON e2.from_node = e1.to_node
 WHERE e1.edge_type = 'LIMFAR_E' AND e2.edge_type = 'LIMFAR_E';
SELECT count(*) AS far_limit_3 FROM pdb_cypher('MATCH p = (a:LimFar)-[:LIMFAR_E]->(b:LimFar)-[:LIMFAR_E]->(c:LimFar) RETURN length(p) AS x LIMIT 3');
SELECT count(*) AS far_limit_50 FROM pdb_cypher('MATCH p = (a:LimFar)-[:LIMFAR_E]->(b:LimFar)-[:LIMFAR_E]->(c:LimFar) RETURN length(p) AS x LIMIT 50');
SELECT count(*) AS far_three_hops FROM pdb_cypher('MATCH p = (a:LimFar)-[:LIMFAR_E]->(b:LimFar)-[:LIMFAR_E]->(c:LimFar)-[:LIMFAR_E]->(d:LimFar) RETURN length(p) AS x LIMIT 3');
DELETE FROM pdb_edges WHERE edge_type = 'LIMFAR_E';
DELETE FROM pdb_nodes WHERE node_type = 'LimFar';
DELETE FROM pdb_edges WHERE edge_type = 'LIMWALK_E';
DELETE FROM pdb_nodes WHERE node_type = 'LimWalk';
