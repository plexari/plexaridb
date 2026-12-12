-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file

-- Walk shapes under row security answered from the graph store.
--
-- Beside the shapes plexaridb_rls_store holds, these read the store under
-- the statement's row-security rules too, each node judged by the caller's
-- policies and scope and each relationship by its type and both endpoints:
-- the one hop with no relationship type (its relationships named by their
-- own types), the one hop into a labelled node, the walk that returns its
-- paths or its relationship lists (a relationship predicate on a path
-- included), the forward chain's bounded selection (ORDER BY ... LIMIT)
-- and the chain walked back from a terminal the seed query finds.  Every
-- read runs with plexaridb.store_row_filter on and off: store_agrees says
-- the two answers are the same rows (in the order the query gives, where
-- it orders), store_judged that the filter admitted a node for the first.
-- A path or a relationship list holds no node the caller cannot read
-- (no_hidden: every node and every relationship's two ends is a row of
-- pdb_nodes the caller selects).
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_rlsw_t, pdb_test_rlsw_l, pdb_test_rlsw_own, pdb_test_rlsw_deny, pdb_test_rlsw_all, pdb_test_rlsw_props, pdb_test_rlsw_sub;
RESET client_min_messages;
SELECT current_user AS rlsw_owner \gset
CREATE ROLE pdb_test_rlsw_t LOGIN;
CREATE ROLE pdb_test_rlsw_l LOGIN;
CREATE ROLE pdb_test_rlsw_own LOGIN;
CREATE ROLE pdb_test_rlsw_deny LOGIN;
CREATE ROLE pdb_test_rlsw_all LOGIN;
CREATE ROLE pdb_test_rlsw_props LOGIN;
CREATE ROLE pdb_test_rlsw_sub LOGIN;
ALTER ROLE pdb_test_rlsw_t SET plexaridb.tenant_id = 't1';
ALTER ROLE pdb_test_rlsw_l SET plexaridb.allowed_labels = 'W497WP';
SELECT bool_and(pdb_grant_tenant_access(r) IS NOT NULL) AS rlsw_granted
  FROM unnest(ARRAY['pdb_test_rlsw_t', 'pdb_test_rlsw_l', 'pdb_test_rlsw_own', 'pdb_test_rlsw_deny', 'pdb_test_rlsw_all', 'pdb_test_rlsw_props', 'pdb_test_rlsw_sub']) r;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9497201, 'W497WP', ARRAY['W497WP'], '{"k": 1, "tenant_id": "t1"}'),
    (9497202, 'W497WP', ARRAY['W497WP'], '{"k": 2, "tenant_id": "t1"}'),
    (9497203, 'W497WP', ARRAY['W497WP'], '{"k": 3, "tenant_id": "t2"}'),
    (9497204, 'W497WQ', ARRAY['W497WQ'], '{"k": 4, "tenant_id": "t1"}'),
    (9497205, 'W497WP', ARRAY['W497WP'], '{"k": 5, "tenant_id": "t1"}'),
    (9497206, 'W497WP', ARRAY['W497WP'], '{"k": 6, "tenant_id": "t1"}'),
    (9497207, 'W497WP', ARRAY['W497WP'], '{"k": 7, "tenant_id": "t1"}'),
    (9497208, 'W497WP', ARRAY['W497WP'], '{"k": 8, "tenant_id": "t2"}'),
    (9497209, 'W497WQ', ARRAY['W497WQ'], '{"k": 9, "tenant_id": "t1"}'),
    (9497210, 'W497WN', ARRAY[]::text[], '{"k": 10, "tenant_id": "t1"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9497301, 9497201, 9497202, 'W497WK', '{"w": 1}'),
    (9497302, 9497201, 9497203, 'W497WK', '{"w": 1}'),
    (9497303, 9497201, 9497204, 'W497WK', '{"w": 1}'),
    (9497304, 9497202, 9497205, 'W497WK', '{"w": 2}'),
    (9497305, 9497203, 9497206, 'W497WK', '{"w": 1}'),
    (9497306, 9497204, 9497207, 'W497WK', '{"w": 1}'),
    (9497307, 9497205, 9497201, 'W497WK', '{"w": 1}'),
    (9497308, 9497203, 9497207, 'W497WK', '{"w": 1}'),
    (9497309, 9497208, 9497202, 'W497WK', '{"w": 1}'),
    (9497310, 9497201, 9497210, 'W497WK', '{"w": 1}'),
    (9497311, 9497206, 9497209, 'W497WK', '{"w": 1}'),
    (9497312, 9497203, 9497205, 'W497WK', '{"w": 1}'),
    (9497313, 9497205, 9497206, 'W497WK', '{"w": 1}'),
    (9497321, 9497201, 9497205, 'W497WH', '{}'),
    (9497322, 9497202, 9497207, 'W497WH', '{}'),
    (9497323, 9497204, 9497209, 'W497WH', '{}'),
    (9497324, 9497203, 9497201, 'W497WH', '{}');
-- A label of its own with one relationship type between its nodes only,
-- for the count of a typed hop: both tenants, a self-loop (9497345), a
-- parallel pair (9497341 and 9497346), relationships with a hidden source,
-- a hidden destination and both, and a second type between the same nodes.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9497241, 'W497WC', ARRAY['W497WC'], '{"k": 11, "tenant_id": "t1"}'),
    (9497242, 'W497WC', ARRAY['W497WC'], '{"k": 12, "tenant_id": "t1"}'),
    (9497243, 'W497WC', ARRAY['W497WC'], '{"k": 13, "tenant_id": "t2"}'),
    (9497244, 'W497WC', ARRAY['W497WC'], '{"k": 3, "tenant_id": "t1"}'),
    (9497245, 'W497WC', ARRAY['W497WC'], '{"k": 15, "tenant_id": "t2"}'),
    (9497246, 'W497WC', ARRAY['W497WC'], '{"k": 16, "tenant_id": "t1"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (9497341, 9497241, 9497242, 'W497WCK'),
    (9497342, 9497241, 9497243, 'W497WCK'),
    (9497343, 9497243, 9497242, 'W497WCK'),
    (9497344, 9497243, 9497245, 'W497WCK'),
    (9497345, 9497242, 9497242, 'W497WCK'),
    (9497346, 9497241, 9497242, 'W497WCK'),
    (9497347, 9497244, 9497246, 'W497WCK'),
    (9497348, 9497246, 9497244, 'W497WCK'),
    (9497349, 9497241, 9497246, 'W497WCH');
-- a key the forward chain's bounded selection reads from the store
SELECT count(pdb_store_register_hot_property('k', t)) AS rlsw_keys
  FROM unnest(ARRAY['W497WP', 'W497WQ', 'W497WN']) t;
SET client_min_messages = warning;
SELECT pdb_enable_rls() IS NOT NULL AS rlsw_rls_on;
SELECT public.test_store_build() IS NOT NULL AS rlsw_built;
RESET client_min_messages;
-- the site's own policies, one role each: a node hidden by id, every node
-- hidden, nothing hidden, a property read, and a sub-select the filter
-- leaves to the SQL form (a correlated EXISTS under NOT)
CREATE POLICY rlsw_own ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_rlsw_own USING (node_id <> 9497203);
CREATE POLICY rlsw_deny ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_rlsw_deny USING (false);
CREATE POLICY rlsw_props ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_rlsw_props USING ((properties->>'k')::int <> 3);
CREATE POLICY rlsw_sub ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_rlsw_sub USING (NOT EXISTS (SELECT 1 WHERE pdb_nodes.node_id = 9497203));

\connect - pdb_test_rlsw_t
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN type(r), id(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any' AS rlsw_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN type(r), id(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[r]-(b) WHERE id(a) = 9497205 RETURN type(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any_in' AS rlsw_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[r]-(b) WHERE id(a) = 9497205 RETURN type(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]-(b) WHERE id(a) = 9497202 RETURN type(r), id(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any_both' AS rlsw_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]-(b) WHERE id(a) = 9497202 RETURN type(r), id(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN r, b.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any_rel' AS rlsw_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN r, b.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP) WHERE id(a) = 9497201 RETURN id(b), b.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_label' AS rlsw_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP) WHERE id(a) = 9497201 RETURN id(b), b.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP)-[:W497WK]->(c:W497WP) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_label' AS rlsw_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP)-[:W497WK]->(c:W497WP) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | id(x)] AS rs$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path' AS rlsw_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | id(x)] AS rs$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN p$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_full' AS rlsw_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN p$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [x IN r | id(x)] AS rs, id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_rels' AS rlsw_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [x IN r | id(x)] AS rs, id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN r$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_rels_full' AS rlsw_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN r$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_label' AS rlsw_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3 {w: 1}]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_pred' AS rlsw_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3 {w: 1}]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)<-[:W497WK*1..2]-(c) WHERE id(a) = 9497207 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_back' AS rlsw_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)<-[:W497WK*1..2]-(c) WHERE id(a) = 9497207 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[*1..2]-(c) WHERE id(a) = 9497202 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | type(x)] AS ts$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_any' AS rlsw_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[*1..2]-(c) WHERE id(a) = 9497202 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | type(x)] AS ts$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_label' AS rlsw_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY o)::text, '{}') AS a_store FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c) WHERE id(a) = 9497201 RETURN id(b), c.k ORDER BY c.k DESC LIMIT 2$q$) WITH ORDINALITY t(r, o)) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_topk' AS rlsw_tenant, coalesce(array_agg(x ORDER BY o)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY o)::text, '{}') AS answer FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c) WHERE id(a) = 9497201 RETURN id(b), c.k ORDER BY c.k DESC LIMIT 2$q$) WITH ORDINALITY t(r, o)) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY o)::text, '{}') AS a_store FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c) WHERE a.k IN [1, 2, 3, 8] RETURN id(a), c.k ORDER BY c.k, id(a) LIMIT 3$q$) WITH ORDINALITY t(r, o)) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_topk_asc' AS rlsw_tenant, coalesce(array_agg(x ORDER BY o)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY o)::text, '{}') AS answer FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c) WHERE a.k IN [1, 2, 3, 8] RETURN id(a), c.k ORDER BY c.k, id(a) LIMIT 3$q$) WITH ORDINALITY t(r, o)) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c {k: 7}) RETURN id(a), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_back' AS rlsw_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c {k: 7}) RETURN id(a), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c {tenant_id: 't1'}) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_back_fwd' AS rlsw_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c {tenant_id: 't1'}) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c)-[:W497WK]->(d {k: 9}) RETURN id(a), id(b), id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_back3' AS rlsw_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c)-[:W497WK]->(d {k: 9}) RETURN id(a), id(b), id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT 'path' AS rlsw_tenant_no_hidden, coalesce(bool_and(v::bigint IN (SELECT node_id FROM pdb_nodes)), true) AS no_hidden, count(*) AS ends FROM pdb_cypher($q$MATCH p = (a)-[*1..3]-(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] + [x IN relationships(p) | id(startNode(x))] + [x IN relationships(p) | id(endNode(x))] AS ids$q$) r, jsonb_array_elements_text(r::jsonb -> 'ids') v;
SELECT 'path' AS rlsw_tenant_no_hidden, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 > 0 AS store_judged;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT 'rels' AS rlsw_tenant_no_hidden, coalesce(bool_and(v::bigint IN (SELECT node_id FROM pdb_nodes)), true) AS no_hidden, count(*) AS ends FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [x IN r | id(startNode(x))] + [x IN r | id(endNode(x))] AS ids$q$) r, jsonb_array_elements_text(r::jsonb -> 'ids') v;
SELECT 'rels' AS rlsw_tenant_no_hidden, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 > 0 AS store_judged;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT 'hop' AS rlsw_tenant_no_hidden, coalesce(bool_and(v::bigint IN (SELECT node_id FROM pdb_nodes)), true) AS no_hidden, count(*) AS ends FROM pdb_cypher($q$MATCH (a)-[r]-(b) WHERE id(a) = 9497202 RETURN [id(startNode(r)), id(endNode(r))] AS ids$q$) r, jsonb_array_elements_text(r::jsonb -> 'ids') v;
SELECT 'hop' AS rlsw_tenant_no_hidden, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 > 0 AS store_judged;
\connect - pdb_test_rlsw_l
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN type(r), id(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any' AS rlsw_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN type(r), id(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[r]-(b) WHERE id(a) = 9497205 RETURN type(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any_in' AS rlsw_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[r]-(b) WHERE id(a) = 9497205 RETURN type(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]-(b) WHERE id(a) = 9497202 RETURN type(r), id(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any_both' AS rlsw_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]-(b) WHERE id(a) = 9497202 RETURN type(r), id(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN r, b.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any_rel' AS rlsw_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN r, b.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP) WHERE id(a) = 9497201 RETURN id(b), b.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_label' AS rlsw_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP) WHERE id(a) = 9497201 RETURN id(b), b.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP)-[:W497WK]->(c:W497WP) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_label' AS rlsw_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP)-[:W497WK]->(c:W497WP) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | id(x)] AS rs$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path' AS rlsw_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | id(x)] AS rs$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN p$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_full' AS rlsw_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN p$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [x IN r | id(x)] AS rs, id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_rels' AS rlsw_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [x IN r | id(x)] AS rs, id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN r$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_rels_full' AS rlsw_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN r$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_label' AS rlsw_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3 {w: 1}]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_pred' AS rlsw_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3 {w: 1}]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)<-[:W497WK*1..2]-(c) WHERE id(a) = 9497207 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_back' AS rlsw_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)<-[:W497WK*1..2]-(c) WHERE id(a) = 9497207 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[*1..2]-(c) WHERE id(a) = 9497202 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | type(x)] AS ts$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_any' AS rlsw_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[*1..2]-(c) WHERE id(a) = 9497202 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | type(x)] AS ts$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_label' AS rlsw_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY o)::text, '{}') AS a_store FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c) WHERE id(a) = 9497201 RETURN id(b), c.k ORDER BY c.k DESC LIMIT 2$q$) WITH ORDINALITY t(r, o)) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_topk' AS rlsw_label, coalesce(array_agg(x ORDER BY o)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY o)::text, '{}') AS answer FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c) WHERE id(a) = 9497201 RETURN id(b), c.k ORDER BY c.k DESC LIMIT 2$q$) WITH ORDINALITY t(r, o)) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY o)::text, '{}') AS a_store FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c) WHERE a.k IN [1, 2, 3, 8] RETURN id(a), c.k ORDER BY c.k, id(a) LIMIT 3$q$) WITH ORDINALITY t(r, o)) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_topk_asc' AS rlsw_label, coalesce(array_agg(x ORDER BY o)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY o)::text, '{}') AS answer FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c) WHERE a.k IN [1, 2, 3, 8] RETURN id(a), c.k ORDER BY c.k, id(a) LIMIT 3$q$) WITH ORDINALITY t(r, o)) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c {k: 7}) RETURN id(a), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_back' AS rlsw_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c {k: 7}) RETURN id(a), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c {tenant_id: 't1'}) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_back_fwd' AS rlsw_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c {tenant_id: 't1'}) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c)-[:W497WK]->(d {k: 9}) RETURN id(a), id(b), id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_back3' AS rlsw_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c)-[:W497WK]->(d {k: 9}) RETURN id(a), id(b), id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT 'path' AS rlsw_label_no_hidden, coalesce(bool_and(v::bigint IN (SELECT node_id FROM pdb_nodes)), true) AS no_hidden, count(*) AS ends FROM pdb_cypher($q$MATCH p = (a)-[*1..3]-(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] + [x IN relationships(p) | id(startNode(x))] + [x IN relationships(p) | id(endNode(x))] AS ids$q$) r, jsonb_array_elements_text(r::jsonb -> 'ids') v;
SELECT 'path' AS rlsw_label_no_hidden, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 > 0 AS store_judged;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT 'rels' AS rlsw_label_no_hidden, coalesce(bool_and(v::bigint IN (SELECT node_id FROM pdb_nodes)), true) AS no_hidden, count(*) AS ends FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [x IN r | id(startNode(x))] + [x IN r | id(endNode(x))] AS ids$q$) r, jsonb_array_elements_text(r::jsonb -> 'ids') v;
SELECT 'rels' AS rlsw_label_no_hidden, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 > 0 AS store_judged;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT 'hop' AS rlsw_label_no_hidden, coalesce(bool_and(v::bigint IN (SELECT node_id FROM pdb_nodes)), true) AS no_hidden, count(*) AS ends FROM pdb_cypher($q$MATCH (a)-[r]-(b) WHERE id(a) = 9497202 RETURN [id(startNode(r)), id(endNode(r))] AS ids$q$) r, jsonb_array_elements_text(r::jsonb -> 'ids') v;
SELECT 'hop' AS rlsw_label_no_hidden, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 > 0 AS store_judged;
\connect - pdb_test_rlsw_own
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN type(r), id(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any' AS rlsw_own, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN type(r), id(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[r]-(b) WHERE id(a) = 9497205 RETURN type(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any_in' AS rlsw_own, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[r]-(b) WHERE id(a) = 9497205 RETURN type(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]-(b) WHERE id(a) = 9497202 RETURN type(r), id(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any_both' AS rlsw_own, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]-(b) WHERE id(a) = 9497202 RETURN type(r), id(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN r, b.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any_rel' AS rlsw_own, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN r, b.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP) WHERE id(a) = 9497201 RETURN id(b), b.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_label' AS rlsw_own, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP) WHERE id(a) = 9497201 RETURN id(b), b.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP)-[:W497WK]->(c:W497WP) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_label' AS rlsw_own, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP)-[:W497WK]->(c:W497WP) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | id(x)] AS rs$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path' AS rlsw_own, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | id(x)] AS rs$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN p$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_full' AS rlsw_own, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN p$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [x IN r | id(x)] AS rs, id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_rels' AS rlsw_own, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [x IN r | id(x)] AS rs, id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN r$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_rels_full' AS rlsw_own, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN r$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_label' AS rlsw_own, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3 {w: 1}]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_pred' AS rlsw_own, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3 {w: 1}]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)<-[:W497WK*1..2]-(c) WHERE id(a) = 9497207 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_back' AS rlsw_own, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)<-[:W497WK*1..2]-(c) WHERE id(a) = 9497207 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[*1..2]-(c) WHERE id(a) = 9497202 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | type(x)] AS ts$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_any' AS rlsw_own, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[*1..2]-(c) WHERE id(a) = 9497202 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | type(x)] AS ts$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_label' AS rlsw_own, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY o)::text, '{}') AS a_store FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c) WHERE id(a) = 9497201 RETURN id(b), c.k ORDER BY c.k DESC LIMIT 2$q$) WITH ORDINALITY t(r, o)) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_topk' AS rlsw_own, coalesce(array_agg(x ORDER BY o)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY o)::text, '{}') AS answer FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c) WHERE id(a) = 9497201 RETURN id(b), c.k ORDER BY c.k DESC LIMIT 2$q$) WITH ORDINALITY t(r, o)) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY o)::text, '{}') AS a_store FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c) WHERE a.k IN [1, 2, 3, 8] RETURN id(a), c.k ORDER BY c.k, id(a) LIMIT 3$q$) WITH ORDINALITY t(r, o)) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_topk_asc' AS rlsw_own, coalesce(array_agg(x ORDER BY o)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY o)::text, '{}') AS answer FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c) WHERE a.k IN [1, 2, 3, 8] RETURN id(a), c.k ORDER BY c.k, id(a) LIMIT 3$q$) WITH ORDINALITY t(r, o)) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c {k: 7}) RETURN id(a), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_back' AS rlsw_own, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c {k: 7}) RETURN id(a), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c {tenant_id: 't1'}) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_back_fwd' AS rlsw_own, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c {tenant_id: 't1'}) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c)-[:W497WK]->(d {k: 9}) RETURN id(a), id(b), id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_back3' AS rlsw_own, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c)-[:W497WK]->(d {k: 9}) RETURN id(a), id(b), id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT 'path' AS rlsw_own_no_hidden, coalesce(bool_and(v::bigint IN (SELECT node_id FROM pdb_nodes)), true) AS no_hidden, count(*) AS ends FROM pdb_cypher($q$MATCH p = (a)-[*1..3]-(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] + [x IN relationships(p) | id(startNode(x))] + [x IN relationships(p) | id(endNode(x))] AS ids$q$) r, jsonb_array_elements_text(r::jsonb -> 'ids') v;
SELECT 'path' AS rlsw_own_no_hidden, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 > 0 AS store_judged;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT 'rels' AS rlsw_own_no_hidden, coalesce(bool_and(v::bigint IN (SELECT node_id FROM pdb_nodes)), true) AS no_hidden, count(*) AS ends FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [x IN r | id(startNode(x))] + [x IN r | id(endNode(x))] AS ids$q$) r, jsonb_array_elements_text(r::jsonb -> 'ids') v;
SELECT 'rels' AS rlsw_own_no_hidden, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 > 0 AS store_judged;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT 'hop' AS rlsw_own_no_hidden, coalesce(bool_and(v::bigint IN (SELECT node_id FROM pdb_nodes)), true) AS no_hidden, count(*) AS ends FROM pdb_cypher($q$MATCH (a)-[r]-(b) WHERE id(a) = 9497202 RETURN [id(startNode(r)), id(endNode(r))] AS ids$q$) r, jsonb_array_elements_text(r::jsonb -> 'ids') v;
SELECT 'hop' AS rlsw_own_no_hidden, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 > 0 AS store_judged;
\connect - pdb_test_rlsw_deny
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN type(r), id(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any' AS rlsw_deny, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN type(r), id(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[r]-(b) WHERE id(a) = 9497205 RETURN type(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any_in' AS rlsw_deny, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[r]-(b) WHERE id(a) = 9497205 RETURN type(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]-(b) WHERE id(a) = 9497202 RETURN type(r), id(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any_both' AS rlsw_deny, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]-(b) WHERE id(a) = 9497202 RETURN type(r), id(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN r, b.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any_rel' AS rlsw_deny, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN r, b.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP) WHERE id(a) = 9497201 RETURN id(b), b.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_label' AS rlsw_deny, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP) WHERE id(a) = 9497201 RETURN id(b), b.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP)-[:W497WK]->(c:W497WP) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_label' AS rlsw_deny, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP)-[:W497WK]->(c:W497WP) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | id(x)] AS rs$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path' AS rlsw_deny, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | id(x)] AS rs$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN p$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_full' AS rlsw_deny, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN p$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [x IN r | id(x)] AS rs, id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_rels' AS rlsw_deny, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [x IN r | id(x)] AS rs, id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN r$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_rels_full' AS rlsw_deny, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN r$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_label' AS rlsw_deny, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3 {w: 1}]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_pred' AS rlsw_deny, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3 {w: 1}]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)<-[:W497WK*1..2]-(c) WHERE id(a) = 9497207 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_back' AS rlsw_deny, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)<-[:W497WK*1..2]-(c) WHERE id(a) = 9497207 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[*1..2]-(c) WHERE id(a) = 9497202 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | type(x)] AS ts$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_any' AS rlsw_deny, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[*1..2]-(c) WHERE id(a) = 9497202 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | type(x)] AS ts$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_label' AS rlsw_deny, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY o)::text, '{}') AS a_store FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c) WHERE id(a) = 9497201 RETURN id(b), c.k ORDER BY c.k DESC LIMIT 2$q$) WITH ORDINALITY t(r, o)) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_topk' AS rlsw_deny, coalesce(array_agg(x ORDER BY o)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY o)::text, '{}') AS answer FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c) WHERE id(a) = 9497201 RETURN id(b), c.k ORDER BY c.k DESC LIMIT 2$q$) WITH ORDINALITY t(r, o)) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY o)::text, '{}') AS a_store FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c) WHERE a.k IN [1, 2, 3, 8] RETURN id(a), c.k ORDER BY c.k, id(a) LIMIT 3$q$) WITH ORDINALITY t(r, o)) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_topk_asc' AS rlsw_deny, coalesce(array_agg(x ORDER BY o)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY o)::text, '{}') AS answer FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c) WHERE a.k IN [1, 2, 3, 8] RETURN id(a), c.k ORDER BY c.k, id(a) LIMIT 3$q$) WITH ORDINALITY t(r, o)) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c {k: 7}) RETURN id(a), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_back' AS rlsw_deny, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c {k: 7}) RETURN id(a), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c {tenant_id: 't1'}) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_back_fwd' AS rlsw_deny, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c {tenant_id: 't1'}) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c)-[:W497WK]->(d {k: 9}) RETURN id(a), id(b), id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_back3' AS rlsw_deny, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c)-[:W497WK]->(d {k: 9}) RETURN id(a), id(b), id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT 'path' AS rlsw_deny_no_hidden, coalesce(bool_and(v::bigint IN (SELECT node_id FROM pdb_nodes)), true) AS no_hidden, count(*) AS ends FROM pdb_cypher($q$MATCH p = (a)-[*1..3]-(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] + [x IN relationships(p) | id(startNode(x))] + [x IN relationships(p) | id(endNode(x))] AS ids$q$) r, jsonb_array_elements_text(r::jsonb -> 'ids') v;
SELECT 'path' AS rlsw_deny_no_hidden, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 > 0 AS store_judged;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT 'rels' AS rlsw_deny_no_hidden, coalesce(bool_and(v::bigint IN (SELECT node_id FROM pdb_nodes)), true) AS no_hidden, count(*) AS ends FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [x IN r | id(startNode(x))] + [x IN r | id(endNode(x))] AS ids$q$) r, jsonb_array_elements_text(r::jsonb -> 'ids') v;
SELECT 'rels' AS rlsw_deny_no_hidden, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 > 0 AS store_judged;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT 'hop' AS rlsw_deny_no_hidden, coalesce(bool_and(v::bigint IN (SELECT node_id FROM pdb_nodes)), true) AS no_hidden, count(*) AS ends FROM pdb_cypher($q$MATCH (a)-[r]-(b) WHERE id(a) = 9497202 RETURN [id(startNode(r)), id(endNode(r))] AS ids$q$) r, jsonb_array_elements_text(r::jsonb -> 'ids') v;
SELECT 'hop' AS rlsw_deny_no_hidden, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 > 0 AS store_judged;
\connect - pdb_test_rlsw_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN type(r), id(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any' AS rlsw_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN type(r), id(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[r]-(b) WHERE id(a) = 9497205 RETURN type(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any_in' AS rlsw_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[r]-(b) WHERE id(a) = 9497205 RETURN type(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]-(b) WHERE id(a) = 9497202 RETURN type(r), id(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any_both' AS rlsw_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]-(b) WHERE id(a) = 9497202 RETURN type(r), id(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN r, b.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any_rel' AS rlsw_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN r, b.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP) WHERE id(a) = 9497201 RETURN id(b), b.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_label' AS rlsw_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP) WHERE id(a) = 9497201 RETURN id(b), b.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP)-[:W497WK]->(c:W497WP) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_label' AS rlsw_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP)-[:W497WK]->(c:W497WP) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | id(x)] AS rs$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path' AS rlsw_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | id(x)] AS rs$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN p$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_full' AS rlsw_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN p$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [x IN r | id(x)] AS rs, id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_rels' AS rlsw_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [x IN r | id(x)] AS rs, id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN r$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_rels_full' AS rlsw_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN r$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_label' AS rlsw_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3 {w: 1}]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_pred' AS rlsw_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3 {w: 1}]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)<-[:W497WK*1..2]-(c) WHERE id(a) = 9497207 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_back' AS rlsw_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)<-[:W497WK*1..2]-(c) WHERE id(a) = 9497207 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[*1..2]-(c) WHERE id(a) = 9497202 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | type(x)] AS ts$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_any' AS rlsw_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[*1..2]-(c) WHERE id(a) = 9497202 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | type(x)] AS ts$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_label' AS rlsw_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY o)::text, '{}') AS a_store FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c) WHERE id(a) = 9497201 RETURN id(b), c.k ORDER BY c.k DESC LIMIT 2$q$) WITH ORDINALITY t(r, o)) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_topk' AS rlsw_all, coalesce(array_agg(x ORDER BY o)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY o)::text, '{}') AS answer FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c) WHERE id(a) = 9497201 RETURN id(b), c.k ORDER BY c.k DESC LIMIT 2$q$) WITH ORDINALITY t(r, o)) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY o)::text, '{}') AS a_store FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c) WHERE a.k IN [1, 2, 3, 8] RETURN id(a), c.k ORDER BY c.k, id(a) LIMIT 3$q$) WITH ORDINALITY t(r, o)) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_topk_asc' AS rlsw_all, coalesce(array_agg(x ORDER BY o)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY o)::text, '{}') AS answer FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c) WHERE a.k IN [1, 2, 3, 8] RETURN id(a), c.k ORDER BY c.k, id(a) LIMIT 3$q$) WITH ORDINALITY t(r, o)) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c {k: 7}) RETURN id(a), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_back' AS rlsw_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c {k: 7}) RETURN id(a), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c {tenant_id: 't1'}) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_back_fwd' AS rlsw_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c {tenant_id: 't1'}) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c)-[:W497WK]->(d {k: 9}) RETURN id(a), id(b), id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_back3' AS rlsw_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c)-[:W497WK]->(d {k: 9}) RETURN id(a), id(b), id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT 'path' AS rlsw_all_no_hidden, coalesce(bool_and(v::bigint IN (SELECT node_id FROM pdb_nodes)), true) AS no_hidden, count(*) AS ends FROM pdb_cypher($q$MATCH p = (a)-[*1..3]-(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] + [x IN relationships(p) | id(startNode(x))] + [x IN relationships(p) | id(endNode(x))] AS ids$q$) r, jsonb_array_elements_text(r::jsonb -> 'ids') v;
SELECT 'path' AS rlsw_all_no_hidden, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 > 0 AS store_judged;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT 'rels' AS rlsw_all_no_hidden, coalesce(bool_and(v::bigint IN (SELECT node_id FROM pdb_nodes)), true) AS no_hidden, count(*) AS ends FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [x IN r | id(startNode(x))] + [x IN r | id(endNode(x))] AS ids$q$) r, jsonb_array_elements_text(r::jsonb -> 'ids') v;
SELECT 'rels' AS rlsw_all_no_hidden, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 > 0 AS store_judged;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT 'hop' AS rlsw_all_no_hidden, coalesce(bool_and(v::bigint IN (SELECT node_id FROM pdb_nodes)), true) AS no_hidden, count(*) AS ends FROM pdb_cypher($q$MATCH (a)-[r]-(b) WHERE id(a) = 9497202 RETURN [id(startNode(r)), id(endNode(r))] AS ids$q$) r, jsonb_array_elements_text(r::jsonb -> 'ids') v;
SELECT 'hop' AS rlsw_all_no_hidden, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 > 0 AS store_judged;
\connect - pdb_test_rlsw_props
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN type(r), id(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any' AS rlsw_props, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN type(r), id(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[r]-(b) WHERE id(a) = 9497205 RETURN type(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any_in' AS rlsw_props, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[r]-(b) WHERE id(a) = 9497205 RETURN type(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]-(b) WHERE id(a) = 9497202 RETURN type(r), id(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any_both' AS rlsw_props, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]-(b) WHERE id(a) = 9497202 RETURN type(r), id(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN r, b.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any_rel' AS rlsw_props, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN r, b.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP) WHERE id(a) = 9497201 RETURN id(b), b.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_label' AS rlsw_props, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP) WHERE id(a) = 9497201 RETURN id(b), b.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP)-[:W497WK]->(c:W497WP) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_label' AS rlsw_props, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP)-[:W497WK]->(c:W497WP) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | id(x)] AS rs$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path' AS rlsw_props, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | id(x)] AS rs$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN p$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_full' AS rlsw_props, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN p$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [x IN r | id(x)] AS rs, id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_rels' AS rlsw_props, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [x IN r | id(x)] AS rs, id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN r$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_rels_full' AS rlsw_props, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN r$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_label' AS rlsw_props, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3 {w: 1}]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_pred' AS rlsw_props, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3 {w: 1}]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)<-[:W497WK*1..2]-(c) WHERE id(a) = 9497207 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_back' AS rlsw_props, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)<-[:W497WK*1..2]-(c) WHERE id(a) = 9497207 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[*1..2]-(c) WHERE id(a) = 9497202 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | type(x)] AS ts$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_any' AS rlsw_props, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[*1..2]-(c) WHERE id(a) = 9497202 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | type(x)] AS ts$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_label' AS rlsw_props, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY o)::text, '{}') AS a_store FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c) WHERE id(a) = 9497201 RETURN id(b), c.k ORDER BY c.k DESC LIMIT 2$q$) WITH ORDINALITY t(r, o)) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_topk' AS rlsw_props, coalesce(array_agg(x ORDER BY o)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY o)::text, '{}') AS answer FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c) WHERE id(a) = 9497201 RETURN id(b), c.k ORDER BY c.k DESC LIMIT 2$q$) WITH ORDINALITY t(r, o)) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY o)::text, '{}') AS a_store FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c) WHERE a.k IN [1, 2, 3, 8] RETURN id(a), c.k ORDER BY c.k, id(a) LIMIT 3$q$) WITH ORDINALITY t(r, o)) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_topk_asc' AS rlsw_props, coalesce(array_agg(x ORDER BY o)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY o)::text, '{}') AS answer FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c) WHERE a.k IN [1, 2, 3, 8] RETURN id(a), c.k ORDER BY c.k, id(a) LIMIT 3$q$) WITH ORDINALITY t(r, o)) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c {k: 7}) RETURN id(a), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_back' AS rlsw_props, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c {k: 7}) RETURN id(a), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c {tenant_id: 't1'}) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_back_fwd' AS rlsw_props, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c {tenant_id: 't1'}) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c)-[:W497WK]->(d {k: 9}) RETURN id(a), id(b), id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_back3' AS rlsw_props, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c)-[:W497WK]->(d {k: 9}) RETURN id(a), id(b), id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT 'path' AS rlsw_props_no_hidden, coalesce(bool_and(v::bigint IN (SELECT node_id FROM pdb_nodes)), true) AS no_hidden, count(*) AS ends FROM pdb_cypher($q$MATCH p = (a)-[*1..3]-(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] + [x IN relationships(p) | id(startNode(x))] + [x IN relationships(p) | id(endNode(x))] AS ids$q$) r, jsonb_array_elements_text(r::jsonb -> 'ids') v;
SELECT 'path' AS rlsw_props_no_hidden, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 > 0 AS store_judged;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT 'rels' AS rlsw_props_no_hidden, coalesce(bool_and(v::bigint IN (SELECT node_id FROM pdb_nodes)), true) AS no_hidden, count(*) AS ends FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [x IN r | id(startNode(x))] + [x IN r | id(endNode(x))] AS ids$q$) r, jsonb_array_elements_text(r::jsonb -> 'ids') v;
SELECT 'rels' AS rlsw_props_no_hidden, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 > 0 AS store_judged;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT 'hop' AS rlsw_props_no_hidden, coalesce(bool_and(v::bigint IN (SELECT node_id FROM pdb_nodes)), true) AS no_hidden, count(*) AS ends FROM pdb_cypher($q$MATCH (a)-[r]-(b) WHERE id(a) = 9497202 RETURN [id(startNode(r)), id(endNode(r))] AS ids$q$) r, jsonb_array_elements_text(r::jsonb -> 'ids') v;
SELECT 'hop' AS rlsw_props_no_hidden, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 > 0 AS store_judged;
\connect - pdb_test_rlsw_sub
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN type(r), id(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any' AS rlsw_sub, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN type(r), id(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[r]-(b) WHERE id(a) = 9497205 RETURN type(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any_in' AS rlsw_sub, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[r]-(b) WHERE id(a) = 9497205 RETURN type(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]-(b) WHERE id(a) = 9497202 RETURN type(r), id(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any_both' AS rlsw_sub, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]-(b) WHERE id(a) = 9497202 RETURN type(r), id(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN r, b.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_any_rel' AS rlsw_sub, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9497201 RETURN r, b.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP) WHERE id(a) = 9497201 RETURN id(b), b.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop_label' AS rlsw_sub, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP) WHERE id(a) = 9497201 RETURN id(b), b.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP)-[:W497WK]->(c:W497WP) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_label' AS rlsw_sub, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b:W497WP)-[:W497WK]->(c:W497WP) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | id(x)] AS rs$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path' AS rlsw_sub, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | id(x)] AS rs$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN p$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_full' AS rlsw_sub, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN p$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [x IN r | id(x)] AS rs, id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_rels' AS rlsw_sub, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [x IN r | id(x)] AS rs, id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN r$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_rels_full' AS rlsw_sub, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..2]->(c) WHERE id(a) = 9497201 RETURN r$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_label' AS rlsw_sub, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3 {w: 1}]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_pred' AS rlsw_sub, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[:W497WK*1..3 {w: 1}]->(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)<-[:W497WK*1..2]-(c) WHERE id(a) = 9497207 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_back' AS rlsw_sub, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)<-[:W497WK*1..2]-(c) WHERE id(a) = 9497207 RETURN [n IN nodes(p) | id(n)] AS ns$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[*1..2]-(c) WHERE id(a) = 9497202 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | type(x)] AS ts$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_path_any' AS rlsw_sub, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (a)-[*1..2]-(c) WHERE id(a) = 9497202 RETURN [n IN nodes(p) | id(n)] AS ns, [x IN relationships(p) | type(x)] AS ts$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk_label' AS rlsw_sub, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK*1..3]->(c:W497WP) WHERE id(a) = 9497201 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY o)::text, '{}') AS a_store FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c) WHERE id(a) = 9497201 RETURN id(b), c.k ORDER BY c.k DESC LIMIT 2$q$) WITH ORDINALITY t(r, o)) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_topk' AS rlsw_sub, coalesce(array_agg(x ORDER BY o)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY o)::text, '{}') AS answer FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c) WHERE id(a) = 9497201 RETURN id(b), c.k ORDER BY c.k DESC LIMIT 2$q$) WITH ORDINALITY t(r, o)) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY o)::text, '{}') AS a_store FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c) WHERE a.k IN [1, 2, 3, 8] RETURN id(a), c.k ORDER BY c.k, id(a) LIMIT 3$q$) WITH ORDINALITY t(r, o)) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_topk_asc' AS rlsw_sub, coalesce(array_agg(x ORDER BY o)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY o)::text, '{}') AS answer FROM (SELECT r::text AS x, o FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c) WHERE a.k IN [1, 2, 3, 8] RETURN id(a), c.k ORDER BY c.k, id(a) LIMIT 3$q$) WITH ORDINALITY t(r, o)) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c {k: 7}) RETURN id(a), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_back' AS rlsw_sub, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c {k: 7}) RETURN id(a), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c {tenant_id: 't1'}) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_back_fwd' AS rlsw_sub, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W497WK]->(b)-[:W497WK]->(c {tenant_id: 't1'}) WHERE id(a) = 9497201 RETURN id(b), id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0, pdb_native_chain_hits() AS c0, pdb_native_topk_hits() AS k0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c)-[:W497WK]->(d {k: 9}) RETURN id(a), id(b), id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd, pdb_native_chain_hits() - :c0 AS cd, pdb_native_topk_hits() - :k0 AS kd \gset
SET plexaridb.store_row_filter = off;
SELECT 'chain_back3' AS rlsw_sub, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, :cd > 0 AS native_chain, :kd > 0 AS bounded, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W497WP)-[:W497WK]->(b)-[:W497WK]->(c)-[:W497WK]->(d {k: 9}) RETURN id(a), id(b), id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT 'path' AS rlsw_sub_no_hidden, coalesce(bool_and(v::bigint IN (SELECT node_id FROM pdb_nodes)), true) AS no_hidden, count(*) AS ends FROM pdb_cypher($q$MATCH p = (a)-[*1..3]-(c) WHERE id(a) = 9497201 RETURN [n IN nodes(p) | id(n)] + [x IN relationships(p) | id(startNode(x))] + [x IN relationships(p) | id(endNode(x))] AS ids$q$) r, jsonb_array_elements_text(r::jsonb -> 'ids') v;
SELECT 'path' AS rlsw_sub_no_hidden, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 > 0 AS store_judged;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT 'rels' AS rlsw_sub_no_hidden, coalesce(bool_and(v::bigint IN (SELECT node_id FROM pdb_nodes)), true) AS no_hidden, count(*) AS ends FROM pdb_cypher($q$MATCH (a)-[r:W497WK*1..3]->(c) WHERE id(a) = 9497201 RETURN [x IN r | id(startNode(x))] + [x IN r | id(endNode(x))] AS ids$q$) r, jsonb_array_elements_text(r::jsonb -> 'ids') v;
SELECT 'rels' AS rlsw_sub_no_hidden, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 > 0 AS store_judged;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT 'hop' AS rlsw_sub_no_hidden, coalesce(bool_and(v::bigint IN (SELECT node_id FROM pdb_nodes)), true) AS no_hidden, count(*) AS ends FROM pdb_cypher($q$MATCH (a)-[r]-(b) WHERE id(a) = 9497202 RETURN [id(startNode(r)), id(endNode(r))] AS ids$q$) r, jsonb_array_elements_text(r::jsonb -> 'ids') v;
SELECT 'hop' AS rlsw_sub_no_hidden, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 > 0 AS store_judged;
-- The count of a typed hop between labelled nodes.  An unrestricted caller
-- reads the store's count by type; a restricted one is answered from the
-- store's runs, a relationship counted when its type and both its ends are
-- the caller's to read, wherever each node's verdict is its group's or its
-- label's.  Each count runs with plexaridb.store_row_filter on and off, the
-- second being the SQL form: store_agrees says the two are equal,
-- store_served that the first came from the store.
--
-- The tenant: five of the eight, the self-loop once and the parallel pair
-- twice; the same five read from the other end.
\connect - pdb_test_rlsw_t
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS c0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :c0 AS cd \gset
SET plexaridb.store_row_filter = off;
SELECT 'tenant' AS rlsw_count, r::text = :'a_store' AS store_agrees, :cd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS c0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (a:W497WC)<-[:W497WCK]-(b:W497WC) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :c0 AS cd \gset
SET plexaridb.store_row_filter = off;
SELECT 'tenant, from the other end' AS rlsw_count, r::text = :'a_store' AS store_agrees, :cd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (a:W497WC)<-[:W497WCK]-(b:W497WC) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
-- An end without a label is left to the SQL form.
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS c0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :c0 AS cd \gset
SET plexaridb.store_row_filter = off;
SELECT 'tenant, an end without a label' AS rlsw_count, r::text = :'a_store' AS store_agrees, :cd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
-- A label list without the label: none.  Nothing hidden: all eight.
-- Every node hidden: none.
\connect - pdb_test_rlsw_l
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS c0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :c0 AS cd \gset
SET plexaridb.store_row_filter = off;
SELECT 'label list without the label' AS rlsw_count, r::text = :'a_store' AS store_agrees, :cd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
\connect - pdb_test_rlsw_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS c0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :c0 AS cd \gset
SET plexaridb.store_row_filter = off;
SELECT 'nothing hidden' AS rlsw_count, r::text = :'a_store' AS store_agrees, :cd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
\connect - pdb_test_rlsw_deny
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS c0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :c0 AS cd \gset
SET plexaridb.store_row_filter = off;
SELECT 'every node hidden' AS rlsw_count, r::text = :'a_store' AS store_agrees, :cd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
-- Policies that read a node's id or another property give no verdict by
-- group or label, and each node would be judged on its own row: the count
-- is left to the SQL form, so a policy that raised on a hidden row would
-- raise only where the SQL form runs it.
\connect - pdb_test_rlsw_own
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS c0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :c0 AS cd \gset
SET plexaridb.store_row_filter = off;
SELECT 'a policy on the id' AS rlsw_count, r::text = :'a_store' AS store_agrees, :cd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
\connect - pdb_test_rlsw_props
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS c0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :c0 AS cd \gset
SET plexaridb.store_row_filter = off;
SELECT 'a policy on a property' AS rlsw_count, r::text = :'a_store' AS store_agrees, :cd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
-- The scope's settings one at a time and together, set by the owner for a
-- role no policy of the site names: a relationship-type list without the
-- type and with it, a label list with the label, and the tenant with both.
\connect - :rlsw_owner
BEGIN;
SET LOCAL plexaridb.allowed_edge_types = 'W497WCH';
SET LOCAL ROLE pdb_test_rlsw_all;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS c0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :c0 AS cd \gset
SET plexaridb.store_row_filter = off;
SELECT 'type list without the type' AS rlsw_count, r::text = :'a_store' AS store_agrees, :cd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
RESET ROLE;
SET LOCAL plexaridb.allowed_edge_types = 'W497WCK';
SET LOCAL ROLE pdb_test_rlsw_all;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS c0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :c0 AS cd \gset
SET plexaridb.store_row_filter = off;
SELECT 'type list with the type' AS rlsw_count, r::text = :'a_store' AS store_agrees, :cd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
RESET ROLE;
RESET plexaridb.allowed_edge_types;
SET LOCAL plexaridb.allowed_labels = 'W497WC';
SET LOCAL ROLE pdb_test_rlsw_all;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS c0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :c0 AS cd \gset
SET plexaridb.store_row_filter = off;
SELECT 'label list with the label' AS rlsw_count, r::text = :'a_store' AS store_agrees, :cd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
RESET ROLE;
SET LOCAL plexaridb.tenant_id = 't1';
SET LOCAL plexaridb.allowed_edge_types = 'W497WCK';
SET LOCAL ROLE pdb_test_rlsw_all;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS c0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :c0 AS cd \gset
SET plexaridb.store_row_filter = off;
SELECT 'tenant, label list and type list' AS rlsw_count, r::text = :'a_store' AS store_agrees, :cd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
RESET ROLE;
SET LOCAL plexaridb.allowed_labels = '';
SET LOCAL plexaridb.allowed_edge_types = '';
SET LOCAL ROLE pdb_test_rlsw_own;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS c0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :c0 AS cd \gset
SET plexaridb.store_row_filter = off;
SELECT 'tenant and a policy on the id' AS rlsw_count, r::text = :'a_store' AS store_agrees, :cd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
ROLLBACK;
-- The store's verdicts are of the rows it was built from, so a write since
-- the build sends the count to the SQL form: a relationship the caller's
-- own transaction adds, a node another tenant's write moves out of sight
-- (three of the five end at it), and a node deleted with its relationship.
BEGIN;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9497350, 9497241, 9497246, 'W497WCK');
SET LOCAL plexaridb.tenant_id = 't1';
SET LOCAL ROLE pdb_test_rlsw_all;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS c0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :c0 AS cd \gset
SET plexaridb.store_row_filter = off;
SELECT 'a relationship added since the build' AS rlsw_count, r::text = :'a_store' AS store_agrees, :cd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
ROLLBACK;
BEGIN;
UPDATE pdb_nodes SET properties = '{"k": 12, "tenant_id": "t2"}' WHERE node_id = 9497242;
SET LOCAL plexaridb.tenant_id = 't1';
SET LOCAL ROLE pdb_test_rlsw_all;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS c0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :c0 AS cd \gset
SET plexaridb.store_row_filter = off;
SELECT 'a node moved to the other tenant' AS rlsw_count, r::text = :'a_store' AS store_agrees, :cd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
ROLLBACK;
BEGIN;
DELETE FROM pdb_edges WHERE edge_id = 9497344;
DELETE FROM pdb_nodes WHERE node_id = 9497245;
SET LOCAL plexaridb.tenant_id = 't1';
SET LOCAL ROLE pdb_test_rlsw_all;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS c0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :c0 AS cd \gset
SET plexaridb.store_row_filter = off;
SELECT 'a hidden node deleted' AS rlsw_count, r::text = :'a_store' AS store_agrees, :cd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
ROLLBACK;
-- A node given a second label since the build: the store's labels are the
-- build's, so the SQL form answers.
BEGIN;
UPDATE pdb_nodes SET node_labels = ARRAY['W497WC', 'W497WX'] WHERE node_id = 9497245;
SET LOCAL plexaridb.tenant_id = 't1';
SET LOCAL ROLE pdb_test_rlsw_all;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS c0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :c0 AS cd \gset
SET plexaridb.store_row_filter = off;
SELECT 'a node given a second label' AS rlsw_count, r::text = :'a_store' AS store_agrees, :cd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
ROLLBACK;
-- A role's own policy that reads the tenant key alone has a verdict for
-- each group of nodes, so the store answers under it, alone and with a
-- label list beside it.
CREATE POLICY rlsw_count_tenant ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_rlsw_all
    USING (coalesce(properties->>'tenant_id', '') <> 't2');
