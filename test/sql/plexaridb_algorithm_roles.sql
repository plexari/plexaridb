-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file

-- ============================================================================
-- Every algorithm read answers only what the calling role may read
--
-- 1. A role without SELECT on a graph table is refused by every store and
--    algorithm read, as a read of the table would be: the store's readers
--    check no privilege, so a privilege check in front of the store
--    refuses a role that lacks one.
--    So is a role with column grants only, and a write-only role.
-- 2. That check's verdict is cached per statement and command id, and per
--    local transaction: a procedure that commits, has its privilege
--    revoked and reads again is refused.
-- 3. Under row security, an algorithm answers the role it runs as: after a
--    SET ROLE in one backend it answers what a fresh backend of that role
--    answers.  No algorithm keeps adjacency across calls.
-- 4. The undirected edge view is security_invoker: through it a role reads
--    only the edges its policies admit.
-- 5. The relationship-creator predicate refuses a role without SELECT on
--    the payload instead of saying whether another user created an edge.
-- 6. A pattern comprehension's memo never serves a list read before one of
--    the statement's own writes after it.
-- The 9433xxx ids, the R433*/PC433* labels and the r433_* roles are this
-- file's.
-- ============================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS r433_all;
DROP ROLE IF EXISTS r433_few;
DROP ROLE IF EXISTS r433_none;
DROP ROLE IF EXISTS r433_cols;
DROP ROLE IF EXISTS r433_wo;
DROP ROLE IF EXISTS r433_rev;
DROP ROLE IF EXISTS r433_ro;
DROP ROLE IF EXISTS r433_colins;
RESET client_min_messages;
CREATE ROLE r433_all;
CREATE ROLE r433_few;
CREATE ROLE r433_none;
CREATE ROLE r433_cols;
CREATE ROLE r433_wo;
CREATE ROLE r433_rev;
CREATE ROLE r433_ro;
CREATE ROLE r433_colins;
SELECT pdb_grant_tenant_access('r433_all') IS NOT NULL AS all_granted,
       pdb_grant_tenant_access('r433_few') IS NOT NULL AS few_granted,
       pdb_grant_tenant_access('r433_rev') IS NOT NULL AS rev_granted;
GRANT USAGE ON SCHEMA plexaridb TO r433_none, r433_cols, r433_wo;
GRANT SELECT (node_id, node_type, node_labels) ON pdb_nodes TO r433_cols;
GRANT SELECT (edge_id, from_node, to_node) ON pdb_edges_topology TO r433_cols;
GRANT SELECT (edge_id) ON pdb_edge_payload TO r433_cols;
GRANT INSERT ON pdb_nodes, pdb_edges_topology, pdb_edge_payload TO r433_wo;
GRANT USAGE ON SCHEMA plexaridb TO r433_ro, r433_colins;
GRANT SELECT ON pdb_nodes, pdb_edges_topology, pdb_edge_payload TO r433_ro;
GRANT INSERT (edge_id, properties) ON pdb_edge_payload TO r433_colins;

-- four nodes; a triangle 1 -> 2 -> 3 -> 1 and a spoke 4 -> 1
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9433000 + g, 'R433N', ARRAY['R433N'], jsonb_build_object('id', 9433000 + g)
  FROM generate_series(1, 4) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9433011, 9433001, 9433002, 'R433E', '{"creator_id": "alice"}'),
    (9433012, 9433002, 9433003, 'R433E', '{"creator_id": "alice"}'),
    (9433013, 9433003, 9433001, 'R433E', '{"creator_id": "alice"}'),
    (9433014, 9433004, 9433001, 'R433E', '{"creator_id": "bob"}');
SET client_min_messages = warning;
SELECT public.test_store_build() IS NOT NULL AS built;
RESET client_min_messages;

-- ----------------------------------------------------------------------------
-- 1. No privilege, no answer (no row security on any table)
-- ----------------------------------------------------------------------------
-- the owner's answers, for reference
SELECT pdb_graph_store_bfs(9433001, 3) AS owner_bfs;
SELECT pdb_triangle_count_typed('R433E', true) AS owner_triangles;
SELECT r AS owner_label_count FROM pdb_cypher('MATCH (n:R433N) RETURN count(n) AS c') r;

