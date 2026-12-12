-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0
--
-- Graph algorithms that read a GraphView, under row security: each answers
-- a restricted caller from the store over the nodes and relationships its
-- policies admit (the masked view, algo_view_under_row_security), and gives
-- its SQL form's answer (plexaridb.store_row_filter off).  store_agrees
-- compares the two answers, an error's text included; store_served says
-- the store answered; answer_md5 stands for the answer, which for some is
-- long.  The gate these share is the one plexaridb_rls_store proves for
-- row_security off, BYPASSRLS and a SECURITY DEFINER caller; here every
-- algorithm runs for a tenant logged in and by SET ROLE, a write pending in
-- the transaction, a role without SELECT on each graph relation in turn,
-- the label and edge-type scopes and a role that sees every label.  The
-- graph is plexaridb_rls_store's: an antiparallel pair, a repeated
-- relationship, a self-loop, an isolated node, a node whose only neighbour
-- is hidden, a path and a triangle through another tenant.
--
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET search_path = plexaridb, public;
SELECT current_user AS w586_owner \gset
DROP ROLE IF EXISTS pdb_test_w586b_t, pdb_test_w586b_l, pdb_test_w586b_e, pdb_test_w586b_all;
CREATE ROLE pdb_test_w586b_t LOGIN;
CREATE ROLE pdb_test_w586b_l LOGIN;
CREATE ROLE pdb_test_w586b_e LOGIN;
CREATE ROLE pdb_test_w586b_all LOGIN;
ALTER ROLE pdb_test_w586b_t SET plexaridb.tenant_id = 't1';
ALTER ROLE pdb_test_w586b_l SET plexaridb.allowed_labels = 'W586A';
ALTER ROLE pdb_test_w586b_e SET plexaridb.allowed_edge_types = 'W586K';
SELECT pdb_grant_tenant_access(r) IS NOT NULL AS w586_granted
  FROM unnest(ARRAY['pdb_test_w586b_t', 'pdb_test_w586b_l', 'pdb_test_w586b_e', 'pdb_test_w586b_all']) r;
