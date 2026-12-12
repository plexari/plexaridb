-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file

-- Reads under row security answered from the graph store.
--
-- A role bound by policies or by the session's scope is answered from the
-- store by four readers, each judging every node by the caller's own
-- policies and scope and every relationship by its type and its two
-- endpoints: the one-hop loop for a typed hop, the plain forward chain,
-- the level search and the plain walk.  Every read below runs twice, with
-- plexaridb.store_row_filter on and off: store_agrees says the two
-- answers are the same rows, store_judged that the filter admitted a node
-- for the first (the session's tally of admitted nodes moved).  A shape
-- or a session the filter does not take shows store_judged = f and still
-- agrees: it was answered in SQL both times.
--
-- The roles log in (\connect) and their answers are kept; the same roles
-- reached by SET ROLE, as a server's pooled connection reaches them, must
-- give those answers by the store too (login_agrees).  The store declines
-- a session whose session user has changed, and SQL answers it.
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w463_all, pdb_test_w463_t, pdb_test_w463_l, pdb_test_w463_e, pdb_test_w463_m;
RESET client_min_messages;
SELECT current_user AS w463_owner \gset
CREATE ROLE pdb_test_w463_all LOGIN;
CREATE ROLE pdb_test_w463_t LOGIN;
CREATE ROLE pdb_test_w463_l LOGIN;
CREATE ROLE pdb_test_w463_e LOGIN;
-- a member of the first role that does not inherit from it
CREATE ROLE pdb_test_w463_m LOGIN NOINHERIT IN ROLE pdb_test_w463_all;
ALTER ROLE pdb_test_w463_t SET plexaridb.tenant_id = 't1';
ALTER ROLE pdb_test_w463_l SET plexaridb.allowed_labels = 'W463P';
ALTER ROLE pdb_test_w463_e SET plexaridb.allowed_edge_types = 'W463K';
SELECT bool_and(pdb_grant_tenant_access(r) IS NOT NULL) AS w463_granted
  FROM unnest(ARRAY['pdb_test_w463_all', 'pdb_test_w463_t', 'pdb_test_w463_l', 'pdb_test_w463_e', 'pdb_test_w463_m']) r;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9463001, 'W463P', ARRAY['W463P'], '{"k": 1, "tenant_id": "t1"}'),
    (9463002, 'W463P', ARRAY['W463P'], '{"k": 2, "tenant_id": "t1"}'),
    (9463003, 'W463P', ARRAY['W463P'], '{"k": 3, "tenant_id": "t2"}'),
    (9463004, 'W463Q', ARRAY['W463Q'], '{"k": 4, "tenant_id": "t1"}'),
    (9463005, 'W463P', ARRAY['W463P'], '{"k": 5, "tenant_id": "t1"}'),
    (9463006, 'W463P', ARRAY['W463P'], '{"k": 6, "tenant_id": "t1"}'),
    (9463007, 'W463P', ARRAY['W463P'], '{"k": 7, "tenant_id": "t1"}'),
    (9463008, 'W463P', ARRAY['W463P'], '{"k": 8, "tenant_id": 1}'),
    (9463009, 'W463P', ARRAY['W463P'], '{"k": 9}'),
    (9463010, 'W463N', ARRAY[]::text[], '{"k": 10, "tenant_id": "t1"}'),
    (9463011, 'W463P', ARRAY['W463P'], '{"k": 11, "tenant_id": "t2"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (9463101, 9463001, 9463002, 'W463K'),
    (9463102, 9463001, 9463003, 'W463K'),
    (9463103, 9463001, 9463004, 'W463K'),
    (9463104, 9463001, 9463008, 'W463K'),
    (9463105, 9463001, 9463009, 'W463K'),
    (9463106, 9463001, 9463010, 'W463K'),
    (9463107, 9463002, 9463005, 'W463K'),
    (9463108, 9463003, 9463006, 'W463K'),
    (9463109, 9463004, 9463007, 'W463K'),
    (9463110, 9463011, 9463002, 'W463K'),
    (9463111, 9463005, 9463001, 'W463K'),
    (9463112, 9463001, 9463005, 'W463H'),
    (9463113, 9463002, 9463007, 'W463H');
SET client_min_messages = warning;
SELECT pdb_enable_rls() IS NOT NULL AS w463_rls_on;
SELECT public.test_store_build() IS NOT NULL AS w463_built;
RESET client_min_messages;
SELECT (SELECT count(*) FROM pdb_graphs) AS graphs;

-- each role, each shape
\connect - pdb_test_w463_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop1' AS w463_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9463001 RETURN type(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop1any' AS w463_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9463001 RETURN type(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[*1..2]-(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walku' AS w463_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[*1..2]-(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'agg' AS w463_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463011 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hidden_anchor' AS w463_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463011 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'level' AS w463_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN count(DISTINCT c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'levelcount' AS w463_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN count(DISTINCT c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P)-[:W463K*1..3]->(c) WHERE a.k IN [1, 2, 11] RETURN count(DISTINCT c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'levelmany' AS w463_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P)-[:W463K*1..3]->(c) WHERE a.k IN [1, 2, 11] RETURN count(DISTINCT c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..2]->(c)-[:W463K]->(d) RETURN DISTINCT d.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walkhop' AS w463_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..2]->(c)-[:W463K]->(d) RETURN DISTINCT d.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*]->(c) RETURN count(DISTINCT c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'unbounded' AS w463_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*]->(c) RETURN count(DISTINCT c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[:W463K*1..2]-(c) WHERE id(a) = 9463007 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'backward' AS w463_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[:W463K*1..2]-(c) WHERE id(a) = 9463007 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*0..1]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'zero' AS w463_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*0..1]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b)-[:W463K]->(c) WHERE id(a) = 9463001 RETURN b.k, c.k, c.tenant_id$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'props' AS w463_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b)-[:W463K]->(c) WHERE id(a) = 9463001 RETURN b.k, c.k, c.tenant_id$q$) r) s;
RESET plexaridb.store_row_filter;
SET plexaridb.store_row_filter = off;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT count(*) AS w463_all_rows FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 = 0 AS w463_all_switch_off_judges_nothing;
RESET plexaridb.store_row_filter;
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_all_hop1 FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_all_hop1any FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9463001 RETURN type(r), id(b)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_all_hop2 FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_all_walk FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_all_walku FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[*1..2]-(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_all_agg FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_all_hidden_anchor FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463011 RETURN id(b)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_all_level FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_all_levelcount FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN count(DISTINCT c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_all_levelmany FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P)-[:W463K*1..3]->(c) WHERE a.k IN [1, 2, 11] RETURN count(DISTINCT c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_all_walkhop FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..2]->(c)-[:W463K]->(d) RETURN DISTINCT d.k$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_all_unbounded FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*]->(c) RETURN count(DISTINCT c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_all_backward FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[:W463K*1..2]-(c) WHERE id(a) = 9463007 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_all_zero FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*0..1]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_all_props FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b)-[:W463K]->(c) WHERE id(a) = 9463001 RETURN b.k, c.k, c.tenant_id$q$) r) s \gset
\connect - pdb_test_w463_t
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop1' AS w463_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9463001 RETURN type(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop1any' AS w463_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9463001 RETURN type(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[*1..2]-(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walku' AS w463_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[*1..2]-(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'agg' AS w463_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463011 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hidden_anchor' AS w463_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463011 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'level' AS w463_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN count(DISTINCT c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'levelcount' AS w463_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN count(DISTINCT c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P)-[:W463K*1..3]->(c) WHERE a.k IN [1, 2, 11] RETURN count(DISTINCT c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'levelmany' AS w463_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P)-[:W463K*1..3]->(c) WHERE a.k IN [1, 2, 11] RETURN count(DISTINCT c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..2]->(c)-[:W463K]->(d) RETURN DISTINCT d.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walkhop' AS w463_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..2]->(c)-[:W463K]->(d) RETURN DISTINCT d.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*]->(c) RETURN count(DISTINCT c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'unbounded' AS w463_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*]->(c) RETURN count(DISTINCT c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[:W463K*1..2]-(c) WHERE id(a) = 9463007 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'backward' AS w463_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[:W463K*1..2]-(c) WHERE id(a) = 9463007 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*0..1]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'zero' AS w463_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*0..1]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b)-[:W463K]->(c) WHERE id(a) = 9463001 RETURN b.k, c.k, c.tenant_id$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'props' AS w463_tenant, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b)-[:W463K]->(c) WHERE id(a) = 9463001 RETURN b.k, c.k, c.tenant_id$q$) r) s;
RESET plexaridb.store_row_filter;
SET plexaridb.store_row_filter = off;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT count(*) AS w463_tenant_rows FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 = 0 AS w463_tenant_switch_off_judges_nothing;
RESET plexaridb.store_row_filter;
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_tenant_hop1 FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_tenant_hop1any FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9463001 RETURN type(r), id(b)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_tenant_hop2 FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_tenant_walk FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_tenant_walku FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[*1..2]-(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_tenant_agg FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_tenant_hidden_anchor FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463011 RETURN id(b)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_tenant_level FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_tenant_levelcount FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN count(DISTINCT c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_tenant_levelmany FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P)-[:W463K*1..3]->(c) WHERE a.k IN [1, 2, 11] RETURN count(DISTINCT c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_tenant_walkhop FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..2]->(c)-[:W463K]->(d) RETURN DISTINCT d.k$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_tenant_unbounded FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*]->(c) RETURN count(DISTINCT c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_tenant_backward FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[:W463K*1..2]-(c) WHERE id(a) = 9463007 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_tenant_zero FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*0..1]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_tenant_props FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b)-[:W463K]->(c) WHERE id(a) = 9463001 RETURN b.k, c.k, c.tenant_id$q$) r) s \gset
\connect - pdb_test_w463_l
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop1' AS w463_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9463001 RETURN type(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop1any' AS w463_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9463001 RETURN type(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[*1..2]-(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walku' AS w463_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[*1..2]-(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'agg' AS w463_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463011 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hidden_anchor' AS w463_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463011 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'level' AS w463_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN count(DISTINCT c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'levelcount' AS w463_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN count(DISTINCT c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P)-[:W463K*1..3]->(c) WHERE a.k IN [1, 2, 11] RETURN count(DISTINCT c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'levelmany' AS w463_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P)-[:W463K*1..3]->(c) WHERE a.k IN [1, 2, 11] RETURN count(DISTINCT c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..2]->(c)-[:W463K]->(d) RETURN DISTINCT d.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walkhop' AS w463_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..2]->(c)-[:W463K]->(d) RETURN DISTINCT d.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*]->(c) RETURN count(DISTINCT c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'unbounded' AS w463_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*]->(c) RETURN count(DISTINCT c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[:W463K*1..2]-(c) WHERE id(a) = 9463007 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'backward' AS w463_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[:W463K*1..2]-(c) WHERE id(a) = 9463007 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*0..1]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'zero' AS w463_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*0..1]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b)-[:W463K]->(c) WHERE id(a) = 9463001 RETURN b.k, c.k, c.tenant_id$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'props' AS w463_label, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b)-[:W463K]->(c) WHERE id(a) = 9463001 RETURN b.k, c.k, c.tenant_id$q$) r) s;
RESET plexaridb.store_row_filter;
SET plexaridb.store_row_filter = off;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT count(*) AS w463_label_rows FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 = 0 AS w463_label_switch_off_judges_nothing;
RESET plexaridb.store_row_filter;
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_label_hop1 FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_label_hop1any FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9463001 RETURN type(r), id(b)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_label_hop2 FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_label_walk FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_label_walku FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[*1..2]-(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_label_agg FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_label_hidden_anchor FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463011 RETURN id(b)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_label_level FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_label_levelcount FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN count(DISTINCT c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_label_levelmany FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P)-[:W463K*1..3]->(c) WHERE a.k IN [1, 2, 11] RETURN count(DISTINCT c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_label_walkhop FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..2]->(c)-[:W463K]->(d) RETURN DISTINCT d.k$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_label_unbounded FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*]->(c) RETURN count(DISTINCT c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_label_backward FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[:W463K*1..2]-(c) WHERE id(a) = 9463007 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_label_zero FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*0..1]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_label_props FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b)-[:W463K]->(c) WHERE id(a) = 9463001 RETURN b.k, c.k, c.tenant_id$q$) r) s \gset
\connect - pdb_test_w463_e
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop1' AS w463_type, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9463001 RETURN type(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop1any' AS w463_type, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9463001 RETURN type(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_type, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_type, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[*1..2]-(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walku' AS w463_type, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[*1..2]-(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'agg' AS w463_type, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463011 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hidden_anchor' AS w463_type, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463011 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'level' AS w463_type, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN count(DISTINCT c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'levelcount' AS w463_type, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN count(DISTINCT c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P)-[:W463K*1..3]->(c) WHERE a.k IN [1, 2, 11] RETURN count(DISTINCT c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'levelmany' AS w463_type, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P)-[:W463K*1..3]->(c) WHERE a.k IN [1, 2, 11] RETURN count(DISTINCT c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..2]->(c)-[:W463K]->(d) RETURN DISTINCT d.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walkhop' AS w463_type, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..2]->(c)-[:W463K]->(d) RETURN DISTINCT d.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*]->(c) RETURN count(DISTINCT c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'unbounded' AS w463_type, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*]->(c) RETURN count(DISTINCT c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[:W463K*1..2]-(c) WHERE id(a) = 9463007 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'backward' AS w463_type, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[:W463K*1..2]-(c) WHERE id(a) = 9463007 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*0..1]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'zero' AS w463_type, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*0..1]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b)-[:W463K]->(c) WHERE id(a) = 9463001 RETURN b.k, c.k, c.tenant_id$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'props' AS w463_type, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b)-[:W463K]->(c) WHERE id(a) = 9463001 RETURN b.k, c.k, c.tenant_id$q$) r) s;
RESET plexaridb.store_row_filter;
SET plexaridb.store_row_filter = off;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT count(*) AS w463_type_rows FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 = 0 AS w463_type_switch_off_judges_nothing;
RESET plexaridb.store_row_filter;
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_type_hop1 FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_type_hop1any FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9463001 RETURN type(r), id(b)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_type_hop2 FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_type_walk FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_type_walku FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[*1..2]-(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_type_agg FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_type_hidden_anchor FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463011 RETURN id(b)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_type_level FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_type_levelcount FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN count(DISTINCT c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_type_levelmany FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P)-[:W463K*1..3]->(c) WHERE a.k IN [1, 2, 11] RETURN count(DISTINCT c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_type_walkhop FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..2]->(c)-[:W463K]->(d) RETURN DISTINCT d.k$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_type_unbounded FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*]->(c) RETURN count(DISTINCT c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_type_backward FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[:W463K*1..2]-(c) WHERE id(a) = 9463007 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_type_zero FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*0..1]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS login_w463_type_props FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b)-[:W463K]->(c) WHERE id(a) = 9463001 RETURN b.k, c.k, c.tenant_id$q$) r) s \gset
\connect - :w463_owner
-- a policy of the site's own on the node table, no sub-select: judged with the rest
\connect - :w463_owner
CREATE POLICY w463_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w463_all USING (node_id <> 9463002);
\connect - pdb_test_w463_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w463_own_policy, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_own_policy, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_own_policy, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'level' AS w463_own_policy, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w463_owner
DROP POLICY w463_p ON pdb_nodes;
-- a part of a policy PostgreSQL evaluates lazily (a CASE arm, a later WHEN,
-- the second operand of OR, AND or COALESCE) is not run when the filter is
-- built: the setting it reads raises, and the SQL form never reaches it.
-- One that is reached is evaluated at the first row that reaches it
-- (reached: 9463002 shown by it); a sub-select there is left to the SQL form
-- (store_judged = f).
\connect - :w463_owner
CREATE POLICY w463_lazy ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w463_all USING (CASE WHEN node_id > 0 THEN true ELSE current_setting('pdb_test_lazy.unset') = 'x' END);
\connect - pdb_test_w463_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS lazy_case_else, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'agg' AS lazy_case_else, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w463_owner
DROP POLICY w463_lazy ON pdb_nodes;
\connect - :w463_owner
CREATE POLICY w463_lazy ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w463_all USING (CASE WHEN node_id > 0 THEN true WHEN current_setting('pdb_test_lazy.unset') = 'x' THEN true ELSE false END);
\connect - pdb_test_w463_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS lazy_case_later_when, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'agg' AS lazy_case_later_when, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w463_owner
DROP POLICY w463_lazy ON pdb_nodes;
\connect - :w463_owner
CREATE POLICY w463_lazy ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w463_all USING (node_id > 0 OR current_setting('pdb_test_lazy.unset') = 'x');
\connect - pdb_test_w463_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS lazy_or_second, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'agg' AS lazy_or_second, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w463_owner
DROP POLICY w463_lazy ON pdb_nodes;
\connect - :w463_owner
CREATE POLICY w463_lazy ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w463_all USING (NOT (node_id < 0 AND current_setting('pdb_test_lazy.unset') = 'x'));
\connect - pdb_test_w463_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS lazy_and_second, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'agg' AS lazy_and_second, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w463_owner
DROP POLICY w463_lazy ON pdb_nodes;
\connect - :w463_owner
CREATE POLICY w463_lazy ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w463_all USING (coalesce(node_id > 0, current_setting('pdb_test_lazy.unset') = 'x'));
\connect - pdb_test_w463_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS lazy_coalesce_second, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'agg' AS lazy_coalesce_second, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w463_owner
DROP POLICY w463_lazy ON pdb_nodes;
\connect - :w463_owner
CREATE POLICY w463_lazy ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w463_all USING (node_id <> 9463002 OR current_setting('pdb_test_lazy.flag', true) = 'on');
\connect - pdb_test_w463_all
SET pdb_test_lazy.flag = 'on';
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS lazy_reached, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'agg' AS lazy_reached, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w463_owner
DROP POLICY w463_lazy ON pdb_nodes;
\connect - :w463_owner
CREATE POLICY w463_lazy ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w463_all USING (node_id > 0 OR (SELECT current_setting('pdb_test_lazy.unset')) = 'x');
\connect - pdb_test_w463_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS lazy_subselect, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'agg' AS lazy_subselect, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w463_owner
DROP POLICY w463_lazy ON pdb_nodes;
-- a lazy part a row reaches raises on both paths
CREATE POLICY w463_lazy ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w463_all USING (node_id <> 9463002 OR current_setting('pdb_test_lazy.unset') = 'x');
\connect - pdb_test_w463_all
\set VERBOSITY terse
SELECT count(*) FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r;
SET plexaridb.store_row_filter = off;
SELECT count(*) FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r;
\set VERBOSITY default
\connect - :w463_owner
DROP POLICY w463_lazy ON pdb_nodes;
-- a CASE arm a row takes that raises denies on both paths, never rows
\connect - :w463_owner
CREATE POLICY w463_lazy ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w463_all USING (CASE WHEN node_id > 0 THEN current_setting('pdb_test_lazy.unset') = 'x' ELSE true END);
\connect - pdb_test_w463_all
\set VERBOSITY terse
SELECT 'case_taken_raises' AS store_path, count(*) FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r;
SET plexaridb.store_row_filter = off;
SELECT 'case_taken_raises' AS sql_path, count(*) FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r;
RESET plexaridb.store_row_filter;
\set VERBOSITY default
\connect - :w463_owner
DROP POLICY w463_lazy ON pdb_nodes;
-- a sub-select of a table the role may not read: the store declines when
-- it raises and the SQL form decides.  The SQL form checks a sub-select's
-- privileges when its plan starts, taken arm or not, so the refusal raises
-- on both paths, under an untaken arm and where every row reaches it
\connect - :w463_owner
CREATE TABLE public.w463_lazy_secret (n int);
INSERT INTO public.w463_lazy_secret VALUES (1);
REVOKE ALL ON public.w463_lazy_secret FROM PUBLIC;
CREATE POLICY w463_lazy ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w463_all USING (node_id > 0 OR (SELECT n FROM public.w463_lazy_secret) = 1);
\connect - pdb_test_w463_all
\set VERBOSITY terse
SELECT 'secret_untaken' AS store_path, count(*) FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r;
SET plexaridb.store_row_filter = off;
SELECT 'secret_untaken' AS sql_path, count(*) FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r;
RESET plexaridb.store_row_filter;
\set VERBOSITY default
\connect - :w463_owner
DROP POLICY w463_lazy ON pdb_nodes;
CREATE POLICY w463_lazy ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w463_all USING ((SELECT n FROM public.w463_lazy_secret) = 1);
\connect - pdb_test_w463_all
\set VERBOSITY terse
SELECT 'secret_reached' AS store_path, count(*) FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r;
SET plexaridb.store_row_filter = off;
SELECT 'secret_reached' AS sql_path, count(*) FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r;
RESET plexaridb.store_row_filter;
\set VERBOSITY default
\connect - :w463_owner
DROP POLICY w463_lazy ON pdb_nodes;
DROP TABLE public.w463_lazy_secret;
-- a clause that reads no column, beside a policy that leaves no row: the
-- SQL form's plan runs it as a row filter, after the other policy's index
-- condition, so it is reached at no row; the store evaluates it at the
-- first row that reaches it, none.  The two paths agree, raising or not.
\connect - :w463_owner
CREATE POLICY w463_lazy_a ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w463_all USING (node_id < 0);
CREATE POLICY w463_lazy_b ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w463_all USING (current_setting('pdb_test_lazy.flag', true) = 'on');
\connect - pdb_test_w463_all
SET pdb_test_lazy.flag = 'on';
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'const_clause_no_row' AS lazy_case, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w463_owner
DROP POLICY w463_lazy_b ON pdb_nodes;
CREATE POLICY w463_lazy_b ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w463_all USING (current_setting('pdb_test_lazy.unset') = 'x');
\connect - pdb_test_w463_all
\set VERBOSITY terse
SELECT 'const_clause_raises' AS store_path, count(*) FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r;
SET plexaridb.store_row_filter = off;
SELECT 'const_clause_raises' AS sql_path, count(*) FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r;
RESET plexaridb.store_row_filter;
\set VERBOSITY default
\connect - :w463_owner
DROP POLICY w463_lazy_a ON pdb_nodes;
DROP POLICY w463_lazy_b ON pdb_nodes;
-- one that answers NULL for a row hides it
\connect - :w463_owner
CREATE POLICY w463_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w463_all USING ((properties->>'tenant_id') <> 't2');
\connect - pdb_test_w463_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w463_null_policy, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_null_policy, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_null_policy, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'level' AS w463_null_policy, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w463_owner
DROP POLICY w463_p ON pdb_nodes;
-- one with a NOT IN over a sub-select that reads nothing of the row: the
-- filter tests each node against the set, computed once (store_judged = t)
\connect - :w463_owner
CREATE POLICY w463_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w463_all USING (node_id NOT IN (SELECT 9463002::bigint));
\connect - pdb_test_w463_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w463_subselect, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_subselect, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_subselect, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'level' AS w463_subselect, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w463_owner
DROP POLICY w463_p ON pdb_nodes;
-- one calling a volatile function: declined the same
\connect - :w463_owner
CREATE POLICY w463_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w463_all USING (node_id <> 9463002 + (random() * 0)::int);
\connect - pdb_test_w463_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w463_volatile, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_volatile, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_volatile, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'level' AS w463_volatile, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w463_owner
DROP POLICY w463_p ON pdb_nodes;
-- any policy of the site's own on a relationship table: declined
\connect - :w463_owner
CREATE POLICY w463_p ON pdb_edges_topology AS RESTRICTIVE FOR SELECT TO pdb_test_w463_all USING (edge_id <> 9463107);
\connect - pdb_test_w463_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w463_edge_policy, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_edge_policy, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_edge_policy, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'level' AS w463_edge_policy, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w463_owner
DROP POLICY w463_p ON pdb_edges_topology;
\connect - :w463_owner
CREATE POLICY w463_p ON pdb_edge_payload AS RESTRICTIVE FOR SELECT TO pdb_test_w463_all USING (edge_id <> 9463107);
\connect - pdb_test_w463_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w463_payload_policy, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_payload_policy, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_payload_policy, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'level' AS w463_payload_policy, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w463_owner
DROP POLICY w463_p ON pdb_edge_payload;
-- a policy function that raises, raises on both paths
\connect - :w463_owner
CREATE FUNCTION public.w463_raise(id bigint) RETURNS boolean LANGUAGE plpgsql STABLE AS
$f$ BEGIN IF id = 9463002 THEN RAISE EXCEPTION 'w463 policy refused %', id; END IF; RETURN true; END $f$;
CREATE POLICY w463_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w463_all USING (public.w463_raise(node_id));
\connect - pdb_test_w463_all
\set VERBOSITY terse
SELECT count(*) FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r;
SELECT count(*) FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r;
SET plexaridb.store_row_filter = off;
SELECT count(*) FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r;
SELECT count(*) FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r;
\set VERBOSITY default
\connect - :w463_owner
DROP POLICY w463_p ON pdb_nodes;
DROP FUNCTION public.w463_raise(bigint);
-- row_security off under a policy is an error on both paths
\connect - pdb_test_w463_t
SET row_security = off;
\set VERBOSITY terse
SELECT count(*) FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r;
SET plexaridb.store_row_filter = off;
SELECT count(*) FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r;
\set VERBOSITY default
-- a role the session switched to (SET ROLE, as a server's pooled connection does): the login's answers, by the store
\connect - :w463_owner
SET ROLE pdb_test_w463_all;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop1' AS w463_all_set_role, :'a_store' = :'login_w463_all_hop1' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9463001 RETURN type(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop1any' AS w463_all_set_role, :'a_store' = :'login_w463_all_hop1any' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9463001 RETURN type(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_all_set_role, :'a_store' = :'login_w463_all_hop2' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_all_set_role, :'a_store' = :'login_w463_all_walk' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[*1..2]-(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walku' AS w463_all_set_role, :'a_store' = :'login_w463_all_walku' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[*1..2]-(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'agg' AS w463_all_set_role, :'a_store' = :'login_w463_all_agg' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463011 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hidden_anchor' AS w463_all_set_role, :'a_store' = :'login_w463_all_hidden_anchor' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463011 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'level' AS w463_all_set_role, :'a_store' = :'login_w463_all_level' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN count(DISTINCT c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'levelcount' AS w463_all_set_role, :'a_store' = :'login_w463_all_levelcount' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN count(DISTINCT c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P)-[:W463K*1..3]->(c) WHERE a.k IN [1, 2, 11] RETURN count(DISTINCT c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'levelmany' AS w463_all_set_role, :'a_store' = :'login_w463_all_levelmany' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P)-[:W463K*1..3]->(c) WHERE a.k IN [1, 2, 11] RETURN count(DISTINCT c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..2]->(c)-[:W463K]->(d) RETURN DISTINCT d.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walkhop' AS w463_all_set_role, :'a_store' = :'login_w463_all_walkhop' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..2]->(c)-[:W463K]->(d) RETURN DISTINCT d.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*]->(c) RETURN count(DISTINCT c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'unbounded' AS w463_all_set_role, :'a_store' = :'login_w463_all_unbounded' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*]->(c) RETURN count(DISTINCT c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[:W463K*1..2]-(c) WHERE id(a) = 9463007 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'backward' AS w463_all_set_role, :'a_store' = :'login_w463_all_backward' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[:W463K*1..2]-(c) WHERE id(a) = 9463007 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*0..1]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'zero' AS w463_all_set_role, :'a_store' = :'login_w463_all_zero' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*0..1]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b)-[:W463K]->(c) WHERE id(a) = 9463001 RETURN b.k, c.k, c.tenant_id$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'props' AS w463_all_set_role, :'a_store' = :'login_w463_all_props' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b)-[:W463K]->(c) WHERE id(a) = 9463001 RETURN b.k, c.k, c.tenant_id$q$) r) s;
RESET plexaridb.store_row_filter;
RESET ROLE;
SET plexaridb.tenant_id = 't1';
SET ROLE pdb_test_w463_t;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop1' AS w463_tenant_set_role, :'a_store' = :'login_w463_tenant_hop1' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9463001 RETURN type(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop1any' AS w463_tenant_set_role, :'a_store' = :'login_w463_tenant_hop1any' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9463001 RETURN type(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_tenant_set_role, :'a_store' = :'login_w463_tenant_hop2' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_tenant_set_role, :'a_store' = :'login_w463_tenant_walk' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[*1..2]-(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walku' AS w463_tenant_set_role, :'a_store' = :'login_w463_tenant_walku' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[*1..2]-(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'agg' AS w463_tenant_set_role, :'a_store' = :'login_w463_tenant_agg' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463011 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hidden_anchor' AS w463_tenant_set_role, :'a_store' = :'login_w463_tenant_hidden_anchor' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463011 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'level' AS w463_tenant_set_role, :'a_store' = :'login_w463_tenant_level' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN count(DISTINCT c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'levelcount' AS w463_tenant_set_role, :'a_store' = :'login_w463_tenant_levelcount' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN count(DISTINCT c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P)-[:W463K*1..3]->(c) WHERE a.k IN [1, 2, 11] RETURN count(DISTINCT c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'levelmany' AS w463_tenant_set_role, :'a_store' = :'login_w463_tenant_levelmany' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P)-[:W463K*1..3]->(c) WHERE a.k IN [1, 2, 11] RETURN count(DISTINCT c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..2]->(c)-[:W463K]->(d) RETURN DISTINCT d.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walkhop' AS w463_tenant_set_role, :'a_store' = :'login_w463_tenant_walkhop' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..2]->(c)-[:W463K]->(d) RETURN DISTINCT d.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*]->(c) RETURN count(DISTINCT c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'unbounded' AS w463_tenant_set_role, :'a_store' = :'login_w463_tenant_unbounded' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*]->(c) RETURN count(DISTINCT c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[:W463K*1..2]-(c) WHERE id(a) = 9463007 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'backward' AS w463_tenant_set_role, :'a_store' = :'login_w463_tenant_backward' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[:W463K*1..2]-(c) WHERE id(a) = 9463007 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*0..1]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'zero' AS w463_tenant_set_role, :'a_store' = :'login_w463_tenant_zero' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*0..1]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b)-[:W463K]->(c) WHERE id(a) = 9463001 RETURN b.k, c.k, c.tenant_id$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'props' AS w463_tenant_set_role, :'a_store' = :'login_w463_tenant_props' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b)-[:W463K]->(c) WHERE id(a) = 9463001 RETURN b.k, c.k, c.tenant_id$q$) r) s;
RESET plexaridb.store_row_filter;
RESET ROLE;
RESET plexaridb.tenant_id;
SET plexaridb.allowed_labels = 'W463P';
SET ROLE pdb_test_w463_l;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop1' AS w463_label_set_role, :'a_store' = :'login_w463_label_hop1' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9463001 RETURN type(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop1any' AS w463_label_set_role, :'a_store' = :'login_w463_label_hop1any' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9463001 RETURN type(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_label_set_role, :'a_store' = :'login_w463_label_hop2' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_label_set_role, :'a_store' = :'login_w463_label_walk' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[*1..2]-(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walku' AS w463_label_set_role, :'a_store' = :'login_w463_label_walku' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[*1..2]-(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'agg' AS w463_label_set_role, :'a_store' = :'login_w463_label_agg' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463011 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hidden_anchor' AS w463_label_set_role, :'a_store' = :'login_w463_label_hidden_anchor' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463011 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'level' AS w463_label_set_role, :'a_store' = :'login_w463_label_level' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN count(DISTINCT c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'levelcount' AS w463_label_set_role, :'a_store' = :'login_w463_label_levelcount' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN count(DISTINCT c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P)-[:W463K*1..3]->(c) WHERE a.k IN [1, 2, 11] RETURN count(DISTINCT c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'levelmany' AS w463_label_set_role, :'a_store' = :'login_w463_label_levelmany' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P)-[:W463K*1..3]->(c) WHERE a.k IN [1, 2, 11] RETURN count(DISTINCT c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..2]->(c)-[:W463K]->(d) RETURN DISTINCT d.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walkhop' AS w463_label_set_role, :'a_store' = :'login_w463_label_walkhop' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..2]->(c)-[:W463K]->(d) RETURN DISTINCT d.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*]->(c) RETURN count(DISTINCT c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'unbounded' AS w463_label_set_role, :'a_store' = :'login_w463_label_unbounded' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*]->(c) RETURN count(DISTINCT c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[:W463K*1..2]-(c) WHERE id(a) = 9463007 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'backward' AS w463_label_set_role, :'a_store' = :'login_w463_label_backward' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[:W463K*1..2]-(c) WHERE id(a) = 9463007 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*0..1]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'zero' AS w463_label_set_role, :'a_store' = :'login_w463_label_zero' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*0..1]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b)-[:W463K]->(c) WHERE id(a) = 9463001 RETURN b.k, c.k, c.tenant_id$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'props' AS w463_label_set_role, :'a_store' = :'login_w463_label_props' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b)-[:W463K]->(c) WHERE id(a) = 9463001 RETURN b.k, c.k, c.tenant_id$q$) r) s;
RESET plexaridb.store_row_filter;
RESET ROLE;
RESET plexaridb.allowed_labels;
SET plexaridb.allowed_edge_types = 'W463K';
SET ROLE pdb_test_w463_e;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop1' AS w463_type_set_role, :'a_store' = :'login_w463_type_hop1' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9463001 RETURN type(r), id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop1any' AS w463_type_set_role, :'a_store' = :'login_w463_type_hop1any' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[r]->(b) WHERE id(a) = 9463001 RETURN type(r), id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_type_set_role, :'a_store' = :'login_w463_type_hop2' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_type_set_role, :'a_store' = :'login_w463_type_walk' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[*1..2]-(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walku' AS w463_type_set_role, :'a_store' = :'login_w463_type_walku' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[*1..2]-(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'agg' AS w463_type_set_role, :'a_store' = :'login_w463_type_agg' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN count(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463011 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hidden_anchor' AS w463_type_set_role, :'a_store' = :'login_w463_type_hidden_anchor' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463011 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'level' AS w463_type_set_role, :'a_store' = :'login_w463_type_level' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN count(DISTINCT c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'levelcount' AS w463_type_set_role, :'a_store' = :'login_w463_type_levelcount' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN count(DISTINCT c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P)-[:W463K*1..3]->(c) WHERE a.k IN [1, 2, 11] RETURN count(DISTINCT c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'levelmany' AS w463_type_set_role, :'a_store' = :'login_w463_type_levelmany' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P)-[:W463K*1..3]->(c) WHERE a.k IN [1, 2, 11] RETURN count(DISTINCT c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..2]->(c)-[:W463K]->(d) RETURN DISTINCT d.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walkhop' AS w463_type_set_role, :'a_store' = :'login_w463_type_walkhop' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..2]->(c)-[:W463K]->(d) RETURN DISTINCT d.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*]->(c) RETURN count(DISTINCT c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'unbounded' AS w463_type_set_role, :'a_store' = :'login_w463_type_unbounded' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*]->(c) RETURN count(DISTINCT c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[:W463K*1..2]-(c) WHERE id(a) = 9463007 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'backward' AS w463_type_set_role, :'a_store' = :'login_w463_type_backward' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)<-[:W463K*1..2]-(c) WHERE id(a) = 9463007 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*0..1]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'zero' AS w463_type_set_role, :'a_store' = :'login_w463_type_zero' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*0..1]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b)-[:W463K]->(c) WHERE id(a) = 9463001 RETURN b.k, c.k, c.tenant_id$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'props' AS w463_type_set_role, :'a_store' = :'login_w463_type_props' AS login_agrees, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b)-[:W463K]->(c) WHERE id(a) = 9463001 RETURN b.k, c.k, c.tenant_id$q$) r) s;
RESET plexaridb.store_row_filter;
RESET ROLE;
RESET plexaridb.allowed_edge_types;
-- a policy for one role, and two roles in turn on one session with one query text
CREATE POLICY w463_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w463_all USING (node_id <> 9463002);
SET ROLE pdb_test_w463_all;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'named_role' AS w463_switch, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'named_role_walk' AS w463_switch, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
RESET ROLE;
SET ROLE pdb_test_w463_e;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'other_role' AS w463_switch, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'other_role_walk' AS w463_switch, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
RESET ROLE;
SET ROLE pdb_test_w463_all;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'named_role_again' AS w463_switch, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'named_role_again_walk' AS w463_switch, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
RESET ROLE;
SET ROLE pdb_test_w463_m;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'member_without_inherit' AS w463_switch, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'member_without_inherit_walk' AS w463_switch, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
RESET ROLE;
DROP POLICY w463_p ON pdb_nodes;
-- a rule on the relationships for one role: that role is declined, the other served, in turn on one session
CREATE POLICY w463_p ON pdb_edges_topology AS RESTRICTIVE FOR SELECT TO pdb_test_w463_all USING (edge_id <> 9463107);
SET ROLE pdb_test_w463_e;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'edge_rule_other' AS w463_switch, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'edge_rule_other_walk' AS w463_switch, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
RESET ROLE;
SET ROLE pdb_test_w463_all;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'edge_rule_named' AS w463_switch, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'edge_rule_named_walk' AS w463_switch, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
RESET ROLE;
SET ROLE pdb_test_w463_e;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'edge_rule_other_again' AS w463_switch, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'edge_rule_other_again_walk' AS w463_switch, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
RESET ROLE;
SET ROLE pdb_test_w463_all;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'edge_rule_named_again' AS w463_switch, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'edge_rule_named_again_walk' AS w463_switch, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
RESET ROLE;
DROP POLICY w463_p ON pdb_edges_topology;
-- a policy that reads session_user: the login passes it, the same role reached from another login does not
CREATE POLICY w463_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w463_all USING (node_id <> 9463002 OR session_user = 'pdb_test_w463_all');
\connect - pdb_test_w463_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'session_user_login' AS w463_switch, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w463_owner
SET ROLE pdb_test_w463_all;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'session_user_switched' AS w463_switch, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
RESET ROLE;
DROP POLICY w463_p ON pdb_nodes;
-- SET LOCAL ROLE, then the savepoint that held it rolled back: each statement judged for its own user
BEGIN;
SET LOCAL plexaridb.tenant_id = 't1';
SAVEPOINT w463_sp;
SET LOCAL ROLE pdb_test_w463_t;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'local_role' AS w463_switch, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
ROLLBACK TO SAVEPOINT w463_sp;
SELECT current_user = session_user AS w463_role_restored;
RESET plexaridb.tenant_id;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'after_rollback' AS w463_switch, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
COMMIT;
-- a changed session user: declined
SET plexaridb.tenant_id = 't1';
SET SESSION AUTHORIZATION pdb_test_w463_t;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w463_session_auth, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_session_auth, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_session_auth, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
RESET SESSION AUTHORIZATION;
RESET plexaridb.tenant_id;
-- row security on the table under the relationship-type registry: declined
\connect - :w463_owner
ALTER TABLE pdb_edge_types ENABLE ROW LEVEL SECURITY;
\connect - pdb_test_w463_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w463_registry_rls, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_registry_rls, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_registry_rls, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w463_owner
ALTER TABLE pdb_edge_types DISABLE ROW LEVEL SECURITY;
-- a statement that writes: declined (its own writes would be judged by rows read before them)
\connect - pdb_test_w463_t
BEGIN;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT * FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 SET b.seen = true RETURN count(b)$q$) AS w463_write;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 = 0 AS w463_write_declined;
ROLLBACK;
-- a node changed since the store was built is judged by its new row
\connect - :w463_owner
UPDATE pdb_nodes SET properties = properties || '{"tenant_id": "t2"}' WHERE node_id = 9463002;
UPDATE pdb_nodes SET properties = properties || '{"tenant_id": "t1"}' WHERE node_id = 9463003;
\connect - pdb_test_w463_t
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w463_node_moved, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_node_moved, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_node_moved, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'level' AS w463_node_moved, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w463_owner
UPDATE pdb_nodes SET properties = properties || '{"tenant_id": "t1"}' WHERE node_id = 9463002;
UPDATE pdb_nodes SET properties = properties || '{"tenant_id": "t2"}' WHERE node_id = 9463003;
-- Relationships written since the store was built: each one in the delta
-- is judged as a base entry is (its type admitted, both its ends
-- visible), and the readers merge the delta's entries into each node's
-- neighbours.
-- First, writes committed by another session: one relationship to a
-- visible node, one to a hidden node, one onward from a visible node, and
-- a base relationship removed.  Whether or not the janitor rebuilt in
-- between, the store answers (store_judged) and agrees.
\connect - :w463_owner
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (9463120, 9463001, 9463007, 'W463K'),
    (9463121, 9463001, 9463011, 'W463K'),
    (9463122, 9463007, 9463006, 'W463K');
DELETE FROM pdb_edges WHERE edge_id = 9463107;
\connect - pdb_test_w463_t
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w463_edge_committed, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_edge_committed, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_edge_committed, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'level' AS w463_edge_committed, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s;
RESET plexaridb.store_row_filter;
-- writes staged in the role's own transaction (on a fresh build, so no
-- write of another session sits in the delta beside them): an insert between visible
-- nodes and a removal; the count reads the tally beside them, PageRank
-- (over the base's slots) declines and agrees
\connect - :w463_owner
SET client_min_messages = warning;
SELECT public.test_store_build() IS NOT NULL AS w463_rebuilt_committed;
RESET client_min_messages;
\connect - pdb_test_w463_t
BEGIN;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9463123, 9463001, 9463006, 'W463K');
DELETE FROM pdb_edges WHERE edge_id = 9463103;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w463_edge_own_txn, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_edge_own_txn, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_edge_own_txn, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'level' AS w463_edge_own_txn, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS c0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W463P) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :c0 AS cd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w463_edge_own_txn, r::text = :'a_store' AS store_agrees, :cd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W463P) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS c0 \gset
SELECT x AS a_store FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9463001 AND 9463011) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :c0 AS cd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS w463_edge_own_txn, x = :'a_store' AS store_agrees, :cd > 0 AS store_served FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9463001 AND 9463011) s;
RESET plexaridb.store_row_filter;
ROLLBACK;
-- writes staged in the transaction the role was switched into: a node of
-- the hidden tenant, a visible node reached only through it, and a
-- removal.  The staged relationship to the hidden node is never followed.
\connect - :w463_owner
BEGIN;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9463130, 'W463P', ARRAY['W463P'], '{"k": 30, "tenant_id": "t2"}'),
    (9463131, 'W463P', ARRAY['W463P'], '{"k": 31, "tenant_id": "t1"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (9463124, 9463001, 9463130, 'W463K'),
    (9463125, 9463130, 9463131, 'W463K'),
    (9463126, 9463007, 9463131, 'W463H');
DELETE FROM pdb_edges WHERE edge_id = 9463109;
SET plexaridb.tenant_id = 't1';
SET ROLE pdb_test_w463_t;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w463_edge_switched_txn, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_edge_switched_txn, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_edge_switched_txn, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'level' AS w463_edge_switched_txn, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT count(*) = 0 AS w463_hidden_never_followed FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 AND id(c) IN [9463130, 9463131] RETURN c$q$) r;
RESET ROLE;
ROLLBACK;
\connect - :w463_owner
DELETE FROM pdb_edges WHERE edge_id IN (9463120, 9463121, 9463122);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9463107, 9463002, 9463005, 'W463K');
SET client_min_messages = warning;
SELECT public.test_store_build() IS NOT NULL AS w463_rebuilt;
RESET client_min_messages;
-- a second graph in the catalog: declined
\connect - :w463_owner
SELECT pdb_create_graph('w463g') > 1 AS w463_graph_created;
\connect - pdb_test_w463_t
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w463_two_graphs, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_two_graphs, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w463_owner
SELECT pdb_drop_graph('w463g'::text, true) IS NOT NULL AS w463_graph_dropped;
\connect - :w463_owner
\connect - pdb_test_w463_t
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w463_one_graph_again, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_one_graph_again, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w463_owner
-- inside a security definer function: declined
\connect - :w463_owner
CREATE SCHEMA w463s AUTHORIZATION pdb_test_w463_t;
GRANT USAGE ON SCHEMA w463s TO pdb_test_w463_all;
SET ROLE pdb_test_w463_t;
CREATE FUNCTION w463s.hop() RETURNS text LANGUAGE sql SECURITY DEFINER AS
$f$ SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') FROM (SELECT r::text AS x FROM plexaridb.pdb_cypher('MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)') r) s $f$;
RESET ROLE;
\connect - pdb_test_w463_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT w463s.hop() AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT w463s.hop() = :'a_store' AS store_agrees, :jd > 0 AS store_judged, w463s.hop() AS w463_definer;
\connect - :w463_owner
DROP FUNCTION w463s.hop();
DROP SCHEMA w463s;
-- a policy created and dropped, and a setting changed, between two statements of one
-- session: each statement is judged by the rules in force when it runs
\connect - :w463_owner
CREATE FUNCTION public.w463_policy(make boolean) RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $f$ BEGIN
  IF make THEN CREATE POLICY w463_p ON plexaridb.pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w463_all USING (node_id <> 9463002);
  ELSE DROP POLICY w463_p ON plexaridb.pdb_nodes; END IF; END $f$;
CREATE FUNCTION public.w463_labels(v text) RETURNS text LANGUAGE sql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $f$ SELECT set_config('plexaridb.allowed_labels', v, false) $f$;
\connect - pdb_test_w463_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w463_before, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_before, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT public.w463_policy(true);
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w463_policy_made, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_policy_made, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT public.w463_policy(false);
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w463_policy_gone, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_policy_gone, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT public.w463_labels('W463P') AS labels;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w463_labels_set, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_labels_set, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT public.w463_labels('W463P,W463Q') AS labels;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w463_labels_wider, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_labels_wider, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w463_owner
DROP FUNCTION public.w463_policy(boolean);
DROP FUNCTION public.w463_labels(text);
-- a caller without SELECT on the edge view: the SQL form's privilege error, by the store path too
REVOKE SELECT ON pdb_edges FROM pdb_test_w463_e;
\connect - pdb_test_w463_e
\set VERBOSITY terse
SELECT count(*) FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r;
SELECT count(*) FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::int AS builds;
\set VERBOSITY default
\connect - :w463_owner
GRANT SELECT ON pdb_edges TO pdb_test_w463_e;
-- the type rule written to refuse where no list is set: a role with a list
-- follows its types, a role without one follows nothing
\connect - :w463_owner
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS w463_rls_off;
SELECT pdb_enable_rls(enforce_labels := false, enforce_tenant := false, default_deny := true) IS NOT NULL AS w463_deny_on;
RESET client_min_messages;
\connect - pdb_test_w463_e
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w463_deny_typed, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_deny_typed, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_deny_typed, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'level' AS w463_deny_typed, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[*1..2]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'any' AS w463_deny_typed, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[*1..2]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w463_owner
\connect - :w463_owner
\connect - pdb_test_w463_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w463_deny_unset, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_deny_unset, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_deny_unset, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'level' AS w463_deny_unset, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a:W463P {k: 1})-[:W463K*1..3]->(c) RETURN DISTINCT c.k$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w463_owner
-- every rule written that way: a role missing any setting sees nothing by either path
\connect - :w463_owner
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS w463_rls_off;
SELECT pdb_enable_rls(default_deny := true) IS NOT NULL AS w463_deny_all_on;
RESET client_min_messages;
\connect - pdb_test_w463_t
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w463_deny_all_t, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_deny_all_t, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_deny_all_t, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w463_owner
\connect - :w463_owner
\connect - pdb_test_w463_e
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w463_deny_all_e, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->(b) WHERE id(a) = 9463001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop2' AS w463_deny_all_e, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K]->()-[:W463K]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'walk' AS w463_deny_all_e, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W463K*1..3]->(c) WHERE id(a) = 9463001 RETURN DISTINCT id(c)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w463_owner
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS w463_rls_off;
DELETE FROM pdb_edges WHERE edge_type IN ('W463K', 'W463H');
DELETE FROM pdb_nodes WHERE node_id BETWEEN 9463001 AND 9463011;
DROP OWNED BY pdb_test_w463_all, pdb_test_w463_t, pdb_test_w463_l, pdb_test_w463_e, pdb_test_w463_m;
DROP ROLE pdb_test_w463_all, pdb_test_w463_t, pdb_test_w463_l, pdb_test_w463_e, pdb_test_w463_m;
RESET client_min_messages;
-- Label counts and PageRank under row security, from the store.
--
-- A count of a label every node of whose type carries exactly that label is
-- the type's store tally when the caller's own verdict on a node carrying
-- that label alone holds for every such node: its policies read nothing of
-- the row but node_labels, and its scope no tenant.  PageRank judges every
-- node by the caller's policies and every relationship by its type and its
-- endpoints.  Each read runs with plexaridb.store_row_filter on and off:
-- store_agrees says the answers are the same, store_served that the store
-- answered the first (the session's tally of served counts or algorithm
-- calls moved).  A read the store declines shows store_served = f and
-- still agrees.  PageRank's judged_by_row counts the admitted nodes judged
-- on their own rows: a node of a clean type is judged once with its type,
-- on a row holding its label alone, where the policies read nothing but
-- the labels, and every other node on its own row.
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_rlsc_all, pdb_test_rlsc_t, pdb_test_rlsc_l, pdb_test_rlsc_x, pdb_test_rlsc_e, pdb_test_rlsc_t2, pdb_test_rlsc_n;
RESET client_min_messages;
SELECT current_user AS rlsc_owner \gset
CREATE ROLE pdb_test_rlsc_all LOGIN;
CREATE ROLE pdb_test_rlsc_t LOGIN;
CREATE ROLE pdb_test_rlsc_l LOGIN;
CREATE ROLE pdb_test_rlsc_x LOGIN;
CREATE ROLE pdb_test_rlsc_e LOGIN;
CREATE ROLE pdb_test_rlsc_t2 LOGIN;
CREATE ROLE pdb_test_rlsc_n LOGIN;
ALTER ROLE pdb_test_rlsc_t SET plexaridb.tenant_id = 't1';
ALTER ROLE pdb_test_rlsc_t2 SET plexaridb.tenant_id = 't2';
ALTER ROLE pdb_test_rlsc_n SET plexaridb.tenant_id = '1';
ALTER ROLE pdb_test_rlsc_l SET plexaridb.allowed_labels = 'W497P, W497S';
ALTER ROLE pdb_test_rlsc_x SET plexaridb.allowed_labels = 'W497Z';
ALTER ROLE pdb_test_rlsc_e SET plexaridb.allowed_edge_types = 'W497K';
SELECT bool_and(pdb_grant_tenant_access(r) IS NOT NULL) AS rlsc_granted
  FROM unnest(ARRAY['pdb_test_rlsc_all', 'pdb_test_rlsc_t', 'pdb_test_rlsc_l', 'pdb_test_rlsc_x', 'pdb_test_rlsc_e', 'pdb_test_rlsc_t2', 'pdb_test_rlsc_n']) r;
-- W497P and W497S are clean labels (each node of the type carries exactly
-- it); W497Q is not (one of its nodes carries a second label)
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9497001, 'W497P', ARRAY['W497P'], '{"k": 1, "tenant_id": "t1"}'),
    (9497002, 'W497P', ARRAY['W497P'], '{"k": 2, "tenant_id": "t1"}'),
    (9497003, 'W497P', ARRAY['W497P'], '{"k": 3, "tenant_id": "t1"}'),
    (9497004, 'W497P', ARRAY['W497P'], '{"k": 4, "tenant_id": "t1"}'),
    (9497005, 'W497P', ARRAY['W497P'], '{"k": 5, "tenant_id": "t2"}'),
    (9497006, 'W497P', ARRAY['W497P'], '{"k": 6, "tenant_id": "t2"}'),
    (9497007, 'W497Q', ARRAY['W497Q'], '{"k": 7, "tenant_id": "t1"}'),
    (9497008, 'W497Q', ARRAY['W497Q', 'W497R'], '{"k": 8, "tenant_id": "t1"}'),
    (9497009, 'W497S', ARRAY['W497S'], '{"k": 9, "tenant_id": "t1"}'),
    (9497010, 'W497S', ARRAY['W497S'], '{"k": 10, "tenant_id": "t2"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (9497101, 9497001, 9497002, 'W497K'),
    (9497102, 9497002, 9497003, 'W497K'),
    (9497103, 9497003, 9497001, 'W497K'),
    (9497104, 9497001, 9497005, 'W497K'),
    (9497105, 9497005, 9497006, 'W497K'),
    (9497106, 9497006, 9497001, 'W497K'),
    (9497107, 9497002, 9497007, 'W497K'),
    (9497108, 9497007, 9497009, 'W497K'),
    (9497109, 9497009, 9497010, 'W497K'),
    (9497110, 9497010, 9497002, 'W497K'),
    (9497111, 9497004, 9497004, 'W497K'),
    (9497112, 9497008, 9497001, 'W497K'),
    (9497113, 9497001, 9497009, 'W497H'),
    (9497114, 9497003, 9497010, 'W497H'),
    (9497115, 9497001, 9497002, 'W497H');
SET client_min_messages = warning;
SELECT pdb_enable_rls() IS NOT NULL AS rlsc_rls_on;
SELECT public.test_store_build() IS NOT NULL AS rlsc_built;
RESET client_min_messages;
-- the extension's policies with the tenant rule, which reads the
-- properties: counts decline whether the tenant is set or not; PageRank is
-- served
\connect - pdb_test_rlsc_t
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countP' AS rlsc_tenant_set, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497S) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countS' AS rlsc_tenant_set, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497S) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497Q) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countQ' AS rlsc_tenant_set, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497Q) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsc_tenant_set, x = :'a_store' AS store_agrees, :sd > 0 AS store_served, :jd AS judged_by_row, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099) s;
RESET plexaridb.store_row_filter;
\connect - pdb_test_rlsc_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countP' AS rlsc_tenant_unset, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497S) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countS' AS rlsc_tenant_unset, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497S) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497Q) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countQ' AS rlsc_tenant_unset, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497Q) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsc_tenant_unset, x = :'a_store' AS store_agrees, :sd > 0 AS store_served, :jd AS judged_by_row, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099) s;
RESET plexaridb.store_row_filter;
-- the label and type rules alone: counts are served by the tallies
\connect - :rlsc_owner
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS rlsc_rls_off;
SELECT pdb_enable_rls(enforce_tenant := false) IS NOT NULL AS rlsc_labels_on;
RESET client_min_messages;
\connect - pdb_test_rlsc_l
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countP' AS rlsc_labels_overlap, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497S) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countS' AS rlsc_labels_overlap, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497S) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497Q) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countQ' AS rlsc_labels_overlap, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497Q) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsc_labels_overlap, x = :'a_store' AS store_agrees, :sd > 0 AS store_served, :jd AS judged_by_row, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099) s;
RESET plexaridb.store_row_filter;
\connect - pdb_test_rlsc_x
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countP' AS rlsc_labels_disjoint, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497S) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countS' AS rlsc_labels_disjoint, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497S) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497Q) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countQ' AS rlsc_labels_disjoint, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497Q) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsc_labels_disjoint, x = :'a_store' AS store_agrees, :sd > 0 AS store_served, :jd AS judged_by_row, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099) s;
RESET plexaridb.store_row_filter;
\connect - pdb_test_rlsc_e
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countP' AS rlsc_edge_types, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497S) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countS' AS rlsc_edge_types, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497S) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497Q) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countQ' AS rlsc_edge_types, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497Q) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsc_edge_types, x = :'a_store' AS store_agrees, :sd > 0 AS store_served, :jd AS judged_by_row, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099) s;
RESET plexaridb.store_row_filter;
\connect - pdb_test_rlsc_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countP' AS rlsc_admit_all, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497S) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countS' AS rlsc_admit_all, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497S) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497Q) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countQ' AS rlsc_admit_all, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497Q) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsc_admit_all, x = :'a_store' AS store_agrees, :sd > 0 AS store_served, :jd AS judged_by_row, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099) s;
RESET plexaridb.store_row_filter;
-- a policy that hides every node: counts of 0 and no PageRank row, served
\connect - :rlsc_owner
CREATE POLICY rlsc_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_rlsc_all USING (false);
\connect - pdb_test_rlsc_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countP' AS rlsc_hide_all, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497S) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countS' AS rlsc_hide_all, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497S) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497Q) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countQ' AS rlsc_hide_all, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497Q) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsc_hide_all, x = :'a_store' AS store_agrees, :sd > 0 AS store_served, :jd AS judged_by_row, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099) s;
RESET plexaridb.store_row_filter;
\connect - :rlsc_owner
DROP POLICY rlsc_p ON pdb_nodes;
-- one that admits every row by its own rule
\connect - :rlsc_owner
CREATE POLICY rlsc_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_rlsc_all USING (true);
\connect - pdb_test_rlsc_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countP' AS rlsc_true, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497S) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countS' AS rlsc_true, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497S) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497Q) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countQ' AS rlsc_true, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497Q) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsc_true, x = :'a_store' AS store_agrees, :sd > 0 AS store_served, :jd AS judged_by_row, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099) s;
RESET plexaridb.store_row_filter;
\connect - :rlsc_owner
DROP POLICY rlsc_p ON pdb_nodes;
-- one that reads the labels another way than the extension's own policies do: by an array operator on the list
\connect - :rlsc_owner
CREATE POLICY rlsc_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_rlsc_all USING (NOT node_labels @> ARRAY['W497S'] AND 'W497Q' <> ALL (node_labels));
\connect - pdb_test_rlsc_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countP' AS rlsc_labels_ops, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497S) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countS' AS rlsc_labels_ops, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497S) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497Q) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countQ' AS rlsc_labels_ops, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497Q) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsc_labels_ops, x = :'a_store' AS store_agrees, :sd > 0 AS store_served, :jd AS judged_by_row, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099) s;
RESET plexaridb.store_row_filter;
\connect - :rlsc_owner
DROP POLICY rlsc_p ON pdb_nodes;
-- one that reads the labels through a function: the count declines
\connect - :rlsc_owner
CREATE POLICY rlsc_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_rlsc_all USING (array_to_string(node_labels, ',') <> 'W497S');
\connect - pdb_test_rlsc_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countP' AS rlsc_labels_func, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497S) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countS' AS rlsc_labels_func, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497S) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497Q) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countQ' AS rlsc_labels_func, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497Q) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsc_labels_func, x = :'a_store' AS store_agrees, :sd > 0 AS store_served, :jd AS judged_by_row, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099) s;
RESET plexaridb.store_row_filter;
\connect - :rlsc_owner
DROP POLICY rlsc_p ON pdb_nodes;
-- one that reads a property: counts decline, PageRank is served
\connect - :rlsc_owner
CREATE POLICY rlsc_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_rlsc_all USING ((properties->>'k')::int <> 2);
\connect - pdb_test_rlsc_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countP' AS rlsc_property, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497S) RETURN count(*)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countS' AS rlsc_property, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497S) RETURN count(*)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497Q) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countQ' AS rlsc_property, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497Q) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsc_property, x = :'a_store' AS store_agrees, :sd > 0 AS store_served, :jd AS judged_by_row, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099) s;
RESET plexaridb.store_row_filter;
\connect - :rlsc_owner
DROP POLICY rlsc_p ON pdb_nodes;
-- one that raises on a label's nodes: the count declines and both paths raise
\connect - :rlsc_owner
CREATE POLICY rlsc_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_rlsc_all USING (CASE WHEN node_labels && ARRAY['W497P'] THEN 1 / (length(current_setting('rlsc.zero', true)) - 1) = 1 ELSE true END);
\connect - pdb_test_rlsc_all
SET rlsc.zero = 'x';
\set VERBOSITY terse
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS rlsc_raise_count_served;
SET plexaridb.store_row_filter = off;
SELECT r::text FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT count(*) FROM pdb_pagerank(0.85, 20, 0);
SET plexaridb.store_row_filter = off;
SELECT count(*) FROM pdb_pagerank(0.85, 20, 0);
RESET plexaridb.store_row_filter;
\set VERBOSITY default
-- the same rule where it does not raise
SET rlsc.zero = 'xy';
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countP' AS rlsc_raise_not, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsc_raise_not, x = :'a_store' AS store_agrees, :sd > 0 AS store_served, :jd AS judged_by_row, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099) s;
RESET plexaridb.store_row_filter;
\connect - :rlsc_owner
DROP POLICY rlsc_p ON pdb_nodes;
-- a session whose first statement is PageRank: the store is mapped for it
\connect - pdb_test_rlsc_all
SELECT count(*) AS rlsc_cold_rows FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS rlsc_cold_served;
-- a node written in the transaction: the tally and the base decline, and
-- the SQL form counts it
\connect - pdb_test_rlsc_all
BEGIN;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9497011, 'W497P', ARRAY['W497P'], '{"k": 11}');
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countP' AS rlsc_own_write, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497P) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsc_own_write, x = :'a_store' AS store_agrees, :sd > 0 AS store_served, :jd AS judged_by_row, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497001 AND 9497099) s;
RESET plexaridb.store_row_filter;
ROLLBACK;
-- Counts and PageRank by node group, under the tenant rule.  A node's
-- group is its exact labels and the exact value of its properties'
-- tenant_id, or that it has none; the store keeps each node's group when
-- it is built with row security on pdb_nodes.  A policy that reads nothing
-- of a row but the labels and properties -> or ->> 'tenant_id' is judged
-- once per group, on a row holding the group's labels and that one key.
-- W497G holds a node per tenant value: t1, t2, no key, JSON null (the
-- store keeps no top-level null, so it reads as no key, on both paths),
-- the number 1 and the string "1"; two nodes carry W497G and W497M, in
-- either order.  judged_by_row is 0 where the groups answer.
\connect - :rlsc_owner
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS rlsg_rls_off;
RESET client_min_messages;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9497021, 'W497G', ARRAY['W497G'], '{"tenant_id": "t1"}'),
    (9497022, 'W497G', ARRAY['W497G'], '{"tenant_id": "t2"}'),
    (9497023, 'W497G', ARRAY['W497G'], '{"k": 23}'),
    (9497024, 'W497G', ARRAY['W497G'], '{"tenant_id": null}'),
    (9497025, 'W497G', ARRAY['W497G'], '{"tenant_id": 1}'),
    (9497026, 'W497G', ARRAY['W497G'], '{"tenant_id": "1"}'),
    (9497027, 'W497G', ARRAY['W497G', 'W497M'], '{"tenant_id": "t1"}'),
    (9497028, 'W497M', ARRAY['W497M', 'W497G'], '{"tenant_id": "t2"}'),
    (9497029, 'W497G', ARRAY['W497G'], '{"tenant_id": "t1", "x": 5}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (9497121, 9497021, 9497022, 'W497K'),
    (9497122, 9497022, 9497023, 'W497K'),
    (9497123, 9497023, 9497021, 'W497K'),
    (9497124, 9497024, 9497025, 'W497K'),
    (9497125, 9497025, 9497026, 'W497K'),
    (9497126, 9497026, 9497027, 'W497K'),
    (9497127, 9497027, 9497028, 'W497K'),
    (9497128, 9497028, 9497029, 'W497K'),
    (9497129, 9497029, 9497021, 'W497K'),
    (9497130, 9497021, 9497027, 'W497K');
-- a base built without row security holds no groups: the counts decline
SELECT public.test_store_build() IS NOT NULL AS rlsg_built_bare;
SET client_min_messages = warning;
SELECT pdb_enable_rls() IS NOT NULL AS rlsg_rls_on;
RESET client_min_messages;
\connect - pdb_test_rlsc_t
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countG' AS rlsg_no_section, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
-- built with row security on: the groups answer
\connect - :rlsc_owner
SELECT public.test_store_build() IS NOT NULL AS rlsg_built;
\connect - pdb_test_rlsc_t
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countG' AS rlsg_tenant_t1, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497M) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countM' AS rlsg_tenant_t1, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497M) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsg_tenant_t1, x = :'a_store' AS store_agrees, :sd > 0 AS store_served, :jd AS judged_by_row, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039) s;
RESET plexaridb.store_row_filter;
\connect - pdb_test_rlsc_t2
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countG' AS rlsg_tenant_t2, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497M) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countM' AS rlsg_tenant_t2, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497M) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsg_tenant_t2, x = :'a_store' AS store_agrees, :sd > 0 AS store_served, :jd AS judged_by_row, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039) s;
RESET plexaridb.store_row_filter;
-- the tenant '1' is the string "1", not the number 1
\connect - pdb_test_rlsc_n
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countG' AS rlsg_tenant_str1, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497M) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countM' AS rlsg_tenant_str1, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497M) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsg_tenant_str1, x = :'a_store' AS store_agrees, :sd > 0 AS store_served, :jd AS judged_by_row, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039) s;
RESET plexaridb.store_row_filter;
\connect - pdb_test_rlsc_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countG' AS rlsg_tenant_unset, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497M) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countM' AS rlsg_tenant_unset, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497M) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsg_tenant_unset, x = :'a_store' AS store_agrees, :sd > 0 AS store_served, :jd AS judged_by_row, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039) s;
RESET plexaridb.store_row_filter;
-- a hand-written rule by ->>: the number 1 and the string "1" both read '1'
\connect - :rlsc_owner
CREATE POLICY rlsc_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_rlsc_all USING (properties->>'tenant_id' = '1');
\connect - pdb_test_rlsc_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countG' AS rlsg_text_1, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsg_text_1, x = :'a_store' AS store_agrees, :sd > 0 AS store_served, :jd AS judged_by_row, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039) s;
RESET plexaridb.store_row_filter;
\connect - :rlsc_owner
DROP POLICY rlsc_p ON pdb_nodes;
-- no key reads NULL, and so does the JSON null the store dropped
\connect - :rlsc_owner
CREATE POLICY rlsc_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_rlsc_all USING (properties->'tenant_id' IS NULL);
\connect - pdb_test_rlsc_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countG' AS rlsg_key_absent, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsg_key_absent, x = :'a_store' AS store_agrees, :sd > 0 AS store_served, :jd AS judged_by_row, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039) s;
RESET plexaridb.store_row_filter;
\connect - :rlsc_owner
DROP POLICY rlsc_p ON pdb_nodes;
-- a JSON null value: none is kept
\connect - :rlsc_owner
CREATE POLICY rlsc_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_rlsc_all USING (properties->'tenant_id' = 'null'::jsonb);
\connect - pdb_test_rlsc_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countG' AS rlsg_json_null, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsg_json_null, x = :'a_store' AS store_agrees, :sd > 0 AS store_served, :jd AS judged_by_row, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039) s;
RESET plexaridb.store_row_filter;
\connect - :rlsc_owner
DROP POLICY rlsc_p ON pdb_nodes;
-- the key read through another function: no group; the SQL form answers
\connect - :rlsc_owner
CREATE POLICY rlsc_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_rlsc_all USING (jsonb_extract_path(properties, 'tenant_id') IS NOT NULL);
\connect - pdb_test_rlsc_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countG' AS rlsg_extract_path, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsg_extract_path, x = :'a_store' AS store_agrees, :sd > 0 AS store_served, :jd AS judged_by_row, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039) s;
RESET plexaridb.store_row_filter;
\connect - :rlsc_owner
DROP POLICY rlsc_p ON pdb_nodes;
-- a node moved to another tenant by UPDATE, committed: the node epoch does
-- not move on a property write, so the groups must notice the move on
-- their own: every count equals the SQL form's for both tenants (served or not
-- depends on whether a build has run since)
\connect - :rlsc_owner
UPDATE pdb_nodes SET properties = jsonb_set(properties, '{tenant_id}', '"t2"') WHERE node_id = 9497021;
SELECT r::text AS rlsg_cypher_set FROM pdb_cypher($q$MATCH (n:W497G {x: 5}) SET n.tenant_id = 't2' RETURN count(n)$q$) r;
\connect - pdb_test_rlsc_t
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countG' AS rlsg_moved_t1, r::text = :'a_store' AS store_agrees, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsg_moved_t1, x = :'a_store' AS store_agrees, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039) s;
RESET plexaridb.store_row_filter;
\connect - pdb_test_rlsc_t2
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countG' AS rlsg_moved_t2, r::text = :'a_store' AS store_agrees, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsg_moved_t2, x = :'a_store' AS store_agrees, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039) s;
RESET plexaridb.store_row_filter;
-- after a build the groups hold the moves
\connect - :rlsc_owner
SELECT public.test_store_build() IS NOT NULL AS rlsg_rebuilt;
\connect - pdb_test_rlsc_t
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countG' AS rlsg_rebuilt_t1, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsg_rebuilt_t1, x = :'a_store' AS store_agrees, :sd > 0 AS store_served, :jd AS judged_by_row, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039) s;
RESET plexaridb.store_row_filter;
\connect - pdb_test_rlsc_t2
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countG' AS rlsg_rebuilt_t2, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsg_rebuilt_t2, x = :'a_store' AS store_agrees, :sd > 0 AS store_served, :jd AS judged_by_row, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039) s;
RESET plexaridb.store_row_filter;
-- moves pending in the transaction, by UPDATE and by Cypher SET: the
-- groups decline, and the counts are the SQL form's, which sees them.  The
-- tenant rule is hand-written on a setting the role may change: the moves
-- run with it unset, the counts as t1
\connect - :rlsc_owner
CREATE POLICY rlsc_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_rlsc_all USING (current_setting('rlsc.tenant', true) IS NULL OR properties->'tenant_id' = to_jsonb(current_setting('rlsc.tenant', true)));
\connect - pdb_test_rlsc_all
BEGIN;
UPDATE pdb_nodes SET properties = properties || '{"tenant_id": "t1"}' WHERE node_id = 9497022;
SELECT r::text AS rlsg_pending_set FROM pdb_cypher($q$MATCH (n:W497M) WHERE n.tenant_id = 't2' SET n.tenant_id = 't1' RETURN count(n)$q$) r;
SET LOCAL rlsc.tenant = 't1';
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countG' AS rlsg_pending_t1, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497G) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS s0 \gset
SELECT r::text AS a_store FROM pdb_cypher($q$MATCH (n:W497M) RETURN count(n)$q$) r \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :s0 AS sd \gset
SET plexaridb.store_row_filter = off;
SELECT 'countM' AS rlsg_pending_t1, r::text = :'a_store' AS store_agrees, :sd > 0 AS store_served, r::text AS answer FROM pdb_cypher($q$MATCH (n:W497M) RETURN count(n)$q$) r;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint AS s0, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS j0 \gset
SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS store FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039 \gset a_
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_pagerank')::bigint - :s0 AS sd, (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'pagerank' AS rlsg_pending_t1, x = :'a_store' AS store_agrees, :sd > 0 AS store_served, :jd AS judged_by_row, x AS answer FROM (SELECT coalesce(string_agg(node_id || ':' || round(pagerank_score::numeric, 12), ' ' ORDER BY node_id), '-') AS x FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 9497021 AND 9497039) s;
RESET plexaridb.store_row_filter;
ROLLBACK;
\connect - :rlsc_owner
DROP POLICY rlsc_p ON pdb_nodes;
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS rlsg_rls_off;
SELECT pdb_enable_rls(enforce_tenant := false) IS NOT NULL AS rlsg_labels_on;
RESET client_min_messages;

