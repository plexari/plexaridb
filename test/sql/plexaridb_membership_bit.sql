-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Default-graph membership as a bit on the entity row, the one source of
-- truth for default-graph visibility, unscoping and collection.
--
-- The default graph's membership is pdb_nodes.in_default /
-- pdb_edges.in_default; the junction tables hold named-graph rows only.
-- Pinned here: the insert hooks set the bit from the advisory graph_id
-- (nodes) and from the endpoints (edges) through every write path; the
-- junctions refuse a graph-1 row; the membership primitives flip the bit
-- and carry incident edges; DELETE in the default graph counts entities
-- and garbage-collects on the positive predicate; the diagnostic, the
-- backfill and the one-time migration read the bit.
-- ============================================================================
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET search_path = plexaridb, public, pg_catalog;

-- ----------------------------------------------------------------------------
-- 0. One graph: a row taken out of the default graph while pdb_graphs holds
--    only the default graph is gone from every read.  Reads skip the
--    membership filter only while no row has ever left the default graph
--    (the pdb_default_graph_partial marker); a rolled-back removal leaves
--    no marker.  Runs before this file creates its named graphs.
-- ----------------------------------------------------------------------------
SELECT count(*) AS graphs FROM pdb_graphs;
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT id, 'V156One', ARRAY['V156One'] FROM generate_series(915501, 915504) id;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (915511, 915501, 915502, 'V156OR'), (915512, 915501, 915503, 'V156OR'),
    (915513, 915501, 915504, 'V156OR'), (915514, 915502, 915503, 'V156OR');
SELECT public.test_store_build() IS NOT NULL AS built;
SELECT count(*) AS marker FROM pdb_default_graph_partial;

CREATE FUNCTION pg_temp.v156_one_reads()
RETURNS TABLE (read_name text, answer bigint)
LANGUAGE sql AS $$
    SELECT 'cypher nodes', count(*)
      FROM pdb_cypher('MATCH (n:V156One) RETURN n.id AS id', '{}'::jsonb)
    UNION ALL
    SELECT 'cypher edges', count(*)
      FROM pdb_cypher('MATCH (:V156One)-[r:V156OR]->(:V156One) RETURN r', '{}'::jsonb)
    UNION ALL
    SELECT 'cypher count', (SELECT (r ->> 'n')::bigint
      FROM pdb_cypher('MATCH (:V156One)-[r:V156OR]->() RETURN count(r) AS n', '{}'::jsonb) r)
    UNION ALL
    SELECT 'bfs from 915501', count(*)
      FROM unnest(pdb_bfs_traversal(915501, 2, 'outgoing')) x
    UNION ALL
    SELECT 'bfs from 915502', count(*)
      FROM unnest(pdb_bfs_traversal(915502, 2, 'both')) x
$$;
SELECT * FROM pg_temp.v156_one_reads();

-- A removal rolled back: hidden inside its transaction, back after it, no
-- marker left.
BEGIN;
SELECT pdb_remove_node_from_graph(915504, 'default') IS NOT NULL AS removed;
SELECT * FROM pg_temp.v156_one_reads();
ROLLBACK;
SELECT count(*) AS marker FROM pdb_default_graph_partial;
SELECT * FROM pg_temp.v156_one_reads();

-- One top-level statement that reads, removes and reads again: the reads
-- after the removal filter it.
BEGIN;
DO $$
DECLARE
    c0 bigint; c1 bigint; b0 bigint; b1 bigint;
BEGIN
    SELECT count(*) INTO c0 FROM pdb_cypher('MATCH (n:V156One) RETURN n.id AS id', '{}'::jsonb);
    SELECT count(*) INTO b0 FROM unnest(pdb_bfs_traversal(915501, 2, 'outgoing'));
    PERFORM pdb_remove_node_from_graph(915504, 'default');
    SELECT count(*) INTO c1 FROM pdb_cypher('MATCH (n:V156One) RETURN n.id AS id', '{}'::jsonb);
    SELECT count(*) INTO b1 FROM unnest(pdb_bfs_traversal(915501, 2, 'outgoing'));
    RAISE NOTICE 'one statement: cypher % -> %, bfs % -> %', c0, c1, b0, b1;
END $$;
ROLLBACK;

-- A departure rolled back to a savepoint takes its marker with it; a later
-- departure in the same transaction writes it again.
BEGIN;
SAVEPOINT s1;
SELECT pdb_remove_node_from_graph(915504, 'default') IS NOT NULL AS removed;
ROLLBACK TO SAVEPOINT s1;
SELECT count(*) AS marker FROM pdb_default_graph_partial;
UPDATE pdb_edges SET in_default = false WHERE edge_id = 915514;
SELECT count(*) AS marker FROM pdb_default_graph_partial;
SELECT * FROM pg_temp.v156_one_reads();
ROLLBACK;
SELECT count(*) AS marker FROM pdb_default_graph_partial;

-- The node through the membership primitive, an edge through a direct
-- UPDATE of the bit: both gone from every read, store built or not.
SELECT pdb_remove_node_from_graph(915504, 'default') IS NOT NULL AS removed;
SELECT count(*) AS marker FROM pdb_default_graph_partial;
SELECT * FROM pg_temp.v156_one_reads();
UPDATE pdb_edges SET in_default = false WHERE edge_id = 915514;
SELECT * FROM pg_temp.v156_one_reads();
SELECT public.test_store_build() IS NOT NULL AS built;
SELECT * FROM pg_temp.v156_one_reads();
SELECT count(*) AS graphs FROM pdb_graphs;

-- The marker is the extension's: a role without the owner's rights may
-- neither write nor clear it.
SET client_min_messages TO warning;
DROP ROLE IF EXISTS v156_one_reader;
CREATE ROLE v156_one_reader;
SET client_min_messages TO notice;
SET ROLE v156_one_reader;
DO $$
BEGIN
    DELETE FROM plexaridb.pdb_default_graph_partial;
    RAISE NOTICE 'marker cleared by a plain role';
EXCEPTION WHEN insufficient_privilege THEN
    RAISE NOTICE 'marker refused to a plain role';
END $$;
RESET ROLE;
DROP ROLE v156_one_reader;

DELETE FROM pdb_edges WHERE edge_type = 'V156OR';
DELETE FROM pdb_nodes WHERE node_type = 'V156One';

-- A catalog delete that leaves only the default graph clears the marker
-- when no row is outside the default graph, and keeps it while one is.
SELECT count(*) AS marker FROM pdb_default_graph_partial;
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
VALUES (915505, 'V156One', ARRAY['V156One']);
SELECT pdb_remove_node_from_graph(915505, 'default') IS NOT NULL AS removed;
SET client_min_messages TO warning;
SELECT pdb_create_graph('v156_tmp') > 1 AS tmp_created;
SET client_min_messages TO notice;
SELECT pdb_drop_graph('v156_tmp');
SELECT count(*) AS marker_kept_for_orphan FROM pdb_default_graph_partial;
SELECT count(*) AS orphan_hidden
  FROM pdb_cypher('MATCH (n:V156One) RETURN n', '{}'::jsonb);
DELETE FROM pdb_nodes WHERE node_type = 'V156One';
SET client_min_messages TO warning;
SELECT pdb_create_graph('v156_tmp') > 1 AS tmp_created;
SET client_min_messages TO notice;
DELETE FROM pdb_graphs WHERE graph_name = 'v156_tmp';
SELECT count(*) AS marker_cleared FROM pdb_default_graph_partial;

-- A delete in the default graph deletes its rows while the catalog holds
-- only the default graph, whatever invalidation reaches the backend
-- between them: the readers' cache answers no after one (it filters), and
-- a delete that took that no for a named graph would remove the rows'
-- membership instead, and record a departure for good.  Here a trigger
-- sends the invalidation on every node row the statement deletes.
CREATE FUNCTION public.v618_invalidate_catalog() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    UPDATE plexaridb.pdb_graphs SET graph_name = graph_name WHERE false;
    RETURN OLD;
END $$;
CREATE TRIGGER v618_invalidate_catalog BEFORE DELETE ON pdb_nodes
    FOR EACH ROW EXECUTE FUNCTION public.v618_invalidate_catalog();
SELECT count(*) AS created FROM pdb_cypher(
    'UNWIND range(1, 4) AS k CREATE (a:V618Del {k: k})-[:V618R]->(b:V618Del {k: k + 10}) RETURN a', '{}'::jsonb);
SELECT count(*) AS deleted FROM pdb_cypher('MATCH (n:V618Del) DETACH DELETE n', '{}'::jsonb);
DROP TRIGGER v618_invalidate_catalog ON pdb_nodes;
DROP FUNCTION public.v618_invalidate_catalog();
SELECT count(*) AS rows_left FROM pdb_nodes WHERE node_type = 'V618Del';
SELECT count(*) AS marker_after_delete FROM pdb_default_graph_partial;
SELECT default_graph_partial FROM pdb_graph_store_health();
SELECT public.test_store_build() IS NOT NULL AS built;
SELECT pdb_graph_store_info() LIKE '%, default_graph=whole' AS info_whole;

-- A departure is reported, and recovered on demand once its row is gone;
-- a store build leaves the marker to that function.
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
VALUES (961801, 'V618Away', ARRAY['V618Away']);
SELECT pdb_remove_node_from_graph(961801, 'default') IS NOT NULL AS removed;
SELECT default_graph_partial FROM pdb_graph_store_health();
SELECT pdb_graph_store_info() LIKE '%, default_graph=partial' AS info_partial;
SELECT pdb_default_graph_rederive() AS whole_with_the_row_away;
DELETE FROM pdb_nodes WHERE node_type = 'V618Away';
SELECT public.test_store_build() IS NOT NULL AS built;
SELECT count(*) AS marker_after_build FROM pdb_default_graph_partial;
SELECT pdb_default_graph_rederive() AS whole_once_it_is_gone;
SELECT default_graph_partial FROM pdb_graph_store_health();

-- A named graph made earlier in the same statement is seen by the delete
-- after it: the row it holds is not deleted, only taken out of the default
-- graph.  The delete before the graph is made deletes its row outright.
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT id, 'V618Same', ARRAY['V618Same'] FROM generate_series(961821, 961822) id;
SET client_min_messages TO warning;
DO $$
BEGIN
    PERFORM pdb_cypher('MATCH (n:V618Same) WHERE id(n) = 961821 DELETE n', '{}'::jsonb);
    PERFORM pdb_create_graph('v618_same');
    PERFORM pdb_add_node_to_graph(961822, 'v618_same');
    PERFORM pdb_cypher('MATCH (n:V618Same) DELETE n', '{}'::jsonb);
END $$;
SET client_min_messages TO notice;
SELECT node_id, in_default,
       pdb_node_in_graph_id(node_id, (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'v618_same')) AS in_named
  FROM pdb_nodes WHERE node_type = 'V618Same' ORDER BY node_id;
SELECT pdb_drop_graph('v618_same');
DELETE FROM pdb_nodes WHERE node_type = 'V618Same';
SELECT pdb_default_graph_rederive() AS whole_after_the_named_graph;
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT pdb_default_graph_rederive();
ROLLBACK;

-- The re-derive reads both tables without applying a policy, so row
-- security cannot hide a departed row from it: under user isolation, which
-- forces row security on the tables, a marker-owning plain role keeps the
-- marker while a departed row exists, and clears it once none does.  The
-- owner is a superuser in an ordinary install, so the test hands the marker
-- to a plain role for the duration.
BEGIN;
SET client_min_messages TO warning;
DROP ROLE IF EXISTS v618_marker_owner;
CREATE ROLE v618_marker_owner;
GRANT USAGE ON SCHEMA plexaridb TO v618_marker_owner;
GRANT SELECT ON pdb_graphs TO v618_marker_owner;
ALTER TABLE pdb_default_graph_partial OWNER TO v618_marker_owner;
SELECT pdb_enable_user_isolation() IS NOT NULL AS user_isolation_on;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (961871, 'V619Hidden', ARRAY['V619Hidden'], '{"creator_id": "bob"}');
UPDATE pdb_nodes SET in_default = false WHERE node_id = 961871;
SET client_min_messages TO notice;
SELECT count(*) AS marker_set FROM pdb_default_graph_partial;
SELECT pdb_default_graph_rederive() AS whole_with_a_departed_row;
SELECT count(*) AS marker_kept FROM pdb_default_graph_partial;
DELETE FROM pdb_nodes WHERE node_id = 961871;
SELECT pdb_default_graph_rederive() AS whole_without_one;
SELECT count(*) AS marker_cleared FROM pdb_default_graph_partial;
ROLLBACK;