-- w586_run remembers the query and the answer of its last run with the
-- store's filter on.  When the same query then runs with the filter off and
-- answers differently, it raises a WARNING carrying both answers, so a
-- disagreement that happens once under load shows what each side returned
-- (an error's text included), not only store_agrees = f.
CREATE FUNCTION public.w586_run(q text, filter boolean) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE r text;
BEGIN
    BEGIN
        PERFORM set_config('plexaridb.store_row_filter', CASE WHEN filter THEN 'on' ELSE 'off' END, true);
        EXECUTE q INTO r;
        PERFORM set_config('plexaridb.store_row_filter', 'on', true);
        r := coalesce(r, '(null)');
    EXCEPTION WHEN others THEN
        r := 'ERROR: ' || SQLERRM;
    END;
    IF filter THEN
        PERFORM set_config('w586.last_query', q, false);
        PERFORM set_config('w586.last_store', r, false);
    ELSIF current_setting('w586.last_query', true) = q
          AND current_setting('w586.last_store', true) IS DISTINCT FROM r THEN
        RAISE WARNING 'w586: the store and the SQL form disagree on %: store %, SQL form %',
            q, current_setting('w586.last_store', true), r;
    END IF;
    RETURN r;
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
-- path (store_served stays f), over the same graph
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank(0.85, 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_article_rank' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank(0.85, 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_0 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank_stream(0, 0.85) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_article_rank_stream' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank_stream(0, 0.85) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_1 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_degree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_avg_degree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_degree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_2 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_local_efficiency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_avg_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_local_efficiency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_3 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_betti_numbers(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_betti_numbers' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_betti_numbers(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_4 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_biconnected_components() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_biconnected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_biconnected_components() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_5 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_block_cut_tree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_block_cut_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_block_cut_tree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_6 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bond_percolation(3, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_bond_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bond_percolation(3, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_7 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_boundary_nodes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_boundary_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_boundary_nodes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_8 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bridge_nodes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_bridge_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bridge_nodes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_9 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_burt_constraint(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_burt_constraint' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_burt_constraint(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_10 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_centralization_report() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_centralization_report' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_centralization_report() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_11 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_characteristic_polynomial() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_characteristic_polynomial' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_characteristic_polynomial() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_12 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_chromatic_number(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_chromatic_number' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_chromatic_number(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_13 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_membership(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_clique_membership' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_membership(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_14 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_percolation(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_clique_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_percolation(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_15 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_commute_time(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_commute_time' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_commute_time(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_16 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_connectivity_summary() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_connectivity_summary' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_connectivity_summary() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_17 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_core_periphery' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_18 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery_quality() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_core_periphery_quality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery_quality() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_19 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_count_squares() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_count_squares' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_count_squares() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_20 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_assortativity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_degree_assortativity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_assortativity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_21 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_cdf() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_degree_cdf' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_cdf() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_22 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_centralization() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_degree_centralization' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_centralization() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_23 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_correlation() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_degree_correlation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_correlation() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_24 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_entropy() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_degree_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_entropy() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_25 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_moments() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_degree_moments' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_moments() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_26 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_diffusion_distance(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_diffusion_distance' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_diffusion_distance(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_27 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_distance_distribution(100) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_distance_distribution' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_distance_distribution(100) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_28 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_dominating_set' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_29 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set_size() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_dominating_set_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set_size() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_30 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eccentricity(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_eccentricity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eccentricity(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_31 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_clustering() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_edge_clustering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_clustering() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_32 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_connectivity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_edge_connectivity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_connectivity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_33 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_embeddedness() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_edge_embeddedness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_embeddedness() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_34 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eigenvector_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_eigenvector_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eigenvector_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_35 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_embedding_distortion() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_embedding_distortion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_embedding_distortion() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_36 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_face_count() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_face_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_face_count() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_37 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fiedler_vector(20) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_fiedler_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fiedler_vector(20) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_38 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_find_cliques(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 10) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_find_cliques' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_find_cliques(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 10) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_39 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_forman_ricci() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_forman_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_forman_ricci() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_40 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fragmentation_curve() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_fragmentation_curve' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fragmentation_curve() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_41 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_coloring(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_graph_coloring' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_coloring(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_42 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_entropy() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_graph_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_entropy() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_43 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_features() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_graph_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_features() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_44 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_health() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_graph_health' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_health() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_45 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_info() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_graph_info' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_info() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_46 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_graph_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_47 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition_cut() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_graph_partition_cut' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition_cut() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_48 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_degree_vector() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_graphlet_degree_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_degree_vector() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_49 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_frequency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_graphlet_frequency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_frequency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_50 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_harmonic_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 'both', true) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_harmonic_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_harmonic_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 'both', true) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_51 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_heat_diffusion(9586001, 3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_heat_diffusion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_heat_diffusion(9586001, 3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_52 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hits(20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_hits' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hits(20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_53 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hop_plot(100) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_hop_plot' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hop_plot(100) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_54 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_inter_community_edges() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_inter_community_edges' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_inter_community_edges() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_55 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_chordal() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_is_chordal' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_chordal() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_56 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_tree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_is_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_tree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_57 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_katz_centrality(0.1, 1.0, 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_katz_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_katz_centrality(0.1, 1.0, 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_58 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_local_efficiency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_local_efficiency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_59 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_maximum_clique_size(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_maximum_clique_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_maximum_clique_size(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_60 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], ARRAY[1, 1, 1, 2, 3, 2, 2, 4, 4, 5]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_modularity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], ARRAY[1, 1, 1, 2, 3, 2, 2, 4, 4, 5]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_61 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity_components() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_modularity_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity_components() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_62 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_motif_counts() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_motif_counts' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_motif_counts() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_63 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighbor_mixing() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_neighbor_mixing' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighbor_mixing() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_64 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_diversity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_neighborhood_diversity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_diversity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_65 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_preservation() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_neighborhood_preservation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_preservation() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_66 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_profile() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_network_profile' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_profile() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_67 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_robustness(0.5) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_network_robustness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_robustness(0.5) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_68 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_cooccurrence(1.0, 1.0, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_node2vec_cooccurrence' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_cooccurrence(1.0, 1.0, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_69 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_walks(1.0, 1.0, 3, 2, 7) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_node2vec_walks' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_walks(1.0, 1.0, 3, 2, 7) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_70 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_embedding(2, 3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_node_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_embedding(2, 3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_71 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_vulnerability() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_node_vulnerability' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_vulnerability() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_72 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_ollivier_ricci() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_ollivier_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_ollivier_ricci() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_73 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_analysis(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_overlap_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_analysis(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_74 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_communities(2, 0.5) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_overlap_communities' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_communities(2, 0.5) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_75 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_percolation_threshold() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_percolation_threshold' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_percolation_threshold() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_76 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_perfect_elimination_ordering() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_perfect_elimination_ordering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_perfect_elimination_ordering() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_77 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_periphery_analysis() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_periphery_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_periphery_analysis() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_78 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_persistence_diagram() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_persistence_diagram' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_persistence_diagram() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_79 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_planarity_test() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_planarity_test' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_planarity_test() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_80 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_power_law_fit() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_power_law_fit' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_power_law_fit() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_81 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_property_embedding(ARRAY['tenant_id']) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_property_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_property_embedding(ARRAY['tenant_id']) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_82 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_coefficient(1) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_rich_club_coefficient' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_coefficient(1) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_83 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_spectrum() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_rich_club_spectrum' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_spectrum() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_84 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_sir_simulation(9586001, 0.5, 0.2, 7) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_sir_simulation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_sir_simulation(9586001, 0.5, 0.2, 7) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_85 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_site_percolation(3, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_site_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_site_percolation(3, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_86 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spanning_tree_count() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_spanning_tree_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spanning_tree_count() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_87 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spectral_partition(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_spectral_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spectral_partition(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_88 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_embedding() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_structural_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_embedding() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_89 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_features() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_structural_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_features() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_90 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_holes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_structural_holes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_holes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_91 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_targeted_attack(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_targeted_attack' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_targeted_attack(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_92 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_tree_properties() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_tree_properties' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_tree_properties() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_93 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_vertex_cover' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_94 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover_size() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_vertex_cover_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover_size() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_95 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_walk_kernel(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_walk_kernel' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_walk_kernel(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_96 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_coefficients(1.0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_wavelet_coefficients' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_coefficients(1.0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_97 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_energy(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_wavelet_energy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_energy(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_98 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wl_features(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_wl_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wl_features(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_99 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_strongly_connected_components(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_strongly_connected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_strongly_connected_components(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_100 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_triangle_count_typed('W586K', true) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'owner: pdb_triangle_count_typed' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_triangle_count_typed('W586K', true) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT :'a_store' AS o_101 \gset
-- the two degree centralizations read one simple graph: the self-loop and
-- the repeated and reciprocated relationships count once or not at all
SELECT pdb_degree_centralization() = (SELECT value FROM pdb_centralization_report()
                                        WHERE metric = 'degree_centralization')
       AS centralizations_agree;
-- a tenant's role, logged in
\connect - pdb_test_w586b_t
SET search_path = plexaridb, public;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank(0.85, 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_article_rank' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank(0.85, 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank_stream(0, 0.85) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_article_rank_stream' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank_stream(0, 0.85) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_degree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_avg_degree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_degree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_local_efficiency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_avg_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_local_efficiency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_betti_numbers(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_betti_numbers' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_betti_numbers(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_biconnected_components() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_biconnected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_biconnected_components() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_block_cut_tree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_block_cut_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_block_cut_tree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bond_percolation(3, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_bond_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bond_percolation(3, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_boundary_nodes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_boundary_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_boundary_nodes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bridge_nodes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_bridge_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bridge_nodes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_burt_constraint(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_burt_constraint' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_burt_constraint(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_centralization_report() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_centralization_report' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_centralization_report() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_characteristic_polynomial() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_characteristic_polynomial' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_characteristic_polynomial() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_chromatic_number(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_chromatic_number' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_chromatic_number(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_membership(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_clique_membership' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_membership(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_percolation(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_clique_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_percolation(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_commute_time(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_commute_time' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_commute_time(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_connectivity_summary() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_connectivity_summary' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_connectivity_summary() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_core_periphery' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery_quality() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_core_periphery_quality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery_quality() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_count_squares() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_count_squares' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_count_squares() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_assortativity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_degree_assortativity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_assortativity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_cdf() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_degree_cdf' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_cdf() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_centralization() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_degree_centralization' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_centralization() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_correlation() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_degree_correlation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_correlation() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_entropy() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_degree_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_entropy() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_moments() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_degree_moments' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_moments() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_diffusion_distance(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_diffusion_distance' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_diffusion_distance(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_distance_distribution(100) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_distance_distribution' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_distance_distribution(100) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_dominating_set' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set_size() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_dominating_set_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set_size() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eccentricity(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_eccentricity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eccentricity(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_clustering() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_edge_clustering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_clustering() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_connectivity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_edge_connectivity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_connectivity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_embeddedness() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_edge_embeddedness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_embeddedness() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eigenvector_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_eigenvector_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eigenvector_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_embedding_distortion() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_embedding_distortion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_embedding_distortion() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_face_count() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_face_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_face_count() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fiedler_vector(20) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_fiedler_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fiedler_vector(20) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_find_cliques(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 10) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_find_cliques' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_find_cliques(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 10) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_forman_ricci() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_forman_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_forman_ricci() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fragmentation_curve() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_fragmentation_curve' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fragmentation_curve() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_coloring(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_graph_coloring' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_coloring(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_entropy() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_graph_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_entropy() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_features() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_graph_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_features() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_health() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_graph_health' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_health() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_info() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_graph_info' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_info() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_graph_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition_cut() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_graph_partition_cut' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition_cut() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_degree_vector() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_graphlet_degree_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_degree_vector() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_frequency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_graphlet_frequency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_frequency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_harmonic_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 'both', true) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_harmonic_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_harmonic_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 'both', true) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_heat_diffusion(9586001, 3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_heat_diffusion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_heat_diffusion(9586001, 3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hits(20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_hits' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hits(20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hop_plot(100) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_hop_plot' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hop_plot(100) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_inter_community_edges() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_inter_community_edges' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_inter_community_edges() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_chordal() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_is_chordal' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_chordal() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_tree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_is_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_tree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_katz_centrality(0.1, 1.0, 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_katz_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_katz_centrality(0.1, 1.0, 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_local_efficiency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_local_efficiency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_maximum_clique_size(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_maximum_clique_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_maximum_clique_size(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], ARRAY[1, 1, 1, 2, 3, 2, 2, 4, 4, 5]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_modularity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], ARRAY[1, 1, 1, 2, 3, 2, 2, 4, 4, 5]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity_components() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_modularity_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity_components() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_motif_counts() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_motif_counts' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_motif_counts() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighbor_mixing() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_neighbor_mixing' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighbor_mixing() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_diversity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_neighborhood_diversity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_diversity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_preservation() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_neighborhood_preservation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_preservation() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_profile() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_network_profile' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_profile() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_robustness(0.5) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_network_robustness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_robustness(0.5) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_cooccurrence(1.0, 1.0, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_node2vec_cooccurrence' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_cooccurrence(1.0, 1.0, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_walks(1.0, 1.0, 3, 2, 7) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_node2vec_walks' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_walks(1.0, 1.0, 3, 2, 7) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_embedding(2, 3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_node_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_embedding(2, 3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_vulnerability() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_node_vulnerability' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_vulnerability() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_ollivier_ricci() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_ollivier_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_ollivier_ricci() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_analysis(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_overlap_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_analysis(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_communities(2, 0.5) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_overlap_communities' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_communities(2, 0.5) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_percolation_threshold() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_percolation_threshold' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_percolation_threshold() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_perfect_elimination_ordering() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_perfect_elimination_ordering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_perfect_elimination_ordering() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_periphery_analysis() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_periphery_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_periphery_analysis() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_persistence_diagram() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_persistence_diagram' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_persistence_diagram() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_planarity_test() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_planarity_test' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_planarity_test() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_power_law_fit() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_power_law_fit' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_power_law_fit() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_property_embedding(ARRAY['tenant_id']) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_property_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_property_embedding(ARRAY['tenant_id']) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_coefficient(1) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_rich_club_coefficient' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_coefficient(1) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_spectrum() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_rich_club_spectrum' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_spectrum() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_sir_simulation(9586001, 0.5, 0.2, 7) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_sir_simulation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_sir_simulation(9586001, 0.5, 0.2, 7) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_site_percolation(3, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_site_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_site_percolation(3, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spanning_tree_count() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_spanning_tree_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spanning_tree_count() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spectral_partition(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_spectral_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spectral_partition(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_embedding() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_structural_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_embedding() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_features() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_structural_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_features() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_holes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_structural_holes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_holes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_targeted_attack(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_targeted_attack' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_targeted_attack(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_tree_properties() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_tree_properties' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_tree_properties() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_vertex_cover' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover_size() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_vertex_cover_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover_size() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_walk_kernel(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_walk_kernel' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_walk_kernel(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_coefficients(1.0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_wavelet_coefficients' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_coefficients(1.0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_energy(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_wavelet_energy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_energy(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wl_features(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_wl_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wl_features(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_strongly_connected_components(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_strongly_connected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_strongly_connected_components(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_triangle_count_typed('W586K', true) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1: pdb_triangle_count_typed' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_triangle_count_typed('W586K', true) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
-- reached by SET ROLE, as a pooled connection reaches it
\connect - :w586_owner
SET search_path = plexaridb, public;
SET plexaridb.tenant_id = 't1';
SET ROLE pdb_test_w586b_t;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank(0.85, 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_article_rank' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank(0.85, 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank_stream(0, 0.85) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_article_rank_stream' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank_stream(0, 0.85) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_degree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_avg_degree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_degree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_local_efficiency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_avg_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_local_efficiency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_betti_numbers(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_betti_numbers' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_betti_numbers(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_biconnected_components() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_biconnected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_biconnected_components() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_block_cut_tree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_block_cut_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_block_cut_tree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bond_percolation(3, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_bond_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bond_percolation(3, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_boundary_nodes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_boundary_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_boundary_nodes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bridge_nodes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_bridge_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bridge_nodes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_burt_constraint(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_burt_constraint' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_burt_constraint(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_centralization_report() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_centralization_report' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_centralization_report() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_characteristic_polynomial() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_characteristic_polynomial' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_characteristic_polynomial() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_chromatic_number(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_chromatic_number' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_chromatic_number(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_membership(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_clique_membership' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_membership(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_percolation(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_clique_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_percolation(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_commute_time(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_commute_time' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_commute_time(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_connectivity_summary() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_connectivity_summary' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_connectivity_summary() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_core_periphery' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery_quality() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_core_periphery_quality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery_quality() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_count_squares() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_count_squares' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_count_squares() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_assortativity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_degree_assortativity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_assortativity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_cdf() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_degree_cdf' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_cdf() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_centralization() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_degree_centralization' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_centralization() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_correlation() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_degree_correlation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_correlation() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_entropy() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_degree_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_entropy() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_moments() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_degree_moments' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_moments() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_diffusion_distance(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_diffusion_distance' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_diffusion_distance(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_distance_distribution(100) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_distance_distribution' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_distance_distribution(100) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_dominating_set' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set_size() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_dominating_set_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set_size() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eccentricity(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_eccentricity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eccentricity(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_clustering() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_edge_clustering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_clustering() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_connectivity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_edge_connectivity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_connectivity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_embeddedness() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_edge_embeddedness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_embeddedness() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eigenvector_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_eigenvector_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eigenvector_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_embedding_distortion() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_embedding_distortion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_embedding_distortion() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_face_count() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_face_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_face_count() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fiedler_vector(20) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_fiedler_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fiedler_vector(20) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_find_cliques(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 10) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_find_cliques' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_find_cliques(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 10) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_forman_ricci() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_forman_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_forman_ricci() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fragmentation_curve() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_fragmentation_curve' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fragmentation_curve() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_coloring(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_graph_coloring' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_coloring(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_entropy() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_graph_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_entropy() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_features() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_graph_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_features() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_health() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_graph_health' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_health() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_info() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_graph_info' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_info() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_graph_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition_cut() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_graph_partition_cut' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition_cut() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_degree_vector() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_graphlet_degree_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_degree_vector() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_frequency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_graphlet_frequency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_frequency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_harmonic_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 'both', true) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_harmonic_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_harmonic_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 'both', true) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_heat_diffusion(9586001, 3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_heat_diffusion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_heat_diffusion(9586001, 3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hits(20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_hits' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hits(20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hop_plot(100) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_hop_plot' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hop_plot(100) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_inter_community_edges() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_inter_community_edges' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_inter_community_edges() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_chordal() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_is_chordal' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_chordal() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_tree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_is_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_tree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_katz_centrality(0.1, 1.0, 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_katz_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_katz_centrality(0.1, 1.0, 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_local_efficiency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_local_efficiency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_maximum_clique_size(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_maximum_clique_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_maximum_clique_size(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], ARRAY[1, 1, 1, 2, 3, 2, 2, 4, 4, 5]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_modularity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], ARRAY[1, 1, 1, 2, 3, 2, 2, 4, 4, 5]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity_components() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_modularity_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity_components() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_motif_counts() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_motif_counts' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_motif_counts() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighbor_mixing() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_neighbor_mixing' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighbor_mixing() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_diversity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_neighborhood_diversity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_diversity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_preservation() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_neighborhood_preservation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_preservation() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_profile() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_network_profile' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_profile() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_robustness(0.5) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_network_robustness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_robustness(0.5) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_cooccurrence(1.0, 1.0, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_node2vec_cooccurrence' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_cooccurrence(1.0, 1.0, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_walks(1.0, 1.0, 3, 2, 7) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_node2vec_walks' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_walks(1.0, 1.0, 3, 2, 7) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_embedding(2, 3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_node_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_embedding(2, 3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_vulnerability() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_node_vulnerability' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_vulnerability() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_ollivier_ricci() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_ollivier_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_ollivier_ricci() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_analysis(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_overlap_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_analysis(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_communities(2, 0.5) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_overlap_communities' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_communities(2, 0.5) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_percolation_threshold() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_percolation_threshold' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_percolation_threshold() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_perfect_elimination_ordering() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_perfect_elimination_ordering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_perfect_elimination_ordering() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_periphery_analysis() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_periphery_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_periphery_analysis() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_persistence_diagram() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_persistence_diagram' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_persistence_diagram() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_planarity_test() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_planarity_test' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_planarity_test() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_power_law_fit() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_power_law_fit' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_power_law_fit() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_property_embedding(ARRAY['tenant_id']) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_property_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_property_embedding(ARRAY['tenant_id']) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_coefficient(1) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_rich_club_coefficient' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_coefficient(1) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_spectrum() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_rich_club_spectrum' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_spectrum() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_sir_simulation(9586001, 0.5, 0.2, 7) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_sir_simulation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_sir_simulation(9586001, 0.5, 0.2, 7) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_site_percolation(3, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_site_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_site_percolation(3, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spanning_tree_count() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_spanning_tree_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spanning_tree_count() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spectral_partition(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_spectral_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spectral_partition(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_embedding() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_structural_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_embedding() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_features() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_structural_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_features() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_holes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_structural_holes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_holes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_targeted_attack(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_targeted_attack' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_targeted_attack(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_tree_properties() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_tree_properties' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_tree_properties() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_vertex_cover' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover_size() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_vertex_cover_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover_size() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_walk_kernel(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_walk_kernel' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_walk_kernel(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_coefficients(1.0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_wavelet_coefficients' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_coefficients(1.0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_energy(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_wavelet_energy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_energy(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wl_features(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_wl_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wl_features(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_strongly_connected_components(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_strongly_connected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_strongly_connected_components(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_triangle_count_typed('W586K', true) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1 by SET ROLE: pdb_triangle_count_typed' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_triangle_count_typed('W586K', true) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
RESET ROLE;
RESET plexaridb.tenant_id;
-- a write in the caller's transaction that the base does not hold: the SQL
-- form answers (store_served = f)
BEGIN;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (9586008, 'W586A', ARRAY['W586A'], '{"tenant_id": "t1"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9586111, 9586005, 9586008, 'W586K');
SET LOCAL plexaridb.tenant_id = 't1';
SET LOCAL ROLE pdb_test_w586b_t;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank(0.85, 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_article_rank' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank(0.85, 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank_stream(0, 0.85) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_article_rank_stream' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank_stream(0, 0.85) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_degree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_avg_degree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_degree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_local_efficiency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_avg_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_local_efficiency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_betti_numbers(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_betti_numbers' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_betti_numbers(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_biconnected_components() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_biconnected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_biconnected_components() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_block_cut_tree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_block_cut_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_block_cut_tree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bond_percolation(3, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_bond_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bond_percolation(3, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_boundary_nodes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_boundary_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_boundary_nodes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bridge_nodes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_bridge_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bridge_nodes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_burt_constraint(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_burt_constraint' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_burt_constraint(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_centralization_report() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_centralization_report' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_centralization_report() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_characteristic_polynomial() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_characteristic_polynomial' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_characteristic_polynomial() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_chromatic_number(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_chromatic_number' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_chromatic_number(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_membership(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_clique_membership' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_membership(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_percolation(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_clique_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_percolation(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_commute_time(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_commute_time' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_commute_time(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_connectivity_summary() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_connectivity_summary' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_connectivity_summary() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_core_periphery' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery_quality() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_core_periphery_quality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery_quality() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_count_squares() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_count_squares' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_count_squares() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_assortativity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_degree_assortativity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_assortativity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_cdf() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_degree_cdf' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_cdf() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_centralization() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_degree_centralization' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_centralization() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_correlation() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_degree_correlation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_correlation() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_entropy() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_degree_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_entropy() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_moments() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_degree_moments' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_moments() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_diffusion_distance(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_diffusion_distance' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_diffusion_distance(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_distance_distribution(100) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_distance_distribution' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_distance_distribution(100) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_dominating_set' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set_size() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_dominating_set_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set_size() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eccentricity(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_eccentricity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eccentricity(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_clustering() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_edge_clustering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_clustering() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_connectivity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_edge_connectivity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_connectivity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_embeddedness() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_edge_embeddedness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_embeddedness() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eigenvector_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_eigenvector_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eigenvector_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_embedding_distortion() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_embedding_distortion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_embedding_distortion() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_face_count() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_face_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_face_count() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fiedler_vector(20) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_fiedler_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fiedler_vector(20) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_find_cliques(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 10) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_find_cliques' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_find_cliques(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 10) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_forman_ricci() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_forman_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_forman_ricci() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fragmentation_curve() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_fragmentation_curve' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fragmentation_curve() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_coloring(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_graph_coloring' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_coloring(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_entropy() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_graph_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_entropy() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_features() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_graph_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_features() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_health() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_graph_health' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_health() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_info() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_graph_info' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_info() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_graph_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition_cut() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_graph_partition_cut' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition_cut() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_degree_vector() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_graphlet_degree_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_degree_vector() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_frequency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_graphlet_frequency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_frequency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_harmonic_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 'both', true) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_harmonic_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_harmonic_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 'both', true) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_heat_diffusion(9586001, 3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_heat_diffusion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_heat_diffusion(9586001, 3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hits(20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_hits' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hits(20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hop_plot(100) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_hop_plot' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hop_plot(100) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_inter_community_edges() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_inter_community_edges' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_inter_community_edges() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_chordal() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_is_chordal' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_chordal() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_tree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_is_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_tree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_katz_centrality(0.1, 1.0, 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_katz_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_katz_centrality(0.1, 1.0, 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_local_efficiency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_local_efficiency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_maximum_clique_size(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_maximum_clique_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_maximum_clique_size(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], ARRAY[1, 1, 1, 2, 3, 2, 2, 4, 4, 5]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_modularity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], ARRAY[1, 1, 1, 2, 3, 2, 2, 4, 4, 5]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity_components() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_modularity_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity_components() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_motif_counts() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_motif_counts' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_motif_counts() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighbor_mixing() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_neighbor_mixing' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighbor_mixing() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_diversity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_neighborhood_diversity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_diversity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_preservation() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_neighborhood_preservation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_preservation() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_profile() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_network_profile' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_profile() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_robustness(0.5) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_network_robustness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_robustness(0.5) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_cooccurrence(1.0, 1.0, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_node2vec_cooccurrence' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_cooccurrence(1.0, 1.0, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_walks(1.0, 1.0, 3, 2, 7) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_node2vec_walks' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_walks(1.0, 1.0, 3, 2, 7) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_embedding(2, 3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_node_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_embedding(2, 3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_vulnerability() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_node_vulnerability' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_vulnerability() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_ollivier_ricci() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_ollivier_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_ollivier_ricci() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_analysis(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_overlap_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_analysis(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_communities(2, 0.5) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_overlap_communities' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_communities(2, 0.5) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_percolation_threshold() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_percolation_threshold' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_percolation_threshold() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_perfect_elimination_ordering() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_perfect_elimination_ordering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_perfect_elimination_ordering() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_periphery_analysis() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_periphery_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_periphery_analysis() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_persistence_diagram() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_persistence_diagram' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_persistence_diagram() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_planarity_test() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_planarity_test' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_planarity_test() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_power_law_fit() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_power_law_fit' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_power_law_fit() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_property_embedding(ARRAY['tenant_id']) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_property_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_property_embedding(ARRAY['tenant_id']) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_coefficient(1) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_rich_club_coefficient' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_coefficient(1) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_spectrum() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_rich_club_spectrum' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_spectrum() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_sir_simulation(9586001, 0.5, 0.2, 7) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_sir_simulation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_sir_simulation(9586001, 0.5, 0.2, 7) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_site_percolation(3, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_site_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_site_percolation(3, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spanning_tree_count() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_spanning_tree_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spanning_tree_count() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spectral_partition(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_spectral_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spectral_partition(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_embedding() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_structural_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_embedding() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_features() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_structural_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_features() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_holes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_structural_holes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_holes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_targeted_attack(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_targeted_attack' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_targeted_attack(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_tree_properties() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_tree_properties' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_tree_properties() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_vertex_cover' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover_size() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_vertex_cover_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover_size() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_walk_kernel(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_walk_kernel' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_walk_kernel(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_coefficients(1.0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_wavelet_coefficients' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_coefficients(1.0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_energy(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_wavelet_energy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_energy(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wl_features(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_wl_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wl_features(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_strongly_connected_components(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_strongly_connected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_strongly_connected_components(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_triangle_count_typed('W586K', true) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'tenant t1, a pending write: pdb_triangle_count_typed' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_triangle_count_typed('W586K', true) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
ROLLBACK;
-- a role without SELECT on one graph relation at a time: the same answer
-- or error with the filter on as off
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w586b_rv;
CREATE ROLE pdb_test_w586b_rv LOGIN;
ALTER ROLE pdb_test_w586b_rv SET plexaridb.tenant_id = 't1';
SELECT pdb_grant_tenant_access('pdb_test_w586b_rv') IS NOT NULL AS w586_rv_granted;
REVOKE SELECT ON pdb_nodes FROM pdb_test_w586b_rv;
RESET client_min_messages;
\connect - pdb_test_w586b_rv
SET search_path = plexaridb, public;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank(0.85, 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_article_rank' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank(0.85, 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank_stream(0, 0.85) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_article_rank_stream' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank_stream(0, 0.85) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_degree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_avg_degree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_degree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_local_efficiency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_avg_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_local_efficiency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_betti_numbers(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_betti_numbers' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_betti_numbers(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_biconnected_components() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_biconnected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_biconnected_components() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_block_cut_tree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_block_cut_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_block_cut_tree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bond_percolation(3, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_bond_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bond_percolation(3, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_boundary_nodes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_boundary_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_boundary_nodes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bridge_nodes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_bridge_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bridge_nodes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_burt_constraint(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_burt_constraint' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_burt_constraint(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_centralization_report() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_centralization_report' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_centralization_report() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_characteristic_polynomial() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_characteristic_polynomial' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_characteristic_polynomial() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_chromatic_number(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_chromatic_number' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_chromatic_number(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_membership(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_clique_membership' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_membership(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_percolation(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_clique_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_percolation(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_commute_time(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_commute_time' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_commute_time(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_connectivity_summary() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_connectivity_summary' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_connectivity_summary() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_core_periphery' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery_quality() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_core_periphery_quality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery_quality() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_count_squares() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_count_squares' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_count_squares() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_assortativity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_degree_assortativity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_assortativity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_cdf() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_degree_cdf' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_cdf() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_centralization() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_degree_centralization' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_centralization() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_correlation() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_degree_correlation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_correlation() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_entropy() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_degree_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_entropy() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_moments() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_degree_moments' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_moments() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_diffusion_distance(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_diffusion_distance' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_diffusion_distance(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_distance_distribution(100) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_distance_distribution' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_distance_distribution(100) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_dominating_set' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set_size() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_dominating_set_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set_size() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eccentricity(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_eccentricity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eccentricity(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_clustering() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_edge_clustering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_clustering() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_connectivity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_edge_connectivity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_connectivity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_embeddedness() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_edge_embeddedness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_embeddedness() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eigenvector_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_eigenvector_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eigenvector_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_embedding_distortion() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_embedding_distortion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_embedding_distortion() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_face_count() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_face_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_face_count() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fiedler_vector(20) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_fiedler_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fiedler_vector(20) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_find_cliques(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 10) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_find_cliques' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_find_cliques(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 10) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_forman_ricci() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_forman_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_forman_ricci() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fragmentation_curve() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_fragmentation_curve' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fragmentation_curve() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_coloring(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_graph_coloring' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_coloring(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_entropy() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_graph_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_entropy() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_features() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_graph_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_features() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_health() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_graph_health' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_health() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_info() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_graph_info' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_info() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_graph_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition_cut() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_graph_partition_cut' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition_cut() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_degree_vector() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_graphlet_degree_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_degree_vector() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_frequency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_graphlet_frequency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_frequency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_harmonic_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 'both', true) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_harmonic_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_harmonic_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 'both', true) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_heat_diffusion(9586001, 3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_heat_diffusion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_heat_diffusion(9586001, 3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hits(20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_hits' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hits(20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hop_plot(100) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_hop_plot' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hop_plot(100) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_inter_community_edges() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_inter_community_edges' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_inter_community_edges() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_chordal() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_is_chordal' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_chordal() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_tree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_is_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_tree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_katz_centrality(0.1, 1.0, 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_katz_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_katz_centrality(0.1, 1.0, 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_local_efficiency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_local_efficiency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_maximum_clique_size(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_maximum_clique_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_maximum_clique_size(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], ARRAY[1, 1, 1, 2, 3, 2, 2, 4, 4, 5]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_modularity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], ARRAY[1, 1, 1, 2, 3, 2, 2, 4, 4, 5]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity_components() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_modularity_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity_components() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_motif_counts() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_motif_counts' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_motif_counts() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighbor_mixing() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_neighbor_mixing' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighbor_mixing() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_diversity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_neighborhood_diversity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_diversity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_preservation() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_neighborhood_preservation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_preservation() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_profile() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_network_profile' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_profile() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_robustness(0.5) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_network_robustness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_robustness(0.5) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_cooccurrence(1.0, 1.0, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_node2vec_cooccurrence' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_cooccurrence(1.0, 1.0, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_walks(1.0, 1.0, 3, 2, 7) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_node2vec_walks' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_walks(1.0, 1.0, 3, 2, 7) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_embedding(2, 3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_node_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_embedding(2, 3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_vulnerability() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_node_vulnerability' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_vulnerability() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_ollivier_ricci() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_ollivier_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_ollivier_ricci() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_analysis(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_overlap_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_analysis(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_communities(2, 0.5) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_overlap_communities' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_communities(2, 0.5) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_percolation_threshold() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_percolation_threshold' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_percolation_threshold() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_perfect_elimination_ordering() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_perfect_elimination_ordering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_perfect_elimination_ordering() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_periphery_analysis() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_periphery_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_periphery_analysis() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_persistence_diagram() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_persistence_diagram' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_persistence_diagram() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_planarity_test() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_planarity_test' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_planarity_test() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_power_law_fit() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_power_law_fit' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_power_law_fit() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_property_embedding(ARRAY['tenant_id']) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_property_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_property_embedding(ARRAY['tenant_id']) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_coefficient(1) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_rich_club_coefficient' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_coefficient(1) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_spectrum() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_rich_club_spectrum' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_spectrum() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_sir_simulation(9586001, 0.5, 0.2, 7) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_sir_simulation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_sir_simulation(9586001, 0.5, 0.2, 7) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_site_percolation(3, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_site_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_site_percolation(3, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spanning_tree_count() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_spanning_tree_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spanning_tree_count() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spectral_partition(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_spectral_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spectral_partition(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_embedding() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_structural_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_embedding() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_features() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_structural_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_features() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_holes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_structural_holes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_holes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_targeted_attack(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_targeted_attack' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_targeted_attack(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_tree_properties() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_tree_properties' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_tree_properties() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_vertex_cover' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover_size() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_vertex_cover_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover_size() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_walk_kernel(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_walk_kernel' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_walk_kernel(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_coefficients(1.0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_wavelet_coefficients' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_coefficients(1.0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_energy(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_wavelet_energy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_energy(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wl_features(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_wl_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wl_features(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_strongly_connected_components(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_strongly_connected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_strongly_connected_components(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_triangle_count_typed('W586K', true) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_nodes: pdb_triangle_count_typed' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_triangle_count_typed('W586K', true) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
\connect - :w586_owner
SET search_path = plexaridb, public;
SET client_min_messages = warning;
DROP OWNED BY pdb_test_w586b_rv;
DROP ROLE pdb_test_w586b_rv;
RESET client_min_messages;
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w586b_rv;
CREATE ROLE pdb_test_w586b_rv LOGIN;
ALTER ROLE pdb_test_w586b_rv SET plexaridb.tenant_id = 't1';
SELECT pdb_grant_tenant_access('pdb_test_w586b_rv') IS NOT NULL AS w586_rv_granted;
REVOKE SELECT ON pdb_edges FROM pdb_test_w586b_rv;
RESET client_min_messages;
\connect - pdb_test_w586b_rv
SET search_path = plexaridb, public;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank(0.85, 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_article_rank' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank(0.85, 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank_stream(0, 0.85) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_article_rank_stream' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank_stream(0, 0.85) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_degree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_avg_degree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_degree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_local_efficiency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_avg_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_local_efficiency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_betti_numbers(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_betti_numbers' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_betti_numbers(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_biconnected_components() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_biconnected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_biconnected_components() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_block_cut_tree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_block_cut_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_block_cut_tree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bond_percolation(3, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_bond_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bond_percolation(3, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_boundary_nodes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_boundary_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_boundary_nodes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bridge_nodes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_bridge_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bridge_nodes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_burt_constraint(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_burt_constraint' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_burt_constraint(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_centralization_report() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_centralization_report' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_centralization_report() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_characteristic_polynomial() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_characteristic_polynomial' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_characteristic_polynomial() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_chromatic_number(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_chromatic_number' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_chromatic_number(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_membership(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_clique_membership' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_membership(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_percolation(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_clique_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_percolation(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_commute_time(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_commute_time' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_commute_time(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_connectivity_summary() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_connectivity_summary' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_connectivity_summary() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_core_periphery' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery_quality() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_core_periphery_quality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery_quality() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_count_squares() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_count_squares' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_count_squares() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_assortativity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_degree_assortativity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_assortativity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_cdf() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_degree_cdf' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_cdf() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_centralization() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_degree_centralization' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_centralization() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_correlation() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_degree_correlation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_correlation() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_entropy() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_degree_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_entropy() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_moments() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_degree_moments' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_moments() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_diffusion_distance(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_diffusion_distance' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_diffusion_distance(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_distance_distribution(100) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_distance_distribution' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_distance_distribution(100) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_dominating_set' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set_size() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_dominating_set_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set_size() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eccentricity(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_eccentricity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eccentricity(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_clustering() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_edge_clustering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_clustering() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_connectivity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_edge_connectivity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_connectivity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_embeddedness() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_edge_embeddedness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_embeddedness() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eigenvector_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_eigenvector_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eigenvector_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_embedding_distortion() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_embedding_distortion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_embedding_distortion() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_face_count() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_face_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_face_count() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fiedler_vector(20) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_fiedler_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fiedler_vector(20) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_find_cliques(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 10) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_find_cliques' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_find_cliques(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 10) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_forman_ricci() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_forman_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_forman_ricci() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fragmentation_curve() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_fragmentation_curve' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fragmentation_curve() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_coloring(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_graph_coloring' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_coloring(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_entropy() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_graph_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_entropy() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_features() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_graph_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_features() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_health() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_graph_health' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_health() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_info() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_graph_info' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_info() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_graph_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition_cut() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_graph_partition_cut' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition_cut() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_degree_vector() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_graphlet_degree_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_degree_vector() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_frequency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_graphlet_frequency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_frequency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_harmonic_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 'both', true) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_harmonic_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_harmonic_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 'both', true) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_heat_diffusion(9586001, 3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_heat_diffusion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_heat_diffusion(9586001, 3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hits(20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_hits' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hits(20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hop_plot(100) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_hop_plot' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hop_plot(100) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_inter_community_edges() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_inter_community_edges' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_inter_community_edges() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_chordal() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_is_chordal' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_chordal() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_tree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_is_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_tree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_katz_centrality(0.1, 1.0, 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_katz_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_katz_centrality(0.1, 1.0, 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_local_efficiency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_local_efficiency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_maximum_clique_size(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_maximum_clique_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_maximum_clique_size(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], ARRAY[1, 1, 1, 2, 3, 2, 2, 4, 4, 5]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_modularity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], ARRAY[1, 1, 1, 2, 3, 2, 2, 4, 4, 5]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity_components() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_modularity_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity_components() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_motif_counts() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_motif_counts' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_motif_counts() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighbor_mixing() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_neighbor_mixing' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighbor_mixing() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_diversity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_neighborhood_diversity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_diversity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_preservation() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_neighborhood_preservation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_preservation() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_profile() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_network_profile' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_profile() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_robustness(0.5) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_network_robustness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_robustness(0.5) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_cooccurrence(1.0, 1.0, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_node2vec_cooccurrence' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_cooccurrence(1.0, 1.0, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_walks(1.0, 1.0, 3, 2, 7) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_node2vec_walks' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_walks(1.0, 1.0, 3, 2, 7) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_embedding(2, 3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_node_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_embedding(2, 3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_vulnerability() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_node_vulnerability' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_vulnerability() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_ollivier_ricci() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_ollivier_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_ollivier_ricci() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_analysis(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_overlap_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_analysis(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_communities(2, 0.5) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_overlap_communities' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_communities(2, 0.5) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_percolation_threshold() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_percolation_threshold' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_percolation_threshold() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_perfect_elimination_ordering() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_perfect_elimination_ordering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_perfect_elimination_ordering() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_periphery_analysis() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_periphery_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_periphery_analysis() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_persistence_diagram() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_persistence_diagram' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_persistence_diagram() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_planarity_test() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_planarity_test' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_planarity_test() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_power_law_fit() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_power_law_fit' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_power_law_fit() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_property_embedding(ARRAY['tenant_id']) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_property_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_property_embedding(ARRAY['tenant_id']) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_coefficient(1) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_rich_club_coefficient' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_coefficient(1) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_spectrum() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_rich_club_spectrum' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_spectrum() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_sir_simulation(9586001, 0.5, 0.2, 7) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_sir_simulation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_sir_simulation(9586001, 0.5, 0.2, 7) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_site_percolation(3, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_site_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_site_percolation(3, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spanning_tree_count() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_spanning_tree_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spanning_tree_count() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spectral_partition(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_spectral_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spectral_partition(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_embedding() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_structural_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_embedding() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_features() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_structural_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_features() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_holes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_structural_holes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_holes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_targeted_attack(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_targeted_attack' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_targeted_attack(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_tree_properties() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_tree_properties' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_tree_properties() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_vertex_cover' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover_size() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_vertex_cover_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover_size() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_walk_kernel(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_walk_kernel' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_walk_kernel(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_coefficients(1.0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_wavelet_coefficients' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_coefficients(1.0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_energy(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_wavelet_energy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_energy(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wl_features(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_wl_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wl_features(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_strongly_connected_components(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_strongly_connected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_strongly_connected_components(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_triangle_count_typed('W586K', true) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges: pdb_triangle_count_typed' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_triangle_count_typed('W586K', true) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
\connect - :w586_owner
SET search_path = plexaridb, public;
SET client_min_messages = warning;
DROP OWNED BY pdb_test_w586b_rv;
DROP ROLE pdb_test_w586b_rv;
RESET client_min_messages;
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w586b_rv;
CREATE ROLE pdb_test_w586b_rv LOGIN;
ALTER ROLE pdb_test_w586b_rv SET plexaridb.tenant_id = 't1';
SELECT pdb_grant_tenant_access('pdb_test_w586b_rv') IS NOT NULL AS w586_rv_granted;
REVOKE SELECT ON pdb_edges_undirected FROM pdb_test_w586b_rv;
RESET client_min_messages;
\connect - pdb_test_w586b_rv
SET search_path = plexaridb, public;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank(0.85, 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_article_rank' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank(0.85, 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank_stream(0, 0.85) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_article_rank_stream' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank_stream(0, 0.85) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_degree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_avg_degree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_degree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_local_efficiency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_avg_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_local_efficiency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_betti_numbers(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_betti_numbers' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_betti_numbers(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_biconnected_components() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_biconnected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_biconnected_components() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_block_cut_tree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_block_cut_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_block_cut_tree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bond_percolation(3, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_bond_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bond_percolation(3, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_boundary_nodes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_boundary_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_boundary_nodes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bridge_nodes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_bridge_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bridge_nodes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_burt_constraint(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_burt_constraint' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_burt_constraint(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_centralization_report() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_centralization_report' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_centralization_report() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_characteristic_polynomial() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_characteristic_polynomial' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_characteristic_polynomial() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_chromatic_number(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_chromatic_number' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_chromatic_number(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_membership(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_clique_membership' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_membership(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_percolation(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_clique_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_percolation(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_commute_time(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_commute_time' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_commute_time(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_connectivity_summary() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_connectivity_summary' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_connectivity_summary() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_core_periphery' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery_quality() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_core_periphery_quality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery_quality() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_count_squares() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_count_squares' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_count_squares() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_assortativity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_degree_assortativity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_assortativity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_cdf() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_degree_cdf' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_cdf() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_centralization() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_degree_centralization' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_centralization() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_correlation() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_degree_correlation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_correlation() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_entropy() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_degree_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_entropy() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_moments() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_degree_moments' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_moments() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_diffusion_distance(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_diffusion_distance' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_diffusion_distance(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_distance_distribution(100) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_distance_distribution' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_distance_distribution(100) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_dominating_set' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set_size() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_dominating_set_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set_size() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eccentricity(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_eccentricity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eccentricity(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_clustering() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_edge_clustering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_clustering() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_connectivity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_edge_connectivity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_connectivity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_embeddedness() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_edge_embeddedness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_embeddedness() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eigenvector_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_eigenvector_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eigenvector_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_embedding_distortion() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_embedding_distortion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_embedding_distortion() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_face_count() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_face_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_face_count() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fiedler_vector(20) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_fiedler_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fiedler_vector(20) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_find_cliques(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 10) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_find_cliques' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_find_cliques(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 10) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_forman_ricci() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_forman_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_forman_ricci() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fragmentation_curve() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_fragmentation_curve' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fragmentation_curve() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_coloring(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_graph_coloring' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_coloring(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_entropy() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_graph_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_entropy() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_features() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_graph_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_features() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_health() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_graph_health' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_health() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_info() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_graph_info' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_info() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_graph_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition_cut() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_graph_partition_cut' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition_cut() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_degree_vector() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_graphlet_degree_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_degree_vector() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_frequency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_graphlet_frequency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_frequency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_harmonic_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 'both', true) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_harmonic_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_harmonic_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 'both', true) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_heat_diffusion(9586001, 3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_heat_diffusion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_heat_diffusion(9586001, 3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hits(20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_hits' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hits(20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hop_plot(100) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_hop_plot' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hop_plot(100) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_inter_community_edges() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_inter_community_edges' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_inter_community_edges() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_chordal() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_is_chordal' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_chordal() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_tree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_is_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_tree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_katz_centrality(0.1, 1.0, 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_katz_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_katz_centrality(0.1, 1.0, 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_local_efficiency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_local_efficiency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_maximum_clique_size(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_maximum_clique_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_maximum_clique_size(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], ARRAY[1, 1, 1, 2, 3, 2, 2, 4, 4, 5]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_modularity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], ARRAY[1, 1, 1, 2, 3, 2, 2, 4, 4, 5]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity_components() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_modularity_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity_components() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_motif_counts() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_motif_counts' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_motif_counts() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighbor_mixing() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_neighbor_mixing' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighbor_mixing() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_diversity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_neighborhood_diversity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_diversity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_preservation() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_neighborhood_preservation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_preservation() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_profile() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_network_profile' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_profile() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_robustness(0.5) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_network_robustness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_robustness(0.5) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_cooccurrence(1.0, 1.0, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_node2vec_cooccurrence' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_cooccurrence(1.0, 1.0, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_walks(1.0, 1.0, 3, 2, 7) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_node2vec_walks' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_walks(1.0, 1.0, 3, 2, 7) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_embedding(2, 3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_node_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_embedding(2, 3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_vulnerability() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_node_vulnerability' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_vulnerability() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_ollivier_ricci() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_ollivier_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_ollivier_ricci() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_analysis(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_overlap_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_analysis(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_communities(2, 0.5) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_overlap_communities' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_communities(2, 0.5) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_percolation_threshold() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_percolation_threshold' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_percolation_threshold() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_perfect_elimination_ordering() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_perfect_elimination_ordering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_perfect_elimination_ordering() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_periphery_analysis() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_periphery_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_periphery_analysis() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_persistence_diagram() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_persistence_diagram' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_persistence_diagram() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_planarity_test() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_planarity_test' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_planarity_test() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_power_law_fit() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_power_law_fit' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_power_law_fit() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_property_embedding(ARRAY['tenant_id']) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_property_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_property_embedding(ARRAY['tenant_id']) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_coefficient(1) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_rich_club_coefficient' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_coefficient(1) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_spectrum() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_rich_club_spectrum' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_spectrum() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_sir_simulation(9586001, 0.5, 0.2, 7) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_sir_simulation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_sir_simulation(9586001, 0.5, 0.2, 7) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_site_percolation(3, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_site_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_site_percolation(3, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spanning_tree_count() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_spanning_tree_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spanning_tree_count() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spectral_partition(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_spectral_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spectral_partition(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_embedding() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_structural_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_embedding() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_features() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_structural_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_features() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_holes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_structural_holes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_holes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_targeted_attack(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_targeted_attack' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_targeted_attack(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_tree_properties() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_tree_properties' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_tree_properties() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_vertex_cover' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover_size() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_vertex_cover_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover_size() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_walk_kernel(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_walk_kernel' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_walk_kernel(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_coefficients(1.0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_wavelet_coefficients' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_coefficients(1.0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_energy(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_wavelet_energy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_energy(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wl_features(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_wl_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wl_features(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_strongly_connected_components(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_strongly_connected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_strongly_connected_components(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_triangle_count_typed('W586K', true) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_undirected: pdb_triangle_count_typed' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_triangle_count_typed('W586K', true) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
\connect - :w586_owner
SET search_path = plexaridb, public;
SET client_min_messages = warning;
DROP OWNED BY pdb_test_w586b_rv;
DROP ROLE pdb_test_w586b_rv;
RESET client_min_messages;
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w586b_rv;
CREATE ROLE pdb_test_w586b_rv LOGIN;
ALTER ROLE pdb_test_w586b_rv SET plexaridb.tenant_id = 't1';
SELECT pdb_grant_tenant_access('pdb_test_w586b_rv') IS NOT NULL AS w586_rv_granted;
REVOKE SELECT ON pdb_edges_topology FROM pdb_test_w586b_rv;
RESET client_min_messages;
\connect - pdb_test_w586b_rv
SET search_path = plexaridb, public;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank(0.85, 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_article_rank' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank(0.85, 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank_stream(0, 0.85) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_article_rank_stream' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank_stream(0, 0.85) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_degree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_avg_degree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_degree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_local_efficiency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_avg_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_local_efficiency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_betti_numbers(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_betti_numbers' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_betti_numbers(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_biconnected_components() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_biconnected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_biconnected_components() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_block_cut_tree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_block_cut_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_block_cut_tree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bond_percolation(3, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_bond_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bond_percolation(3, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_boundary_nodes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_boundary_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_boundary_nodes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bridge_nodes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_bridge_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bridge_nodes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_burt_constraint(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_burt_constraint' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_burt_constraint(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_centralization_report() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_centralization_report' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_centralization_report() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_characteristic_polynomial() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_characteristic_polynomial' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_characteristic_polynomial() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_chromatic_number(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_chromatic_number' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_chromatic_number(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_membership(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_clique_membership' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_membership(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_percolation(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_clique_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_percolation(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_commute_time(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_commute_time' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_commute_time(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_connectivity_summary() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_connectivity_summary' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_connectivity_summary() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_core_periphery' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery_quality() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_core_periphery_quality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery_quality() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_count_squares() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_count_squares' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_count_squares() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_assortativity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_degree_assortativity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_assortativity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_cdf() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_degree_cdf' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_cdf() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_centralization() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_degree_centralization' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_centralization() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_correlation() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_degree_correlation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_correlation() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_entropy() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_degree_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_entropy() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_moments() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_degree_moments' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_moments() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_diffusion_distance(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_diffusion_distance' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_diffusion_distance(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_distance_distribution(100) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_distance_distribution' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_distance_distribution(100) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_dominating_set' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set_size() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_dominating_set_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set_size() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eccentricity(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_eccentricity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eccentricity(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_clustering() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_edge_clustering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_clustering() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_connectivity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_edge_connectivity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_connectivity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_embeddedness() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_edge_embeddedness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_embeddedness() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eigenvector_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_eigenvector_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eigenvector_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_embedding_distortion() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_embedding_distortion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_embedding_distortion() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_face_count() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_face_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_face_count() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fiedler_vector(20) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_fiedler_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fiedler_vector(20) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_find_cliques(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 10) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_find_cliques' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_find_cliques(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 10) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_forman_ricci() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_forman_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_forman_ricci() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fragmentation_curve() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_fragmentation_curve' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fragmentation_curve() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_coloring(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_graph_coloring' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_coloring(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_entropy() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_graph_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_entropy() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_features() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_graph_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_features() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_health() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_graph_health' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_health() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_info() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_graph_info' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_info() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_graph_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition_cut() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_graph_partition_cut' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition_cut() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_degree_vector() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_graphlet_degree_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_degree_vector() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_frequency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_graphlet_frequency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_frequency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_harmonic_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 'both', true) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_harmonic_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_harmonic_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 'both', true) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_heat_diffusion(9586001, 3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_heat_diffusion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_heat_diffusion(9586001, 3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hits(20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_hits' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hits(20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hop_plot(100) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_hop_plot' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hop_plot(100) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_inter_community_edges() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_inter_community_edges' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_inter_community_edges() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_chordal() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_is_chordal' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_chordal() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_tree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_is_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_tree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_katz_centrality(0.1, 1.0, 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_katz_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_katz_centrality(0.1, 1.0, 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_local_efficiency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_local_efficiency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_maximum_clique_size(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_maximum_clique_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_maximum_clique_size(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], ARRAY[1, 1, 1, 2, 3, 2, 2, 4, 4, 5]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_modularity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], ARRAY[1, 1, 1, 2, 3, 2, 2, 4, 4, 5]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity_components() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_modularity_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity_components() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_motif_counts() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_motif_counts' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_motif_counts() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighbor_mixing() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_neighbor_mixing' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighbor_mixing() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_diversity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_neighborhood_diversity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_diversity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_preservation() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_neighborhood_preservation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_preservation() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_profile() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_network_profile' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_profile() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_robustness(0.5) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_network_robustness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_robustness(0.5) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_cooccurrence(1.0, 1.0, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_node2vec_cooccurrence' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_cooccurrence(1.0, 1.0, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_walks(1.0, 1.0, 3, 2, 7) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_node2vec_walks' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_walks(1.0, 1.0, 3, 2, 7) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_embedding(2, 3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_node_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_embedding(2, 3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_vulnerability() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_node_vulnerability' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_vulnerability() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_ollivier_ricci() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_ollivier_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_ollivier_ricci() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_analysis(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_overlap_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_analysis(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_communities(2, 0.5) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_overlap_communities' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_communities(2, 0.5) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_percolation_threshold() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_percolation_threshold' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_percolation_threshold() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_perfect_elimination_ordering() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_perfect_elimination_ordering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_perfect_elimination_ordering() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_periphery_analysis() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_periphery_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_periphery_analysis() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_persistence_diagram() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_persistence_diagram' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_persistence_diagram() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_planarity_test() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_planarity_test' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_planarity_test() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_power_law_fit() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_power_law_fit' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_power_law_fit() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_property_embedding(ARRAY['tenant_id']) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_property_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_property_embedding(ARRAY['tenant_id']) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_coefficient(1) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_rich_club_coefficient' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_coefficient(1) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_spectrum() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_rich_club_spectrum' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_spectrum() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_sir_simulation(9586001, 0.5, 0.2, 7) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_sir_simulation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_sir_simulation(9586001, 0.5, 0.2, 7) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_site_percolation(3, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_site_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_site_percolation(3, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spanning_tree_count() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_spanning_tree_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spanning_tree_count() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spectral_partition(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_spectral_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spectral_partition(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_embedding() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_structural_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_embedding() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_features() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_structural_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_features() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_holes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_structural_holes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_holes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_targeted_attack(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_targeted_attack' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_targeted_attack(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_tree_properties() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_tree_properties' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_tree_properties() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_vertex_cover' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover_size() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_vertex_cover_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover_size() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_walk_kernel(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_walk_kernel' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_walk_kernel(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_coefficients(1.0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_wavelet_coefficients' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_coefficients(1.0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_energy(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_wavelet_energy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_energy(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wl_features(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_wl_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wl_features(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_strongly_connected_components(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_strongly_connected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_strongly_connected_components(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_triangle_count_typed('W586K', true) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edges_topology: pdb_triangle_count_typed' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_triangle_count_typed('W586K', true) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
\connect - :w586_owner
SET search_path = plexaridb, public;
SET client_min_messages = warning;
DROP OWNED BY pdb_test_w586b_rv;
DROP ROLE pdb_test_w586b_rv;
RESET client_min_messages;
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w586b_rv;
CREATE ROLE pdb_test_w586b_rv LOGIN;
ALTER ROLE pdb_test_w586b_rv SET plexaridb.tenant_id = 't1';
SELECT pdb_grant_tenant_access('pdb_test_w586b_rv') IS NOT NULL AS w586_rv_granted;
REVOKE SELECT ON pdb_edge_payload FROM pdb_test_w586b_rv;
RESET client_min_messages;
\connect - pdb_test_w586b_rv
SET search_path = plexaridb, public;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank(0.85, 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_article_rank' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank(0.85, 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank_stream(0, 0.85) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_article_rank_stream' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank_stream(0, 0.85) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_degree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_avg_degree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_degree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_local_efficiency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_avg_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_local_efficiency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_betti_numbers(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_betti_numbers' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_betti_numbers(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_biconnected_components() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_biconnected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_biconnected_components() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_block_cut_tree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_block_cut_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_block_cut_tree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bond_percolation(3, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_bond_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bond_percolation(3, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_boundary_nodes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_boundary_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_boundary_nodes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bridge_nodes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_bridge_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bridge_nodes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_burt_constraint(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_burt_constraint' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_burt_constraint(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_centralization_report() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_centralization_report' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_centralization_report() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_characteristic_polynomial() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_characteristic_polynomial' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_characteristic_polynomial() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_chromatic_number(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_chromatic_number' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_chromatic_number(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_membership(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_clique_membership' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_membership(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_percolation(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_clique_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_percolation(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_commute_time(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_commute_time' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_commute_time(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_connectivity_summary() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_connectivity_summary' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_connectivity_summary() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_core_periphery' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery_quality() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_core_periphery_quality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery_quality() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_count_squares() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_count_squares' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_count_squares() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_assortativity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_degree_assortativity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_assortativity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_cdf() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_degree_cdf' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_cdf() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_centralization() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_degree_centralization' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_centralization() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_correlation() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_degree_correlation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_correlation() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_entropy() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_degree_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_entropy() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_moments() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_degree_moments' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_moments() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_diffusion_distance(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_diffusion_distance' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_diffusion_distance(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_distance_distribution(100) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_distance_distribution' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_distance_distribution(100) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_dominating_set' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set_size() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_dominating_set_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set_size() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eccentricity(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_eccentricity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eccentricity(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_clustering() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_edge_clustering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_clustering() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_connectivity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_edge_connectivity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_connectivity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_embeddedness() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_edge_embeddedness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_embeddedness() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eigenvector_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_eigenvector_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eigenvector_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_embedding_distortion() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_embedding_distortion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_embedding_distortion() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_face_count() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_face_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_face_count() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fiedler_vector(20) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_fiedler_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fiedler_vector(20) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_find_cliques(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 10) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_find_cliques' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_find_cliques(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 10) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_forman_ricci() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_forman_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_forman_ricci() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fragmentation_curve() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_fragmentation_curve' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fragmentation_curve() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_coloring(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_graph_coloring' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_coloring(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_entropy() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_graph_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_entropy() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_features() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_graph_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_features() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_health() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_graph_health' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_health() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_info() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_graph_info' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_info() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_graph_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition_cut() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_graph_partition_cut' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition_cut() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_degree_vector() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_graphlet_degree_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_degree_vector() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_frequency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_graphlet_frequency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_frequency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_harmonic_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 'both', true) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_harmonic_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_harmonic_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 'both', true) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_heat_diffusion(9586001, 3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_heat_diffusion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_heat_diffusion(9586001, 3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hits(20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_hits' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hits(20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hop_plot(100) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_hop_plot' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hop_plot(100) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_inter_community_edges() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_inter_community_edges' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_inter_community_edges() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_chordal() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_is_chordal' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_chordal() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_tree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_is_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_tree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_katz_centrality(0.1, 1.0, 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_katz_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_katz_centrality(0.1, 1.0, 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_local_efficiency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_local_efficiency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_maximum_clique_size(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_maximum_clique_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_maximum_clique_size(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], ARRAY[1, 1, 1, 2, 3, 2, 2, 4, 4, 5]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_modularity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], ARRAY[1, 1, 1, 2, 3, 2, 2, 4, 4, 5]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity_components() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_modularity_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity_components() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_motif_counts() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_motif_counts' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_motif_counts() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighbor_mixing() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_neighbor_mixing' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighbor_mixing() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_diversity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_neighborhood_diversity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_diversity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_preservation() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_neighborhood_preservation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_preservation() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_profile() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_network_profile' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_profile() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_robustness(0.5) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_network_robustness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_robustness(0.5) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_cooccurrence(1.0, 1.0, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_node2vec_cooccurrence' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_cooccurrence(1.0, 1.0, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_walks(1.0, 1.0, 3, 2, 7) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_node2vec_walks' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_walks(1.0, 1.0, 3, 2, 7) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_embedding(2, 3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_node_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_embedding(2, 3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_vulnerability() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_node_vulnerability' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_vulnerability() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_ollivier_ricci() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_ollivier_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_ollivier_ricci() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_analysis(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_overlap_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_analysis(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_communities(2, 0.5) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_overlap_communities' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_communities(2, 0.5) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_percolation_threshold() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_percolation_threshold' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_percolation_threshold() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_perfect_elimination_ordering() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_perfect_elimination_ordering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_perfect_elimination_ordering() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_periphery_analysis() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_periphery_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_periphery_analysis() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_persistence_diagram() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_persistence_diagram' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_persistence_diagram() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_planarity_test() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_planarity_test' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_planarity_test() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_power_law_fit() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_power_law_fit' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_power_law_fit() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_property_embedding(ARRAY['tenant_id']) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_property_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_property_embedding(ARRAY['tenant_id']) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_coefficient(1) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_rich_club_coefficient' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_coefficient(1) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_spectrum() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_rich_club_spectrum' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_spectrum() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_sir_simulation(9586001, 0.5, 0.2, 7) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_sir_simulation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_sir_simulation(9586001, 0.5, 0.2, 7) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_site_percolation(3, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_site_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_site_percolation(3, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spanning_tree_count() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_spanning_tree_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spanning_tree_count() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spectral_partition(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_spectral_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spectral_partition(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_embedding() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_structural_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_embedding() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_features() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_structural_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_features() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_holes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_structural_holes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_holes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_targeted_attack(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_targeted_attack' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_targeted_attack(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_tree_properties() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_tree_properties' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_tree_properties() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_vertex_cover' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover_size() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_vertex_cover_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover_size() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_walk_kernel(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_walk_kernel' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_walk_kernel(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_coefficients(1.0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_wavelet_coefficients' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_coefficients(1.0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_energy(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_wavelet_energy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_energy(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wl_features(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_wl_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wl_features(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_strongly_connected_components(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_strongly_connected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_strongly_connected_components(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_triangle_count_typed('W586K', true) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'without SELECT on pdb_edge_payload: pdb_triangle_count_typed' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_triangle_count_typed('W586K', true) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
\connect - :w586_owner
SET search_path = plexaridb, public;
SET client_min_messages = warning;
DROP OWNED BY pdb_test_w586b_rv;
DROP ROLE pdb_test_w586b_rv;
RESET client_min_messages;
-- the label and edge-type scopes, under the label policies alone
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS w586_rls_off;
SELECT pdb_enable_rls(enforce_tenant := false) IS NOT NULL AS w586_labels_on;
SELECT public.test_store_build() IS NOT NULL AS w586_rebuilt;
RESET client_min_messages;
\connect - pdb_test_w586b_l
SET search_path = plexaridb, public;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank(0.85, 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_article_rank' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank(0.85, 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank_stream(0, 0.85) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_article_rank_stream' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank_stream(0, 0.85) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_degree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_avg_degree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_degree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_local_efficiency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_avg_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_local_efficiency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_betti_numbers(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_betti_numbers' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_betti_numbers(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_biconnected_components() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_biconnected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_biconnected_components() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_block_cut_tree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_block_cut_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_block_cut_tree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bond_percolation(3, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_bond_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bond_percolation(3, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_boundary_nodes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_boundary_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_boundary_nodes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bridge_nodes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_bridge_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bridge_nodes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_burt_constraint(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_burt_constraint' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_burt_constraint(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_centralization_report() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_centralization_report' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_centralization_report() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_characteristic_polynomial() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_characteristic_polynomial' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_characteristic_polynomial() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_chromatic_number(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_chromatic_number' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_chromatic_number(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_membership(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_clique_membership' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_membership(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_percolation(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_clique_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_percolation(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_commute_time(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_commute_time' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_commute_time(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_connectivity_summary() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_connectivity_summary' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_connectivity_summary() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_core_periphery' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery_quality() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_core_periphery_quality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery_quality() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_count_squares() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_count_squares' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_count_squares() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_assortativity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_degree_assortativity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_assortativity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_cdf() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_degree_cdf' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_cdf() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_centralization() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_degree_centralization' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_centralization() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_correlation() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_degree_correlation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_correlation() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_entropy() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_degree_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_entropy() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_moments() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_degree_moments' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_moments() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_diffusion_distance(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_diffusion_distance' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_diffusion_distance(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_distance_distribution(100) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_distance_distribution' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_distance_distribution(100) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_dominating_set' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set_size() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_dominating_set_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set_size() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eccentricity(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_eccentricity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eccentricity(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_clustering() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_edge_clustering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_clustering() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_connectivity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_edge_connectivity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_connectivity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_embeddedness() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_edge_embeddedness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_embeddedness() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eigenvector_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_eigenvector_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eigenvector_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_embedding_distortion() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_embedding_distortion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_embedding_distortion() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_face_count() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_face_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_face_count() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fiedler_vector(20) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_fiedler_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fiedler_vector(20) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_find_cliques(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 10) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_find_cliques' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_find_cliques(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 10) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_forman_ricci() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_forman_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_forman_ricci() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fragmentation_curve() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_fragmentation_curve' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fragmentation_curve() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_coloring(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_graph_coloring' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_coloring(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_entropy() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_graph_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_entropy() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_features() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_graph_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_features() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_health() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_graph_health' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_health() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_info() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_graph_info' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_info() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_graph_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition_cut() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_graph_partition_cut' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition_cut() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_degree_vector() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_graphlet_degree_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_degree_vector() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_frequency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_graphlet_frequency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_frequency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_harmonic_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 'both', true) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_harmonic_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_harmonic_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 'both', true) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_heat_diffusion(9586001, 3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_heat_diffusion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_heat_diffusion(9586001, 3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hits(20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_hits' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hits(20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hop_plot(100) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_hop_plot' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hop_plot(100) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_inter_community_edges() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_inter_community_edges' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_inter_community_edges() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_chordal() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_is_chordal' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_chordal() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_tree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_is_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_tree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_katz_centrality(0.1, 1.0, 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_katz_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_katz_centrality(0.1, 1.0, 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_local_efficiency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_local_efficiency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_maximum_clique_size(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_maximum_clique_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_maximum_clique_size(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], ARRAY[1, 1, 1, 2, 3, 2, 2, 4, 4, 5]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_modularity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], ARRAY[1, 1, 1, 2, 3, 2, 2, 4, 4, 5]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity_components() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_modularity_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity_components() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_motif_counts() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_motif_counts' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_motif_counts() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighbor_mixing() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_neighbor_mixing' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighbor_mixing() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_diversity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_neighborhood_diversity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_diversity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_preservation() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_neighborhood_preservation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_preservation() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_profile() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_network_profile' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_profile() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_robustness(0.5) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_network_robustness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_robustness(0.5) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_cooccurrence(1.0, 1.0, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_node2vec_cooccurrence' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_cooccurrence(1.0, 1.0, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_walks(1.0, 1.0, 3, 2, 7) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_node2vec_walks' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_walks(1.0, 1.0, 3, 2, 7) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_embedding(2, 3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_node_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_embedding(2, 3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_vulnerability() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_node_vulnerability' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_vulnerability() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_ollivier_ricci() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_ollivier_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_ollivier_ricci() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_analysis(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_overlap_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_analysis(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_communities(2, 0.5) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_overlap_communities' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_communities(2, 0.5) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_percolation_threshold() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_percolation_threshold' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_percolation_threshold() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_perfect_elimination_ordering() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_perfect_elimination_ordering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_perfect_elimination_ordering() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_periphery_analysis() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_periphery_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_periphery_analysis() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_persistence_diagram() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_persistence_diagram' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_persistence_diagram() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_planarity_test() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_planarity_test' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_planarity_test() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_power_law_fit() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_power_law_fit' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_power_law_fit() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_property_embedding(ARRAY['tenant_id']) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_property_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_property_embedding(ARRAY['tenant_id']) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_coefficient(1) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_rich_club_coefficient' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_coefficient(1) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_spectrum() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_rich_club_spectrum' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_spectrum() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_sir_simulation(9586001, 0.5, 0.2, 7) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_sir_simulation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_sir_simulation(9586001, 0.5, 0.2, 7) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_site_percolation(3, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_site_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_site_percolation(3, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spanning_tree_count() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_spanning_tree_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spanning_tree_count() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spectral_partition(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_spectral_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spectral_partition(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_embedding() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_structural_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_embedding() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_features() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_structural_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_features() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_holes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_structural_holes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_holes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_targeted_attack(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_targeted_attack' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_targeted_attack(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_tree_properties() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_tree_properties' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_tree_properties() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_vertex_cover' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover_size() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_vertex_cover_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover_size() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_walk_kernel(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_walk_kernel' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_walk_kernel(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_coefficients(1.0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_wavelet_coefficients' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_coefficients(1.0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_energy(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_wavelet_energy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_energy(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wl_features(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_wl_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wl_features(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_strongly_connected_components(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_strongly_connected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_strongly_connected_components(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_triangle_count_typed('W586K', true) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'labels W586A: pdb_triangle_count_typed' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_triangle_count_typed('W586K', true) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
\connect - pdb_test_w586b_e
SET search_path = plexaridb, public;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank(0.85, 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_article_rank' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank(0.85, 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank_stream(0, 0.85) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_article_rank_stream' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank_stream(0, 0.85) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_degree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_avg_degree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_degree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_local_efficiency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_avg_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_local_efficiency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_betti_numbers(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_betti_numbers' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_betti_numbers(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_biconnected_components() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_biconnected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_biconnected_components() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_block_cut_tree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_block_cut_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_block_cut_tree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bond_percolation(3, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_bond_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bond_percolation(3, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_boundary_nodes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_boundary_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_boundary_nodes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bridge_nodes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_bridge_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bridge_nodes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_burt_constraint(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_burt_constraint' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_burt_constraint(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_centralization_report() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_centralization_report' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_centralization_report() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_characteristic_polynomial() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_characteristic_polynomial' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_characteristic_polynomial() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_chromatic_number(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_chromatic_number' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_chromatic_number(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_membership(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_clique_membership' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_membership(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_percolation(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_clique_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_percolation(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_commute_time(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_commute_time' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_commute_time(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_connectivity_summary() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_connectivity_summary' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_connectivity_summary() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_core_periphery' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery_quality() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_core_periphery_quality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery_quality() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_count_squares() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_count_squares' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_count_squares() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_assortativity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_degree_assortativity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_assortativity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_cdf() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_degree_cdf' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_cdf() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_centralization() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_degree_centralization' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_centralization() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_correlation() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_degree_correlation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_correlation() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_entropy() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_degree_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_entropy() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_moments() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_degree_moments' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_moments() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_diffusion_distance(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_diffusion_distance' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_diffusion_distance(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_distance_distribution(100) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_distance_distribution' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_distance_distribution(100) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_dominating_set' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set_size() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_dominating_set_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set_size() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eccentricity(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_eccentricity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eccentricity(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_clustering() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_edge_clustering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_clustering() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_connectivity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_edge_connectivity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_connectivity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_embeddedness() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_edge_embeddedness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_embeddedness() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eigenvector_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_eigenvector_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eigenvector_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_embedding_distortion() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_embedding_distortion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_embedding_distortion() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_face_count() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_face_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_face_count() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fiedler_vector(20) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_fiedler_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fiedler_vector(20) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_find_cliques(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 10) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_find_cliques' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_find_cliques(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 10) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_forman_ricci() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_forman_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_forman_ricci() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fragmentation_curve() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_fragmentation_curve' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fragmentation_curve() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_coloring(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_graph_coloring' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_coloring(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_entropy() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_graph_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_entropy() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_features() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_graph_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_features() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_health() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_graph_health' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_health() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_info() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_graph_info' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_info() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_graph_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition_cut() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_graph_partition_cut' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition_cut() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_degree_vector() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_graphlet_degree_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_degree_vector() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_frequency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_graphlet_frequency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_frequency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_harmonic_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 'both', true) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_harmonic_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_harmonic_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 'both', true) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_heat_diffusion(9586001, 3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_heat_diffusion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_heat_diffusion(9586001, 3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hits(20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_hits' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hits(20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hop_plot(100) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_hop_plot' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hop_plot(100) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_inter_community_edges() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_inter_community_edges' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_inter_community_edges() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_chordal() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_is_chordal' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_chordal() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_tree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_is_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_tree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_katz_centrality(0.1, 1.0, 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_katz_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_katz_centrality(0.1, 1.0, 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_local_efficiency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_local_efficiency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_maximum_clique_size(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_maximum_clique_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_maximum_clique_size(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], ARRAY[1, 1, 1, 2, 3, 2, 2, 4, 4, 5]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_modularity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], ARRAY[1, 1, 1, 2, 3, 2, 2, 4, 4, 5]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity_components() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_modularity_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity_components() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_motif_counts() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_motif_counts' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_motif_counts() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighbor_mixing() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_neighbor_mixing' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighbor_mixing() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_diversity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_neighborhood_diversity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_diversity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_preservation() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_neighborhood_preservation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_preservation() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_profile() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_network_profile' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_profile() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_robustness(0.5) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_network_robustness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_robustness(0.5) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_cooccurrence(1.0, 1.0, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_node2vec_cooccurrence' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_cooccurrence(1.0, 1.0, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_walks(1.0, 1.0, 3, 2, 7) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_node2vec_walks' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_walks(1.0, 1.0, 3, 2, 7) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_embedding(2, 3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_node_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_embedding(2, 3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_vulnerability() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_node_vulnerability' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_vulnerability() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_ollivier_ricci() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_ollivier_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_ollivier_ricci() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_analysis(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_overlap_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_analysis(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_communities(2, 0.5) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_overlap_communities' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_communities(2, 0.5) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_percolation_threshold() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_percolation_threshold' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_percolation_threshold() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_perfect_elimination_ordering() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_perfect_elimination_ordering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_perfect_elimination_ordering() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_periphery_analysis() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_periphery_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_periphery_analysis() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_persistence_diagram() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_persistence_diagram' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_persistence_diagram() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_planarity_test() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_planarity_test' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_planarity_test() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_power_law_fit() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_power_law_fit' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_power_law_fit() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_property_embedding(ARRAY['tenant_id']) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_property_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_property_embedding(ARRAY['tenant_id']) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_coefficient(1) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_rich_club_coefficient' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_coefficient(1) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_spectrum() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_rich_club_spectrum' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_spectrum() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_sir_simulation(9586001, 0.5, 0.2, 7) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_sir_simulation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_sir_simulation(9586001, 0.5, 0.2, 7) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_site_percolation(3, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_site_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_site_percolation(3, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spanning_tree_count() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_spanning_tree_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spanning_tree_count() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spectral_partition(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_spectral_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spectral_partition(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_embedding() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_structural_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_embedding() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_features() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_structural_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_features() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_holes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_structural_holes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_holes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_targeted_attack(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_targeted_attack' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_targeted_attack(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_tree_properties() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_tree_properties' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_tree_properties() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_vertex_cover' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover_size() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_vertex_cover_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover_size() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_walk_kernel(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_walk_kernel' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_walk_kernel(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_coefficients(1.0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_wavelet_coefficients' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_coefficients(1.0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_energy(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_wavelet_energy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_energy(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wl_features(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_wl_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wl_features(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_strongly_connected_components(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_strongly_connected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_strongly_connected_components(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_triangle_count_typed('W586K', true) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'edge type W586K: pdb_triangle_count_typed' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_triangle_count_typed('W586K', true) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
\connect - pdb_test_w586b_all
SET search_path = plexaridb, public;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank(0.85, 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_article_rank' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank(0.85, 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank_stream(0, 0.85) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_article_rank_stream' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank_stream(0, 0.85) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_degree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_avg_degree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_degree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_local_efficiency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_avg_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_local_efficiency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_betti_numbers(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_betti_numbers' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_betti_numbers(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_biconnected_components() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_biconnected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_biconnected_components() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_block_cut_tree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_block_cut_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_block_cut_tree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bond_percolation(3, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_bond_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bond_percolation(3, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_boundary_nodes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_boundary_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_boundary_nodes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bridge_nodes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_bridge_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bridge_nodes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_burt_constraint(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_burt_constraint' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_burt_constraint(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_centralization_report() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_centralization_report' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_centralization_report() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_characteristic_polynomial() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_characteristic_polynomial' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_characteristic_polynomial() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_chromatic_number(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_chromatic_number' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_chromatic_number(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_membership(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_clique_membership' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_membership(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_percolation(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_clique_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_percolation(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_commute_time(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_commute_time' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_commute_time(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_connectivity_summary() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_connectivity_summary' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_connectivity_summary() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_core_periphery' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery_quality() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_core_periphery_quality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery_quality() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_count_squares() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_count_squares' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_count_squares() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_assortativity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_degree_assortativity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_assortativity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_cdf() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_degree_cdf' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_cdf() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_centralization() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_degree_centralization' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_centralization() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_correlation() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_degree_correlation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_correlation() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_entropy() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_degree_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_entropy() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_moments() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_degree_moments' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_moments() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_diffusion_distance(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_diffusion_distance' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_diffusion_distance(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_distance_distribution(100) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_distance_distribution' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_distance_distribution(100) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_dominating_set' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set_size() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_dominating_set_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set_size() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eccentricity(9586001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_eccentricity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eccentricity(9586001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_clustering() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_edge_clustering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_clustering() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_connectivity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_edge_connectivity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_connectivity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_embeddedness() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_edge_embeddedness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_embeddedness() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eigenvector_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_eigenvector_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eigenvector_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_embedding_distortion() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_embedding_distortion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_embedding_distortion() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_face_count() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_face_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_face_count() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fiedler_vector(20) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_fiedler_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fiedler_vector(20) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_find_cliques(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 10) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_find_cliques' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_find_cliques(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 10) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_forman_ricci() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_forman_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_forman_ricci() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fragmentation_curve() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_fragmentation_curve' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fragmentation_curve() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_coloring(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_graph_coloring' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_coloring(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_entropy() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_graph_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_entropy() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_features() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_graph_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_features() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_health() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_graph_health' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_health() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_info() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_graph_info' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_info() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_graph_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition_cut() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_graph_partition_cut' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition_cut() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_degree_vector() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_graphlet_degree_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_degree_vector() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_frequency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_graphlet_frequency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_frequency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_harmonic_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 'both', true) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_harmonic_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_harmonic_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 'both', true) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_heat_diffusion(9586001, 3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_heat_diffusion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_heat_diffusion(9586001, 3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hits(20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_hits' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hits(20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hop_plot(100) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_hop_plot' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hop_plot(100) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_inter_community_edges() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_inter_community_edges' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_inter_community_edges() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_chordal() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_is_chordal' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_chordal() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_tree() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_is_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_tree() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_katz_centrality(0.1, 1.0, 20, 0.000001) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_katz_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_katz_centrality(0.1, 1.0, 20, 0.000001) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_local_efficiency() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_local_efficiency() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_maximum_clique_size(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_maximum_clique_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_maximum_clique_size(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], ARRAY[1, 1, 1, 2, 3, 2, 2, 4, 4, 5]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_modularity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], ARRAY[1, 1, 1, 2, 3, 2, 2, 4, 4, 5]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity_components() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_modularity_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity_components() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_motif_counts() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_motif_counts' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_motif_counts() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighbor_mixing() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_neighbor_mixing' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighbor_mixing() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_diversity() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_neighborhood_diversity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_diversity() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_preservation() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_neighborhood_preservation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_preservation() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_profile() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_network_profile' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_profile() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_robustness(0.5) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_network_robustness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_robustness(0.5) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_cooccurrence(1.0, 1.0, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_node2vec_cooccurrence' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_cooccurrence(1.0, 1.0, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_walks(1.0, 1.0, 3, 2, 7) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_node2vec_walks' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_walks(1.0, 1.0, 3, 2, 7) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_embedding(2, 3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_node_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_embedding(2, 3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_vulnerability() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_node_vulnerability' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_vulnerability() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_ollivier_ricci() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_ollivier_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_ollivier_ricci() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_analysis(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_overlap_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_analysis(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_communities(2, 0.5) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_overlap_communities' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_communities(2, 0.5) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_percolation_threshold() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_percolation_threshold' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_percolation_threshold() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_perfect_elimination_ordering() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_perfect_elimination_ordering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_perfect_elimination_ordering() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_periphery_analysis() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_periphery_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_periphery_analysis() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_persistence_diagram() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_persistence_diagram' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_persistence_diagram() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_planarity_test() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_planarity_test' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_planarity_test() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_power_law_fit() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_power_law_fit' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_power_law_fit() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_property_embedding(ARRAY['tenant_id']) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_property_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_property_embedding(ARRAY['tenant_id']) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_coefficient(1) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_rich_club_coefficient' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_coefficient(1) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_spectrum() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_rich_club_spectrum' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_spectrum() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_sir_simulation(9586001, 0.5, 0.2, 7) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_sir_simulation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_sir_simulation(9586001, 0.5, 0.2, 7) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_site_percolation(3, 2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_site_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_site_percolation(3, 2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spanning_tree_count() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_spanning_tree_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spanning_tree_count() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spectral_partition(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_spectral_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spectral_partition(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_embedding() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_structural_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_embedding() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_features() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_structural_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_features() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_holes() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_structural_holes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_holes() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_targeted_attack(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_targeted_attack' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_targeted_attack(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_tree_properties() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_tree_properties' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_tree_properties() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_vertex_cover' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover_size() t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_vertex_cover_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover_size() t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_walk_kernel(3) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_walk_kernel' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_walk_kernel(3) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_coefficients(1.0) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_wavelet_coefficients' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_coefficients(1.0) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_energy(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_wavelet_energy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_energy(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wl_features(2) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_wl_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wl_features(2) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_strongly_connected_components(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_strongly_connected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_strongly_connected_components(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint AS c0 \gset
SELECT public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_triangle_count_typed('W586K', true) t$q$, true) AS a_store \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_algorithms_any')::bigint - :c0 AS cd \gset
SELECT 'every label: pdb_triangle_count_typed' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_triangle_count_typed('W586K', true) t$q$, false) = :'a_store' AS store_agrees, :cd > 0 AS store_served, md5(:'a_store') AS answer_md5;
-- the same role's SQL form against the owner's answer, which the store
-- gives on its unrestricted path: the role sees every node and relationship,
-- so the two read one graph and must agree
SELECT 'SQL form against the owner: pdb_article_rank' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank(0.85, 20, 0.000001) t$q$, false) = :'o_0' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_article_rank_stream' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_article_rank_stream(0, 0.85) t$q$, false) = :'o_1' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_avg_degree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_degree() t$q$, false) = :'o_2' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_avg_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_avg_local_efficiency() t$q$, false) = :'o_3' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_betti_numbers' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_betti_numbers(3) t$q$, false) = :'o_4' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_biconnected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_biconnected_components() t$q$, false) = :'o_5' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_block_cut_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_block_cut_tree() t$q$, false) = :'o_6' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_bond_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bond_percolation(3, 2) t$q$, false) = :'o_7' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_boundary_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_boundary_nodes() t$q$, false) = :'o_8' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_bridge_nodes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_bridge_nodes() t$q$, false) = :'o_9' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_burt_constraint' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_burt_constraint(9586001) t$q$, false) = :'o_10' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_centralization_report' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_centralization_report() t$q$, false) = :'o_11' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_characteristic_polynomial' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_characteristic_polynomial() t$q$, false) = :'o_12' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_chromatic_number' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_chromatic_number(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'o_13' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_clique_membership' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_membership(3) t$q$, false) = :'o_14' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_clique_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_clique_percolation(3) t$q$, false) = :'o_15' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_commute_time' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_commute_time(9586001) t$q$, false) = :'o_16' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_connectivity_summary' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_connectivity_summary() t$q$, false) = :'o_17' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_core_periphery' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery() t$q$, false) = :'o_18' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_core_periphery_quality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_core_periphery_quality() t$q$, false) = :'o_19' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_count_squares' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_count_squares() t$q$, false) = :'o_20' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_degree_assortativity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_assortativity() t$q$, false) = :'o_21' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_degree_cdf' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_cdf() t$q$, false) = :'o_22' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_degree_centralization' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_centralization() t$q$, false) = :'o_23' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_degree_correlation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_correlation() t$q$, false) = :'o_24' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_degree_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_entropy() t$q$, false) = :'o_25' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_degree_moments' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_degree_moments() t$q$, false) = :'o_26' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_diffusion_distance' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_diffusion_distance(9586001) t$q$, false) = :'o_27' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_distance_distribution' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_distance_distribution(100) t$q$, false) = :'o_28' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_dominating_set' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set() t$q$, false) = :'o_29' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_dominating_set_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_dominating_set_size() t$q$, false) = :'o_30' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_eccentricity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eccentricity(9586001) t$q$, false) = :'o_31' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_edge_clustering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_clustering() t$q$, false) = :'o_32' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_edge_connectivity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_connectivity() t$q$, false) = :'o_33' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_edge_embeddedness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_edge_embeddedness() t$q$, false) = :'o_34' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_eigenvector_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_eigenvector_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 20, 0.000001) t$q$, false) = :'o_35' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_embedding_distortion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_embedding_distortion() t$q$, false) = :'o_36' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_face_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_face_count() t$q$, false) = :'o_37' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_fiedler_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fiedler_vector(20) t$q$, false) = :'o_38' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_find_cliques' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_find_cliques(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 10) t$q$, false) = :'o_39' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_forman_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_forman_ricci() t$q$, false) = :'o_40' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_fragmentation_curve' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_fragmentation_curve() t$q$, false) = :'o_41' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_graph_coloring' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_coloring(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'o_42' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_graph_entropy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_entropy() t$q$, false) = :'o_43' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_graph_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_features() t$q$, false) = :'o_44' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_graph_health' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_health() t$q$, false) = :'o_45' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_graph_info' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_info() t$q$, false) = :'o_46' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_graph_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition() t$q$, false) = :'o_47' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_graph_partition_cut' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graph_partition_cut() t$q$, false) = :'o_48' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_graphlet_degree_vector' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_degree_vector() t$q$, false) = :'o_49' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_graphlet_frequency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_graphlet_frequency() t$q$, false) = :'o_50' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_harmonic_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_harmonic_centrality(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], 'both', true) t$q$, false) = :'o_51' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_heat_diffusion' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_heat_diffusion(9586001, 3) t$q$, false) = :'o_52' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_hits' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hits(20, 0.000001) t$q$, false) = :'o_53' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_hop_plot' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_hop_plot(100) t$q$, false) = :'o_54' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_inter_community_edges' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_inter_community_edges() t$q$, false) = :'o_55' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_is_chordal' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_chordal() t$q$, false) = :'o_56' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_is_tree' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_is_tree() t$q$, false) = :'o_57' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_katz_centrality' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_katz_centrality(0.1, 1.0, 20, 0.000001) t$q$, false) = :'o_58' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_local_efficiency' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_local_efficiency() t$q$, false) = :'o_59' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_maximum_clique_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_maximum_clique_size(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'o_60' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_modularity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099], ARRAY[1, 1, 1, 2, 3, 2, 2, 4, 4, 5]) t$q$, false) = :'o_61' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_modularity_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_modularity_components() t$q$, false) = :'o_62' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_motif_counts' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_motif_counts() t$q$, false) = :'o_63' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_neighbor_mixing' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighbor_mixing() t$q$, false) = :'o_64' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_neighborhood_diversity' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_diversity() t$q$, false) = :'o_65' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_neighborhood_preservation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_neighborhood_preservation() t$q$, false) = :'o_66' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_network_profile' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_profile() t$q$, false) = :'o_67' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_network_robustness' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_network_robustness(0.5) t$q$, false) = :'o_68' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_node2vec_cooccurrence' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_cooccurrence(1.0, 1.0, 2) t$q$, false) = :'o_69' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_node2vec_walks' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node2vec_walks(1.0, 1.0, 3, 2, 7) t$q$, false) = :'o_70' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_node_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_embedding(2, 3) t$q$, false) = :'o_71' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_node_vulnerability' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_node_vulnerability() t$q$, false) = :'o_72' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_ollivier_ricci' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_ollivier_ricci() t$q$, false) = :'o_73' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_overlap_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_analysis(2) t$q$, false) = :'o_74' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_overlap_communities' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_overlap_communities(2, 0.5) t$q$, false) = :'o_75' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_percolation_threshold' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_percolation_threshold() t$q$, false) = :'o_76' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_perfect_elimination_ordering' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_perfect_elimination_ordering() t$q$, false) = :'o_77' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_periphery_analysis' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_periphery_analysis() t$q$, false) = :'o_78' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_persistence_diagram' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_persistence_diagram() t$q$, false) = :'o_79' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_planarity_test' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_planarity_test() t$q$, false) = :'o_80' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_power_law_fit' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_power_law_fit() t$q$, false) = :'o_81' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_property_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_property_embedding(ARRAY['tenant_id']) t$q$, false) = :'o_82' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_rich_club_coefficient' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_coefficient(1) t$q$, false) = :'o_83' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_rich_club_spectrum' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_rich_club_spectrum() t$q$, false) = :'o_84' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_sir_simulation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_sir_simulation(9586001, 0.5, 0.2, 7) t$q$, false) = :'o_85' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_site_percolation' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_site_percolation(3, 2) t$q$, false) = :'o_86' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_spanning_tree_count' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spanning_tree_count() t$q$, false) = :'o_87' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_spectral_partition' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_spectral_partition(2) t$q$, false) = :'o_88' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_structural_embedding' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_embedding() t$q$, false) = :'o_89' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_structural_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_features() t$q$, false) = :'o_90' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_structural_holes' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_structural_holes() t$q$, false) = :'o_91' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_targeted_attack' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_targeted_attack(2) t$q$, false) = :'o_92' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_tree_properties' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_tree_properties() t$q$, false) = :'o_93' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_vertex_cover' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover() t$q$, false) = :'o_94' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_vertex_cover_size' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_vertex_cover_size() t$q$, false) = :'o_95' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_walk_kernel' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_walk_kernel(3) t$q$, false) = :'o_96' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_wavelet_coefficients' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_coefficients(1.0) t$q$, false) = :'o_97' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_wavelet_energy' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wavelet_energy(2) t$q$, false) = :'o_98' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_wl_features' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_wl_features(2) t$q$, false) = :'o_99' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_strongly_connected_components' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_strongly_connected_components(ARRAY[9586001, 9586002, 9586003, 9586004, 9586005, 9586006, 9586007, 9586011, 9586012, 9586099]) t$q$, false) = :'o_100' AS agrees_with_owner;
SELECT 'SQL form against the owner: pdb_triangle_count_typed' AS w586_algorithm, public.w586_run($q$SELECT coalesce(string_agg(t::text, ' ' ORDER BY t::text), '-') FROM pdb_triangle_count_typed('W586K', true) t$q$, false) = :'o_101' AS agrees_with_owner;
\connect - :w586_owner
SET search_path = plexaridb, public;
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS w586_rls_off_again;
DELETE FROM pdb_edges WHERE edge_id BETWEEN 9586100 AND 9586199;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 9586001 AND 9586099;
-- The warning fires on a disagreement: one query whose answer differs
-- between its two runs.
SELECT public.w586_run($q$SELECT CASE WHEN current_setting('plexaridb.store_row_filter') = 'on' THEN 'filtered' ELSE 'unfiltered' END$q$, true) AS w664_forced_store;
SELECT public.w586_run($q$SELECT CASE WHEN current_setting('plexaridb.store_row_filter') = 'on' THEN 'filtered' ELSE 'unfiltered' END$q$, false) AS w664_forced_sql_form;
DROP FUNCTION public.w586_run(text, boolean);
DROP OWNED BY pdb_test_w586b_t, pdb_test_w586b_l, pdb_test_w586b_e, pdb_test_w586b_all;
DROP ROLE pdb_test_w586b_t, pdb_test_w586b_l, pdb_test_w586b_e, pdb_test_w586b_all;
RESET client_min_messages;