-- A caller without SELECT on pdb_edges, which PageRank's SQL form reads,
-- gets that form's privilege error with the store's filter on too: the
-- store declines rather than answer for a relation the caller cannot read
\connect - :rlsc_owner
REVOKE SELECT ON pdb_edges FROM pdb_test_rlsc_all;
\connect - pdb_test_rlsc_all
\set VERBOSITY terse
SELECT count(*) FROM pdb_pagerank(0.85, 20, 0);
SET plexaridb.store_row_filter = off;
SELECT count(*) FROM pdb_pagerank(0.85, 20, 0);
RESET plexaridb.store_row_filter;
\set VERBOSITY default
\connect - :rlsc_owner
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS rlsc_rls_off;
DELETE FROM pdb_edges WHERE edge_id BETWEEN 9497101 AND 9497199;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 9497001 AND 9497099;
DROP OWNED BY pdb_test_rlsc_all, pdb_test_rlsc_t, pdb_test_rlsc_l, pdb_test_rlsc_x, pdb_test_rlsc_e, pdb_test_rlsc_t2, pdb_test_rlsc_n;
DROP ROLE pdb_test_rlsc_all, pdb_test_rlsc_t, pdb_test_rlsc_l, pdb_test_rlsc_x, pdb_test_rlsc_e, pdb_test_rlsc_t2, pdb_test_rlsc_n;
RESET client_min_messages;