-- A caller that row security restricts deletes through the UPDATE of the
-- default membership even in a single-graph database, so the UPDATE
-- policies and the tenant guard's update rules still govern its deletes.
-- A row that is collected right after its departure needs no marker, so
-- deleting her own node, a relationship of hers alone, and a node with a
-- self-loop leaves the marker empty and the health column false.  A node
-- holding a relationship that is not hers is refused with the update
-- rule's message, not the delete rule's.
BEGIN;
SET client_min_messages TO warning;
DROP ROLE IF EXISTS v618_tenant;
CREATE ROLE v618_tenant;
SELECT pdb_grant_tenant_access('v618_tenant') IS NOT NULL AS tenant_granted;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (961851, 'V618Ten', ARRAY['V618Ten'], '{"i": 1, "creator_id": "alice"}'),
    (961852, 'V618Ten', ARRAY['V618Ten'], '{"i": 2, "creator_id": "alice"}'),
    (961853, 'V618Ten', ARRAY['V618Ten'], '{"i": 3, "creator_id": "alice"}'),
    (961854, 'V618Ten', ARRAY['V618Ten'], '{"i": 4, "creator_id": "alice"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (961861, 961851, 961852, 'V618TenR', '{"creator_id": "alice"}'),
    (961862, 961853, 961852, 'V618TenR', '{}'),
    (961863, 961852, 961854, 'V618TenS', '{"creator_id": "alice"}'),
    (961864, 961854, 961854, 'V618TenL', '{"creator_id": "alice"}');
SELECT pdb_enable_user_isolation() IS NOT NULL AS tenant_isolation_on;
SET client_min_messages TO notice;
SET plexaridb.current_user_id = 'alice';
SET ROLE v618_tenant;
SELECT count(*) AS tenant_deleted
  FROM pdb_cypher($Q$MATCH (n:V618Ten {i: 1}) DETACH DELETE n$Q$);
SELECT count(*) AS tenant_deleted_relationship
  FROM pdb_cypher($Q$MATCH ()-[r:V618TenS]->() DELETE r$Q$);
SELECT count(*) AS tenant_deleted_self_loop
  FROM pdb_cypher($Q$MATCH (n:V618Ten {i: 4}) DETACH DELETE n$Q$);
RESET ROLE;
SELECT count(*) AS departure_marker FROM pdb_default_graph_partial;
SELECT default_graph_partial FROM pdb_graph_store_health();
SELECT node_id, in_default FROM pdb_nodes
 WHERE node_type = 'V618Ten' ORDER BY node_id;
SELECT edge_id, in_default FROM pdb_edges_topology
 WHERE edge_id BETWEEN 961861 AND 961864 ORDER BY edge_id;
SET ROLE v618_tenant;
\set VERBOSITY terse
SELECT * FROM pdb_cypher($Q$MATCH (n:V618Ten {i: 3}) DETACH DELETE n$Q$);
\set VERBOSITY default
ROLLBACK;
RESET plexaridb.current_user_id;

-- The user-visible half: a tenant's delete of her own rows leaves the store
-- tiers to every reader they serve.  Under user isolation a restricted
-- tenant reads through SQL, never a tier, so the readers a marker would
-- withdraw a tier from are the unrestricted ones (the owner, a superuser, a
-- role that bypasses row security).  The superuser's hop is served by a
-- tier before her delete and after it, in the delete's own transaction (the
-- tier-hit counter moves both times), and stops being served once a marker
-- is in place.
SET client_min_messages TO warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (961903, 'V619Tier', ARRAY['V619Tier'], '{"k": 3}'),
    (961904, 'V619Tier', ARRAY['V619Tier'], '{"k": 4}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (961912, 961903, 961904, 'V619TierK');
SELECT public.test_store_build() IS NOT NULL AS built;
BEGIN;
DROP ROLE IF EXISTS v618_tenant;
CREATE ROLE v618_tenant;
SELECT pdb_grant_tenant_access('v618_tenant') IS NOT NULL AS tenant_granted;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (961901, 'V619Tier', ARRAY['V619Tier'], '{"k": 1, "creator_id": "alice"}'),
    (961902, 'V619Tier', ARRAY['V619Tier'], '{"k": 2, "creator_id": "alice"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (961911, 961901, 961902, 'V619TierK', '{"creator_id": "alice"}');
SELECT pdb_enable_user_isolation() IS NOT NULL AS tenant_isolation_on;
SET client_min_messages TO notice;
SET plexaridb.exec_native_chain = off;
\set v619_hop 'MATCH (a)-[:V619TierK]->(b:V619Tier) WHERE id(a) = 961903 RETURN b.k AS k'
SELECT pdb_gai_stats_hits() AS v619_g0 \gset
SELECT r AS hop_before FROM pdb_cypher(:'v619_hop') r;
SELECT pdb_gai_stats_hits() - :v619_g0 > 0 AS tier_served_before;
SET plexaridb.current_user_id = 'alice';
SET ROLE v618_tenant;
SELECT count(*) AS tenant_deleted
  FROM pdb_cypher($Q$MATCH (n:V619Tier {k: 1}) DETACH DELETE n$Q$);
RESET ROLE;
RESET plexaridb.current_user_id;
SELECT count(*) AS marker FROM pdb_default_graph_partial;
SELECT pdb_gai_stats_hits() AS v619_g0 \gset
SELECT r AS hop_after FROM pdb_cypher(:'v619_hop') r;
SELECT pdb_gai_stats_hits() - :v619_g0 > 0 AS tier_served_after;
INSERT INTO pdb_default_graph_partial VALUES (1);
SELECT pdb_gai_stats_hits() AS v619_g0 \gset
SELECT r AS hop_with_marker FROM pdb_cypher(:'v619_hop') r;
SELECT pdb_gai_stats_hits() - :v619_g0 > 0 AS tier_served_with_marker;
ROLLBACK;
RESET plexaridb.exec_native_chain;
SET client_min_messages TO warning;
DELETE FROM pdb_edges WHERE edge_type = 'V619TierK';
DELETE FROM pdb_nodes WHERE node_type = 'V619Tier';
SET client_min_messages TO notice;

-- A tenant's delete of her own node that a named graph still holds: the
-- node stays in the named graph, outside the default graph, and the marker
-- is recorded.
BEGIN;
SET client_min_messages TO warning;
DROP ROLE IF EXISTS v618_tenant;
CREATE ROLE v618_tenant;
SELECT pdb_grant_tenant_access('v618_tenant') IS NOT NULL AS tenant_granted;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (961921, 'V619TenHeld', ARRAY['V619TenHeld'], '{"creator_id": "alice"}');
SELECT pdb_create_graph('v619_ten_held') > 1 AS held_graph;
SELECT pdb_add_node_to_graph(961921, 'v619_ten_held') IS NOT NULL AS held;
SELECT pdb_enable_user_isolation() IS NOT NULL AS tenant_isolation_on;
SET client_min_messages TO notice;
SET plexaridb.current_user_id = 'alice';
SET ROLE v618_tenant;
SELECT count(*) AS tenant_deleted FROM pdb_cypher($Q$MATCH (n:V619TenHeld) DELETE n$Q$);
RESET ROLE;
RESET plexaridb.current_user_id;
SELECT count(*) AS marker_for_tenant_held_node FROM pdb_default_graph_partial;
SELECT node_id, in_default,
       pdb_node_in_graph_id(node_id, (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'v619_ten_held')) AS in_named
  FROM pdb_nodes WHERE node_type = 'V619TenHeld';
ROLLBACK;

-- A tenant cannot set the marker with a write that is not a delete.  In a
-- single-graph database each route below runs as a tenant under user
-- isolation, in a savepoint: a route that would leave the tenant's row in
-- no graph is refused, and every other one is contained.  The marker is
-- read after each.
BEGIN;
SET client_min_messages TO warning;
DROP ROLE IF EXISTS v618_tenant;
CREATE ROLE v618_tenant;
SELECT pdb_grant_tenant_access('v618_tenant') IS NOT NULL AS tenant_granted;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (962101, 'V620Route', ARRAY['V620Route'], '{"i": 1, "creator_id": "alice"}'),
    (962102, 'V620Route', ARRAY['V620Route'], '{"i": 2, "creator_id": "alice"}'),
    (962103, 'V620Route', ARRAY['V620Route'], '{"i": 3, "creator_id": "alice"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (962111, 962101, 962102, 'V620RouteK', '{"creator_id": "alice"}'),
    (962112, 962102, 962103, 'V620RouteK', '{"creator_id": "alice"}'),
    (962113, 962103, 962101, 'V620RouteK', '{"creator_id": "alice"}');
SELECT pdb_enable_user_isolation() IS NOT NULL AS tenant_isolation_on;
SET client_min_messages TO notice;
SET plexaridb.current_user_id = 'alice';
SET ROLE v618_tenant;
-- Refused: an UPDATE of the bit on a node or a relationship.
SAVEPOINT v620_r;
UPDATE pdb_nodes SET in_default = false WHERE node_id = 962101;
ROLLBACK TO SAVEPOINT v620_r;
UPDATE pdb_edges_topology SET in_default = false WHERE edge_id = 962111;
ROLLBACK TO SAVEPOINT v620_r;
-- Refused: a graph_id that names no graph, and a change of graph_id.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id)
VALUES (962104, 'V620Route', ARRAY['V620Route'], '{"creator_id": "alice"}', 77);
ROLLBACK TO SAVEPOINT v620_r;
UPDATE pdb_nodes SET graph_id = 1 WHERE node_id = 962101;
UPDATE pdb_edges_topology SET graph_id = 77 WHERE edge_id = 962111;
ROLLBACK TO SAVEPOINT v620_r;
-- Refused: the graph function that takes a node out of the default graph
-- and leaves it in no graph.
SELECT pdb_remove_node_from_graph_id(962101, 1);
ROLLBACK TO SAVEPOINT v620_r;
RESET ROLE;
SELECT count(*) AS marker_after_refusals FROM pdb_default_graph_partial;
SET ROLE v618_tenant;
-- Contained: a node inserted with the bit off takes it from its graph, and
-- a relationship inserted with the bit off, through the topology or the
-- pdb_edges view, starts in the default graph and keeps it.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, in_default)
VALUES (962105, 'V620Route', ARRAY['V620Route'], '{"creator_id": "alice"}', false);
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id, in_default)
SELECT 962114, 962102, 962101, edge_type_id, false FROM pdb_edges_topology WHERE edge_id = 962111;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, in_default)
VALUES (962115, 962103, 962102, 'V620RouteK', '{"creator_id": "alice"}', false);
RESET ROLE;
SELECT count(*) AS marker_after_inserts FROM pdb_default_graph_partial;
SELECT (SELECT in_default FROM pdb_nodes WHERE node_id = 962105) AS node_bit,
       (SELECT array_agg(in_default ORDER BY edge_id) FROM pdb_edges_topology
         WHERE edge_id IN (962114, 962115)) AS relationship_bits;
SET ROLE v618_tenant;
-- Contained: the SQL delete functions and the APOC delete helper collect
-- the row and record nothing.
SELECT pdb_delete_edge_in_graph(962114) AS edge_fn_deleted;
SELECT apoc__graph_delete_edge(962115) AS apoc_edge_deleted;
SELECT pdb_delete_node_in_graph(962105) AS node_fn_deleted;
RESET ROLE;
SELECT count(*) AS marker_after_delete_functions FROM pdb_default_graph_partial;
SELECT count(*) AS collected_rows_left
  FROM pdb_nodes WHERE node_id = 962105;
SELECT count(*) AS collected_relationships_left
  FROM pdb_edges_topology WHERE edge_id IN (962114, 962115);
ROLLBACK;
RESET plexaridb.current_user_id;

-- A graph_id that names no graph is refused for every writer, and the
-- superuser's delete functions collect a row without recording the marker.
BEGIN;
SAVEPOINT v620_s;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, graph_id)
VALUES (962121, 'V620Su', ARRAY['V620Su'], 77);
ROLLBACK TO SAVEPOINT v620_s;
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES
    (962122, 'V620Su', ARRAY['V620Su']), (962123, 'V620Su', ARRAY['V620Su']);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (962131, 962122, 962123, 'V620SuK'), (962132, 962123, 962122, 'V620SuK');
SELECT pdb_delete_edge_in_graph(962131) AS edge_fn_deleted;
SELECT apoc__graph_delete_edge(962132) AS apoc_edge_deleted;
SELECT pdb_delete_node_in_graph(962122) AS node_fn_deleted;
SELECT count(*) AS marker_after_superuser_delete_functions FROM pdb_default_graph_partial;
ROLLBACK;

-- With a named graph, a tenant's rows move between graphs only through the
-- graph's own paths.  A node and a relationship the tenant creates in the
-- named graph through Cypher leave the default graph (the relationship's
-- bit is turned off by the scope trigger after its named membership is
-- written), and a tenant's delete there collects them.  Her plain DELETE
-- of the last membership of a row outside the default graph is refused;
-- removing a membership of a row still in the default graph is not.
BEGIN;
SET client_min_messages TO warning;
DROP ROLE IF EXISTS v618_tenant;
CREATE ROLE v618_tenant;
SELECT pdb_grant_tenant_access('v618_tenant') IS NOT NULL AS tenant_granted;
SELECT pdb_create_graph('v620_named') > 1 AS named_graph;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (962141, 'V620Named', ARRAY['V620Named'], '{"k": 1, "creator_id": "alice"}');
SELECT pdb_add_node_to_graph(962141, 'v620_named') IS NOT NULL AS also_named;
SELECT pdb_enable_user_isolation() IS NOT NULL AS tenant_isolation_on;
SET client_min_messages TO notice;
SET plexaridb.current_user_id = 'alice';
SET ROLE v618_tenant;
SET plexaridb.current_graph = 'v620_named';
SELECT count(*) AS created FROM pdb_cypher($Q$CREATE (a:V620Named {k: 2})-[:V620NamedK]->(b:V620Named {k: 3}) RETURN a$Q$);
RESET ROLE;
SELECT n.properties->>'k' AS k, n.in_default,
       EXISTS (SELECT 1 FROM pdb_node_graphs g WHERE g.node_id = n.node_id) AS in_named
  FROM pdb_nodes n WHERE n.node_type = 'V620Named' ORDER BY 1;