\connect - pdb_test_rlsw_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS c0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :c0 AS cd \gset
SET plexaridb.store_row_filter = off;
SELECT 'a policy on the tenant key' AS rlsw_count, r::text = :'a_store' AS store_agrees, :cd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
\connect - :rlsw_owner
BEGIN;
SET LOCAL plexaridb.allowed_labels = 'W497WC';
SET LOCAL ROLE pdb_test_rlsw_all;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS c0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :c0 AS cd \gset
SET plexaridb.store_row_filter = off;
SELECT 'a label list and a policy on the tenant key' AS rlsw_count, r::text = :'a_store' AS store_agrees, :cd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
ROLLBACK;
DROP POLICY rlsw_count_tenant ON pdb_nodes;
-- The owner, whom no policy restricts, with row_security off: the count by
-- type, as before.
SET row_security = off;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS c0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :c0 AS cd \gset
SET plexaridb.store_row_filter = off;
SELECT 'the owner with row_security off' AS rlsw_count, r::text = :'a_store' AS store_agrees, :cd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (a:W497WC)-[:W497WCK]->(b:W497WC) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
RESET row_security;

\connect - :rlsw_owner
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS rlsw_rls_off;
DROP POLICY rlsw_own ON pdb_nodes;
DROP POLICY rlsw_deny ON pdb_nodes;
DROP POLICY rlsw_props ON pdb_nodes;
DROP POLICY rlsw_sub ON pdb_nodes;
DELETE FROM pdb_edges WHERE edge_id BETWEEN 9497301 AND 9497399;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 9497201 AND 9497299;
DROP OWNED BY pdb_test_rlsw_t, pdb_test_rlsw_l, pdb_test_rlsw_own, pdb_test_rlsw_deny, pdb_test_rlsw_all, pdb_test_rlsw_props, pdb_test_rlsw_sub;
DROP ROLE pdb_test_rlsw_t, pdb_test_rlsw_l, pdb_test_rlsw_own, pdb_test_rlsw_deny, pdb_test_rlsw_all, pdb_test_rlsw_props, pdb_test_rlsw_sub;
RESET client_min_messages;