-- Graph algorithms under row security answer from the store over the nodes
-- and relationships the caller's policies admit, and agree with their SQL
-- forms (plexaridb.store_row_filter off) for every kind of caller:
-- store_agrees compares the two, store_served says the store answered for
-- that algorithm.  The graph holds, for tenant t1: an antiparallel pair, a
-- relationship repeated, a self-loop, an isolated node, a node whose only
-- neighbour is another tenant's, a relationship of type W586L, a path
-- through tenant t2's nodes that would join two of t1's components if it
-- were read, a triangle of t1's nodes and one through t2's.  w586_run runs a query with the filter on or off and gives an
-- error as its text, so an error compares too.
\connect - :rlsc_owner
SELECT current_user AS w586_owner \gset
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w586_t, pdb_test_w586_l, pdb_test_w586_e, pdb_test_w586_all;
CREATE ROLE pdb_test_w586_t LOGIN;
CREATE ROLE pdb_test_w586_l LOGIN;
CREATE ROLE pdb_test_w586_e LOGIN;
CREATE ROLE pdb_test_w586_all LOGIN;
ALTER ROLE pdb_test_w586_t SET plexaridb.tenant_id = 't1';
ALTER ROLE pdb_test_w586_l SET plexaridb.allowed_labels = 'W586A';
ALTER ROLE pdb_test_w586_e SET plexaridb.allowed_edge_types = 'W586K';
SELECT pdb_grant_tenant_access(r) IS NOT NULL AS w586_granted
  FROM unnest(ARRAY['pdb_test_w586_t', 'pdb_test_w586_l', 'pdb_test_w586_e', 'pdb_test_w586_all']) r;
