-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ==============================================================================
-- pdb_find_shortest_path through a node id above 2^31
-- ==============================================================================
-- Both endpoints fit in 32 bits; the node between them does not.  A path
-- through it must come back whole from both overloads -- the typed one and
-- the untyped one -- not empty, not truncated, not refused.  A small-id
-- fixture would pass with node ids narrowed to 32 bits anywhere on the way,
-- so the skew is the point of the fixture.
-- ==============================================================================

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET client_min_messages = notice;

-- Three nodes: two small ids, one above INT32_MAX (2^31-1 = 2147483647)
-- between them.  V37 label and the 937xxx id block are this test's own.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (937001,          'V37Node', ARRAY['V37Node'], '{}'::jsonb),
    (2199023267197,   'V37Node', ARRAY['V37Node'], '{}'::jsonb),
    (937002,          'V37Node', ARRAY['V37Node'], '{}'::jsonb);

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (937001, 937001,        2199023267197, 'V37Knows'),
    (937002, 2199023267197, 937002,        'V37Knows');

SELECT public.test_store_build() AS csr_built;

-- ------------------------------------------------------------------------------
-- The typed overload returns the real path, through the large node.
-- ------------------------------------------------------------------------------
SELECT pdb_find_shortest_path(937001::bigint, 937002::bigint, 'V37Knows')
       AS bigint_path_found;

-- ------------------------------------------------------------------------------
-- The untyped overload returns the same path.
-- ------------------------------------------------------------------------------
SELECT pdb_find_shortest_path(937001, 937002);

-- ==============================================================================
-- Multi-target shortest paths and a target the store base does not hold.
-- The store search declines a target it has no index for, such as a node
-- created since the build that matches the target pattern.  With several
-- targets that decline comes after rows for the earlier targets were
-- emitted, so the SQL path that takes over must not emit those rows a
-- second time.  The new node has no edge, so it is a target with no path.
-- ==============================================================================
SELECT pdb_cypher('CREATE (a:V37SP {id: 990301})-[:V37SPK]->(b:V37SP {id: 990302, grp: "t"}),
                          (a)-[:V37SPK]->(c:V37SP {id: 990303, grp: "t"})') IS NOT NULL AS sp_fixture;
SELECT public.test_store_build() IS NOT NULL AS sp_built;
SELECT count(*) AS all_sp_before FROM pdb_cypher('MATCH p = allShortestPaths((a:V37SP {id: 990301})-[:V37SPK*..3]-(t:V37SP {grp: "t"})) RETURN p');
SELECT count(*) AS any_sp_before FROM pdb_cypher('MATCH p = shortestPath((a:V37SP {id: 990301})-[:V37SPK*..3]-(t:V37SP {grp: "t"})) RETURN p');
-- a target created since the build: no edge, no path, and no duplicate
SELECT pdb_cypher('CREATE (d:V37SP {id: 990304, grp: "t"})') IS NOT NULL AS sp_new_target;
SELECT count(*) AS all_sp_after FROM pdb_cypher('MATCH p = allShortestPaths((a:V37SP {id: 990301})-[:V37SPK*..3]-(t:V37SP {grp: "t"})) RETURN p');
SELECT count(*) AS any_sp_after FROM pdb_cypher('MATCH p = shortestPath((a:V37SP {id: 990301})-[:V37SPK*..3]-(t:V37SP {grp: "t"})) RETURN p');
-- the same rows with the store's search switched off
SET plexaridb.expand_csr_topology = off;
SELECT count(*) AS all_sp_sql FROM pdb_cypher('MATCH p = allShortestPaths((a:V37SP {id: 990301})-[:V37SPK*..3]-(t:V37SP {grp: "t"})) RETURN p');
RESET plexaridb.expand_csr_topology;
SELECT pdb_cypher('MATCH (n:V37SP) DETACH DELETE n') IS NOT NULL AS sp_cleanup;

-- Cleanup: scoped to this test's own label and id block.
DELETE FROM pdb_edges WHERE edge_type = 'V37Knows';
DELETE FROM pdb_nodes WHERE node_type = 'V37Node';

-- Rebuild so the store no longer holds this fixture's out-of-range node,
-- which would make the INTEGER overload raise for any later caller.  The
-- return value is deliberately NOT asserted: it is false on an
-- otherwise-empty database and true when other rows are present, so it
-- depends on what else the database holds.
SELECT public.test_store_build() IS NOT NULL AS csr_rebuild_attempted;
