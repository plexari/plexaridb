-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Persistent disk-backed projection store
--
-- Each named projection is a CSR (compressed sparse row) file in
-- plexaridb.projection_dir, named plexaridb_projection_<database oid>_
-- <creator role oid>_<name>.bin and written atomically through a temporary
-- file and rename(2).  Any backend maps the same file, and the file
-- outlives a backend restart.
--
-- A shared-memory registry holds one slot per projection with a
-- generation counter that a rebuild or a drop bumps, so a backend holding
-- a cached copy sees the change on its next lookup.
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS plexaridb;

SET client_min_messages TO warning;

-- Scoped cleanup: drop any persistent projections of these names left from
-- an earlier run, so the list counts below are deterministic.
SELECT pdb_projection_drop(name) FROM pdb_projection_list()
 WHERE name IN ('ps_test_a', 'ps_test_b', 'ps_test_c');

DELETE FROM pdb_edges WHERE edge_id BETWEEN 951000 AND 951099;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 951000 AND 951099;

RESET client_min_messages;

-- Seed: 4 nodes, 3 edges.
--   951001 -> 951002
--   951001 -> 951003
--   951002 -> 951004
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES
    (951001, 'PSTest', ARRAY['PSTest']),
    (951002, 'PSTest', ARRAY['PSTest']),
    (951003, 'PSTest', ARRAY['PSTest']),
    (951004, 'PSTest', ARRAY['PSTest']);

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (951001, 951001, 951002, 'PSE'),
    (951002, 951001, 951003, 'PSE'),
    (951003, 951002, 951004, 'PSE');

-- ----------------------------------------------------------------------------
-- TEST 1: build a persistent projection
-- ----------------------------------------------------------------------------

SELECT 'TEST 1: build returns node_count' AS test;
SELECT pdb_projection_create('ps_test_a',
       '{"node_types":"PSTest","edge_types":"PSE"}'::jsonb) AS node_count;
-- Contract: 4

-- ----------------------------------------------------------------------------
-- TEST 2: persistent reads — node count, edge count
-- ----------------------------------------------------------------------------

SELECT 'TEST 2: persistent node_count' AS test;
SELECT pdb_projection_node_count_persistent('ps_test_a') AS n;
-- Contract: 4

SELECT 'TEST 2: persistent edge_count' AS test;
SELECT pdb_projection_edge_count_persistent('ps_test_a') AS e;
-- Contract: 3

-- ----------------------------------------------------------------------------
-- TEST 3: GraphView routes through persistent store automatically
-- ----------------------------------------------------------------------------

SELECT 'TEST 3: GraphView node_count via persistent store' AS test;
SELECT pdb_graphview_projection_node_count('ps_test_a') AS gv_n;
-- Contract: 4

SELECT 'TEST 3: GraphView neighbor counts' AS test;
SELECT pdb_graphview_projection_neighbor_count('ps_test_a', 951001) AS n_951001,
       pdb_graphview_projection_neighbor_count('ps_test_a', 951002) AS n_951002,
       pdb_graphview_projection_neighbor_count('ps_test_a', 951003) AS n_951003,
       pdb_graphview_projection_neighbor_count('ps_test_a', 951004) AS n_951004;
-- Contract: 951001=2, 951002=1, 951003=0, 951004=0

-- ----------------------------------------------------------------------------
-- TEST 4: list shows the projection
-- ----------------------------------------------------------------------------

SELECT 'TEST 4: list contains ps_test_a with correct counts' AS test;
SELECT name, node_count, edge_count
  FROM pdb_projection_list()
 WHERE name = 'ps_test_a';
-- Contract: ps_test_a | 4 | 3

-- ----------------------------------------------------------------------------
-- TEST 5: rebuild detects new data — atomic rename + cache invalidation
-- ----------------------------------------------------------------------------

INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES
    (951005, 'PSTest', ARRAY['PSTest']),
    (951006, 'PSTest', ARRAY['PSTest']);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (951004, 951004, 951005, 'PSE'),
    (951005, 951005, 951006, 'PSE');