CREATE FUNCTION public.w586_run(q text, filter boolean) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE r text;
BEGIN
    PERFORM set_config('plexaridb.store_row_filter', CASE WHEN filter THEN 'on' ELSE 'off' END, true);
    EXECUTE q INTO r;
    PERFORM set_config('plexaridb.store_row_filter', 'on', true);
    RETURN coalesce(r, '(null)');
EXCEPTION WHEN others THEN
    RETURN 'ERROR: ' || SQLERRM;
END $f$;
GRANT EXECUTE ON FUNCTION public.w586_run(text, boolean) TO PUBLIC;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9586001, 'W586A', ARRAY['W586A'], '{"tenant_id": "t1"}'),
    (9586002, 'W586A', ARRAY['W586A'], '{"tenant_id": "t1"}'),
    (9586003, 'W586B', ARRAY['W586B'], '{"tenant_id": "t1"}'),
    (9586004, 'W586A', ARRAY['W586A'], '{"tenant_id": "t1"}'),
    (9586005, 'W586A', ARRAY['W586A'], '{"tenant_id": "t1"}'),
    (9586006, 'W586A', ARRAY['W586A'], '{"tenant_id": "t1"}'),
    (9586007, 'W586A', ARRAY['W586A'], '{"tenant_id": "t1"}'),
    (9586011, 'W586A', ARRAY['W586A'], '{"tenant_id": "t2"}'),
    (9586012, 'W586A', ARRAY['W586A'], '{"tenant_id": "t2"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (9586101, 9586001, 9586002, 'W586K'),
    (9586102, 9586002, 9586001, 'W586K'),
    (9586103, 9586001, 9586002, 'W586K'),
    (9586104, 9586002, 9586003, 'W586K'),
    (9586105, 9586003, 9586004, 'W586L'),
    (9586106, 9586004, 9586004, 'W586K'),
    (9586107, 9586006, 9586011, 'W586K'),
    (9586108, 9586011, 9586012, 'W586K'),
    (9586109, 9586012, 9586007, 'W586K'),
    (9586110, 9586004, 9586011, 'W586K'),
    (9586112, 9586003, 9586001, 'W586K'),
    (9586113, 9586012, 9586004, 'W586K');
SELECT pdb_enable_rls() IS NOT NULL AS w586_rls_on;
SELECT public.test_store_build() IS NOT NULL AS w586_built;
RESET client_min_messages;
-- the owner, whom no policy restricts: the store answers on its unrestricted
-- path, so store_served stays f
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'owner: components' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT pdb_component_count()::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'owner: count' AS w586_connected_components, public.w586_run($q$SELECT pdb_component_count()::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'owner: sizes' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint - :c0 AS cd \gset
SELECT 'owner: communities' AS w586_label_propagation, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'owner: exact' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'owner: sampled' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'owner: top 2' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'owner: scores' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'owner: top 2' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint - :c0 AS cd \gset
SELECT 'owner: counts' AS w586_node_triangle_count, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'owner: coefficients' AS w586_clustering_coefficient, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'owner: average' AS w586_global_clustering_coefficient, public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint - :c0 AS cd \gset
SELECT 'owner: 2-core' AS w586_k_core, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'owner: all' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'owner: listed' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
-- a tenant's role, logged in
\connect - pdb_test_w586_t
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: components' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT pdb_component_count()::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: count' AS w586_connected_components, public.w586_run($q$SELECT pdb_component_count()::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: sizes' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: communities' AS w586_label_propagation, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: exact' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: sampled' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: top 2' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: scores' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: top 2' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: counts' AS w586_node_triangle_count, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: coefficients' AS w586_clustering_coefficient, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: average' AS w586_global_clustering_coefficient, public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: 2-core' AS w586_k_core, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: all' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: listed' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
-- the same role with row_security off: the SQL form's error, filter on as off
SET row_security = off;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, row_security off: components' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT pdb_component_count()::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, row_security off: count' AS w586_connected_components, public.w586_run($q$SELECT pdb_component_count()::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, row_security off: sizes' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, row_security off: communities' AS w586_label_propagation, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, row_security off: exact' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, row_security off: sampled' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, row_security off: top 2' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, row_security off: scores' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, row_security off: top 2' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, row_security off: counts' AS w586_node_triangle_count, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, row_security off: coefficients' AS w586_clustering_coefficient, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, row_security off: average' AS w586_global_clustering_coefficient, public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, row_security off: 2-core' AS w586_k_core, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, row_security off: all' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, row_security off: listed' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
RESET row_security;
-- reached by SET ROLE, as a pooled connection reaches it
\connect - :w586_owner
SET plexaridb.tenant_id = 't1';
SET ROLE pdb_test_w586_t;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: components' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT pdb_component_count()::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: count' AS w586_connected_components, public.w586_run($q$SELECT pdb_component_count()::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: sizes' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: communities' AS w586_label_propagation, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: exact' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: sampled' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: top 2' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: scores' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: top 2' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: counts' AS w586_node_triangle_count, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: coefficients' AS w586_clustering_coefficient, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: average' AS w586_global_clustering_coefficient, public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: 2-core' AS w586_k_core, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: all' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: listed' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
RESET ROLE;
RESET plexaridb.tenant_id;
-- a write in the caller's transaction that the base does not hold: a node
-- and a relationship joining two of its components, then a node moved to
-- another tenant.  The SQL form answers (store_served = f).
BEGIN;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (9586008, 'W586A', ARRAY['W586A'], '{"tenant_id": "t1"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9586111, 9586005, 9586008, 'W586K');
SET LOCAL plexaridb.tenant_id = 't1';
SET LOCAL ROLE pdb_test_w586_t;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: components' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT pdb_component_count()::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: count' AS w586_connected_components, public.w586_run($q$SELECT pdb_component_count()::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: sizes' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: communities' AS w586_label_propagation, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: exact' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: sampled' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: top 2' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: scores' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: top 2' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: counts' AS w586_node_triangle_count, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: coefficients' AS w586_clustering_coefficient, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: average' AS w586_global_clustering_coefficient, public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: 2-core' AS w586_k_core, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: all' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: listed' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
ROLLBACK;
BEGIN;
UPDATE pdb_nodes SET properties = properties || '{"tenant_id": "t2"}' WHERE node_id = 9586002;
SET LOCAL plexaridb.tenant_id = 't1';
SET LOCAL ROLE pdb_test_w586_t;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a node moved to t2 pending: components' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT pdb_component_count()::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a node moved to t2 pending: count' AS w586_connected_components, public.w586_run($q$SELECT pdb_component_count()::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a node moved to t2 pending: sizes' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a node moved to t2 pending: communities' AS w586_label_propagation, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a node moved to t2 pending: exact' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a node moved to t2 pending: sampled' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a node moved to t2 pending: top 2' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a node moved to t2 pending: scores' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a node moved to t2 pending: top 2' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a node moved to t2 pending: counts' AS w586_node_triangle_count, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a node moved to t2 pending: coefficients' AS w586_clustering_coefficient, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a node moved to t2 pending: average' AS w586_global_clustering_coefficient, public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a node moved to t2 pending: 2-core' AS w586_k_core, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a node moved to t2 pending: all' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a node moved to t2 pending: listed' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
ROLLBACK;
-- the role with BYPASSRLS: no policy applies, the store answers on its
-- unrestricted path
ALTER ROLE pdb_test_w586_t BYPASSRLS;
SET plexaridb.tenant_id = 't1';
SET ROLE pdb_test_w586_t;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 with BYPASSRLS: components' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT pdb_component_count()::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 with BYPASSRLS: count' AS w586_connected_components, public.w586_run($q$SELECT pdb_component_count()::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 with BYPASSRLS: sizes' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 with BYPASSRLS: communities' AS w586_label_propagation, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 with BYPASSRLS: exact' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 with BYPASSRLS: sampled' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 with BYPASSRLS: top 2' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 with BYPASSRLS: scores' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 with BYPASSRLS: top 2' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 with BYPASSRLS: counts' AS w586_node_triangle_count, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 with BYPASSRLS: coefficients' AS w586_clustering_coefficient, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 with BYPASSRLS: average' AS w586_global_clustering_coefficient, public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 with BYPASSRLS: 2-core' AS w586_k_core, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 with BYPASSRLS: all' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 with BYPASSRLS: listed' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
RESET ROLE;
RESET plexaridb.tenant_id;
ALTER ROLE pdb_test_w586_t NOBYPASSRLS;
-- called through a SECURITY DEFINER function the owner owns: it runs as the
-- owner, as the SQL form does
CREATE FUNCTION public.w586_as_owner(q text) RETURNS text LANGUAGE plpgsql SECURITY DEFINER AS $f$
DECLARE r text;
BEGIN
    EXECUTE q INTO r;
    RETURN r;
END $f$;
GRANT EXECUTE ON FUNCTION public.w586_as_owner(text) TO PUBLIC;
\connect - pdb_test_w586_t
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$d$)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 through a definer: components' AS w586_connected_components, public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$d$)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT public.w586_as_owner($d$SELECT pdb_component_count()::text$d$)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 through a definer: count' AS w586_connected_components, public.w586_run($q$SELECT public.w586_as_owner($d$SELECT pdb_component_count()::text$d$)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$d$)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 through a definer: sizes' AS w586_connected_components, public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$d$)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$d$)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 through a definer: communities' AS w586_label_propagation, public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$d$)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$d$)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 through a definer: exact' AS w586_betweenness, public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$d$)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$d$)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 through a definer: sampled' AS w586_betweenness, public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$d$)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$d$)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 through a definer: top 2' AS w586_betweenness, public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$d$)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$d$)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 through a definer: scores' AS w586_closeness, public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$d$)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$d$)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 through a definer: top 2' AS w586_closeness, public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$d$)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$d$)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 through a definer: counts' AS w586_node_triangle_count, public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$d$)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$d$)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 through a definer: coefficients' AS w586_clustering_coefficient, public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$d$)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT public.w586_as_owner($d$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$d$)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 through a definer: average' AS w586_global_clustering_coefficient, public.w586_run($q$SELECT public.w586_as_owner($d$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$d$)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$d$)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 through a definer: 2-core' AS w586_k_core, public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$d$)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$d$)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 through a definer: all' AS w586_core_numbers, public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$d$)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$d$)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 through a definer: listed' AS w586_core_numbers, public.w586_run($q$SELECT public.w586_as_owner($d$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$d$)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
-- a role without SELECT on one graph relation at a time: the same answer
-- or error with the filter on as off, whichever relation it is
\connect - :w586_owner
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w586_rv;
CREATE ROLE pdb_test_w586_rv LOGIN;
ALTER ROLE pdb_test_w586_rv SET plexaridb.tenant_id = 't1';
SELECT pdb_grant_tenant_access('pdb_test_w586_rv') IS NOT NULL AS w586_rv_granted;
REVOKE SELECT ON pdb_nodes FROM pdb_test_w586_rv;
RESET client_min_messages;
\connect - pdb_test_w586_rv
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: components' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT pdb_component_count()::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: count' AS w586_connected_components, public.w586_run($q$SELECT pdb_component_count()::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: sizes' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: communities' AS w586_label_propagation, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: exact' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: sampled' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: top 2' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: scores' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: top 2' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: counts' AS w586_node_triangle_count, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: coefficients' AS w586_clustering_coefficient, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: average' AS w586_global_clustering_coefficient, public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: 2-core' AS w586_k_core, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: all' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: listed' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
\connect - :w586_owner
SET client_min_messages = warning;
DROP OWNED BY pdb_test_w586_rv;
DROP ROLE pdb_test_w586_rv;
RESET client_min_messages;
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w586_rv;
CREATE ROLE pdb_test_w586_rv LOGIN;
ALTER ROLE pdb_test_w586_rv SET plexaridb.tenant_id = 't1';
SELECT pdb_grant_tenant_access('pdb_test_w586_rv') IS NOT NULL AS w586_rv_granted;
REVOKE SELECT ON pdb_edges FROM pdb_test_w586_rv;
RESET client_min_messages;
\connect - pdb_test_w586_rv
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: components' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT pdb_component_count()::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: count' AS w586_connected_components, public.w586_run($q$SELECT pdb_component_count()::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: sizes' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: communities' AS w586_label_propagation, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: exact' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: sampled' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: top 2' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: scores' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: top 2' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: counts' AS w586_node_triangle_count, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: coefficients' AS w586_clustering_coefficient, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: average' AS w586_global_clustering_coefficient, public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: 2-core' AS w586_k_core, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: all' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: listed' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
\connect - :w586_owner
SET client_min_messages = warning;
DROP OWNED BY pdb_test_w586_rv;
DROP ROLE pdb_test_w586_rv;
RESET client_min_messages;
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w586_rv;
CREATE ROLE pdb_test_w586_rv LOGIN;
ALTER ROLE pdb_test_w586_rv SET plexaridb.tenant_id = 't1';
SELECT pdb_grant_tenant_access('pdb_test_w586_rv') IS NOT NULL AS w586_rv_granted;
REVOKE SELECT ON pdb_edges_undirected FROM pdb_test_w586_rv;
RESET client_min_messages;
\connect - pdb_test_w586_rv
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: components' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT pdb_component_count()::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: count' AS w586_connected_components, public.w586_run($q$SELECT pdb_component_count()::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: sizes' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: communities' AS w586_label_propagation, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: exact' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: sampled' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: top 2' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: scores' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: top 2' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: counts' AS w586_node_triangle_count, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: coefficients' AS w586_clustering_coefficient, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: average' AS w586_global_clustering_coefficient, public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: 2-core' AS w586_k_core, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: all' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: listed' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
\connect - :w586_owner
SET client_min_messages = warning;
DROP OWNED BY pdb_test_w586_rv;
DROP ROLE pdb_test_w586_rv;
RESET client_min_messages;
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w586_rv;
CREATE ROLE pdb_test_w586_rv LOGIN;
ALTER ROLE pdb_test_w586_rv SET plexaridb.tenant_id = 't1';
SELECT pdb_grant_tenant_access('pdb_test_w586_rv') IS NOT NULL AS w586_rv_granted;
REVOKE SELECT ON pdb_edges_topology FROM pdb_test_w586_rv;
RESET client_min_messages;
\connect - pdb_test_w586_rv
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: components' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT pdb_component_count()::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: count' AS w586_connected_components, public.w586_run($q$SELECT pdb_component_count()::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: sizes' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: communities' AS w586_label_propagation, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: exact' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: sampled' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: top 2' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: scores' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: top 2' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: counts' AS w586_node_triangle_count, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: coefficients' AS w586_clustering_coefficient, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: average' AS w586_global_clustering_coefficient, public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: 2-core' AS w586_k_core, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: all' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: listed' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
\connect - :w586_owner
SET client_min_messages = warning;
DROP OWNED BY pdb_test_w586_rv;
DROP ROLE pdb_test_w586_rv;
RESET client_min_messages;
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w586_rv;
CREATE ROLE pdb_test_w586_rv LOGIN;
ALTER ROLE pdb_test_w586_rv SET plexaridb.tenant_id = 't1';
SELECT pdb_grant_tenant_access('pdb_test_w586_rv') IS NOT NULL AS w586_rv_granted;
REVOKE SELECT ON pdb_edge_payload FROM pdb_test_w586_rv;
RESET client_min_messages;
\connect - pdb_test_w586_rv
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: components' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT pdb_component_count()::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: count' AS w586_connected_components, public.w586_run($q$SELECT pdb_component_count()::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: sizes' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: communities' AS w586_label_propagation, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: exact' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: sampled' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: top 2' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: scores' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: top 2' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: counts' AS w586_node_triangle_count, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: coefficients' AS w586_clustering_coefficient, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: average' AS w586_global_clustering_coefficient, public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: 2-core' AS w586_k_core, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: all' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: listed' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
\connect - :w586_owner
SET client_min_messages = warning;
DROP OWNED BY pdb_test_w586_rv;
DROP ROLE pdb_test_w586_rv;
RESET client_min_messages;
-- the label and edge-type scopes, under the label policies alone
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS w586_rls_off;
SELECT pdb_enable_rls(enforce_tenant := false) IS NOT NULL AS w586_labels_on;
SELECT public.test_store_build() IS NOT NULL AS w586_rebuilt;
RESET client_min_messages;
\connect - pdb_test_w586_l
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: components' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT pdb_component_count()::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: count' AS w586_connected_components, public.w586_run($q$SELECT pdb_component_count()::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: sizes' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: communities' AS w586_label_propagation, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: exact' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: sampled' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: top 2' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: scores' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: top 2' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: counts' AS w586_node_triangle_count, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: coefficients' AS w586_clustering_coefficient, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: average' AS w586_global_clustering_coefficient, public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: 2-core' AS w586_k_core, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: all' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: listed' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
\connect - pdb_test_w586_e
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: components' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT pdb_component_count()::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: count' AS w586_connected_components, public.w586_run($q$SELECT pdb_component_count()::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: sizes' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: communities' AS w586_label_propagation, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: exact' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: sampled' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: top 2' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: scores' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: top 2' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: counts' AS w586_node_triangle_count, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: coefficients' AS w586_clustering_coefficient, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: average' AS w586_global_clustering_coefficient, public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: 2-core' AS w586_k_core, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: all' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: listed' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
\connect - pdb_test_w586_all
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'every label: components' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || component_id, ' ' ORDER BY node_id), '-') FROM pdb_connected_components() WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT pdb_component_count()::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'every label: count' AS w586_connected_components, public.w586_run($q$SELECT pdb_component_count()::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_connected_components')::bigint - :c0 AS cd \gset
SELECT 'every label: sizes' AS w586_connected_components, public.w586_run($q$SELECT coalesce(string_agg(s::text, ' ' ORDER BY s::text), '-') FROM pdb_component_sizes() s$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_label_propagation')::bigint - :c0 AS cd \gset
SELECT 'every label: communities' AS w586_label_propagation, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || community_id, ' ' ORDER BY node_id), '-') FROM pdb_label_propagation_communities(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]::bigint[], 10, 7)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'every label: exact' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'every label: sampled' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_betweenness_centrality(0, 3) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_betweenness')::bigint - :c0 AS cd \gset
SELECT 'every label: top 2' AS w586_betweenness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_betweenness_centrality(2, 0)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'every label: scores' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id || ':' || round(centrality_score::numeric, 9), ' ' ORDER BY node_id), '-') FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_closeness')::bigint - :c0 AS cd \gset
SELECT 'every label: top 2' AS w586_closeness, public.w586_run($q$SELECT coalesce(string_agg(node_id::text, ' '), '-') FROM pdb_closeness_centrality(2)$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_node_triangle_count')::bigint - :c0 AS cd \gset
SELECT 'every label: counts' AS w586_node_triangle_count, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_triangle_count(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'every label: coefficients' AS w586_clustering_coefficient, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clustering_coefficient(true, 0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_global_clustering_coefficient')::bigint - :c0 AS cd \gset
SELECT 'every label: average' AS w586_global_clustering_coefficient, public.w586_run($q$SELECT round(pdb_global_clustering_coefficient(true)::numeric, 9)::text$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_k_core')::bigint - :c0 AS cd \gset
SELECT 'every label: 2-core' AS w586_k_core, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_k_core(2, NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'every label: all' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(NULL, 'both') t WHERE t.node_id BETWEEN 9586001 AND 9586099$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithm_core_numbers')::bigint - :c0 AS cd \gset
SELECT 'every label: listed' AS w586_core_numbers, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_numbers(ARRAY[9586001, 9586002, 9586003, 9586004, 9586011, 9586012, 9586099]::bigint[], 'both') t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, :'a_store' AS answer;
\connect - :w586_owner
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS w586_rls_off_again;
DELETE FROM pdb_edges WHERE edge_id BETWEEN 9586100 AND 9586199;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 9586001 AND 9586099;
DROP FUNCTION public.w586_run(text, boolean);
DROP FUNCTION public.w586_as_owner(text);
DROP OWNED BY pdb_test_w586_t, pdb_test_w586_l, pdb_test_w586_e, pdb_test_w586_all;
DROP ROLE pdb_test_w586_t, pdb_test_w586_l, pdb_test_w586_e, pdb_test_w586_all;
RESET client_min_messages;
-- Membership policies as people write them: an IN over a membership table,
-- NOT IN, a correlated EXISTS, and a tenant read through a function.  Each is answered from the store as a
-- set test computed once for the statement where the filter can prove it
-- the same as the policy (store_judged = t); each variant it cannot is left
-- to the SQL form (store_judged = f).  Every read agrees with the SQL form.
-- store_judged: for the hop, the filter was built; for the count, the count
-- was served from the store.
\connect - :rlsc_owner
SELECT current_user AS w581_owner \gset
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w581;
CREATE ROLE pdb_test_w581 LOGIN;
SELECT pdb_grant_tenant_access('pdb_test_w581') IS NOT NULL AS w581_granted;
CREATE SCHEMA w581;
GRANT USAGE ON SCHEMA w581 TO pdb_test_w581;
CREATE TABLE w581.memberships (tenant text, member name);
INSERT INTO w581.memberships VALUES ('t1', 'pdb_test_w581'), ('t3', 'pdb_test_w581'), ('t2', 'someone_else');
CREATE TABLE w581.with_null (tenant text);
INSERT INTO w581.with_null VALUES ('t2'), (NULL);
CREATE TABLE w581.many (tenant text);
INSERT INTO w581.many SELECT 'x' || g FROM generate_series(1, 20) g;
INSERT INTO w581.many VALUES ('t1'), (NULL), ('t3');
CREATE COLLATION w581.ci (provider = icu, locale = 'und-u-ks-level2', deterministic = false);
CREATE TABLE w581.ci_members (tenant text COLLATE w581.ci);
INSERT INTO w581.ci_members VALUES ('T1');
CREATE TABLE w581.numbered (n int);
CREATE TABLE w581.others (tenant text);
INSERT INTO w581.others VALUES ('t2');
CREATE DOMAIN w581.tenant_name AS text;
CREATE TABLE w581.domained (tenant w581.tenant_name);
INSERT INTO w581.domained VALUES ('t1');
CREATE TABLE w581.big (tenant text);
INSERT INTO w581.big SELECT 't1' FROM generate_series(1, 20000);
GRANT SELECT ON ALL TABLES IN SCHEMA w581 TO pdb_test_w581;
ALTER ROLE pdb_test_w581 SET w581.tenant = 't1';
CREATE FUNCTION w581.tenant_sql() RETURNS text LANGUAGE sql STABLE
    AS $f$ SELECT current_setting('w581.tenant', true) $f$;
CREATE FUNCTION w581.tenant_plpgsql() RETURNS text LANGUAGE plpgsql STABLE
    AS $f$ BEGIN RETURN current_setting('w581.tenant', true); END $f$;
CREATE FUNCTION w581.tenant_definer() RETURNS text LANGUAGE sql STABLE SECURITY DEFINER
    AS $f$ SELECT current_setting('w581.tenant', true) $f$;
CREATE FUNCTION w581.tenant_set() RETURNS text LANGUAGE sql STABLE SET search_path = pg_catalog
    AS $f$ SELECT current_setting('w581.tenant', true) $f$;
CREATE FUNCTION w581.tenant_immutable(t text) RETURNS text LANGUAGE sql IMMUTABLE
    AS $f$ SELECT t $f$;
CREATE FUNCTION w581.tenant_withheld() RETURNS text LANGUAGE sql STABLE
    AS $f$ SELECT current_setting('w581.tenant', true) $f$;
REVOKE EXECUTE ON FUNCTION w581.tenant_withheld() FROM PUBLIC;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9581001, 'W581P', ARRAY['W581P'], '{"k": 1, "tenant_id": "t1"}'),
    (9581002, 'W581P', ARRAY['W581P'], '{"k": 2, "tenant_id": "t1"}'),
    (9581003, 'W581P', ARRAY['W581P'], '{"k": 3, "tenant_id": "t2"}'),
    (9581004, 'W581P', ARRAY['W581P'], '{"k": 4, "tenant_id": "t3"}'),
    (9581005, 'W581P', ARRAY['W581P'], '{"k": 5}'),
    (9581006, 'W581P', ARRAY['W581P'], '{"k": 6, "tenant_id": "t2"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 9581100 + g, 9581001, 9581001 + g, 'W581K' FROM generate_series(1, 5) g;
SELECT pdb_enable_rls(enforce_tenant := false) IS NOT NULL AS w581_rls_on;
SELECT public.test_store_build() IS NOT NULL AS w581_built;
RESET client_min_messages;
-- IN over the role's memberships (served)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING ((properties ->> 'tenant_id') IN (SELECT tenant FROM w581.memberships WHERE member = current_user));
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_in, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_in, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- NOT IN, a NOT over the same set test (served)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING ((properties ->> 'tenant_id') NOT IN (SELECT tenant FROM w581.memberships WHERE member <> current_user));
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_not_in, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_not_in, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- NOT IN over a set holding a null: no node passes, as in SQL (served)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING ((properties ->> 'tenant_id') NOT IN (SELECT tenant FROM w581.with_null));
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_not_in_null, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_not_in_null, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- IN over a set past nine elements, nulls among them: the hashed test (served)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING ((properties ->> 'tenant_id') IN (SELECT tenant FROM w581.many));
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_in_many, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_in_many, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- IN under a nondeterministic collation: T1 matches t1 (served)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING ((properties ->> 'tenant_id') IN (SELECT tenant FROM w581.ci_members));
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_in_ci, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_in_ci, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- a correlated EXISTS (served)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING (EXISTS (SELECT 1 FROM w581.memberships m WHERE m.tenant = pdb_nodes.properties ->> 'tenant_id' AND m.member = current_user));
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_exists, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_exists, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- the node on the operator's left: its commutator (served)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING (EXISTS (SELECT 1 FROM w581.memberships m WHERE pdb_nodes.properties ->> 'tenant_id' = m.tenant AND m.member = current_user));
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_exists_flipped, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_exists_flipped, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- an EXISTS under OR (served)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING (node_id = 9581005 OR EXISTS (SELECT 1 FROM w581.memberships m WHERE m.tenant = pdb_nodes.properties ->> 'tenant_id' AND m.member = current_user));
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_exists_or, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_exists_or, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- an EXISTS under AND (served)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING (node_id <> 9581002 AND (EXISTS (SELECT 1 FROM w581.memberships m WHERE m.tenant = pdb_nodes.properties ->> 'tenant_id' AND m.member = current_user)));
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_exists_and, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_exists_and, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- a tenant read through a STABLE SQL function, inlined as the planner inlines it (served)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING ((properties ->> 'tenant_id') = w581.tenant_sql());
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_fn_sql, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_fn_sql, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- an EXISTS or IN under NOT (left to SQL)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING (NOT EXISTS (SELECT 1 FROM w581.memberships m WHERE m.tenant = pdb_nodes.properties ->> 'tenant_id' AND m.member = current_user));
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_not_exists, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_not_exists, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- an EXISTS or IN under a boolean test (left to SQL)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING ((EXISTS (SELECT 1 FROM w581.memberships m WHERE m.tenant = pdb_nodes.properties ->> 'tenant_id' AND m.member = current_user)) IS NOT FALSE);
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_exists_is_not_false, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_exists_is_not_false, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- an EXISTS or IN one of two under IS NULL (left to SQL)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING ((EXISTS (SELECT 1 FROM w581.memberships m WHERE m.tenant = pdb_nodes.properties ->> 'tenant_id' AND m.member = current_user)) IS NULL OR EXISTS (SELECT 1 FROM w581.memberships m WHERE m.tenant = pdb_nodes.properties ->> 'tenant_id' AND m.member = current_user));
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_exists_is_null, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_exists_is_null, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- an EXISTS or IN under a comparison (left to SQL)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING ((EXISTS (SELECT 1 FROM w581.memberships m WHERE m.tenant = pdb_nodes.properties ->> 'tenant_id' AND m.member = current_user)) = true);
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_exists_eq_true, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_exists_eq_true, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- an EXISTS or IN under CASE (left to SQL)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING (CASE WHEN node_id > 0 THEN EXISTS (SELECT 1 FROM w581.memberships m WHERE m.tenant = pdb_nodes.properties ->> 'tenant_id' AND m.member = current_user) ELSE false END);
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_exists_case, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_exists_case, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- an EXISTS or IN with LIMIT (left to SQL)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING (EXISTS (SELECT 1 FROM w581.memberships m WHERE m.tenant = pdb_nodes.properties ->> 'tenant_id' AND m.member = current_user LIMIT 1));
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_exists_limit, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_exists_limit, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- an EXISTS or IN with an aggregate (left to SQL)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING (EXISTS (SELECT count(*) FROM w581.memberships m WHERE m.tenant = pdb_nodes.properties ->> 'tenant_id'));
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_exists_count, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_exists_count, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- an EXISTS or IN reading the node twice (left to SQL)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING (EXISTS (SELECT 1 FROM w581.memberships m WHERE m.tenant = pdb_nodes.properties ->> 'tenant_id' AND m.member::text <> pdb_nodes.node_type));
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_exists_two_refs, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_exists_two_refs, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- an EXISTS or IN the node's side a cast that can raise (left to SQL)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING (EXISTS (SELECT 1 FROM w581.numbered m WHERE m.n = (pdb_nodes.properties ->> 'k')::int));
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_exists_cast, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_exists_cast, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- IN, the left a cast that can raise (left to SQL)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING ((properties ->> 'k')::int IN (SELECT n FROM w581.numbered));
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_in_cast, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_in_cast, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- a row comparison (left to SQL)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING ((properties ->> 'tenant_id', node_type) IN (SELECT tenant, 'W581P' FROM w581.memberships));
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_in_row, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_in_row, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- an ALL sub-select (left to SQL)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING ((properties ->> 'tenant_id') <> ALL (SELECT tenant FROM w581.others));
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_all, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- a set of a domain type (left to SQL)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING ((properties ->> 'tenant_id') IN (SELECT tenant FROM w581.domained));
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_in_domain, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_in_domain, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- a set past work_mem (left to SQL)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING ((properties ->> 'tenant_id') IN (SELECT tenant FROM w581.big));
\connect - pdb_test_w581
SET work_mem = '64kB';
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_in_big, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_in_big, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- a tenant function in PL/pgSQL, which never inlines (left to SQL)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING ((properties ->> 'tenant_id') = w581.tenant_plpgsql());
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_fn_plpgsql, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_fn_plpgsql, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- a tenant function that is SECURITY DEFINER (left to SQL)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING ((properties ->> 'tenant_id') = w581.tenant_definer());
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_fn_definer, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_fn_definer, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- a tenant function with a SET clause (left to SQL)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING ((properties ->> 'tenant_id') = w581.tenant_set());
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_fn_set, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_fn_set, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- an IMMUTABLE function over a constant, which folding would run (left to SQL)
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING ((properties ->> 'tenant_id') = w581.tenant_immutable('t1'));
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'hop' AS w581_fn_immutable, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'count' AS w581_fn_immutable, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) RETURN count(n)$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
-- The plan of a policy's sub-select is kept across statements in one
-- session, its value never: each statement runs it under its own snapshot,
-- as the current role.  One session, the role reached by SET ROLE as a
-- pooled connection reaches it, with changes made between the reads: a
-- membership row (the plan is reused, the answer moves), a revoke of the
-- membership table (the SQL form's privilege error, filter on as off), and
-- row security turned on for the membership table (planned again, applied).
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING ((properties ->> 'tenant_id') IN (SELECT tenant FROM w581.memberships WHERE member = current_user));
SET ROLE pdb_test_w581;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint AS k0 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'first' AS w581_kept, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT 'first' AS w581_kept, (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint > :k0 AS plan_reused;
RESET ROLE;
SET ROLE pdb_test_w581;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint AS k0 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'again' AS w581_kept, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT 'again' AS w581_kept, (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint > :k0 AS plan_reused;
RESET ROLE;
INSERT INTO w581.memberships VALUES ('t2', 'pdb_test_w581');
SET ROLE pdb_test_w581;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint AS k0 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'a membership added' AS w581_kept, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT 'a membership added' AS w581_kept, (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint > :k0 AS plan_reused;
RESET ROLE;
REVOKE SELECT ON w581.memberships FROM pdb_test_w581;
SET ROLE pdb_test_w581;
\set VERBOSITY terse
SELECT count(*) FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$);
SET plexaridb.store_row_filter = off;
SELECT count(*) FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$);
RESET plexaridb.store_row_filter;
\set VERBOSITY default
RESET ROLE;
GRANT SELECT ON w581.memberships TO pdb_test_w581;
SET ROLE pdb_test_w581;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint AS k0 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'granted again' AS w581_kept, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT 'granted again' AS w581_kept, (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint > :k0 AS plan_reused;
RESET ROLE;
ALTER TABLE w581.memberships ENABLE ROW LEVEL SECURITY;
CREATE POLICY w581_mine ON w581.memberships FOR SELECT USING (tenant <> 't2');
SET ROLE pdb_test_w581;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint AS k0 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'membership table under row security' AS w581_kept, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT 'membership table under row security' AS w581_kept, (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint > :k0 AS plan_reused;
RESET ROLE;
ALTER POLICY w581_mine ON w581.memberships USING (tenant <> 't1');
SET ROLE pdb_test_w581;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint AS k0 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'its policy altered' AS w581_kept, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT 'its policy altered' AS w581_kept, (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint > :k0 AS plan_reused;
RESET ROLE;
ALTER TABLE w581.memberships FORCE ROW LEVEL SECURITY;
SET ROLE pdb_test_w581;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint AS k0 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'row security forced' AS w581_kept, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT 'row security forced' AS w581_kept, (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint > :k0 AS plan_reused;
RESET ROLE;
ALTER TABLE w581.memberships NO FORCE ROW LEVEL SECURITY;
ALTER ROLE pdb_test_w581 BYPASSRLS;
SET ROLE pdb_test_w581;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint AS k0 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'the role bypasses row security' AS w581_kept, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT 'the role bypasses row security' AS w581_kept, (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint > :k0 AS plan_reused;
RESET ROLE;
ALTER ROLE pdb_test_w581 NOBYPASSRLS;
SET ROLE pdb_test_w581;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint AS k0 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'the role under row security again' AS w581_kept, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT 'the role under row security again' AS w581_kept, (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint > :k0 AS plan_reused;
RESET ROLE;
ALTER TABLE w581.memberships DISABLE ROW LEVEL SECURITY;
DROP POLICY w581_mine ON w581.memberships;
DELETE FROM w581.memberships WHERE tenant = 't2' AND member = 'pdb_test_w581';
-- a table of the same name in a schema earlier on the search path: the
-- policy names its table, so neither form reads the other one
CREATE SCHEMA w581b;
CREATE TABLE w581b.memberships (tenant text, member name);
INSERT INTO w581b.memberships VALUES ('t2', 'pdb_test_w581');
GRANT USAGE ON SCHEMA w581b TO pdb_test_w581;
GRANT SELECT ON w581b.memberships TO pdb_test_w581;
SELECT set_config('search_path', 'w581b, ' || current_setting('search_path'), false) IS NOT NULL AS w581_shadowed;
SET ROLE pdb_test_w581;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint AS k0 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'a same-named table earlier on the search path' AS w581_kept, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT 'a same-named table earlier on the search path' AS w581_kept, (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint > :k0 AS plan_reused;
RESET ROLE;
RESET search_path;
DROP SCHEMA w581b CASCADE;
-- the membership table dropped and created again, its rows changed
DROP POLICY w581_p ON pdb_nodes;
DROP TABLE w581.memberships;
CREATE TABLE w581.memberships (tenant text, member name);
INSERT INTO w581.memberships VALUES ('t3', 'pdb_test_w581');
GRANT SELECT ON w581.memberships TO pdb_test_w581;
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING ((properties ->> 'tenant_id') IN (SELECT tenant FROM w581.memberships WHERE member = current_user));
SET ROLE pdb_test_w581;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint AS k0 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'the table created again' AS w581_kept, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT 'the table created again' AS w581_kept, (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint > :k0 AS plan_reused;
RESET ROLE;
-- the sub-select read through a view, then the view replaced
DROP POLICY w581_p ON pdb_nodes;
CREATE VIEW w581.my_tenants AS SELECT tenant FROM w581.memberships WHERE member = current_user;
GRANT SELECT ON w581.my_tenants TO pdb_test_w581;
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING ((properties ->> 'tenant_id') IN (SELECT tenant FROM w581.my_tenants));
SET ROLE pdb_test_w581;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint AS k0 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'through a view' AS w581_kept, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT 'through a view' AS w581_kept, (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint > :k0 AS plan_reused;
RESET ROLE;
INSERT INTO w581.memberships VALUES ('t1', 'someone_else');
CREATE OR REPLACE VIEW w581.my_tenants AS SELECT tenant FROM w581.memberships WHERE member = current_user OR tenant = 't1';
SET ROLE pdb_test_w581;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint AS k0 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'the view replaced' AS w581_kept, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT 'the view replaced' AS w581_kept, (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint > :k0 AS plan_reused;
RESET ROLE;
-- a tenant function, then the function replaced; SET ROLE does not apply
-- the role's own settings, so the session sets the one it reads
DROP POLICY w581_p ON pdb_nodes;
DROP VIEW w581.my_tenants;
SET w581.tenant = 't1';
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING ((properties ->> 'tenant_id') = w581.tenant_sql());
SET ROLE pdb_test_w581;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint AS k0 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'a tenant function' AS w581_kept, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT 'a tenant function' AS w581_kept, (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint > :k0 AS plan_reused;
RESET ROLE;
CREATE OR REPLACE FUNCTION w581.tenant_sql() RETURNS text LANGUAGE sql STABLE
    AS $f$ SELECT 't3' $f$;
SET ROLE pdb_test_w581;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint AS k0 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS j0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :j0 AS jd \gset
SET plexaridb.store_row_filter = off;
SELECT 'the function replaced' AS w581_kept, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :jd > 0 AS store_judged, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT 'the function replaced' AS w581_kept, (pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint > :k0 AS plan_reused;
RESET ROLE;
CREATE OR REPLACE FUNCTION w581.tenant_sql() RETURNS text LANGUAGE sql STABLE
    AS $f$ SELECT current_setting('w581.tenant', true) $f$;
RESET w581.tenant;
DROP POLICY w581_p ON pdb_nodes;
DELETE FROM w581.memberships;
INSERT INTO w581.memberships VALUES ('t1', 'pdb_test_w581'), ('t3', 'pdb_test_w581'), ('t2', 'someone_else');
-- more roles than the kept plans' cap, each read in turn in one session
-- and again after: each answer agrees with the SQL form's, as the plans
-- are evicted and planned again
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO PUBLIC USING ((properties ->> 'tenant_id') IN (SELECT tenant FROM w581.memberships WHERE member = current_user));
SET client_min_messages = warning;
DO $d$
BEGIN
    FOR i IN 1..40 LOOP
        EXECUTE format('DROP ROLE IF EXISTS pdb_test_w581_r%s', i);
        EXECUTE format('CREATE ROLE pdb_test_w581_r%s', i);
        PERFORM pdb_grant_tenant_access(format('pdb_test_w581_r%s', i));
        EXECUTE format('GRANT USAGE ON SCHEMA w581 TO pdb_test_w581_r%s', i);
        EXECUTE format('GRANT SELECT ON w581.memberships TO pdb_test_w581_r%s', i);
        INSERT INTO w581.memberships VALUES ('t' || (1 + i % 3), format('pdb_test_w581_r%s', i));
    END LOOP;
END $d$;
RESET client_min_messages;
CREATE FUNCTION w581.answers(r text, filter boolean) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE a text;
BEGIN
    PERFORM set_config('plexaridb.store_row_filter', CASE WHEN filter THEN 'on' ELSE 'off' END, true);
    EXECUTE format('SET LOCAL ROLE %I', r);
    SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') INTO a
      FROM (SELECT x::text FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$) x) s;
    RESET ROLE;
    RETURN a;
END $f$;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS b0 \gset
SELECT 'past the cap' AS w581_kept_cap,
       count(*) FILTER (WHERE w581.answers(r, true) = w581.answers(r, false)) AS roles_agree,
       count(DISTINCT w581.answers(r, true)) AS distinct_answers
  FROM (SELECT format('pdb_test_w581_r%s', 1 + (g - 1) % 40) AS r FROM generate_series(1, 80) g ORDER BY g) s;
SELECT 'past the cap' AS w581_kept_cap, (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :b0 >= 80 AS store_judged;
DROP POLICY w581_p ON pdb_nodes;
SET client_min_messages = warning;
DO $d$
BEGIN
    FOR i IN 1..40 LOOP
        EXECUTE format('DROP OWNED BY pdb_test_w581_r%s', i);
        EXECUTE format('DROP ROLE pdb_test_w581_r%s', i);
    END LOOP;
END $d$;
RESET client_min_messages;
DELETE FROM w581.memberships WHERE member::text LIKE 'pdb_test_w581_r%';
DROP FUNCTION w581.answers(text, boolean);
-- A node by id under the store filter is read and judged by the filter, as
-- every other node of a hop the store answers is, not through SQL:
-- anchors_read counts each such read before the row is read, so it moves
-- alike for a hidden node and an absent id.  A node of the role's tenant,
-- one of another tenant, an absent id, a label it does not carry, and a
-- node taken out of the default graph (in_default), each compared with the
-- SQL form.
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING ((properties ->> 'tenant_id') IN (SELECT tenant FROM w581.memberships WHERE member = current_user));
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_anchors')::bigint AS n0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) WHERE id(n) = 9581002 RETURN n$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_anchors')::bigint - :n0 AS nd \gset
SET plexaridb.store_row_filter = off;
SELECT 'own tenant' AS w581_anchor, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :nd AS anchors_read, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) WHERE id(n) = 9581002 RETURN n$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_anchors')::bigint AS n0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n) WHERE id(n) = 9581002 RETURN n$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_anchors')::bigint - :n0 AS nd \gset
SET plexaridb.store_row_filter = off;
SELECT 'no label asked' AS w581_anchor, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :nd AS anchors_read, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n) WHERE id(n) = 9581002 RETURN n$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_anchors')::bigint AS n0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (n:W581P) WHERE id(n) = 9581002 RETURN p$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_anchors')::bigint - :n0 AS nd \gset
SET plexaridb.store_row_filter = off;
SELECT 'a path' AS w581_anchor, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :nd AS anchors_read, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH p = (n:W581P) WHERE id(n) = 9581002 RETURN p$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_anchors')::bigint AS n0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) WHERE id(n) = 9581003 RETURN n$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_anchors')::bigint - :n0 AS nd \gset
SET plexaridb.store_row_filter = off;
SELECT 'another tenant' AS w581_anchor, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :nd AS anchors_read, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) WHERE id(n) = 9581003 RETURN n$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_anchors')::bigint AS n0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) WHERE id(n) = 9581099 RETURN n$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_anchors')::bigint - :n0 AS nd \gset
SET plexaridb.store_row_filter = off;
SELECT 'absent id' AS w581_anchor, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :nd AS anchors_read, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) WHERE id(n) = 9581099 RETURN n$q$) r) s;
RESET plexaridb.store_row_filter;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_anchors')::bigint AS n0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581Q) WHERE id(n) = 9581002 RETURN n$q$) r) s -- label-absent: node 9581002 exists without label W581Q, so the read answers nothing on either path
\gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_anchors')::bigint - :n0 AS nd \gset
SET plexaridb.store_row_filter = off;
SELECT 'another label' AS w581_anchor, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :nd AS anchors_read, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581Q) WHERE id(n) = 9581002 RETURN n$q$) r) s; -- label-absent: node 9581002 exists without label W581Q, so the read answers nothing on either path
RESET plexaridb.store_row_filter;
\connect - :w581_owner
-- a node leaving the default graph marks the catalog as no longer one
-- graph throughout, and the filter declines: the SQL form answers
UPDATE pdb_nodes SET in_default = false WHERE node_id = 9581004;
\connect - pdb_test_w581
SELECT (pdb_expand_cache_stats() ->> 'store_filter_anchors')::bigint AS n0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) WHERE id(n) = 9581004 RETURN n$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_anchors')::bigint - :n0 AS nd \gset
SET plexaridb.store_row_filter = off;
SELECT 'out of the default graph' AS w581_anchor, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :nd AS anchors_read, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n:W581P) WHERE id(n) = 9581004 RETURN n$q$) r) s;
RESET plexaridb.store_row_filter;
\connect - :w581_owner
UPDATE pdb_nodes SET in_default = true WHERE node_id = 9581004;
SET client_min_messages = warning;
SELECT public.test_store_build() IS NOT NULL AS w581_rebuilt;
RESET client_min_messages;
DROP POLICY w581_p ON pdb_nodes;
-- the owner under the engine's label scope with row_security off: no
-- policy applies to it, the filter reads no anchor, and the SQL form
-- answers (no "query would be affected by row-level security" error)
SET plexaridb.allowed_labels = 'W581P';
SET row_security = off;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_anchors')::bigint AS n0 \gset
SELECT coalesce(array_agg(x ORDER BY x)::text, '{}') AS a_store FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n) WHERE id(n) = 9581002 RETURN n$q$) r) s \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_anchors')::bigint - :n0 AS nd \gset
SET plexaridb.store_row_filter = off;
SELECT 'scope, row_security off' AS w581_owner_anchor, coalesce(array_agg(x ORDER BY x)::text, '{}') = :'a_store' AS store_agrees, :nd AS anchors_read, coalesce(array_agg(x ORDER BY x)::text, '{}') AS answer FROM (SELECT r::text AS x FROM pdb_cypher($q$MATCH (n) WHERE id(n) = 9581002 RETURN n$q$) r) s;
RESET plexaridb.store_row_filter;
RESET row_security;
RESET plexaridb.allowed_labels;
-- a function the role may not run, built-in or a tenant function: the
-- filter declines and the SQL form raises its privilege error, with the
-- filter on as off
\connect - :w581_owner
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING ((properties ->> 'tenant_id') = w581.tenant_withheld());
\connect - pdb_test_w581
\set VERBOSITY terse
SELECT count(*) FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$);
SET plexaridb.store_row_filter = off;
SELECT count(*) FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$);
RESET plexaridb.store_row_filter;
\set VERBOSITY default
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
REVOKE EXECUTE ON FUNCTION pg_catalog.lower(text) FROM PUBLIC;
CREATE POLICY w581_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO pdb_test_w581 USING (lower(properties ->> 'tenant_id') = 't1');
\connect - pdb_test_w581
\set VERBOSITY terse
SELECT count(*) FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$);
SET plexaridb.store_row_filter = off;
SELECT count(*) FROM pdb_cypher($q$MATCH (a)-[:W581K]->(b) WHERE id(a) = 9581001 RETURN id(b)$q$);
RESET plexaridb.store_row_filter;
\set VERBOSITY default
\connect - :w581_owner
DROP POLICY w581_p ON pdb_nodes;
GRANT EXECUTE ON FUNCTION pg_catalog.lower(text) TO PUBLIC;
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS w581_rls_off;
DELETE FROM pdb_edges WHERE edge_id BETWEEN 9581100 AND 9581199;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 9581001 AND 9581099;
DROP SCHEMA w581 CASCADE;
DROP OWNED BY pdb_test_w581;
DROP ROLE pdb_test_w581;
RESET client_min_messages;

