-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- The Neo4j Graph Data Science (GDS) .write procedures: pdb_wcc_write,
-- pdb_degree_write, pdb_triangle_count_write, pdb_leiden_write
--
-- Each .write variant computes the algorithm on a projection and persists
-- a per-node value onto pdb_nodes.properties as JSONB, returning a
-- GDS-shape summary row.
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file

SET client_min_messages TO warning;

-- Scoped cleanup of this file's GdsW nodes, edges and projection.
SELECT pdb_mem_project_drop('gdsw_test') WHERE EXISTS (
    SELECT 1 FROM pdb_mem_project_list() WHERE projection_name='gdsw_test');
DELETE FROM pdb_edges WHERE edge_id BETWEEN 954000 AND 954099;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 954000 AND 954099;

RESET client_min_messages;

-- Seed: a 6-node graph with a clear triangle (954001-2-3) and a hub.
--    954001 -- 954002
--    954001 -- 954003
--    954002 -- 954003           (forms triangle 1-2-3)
--    954001 -- 954004
--    954001 -- 954005
--    954004 -- 954005           (forms triangle 1-4-5)
--    954006 isolated (separate component)
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (954001, 'GdsW', ARRAY['GdsW'], '{}'::jsonb),
    (954002, 'GdsW', ARRAY['GdsW'], '{}'::jsonb),
    (954003, 'GdsW', ARRAY['GdsW'], '{}'::jsonb),
    (954004, 'GdsW', ARRAY['GdsW'], '{}'::jsonb),
    (954005, 'GdsW', ARRAY['GdsW'], '{}'::jsonb),
    (954006, 'GdsW', ARRAY['GdsW'], '{}'::jsonb);

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (954001, 954001, 954002, 'GdsWE'),
    (954002, 954001, 954003, 'GdsWE'),
    (954003, 954002, 954003, 'GdsWE'),
    (954004, 954001, 954004, 'GdsWE'),
    (954005, 954001, 954005, 'GdsWE'),
    (954006, 954004, 954005, 'GdsWE');

SELECT pdb_mem_project('gdsw_test',
    '{"node_types":"GdsW","edge_types":"GdsWE"}'::jsonb) IS NOT NULL AS projected;

-- ----------------------------------------------------------------------------
-- TEST 1: pdb_wcc_write returns 6 props, 2 components
-- ----------------------------------------------------------------------------

SELECT 'TEST 1: pdb_wcc_write' AS test;
SELECT node_properties_written, component_count
FROM pdb_wcc_write('gdsw_test', 'wcc');
-- Expected: 6 nodes written, in 2 components (five nodes, and the
-- isolated one).

SELECT count(*) AS nodes_with_wcc
FROM pdb_nodes
WHERE node_id BETWEEN 954001 AND 954006
  AND properties ? 'wcc';
-- Expected: 6.

-- The isolated node 954006 must have its own component_id (== 954006).
SELECT (properties->>'wcc')::int = 954006 AS isolated_self_root
FROM pdb_nodes WHERE node_id = 954006;
-- Expected: t.

-- ----------------------------------------------------------------------------
-- TEST 2: pdb_degree_write — hub (954001) has degree 4, isolated (954006) has 0
-- ----------------------------------------------------------------------------

SELECT 'TEST 2: pdb_degree_write' AS test;
SELECT node_properties_written FROM pdb_degree_write('gdsw_test', 'deg', 'both');
-- Expected: 6.

SELECT (properties->>'deg')::int AS hub_degree
FROM pdb_nodes WHERE node_id = 954001;
-- Expected: 4.

SELECT (properties->>'deg')::int AS isolated_degree
FROM pdb_nodes WHERE node_id = 954006;
-- Expected: 0.

-- ----------------------------------------------------------------------------
-- TEST 3: pdb_triangle_count_write — global=2, hub_954001 in both triangles
-- ----------------------------------------------------------------------------