SELECT 'TEST 5: rebuild picks up new data' AS test;
SELECT pdb_projection_create('ps_test_a',
       '{"node_types":"PSTest","edge_types":"PSE"}'::jsonb) AS node_count;
-- Contract: 6

SELECT 'TEST 5: read sees rebuilt projection' AS test;
SELECT pdb_projection_node_count_persistent('ps_test_a') AS n,
       pdb_projection_edge_count_persistent('ps_test_a') AS e;
-- Contract: n=6, e=5

-- ----------------------------------------------------------------------------
-- TEST 6: missing projection returns 0
-- ----------------------------------------------------------------------------

SELECT 'TEST 6: nonexistent projection returns 0' AS test;
SELECT pdb_projection_node_count_persistent('does_not_exist') AS n,
       pdb_projection_edge_count_persistent('does_not_exist') AS e;
-- Contract: n=0, e=0

-- ----------------------------------------------------------------------------
-- TEST 7: drop returns true; dropping nonexistent returns false
-- ----------------------------------------------------------------------------

SELECT 'TEST 7: drop existing projection' AS test;
SELECT pdb_projection_drop('ps_test_a') AS dropped;
-- Contract: t

SELECT 'TEST 7: drop nonexistent projection' AS test;
SELECT pdb_projection_drop('ps_test_a') AS dropped_again,
       pdb_projection_drop('does_not_exist') AS dropped_missing;
-- Contract: f, f

SELECT 'TEST 7: after drop, node_count returns 0' AS test;
SELECT pdb_projection_node_count_persistent('ps_test_a') AS n;
-- Contract: 0

-- ----------------------------------------------------------------------------
-- TEST 8: the setting plexaridb.projection_slots is registered
-- ----------------------------------------------------------------------------

SELECT 'TEST 8: GUC registered' AS test;
SELECT name FROM pg_settings WHERE name = 'plexaridb.projection_slots';
-- Contract: one row with name plexaridb.projection_slots

-- ----------------------------------------------------------------------------
-- TEST 9: reclaim returns 0 when there is nothing to reclaim
-- ----------------------------------------------------------------------------

SELECT 'TEST 9: reclaim with no orphans returns 0' AS test;
SELECT pdb_projection_reclaim_orphaned_slots() AS reclaimed;
-- Contract: 0

-- ----------------------------------------------------------------------------
-- TEST 10: build, drop, then list shows no leftover
--
-- The registry slot's lifecycle: after a drop the slot is released and
-- the list does not show the dropped name.
-- ----------------------------------------------------------------------------

INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES
    (951010, 'PSTest', ARRAY['PSTest']),
    (951011, 'PSTest', ARRAY['PSTest']);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (951010, 951010, 951011, 'PSE');

SELECT 'TEST 10: build a small projection' AS test;
SELECT pdb_projection_create('ps_test_b',
       '{"node_types":"PSTest","edge_types":"PSE"}'::jsonb) AS n;
-- Contract: 2

SELECT 'TEST 10: list shows it' AS test;
SELECT count(*) AS visible
  FROM pdb_projection_list()
 WHERE name = 'ps_test_b';
-- Contract: 1

SELECT 'TEST 10: drop' AS test;
SELECT pdb_projection_drop('ps_test_b') AS dropped;
-- Contract: t

SELECT 'TEST 10: list no longer shows it (slot released)' AS test;
SELECT count(*) AS still_visible
  FROM pdb_projection_list()
 WHERE name = 'ps_test_b';
-- Contract: 0

-- ----------------------------------------------------------------------------
-- TEST: the node filter is a label predicate
-- ----------------------------------------------------------------------------
-- A projection's node_types filter selects the nodes that carry the type
-- as a label, as a label scan does -- on a store-backed node table that is
-- served from the label-keyed section instead of a read of every node.
-- A node whose type label was removed is outside the projection, as no
-- MATCH (n:Type) finds it; a node carrying the label under another type
-- is outside it too (the type check keeps the meaning exact).