-- A relationship delete beside a scoped read.  Deleting an edge that
-- carries properties stages a tombstone for them beside the topology
-- delete; the filtered gate overlays beside that tombstone and nothing
-- else: a property update, a tombstone with no delete by its own writer
-- and command, and a pending add of an edge id the base holds keep the
-- reads on their SQL form.  The unscoped native chain keeps its gate
-- (any pending property version of a base edge declines it).
-- w622_probe reads a statement under the tenant (or with no scope) and
-- again with every store tier off: store_agrees compares the two answers,
-- hop and chain say which tier served the first.  An earlier section
-- leaves the departure marker, which keeps every store tier off; the
-- re-derive clears it once no row is outside the default graph.
SELECT pdb_default_graph_rederive() AS w622_whole;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9622001, 'W622P', ARRAY['W622P'], '{"k": 1, "tenant_id": "t1"}'),
    (9622002, 'W622P', ARRAY['W622P'], '{"k": 2, "tenant_id": "t1"}'),
    (9622003, 'W622P', ARRAY['W622P'], '{"k": 3, "tenant_id": "t1"}'),
    (9622004, 'W622P', ARRAY['W622P'], '{"k": 4, "tenant_id": "t1"}'),
    (9622005, 'W622P', ARRAY['W622P'], '{"k": 5, "tenant_id": "t1"}'),
    (9622006, 'W622P', ARRAY['W622P'], '{"k": 6, "tenant_id": "t1"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9622101, 9622001, 9622002, 'W622K', '{"tenant_id": "t1", "w": 1}'),
    (9622102, 9622002, 9622003, 'W622K', '{"tenant_id": "t1", "w": 1}'),
    (9622103, 9622001, 9622004, 'W622K', '{"tenant_id": "t1", "w": 1}'),
    (9622104, 9622004, 9622005, 'W622K', '{"tenant_id": "t1", "w": 2}'),
    (9622105, 9622005, 9622006, 'W622K', '{"tenant_id": "t1", "w": 1}');
SELECT pdb_store_register_hot_edge_property('w', 'W622K');
SELECT public.test_store_build() IS NOT NULL AS w622_built;
CREATE FUNCTION public.w622_probe(p_q text, p_tenant text,
    OUT store_agrees boolean, OUT hop boolean, OUT chain boolean, OUT answer text)
LANGUAGE plpgsql AS $f$
DECLARE
    h0 bigint; c0 bigint; h1 bigint; c1 bigint; a_sql text;
    old_t text := current_setting('plexaridb.tenant_id');
BEGIN
    PERFORM set_config('plexaridb.tenant_id', coalesce(p_tenant, ''), true);
    SELECT gai_hits INTO h0 FROM pdb_graph_reader_stats();
    c0 := pdb_native_chain_hits();
    SELECT coalesce(string_agg(r::text, ' ' ORDER BY r::text), '') INTO answer FROM pdb_cypher(p_q) r;
    SELECT gai_hits INTO h1 FROM pdb_graph_reader_stats();
    c1 := pdb_native_chain_hits();
    PERFORM set_config('plexaridb.store_row_filter', 'off', true);
    PERFORM set_config('plexaridb.expand_gai', 'off', true);
    PERFORM set_config('plexaridb.exec_native_chain', 'off', true);
    PERFORM set_config('plexaridb.expand_csr_topology', 'off', true);
    SELECT coalesce(string_agg(r::text, ' ' ORDER BY r::text), '') INTO a_sql FROM pdb_cypher(p_q) r;
    PERFORM set_config('plexaridb.store_row_filter', 'on', true);
    PERFORM set_config('plexaridb.expand_gai', 'on', true);
    PERFORM set_config('plexaridb.exec_native_chain', 'on', true);
    PERFORM set_config('plexaridb.expand_csr_topology', 'on', true);
    PERFORM set_config('plexaridb.tenant_id', old_t, true);
    store_agrees := answer = a_sql;
    hop := h1 > h0;
    chain := c1 > c0;
END $f$;
\set w622_hop 'MATCH (a)-[:W622K]->(b) WHERE id(a) = 9622001 RETURN id(b) AS b'
\set w622_chain 'MATCH (a)-[:W622K]->(b)-[:W622K]->(c) WHERE id(a) = 9622001 RETURN id(c) AS c'
\set w622_hop2 'MATCH (a)-[:W622K]->(b) WHERE id(a) = 9622002 RETURN id(b) AS b'
\set w622_hot 'MATCH (a)-[r:W622K]->(b)-[:W622K]->(c) WHERE id(a) = 9622001 AND r.w = 1 RETURN id(b) AS b, id(c) AS c'
-- nothing pending: every read served
SELECT 'clean hop' AS w622, * FROM w622_probe(:'w622_hop', 't1');
SELECT 'clean chain' AS w622, * FROM w622_probe(:'w622_chain', 't1');
SELECT 'clean chain unscoped' AS w622, * FROM w622_probe(:'w622_chain', NULL);
SELECT 'clean hot' AS w622, * FROM w622_probe(:'w622_hot', 't1');
SELECT 'clean hot unscoped' AS w622, * FROM w622_probe(:'w622_hot', NULL);
-- a committed delete of a relationship with properties: the scoped hop and
-- chain serve; the unscoped chain declines as before
SELECT count(*) AS w622_deleted FROM pdb_cypher('MATCH ()-[r:W622K]->() WHERE id(r) = 9622103 DELETE r');
SELECT 'deleted hop' AS w622, * FROM w622_probe(:'w622_hop', 't1');
SELECT 'deleted chain' AS w622, * FROM w622_probe(:'w622_chain', 't1');
SELECT 'deleted hop unscoped' AS w622, * FROM w622_probe(:'w622_hop', NULL);
SELECT 'deleted chain unscoped' AS w622, * FROM w622_probe(:'w622_chain', NULL);
SELECT public.test_store_build() IS NOT NULL AS w622_rebuilt;
-- the deleting transaction reads its own delete
BEGIN;
SELECT count(*) AS w622_deleted FROM pdb_cypher('MATCH ()-[r:W622K]->() WHERE id(r) = 9622102 DELETE r');
SELECT 'own delete chain' AS w622, * FROM w622_probe(:'w622_chain', 't1');
ROLLBACK;
-- a delete rolled back to a savepoint leaves nothing pending
BEGIN;
SAVEPOINT w622_s;
SELECT count(*) AS w622_deleted FROM pdb_cypher('MATCH ()-[r:W622K]->() WHERE id(r) = 9622102 DELETE r');
ROLLBACK TO SAVEPOINT w622_s;
SELECT 'delete rolled back' AS w622, * FROM w622_probe(:'w622_chain', 't1');
ROLLBACK;
-- a delete, then the same id created again without properties: the add of
-- an id the base holds declines; rolled back, the delete alone serves (the
-- hop from the deleted relationship's other end: a shape that declined
-- once in a session may be skipped for that session, which is not what
-- this reads)
BEGIN;
SELECT count(*) AS w622_deleted FROM pdb_cypher('MATCH ()-[r:W622K]->() WHERE id(r) = 9622101 DELETE r');
SAVEPOINT w622_s;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9622101, 9622001, 9622002, 'W622K');
SELECT 're-created hot' AS w622, * FROM w622_probe(:'w622_hot', 't1');
ROLLBACK TO SAVEPOINT w622_s;
SELECT 're-create rolled back' AS w622, * FROM w622_probe(:'w622_hop2', 't1');
ROLLBACK;
-- the same, committed: the re-created edge has no w, and no reader takes
-- the deleted edge's base value for it
SELECT count(*) AS w622_deleted FROM pdb_cypher('MATCH ()-[r:W622K]->() WHERE id(r) = 9622101 DELETE r');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9622101, 9622001, 9622002, 'W622K');
SELECT 'reused id hot' AS w622, * FROM w622_probe(:'w622_hot', 't1');
SELECT 'reused id hot unscoped' AS w622, * FROM w622_probe(:'w622_hot', NULL);
SELECT public.test_store_build() IS NOT NULL AS w622_rebuilt;
-- a property update of a base relationship declines
SELECT count(*) AS w622_set FROM pdb_cypher('MATCH ()-[r:W622K]->() WHERE id(r) = 9622101 SET r.w = 1');
SELECT 'updated hot' AS w622, * FROM w622_probe(:'w622_hot', 't1');
SELECT public.test_store_build() IS NOT NULL AS w622_rebuilt;
-- a payload-only delete, then the topology delete in a later command:
-- each command between declines (their command ids differ); committed,
-- one writer's tombstone and delete serve
BEGIN;
DELETE FROM pdb_edge_payload WHERE edge_id = 9622104;
SELECT 'payload deleted' AS w622, * FROM w622_probe(:'w622_hop', 't1');
SELECT count(*) AS w622_deleted FROM pdb_cypher('MATCH ()-[r:W622K]->() WHERE id(r) = 9622104 DELETE r');
SELECT 'then topology deleted' AS w622, * FROM w622_probe(:'w622_chain', 't1');
COMMIT;
SELECT 'both committed' AS w622, * FROM w622_probe(:'w622_chain', 't1');
SELECT public.test_store_build() IS NOT NULL AS w622_rebuilt;
-- the payload delete and the topology delete in two transactions: the
-- tombstone has no delete by its writer
DELETE FROM pdb_edge_payload WHERE edge_id = 9622105;
SELECT 'payload deleted, committed' AS w622, * FROM w622_probe(:'w622_hop', 't1');
SELECT count(*) AS w622_deleted FROM pdb_cypher('MATCH ()-[r:W622K]->() WHERE id(r) = 9622105 DELETE r');
SELECT 'topology deleted later' AS w622, * FROM w622_probe(:'w622_hop', 't1');
DROP FUNCTION public.w622_probe(text, text);
DELETE FROM pdb_edges WHERE edge_type = 'W622K';
DELETE FROM pdb_nodes WHERE node_type = 'W622P';