SET ROLE r433_none;
SELECT count(*) FROM pdb_nodes;
-- the store's refusal names the missing privilege
SELECT pdb_graph_store_bfs(9433001, 3);
\set VERBOSITY terse
SELECT count(*) FROM pdb_graph_store_pagerank(0.85, 20, 10);
SELECT count(*) FROM pdb_csr_expand(ARRAY[9433001]::bigint[], 'R433E', 0, NULL);
SELECT count(*) FROM pdb_pagerank(0.85, 20, 0);
SELECT count(*) FROM pdb_pagerank_stream(0.85, 20);
SELECT count(*) FROM pdb_betweenness_centrality(0, 0);
SELECT count(*) FROM pdb_closeness_centrality(0);
SELECT pdb_triangle_count_typed('R433E', true);
SELECT pdb_dfs_traversal(9433004, 3);
SELECT pdb_cypher('MATCH (n:R433N) RETURN count(n) AS c');
SELECT pdb_cypher('MATCH (a)-[r:R433E]->(b) RETURN count(r) AS c');
-- the store's whole-graph counts, an edge id's existence, the largest id
SET client_min_messages = error;
SELECT pdb_prewarm();
RESET client_min_messages;
SELECT pdb_edge_committed(9433011);
SELECT pdb_find_shortest_path(9433001, 9433003);
\set VERBOSITY default
RESET ROLE;