SELECT 'TEST: label predicate' AS test;
-- Eight PSTest nodes and six PSE edges are in the table here.
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES
    (951020, 'PSTest',  ARRAY['PSOther']),
    (951021, 'PSOther', ARRAY['PSTest']);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (951020, 951001, 951020, 'PSE'),
    (951021, 951001, 951021, 'PSE');
SELECT pdb_projection_create('ps_test_c',
       '{"node_types":"PSTest","edge_types":"PSE"}'::jsonb) AS node_count;
-- Contract: 8 (951020 and 951021 are outside)
SELECT pdb_projection_edge_count_persistent('ps_test_c') AS e;
-- Contract: 6 (the edges to the outside nodes are not projected)
SELECT pdb_projection_drop('ps_test_c') AS dropped;

-- ----------------------------------------------------------------------------
-- Cleanup
-- ----------------------------------------------------------------------------

SET client_min_messages TO warning;

DELETE FROM pdb_edges WHERE edge_id BETWEEN 951000 AND 951099;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 951000 AND 951099;

-- ============================================================================
-- pdb_graph_project_drop of a projection that was never created
-- ============================================================================
-- The catalog pdb_graph_projections is created with the extension, so it
-- is always there; dropping a name it does not hold returns normally and
-- says so.
SELECT pdb_graph_project_drop('v20_never_created')->>'existed' AS existed_false;