-- ============================================================================
-- What the planner expects the generated policies to pass.  Each test of
-- whether a scope setting is unset is pdb_scope_unset(current_setting(..)),
-- whose support function tells the planner the share of rows it passes:
-- all of them when the setting is unset, none when it is set.  An IS NULL
-- test on a setting takes PostgreSQL's 0.5% default instead, so a scan
-- under two such tests is planned at a few rows when every row passes,
-- and a hop is joined from its far end.
-- ============================================================================
SELECT pdb_scope_unset(NULL) AS w653_null, pdb_scope_unset('') AS w653_empty,
       pdb_scope_unset(' ') AS w653_space, pdb_scope_unset('a') AS w653_value,
       pdb_scope_unset(',') AS w653_comma;
SET client_min_messages TO warning;
SELECT pdb_disable_rls() IS NOT NULL AS w653_rls_off;
SELECT pdb_enable_rls() IS NOT NULL AS w653_rls_on;
RESET client_min_messages;
-- no generated policy tests a setting with IS NULL or = ''
SELECT count(*) FILTER (WHERE coalesce(qual, '') || coalesce(with_check, '')
                        ~ 'current_setting\(''plexaridb\.[a-z_]+''::text, true\)\)? (IS|=|<>)')
         AS w653_unestimable_tests,
       count(*) FILTER (WHERE coalesce(qual, '') || coalesce(with_check, '') LIKE '%pdb_scope_unset(%') > 0
         AS w653_policies_use_unset