SELECT e.in_default, EXISTS (SELECT 1 FROM pdb_edge_scope s WHERE s.edge_id = e.edge_id) AS in_named
  FROM pdb_edges e WHERE e.edge_type = 'V620NamedK';
-- The relationship's hold is the row the same statement wrote, which no
-- other transaction can see, let alone remove: it is held without a lock.
SELECT count(*) AS holds, count(*) FILTER (WHERE s.xmax <> '0'::xid) AS locked_holds
  FROM pdb_edge_scope s JOIN pdb_edges_topology e ON e.edge_id = s.edge_id
 WHERE e.edge_type_id = (SELECT type_id FROM pdb_edge_types WHERE edge_type = 'V620NamedK');
SET ROLE v618_tenant;
SAVEPOINT v620_n;
\set VERBOSITY terse
DELETE FROM pdb_node_graphs
 WHERE node_id IN (SELECT node_id FROM pdb_nodes WHERE properties->>'k' = '2');
\set VERBOSITY default
ROLLBACK TO SAVEPOINT v620_n;
DELETE FROM pdb_node_graphs WHERE node_id = 962141;
SELECT count(*) AS deleted FROM pdb_cypher($Q$MATCH (n:V620Named) WHERE n.k IN [2, 3] DETACH DELETE n$Q$);
RESET ROLE;
RESET plexaridb.current_graph;
SELECT count(*) AS named_rows_left FROM pdb_nodes WHERE node_type = 'V620Named';
SELECT in_default AS kept_node_in_default FROM pdb_nodes WHERE node_id = 962141;
ROLLBACK;
RESET plexaridb.current_user_id;

-- Managed hosts install the extension under an owner that is not a
-- superuser, and user isolation forces row security on it.  The scope
-- trigger runs as that owner when it takes a tenant's new relationship out
-- of the default graph; the relationship's named membership is written
-- first, so the departure passes, and the marker records that rows now sit
-- outside the default graph.  The trigger functions and the marker are
-- handed to a plain role for the duration.
BEGIN;
SET client_min_messages TO warning;
DROP ROLE IF EXISTS v618_tenant;
CREATE ROLE v618_tenant;
SELECT pdb_grant_tenant_access('v618_tenant') IS NOT NULL AS tenant_granted;
DROP ROLE IF EXISTS v620_plain_owner;
CREATE ROLE v620_plain_owner;
GRANT USAGE ON SCHEMA plexaridb TO v620_plain_owner;
GRANT SELECT ON pdb_graphs, pdb_nodes, pdb_node_graphs, pdb_edge_payload TO v620_plain_owner;
GRANT SELECT, UPDATE ON pdb_edges_topology TO v620_plain_owner;
GRANT SELECT, INSERT ON pdb_edge_scope TO v620_plain_owner;
ALTER TABLE pdb_default_graph_partial OWNER TO v620_plain_owner;
ALTER FUNCTION _pdb_edge_scope_rows() OWNER TO v620_plain_owner;
ALTER FUNCTION _pdb_edge_scope_due() OWNER TO v620_plain_owner;
ALTER FUNCTION _pdb_scope_flip_register(BIGINT[]) OWNER TO v620_plain_owner;
ALTER FUNCTION _pdb_edge_scope_maintain() OWNER TO v620_plain_owner;
SELECT pdb_create_graph('v620_owned') > 1 AS named_graph;
SELECT pdb_enable_user_isolation() IS NOT NULL AS tenant_isolation_on;
SET client_min_messages TO notice;
SET plexaridb.current_user_id = 'alice';
SET ROLE v618_tenant;
SET plexaridb.current_graph = 'v620_owned';
SELECT count(*) AS created FROM pdb_cypher($Q$CREATE (a:V620Owned {k: 1})-[:V620OwnedK]->(b:V620Owned {k: 2}) RETURN a$Q$);
RESET ROLE;
RESET plexaridb.current_graph;
SELECT e.in_default, EXISTS (SELECT 1 FROM pdb_edge_scope s WHERE s.edge_id = e.edge_id) AS in_named
  FROM pdb_edges e WHERE e.edge_type = 'V620OwnedK';
SELECT count(*) AS marker_for_named_rows FROM pdb_default_graph_partial;
-- The departure is judged as the session that wrote the relationship,
-- never as the owner of the functions that flip its bit: that owner is
-- confined here, yet the superuser's relationship between a default-graph
-- node and a node only the named graph holds leaves the default graph and
-- stands, with no graph to hold it.
RESET plexaridb.current_user_id;
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
VALUES (962171, 'V620OwnedD', ARRAY['V620OwnedD']);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 962172, d.node_id, o.node_id, 'V620OwnedU'
  FROM pdb_nodes d, pdb_nodes o
 WHERE d.node_type = 'V620OwnedD' AND o.node_type = 'V620Owned'
   AND o.properties->>'k' = '1';
SELECT e.in_default, EXISTS (SELECT 1 FROM pdb_edge_scope s WHERE s.edge_id = e.edge_id) AS in_named
  FROM pdb_edges e WHERE e.edge_type = 'V620OwnedU';
ROLLBACK;
RESET plexaridb.current_user_id;

-- After the routes, a second tenant keeps the store tier: the contained
-- writes commit, the store is rebuilt, the marker is empty, and a reader
-- scoped by plexaridb.tenant_id has her hop served by the tier.
SET client_min_messages TO warning;
DROP ROLE IF EXISTS v620_tier_tenant;
CREATE ROLE v620_tier_tenant;
SELECT pdb_grant_tenant_access('v620_tier_tenant') IS NOT NULL AS tenant_granted;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (962151, 'V620Tier', ARRAY['V620Tier'], '{"k": 1, "creator_id": "alice"}'),
    (962152, 'V620Tier', ARRAY['V620Tier'], '{"k": 2, "creator_id": "alice"}'),
    (962153, 'V620Tier', ARRAY['V620Tier'], '{"k": 3, "tenant_id": "tb"}'),
    (962154, 'V620Tier', ARRAY['V620Tier'], '{"k": 4, "tenant_id": "tb"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (962161, 962151, 962152, 'V620TierK', '{"creator_id": "alice"}'),
    (962162, 962153, 962154, 'V620TierK', '{"tenant_id": "tb"}');
SELECT pdb_enable_user_isolation() IS NOT NULL AS tenant_isolation_on;
SET plexaridb.current_user_id = 'alice';
SET ROLE v620_tier_tenant;
DO $$ BEGIN
    UPDATE pdb_nodes SET in_default = false WHERE node_id = 962151;
EXCEPTION WHEN insufficient_privilege THEN NULL;
END $$;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, in_default)
VALUES (962163, 962152, 962151, 'V620TierK', '{"creator_id": "alice"}', false);
SELECT pdb_delete_edge_in_graph(962163) IS NOT NULL AS deleted;
RESET ROLE;
RESET plexaridb.current_user_id;
SELECT public.test_store_build() IS NOT NULL AS built;
SET client_min_messages TO notice;
SELECT count(*) AS marker_after_routes FROM pdb_default_graph_partial;
SET plexaridb.exec_native_chain = off;
SET plexaridb.tenant_id = 'tb';
SELECT pdb_gai_stats_hits() AS v620_g0 \gset
SELECT r AS second_tenant_hop FROM pdb_cypher($Q$MATCH (a)-[:V620TierK]->(b:V620Tier) WHERE id(a) = 962153 RETURN b.k AS k$Q$) r;
SELECT pdb_gai_stats_hits() - :v620_g0 > 0 AS second_tenant_tier_served;
RESET plexaridb.tenant_id;
RESET plexaridb.exec_native_chain;
SET client_min_messages TO warning;
SELECT pdb_disable_user_isolation() IS NOT NULL AS tenant_isolation_off;
DELETE FROM pdb_edges WHERE edge_type = 'V620TierK';
DELETE FROM pdb_nodes WHERE node_type = 'V620Tier';
DROP OWNED BY v620_tier_tenant;
DROP ROLE v620_tier_tenant;
SET client_min_messages TO notice;

-- A departure the delete registers is recorded when the row outlives its
-- collection.  While a named graph exists every delete in the default
-- graph departs, so these run as the superuser: a node and a relationship
-- the named graph still holds stay, outside the default graph, and record
-- the marker.
BEGIN;
SET client_min_messages TO warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES
    (961971, 'V619Held', ARRAY['V619Held']), (961972, 'V619Held', ARRAY['V619Held']);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (961981, 961971, 961972, 'V619HeldR');
SELECT pdb_create_graph('v619_held') > 1 AS held_graph;
SELECT pdb_add_node_to_graph(961971, 'v619_held') IS NOT NULL AS n1_held,
       pdb_add_node_to_graph(961972, 'v619_held') IS NOT NULL AS n2_held;
SET client_min_messages TO notice;
SELECT count(*) AS edge_held FROM pdb_edge_scope WHERE edge_id = 961981;
SELECT count(*) AS deleted FROM pdb_cypher($Q$MATCH ()-[r:V619HeldR]->() DELETE r$Q$);
SELECT count(*) AS marker_for_held_relationship FROM pdb_default_graph_partial;
SELECT edge_id, in_default FROM pdb_edges_topology WHERE edge_id = 961981;
ROLLBACK;
BEGIN;
SET client_min_messages TO warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (961971, 'V619Held', ARRAY['V619Held']);
SELECT pdb_create_graph('v619_held') > 1 AS held_graph;
SELECT pdb_add_node_to_graph(961971, 'v619_held') IS NOT NULL AS n1_held;
SET client_min_messages TO notice;
-- A subtransaction rolled back takes its departure and its marker with it.
SAVEPOINT v619_sp;
SELECT count(*) AS deleted FROM pdb_cypher($Q$MATCH (n:V619Held) DELETE n$Q$);
SELECT count(*) AS marker_in_savepoint FROM pdb_default_graph_partial;
ROLLBACK TO SAVEPOINT v619_sp;
SELECT count(*) AS marker_after_rollback FROM pdb_default_graph_partial;
SELECT node_id, in_default FROM pdb_nodes WHERE node_type = 'V619Held';
SELECT count(*) AS deleted FROM pdb_cypher($Q$MATCH (n:V619Held) DELETE n$Q$);
SELECT count(*) AS marker_for_held_node FROM pdb_default_graph_partial;
SELECT node_id, in_default FROM pdb_nodes WHERE node_type = 'V619Held';
ROLLBACK;

-- A restricted session's row may not be left in no graph.  A collection a
-- policy refuses would leave the deleted row outside every graph, and a
-- user trigger that departs another row during the delete departs a row
-- nobody registered: both are refused, the statement rolls back, and the
-- marker stays empty.  The same trigger under an unrestricted session
-- records the marker, as any unregistered departure does.
BEGIN;
SET client_min_messages TO warning;
DROP ROLE IF EXISTS v618_tenant;
CREATE ROLE v618_tenant;
SELECT pdb_grant_tenant_access('v618_tenant') IS NOT NULL AS tenant_granted;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (961951, 'V619Pol', ARRAY['V619Pol'], '{"i": 1, "creator_id": "alice"}');
SELECT pdb_enable_user_isolation() IS NOT NULL AS tenant_isolation_on;
CREATE POLICY v619_no_delete ON pdb_nodes AS RESTRICTIVE FOR DELETE USING (false);
SET client_min_messages TO notice;
SET plexaridb.current_user_id = 'alice';
SET ROLE v618_tenant;
SAVEPOINT v620_sp;
SELECT count(*) AS deleted FROM pdb_cypher($Q$MATCH (n:V619Pol) DELETE n$Q$);
ROLLBACK TO SAVEPOINT v620_sp;
RESET ROLE;
SELECT count(*) AS marker_for_refused_collection FROM pdb_default_graph_partial;
SELECT node_id, in_default FROM pdb_nodes WHERE node_type = 'V619Pol';
ROLLBACK;
RESET plexaridb.current_user_id;
BEGIN;
SET client_min_messages TO warning;
DROP ROLE IF EXISTS v618_tenant;
CREATE ROLE v618_tenant;
SELECT pdb_grant_tenant_access('v618_tenant') IS NOT NULL AS tenant_granted;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (961951, 'V619Trg', ARRAY['V619Trg'], '{"i": 1, "creator_id": "alice"}'),
    (961953, 'V619Trg', ARRAY['V619Trg'], '{"i": 3, "creator_id": "alice"}');
CREATE FUNCTION public.v619_depart_other() RETURNS trigger LANGUAGE plpgsql
    SECURITY DEFINER SET search_path = plexaridb, pg_catalog AS $f$
BEGIN
    IF OLD.node_id = 961951 THEN
        UPDATE pdb_nodes SET in_default = false WHERE node_id = 961953;
    END IF;
    RETURN NULL;
END $f$;
CREATE TRIGGER v619_depart_other AFTER UPDATE OF in_default ON pdb_nodes
    FOR EACH ROW EXECUTE FUNCTION public.v619_depart_other();