-- ============================================================================
-- A projection's file lives in plexaridb.projection_dir, under a name made
-- from the projection's.  The directory is the server configuration's
-- (it cannot be set in a session, a superuser's included): the server
-- writes and removes files there.  Every path is built from a checked
-- name, so each entry -- pdb_mem_project and pdb_mem_project_drop
-- included -- refuses a name that is not alphanumeric, underscore or
-- dash, and says which character.
-- ============================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS v356_proj;
RESET client_min_messages;
CREATE ROLE v356_proj;
SELECT pdb_grant_tenant_access('v356_proj') IS NOT NULL AS granted;
SET ROLE v356_proj;
SET plexaridb.projection_dir = '/var/tmp';
SHOW plexaridb.projection_dir;
SELECT pdb_mem_project('../../../../tmp/v356_escape', '{}');
SELECT pdb_mem_project_drop('v356/escape');
RESET ROLE;
SELECT pdb_mem_project('v356 bad', '{}');
SET plexaridb.projection_dir = '/tmp';
SHOW plexaridb.projection_dir;
DROP OWNED BY v356_proj;
DROP ROLE v356_proj;

-- ============================================================================
-- A projection belongs to the role that built it.  A name means the
-- caller's own projection: to any other role -- a member, a superuser --
-- the name does not exist -- reading, dropping and writing from it answer as
-- for a missing name -- and that role's own projection of the same name is
-- a different one.  The file is named by database, creator and name, in
-- the server's own directory.  The w434_* roles, the W434* labels and the
-- 9434xxx ids are this section's.
-- ============================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS w434_a;
DROP ROLE IF EXISTS w434_b;
DROP ROLE IF EXISTS w434_none;
DROP ROLE IF EXISTS w434_member;
RESET client_min_messages;
CREATE ROLE w434_a;
CREATE ROLE w434_b;
CREATE ROLE w434_none;
CREATE ROLE w434_member IN ROLE w434_a;
SELECT pdb_grant_tenant_access('w434_a') IS NOT NULL AS a_granted,
       pdb_grant_tenant_access('w434_b') IS NOT NULL AS b_granted,
       pdb_grant_tenant_access('w434_member') IS NOT NULL AS member_granted;
GRANT USAGE ON SCHEMA plexaridb TO w434_none;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9434000 + g, 'W434N', ARRAY['W434N'], jsonb_build_object('id', 9434000 + g)
  FROM generate_series(1, 3) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (9434011, 9434001, 9434002, 'W434E'),
    (9434012, 9434002, 9434003, 'W434E'),
    (9434013, 9434003, 9434001, 'W434E');

-- a builds and reads its own
SET ROLE w434_a;
SELECT (pdb_mem_project('w434p', '{"node_types": "W434N"}'))->>'node_count' AS a_built_nodes;
SELECT count(*) AS a_pagerank_rows FROM pdb_mem_project_pagerank('w434p');
SELECT count(*) AS a_lists_it FROM pdb_mem_project_list() WHERE projection_name = 'w434p';
RESET ROLE;

-- its file: this database, a's oid, the name, in the server's directory
SELECT count(*) AS a_file FROM pg_ls_dir('plexaridb_projections') f
 WHERE f = 'plexaridb_projection_' ||
           (SELECT oid FROM pg_database WHERE datname = current_database()) || '_' ||
           'w434_a'::regrole::oid || '_w434p.bin';

-- a role with no privilege at all: not there (the message a missing name gets)
SET ROLE w434_none;
\set VERBOSITY terse
SELECT count(*) FROM pdb_mem_project_pagerank('w434p');
SELECT count(*) FROM pdb_mem_project_pagerank('w434_never_built');
SELECT pdb_mem_project_stats('w434p');
\set VERBOSITY default
RESET ROLE;

-- b: not there to read, list, drop or write from; b's own of the same name
-- is a different projection
SET ROLE w434_b;
\set VERBOSITY terse
SELECT count(*) FROM pdb_mem_project_pagerank('w434p');
SELECT pdb_mem_project_drop('w434p');
SELECT * FROM pdb_pagerank_write('w434p', 'w434_rank');
\set VERBOSITY default
SELECT count(*) AS b_lists_none FROM pdb_mem_project_list() WHERE projection_name = 'w434p';
SELECT (pdb_mem_project('w434p', '{"node_types": "W434N", "max_nodes": 2}'))->>'node_count' AS b_built_nodes;
SELECT (pdb_mem_project_stats('w434p'))->>'node_count' AS b_reads_its_own;
RESET ROLE;
SET ROLE w434_a;
SELECT (pdb_mem_project_stats('w434p'))->>'node_count' AS a_still_reads_its_own;
RESET ROLE;

-- a name means the caller's own projection only: a member of a, and a
-- superuser, find none by that name; each reads a's as a (SET ROLE)
SET ROLE w434_member;
\set VERBOSITY terse
SELECT pdb_mem_project_stats('w434p');
\set VERBOSITY default
SET ROLE w434_a;
SELECT (pdb_mem_project_stats('w434p'))->>'node_count' AS member_as_a_reads_it;
RESET ROLE;
\set VERBOSITY terse
SELECT pdb_mem_project_stats('w434p');
\set VERBOSITY default
-- the superuser's list, for maintenance, shows every role's
SELECT count(*) >= 2 AS superuser_lists_both FROM pdb_mem_project_list()
 WHERE projection_name = 'w434p';

-- b's write-back never reached a node through a's projection
SELECT count(*) AS no_rank_written FROM pdb_nodes
 WHERE node_type = 'W434N' AND properties ? 'w434_rank';

-- the operator's reclaim is withheld from roles
SELECT has_function_privilege('w434_a', 'pdb_projection_reclaim_orphaned_slots()', 'EXECUTE')
       AS role_may_reclaim;

-- each drops its own
SET ROLE w434_a;
SELECT pdb_mem_project_drop('w434p') AS a_dropped;
RESET ROLE;
SET ROLE w434_b;
SELECT (pdb_mem_project_stats('w434p'))->>'node_count' AS b_after_a_dropped;
SELECT pdb_mem_project_drop('w434p') AS b_dropped;
RESET ROLE;

DELETE FROM pdb_edges WHERE edge_type = 'W434E';
DELETE FROM pdb_nodes WHERE node_type = 'W434N';
SET client_min_messages = warning;
DROP OWNED BY w434_a, w434_b, w434_none, w434_member;
DROP ROLE w434_member;
DROP ROLE w434_a;
DROP ROLE w434_b;
DROP ROLE w434_none;
RESET client_min_messages;