FROM pg_policies WHERE schemaname = 'plexaridb';
SET client_min_messages TO warning;
DROP ROLE IF EXISTS pdb_test_w653;
RESET client_min_messages;
CREATE ROLE pdb_test_w653;
SELECT pdb_grant_tenant_access('pdb_test_w653') IS NOT NULL AS w653_granted;
-- 40 nodes, tenants a and b alternating, and a chain of relationships
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9653000 + g, 'W653P', ARRAY['W653P'],
       jsonb_build_object('k', g, 'tenant_id', CASE WHEN g % 2 = 0 THEN 'a' ELSE 'b' END)
FROM generate_series(1, 40) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 9653100 + g, 9653000 + g, 9653000 + g + 2, 'W653K' FROM generate_series(1, 38) g;
ANALYZE pdb_nodes;
-- The planner's row estimate for a query, from EXPLAIN as the caller.
CREATE FUNCTION public.w653_est(q text) RETURNS float8 LANGUAGE plpgsql AS $$
DECLARE j json;
BEGIN
  EXECUTE 'EXPLAIN (FORMAT JSON) ' || q INTO j;
  RETURN (j -> 0 -> 'Plan' ->> 'Plan Rows')::float8;
END $$;
CREATE FUNCTION public.w653_plan(q text) RETURNS SETOF text
LANGUAGE plpgsql AS $$
BEGIN
  RETURN QUERY EXECUTE 'EXPLAIN (VERBOSE, COSTS OFF) ' || q;
END $$;
-- The superuser's estimate, which no policy reduces, is the table's.
SELECT public.w653_est('SELECT 1 FROM plexaridb.pdb_nodes') AS w653_rows \gset
-- The function's own estimate: unset passes every row, set none, and its
-- negation, the default-deny form's test, the reverse.  Each is ORed with a
-- test no row passes, as in a policy: a condition that reads no column is
-- run once as a gate, and never estimated.  Without the support function
-- the planner takes a third of the rows for the call in each case.
SELECT public.w653_est('SELECT 1 FROM plexaridb.pdb_nodes WHERE plexaridb.pdb_scope_unset(NULL) OR node_id < 0') = :w653_rows
         AS w653_unset_passes_all,
       public.w653_est('SELECT 1 FROM plexaridb.pdb_nodes WHERE plexaridb.pdb_scope_unset(''a'') OR node_id < 0')
         = public.w653_est('SELECT 1 FROM plexaridb.pdb_nodes WHERE node_id < 0')
         AS w653_set_passes_none,
       public.w653_est('SELECT 1 FROM plexaridb.pdb_nodes WHERE NOT plexaridb.pdb_scope_unset(''a'') OR node_id < 0') = :w653_rows
         AS w653_set_negated_passes_all;
-- Under the policies, with nothing set, the role's estimate is the table's:
-- each unset test passes every row.
SET ROLE pdb_test_w653;
SELECT public.w653_est('SELECT 1 FROM plexaridb.pdb_nodes') = :w653_rows
       AS w653_unset_estimate_is_the_table;
RESET ROLE;
-- The rows are the policies' as before: the role, unset, reads what the
-- superuser reads; with a tenant, that tenant's half.  The shapes are the
-- ones the estimate turned around: a start node chosen by a property.
SELECT * FROM pdb_cypher('MATCH (a:W653P)-[:W653K]->(b:W653P) WHERE a.k = 4 RETURN b.k AS w653_superuser_hop');
SELECT * FROM pdb_cypher('MATCH (a:W653P)-[:W653K]->(b:W653P) WHERE a.k <= 10 RETURN count(b) AS w653_superuser_count');
SET ROLE pdb_test_w653;
SELECT * FROM pdb_cypher('MATCH (a:W653P)-[:W653K]->(b:W653P) WHERE a.k = 4 RETURN b.k AS w653_role_hop');
SELECT * FROM pdb_cypher('MATCH (a:W653P)-[:W653K]->(b:W653P) WHERE a.k <= 10 RETURN count(b) AS w653_role_count');
RESET ROLE;
SET plexaridb.tenant_id = 'a';
SET ROLE pdb_test_w653;
SELECT * FROM pdb_cypher('MATCH (a:W653P)-[:W653K]->(b:W653P) WHERE a.k <= 10 RETURN count(b) AS w653_tenant_count');
SELECT * FROM pdb_cypher('MATCH (a:W653P)-[:W653K]->(b:W653P) WHERE a.k = 3 RETURN count(b) AS w653_other_tenant_start');
RESET ROLE;
RESET plexaridb.tenant_id;
-- A plan kept across a SET answers with the setting it runs under, custom
-- or generic: the estimate it was made with changes its cost, not its rows.
SET ROLE pdb_test_w653;
PREPARE w653_kept AS SELECT count(*) FROM plexaridb.pdb_nodes WHERE node_type = 'W653P';
SET plan_cache_mode = force_generic_plan;
EXECUTE w653_kept;
RESET ROLE;
SET plexaridb.tenant_id = 'a';
SET ROLE pdb_test_w653;
EXECUTE w653_kept;
SET plan_cache_mode = force_custom_plan;
EXECUTE w653_kept;
RESET plan_cache_mode;
DEALLOCATE w653_kept;
RESET ROLE;
RESET plexaridb.tenant_id;
-- A list with an empty entry still raises, for labels and for relationship
-- types alike; it never reads as unset.
SET plexaridb.allowed_labels = 'W653P,';
SET ROLE pdb_test_w653;
SELECT count(*) FROM plexaridb.pdb_nodes WHERE node_type = 'W653P';
RESET ROLE;
RESET plexaridb.allowed_labels;
SET plexaridb.allowed_edge_types = 'W653K,';
SET ROLE pdb_test_w653;
SELECT count(*) FROM plexaridb.pdb_edges WHERE edge_type = 'W653K';
RESET ROLE;
RESET plexaridb.allowed_edge_types;
-- The store's filter runs pdb_scope_unset where a generated rule calls it,
-- and nowhere else: a policy of the user's that calls it inside a
-- sub-select is not evaluated by the filter, the read declines to SQL, and
-- the rows are the same.
SELECT public.test_store_build() IS NOT NULL AS w653_store_built;
SET ROLE pdb_test_w653;
SELECT * FROM pdb_cypher('MATCH (a:W653P) WHERE id(a) = 9653004 MATCH (a)-[:W653K]->(b) RETURN b.k AS w653_before');
RESET ROLE;
BEGIN;
CREATE POLICY w653_sub ON pdb_nodes AS RESTRICTIVE FOR SELECT
  USING ((SELECT plexaridb.pdb_scope_unset(current_setting('plexaridb.tenant_id', true))) OR node_id > 0);
SET LOCAL ROLE pdb_test_w653;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS w653_b0,
       (pdb_expand_cache_stats() ->> 'store_filter_declines')::bigint AS w653_d0 \gset