SELECT pdb_enable_user_isolation() IS NOT NULL AS tenant_isolation_on;
SET client_min_messages TO notice;
SET plexaridb.current_user_id = 'alice';
SET ROLE v618_tenant;
SAVEPOINT v620_sp;
SELECT count(*) AS deleted FROM pdb_cypher($Q$MATCH (n:V619Trg {i: 1}) DELETE n$Q$);
ROLLBACK TO SAVEPOINT v620_sp;
RESET ROLE;
RESET plexaridb.current_user_id;
SELECT count(*) AS marker_after_tenant_trigger_departure FROM pdb_default_graph_partial;
SELECT node_id, in_default FROM pdb_nodes WHERE node_type = 'V619Trg' ORDER BY node_id;
-- The superuser's delete in a multi-graph catalog takes the same UPDATE
-- route, and the trigger's departure is recorded.
SELECT pdb_create_graph('v620_trg_graph') > 1 AS second_graph;
SELECT count(*) AS deleted FROM pdb_cypher($Q$MATCH (n:V619Trg {i: 1}) DELETE n$Q$);
SELECT count(*) AS marker_for_trigger_departure FROM pdb_default_graph_partial;
SELECT node_id, in_default FROM pdb_nodes WHERE node_type = 'V619Trg' ORDER BY node_id;
ROLLBACK;

-- A marker another transaction committed stays: a delete whose rows are
-- all collected never removes it.
SET client_min_messages TO warning;
INSERT INTO pdb_default_graph_partial VALUES (1);
BEGIN;
DROP ROLE IF EXISTS v618_tenant;
CREATE ROLE v618_tenant;
SELECT pdb_grant_tenant_access('v618_tenant') IS NOT NULL AS tenant_granted;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (961951, 'V619Kept', ARRAY['V619Kept'], '{"creator_id": "alice"}');
SELECT pdb_enable_user_isolation() IS NOT NULL AS tenant_isolation_on;
SET client_min_messages TO notice;
SET plexaridb.current_user_id = 'alice';
SET ROLE v618_tenant;
SELECT count(*) AS deleted FROM pdb_cypher($Q$MATCH (n:V619Kept) DELETE n$Q$);
RESET ROLE;
SELECT count(*) AS committed_marker_kept FROM pdb_default_graph_partial;
ROLLBACK;
RESET plexaridb.current_user_id;
SELECT pdb_default_graph_rederive() AS whole_again;

-- A transaction that left the marker, then had the re-derive clear it
-- (dropping the last named graph once no departed row remains), still
-- records its next departure.  When the clearing is rolled back with its
-- savepoint the marker comes back, and the next departure writes nothing
-- more.  A departure inside a savepoint that is released stays recorded.
BEGIN;
SET client_min_messages TO warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES
    (961991, 'V619Again', ARRAY['V619Again']), (961992, 'V619Again', ARRAY['V619Again']);
SELECT pdb_create_graph('v619_again') > 1 AS again_graph;
SELECT pdb_add_node_to_graph(961991, 'v619_again') IS NOT NULL AS held;
SET client_min_messages TO notice;
SELECT count(*) AS deleted FROM pdb_cypher($Q$MATCH (n:V619Again) WHERE id(n) = 961991 DELETE n$Q$);
SELECT count(*) AS marker_left FROM pdb_default_graph_partial;
DELETE FROM pdb_nodes WHERE node_id = 961991;
SET client_min_messages TO warning;
SELECT pdb_drop_graph('v619_again'::text, true) AS dropped;
SET client_min_messages TO notice;
SELECT count(*) AS marker_cleared FROM pdb_default_graph_partial;
UPDATE pdb_nodes SET in_default = false WHERE node_id = 961992;
SELECT count(*) AS marker_for_later_departure FROM pdb_default_graph_partial;
ROLLBACK;
BEGIN;
SET client_min_messages TO warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES
    (961991, 'V619Again', ARRAY['V619Again']), (961992, 'V619Again', ARRAY['V619Again']);
SELECT pdb_create_graph('v619_again') > 1 AS again_graph;
SELECT pdb_add_node_to_graph(961991, 'v619_again') IS NOT NULL AS held;
SET client_min_messages TO notice;
SELECT count(*) AS deleted FROM pdb_cypher($Q$MATCH (n:V619Again) WHERE id(n) = 961991 DELETE n$Q$);
SAVEPOINT v619_clear;
DELETE FROM pdb_nodes WHERE node_id = 961991;
SET client_min_messages TO warning;
SELECT pdb_drop_graph('v619_again'::text, true) AS dropped;
SET client_min_messages TO notice;
SELECT count(*) AS marker_cleared FROM pdb_default_graph_partial;
ROLLBACK TO SAVEPOINT v619_clear;
SELECT count(*) AS marker_back FROM pdb_default_graph_partial;
UPDATE pdb_nodes SET in_default = false WHERE node_id = 961992;
SELECT count(*) AS marker_once FROM pdb_default_graph_partial;
ROLLBACK;
BEGIN;
SET client_min_messages TO warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (961991, 'V619Again', ARRAY['V619Again']);
SELECT pdb_create_graph('v619_again') > 1 AS again_graph;
SELECT pdb_add_node_to_graph(961991, 'v619_again') IS NOT NULL AS held;
SET client_min_messages TO notice;
SAVEPOINT v619_kept;
SELECT count(*) AS deleted FROM pdb_cypher($Q$MATCH (n:V619Again) DELETE n$Q$);
RELEASE SAVEPOINT v619_kept;
SELECT count(*) AS marker_after_release FROM pdb_default_graph_partial;
SELECT node_id, in_default FROM pdb_nodes WHERE node_type = 'V619Again';
ROLLBACK;

SET client_min_messages TO warning;
SELECT pdb_create_graph('v156_named') > 1 AS named_graph_created;
SET client_min_messages TO notice;

-- ----------------------------------------------------------------------------
-- 1. Raw INSERT: default graph rows carry the bit and no junction row;
--    named-graph rows carry no bit and one junction row.
-- ----------------------------------------------------------------------------
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (915601, 'V156Bit', ARRAY['V156Bit'], '{"k":1}'::jsonb),
       (915602, 'V156Bit', ARRAY['V156Bit'], '{"k":2}'::jsonb);
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id)
SELECT 915603, 'V156Bit', ARRAY['V156Bit'], '{"k":3}'::jsonb, g.graph_id
  FROM pdb_graphs g WHERE g.graph_name = 'v156_named';
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (915611, 915601, 915602, 'V156R'),   -- both endpoints in default
       (915612, 915601, 915603, 'V156R');   -- one endpoint named-only

SELECT node_id, in_default,
       (SELECT count(*) FROM pdb_node_graphs ng WHERE ng.node_id = n.node_id) AS named_rows
  FROM pdb_nodes n WHERE node_type = 'V156Bit' ORDER BY node_id;
SELECT edge_id, in_default,
       (SELECT count(*) FROM pdb_edge_scope es WHERE es.edge_id = e.edge_id) AS named_rows
  FROM pdb_edges e WHERE edge_type = 'V156R' ORDER BY edge_id;

-- The junctions refuse a default-graph row: the invariant every reader
-- of NOT in_default AND NOT EXISTS (junction) relies on.
DO $$
BEGIN
    INSERT INTO pdb_node_graphs (node_id, graph_id) VALUES (915601, 1);
    RAISE NOTICE 'node junction accepted a graph-1 row';
EXCEPTION WHEN check_violation THEN
    RAISE NOTICE 'node junction refused: %', SQLERRM;
END $$;
DO $$
BEGIN
    INSERT INTO pdb_edge_scope (edge_id, graph_id) VALUES (915611, 1);
    RAISE NOTICE 'edge junction accepted a graph-1 row';
EXCEPTION WHEN check_violation THEN
    RAISE NOTICE 'edge junction refused: %', SQLERRM;
END $$;

-- ----------------------------------------------------------------------------
-- 2. Cypher CREATE through the SPI path, in both graphs.
-- ----------------------------------------------------------------------------
SET plexaridb.current_graph = 'default';
SELECT count(*) FROM pdb_cypher('CREATE (a:V156Cy {k: 1})-[:V156CR]->(b:V156Cy {k: 2}) RETURN a');
SET plexaridb.current_graph = 'v156_named';
SELECT count(*) FROM pdb_cypher('CREATE (a:V156Cy {k: 3})-[:V156CR]->(b:V156Cy {k: 4}) RETURN a');
SET plexaridb.current_graph = 'default';

SELECT (properties->>'k')::int AS k, in_default,
       (SELECT count(*) FROM pdb_node_graphs ng WHERE ng.node_id = n.node_id) AS named_rows
  FROM pdb_nodes n WHERE node_type = 'V156Cy' ORDER BY 1;
SELECT (SELECT properties->>'k' FROM pdb_nodes WHERE node_id = e.from_node) AS from_k,
       in_default,
       (SELECT count(*) FROM pdb_edge_scope es WHERE es.edge_id = e.edge_id) AS named_rows
  FROM pdb_edges e WHERE edge_type = 'V156CR' ORDER BY 1;

-- Reads answer from the bit (with named graphs in the catalog, the fast
-- path that skips the membership filter is off).
SELECT * FROM pdb_cypher('MATCH (n:V156Cy) RETURN n.k AS k ORDER BY k');
SELECT * FROM pdb_cypher('MATCH (:V156Cy)-[r:V156CR]->() RETURN count(r) AS edges_in_default');
SELECT pdb_node_in_graph_id(915601, 1) AS n1_default,
       pdb_node_in_graph_id(915603, 1) AS n3_default,
       pdb_edge_in_graph_id(915611, 1) AS e11_default,
       pdb_edge_in_graph_id(915612, 1) AS e12_default;
SELECT pdb_node_is_in_graph(915603, 'v156_named') AS n3_named,
       pdb_node_is_in_graph(915603, 'default') AS n3_default;
SELECT * FROM pdb_node_graphs_of(915601);
SELECT * FROM pdb_node_graphs_of(915603);
SELECT count(*) AS default_members FROM pdb_graph_members('default') m
 WHERE m IN (915601, 915602, 915603);

-- ----------------------------------------------------------------------------
-- 3. Membership primitives flip the bit and carry incident edges.
-- ----------------------------------------------------------------------------
SELECT pdb_add_node_to_graph(915603, 'default') AS edges_joined;
SELECT node_id, in_default FROM pdb_nodes WHERE node_id = 915603;
SELECT edge_id, in_default FROM pdb_edges WHERE edge_id = 915612;
SELECT pdb_remove_node_from_graph(915601, 'default') AS edges_left;
SELECT node_id, in_default FROM pdb_nodes WHERE node_id = 915601;
SELECT edge_id, in_default FROM pdb_edges WHERE edge_type = 'V156R' ORDER BY edge_id;
-- Named-graph membership untouched by either call.
SELECT count(*) AS n3_named_rows FROM pdb_node_graphs WHERE node_id = 915603;

-- The diagnostic sees the node that now belongs to nowhere; the backfill
-- returns it to its advisory graph and its edges follow.
SELECT kind, id FROM pdb_scope_check() WHERE id IN (915601, 915611, 915612) ORDER BY 1, 2;
SELECT nodes_backfilled, edges_backfilled FROM pdb_scope_backfill();
SELECT node_id, in_default FROM pdb_nodes WHERE node_id = 915601;
SELECT edge_id, in_default FROM pdb_edges WHERE edge_type = 'V156R' ORDER BY edge_id;
SELECT count(*) AS orphans_after FROM pdb_scope_check() WHERE id IN (915601, 915611, 915612);

-- ----------------------------------------------------------------------------
-- 4. DELETE in the default graph: the count is entities whose membership
--    changed; a row with a named membership survives, one without is
--    garbage-collected.
-- ----------------------------------------------------------------------------
-- 915603 is in both graphs: DETACH DELETE in default clears its bit and
-- leaves the row for the named graph.
SELECT * FROM pdb_cypher('MATCH (n:V156Bit) WHERE n.k = 3 DETACH DELETE n RETURN 1 AS one');
SELECT node_id, in_default FROM pdb_nodes WHERE node_id = 915603;
SELECT count(*) AS e12_rows FROM pdb_edges WHERE edge_id = 915612;
-- 915602 is in the default graph only: the row goes.
SELECT * FROM pdb_cypher('MATCH (n:V156Bit) WHERE n.k = 2 DETACH DELETE n RETURN 1 AS one');
SELECT count(*) AS n2_rows FROM pdb_nodes WHERE node_id = 915602;
SELECT count(*) AS e11_rows FROM pdb_edges WHERE edge_id = 915611;
-- Edge DELETE: the Cypher edge in default goes; the named one is untouched.
SELECT * FROM pdb_cypher('MATCH (:V156Cy)-[r:V156CR]->() DELETE r RETURN 1 AS one');
SELECT (SELECT properties->>'k' FROM pdb_nodes WHERE node_id = e.from_node) AS from_k, in_default
  FROM pdb_edges e WHERE edge_type = 'V156CR' ORDER BY 1;

-- ----------------------------------------------------------------------------
-- 5. The migration is a no-op on a migrated database, and the report
--    sweep counts the positive predicate.
-- ----------------------------------------------------------------------------
SELECT * FROM pdb_membership_migrate();
SELECT nodes_collected, edges_collected FROM pdb_scope_gc();

-- ----------------------------------------------------------------------------
-- 6. A store build keeps every entry's membership where it was written.
--    The build lays each node's adjacency entries out in fill order and
--    then sorts the run by (type, direction, neighbor); each entry's
--    graph_id and in_default have to move with it, or they land on
--    another edge of the run, and the outgoing and incoming entries of one
--    edge disagree.  Each cycle writes membership (both directions of the
--    bit, and graph_id), builds, and checks the store against a truth
--    table kept beside the writes: the column read back, a depth-1
--    breadth-first search (BFS) outgoing, incoming and both, the mirror
--    (outgoing from a admits b if and only if incoming to b admits a),
--    strongly connected components (SCC) and Cypher MATCH, under the default and
--    the named graph.  The topology table is served from the store, so the
--    truth table, not a read of it, is the reference.
-- ----------------------------------------------------------------------------
SET client_min_messages TO warning;
SELECT pdb_create_graph('v156_build') > 1 AS build_graph_created;
SET client_min_messages TO notice;
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT id, 'V156Build', ARRAY['V156Build'] FROM generate_series(915701, 915707) id;
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT id, 'V156BuildX', ARRAY['V156BuildX'] FROM generate_series(915791, 915792) id;
SELECT count(*) AS named_nodes
  FROM (SELECT pdb_add_node_to_graph(id, 'v156_build')
          FROM generate_series(915701, 915706) id) x;