SELECT 'TEST 3: pdb_triangle_count_write' AS test;
SELECT node_properties_written, global_triangle_count
FROM pdb_triangle_count_write('gdsw_test', 'tri');
-- Expected: 6 nodes written, 2 triangles in all.

SELECT (properties->>'tri')::int AS hub_triangles
FROM pdb_nodes WHERE node_id = 954001;
-- Expected: 2, since the hub is in both triangles.

SELECT (properties->>'tri')::int AS leaf_triangles
FROM pdb_nodes WHERE node_id = 954002;
-- Expected: 1, since 954002 is only in the triangle 1-2-3.

SELECT (properties->>'tri')::int AS isolated_triangles
FROM pdb_nodes WHERE node_id = 954006;
-- Expected: 0.

-- ----------------------------------------------------------------------------
-- TEST 4: pdb_leiden_write on a six-node graph writes every node
-- ----------------------------------------------------------------------------

SELECT 'TEST 4: pdb_leiden_write' AS test;
SELECT node_properties_written, community_count >= 1 AS has_communities
FROM pdb_leiden_write('gdsw_test', 'comm', 1.0::real, 0.01::real, 10);
-- Expected: 6 nodes written, in at least 1 community.

SELECT count(*) AS nodes_with_comm
FROM pdb_nodes
WHERE node_id BETWEEN 954001 AND 954006
  AND properties ? 'comm';
-- Expected: 6.

-- ----------------------------------------------------------------------------
-- TEST 5: Cypher CALL bindings work for all four
-- ----------------------------------------------------------------------------

SELECT 'TEST 5: Cypher CALL pdb.wcc.write' AS test;
SELECT pdb_cypher(
    'CALL pdb.wcc.write(''gdsw_test'', ''wcc_cy'') '
    'YIELD component_count RETURN component_count'
);

SELECT 'TEST 5: Cypher CALL pdb.degree.write' AS test;
SELECT pdb_cypher(
    'CALL pdb.degree.write(''gdsw_test'', ''deg_cy'') '
    'YIELD node_properties_written RETURN node_properties_written'
);

SELECT 'TEST 5: Cypher CALL pdb.triangle_count.write' AS test;
SELECT pdb_cypher(
    'CALL pdb.triangle_count.write(''gdsw_test'', ''tri_cy'') '
    'YIELD global_triangle_count RETURN global_triangle_count'
);

SELECT 'TEST 5: Cypher CALL pdb.leiden.write' AS test;
SELECT pdb_cypher(
    'CALL pdb.leiden.write(''gdsw_test'', ''comm_cy'') '
    'YIELD node_properties_written RETURN node_properties_written'
);

-- Cleanup
SELECT pdb_mem_project_drop('gdsw_test');
DELETE FROM pdb_edges WHERE edge_id BETWEEN 954000 AND 954099;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 954000 AND 954099;

-- ----------------------------------------------------------------------------
-- A projection's neighbor lists are sorted when it is built, whatever
-- order the edges arrive in, and the triangle count merges them.  The
-- edges are inserted in descending order, a few pairs both ways (the merge
-- drops the duplicate); the count equals the count by SQL over distinct
-- pairs.
-- ----------------------------------------------------------------------------
SET client_min_messages = warning;
SELECT pdb_projection_drop('w237_proj')
 WHERE EXISTS (SELECT 1 FROM pdb_projection_list() WHERE name = 'w237_proj');
DELETE FROM pdb_edges WHERE edge_type = 'W237K';
DELETE FROM pdb_nodes WHERE node_type = 'W237P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 937000 + g, 'W237P', ARRAY['W237P'], jsonb_build_object('id', g)
  FROM generate_series(1, 30) g;
INSERT INTO pdb_edges (from_node, to_node, edge_type)
SELECT 937000 + a, 937000 + b, 'W237K'
  FROM generate_series(1, 30) a, generate_series(1, 30) b
 WHERE a < b AND ((a + b) % 3 = 0 OR b = a + 1)
 ORDER BY a DESC, b DESC;