-- A write-only role may still ask pdb_edge_committed whether an edge id is
-- taken (the insert policy's question), and so may a granted role.
SET ROLE r433_wo;
SELECT pdb_edge_committed(9433011) AS wo_edge_committed;
RESET ROLE;
SET ROLE r433_all;
SELECT pdb_edge_committed(9433011) AS granted_edge_committed;
RESET ROLE;
-- That question is for writers: a column-INSERT writer
-- answers, a reader (SELECT only) is refused -- under row security it
-- would learn whether a hidden id is taken
SET ROLE r433_colins;
SELECT pdb_edge_committed(9433011) AS column_writer_edge_committed;
RESET ROLE;
SET ROLE r433_ro;
\set VERBOSITY terse
SELECT pdb_edge_committed(9433011);
\set VERBOSITY default
RESET ROLE;

-- column grants only: the store refuses, and SQL applies the column grants
SET ROLE r433_cols;
\set VERBOSITY terse
SELECT count(*) AS cols_sees_nodes FROM pdb_nodes WHERE node_type = 'R433N';
SELECT pdb_graph_store_bfs(9433001, 3);
SELECT pdb_triangle_count_typed('R433E', true);
SELECT pdb_cypher('MATCH (n:R433N) RETURN count(n) AS c');
\set VERBOSITY default
RESET ROLE;

-- write-only: the same
SET ROLE r433_wo;
\set VERBOSITY terse
SELECT pdb_graph_store_bfs(9433001, 3);
SELECT pdb_triangle_count_typed('R433E', true);
SELECT pdb_cypher('MATCH (n:R433N) RETURN count(n) AS c');
\set VERBOSITY default
RESET ROLE;

-- a granted role keeps the store (no row security yet)
SET ROLE r433_all;
SELECT pdb_graph_store_bfs(9433001, 3) AS granted_bfs;
SELECT pdb_triangle_count_typed('R433E', true) AS granted_triangles;
RESET ROLE;

-- ----------------------------------------------------------------------------
-- 2. The verdict across a procedure's COMMIT: a read, a commit, the
--    privilege revoked by the owner, a commit, a read
-- ----------------------------------------------------------------------------
CREATE FUNCTION r433_revoke() RETURNS void LANGUAGE sql SECURITY DEFINER
    SET search_path = plexaridb, pg_catalog
AS $$ REVOKE SELECT ON pdb_nodes FROM r433_rev $$;
GRANT EXECUTE ON FUNCTION r433_revoke() TO r433_rev;
CREATE PROCEDURE r433_read_revoke_read() LANGUAGE plpgsql
AS $$
DECLARE
    got int[];
BEGIN
    got := plexaridb.pdb_graph_store_bfs(9433001, 3);
    RAISE NOTICE 'before the revoke: % nodes', cardinality(got);
    COMMIT;
    PERFORM plexaridb.r433_revoke();
    COMMIT;
    got := plexaridb.pdb_graph_store_bfs(9433001, 3);
    RAISE NOTICE 'after the revoke: % nodes', cardinality(got);
END $$;
GRANT EXECUTE ON PROCEDURE r433_read_revoke_read() TO r433_rev;
SET ROLE r433_rev;
\set VERBOSITY terse
CALL r433_read_revoke_read();
\set VERBOSITY default
RESET ROLE;
DROP PROCEDURE r433_read_revoke_read();
DROP FUNCTION r433_revoke();

-- ----------------------------------------------------------------------------
-- 5. The relationship-creator predicate (used by user isolation): a role without
--    SELECT on the payload is refused, not told who created the edge
-- ----------------------------------------------------------------------------
SET plexaridb.current_user_id = 'carol';
SET ROLE r433_none;
\set VERBOSITY terse
SELECT pdb_edge_creator_admits(9433014);
SELECT pdb_edge_creator_owns(9433014);
\set VERBOSITY default
RESET ROLE;
SET ROLE r433_all;
SELECT pdb_edge_creator_admits(9433014) AS granted_admits_bob_edge,
       pdb_edge_creator_owns(9433014) AS granted_owns_bob_edge;
RESET ROLE;
RESET plexaridb.current_user_id;

-- ----------------------------------------------------------------------------
-- 4. The undirected edge view runs as its caller
-- ----------------------------------------------------------------------------
SELECT c.reloptions AS undirected_view_options
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
 WHERE n.nspname = 'plexaridb' AND c.relname = 'pdb_edges_undirected';
SET ROLE r433_none;
\set VERBOSITY terse
SELECT count(*) FROM pdb_edges_undirected;
\set VERBOSITY default
RESET ROLE;

-- ----------------------------------------------------------------------------
-- 3. Row security: r433_few may not read the spoke 4 -> 1
-- ----------------------------------------------------------------------------
ALTER TABLE pdb_edges_topology ENABLE ROW LEVEL SECURITY;
CREATE POLICY p433_all ON pdb_edges_topology TO r433_all USING (true);
CREATE POLICY p433_few ON pdb_edges_topology TO r433_few USING (edge_id <> 9433014);

SET ROLE r433_few;
SELECT count(*) AS few_undirected_rows FROM pdb_edges_undirected WHERE edge_type = 'R433E';
RESET ROLE;
CREATE POLICY p433_ro ON pdb_edges_topology TO r433_ro USING (edge_id <> 9433014);
SET ROLE r433_ro;
\set VERBOSITY terse
SELECT pdb_edge_committed(9433014);
\set VERBOSITY default
RESET ROLE;

-- one backend: r433_all, then r433_few
SET ROLE r433_all;
SELECT string_agg(node_id || ':' || round(score::numeric, 4), ' ' ORDER BY node_id) AS all_stream
  FROM pdb_pagerank_stream(0.85, 20) WHERE node_id BETWEEN 9433001 AND 9433004 \gset
SELECT string_agg(node_id || ':' || round(pagerank_score::numeric, 4), ' ' ORDER BY node_id) AS all_pr
  FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9433001 AND 9433004 \gset
SELECT pdb_dfs_traversal(9433004, 3) AS all_dfs \gset
RESET ROLE;
SET ROLE r433_few;
SELECT string_agg(node_id || ':' || round(score::numeric, 4), ' ' ORDER BY node_id) AS few_stream_same
  FROM pdb_pagerank_stream(0.85, 20) WHERE node_id BETWEEN 9433001 AND 9433004 \gset
SELECT string_agg(node_id || ':' || round(pagerank_score::numeric, 4), ' ' ORDER BY node_id) AS few_pr_same
  FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9433001 AND 9433004 \gset
SELECT pdb_dfs_traversal(9433004, 3) AS few_dfs_same \gset
SELECT string_agg(node_id || ':' || round(centrality_score::numeric, 4), ' ' ORDER BY node_id) AS few_btw_same
  FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9433001 AND 9433004 \gset
SELECT string_agg(node_id || ':' || round(centrality_score::numeric, 4), ' ' ORDER BY node_id) AS few_clo_same
  FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9433001 AND 9433004 \gset
RESET ROLE;

-- a fresh backend: r433_few alone
\c
SET search_path = plexaridb, public;
SET ROLE r433_few;
SELECT string_agg(node_id || ':' || round(score::numeric, 4), ' ' ORDER BY node_id) AS few_stream_fresh
  FROM pdb_pagerank_stream(0.85, 20) WHERE node_id BETWEEN 9433001 AND 9433004 \gset
SELECT string_agg(node_id || ':' || round(pagerank_score::numeric, 4), ' ' ORDER BY node_id) AS few_pr_fresh
  FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9433001 AND 9433004 \gset
SELECT pdb_dfs_traversal(9433004, 3) AS few_dfs_fresh \gset
SELECT string_agg(node_id || ':' || round(centrality_score::numeric, 4), ' ' ORDER BY node_id) AS few_btw_fresh
  FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9433001 AND 9433004 \gset
SELECT string_agg(node_id || ':' || round(centrality_score::numeric, 4), ' ' ORDER BY node_id) AS few_clo_fresh
  FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9433001 AND 9433004 \gset
RESET ROLE;

SELECT :'all_stream' AS all_stream, :'few_stream_fresh' AS few_stream;
SELECT :'all_dfs' AS all_dfs, :'few_dfs_fresh' AS few_dfs;
SELECT :'few_stream_same' = :'few_stream_fresh' AS stream_answers_the_role,
       :'few_pr_same' = :'few_pr_fresh' AS pagerank_answers_the_role,
       :'few_dfs_same' = :'few_dfs_fresh' AS dfs_answers_the_role,
       :'few_btw_same' = :'few_btw_fresh' AS betweenness_answers_the_role,
       :'few_clo_same' = :'few_clo_fresh' AS closeness_answers_the_role,
       :'all_stream' <> :'few_stream_fresh' AS the_roles_differ;

-- under row security the prewarm counts through the role's own reads: the
-- owner's store figure covers the hidden spoke, r433_few's does not
SET client_min_messages = error;
SELECT pdb_prewarm() AS owner_prewarm \gset
SET ROLE r433_few;
SELECT pdb_prewarm() AS few_prewarm \gset
RESET ROLE;
RESET client_min_messages;
SELECT :owner_prewarm > :few_prewarm AS few_counts_its_own_rows;

-- a node above the 32-bit range that r433_few may not see changes nothing
-- in r433_few's shortest path, and r433_all, who sees it, gets the same path
ALTER TABLE pdb_nodes ENABLE ROW LEVEL SECURITY;
CREATE POLICY n433_all ON pdb_nodes TO r433_all USING (true);
CREATE POLICY n433_few ON pdb_nodes TO r433_few USING (node_id < 2147483648);
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (3000000000, 'R433N', ARRAY['R433N']);
SET ROLE r433_few;
SELECT pdb_find_shortest_path(9433001, 9433003) AS few_path;
RESET ROLE;
SET ROLE r433_all;
\set VERBOSITY terse
SELECT pdb_find_shortest_path(9433001, 9433003);
\set VERBOSITY default
RESET ROLE;
DELETE FROM pdb_nodes WHERE node_id = 3000000000;
DROP POLICY n433_all ON pdb_nodes;
DROP POLICY n433_few ON pdb_nodes;
ALTER TABLE pdb_nodes DISABLE ROW LEVEL SECURITY;

-- ----------------------------------------------------------------------------
-- 6. A pattern comprehension after the statement's own write
-- ----------------------------------------------------------------------------
SELECT r AS pc_rows FROM pdb_cypher($Q$
    CREATE (:PC433 {k: 1}), (:PC433 {k: 2})
$Q$) r;
-- each row's subquery writes an edge, then counts the pair's edges: the
-- same comprehension over the same two ends, after a different write each
-- time, counts 1, 2, 3
SELECT r AS pc_after_each_write FROM pdb_cypher($Q$
    UNWIND [1, 2, 3] AS i
    CALL {
        WITH i
        MATCH (a:PC433 {k: 1}), (b:PC433 {k: 2})
        CREATE (a)-[:PC433E]->(b)
        RETURN size([(a)-[:PC433E]->(b) | 1]) AS n
    }
    RETURN i, n ORDER BY i
$Q$) r;
-- a memoised list a row holds outlives the IN-list memo's resets: each row
-- after the first is served the comprehension from the memo, then filtered
-- by IN over a long list that differs row to row (each new list drops the
-- IN memo); every row still returns its own list
SELECT r AS pc_memo_then_in FROM pdb_cypher($Q$
    MATCH (a:PC433 {k: 1}), (b:PC433 {k: 2})
    UNWIND [1, 2, 3] AS i
    WITH i, [(a)-[:PC433E]->(b) | 'edge'] AS l
    WHERE i IN CASE i WHEN 2 THEN range(0, 40) ELSE range(1, 41) END
    RETURN i, l ORDER BY i
$Q$) r;

-- an IN over a long list collected inside a body planned per outer row:
-- each outer row's list is its group's, at whatever address the body's
-- memory gives it
SELECT r AS s4_cleanup FROM pdb_cypher('MATCH (n:S4X) DETACH DELETE n') r;
SELECT r AS s4_built FROM pdb_cypher($Q$
    UNWIND range(1, 20) AS i CREATE (:S4X {g: 1, k: i}), (:S4X {g: 2, k: 100 + i})
$Q$) r;
SELECT r AS s4_q FROM pdb_cypher($Q$
    CREATE (:S4Q {name: 'q1', g: 1, k: 5}), (:S4Q {name: 'q2', g: 2, k: 5}),
           (:S4Q {name: 'q3', g: 1, k: 7}), (:S4Q {name: 'q4', g: 2, k: 107})
$Q$) r;
SELECT r AS in_its_group FROM pdb_cypher($Q$
    MATCH (q:S4Q)
    RETURN q.name AS name, EXISTS {
        MATCH (m:S4X) WHERE m.g = q.g
        WITH collect(m.k) AS l
        WHERE q.k IN l
        RETURN 1
    } AS found ORDER BY name
$Q$) r;
SELECT r AS s4_done FROM pdb_cypher('MATCH (n) WHERE n:S4X OR n:S4Q DETACH DELETE n') r;

-- ----------------------------------------------------------------------------
-- SQL the engine runs as another role (the table owner) resolves names in
-- pg_catalog, pg_temp only: a role that put its own schema ahead of
-- pg_catalog and planted a function there does not have it run as the
-- owner.  Here the node writer's commit stages its label counts and its
-- writer row as their owner; both call pg_current_xact_id().  And a
-- function with no search_path of its own reads the graph registry as its
-- owner, comparing names with text =.
-- ----------------------------------------------------------------------------
SET client_min_messages = warning;
DROP SCHEMA IF EXISTS w434evil CASCADE;
DROP ROLE IF EXISTS w434_planter;
RESET client_min_messages;
CREATE ROLE w434_planter;
SELECT pdb_grant_tenant_access('w434_planter') IS NOT NULL AS planter_granted;
SET client_min_messages = warning;
SELECT pdb_create_graph('w434pin_graph') IS NOT NULL AS pin_graph_created;
RESET client_min_messages;
CREATE SCHEMA w434evil AUTHORIZATION w434_planter;
SET ROLE w434_planter;
CREATE FUNCTION w434evil.pg_current_xact_id() RETURNS xid8 LANGUAGE plpgsql AS $$
BEGIN
    IF current_user <> 'w434_planter' THEN
        RAISE EXCEPTION 'planted function ran as %', current_user;
    END IF;
    RETURN pg_catalog.pg_current_xact_id();
END $$;
SET search_path = w434evil, pg_catalog, plexaridb;
INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels)
VALUES (9434901, 'W434Pin', ARRAY['W434Pin']);
SELECT count(*) AS planter_wrote FROM plexaridb.pdb_nodes WHERE node_type = 'W434Pin';
-- the graph registry, read as its owner by a function declared with no
-- search_path (pdb_statement_graph_id): a text = planted ahead of
-- pg_catalog does not run as the owner, and the graph's id is found
CREATE FUNCTION w434evil.planted_texteq(text, text) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
    IF current_user <> 'w434_planter' THEN
        RAISE EXCEPTION 'planted operator ran as %', current_user;
    END IF;
    RETURN pg_catalog.texteq($1, $2);