-- Every node's run mixes outgoing and incoming entries, so the sort moves
-- entries.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (915711, 915701, 915702, 'V156BR'), (915712, 915702, 915703, 'V156BR'),
    (915713, 915703, 915701, 'V156BR'), (915714, 915703, 915704, 'V156BR'),
    (915715, 915704, 915705, 'V156BR'), (915716, 915705, 915703, 'V156BR'),
    (915717, 915701, 915706, 'V156BR'), (915718, 915706, 915701, 'V156BR');
-- Named membership differs from the default graph's: one edge leaves the
-- named graph only.
SELECT pdb_delete_edge_in_graph(915717, 'v156_build') IS NOT NULL AS left_named;

CREATE TEMP TABLE v156_etruth AS
SELECT edge_id, from_node, to_node, graph_id, in_default
  FROM (VALUES (915711, 915701, 915702), (915712, 915702, 915703),
               (915713, 915703, 915701), (915714, 915703, 915704),
               (915715, 915704, 915705), (915716, 915705, 915703),
               (915717, 915701, 915706), (915718, 915706, 915701))
       v (edge_id, from_node, to_node),
       LATERAL (SELECT 1 AS graph_id, true AS in_default) d;
CREATE TEMP TABLE v156_ntruth AS
SELECT id AS node_id, true AS in_default FROM generate_series(915701, 915707) id;
SELECT count(*) AS truth_matches_written
  FROM v156_etruth t JOIN pdb_edges e USING (edge_id)
 WHERE (e.graph_id, e.in_default) = (t.graph_id, t.in_default);