INSERT INTO pdb_edges (from_node, to_node, edge_type)
SELECT 937000 + b, 937000 + a, 'W237K'
  FROM generate_series(1, 30) a, generate_series(1, 30) b
 WHERE a < b AND b = a + 1 AND a % 5 = 0
 ORDER BY a DESC;
SELECT public.test_store_build() IS NOT NULL AS w237_built;
SELECT pdb_projection_create('w237_proj', '{"node_types": "W237P", "edge_types": "W237K"}'::jsonb) IS NOT NULL AS w237_projected;
RESET client_min_messages;
SELECT pdb_projection_runs_sorted('w237_proj') AS w237_runs_sorted;
WITH e AS (
    SELECT DISTINCT LEAST(from_node, to_node) AS a, GREATEST(from_node, to_node) AS b
      FROM pdb_edges WHERE edge_type = 'W237K' AND from_node <> to_node)
SELECT pdb_mem_project_triangle_count('w237_proj') = count(*) AS w237_count_matches_sql,
       count(*) > 0 AS w237_has_triangles
  FROM e e1 JOIN e e2 ON e2.a = e1.b JOIN e e3 ON e3.a = e1.a AND e3.b = e2.b;
SELECT pdb_projection_runs_sorted('w237_no_such_projection') IS NULL AS w237_missing_is_null;
-- Cleanup (scoped)
SET client_min_messages = warning;
SELECT pdb_projection_drop('w237_proj') IS NOT NULL AS w237_dropped;
DELETE FROM pdb_edges WHERE edge_type = 'W237K';
DELETE FROM pdb_nodes WHERE node_type = 'W237P';
RESET client_min_messages;

-- ============================================================================
-- A property name the .write functions are given is only ever a key: it is
-- bound as a parameter, never spliced into their SQL.  Names holding a
-- dollar-quote tag ($key$), a quote or a semicolon are written verbatim,
-- directly and through a Cypher CALL.  V352N/V352E and the
-- 9352xxx ids are this section's own.
-- ============================================================================
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9352000 + g, 'V352N', ARRAY['V352N'], '{}'::jsonb FROM generate_series(1, 4) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (9352001, 9352001, 9352002, 'V352E'),
    (9352002, 9352002, 9352003, 'V352E'),
    (9352003, 9352001, 9352003, 'V352E'),
    (9352004, 9352003, 9352004, 'V352E');
RESET client_min_messages;
SELECT pdb_mem_project('v352_proj',
    '{"node_types":"V352N","edge_types":"V352E"}'::jsonb) IS NOT NULL AS v352_projected;
SELECT node_properties_written FROM pdb_pagerank_write('v352_proj', 'pr a$key$b');
SELECT node_properties_written FROM pdb_wcc_write('v352_proj', 'wcc $key$');
SELECT node_properties_written FROM pdb_degree_write('v352_proj', 'deg it''s; a$key$b', 'both');
SELECT node_properties_written FROM pdb_triangle_count_write('v352_proj', 'tri a$key$b');
SELECT node_properties_written FROM pdb_leiden_write('v352_proj', 'comm a$key$b', 1.0::real, 0.01::real, 10);
SELECT count(*) AS v352_cypher_call_rows
  FROM pdb_cypher($q$CALL pdb.wcc.write('v352_proj', 'cypher a$key$b')$q$);
-- Each name is written as one key, on every node.
SELECT k AS v352_key, count(*) AS nodes
  FROM pdb_nodes n, jsonb_object_keys(n.properties) k
 WHERE n.node_type = 'V352N'
 GROUP BY k ORDER BY k;
-- Cleanup (scoped)
SET client_min_messages = warning;
SELECT pdb_mem_project_drop('v352_proj') IS NOT NULL AS v352_dropped;
DELETE FROM pdb_edges WHERE edge_type = 'V352E';
DELETE FROM pdb_nodes WHERE node_type = 'V352N';
RESET client_min_messages;