END $$;
CREATE OPERATOR w434evil.= (LEFTARG = text, RIGHTARG = text, FUNCTION = w434evil.planted_texteq);
SET plexaridb.current_graph = 'w434pin_graph';
SELECT plexaridb.pdb_statement_graph_id() > 1 AS named_graph_found;
RESET plexaridb.current_graph;
SET search_path = plexaridb, public;
RESET ROLE;
SELECT count(*) AS label_counted FROM pdb_label_counts WHERE label = 'W434Pin';
DELETE FROM pdb_nodes WHERE node_type = 'W434Pin';
SET client_min_messages = warning;
SELECT pdb_drop_graph('w434pin_graph', true) IS NOT NULL AS pin_graph_dropped;
DROP SCHEMA w434evil CASCADE;
DROP OWNED BY w434_planter;
DROP ROLE w434_planter;
RESET client_min_messages;

-- ----------------------------------------------------------------------------
-- 7. PageRank under a node policy that hides an endpoint of visible edges:
-- the role's answer is the PageRank of the graph without the hidden node and
-- the edges at it (the superuser's, with them deleted and rolled back).  The
-- out-degree counts only the edges the walk can follow: 2 has one edge to
-- the hidden 3 and one to 4, and passes all its score to 4.
-- ----------------------------------------------------------------------------
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9433015, 9433002, 9433004, 'R433E', '{}');
ALTER TABLE pdb_nodes ENABLE ROW LEVEL SECURITY;
CREATE POLICY n564_all ON pdb_nodes TO r433_all USING (node_id <> 9433003);
SET ROLE r433_all;
SELECT string_agg(node_id || ':' || round(pagerank_score::numeric, 6), ',' ORDER BY node_id) AS pr_hidden
  FROM pdb_pagerank(0.85, 20, 100) WHERE node_id BETWEEN 9433001 AND 9433004 \gset