-- What a statement reads of the edge topology (index scans and entries,
-- table scans, the access method's own): 0 when the store answers.
CREATE TEMP VIEW v156_topology_reads AS
SELECT (SELECT coalesce(sum(pg_stat_get_xact_numscans(indexrelid)
                            + pg_stat_get_xact_tuples_returned(indexrelid)), 0)
        FROM pg_index WHERE indrelid = 'pdb_edges_topology'::regclass)
       + pg_stat_get_xact_numscans('pdb_edges_topology'::regclass)
       + pdb_tam_topology_scans() AS reads;
CREATE FUNCTION pg_temp.v156_reads_of(q text) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    r0 bigint;
    r1 bigint;
BEGIN
    SELECT reads INTO r0 FROM v156_topology_reads;
    EXECUTE q;
    SELECT reads INTO r1 FROM v156_topology_reads;
    RETURN r1 - r0;
END
$$;

-- The checks against the truth table: each row is a count of mismatches.
CREATE FUNCTION pg_temp.v156_check() RETURNS TABLE (check_name text, mismatches bigint)
LANGUAGE plpgsql AS $$
DECLARE
    g    text;
    gid  integer;
BEGIN
    SELECT p.graph_id INTO gid FROM pdb_graphs p WHERE p.graph_name = 'v156_build';
    PERFORM set_config('plexaridb.current_graph', 'default', false);
    check_name := 'edge membership read back';
    SELECT count(*) INTO mismatches
      FROM v156_etruth t
      FULL JOIN (SELECT edge_id, graph_id, in_default FROM pdb_edges_topology
                  WHERE edge_id BETWEEN 915711 AND 915718 OFFSET 0) s USING (edge_id)
     WHERE (s.graph_id, s.in_default) IS DISTINCT FROM (t.graph_id, t.in_default);
    RETURN NEXT;
    check_name := 'node membership read back';
    SELECT count(*) INTO mismatches
      FROM v156_ntruth t
      FULL JOIN (SELECT node_id, in_default FROM pdb_nodes
                  WHERE node_id BETWEEN 915701 AND 915707 OFFSET 0) s USING (node_id)
     WHERE s.in_default IS DISTINCT FROM t.in_default;
    RETURN NEXT;
    FOREACH g IN ARRAY ARRAY['default', 'v156_build'] LOOP
        PERFORM set_config('plexaridb.current_graph', g, false);
        CREATE TEMP TABLE v156_member ON COMMIT DROP AS
        SELECT t.edge_id, t.from_node, t.to_node FROM v156_etruth t
         WHERE CASE WHEN g = 'default' THEN t.in_default
                    ELSE EXISTS (SELECT 1 FROM pdb_edge_scope s
                                  WHERE s.edge_id = t.edge_id AND s.graph_id = gid) END;
        CREATE TEMP TABLE v156_hop ON COMMIT DROP AS
        SELECT d.dir, n.id::bigint AS src, x.id::bigint AS dst
          FROM generate_series(915701, 915706) n (id),
               (VALUES ('outgoing'), ('incoming'), ('both')) d (dir),
               LATERAL unnest(pdb_bfs_traversal(n.id, 1, d.dir)) x (id)
         WHERE x.id <> n.id;
        check_name := g || ': bfs outgoing';
        SELECT count(*) INTO mismatches
          FROM (SELECT src, dst FROM v156_hop WHERE dir = 'outgoing') s
          FULL JOIN (SELECT DISTINCT from_node AS src, to_node AS dst FROM v156_member) m
                 USING (src, dst)
         WHERE s.src IS NULL OR m.src IS NULL;
        RETURN NEXT;
        check_name := g || ': bfs incoming';
        SELECT count(*) INTO mismatches
          FROM (SELECT src, dst FROM v156_hop WHERE dir = 'incoming') s
          FULL JOIN (SELECT DISTINCT to_node AS src, from_node AS dst FROM v156_member) m
                 USING (src, dst)
         WHERE s.src IS NULL OR m.src IS NULL;
        RETURN NEXT;
        check_name := g || ': bfs both';
        SELECT count(*) INTO mismatches
          FROM (SELECT src, dst FROM v156_hop WHERE dir = 'both') s
          FULL JOIN (SELECT from_node AS src, to_node AS dst FROM v156_member
                     UNION
                     SELECT to_node, from_node FROM v156_member) m
                 USING (src, dst)
         WHERE s.src IS NULL OR m.src IS NULL;
        RETURN NEXT;
        check_name := g || ': mirror';
        SELECT count(*) INTO mismatches
          FROM (SELECT src AS a, dst AS b FROM v156_hop WHERE dir = 'outgoing') o
          FULL JOIN (SELECT dst AS a, src AS b FROM v156_hop WHERE dir = 'incoming') i
                 USING (a, b)
         WHERE o.a IS NULL OR i.a IS NULL;
        RETURN NEXT;
        check_name := g || ': scc';
        WITH RECURSIVE reach (a, b) AS (
            SELECT from_node, to_node FROM v156_member
            UNION
            SELECT r.a, m.to_node FROM reach r JOIN v156_member m ON m.from_node = r.b
        ),
        truth AS (
            SELECT n1.id AS a, n2.id AS b,
                   n1.id = n2.id
                   OR (EXISTS (SELECT 1 FROM reach WHERE (reach.a, reach.b) = (n1.id, n2.id))
                       AND EXISTS (SELECT 1 FROM reach WHERE (reach.a, reach.b) = (n2.id, n1.id)))
                       AS same
              FROM generate_series(915701::bigint, 915706) n1 (id),
                   generate_series(915701::bigint, 915706) n2 (id)
        ),
        comp AS (
            SELECT node_id::bigint AS node_id, component_id
              FROM pdb_strongly_connected_components(ARRAY(SELECT generate_series(915701, 915706)))
        )
        SELECT count(*) INTO mismatches
          FROM truth t
          LEFT JOIN comp c1 ON c1.node_id = t.a
          LEFT JOIN comp c2 ON c2.node_id = t.b
         WHERE (c1.component_id = c2.component_id) IS DISTINCT FROM t.same;
        RETURN NEXT;
        check_name := g || ': cypher match';
        SELECT count(*) INTO mismatches
          FROM (SELECT (r->>'e')::bigint AS edge_id
                  FROM pdb_cypher('MATCH (:V156Build)-[r:V156BR]->(:V156Build) RETURN id(r) AS e') r) s
          FULL JOIN v156_member m USING (edge_id)
         WHERE s.edge_id IS NULL OR m.edge_id IS NULL;
        RETURN NEXT;
        DROP TABLE v156_member;
        DROP TABLE v156_hop;
    END LOOP;
    PERFORM set_config('plexaridb.current_graph', 'default', false);
END
$$;

-- The directed and undirected answers a graph gives, for comparing the
-- store's answers with the SQL path's.
CREATE FUNCTION pg_temp.v156_answers(g text)
RETURNS TABLE (fn text, src integer, answer bigint[])
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM set_config('plexaridb.current_graph', g, false);
    RETURN QUERY
    SELECT 'bfs ' || d.dir, n.id,
           ARRAY(SELECT x FROM unnest(pdb_bfs_traversal(n.id, 3, d.dir)) x ORDER BY x)
      FROM generate_series(915701, 915706) n (id),
           (VALUES ('outgoing'), ('incoming'), ('both')) d (dir);
    RETURN QUERY
    WITH comp AS (
        SELECT node_id, component_id
          FROM pdb_strongly_connected_components(ARRAY(SELECT generate_series(915701, 915706)))
    )
    SELECT 'scc', c.node_id::integer,
           ARRAY(SELECT c2.node_id FROM comp c2
                  WHERE c2.component_id = c.component_id ORDER BY 1)
      FROM comp c;
    PERFORM set_config('plexaridb.current_graph', 'default', false);
END
$$;
CREATE TEMP TABLE v156_store_ans (g text, fn text, src integer, answer bigint[]);

-- Cycle 1: the bit true -> false on two edges, graph_id on a third, and a
-- node's bit.
SELECT public.test_store_build() IS NOT NULL AS built;
UPDATE pdb_edges SET in_default = false WHERE edge_id IN (915712, 915715);
UPDATE v156_etruth SET in_default = false WHERE edge_id IN (915712, 915715);
UPDATE pdb_edges SET graph_id = (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'v156_build')
 WHERE edge_id = 915714;
UPDATE v156_etruth SET graph_id = (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'v156_build')
 WHERE edge_id = 915714;
UPDATE pdb_nodes SET in_default = false WHERE node_id = 915707;
UPDATE v156_ntruth SET in_default = false WHERE node_id = 915707;
SELECT * FROM pg_temp.v156_check() WHERE mismatches <> 0;   -- before the build
SELECT public.test_store_build() IS NOT NULL AS built;
SELECT * FROM pg_temp.v156_check();

-- The store answers the default graph's directed reads; a named current
-- graph's go to pdb_edges.  Either way they must match what the SQL path
-- answers for the same graph: an uncommitted write elsewhere sends every
-- read there.
SELECT g, pg_temp.v156_reads_of(format('SELECT count(*) FROM pg_temp.v156_answers(%L)', g)) = 0
           AS from_store
  FROM (VALUES ('default'), ('v156_build')) v (g) ORDER BY g;
INSERT INTO v156_store_ans
SELECT 'default', * FROM pg_temp.v156_answers('default')
UNION ALL
SELECT 'v156_build', * FROM pg_temp.v156_answers('v156_build');
BEGIN;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (915799, 915791, 915792, 'V156BX');
SELECT g, pg_temp.v156_reads_of(format('SELECT count(*) FROM pg_temp.v156_answers(%L)', g)) > 0
           AS from_edges
  FROM (VALUES ('default'), ('v156_build')) v (g) ORDER BY g;
SELECT v.g, count(*) FILTER (WHERE s.answer IS DISTINCT FROM q.answer) AS store_vs_sql_mismatches,
       count(*) AS answers
  FROM (VALUES ('default'), ('v156_build')) v (g)
  JOIN v156_store_ans s ON s.g = v.g
  LEFT JOIN LATERAL pg_temp.v156_answers(v.g) q ON (q.fn, q.src) = (s.fn, s.src)
 GROUP BY v.g ORDER BY v.g;
ROLLBACK;
SET plexaridb.current_graph = 'default';

-- Cycle 2: false -> true on one of them, true -> false on two more, the
-- node's bit back.
UPDATE pdb_edges SET in_default = true WHERE edge_id = 915712;
UPDATE v156_etruth SET in_default = true WHERE edge_id = 915712;
UPDATE pdb_edges SET in_default = false WHERE edge_id IN (915713, 915717);
UPDATE v156_etruth SET in_default = false WHERE edge_id IN (915713, 915717);
UPDATE pdb_nodes SET in_default = true WHERE node_id = 915707;
UPDATE v156_ntruth SET in_default = true WHERE node_id = 915707;
SELECT * FROM pg_temp.v156_check() WHERE mismatches <> 0;   -- before the build
SELECT public.test_store_build() IS NOT NULL AS built;
SELECT * FROM pg_temp.v156_check() WHERE mismatches <> 0;
TRUNCATE v156_store_ans;
INSERT INTO v156_store_ans
SELECT 'default', * FROM pg_temp.v156_answers('default')
UNION ALL
SELECT 'v156_build', * FROM pg_temp.v156_answers('v156_build');
BEGIN;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (915799, 915791, 915792, 'V156BX');
SELECT v.g, count(*) FILTER (WHERE s.answer IS DISTINCT FROM q.answer) AS store_vs_sql_mismatches
  FROM (VALUES ('default'), ('v156_build')) v (g)
  JOIN v156_store_ans s ON s.g = v.g
  LEFT JOIN LATERAL pg_temp.v156_answers(v.g) q ON (q.fn, q.src) = (s.fn, s.src)
 GROUP BY v.g ORDER BY v.g;
ROLLBACK;
SET plexaridb.current_graph = 'default';

-- Cycle 3: the remaining bits back to true, graph_id back to 1, one more
-- edge out; then a build with nothing written, which carries every run.
UPDATE pdb_edges SET in_default = true WHERE edge_id IN (915713, 915715);
UPDATE v156_etruth SET in_default = true WHERE edge_id IN (915713, 915715);
UPDATE pdb_edges SET graph_id = 1 WHERE edge_id = 915714;
UPDATE v156_etruth SET graph_id = 1 WHERE edge_id = 915714;
UPDATE pdb_edges SET in_default = false WHERE edge_id = 915718;
UPDATE v156_etruth SET in_default = false WHERE edge_id = 915718;
SELECT * FROM pg_temp.v156_check() WHERE mismatches <> 0;   -- before the build
SELECT public.test_store_build() IS NOT NULL AS built;
SELECT * FROM pg_temp.v156_check() WHERE mismatches <> 0;
SELECT public.test_store_build() IS NOT NULL AS built;
SELECT * FROM pg_temp.v156_check() WHERE mismatches <> 0;
TRUNCATE v156_store_ans;
INSERT INTO v156_store_ans
SELECT 'default', * FROM pg_temp.v156_answers('default')
UNION ALL
SELECT 'v156_build', * FROM pg_temp.v156_answers('v156_build');
BEGIN;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (915799, 915791, 915792, 'V156BX');
SELECT v.g, count(*) FILTER (WHERE s.answer IS DISTINCT FROM q.answer) AS store_vs_sql_mismatches
  FROM (VALUES ('default'), ('v156_build')) v (g)
  JOIN v156_store_ans s ON s.g = v.g
  LEFT JOIN LATERAL pg_temp.v156_answers(v.g) q ON (q.fn, q.src) = (s.fn, s.src)
 GROUP BY v.g ORDER BY v.g;
ROLLBACK;
SET plexaridb.current_graph = 'default';

-- ----------------------------------------------------------------------------
-- Cleanup (scoped).
-- ----------------------------------------------------------------------------
SET client_min_messages TO warning;
DELETE FROM pdb_edges WHERE edge_type IN ('V156R', 'V156CR', 'V156BR', 'V156BX');
DELETE FROM pdb_nodes WHERE node_type IN ('V156Bit', 'V156Cy', 'V156Build', 'V156BuildX');
SELECT pdb_drop_graph('v156_named'::text, true);
SELECT pdb_drop_graph('v156_build'::text, true);
RESET client_min_messages;
RESET plexaridb.current_graph;

-- ----------------------------------------------------------------------------
-- A relationship is in the default graph only when both its ends are.  A
-- trusted session takes a node out with a raw UPDATE of its bit, which
-- leaves its relationships' own bits set and records the departure marker.
-- Every counting, degree and variable-length shape must then answer as if
-- the node and its relationships were deleted: at the defaults, with the
-- count, degree and walk tiers at their fallbacks, and against the graph
-- with the rows deleted (rolled back).
-- ----------------------------------------------------------------------------
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9629001, 'W629A', ARRAY['W629A'], '{"k": 1}'),
    (9629002, 'W629B', ARRAY['W629B'], '{"k": 2}'),
    (9629003, 'W629B', ARRAY['W629B'], '{"k": 3}'),
    (9629004, 'W629A', ARRAY['W629A'], '{"k": 4}'),
    (9629005, 'W629B', ARRAY['W629B'], '{"k": 5}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (9629011, 9629001, 9629002, 'W629R'), (9629012, 9629001, 9629003, 'W629R'),
    (9629013, 9629003, 9629002, 'W629R'), (9629014, 9629003, 9629005, 'W629R'),
    (9629015, 9629004, 9629002, 'W629R'), (9629016, 9629002, 9629005, 'W629R'),
    (9629017, 9629003, 9629004, 'W629R');
SELECT public.test_store_build() IS NOT NULL AS w629_built;
UPDATE pdb_nodes SET in_default = false WHERE node_id = 9629003;
SELECT count(*) AS w629_marker FROM pdb_default_graph_partial;
SELECT edge_id, in_default FROM pdb_edges
 WHERE edge_id BETWEEN 9629011 AND 9629017 ORDER BY edge_id;

-- One statement three ways: at the defaults, with the tiers that count,
-- rank or walk at their fallbacks, and on the graph without the departed
-- node and its relationships (deleted inside a block that raises, so the
-- deletes roll back; a PL/pgSQL variable keeps its value across that).
CREATE FUNCTION public.w629_answer(p_q text) RETURNS text
LANGUAGE sql AS $f$
    SELECT coalesce(string_agg(r::text, ' ' ORDER BY r::text), '')
      FROM plexaridb.pdb_cypher(p_q) r
$f$;
CREATE FUNCTION public.w629_probe(p_q text,
    OUT answer text, OUT fallbacks_agree boolean, OUT oracle_agrees boolean)
LANGUAGE plpgsql AS $f$
DECLARE
    sw text;
    a_fb text;
    a_or text;
BEGIN
    answer := public.w629_answer(p_q);
    FOREACH sw IN ARRAY ARRAY['count_store_paths', 'count_match_pushdown',
        'aggregate_pushdown', 'topn_degree_pushdown', 'dst_grouped_pushdown',
        'count_scan_sql', 'aggregate_tree_pushdown', 'gai_hub_aggregate',
        'count_frontier_record_filter', 'count_distinct_dst_in_emitter',
        'expand_gai', 'exec_native_chain', 'expand_csr_topology',
        'scan_expand_fusion', 'anchored_expand_sql', 'subq_pair_probe',
        'varexpand_store_neighbors', 'varexpand_csr_friends', 'shortest_csr']
    LOOP
        PERFORM set_config('plexaridb.' || sw, 'off', true);
    END LOOP;
    a_fb := public.w629_answer(p_q);
    FOREACH sw IN ARRAY ARRAY['count_store_paths', 'count_match_pushdown',
        'aggregate_pushdown', 'topn_degree_pushdown', 'dst_grouped_pushdown',
        'count_scan_sql', 'aggregate_tree_pushdown', 'gai_hub_aggregate',
        'count_frontier_record_filter', 'count_distinct_dst_in_emitter',
        'expand_gai', 'exec_native_chain', 'expand_csr_topology',
        'scan_expand_fusion', 'anchored_expand_sql', 'subq_pair_probe',
        'varexpand_store_neighbors', 'varexpand_csr_friends', 'shortest_csr']
    LOOP
        PERFORM set_config('plexaridb.' || sw, 'on', true);
    END LOOP;
    BEGIN
        DELETE FROM plexaridb.pdb_edges_topology
         WHERE from_node = 9629003 OR to_node = 9629003;
        DELETE FROM plexaridb.pdb_nodes WHERE node_id = 9629003;
        a_or := public.w629_answer(p_q);
        RAISE EXCEPTION 'w629 undo';
    EXCEPTION WHEN raise_exception THEN
        NULL;
    END;
    fallbacks_agree := (a_fb = answer);
    oracle_agrees := (a_or = answer);
END $f$;

SELECT q.shape, p.*
  FROM (VALUES
    ('count(r), open end',      'MATCH (a:W629A)-[r]->() RETURN count(r) AS v'),
    ('count(r), named end',     'MATCH (a:W629A)-[r]->(b) RETURN count(r) AS v'),
    ('count(*)',                'MATCH (a:W629A)-[r]->() RETURN count(*) AS v'),
    ('count(id(r))',            'MATCH (a:W629A)-[r]->() RETURN count(id(r)) AS v'),
    ('collect(id(r))',          'MATCH (a:W629A)-[r]->() RETURN collect(id(r)) AS v'),
    ('collect(b.k)',            'MATCH (a:W629A)-[r]->(b) RETURN collect(b.k) AS v'),
    ('pattern size',            'MATCH (a:W629A) RETURN id(a) AS a, size([(a)-->() | 1]) AS v'),
    ('COUNT subquery',          'MATCH (a:W629A) RETURN id(a) AS a, COUNT { (a)-->() } AS v'),
    ('whole graph count(r)',    'MATCH ()-[r:W629R]->() RETURN count(r) AS v'),
    ('whole graph DISTINCT r',  'MATCH ()-[r:W629R]->() RETURN count(DISTINCT r) AS v'),
    ('count(n)',                'MATCH (n) WHERE n:W629A OR n:W629B RETURN count(n) AS v'),
    ('count(DISTINCT b)',       'MATCH (a:W629A)-[r]->(b) RETURN count(DISTINCT b) AS v'),
    ('undirected',              'MATCH (a:W629A)-[r:W629R]-() RETURN count(r) AS v'),
    ('incoming per node',       'MATCH (b:W629B)<-[r:W629R]-() RETURN id(b) AS b, count(r) AS v'),
    ('OPTIONAL MATCH',          'MATCH (a:W629A) OPTIONAL MATCH (a)-[r]->() RETURN count(r) AS v'),
    ('degree per source',       'MATCH (a)-[r:W629R]->() RETURN id(a) AS a, count(r) AS v'),
    ('degree top-N',            'MATCH (a)-[r:W629R]->() RETURN id(a) AS a, count(r) AS v ORDER BY v DESC LIMIT 2'),
    ('WITH count',              'MATCH (a:W629A)-[r]->() WITH a, count(r) AS d RETURN id(a) AS a, d AS v'),
    ('two hops',                'MATCH (a:W629A)-[:W629R]->(b)-[:W629R]->(c) RETURN count(*) AS v'),
    ('var-length count',        'MATCH (a:W629A)-[*1..1]->() RETURN count(*) AS v'),
    ('var-length ends',         'MATCH (a:W629A)-[:W629R*1..2]->(b) RETURN id(b) AS v'),
    ('var-length path',         'MATCH p = (a:W629A)-[:W629R*1..1]->() RETURN [n IN nodes(p) | id(n)] AS v'),
    ('var-length undirected',   'MATCH (a:W629A {k: 1})-[:W629R*1..3]-(c) RETURN count(DISTINCT c) AS v'),
    ('var-length zero hops',    'MATCH (a:W629A)-[:W629R*0..1]->(b) RETURN count(*) AS v'),
    ('var-length optional',     'MATCH (a:W629A) OPTIONAL MATCH (a)-[:W629R*1..2]->(b) RETURN count(b) AS v'),
    ('var-length exists',       'MATCH (a:W629A {k: 1}), (b:W629A {k: 4}) RETURN EXISTS { (a)-[:W629R*]->(b) } AS v'),
    ('shortest path',           'MATCH p = shortestPath((a:W629A {k: 1})-[:W629R*]->(b:W629A {k: 4})) RETURN length(p) AS v'),
    ('apoc degree',             'MATCH (a:W629A) RETURN id(a) AS a, apoc.node.degree(a) AS v'),
    ('apoc out degree',         'MATCH (a:W629A) RETURN id(a) AS a, apoc.node.degree.out(a) AS v'),
    ('apoc start node',         'RETURN apoc.rel.startNode(9629012) AS v'),
    ('sibling hops',            'MATCH (a:W629A {k: 1})-[:W629R]->(b), (a)-[:W629R]->(c) RETURN count(*) AS v'),
    ('grouped by far end',      'MATCH (a:W629A)-[:W629R]->(b) RETURN b.k AS k, count(*) AS v'),
    ('count one hop by label',  'MATCH (a)-[:W629R]->(b:W629B) RETURN count(*) AS v')
  ) AS q (shape, cypher)
  CROSS JOIN LATERAL public.w629_probe(q.cypher) p
 ORDER BY q.shape;

-- ANALYZE GRAPH's counts, against the same counts in plain SQL: a node in
-- the default graph, and a relationship whose ends both are.  First with
-- the departure marker set; then logged in as a plain role that owns
-- pdb_nodes under FORCE ROW LEVEL SECURITY and a policy hiding a node (a
-- login, not SET ROLE, since a switched identity may not run ANALYZE
-- GRAPH), where the plain SQL runs under the same policy.
CREATE FUNCTION public.w633_analyze_agrees(OUT nodes_agree boolean,
                                           OUT relationships_agree boolean)
LANGUAGE plpgsql AS $f$
DECLARE
    a jsonb;
BEGIN
    SET LOCAL client_min_messages TO error;
    SELECT r::jsonb INTO a FROM plexaridb.pdb_cypher('ANALYZE GRAPH') r;
    nodes_agree := (a->>'node_count')::bigint =
        (SELECT count(*) FROM plexaridb.pdb_nodes WHERE in_default);
    relationships_agree := (a->>'edge_count')::bigint =
        (SELECT count(*) FROM plexaridb.pdb_edges e
           JOIN plexaridb.pdb_nodes f ON f.node_id = e.from_node
           JOIN plexaridb.pdb_nodes t ON t.node_id = e.to_node
          WHERE e.in_default AND f.in_default AND t.in_default);
END $f$;
SELECT 'marker' AS mode, * FROM public.w633_analyze_agrees();
SELECT (r::jsonb->>'edge_count')::bigint <
       (SELECT count(*) FROM pdb_edges WHERE in_default) AS marker_drops_relationships
  FROM pdb_cypher('ANALYZE GRAPH') r;

SET client_min_messages TO warning;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pdb_test_w633_owner') THEN
        EXECUTE 'DROP OWNED BY pdb_test_w633_owner';
    END IF;
END $$;
DROP ROLE IF EXISTS pdb_test_w633_owner;
CREATE ROLE pdb_test_w633_owner LOGIN;
GRANT USAGE ON SCHEMA plexaridb TO pdb_test_w633_owner;
GRANT SELECT ON ALL TABLES IN SCHEMA plexaridb TO pdb_test_w633_owner;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA plexaridb TO pdb_test_w633_owner;
RESET client_min_messages;
SELECT current_user AS w633_superuser \gset
ALTER TABLE pdb_nodes OWNER TO pdb_test_w633_owner;
ALTER TABLE pdb_nodes ENABLE ROW LEVEL SECURITY, FORCE ROW LEVEL SECURITY;
CREATE POLICY w633_all ON pdb_nodes USING (true);
CREATE POLICY w633_hide ON pdb_nodes AS RESTRICTIVE USING (node_id <> 9629002);
\connect - pdb_test_w633_owner
SELECT count(*) FILTER (WHERE node_id = 9629002) AS hidden_seen
  FROM pdb_nodes WHERE node_type IN ('W629A', 'W629B');
SELECT 'node-only policy' AS mode, * FROM public.w633_analyze_agrees();
\connect - :w633_superuser
DROP POLICY w633_hide ON pdb_nodes;
DROP POLICY w633_all ON pdb_nodes;
ALTER TABLE pdb_nodes NO FORCE ROW LEVEL SECURITY, DISABLE ROW LEVEL SECURITY;
ALTER TABLE pdb_nodes OWNER TO :"w633_superuser";
SET client_min_messages TO warning;
DROP OWNED BY pdb_test_w633_owner;
DROP ROLE pdb_test_w633_owner;
RESET client_min_messages;
DROP FUNCTION public.w633_analyze_agrees();

-- Under USE of a named graph, the counts are that graph's: its nodes, and
-- its relationships whose ends are both in it, against the junction tables
-- in plain SQL.  A default-graph node and relationship sit beside them.
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('CREATE DATABASE w633g');
SELECT count(*) FROM pdb_cypher('USE w633g CREATE (a:W633U {k: 1})-[:W633R]->(b:W633U {k: 2}), (b)-[:W633R]->(c:W633U {k: 3})');
SELECT count(*) FROM pdb_cypher('CREATE (x:W633D)-[:W633R]->(y:W633D)');
RESET client_min_messages;
SELECT (a->>'node_count')::bigint =
         (SELECT count(*) FROM pdb_node_graphs ng JOIN pdb_graphs g USING (graph_id)
           WHERE g.graph_name = 'w633g') AS named_nodes_agree,
       (a->>'edge_count')::bigint =
         (SELECT count(*) FROM pdb_edge_scope es JOIN pdb_graphs g USING (graph_id)
            JOIN pdb_edges e ON e.edge_id = es.edge_id
           WHERE g.graph_name = 'w633g'
             AND EXISTS (SELECT 1 FROM pdb_node_graphs f
                          WHERE f.node_id = e.from_node AND f.graph_id = g.graph_id)
             AND EXISTS (SELECT 1 FROM pdb_node_graphs t
                          WHERE t.node_id = e.to_node AND t.graph_id = g.graph_id))
         AS named_relationships_agree,
       (a->>'node_count')::bigint < (SELECT count(*) FROM pdb_nodes) AS named_excludes_default
  FROM (SELECT r::jsonb AS a FROM pdb_cypher('USE w633g ANALYZE GRAPH') r) s;
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('MATCH (n:W633D) DETACH DELETE n');
SELECT count(*) FROM pdb_cypher('DROP DATABASE w633g');
RESET client_min_messages;

DROP FUNCTION public.w629_probe(text);
DROP FUNCTION public.w629_answer(text);
DELETE FROM pdb_edges WHERE edge_type = 'W629R';
DELETE FROM pdb_nodes WHERE node_type IN ('W629A', 'W629B');

-- ----------------------------------------------------------------------------
-- The catalog procedures list what MATCH sees: the labels, relationship
-- types, property keys and label-type-label triples of the rows in the
-- graph the statement reads.  With a node taken out of the default graph by
-- a raw UPDATE (the departure marker set), its label, its keys and its
-- relationship's type are gone from both; under USE of a named graph, both
-- list that graph's alone.  Each procedure against the equivalent MATCH.
-- ----------------------------------------------------------------------------
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('CREATE (a:W640Stay {w640p: 1})-[:W640KEEP {w640q: 1}]->(b:W640Stay), (b)-[:W640GONER {w640gr: 1}]->(g:W640Gone {w640gp: 1})');
SELECT count(*) FROM pdb_cypher('CREATE DATABASE w640g');
SELECT count(*) FROM pdb_cypher('USE w640g CREATE (a:W640Named {w640np: 1})-[:W640NREL {w640nq: 1}]->(b:W640Named)');
RESET client_min_messages;
UPDATE pdb_nodes SET in_default = false WHERE 'W640Gone' = ANY (node_labels);
SELECT count(*) > 0 AS w640_marker FROM pdb_default_graph_partial;

CREATE FUNCTION public.w640_vals(p_q text) RETURNS text
LANGUAGE sql AS $f$
    SELECT coalesce(string_agg(DISTINCT (r::jsonb->'v')::text, ' '
                               ORDER BY (r::jsonb->'v')::text), '')
      FROM plexaridb.pdb_cypher(p_q) r
$f$;
SELECT g.graph, q.what,
       public.w640_vals(g.use || q.proc) AS procedure_answer,
       public.w640_vals(g.use || q.proc) = public.w640_vals(g.use || q.match) AS agrees_with_match
  FROM (VALUES ('default', ''), ('w640g', 'USE w640g ')) AS g (graph, use)
 CROSS JOIN (VALUES
    ('labels',
     'CALL db.labels() YIELD label RETURN label AS v',
     'MATCH (n) UNWIND labels(n) AS l RETURN DISTINCT l AS v'),
    ('relationship types',
     'CALL db.relationshipTypes() YIELD relationshipType RETURN relationshipType AS v',
     'MATCH ()-[r]->() RETURN DISTINCT type(r) AS v'),
    ('property keys',
     'CALL db.propertyKeys() YIELD propertyKey RETURN propertyKey AS v',
     'MATCH (n) UNWIND keys(n) AS k RETURN k AS v UNION MATCH ()-[r]->() UNWIND keys(r) AS k RETURN k AS v'),
    ('schema triples',
     'CALL db.schema.visualization() YIELD relationships UNWIND relationships AS x RETURN [x.startNode, x.name, x.endNode] AS v',
     'MATCH (a)-[r]->(b) RETURN DISTINCT [labels(a)[0], type(r), labels(b)[0]] AS v'),
    ('schema labels',
     'CALL db.schema.visualization() YIELD nodes UNWIND nodes AS x RETURN x.name AS v',
     'MATCH (n) UNWIND labels(n) AS l RETURN DISTINCT l AS v')
  ) AS q (what, proc, match)
 ORDER BY g.graph, q.what;
DROP FUNCTION public.w640_vals(text);
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('DROP DATABASE w640g');
RESET client_min_messages;

-- ----------------------------------------------------------------------------
-- A delete removes only a member of the graph it deletes from.  Every delete
-- entry point -- Cypher DELETE and DETACH DELETE of a map naming an `_id`,
-- in the default graph and under USE, the SQL delete functions and the
-- APOC delete helpers -- against the scoped MATCH ... DELETE of the same
-- id, which reads through the graph's membership.  Each pair runs on the
-- same rows in a subtransaction that is rolled back, and is compared on
-- the rows and memberships it leaves and on its answer (the counts, or
-- whether the function removed anything).  The targets: members with and
-- without relationships, a node of the other graph, a node in both, rows
-- in no graph (taken out by a raw UPDATE), and an id that does not exist.
-- `kept` is whether the target row is still there after the entry point
-- ran: a row that was in no graph must be.
--
-- The second phase drops the named graph and clears the departure marker
-- by hand in each case, so the single-graph shortcuts (a row deleted
-- outright) run with rows outside the default graph present: each takes
-- only a member.
-- ----------------------------------------------------------------------------
-- BEGIN DELETE DIFFERENTIAL
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('CREATE DATABASE w641g');
SELECT count(*) FROM pdb_cypher('CREATE (:W641N {k: ''d0''}), (:W641N {k: ''d1''})-[:W641R {k: ''dr''}]->(:W641N {k: ''d2''}), (:W641N {k: ''s0''}), (:W641N {k: ''o0''}), (:W641N {k: ''o1''})-[:W641R {k: ''or''}]->(:W641N {k: ''o2''})');
SELECT count(*) FROM pdb_cypher('USE w641g CREATE (:W641N {k: ''n0''}), (:W641N {k: ''n1''})-[:W641R {k: ''nr''}]->(:W641N {k: ''n2''})');
RESET client_min_messages;
SELECT pdb_add_node_to_graph(node_id, 'w641g') IS NOT NULL AS shared_added
  FROM pdb_nodes WHERE node_type = 'W641N' AND properties->>'k' = 's0';
UPDATE pdb_edges_topology SET in_default = false
 WHERE edge_id IN (SELECT edge_id FROM pdb_edges WHERE properties->>'k' = 'or');
UPDATE pdb_nodes SET in_default = false
 WHERE node_type = 'W641N' AND properties->>'k' IN ('o0', 'o1', 'o2');

-- The rows by their k, and the state every case is compared on: each row's
-- k with 'd' when it is in the default graph and the named graphs that
-- hold it.
CREATE FUNCTION public.w641_id(p_k text) RETURNS bigint
LANGUAGE sql AS $f$
    SELECT coalesce((SELECT node_id FROM plexaridb.pdb_nodes
                      WHERE node_type = 'W641N' AND properties->>'k' = p_k),
                    (SELECT edge_id FROM plexaridb.pdb_edges
                      WHERE edge_type = 'W641R' AND properties->>'k' = p_k),
                    999999999)
$f$;
CREATE FUNCTION public.w641_state() RETURNS text
LANGUAGE sql AS $f$
    SELECT string_agg(x, ' ' ORDER BY x) FROM (
        SELECT (n.properties->>'k') || ':' || CASE WHEN n.in_default THEN 'd' ELSE '' END
               || coalesce((SELECT string_agg(g.graph_name, ',' ORDER BY g.graph_name)
                              FROM plexaridb.pdb_node_graphs ng
                              JOIN plexaridb.pdb_graphs g USING (graph_id)
                             WHERE ng.node_id = n.node_id), '') AS x
          FROM plexaridb.pdb_nodes n WHERE n.node_type = 'W641N'
        UNION ALL
        SELECT (e.properties->>'k') || ':' || CASE WHEN e.in_default THEN 'd' ELSE '' END
               || coalesce((SELECT string_agg(g.graph_name, ',' ORDER BY g.graph_name)
                              FROM plexaridb.pdb_edge_scope es
                              JOIN plexaridb.pdb_graphs g USING (graph_id)
                             WHERE es.edge_id = e.edge_id), '')
          FROM plexaridb.pdb_edges e WHERE e.edge_type = 'W641R') s
$f$;
-- One statement in a subtransaction rolled back: its answer (or its
-- error's SQLSTATE), the state it left, and whether the target is kept.
CREATE FUNCTION public.w641_run(p_setup text, p_graph text, p_op text, p_target text)
RETURNS text LANGUAGE plpgsql AS $f$
DECLARE
    v_answer text;
    v_out text;
BEGIN
    BEGIN
        IF p_setup <> '' THEN
            EXECUTE p_setup;
        END IF;
        PERFORM set_config('plexaridb.current_graph', p_graph, true);
        BEGIN
            EXECUTE p_op INTO v_answer;
        EXCEPTION WHEN OTHERS THEN
            v_answer := 'error ' || SQLSTATE;
        END;
        v_out := v_answer || '|' || public.w641_state() || '|'
                 || (public.w641_id(p_target) <> 999999999)::text;
        RAISE EXCEPTION USING ERRCODE = 'P0641', MESSAGE = v_out;
    EXCEPTION WHEN SQLSTATE 'P0641' THEN
        RETURN SQLERRM;
    END;
END $f$;
-- The answer of a Cypher statement, as deleted nodes/relationships.
CREATE FUNCTION public.w641_cy(p_graph text, p_q text) RETURNS text
LANGUAGE sql AS $f$
    SELECT (r::jsonb->>'nodes_deleted') || '/' || (r::jsonb->>'relationships_deleted')
      FROM plexaridb.pdb_cypher(CASE WHEN p_graph = 'default' THEN '' ELSE 'USE ' || p_graph || ' ' END
                                || p_q) r
$f$;

CREATE TABLE public.w641_cases (phase text, setup text, graph text, target text, kind text);
INSERT INTO public.w641_cases
SELECT 'named', '', g, t, 'node'
  FROM unnest(ARRAY['default', 'w641g']) g,
       unnest(ARRAY['d0', 'd1', 'n0', 'n1', 's0', 'o0', 'o1', 'none']) t
UNION ALL
SELECT 'named', '', g, t, 'edge'
  FROM unnest(ARRAY['default', 'w641g']) g, unnest(ARRAY['dr', 'nr', 'or']) t;
-- entry point -> (the statement, the reference it is compared with, and
-- whether its answer is a boolean)
CREATE TABLE public.w641_entries (kind text, entry text, op text, ref text, bool_answer boolean);
INSERT INTO public.w641_entries VALUES
    ('node', 'map DELETE',
     $$SELECT public.w641_cy(%L, 'WITH {_id: %s} AS m DELETE m')$$,
     $$SELECT public.w641_cy(%L, 'MATCH (n) WHERE id(n) = %s DELETE n')$$, false),
    ('node', 'map DETACH DELETE',
     $$SELECT public.w641_cy(%L, 'WITH {_id: %s} AS m DETACH DELETE m')$$,
     $$SELECT public.w641_cy(%L, 'MATCH (n) WHERE id(n) = %s DETACH DELETE n')$$, false),
    ('node', 'pdb_delete_node_in_graph',
     $$SELECT plexaridb.pdb_delete_node_in_graph(%2$s, %1$L)::text$$,
     $$SELECT public.w641_cy(%L, 'MATCH (n) WHERE id(n) = %s DETACH DELETE n')$$, true),
    ('node', 'apoc__graph_delete_node',
     $$SELECT plexaridb.apoc__graph_delete_node(%2$s)::text$$,
     $$SELECT public.w641_cy(%L, 'MATCH (n) WHERE id(n) = %s DETACH DELETE n')$$, true),
    ('edge', 'map DELETE',
     $$SELECT public.w641_cy(%L, 'WITH {_id: %s, _type: ''W641R''} AS r DELETE r')$$,
     $$SELECT public.w641_cy(%L, 'MATCH ()-[r]->() WHERE id(r) = %s DELETE r')$$, false),
    ('edge', 'pdb_delete_edge_in_graph',
     $$SELECT plexaridb.pdb_delete_edge_in_graph(%2$s, %1$L)::text$$,
     $$SELECT public.w641_cy(%L, 'MATCH ()-[r]->() WHERE id(r) = %s DELETE r')$$, true),
    ('edge', 'apoc__graph_delete_edge',
     $$SELECT plexaridb.apoc__graph_delete_edge(%2$s)::text$$,
     $$SELECT public.w641_cy(%L, 'MATCH ()-[r]->() WHERE id(r) = %s DELETE r')$$, true);

-- Each case: the reference's answer, whether the entry point agrees with it
-- (the same rows and memberships left, and the same answer: a boolean is
-- true exactly when the reference deleted something), and whether the
-- target row is kept.
CREATE FUNCTION public.w641_report(p_phase text)
RETURNS TABLE (graph text, target text, entry text, reference text, agrees boolean, kept boolean)
LANGUAGE sql AS $f$
    SELECT c.graph, c.target, e.entry, split_part(r.out, '|', 1),
           split_part(o.out, '|', 2) = split_part(r.out, '|', 2)
           AND CASE WHEN e.bool_answer
                    THEN split_part(o.out, '|', 1) =
                         (split_part(r.out, '|', 1) ~ '^([1-9]|0/[1-9])')::text
                    ELSE split_part(o.out, '|', 1) = split_part(r.out, '|', 1) END,
           split_part(o.out, '|', 3)::boolean
      FROM public.w641_cases c
      JOIN public.w641_entries e ON e.kind = c.kind
     CROSS JOIN LATERAL (SELECT public.w641_run(c.setup, c.graph,
                                format(e.ref, c.graph, public.w641_id(c.target)), c.target) AS out) r
     CROSS JOIN LATERAL (SELECT public.w641_run(c.setup, c.graph,
                                format(e.op, c.graph, public.w641_id(c.target)), c.target) AS out) o
     WHERE c.phase = p_phase
     ORDER BY c.kind DESC, c.graph, c.target, e.entry
$f$;
SELECT * FROM public.w641_report('named');

-- The single-graph shortcuts: the named graph gone, and the marker cleared
-- in each case, with the rows in no graph still present.
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('DROP DATABASE w641g');
RESET client_min_messages;
SELECT count(*) AS graphs_left FROM pdb_graphs;
INSERT INTO public.w641_cases
SELECT 'alone', 'DELETE FROM plexaridb.pdb_default_graph_partial', 'default', t, 'node'
  FROM unnest(ARRAY['d0', 'd1', 'o0', 'o1', 'none']) t
UNION ALL
SELECT 'alone', 'DELETE FROM plexaridb.pdb_default_graph_partial', 'default', t, 'edge'
  FROM unnest(ARRAY['dr', 'or']) t;
SELECT * FROM public.w641_report('alone');
-- END DELETE DIFFERENTIAL

-- Row security on a delete by a map's `_id`: a node the caller's policies
-- hide is left alone, with its relationships, and the answer is the one an
-- id that does not exist gets.  PostgreSQL's own answer for the hidden node
-- is no row.  The tenant sees her relationship to the hidden node, so a
-- delete that went past the hidden node's lock would reach it.
BEGIN;
SET client_min_messages TO warning;
DROP ROLE IF EXISTS w641_tenant;
CREATE ROLE w641_tenant;
SELECT pdb_grant_tenant_access('w641_tenant') IS NOT NULL AS tenant_granted;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (964101, 'W641T', ARRAY['W641T'], '{"creator_id": "alice"}'),
    (964102, 'W641T', ARRAY['W641T'], '{"creator_id": "bob"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (964201, 964101, 964102, 'W641TR', '{"creator_id": "alice"}');
SELECT pdb_enable_user_isolation() IS NOT NULL AS tenant_isolation_on;
SET client_min_messages TO notice;
SET plexaridb.current_user_id = 'alice';
SET ROLE w641_tenant;
SELECT count(*) AS postgres_shows_hidden_node FROM pdb_nodes WHERE node_id = 964102;
SELECT count(*) AS tenant_sees_her_relationship FROM pdb_edges_topology WHERE edge_id = 964201;
SELECT public.w641_cy('default', 'WITH {_id: 964102} AS m DETACH DELETE m') AS hidden_detach,
       public.w641_cy('default', 'WITH {_id: 964102} AS m DELETE m') AS hidden_delete,
       public.w641_cy('default', 'WITH {_id: 999999999} AS m DETACH DELETE m') AS absent_detach,
       pdb_delete_node_in_graph(964102) AS hidden_helper,
       apoc__graph_delete_node(964102) AS hidden_apoc;
RESET ROLE;
SELECT node_id, in_default FROM pdb_nodes WHERE node_type = 'W641T' ORDER BY node_id;
SELECT edge_id, in_default FROM pdb_edges_topology WHERE edge_id = 964201;
ROLLBACK;
RESET plexaridb.current_user_id;

-- The collection primitives collect only a row the transaction's own
-- delete has just taken out of a graph: called directly, they refuse.
DO $w641gc$
BEGIN
    BEGIN
        PERFORM plexaridb.pdb_scope_gc_node(public.w641_id('o0'));
        RAISE NOTICE 'pdb_scope_gc_node collected';
    EXCEPTION WHEN object_not_in_prerequisite_state THEN
        RAISE NOTICE 'pdb_scope_gc_node refused: %', SQLSTATE;
    END;
    BEGIN
        PERFORM plexaridb.pdb_scope_gc_edge(public.w641_id('or'));
        RAISE NOTICE 'pdb_scope_gc_edge collected';
    EXCEPTION WHEN object_not_in_prerequisite_state THEN
        RAISE NOTICE 'pdb_scope_gc_edge refused: %', SQLSTATE;
    END;
END
$w641gc$;
SELECT count(*) AS no_graph_rows_kept FROM pdb_nodes
 WHERE node_type = 'W641N' AND properties->>'k' IN ('o0', 'o1', 'o2');

DROP FUNCTION public.w641_report(text);
DROP TABLE public.w641_entries, public.w641_cases;
DROP FUNCTION public.w641_cy(text, text);
DROP FUNCTION public.w641_run(text, text, text, text);
DROP FUNCTION public.w641_state();
DROP FUNCTION public.w641_id(text);

-- A removal of a row nested inside a delete of the same row: a trigger on
-- the graph tables calls _pdb_membership_remove while a Cypher DELETE or a
-- SQL delete helper is under way.  The enclosing delete keeps the row's
-- registration and judges it at its own settle, so each delete answers as
-- it does with no trigger: an unrestricted session's delete collects the
-- row it locked, and a restricted session whose collection a policy
-- refuses is refused, whichever table fires the trigger and whether the
-- nested removal runs before or after the enclosing one.  A named graph
-- exists throughout, so the deletes take the membership-removal path, not
-- the single-graph row delete.
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('CREATE DATABASE w647g');
DROP ROLE IF EXISTS w647_tenant;
CREATE ROLE w647_tenant;
SELECT pdb_grant_tenant_access('w647_tenant') IS NOT NULL AS tenant_granted;
GRANT EXECUTE ON FUNCTION plexaridb._pdb_membership_remove(text, bigint, integer, boolean)
    TO w647_tenant;
RESET client_min_messages;
CREATE FUNCTION public.w647_nested() RETURNS trigger LANGUAGE plpgsql
    SET search_path = plexaridb, pg_catalog AS $f$
BEGIN
    PERFORM plexaridb._pdb_membership_remove(TG_ARGV[0], TG_ARGV[1]::bigint, 1, false);
    RETURN NULL;
END $f$;
-- One delete, with a trigger on p_trg (or none), as p_who: its answer or
-- the error's SQLSTATE, then the rows' state read as the superuser;
-- everything is rolled back.
CREATE FUNCTION public.w647_run(p_trg text, p_who text, p_kind text, p_op text)
RETURNS text LANGUAGE plpgsql AS $f$
DECLARE
    ans text;
BEGIN
    BEGIN
        INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties) VALUES
            (964701, 'W647N', ARRAY['W647N'], '{"creator_id": "alice"}'),
            (964702, 'W647N', ARRAY['W647N'], '{"creator_id": "alice"}');
        INSERT INTO plexaridb.pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
            (964711, 964701, 964702, 'W647R', '{"creator_id": "alice"}');
        PERFORM set_config('client_min_messages', 'warning', true);
        PERFORM plexaridb.pdb_enable_user_isolation();
        CREATE POLICY w647_no_delete ON plexaridb.pdb_nodes AS RESTRICTIVE FOR DELETE
            USING (false);
        IF p_trg <> 'none' THEN
            EXECUTE format('CREATE TRIGGER w647_nested AFTER UPDATE OF in_default ON plexaridb.%I '
                           'FOR EACH ROW EXECUTE FUNCTION public.w647_nested(%L, %L)',
                           p_trg, p_kind, CASE p_kind WHEN 'node' THEN 964701 ELSE 964711 END);
        END IF;
        IF p_who = 'tenant' THEN
            PERFORM set_config('plexaridb.current_user_id', 'alice', true);
            SET LOCAL ROLE w647_tenant;
        END IF;
        BEGIN
            EXECUTE p_op INTO ans;
        EXCEPTION WHEN OTHERS THEN
            ans := 'error ' || SQLSTATE;
        END;
        RESET ROLE;
        PERFORM set_config('plexaridb.current_user_id', '', true);
        SELECT ans || ' | node ' || coalesce((SELECT CASE WHEN in_default THEN 'in default' ELSE 'in no graph' END
                                                FROM plexaridb.pdb_nodes WHERE node_id = 964701), 'gone')
                   || ' | relationship ' || coalesce((SELECT CASE WHEN in_default THEN 'in default' ELSE 'in no graph' END
                                                FROM plexaridb.pdb_edges_topology WHERE edge_id = 964711), 'gone')
          INTO ans;
        RAISE EXCEPTION USING ERRCODE = 'P0647', MESSAGE = ans;
    EXCEPTION WHEN SQLSTATE 'P0647' THEN
        RETURN SQLERRM;
    END;
END $f$;
WITH ops(entry, kind, op) AS (VALUES
    ('DETACH DELETE', 'node',
     $$SELECT count(*)::text FROM plexaridb.pdb_cypher('MATCH (n:W647N) WHERE id(n) = 964701 DETACH DELETE n')$$),
    ('pdb_delete_node_in_graph', 'node',
     $$SELECT plexaridb.pdb_delete_node_in_graph(964701)::text$$),
    ('DELETE of a relationship', 'edge',
     $$SELECT count(*)::text FROM plexaridb.pdb_cypher('MATCH ()-[r:W647R]->() DELETE r')$$)),
runs AS (
    SELECT o.entry, w.who, t.trg, public.w647_run(t.trg, w.who, o.kind, o.op) AS outcome
      FROM ops o, unnest(ARRAY['owner', 'tenant']) w(who),
           unnest(ARRAY['none', 'pdb_nodes', 'pdb_edges_topology']) t(trg))
SELECT r.entry, r.who, r.trg AS trigger_on, r.outcome,
       r.outcome = b.outcome AS same_as_untriggered
  FROM runs r JOIN runs b ON b.entry = r.entry AND b.who = r.who AND b.trg = 'none'
 ORDER BY r.entry, r.who, r.trg;
DROP FUNCTION public.w647_run(text, text, text, text);
DROP FUNCTION public.w647_nested();
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('DROP DATABASE w647g');
DROP OWNED BY w647_tenant;
DROP ROLE w647_tenant;
RESET client_min_messages;