SELECT * FROM pdb_cypher('MATCH (a:W653P) WHERE id(a) = 9653004 MATCH (a)-[:W653K]->(b) RETURN b.k AS w653_with_sub');
SELECT (pdb_expand_cache_stats() ->> 'store_filter_declines')::bigint > :w653_d0 AS w653_sub_declined,
       (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint = :w653_b0 AS w653_sub_not_built;
ROLLBACK;
-- User isolation's policies make the same test on plexaridb.current_user_id.
-- A user sees the nodes it created, the unowned ones and the shared ones;
-- with no user set, or an empty one, every node.  Four nodes: alice's,
-- bob's, an unowned one and one of bob's marked shared.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (9653201, 'W653U', ARRAY['W653U'], '{"creator_id": "alice"}'),
  (9653202, 'W653U', ARRAY['W653U'], '{"creator_id": "bob"}'),
  (9653203, 'W653U', ARRAY['W653U'], '{}'),
  (9653204, 'W653U', ARRAY['W653U'], '{"creator_id": "bob", "shared": "true"}');
SET client_min_messages TO warning;
SELECT pdb_enable_user_isolation() IS NOT NULL AS w653_user_isolation_on;
RESET client_min_messages;
SELECT count(*) FILTER (WHERE coalesce(qual, '') || coalesce(with_check, '')
                        ~ 'current_setting\(''plexaridb\.[a-z_]+''::text, true\)\)? (IS|=|<>)')
         AS w653_unestimable_tests_with_users
FROM pg_policies WHERE schemaname = 'plexaridb';
SET ROLE pdb_test_w653;
SELECT count(*) AS w653_users_unset FROM plexaridb.pdb_nodes WHERE node_type = 'W653U';
RESET ROLE;
SET plexaridb.current_user_id = '';
SET ROLE pdb_test_w653;
SELECT count(*) AS w653_users_empty FROM plexaridb.pdb_nodes WHERE node_type = 'W653U';
RESET ROLE;
SET plexaridb.current_user_id = 'alice';
SET ROLE pdb_test_w653;
SELECT array_agg(node_id - 9653200 ORDER BY node_id) AS w653_alice_sees
FROM plexaridb.pdb_nodes WHERE node_type = 'W653U';
RESET ROLE;
RESET plexaridb.current_user_id;
SET client_min_messages TO warning;
SELECT pdb_disable_user_isolation() IS NOT NULL AS w653_user_isolation_off;
RESET client_min_messages;
DELETE FROM pdb_nodes WHERE node_type = 'W653U';

-- The tenant comparison's estimate.  The key rewrite turns the policy's
-- properties -> 'tenant_id' = <tenant> into pdb_node_key_scan_eq, whose
-- support function estimates it as the comparison written; with the
-- rewrite off the planner estimates the comparison itself.  The two must
-- agree.  Under row security PostgreSQL uses only the number of distinct
-- tenants, so the estimate is the rows with a tenant divided among them,
-- and a 90/5/5 split is estimated alike for each tenant.
SELECT stxname AS w653_tenant_statistics,
       pg_get_statisticsobjdef_expressions(oid) AS w653_on
FROM pg_statistic_ext WHERE stxname = 'pdb_nodes_tenant_key';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9653300 + g, 'W653T', ARRAY['W653T'],
       jsonb_strip_nulls(jsonb_build_object(
           'tenant_id', CASE WHEN g <= 90 THEN 'ta' WHEN g <= 95 THEN 'tb' ELSE 'tc' END,
           'n', CASE WHEN g = 1 THEN '1'::jsonb WHEN g = 2 THEN '1.0'::jsonb
                     WHEN g = 3 THEN '2'::jsonb END))
FROM generate_series(1, 100) g;
-- ANALYZE samples the store's built base: build it first.
SELECT public.test_store_build() IS NOT NULL AS w653_store_built;
ANALYZE plexaridb.pdb_nodes;
SELECT public.w653_est('SELECT 1 FROM plexaridb.pdb_nodes') AS w653_table_est \gset
SET plexaridb.tenant_id = 'ta';
SET ROLE pdb_test_w653;
SELECT public.w653_est('SELECT 1 FROM plexaridb.pdb_nodes') AS w653_est_on \gset
SELECT count(*) AS w653_ta_rows FROM plexaridb.pdb_nodes WHERE node_type = 'W653T';
RESET ROLE;
SET plexaridb.node_key_rewrite = off;
SET ROLE pdb_test_w653;
SELECT public.w653_est('SELECT 1 FROM plexaridb.pdb_nodes') AS w653_est_off \gset
SELECT count(*) AS w653_ta_rows_unrewritten FROM plexaridb.pdb_nodes WHERE node_type = 'W653T';
RESET ROLE;
RESET plexaridb.node_key_rewrite;
-- PostgreSQL's figure for a table under row security: the table's rows
-- as the planner counts them, the share with a tenant, divided among the
-- distinct tenants.
SELECT round(:w653_table_est * (1 - e.null_frac) /
             CASE WHEN e.n_distinct < 0 THEN -e.n_distinct * :w653_table_est
                  ELSE e.n_distinct END) AS w653_est_share,
       e.n_distinct > 2 AS w653_fixture_in_statistics
FROM pg_stats_ext_exprs e
WHERE e.statistics_name = 'pdb_nodes_tenant_key' \gset
SELECT :'w653_fixture_in_statistics'::boolean AS w653_fixture_in_statistics;
SELECT :w653_est_on = :w653_est_off AS w653_estimate_as_written,
       abs(:w653_est_on - :w653_est_share) <= 1 AS w653_estimate_is_the_share;
-- The plan holds the policy's comparison as one call, and the role reads
-- nothing of the statistics.
SET ROLE pdb_test_w653;
SELECT position('pdb_node_key_scan_eq' IN string_agg(p, ' ')) > 0 AS w653_policy_call
FROM public.w653_plan('SELECT 1 FROM plexaridb.pdb_nodes') AS t(p);
SELECT count(*) AS w653_role_reads_tenant_statistics
FROM pg_stats_ext_exprs WHERE statistics_name = 'pdb_nodes_tenant_key';
RESET ROLE;
-- The user's own comparison keeps the read compared with a constant, the
-- form the fast paths match.
SET ROLE pdb_test_w653;
SELECT string_agg(p, ' ') ~ 'pdb_node_key_scan\(pdb_nodes\.node_id, ''n''::text, ''planner''::pdb_scan_token\) = ''1''::jsonb'
       AND position('pdb_node_key_scan_eq(pdb_nodes.node_id, ''n''' IN string_agg(p, ' ')) = 0
       AS w653_user_qual_kept
FROM public.w653_plan('SELECT 1 FROM plexaridb.pdb_nodes WHERE properties -> ''n'' = ''1''::jsonb') AS t(p);
RESET ROLE;
SET plexaridb.tenant_id = 'tb';
SET ROLE pdb_test_w653;
SELECT count(*) AS w653_tb_rows FROM plexaridb.pdb_nodes WHERE node_type = 'W653T';
SELECT public.w653_est('SELECT 1 FROM plexaridb.pdb_nodes') = :w653_est_on
       AS w653_tb_estimate_as_ta;
RESET ROLE;
RESET plexaridb.tenant_id;
-- A call written in SQL has no token and answers NULL.
SELECT plexaridb.pdb_node_key_scan_eq(9653301, 'tenant_id', NULL, '"ta"') IS NULL
       AS w653_sql_call_is_null;
-- jsonb's own equality, through a policy of the same shape: 1 and 1.0 are
-- equal, 2 is not, and a node without the key fails the comparison.
BEGIN;
CREATE POLICY w653_n ON pdb_nodes AS RESTRICTIVE FOR SELECT
  USING (node_type <> 'W653T' OR properties -> 'n' = '1'::jsonb);
SET LOCAL plexaridb.tenant_id = 'ta';
SET LOCAL ROLE pdb_test_w653;
SELECT array_agg(node_id - 9653300 ORDER BY node_id) AS w653_n_equal
FROM plexaridb.pdb_nodes WHERE node_type = 'W653T';
SELECT position('pdb_node_key_scan_eq' IN string_agg(p, ' ')) > 0 AS w653_n_call
FROM public.w653_plan('SELECT 1 FROM plexaridb.pdb_nodes') AS t(p);
ROLLBACK;
-- The Cypher engine's tenant filter, pdb_scope_key_eq: jsonb's =, so it
-- keeps the rows = keeps (1 and 1.0 equal; a node without the key gives
-- NULL), and its planner support estimates it from the statistics on the
-- tenant key.  As the superuser no policy applies and the estimate is the
-- tenant's share, whether the read is the key rewrite's (an end-node
-- probe) or properties -> 'tenant_id' as written (the rewrite off); = on
-- the rewritten read has no statistics.
SELECT count(*) FILTER (WHERE plexaridb.pdb_scope_key_eq(properties -> 'tenant_id', to_jsonb('tb'::text)))
         = count(*) FILTER (WHERE properties -> 'tenant_id' = to_jsonb('tb'::text)) AS w653_filter_rows_as_eq,
       array_agg(node_id - 9653300 ORDER BY node_id)
         FILTER (WHERE plexaridb.pdb_scope_key_eq(properties -> 'n', '1'::jsonb)) AS w653_filter_n_equal,
       count(*) FILTER (WHERE plexaridb.pdb_scope_key_eq(properties -> 'missing', '1'::jsonb) IS NULL)
         AS w653_filter_missing_is_null
FROM plexaridb.pdb_nodes WHERE node_type = 'W653T';
SELECT public.w653_est('SELECT 1 FROM plexaridb.pdb_nodes WHERE plexaridb.pdb_scope_key_eq(properties -> ''tenant_id'', to_jsonb(''tb''::text))')
         AS w653_filter_est_rewritten \gset
SELECT position('pdb_scope_key_eq(pdb_node_key_scan(' IN string_agg(p, ' ')) > 0 AS w653_filter_read_rewritten
FROM public.w653_plan('SELECT 1 FROM plexaridb.pdb_nodes WHERE plexaridb.pdb_scope_key_eq(properties -> ''tenant_id'', to_jsonb(''tb''::text))') AS t(p);
SELECT public.w653_est('SELECT 1 FROM plexaridb.pdb_nodes WHERE properties -> ''tenant_id'' = to_jsonb(''tb''::text)')
         AS w653_eq_est_rewritten \gset
SET plexaridb.node_key_rewrite = off;
SELECT public.w653_est('SELECT 1 FROM plexaridb.pdb_nodes WHERE plexaridb.pdb_scope_key_eq(properties -> ''tenant_id'', to_jsonb(''tb''::text))')
         AS w653_filter_est_written \gset
SELECT public.w653_est('SELECT 1 FROM plexaridb.pdb_nodes WHERE properties -> ''tenant_id'' = to_jsonb(''tb''::text)')
         AS w653_eq_est_written \gset
RESET plexaridb.node_key_rewrite;
SELECT :w653_filter_est_rewritten = :w653_eq_est_written AS w653_filter_rewritten_as_eq,
       :w653_filter_est_written = :w653_eq_est_written AS w653_filter_written_as_eq,
       :w653_eq_est_rewritten < :w653_eq_est_written AS w653_eq_rewritten_unestimated;
-- Under the tenant policy the filter keeps every row the policy keeps:
-- the policy's estimate counts the tenant, and the filter does not count
-- it again.
SET plexaridb.tenant_id = 'ta';
SET ROLE pdb_test_w653;
SELECT public.w653_est('SELECT 1 FROM plexaridb.pdb_nodes WHERE plexaridb.pdb_scope_key_eq(properties -> ''tenant_id'', to_jsonb(''ta''::text))')
         = :w653_est_on AS w653_filter_counted_once,
       count(*) FILTER (WHERE plexaridb.pdb_scope_key_eq(properties -> 'tenant_id', to_jsonb('ta'::text)))
         AS w653_filter_ta_rows
FROM plexaridb.pdb_nodes WHERE node_type = 'W653T';
RESET ROLE;
RESET plexaridb.tenant_id;
-- On a table that is not the store's node table the support declines: the
-- estimate is PostgreSQL's default for a boolean function.
CREATE TEMP TABLE w653_heap AS
SELECT node_id, node_type, properties FROM plexaridb.pdb_nodes WHERE node_type = 'W653T';
ANALYZE w653_heap;
SELECT public.w653_est('SELECT 1 FROM w653_heap WHERE plexaridb.pdb_scope_key_eq(properties -> ''tenant_id'', to_jsonb(''tb''::text))')
         = public.w653_est('SELECT 1 FROM w653_heap WHERE pg_catalog.texteq(node_type, ''x'')')
       AS w653_filter_heap_declined;
DROP TABLE w653_heap;
-- Any role can call the function on arguments of its own: the support
-- estimates none of these shapes and each plans and runs with jsonb's =.
SELECT count(*) AS w653_filter_hostile_rows FROM plexaridb.pdb_nodes o
WHERE o.node_type = 'W653T'
  AND EXISTS (SELECT 1 FROM plexaridb.pdb_nodes i
              WHERE plexaridb.pdb_scope_key_eq(o.properties -> 'tenant_id', i.properties -> 'tenant_id')
                AND i.node_id = o.node_id)
  AND plexaridb.pdb_scope_key_eq(properties -> 'tenant_id', properties -> 'tenant_id')
  AND plexaridb.pdb_scope_key_eq(properties -> node_type, to_jsonb(random() < 2))
     IS NOT TRUE
  AND plexaridb.pdb_scope_key_eq((SELECT properties -> 'tenant_id' FROM plexaridb.pdb_nodes
                                  WHERE node_id = 9653301), properties -> 'tenant_id');
SELECT count(*) AS w653_filter_join_rows
FROM plexaridb.pdb_nodes a JOIN plexaridb.pdb_nodes b
  ON plexaridb.pdb_scope_key_eq(a.properties -> 'tenant_id', b.properties -> 'tenant_id')
WHERE a.node_type = 'W653T' AND b.node_type = 'W653T' AND a.node_id = 9653396;
-- The function is not LEAKPROOF, so it stays behind a policy's quals.
SELECT proleakproof AS w653_filter_leakproof, proisstrict AS w653_filter_strict
FROM pg_proc WHERE oid = 'plexaridb.pdb_scope_key_eq(jsonb, jsonb)'::regprocedure;
-- A policy comparing a key with to_jsonb(current_setting(name, true)) is
-- planned as one call that reads the setting by name, once a row, as
-- current_setting does.  Its rows are the written comparison's: the
-- setting's value, an empty value (matching the empty string), an absent
-- setting (nothing), and a value changed between two runs of the same
-- subquery in one statement.
BEGIN;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (9653401, 'W653T', ARRAY['W653T'], '{"tenant_id": ""}');
CREATE POLICY w665_setting ON pdb_nodes AS RESTRICTIVE FOR SELECT
  USING (node_type <> 'W653T' OR properties -> 'tenant_id' = to_jsonb(current_setting('w665.t', true)));
SET LOCAL ROLE pdb_test_w653;
SELECT position('pdb_node_key_scan_eq_setting(pdb_nodes.node_id, ''tenant_id''::text, ''planner''::pdb_scan_token, ''w665.t''::text)'
                IN string_agg(p, ' ')) > 0 AS w665_setting_call
FROM public.w653_plan('SELECT 1 FROM plexaridb.pdb_nodes WHERE node_type = ''W653T''') AS t(p);
SELECT count(*) AS w665_absent_rows FROM plexaridb.pdb_nodes WHERE node_type = 'W653T';
SET LOCAL w665.t = 'tb';
SELECT count(*) AS w665_tb_rows FROM plexaridb.pdb_nodes WHERE node_type = 'W653T';
SET LOCAL w665.t = '';
SELECT array_agg(node_id - 9653300) AS w665_empty_rows FROM plexaridb.pdb_nodes WHERE node_type = 'W653T';
SELECT array_agg(c ORDER BY g) AS w665_changed_between_runs
FROM generate_series(1, 4) g,
     LATERAL (SELECT set_config('w665.t', (ARRAY['tb', 'ta', 'tc', 'ta'])[g], true)) s(v),
     LATERAL (SELECT count(*) AS c FROM plexaridb.pdb_nodes n
              WHERE n.node_type = 'W653T' AND s.v IS NOT NULL) x;
-- PostgreSQL's own answer, the policy as written (the rewrite off): the
-- same rows.
SET LOCAL plexaridb.node_key_rewrite = off;
SELECT position('pdb_node_key_scan_eq_setting' IN string_agg(p, ' ')) = 0 AS w665_written_form
FROM public.w653_plan('SELECT 1 FROM plexaridb.pdb_nodes WHERE node_type = ''W653T''') AS t(p);
SET LOCAL w665.t = '';
SELECT array_agg(node_id - 9653300) AS w665_empty_rows_written FROM plexaridb.pdb_nodes WHERE node_type = 'W653T';
SELECT array_agg(c ORDER BY g) AS w665_changed_between_runs_written
FROM generate_series(1, 4) g,
     LATERAL (SELECT set_config('w665.t', (ARRAY['tb', 'ta', 'tc', 'ta'])[g], true)) s(v),
     LATERAL (SELECT count(*) AS c FROM plexaridb.pdb_nodes n
              WHERE n.node_type = 'W653T' AND s.v IS NOT NULL) x;
ROLLBACK;
-- A one-hop read under the engine's scope is served by the fused scan and
-- hop (one statement carrying the limit), with the scope composed on the
-- relationship and both ends, and the relationship read from pdb_edges,
-- never the store's expansion, whose rows lack the columns a predicate
-- reads.  Each scope's rows equal the same read with the fusion off; a
-- limit without an order returns that many rows, each a visible one.
BEGIN;
SELECT pdb_cypher('CREATE (:W668A {id: 1, tenant_id: ''ta''}), (:W668A {id: 2, tenant_id: ''tb''}),
                          (:W668A {id: 5}), (:W668B {id: 3, tenant_id: ''ta''}),
                          (:W668B {id: 4, tenant_id: ''tb''}), (:W668C {id: 6, tenant_id: ''ta''})') IS NOT NULL AS w668_nodes;
SELECT pdb_cypher('MATCH (a:W668A), (b) WHERE b:W668B OR b:W668C
                   CREATE (a)-[:W668K {w: a.id}]->(b), (a)-[:W668L {w: a.id + 10}]->(b)') IS NOT NULL AS w668_edges;
CREATE FUNCTION pg_temp.w668_rows(q text, fuse boolean) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE r text;
BEGIN
    PERFORM set_config('plexaridb.scan_expand_fusion', fuse::text, true);
    SELECT string_agg(x::text, ' ' ORDER BY x::text) INTO r FROM plexaridb.pdb_cypher(q) AS t(x);
    PERFORM set_config('plexaridb.scan_expand_fusion', 'on', true);
    RETURN coalesce(r, '');
END $f$;
CREATE FUNCTION pg_temp.w668_check(scope text) RETURNS TABLE (w668_scope text, rows_fused text, same_unfused boolean,
                                                               limit_count integer, limit_visible boolean)
LANGUAGE plpgsql AS $f$
DECLARE
    q text := 'MATCH (a:W668A)-[r]->(b) RETURN a.id AS a, type(r) AS t, b.id AS b';
    full_rows text[];
    lim text[];
BEGIN
    w668_scope := scope;
    rows_fused := pg_temp.w668_rows(q, true);
    same_unfused := rows_fused = pg_temp.w668_rows(q, false);
    SELECT array_agg(x::text) INTO full_rows FROM plexaridb.pdb_cypher(q) AS t(x);
    SELECT array_agg(x::text) INTO lim FROM plexaridb.pdb_cypher(q || ' LIMIT 3') AS t(x);
    limit_count := coalesce(cardinality(lim), 0);
    limit_visible := coalesce(lim <@ full_rows, true);
    RETURN NEXT;
END $f$;
SELECT * FROM pg_temp.w668_check('none');
SET LOCAL plexaridb.tenant_id = 'ta';
SELECT * FROM pg_temp.w668_check('tenant');
-- The fused statement under the tenant: pdb_edges joined, no store expansion.
SET LOCAL plexaridb.log_expand_sql = on;
SET LOCAL client_min_messages = log;
SELECT count(*) AS w668_logged FROM pdb_cypher('MATCH (a:W668A)-[r]->(b) RETURN a.id, b.id');
SET LOCAL client_min_messages = warning;
SET LOCAL plexaridb.log_expand_sql = off;
RESET plexaridb.tenant_id;
SET LOCAL plexaridb.allowed_labels = 'W668A,W668B';
SELECT * FROM pg_temp.w668_check('labels, the start label among them');
RESET plexaridb.allowed_labels;
SET LOCAL plexaridb.allowed_edge_types = 'W668K';
SELECT * FROM pg_temp.w668_check('types');
RESET plexaridb.allowed_edge_types;
SET LOCAL plexaridb.acl_node_predicate = '(properties->>''id'')::int % 2 = 1';
SELECT * FROM pg_temp.w668_check('node predicate');
RESET plexaridb.acl_node_predicate;
SET LOCAL plexaridb.acl_edge_predicate = '(properties->>''w'')::int > 1';
SELECT * FROM pg_temp.w668_check('edge predicate alone');
SET LOCAL plexaridb.tenant_id = 'ta';
SET LOCAL plexaridb.allowed_labels = 'W668A,W668B';
SET LOCAL plexaridb.allowed_edge_types = 'W668L';
SELECT * FROM pg_temp.w668_check('tenant, labels, types and edge predicate');
RESET plexaridb.acl_edge_predicate;
RESET plexaridb.allowed_labels;
RESET plexaridb.allowed_edge_types;
-- The tenant role under the row policies and the engine's tenant scope.
SET LOCAL ROLE pdb_test_w653;
SELECT * FROM pg_temp.w668_check('tenant role under the policies');
ROLLBACK;
-- pdb_disable_rls drops the statistics object, pdb_enable_rls makes it.
SET client_min_messages TO warning;
SELECT pdb_disable_rls() IS NOT NULL AS w653_rls_off_again;
SELECT count(*) AS w653_statistics_after_disable
FROM pg_statistic_ext WHERE stxname = 'pdb_nodes_tenant_key';
SELECT pdb_enable_rls() IS NOT NULL AS w653_rls_on_again;
RESET client_min_messages;
SELECT count(*) AS w653_statistics_after_enable
FROM pg_statistic_ext WHERE stxname = 'pdb_nodes_tenant_key';
DELETE FROM pdb_nodes WHERE node_type = 'W653T';
DROP FUNCTION public.w653_plan(text);
DROP FUNCTION public.w653_est(text);
DELETE FROM pdb_edges WHERE edge_type = 'W653K';
DELETE FROM pdb_nodes WHERE node_type = 'W653P';
DROP OWNED BY pdb_test_w653;
DROP ROLE pdb_test_w653;