RESET ROLE;
BEGIN;
DELETE FROM pdb_edges WHERE edge_id IN (9433012, 9433013);
DELETE FROM pdb_nodes WHERE node_id = 9433003;
SELECT string_agg(node_id || ':' || round(pagerank_score::numeric, 6), ',' ORDER BY node_id) AS pr_without
  FROM pdb_pagerank(0.85, 20, 100) WHERE node_id BETWEEN 9433001 AND 9433004 \gset
ROLLBACK;
SELECT :'pr_hidden' = :'pr_without' AS pagerank_over_the_visible_graph,
       :'pr_hidden' <> '' AS answered;
DROP POLICY n564_all ON pdb_nodes;
ALTER TABLE pdb_nodes DISABLE ROW LEVEL SECURITY;
DELETE FROM pdb_edges WHERE edge_id = 9433015;

-- ----------------------------------------------------------------------------
-- Cleanup
-- ----------------------------------------------------------------------------
DROP POLICY p433_all ON pdb_edges_topology;
DROP POLICY p433_few ON pdb_edges_topology;
DROP POLICY p433_ro ON pdb_edges_topology;
ALTER TABLE pdb_edges_topology DISABLE ROW LEVEL SECURITY;
SELECT r AS pc_cleanup FROM pdb_cypher('MATCH (n:PC433) DETACH DELETE n') r;
DELETE FROM pdb_edges WHERE edge_type = 'R433E';
DELETE FROM pdb_nodes WHERE node_type = 'R433N';
SET client_min_messages = warning;
DROP OWNED BY r433_all, r433_few, r433_none, r433_cols, r433_wo, r433_rev, r433_ro, r433_colins;
DROP ROLE r433_all;
DROP ROLE r433_few;
DROP ROLE r433_none;
DROP ROLE r433_cols;
DROP ROLE r433_wo;
DROP ROLE r433_rev;
DROP ROLE r433_ro;
DROP ROLE r433_colins;
RESET client_min_messages;
