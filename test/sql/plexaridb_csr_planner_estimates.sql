-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ==============================================================================
-- Graph-store traversal row estimates come from the arguments, not a constant
-- ==============================================================================
-- pdb_friends_within is a set-returning function.  Without an estimate
-- PostgreSQL assumes 1000 rows regardless of arguments -- far HIGH at depth 1
-- and far LOW at depth 2 on a social graph.  The cost does not land in the
-- function (the walk itself is cheap); it lands in the join ABOVE it, which
-- plans against the wrong cardinality and picks a nested loop with a join
-- filter that discards nearly every row it builds (a two-hop friends
-- traversal joined to pdb_edges has this shape).
--
-- One constant cannot serve every call site: a flat ROWS that plans one
-- depth-2 query well misplans another.  pdb_friends_within_support
-- estimates per call.
--
-- THE MODEL.  Two-hop reach on a skewed graph scales with the degree
-- SECOND moment, not the mean:
--
--     z1 = E[k];  b = E[k^2]/E[k] - 1;  z_i = b * z_(i-1)
--
-- The estimate is an EXPECTATION over seed nodes, so it predicts the MEAN
-- reach.  On a power-law graph the median seed is low-degree and reaches far
-- less than the mean; that is accepted, because under-estimating is the
-- direction that causes the nested-loop blowup.
--
-- These assertions are on the PLAN, never on wall-clock, so they hold across
-- hardware.
-- ==============================================================================

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET client_min_messages = notice;

-- ------------------------------------------------------------------------------
-- Fixture: deliberate degree skew.
--
-- Six hubs in a chain, each with 100 leaves.  A UNIFORM-degree fixture would
-- pass with the mean-degree model this test exists to reject, so the
-- skew is the point: E[k] = 1.34 while E[k^2]/E[k] = 51.8.
-- V36 label and the 936xxx/937xxx/938xxx id blocks are this test's own.
-- ------------------------------------------------------------------------------
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 936000+g, 'V36Node', ARRAY['V36Node'], '{}'::jsonb
FROM generate_series(1,900) g;

-- chain the six hubs: 1-2-3-4-5-6
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 937000+g, 936000+g, 936000+g+1, 'V36Knows' FROM generate_series(1,5) g;

-- each hub gets 100 leaves
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 938000+g, 936000+((g-1)/100+1), 936100+g, 'V36Knows'
FROM generate_series(1,600) g;

SELECT public.test_store_build() AS csr_built;

-- ------------------------------------------------------------------------------
-- The estimate VARIES with max_depth.
--
-- A ROWS clause cannot satisfy this assertion: a constant is identical at
-- every depth by construction.  The store must be mapped in this backend
-- first, or the estimator returns no estimate -- see that case at the end
-- of this file.
-- ------------------------------------------------------------------------------
SELECT count(*) > 0 AS store_warmed
FROM pdb_friends_within(936001, 1, 'V36Knows');

CREATE OR REPLACE FUNCTION pg_temp.v36_est(depth int) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE j json;
BEGIN
    EXECUTE format('EXPLAIN (FORMAT JSON) SELECT * FROM '
                   'pdb_friends_within(936001, %s, ''V36Knows'')', depth) INTO j;
    RETURN (j->0->'Plan'->>'Plan Rows')::bigint;
END $$;

SELECT pg_temp.v36_est(1) < pg_temp.v36_est(2) AS depth2_estimate_exceeds_depth1,
       pg_temp.v36_est(2) < pg_temp.v36_est(3) AS depth3_estimate_exceeds_depth2;

-- No depth shares the set-returning default, which is what "varies with
-- max_depth" has to mean in practice.
SELECT pg_temp.v36_est(1) <> 1000
   AND pg_temp.v36_est(2) <> 1000
   AND pg_temp.v36_est(3) <> 1000 AS no_depth_uses_the_srf_default;

-- ------------------------------------------------------------------------------
-- The estimate accounts for degree SKEW.
--
-- The rejected model is sum(E[k]^i).  On this fixture E[k] = 1.34, so it
-- predicts 1.3 / 3.1 / 5.5 rows at depths 1/2/3 -- against a measured mean
-- reach of 1.3 / 69.6 / 182.5.  Asserting the depth-2 estimate clears 10
-- fails the mean-degree model (3.1) while passing the skew-aware one (69.6).
-- ------------------------------------------------------------------------------
SELECT pg_temp.v36_est(2) > 10 AS depth2_estimate_rejects_mean_degree_model;

-- Accuracy against the measured mean reach over every seed in the fixture.
-- Bounded factor, not equality: the model is an expectation and depth 3
-- over-counts because the model does not account for revisiting.
CREATE OR REPLACE FUNCTION pg_temp.v36_mean_reach(depth int) RETURNS numeric
LANGUAGE sql AS $$
    SELECT round(avg(c)::numeric, 1) FROM (
        SELECT (SELECT count(*) FROM pdb_friends_within(n.node_id, depth, 'V36Knows')) AS c
        FROM pdb_nodes n WHERE n.node_type = 'V36Node'
    ) s;
$$;

-- Depths 1 and 2 -- the depths the model is held to -- land within 2x of the mean.
SELECT pg_temp.v36_est(1) BETWEEN pg_temp.v36_mean_reach(1)/2 AND pg_temp.v36_mean_reach(1)*2 + 1
       AS depth1_within_2x_of_mean_reach,
       pg_temp.v36_est(2) BETWEEN pg_temp.v36_mean_reach(2)/2 AND pg_temp.v36_mean_reach(2)*2 + 1
       AS depth2_within_2x_of_mean_reach;

-- Depth 3 over-estimates, and that is the SAFE direction: erring high pushes
-- the planner toward hash joins.  Pinned so the model cannot silently start
-- erring LOW, which is the failure this test exists to prevent.
SELECT pg_temp.v36_est(3) >= pg_temp.v36_mean_reach(3) AS depth3_errs_high_not_low;

-- ------------------------------------------------------------------------------
-- A traversal joined to pdb_edges does not get a wasteful nested loop.
--
-- The query below joins a two-hop traversal against pdb_edges; misestimated,
-- it gets a nested loop whose join filter discards nearly every row.  The assertion is on the
-- plan, not the clock: with a usable estimate the planner must not choose a
-- nested loop that discards more rows than the query returns.
-- ------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pg_temp.v36_ic11_shape() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE j json; node_type text; removed bigint; returned bigint;
BEGIN
    EXECUTE 'EXPLAIN (ANALYZE, FORMAT JSON) '
            'SELECT count(*) FROM pdb_friends_within(936001, 2, ''V36Knows'') f '
            'JOIN pdb_edges e ON e.from_node = f.node_id '
            'WHERE e.edge_type = ''V36Knows''' INTO j;
    node_type := j->0->'Plan'->'Plans'->0->>'Node Type';
    removed   := COALESCE((j->0->'Plan'->'Plans'->0->>'Rows Removed by Join Filter')::bigint, 0);
    returned  := COALESCE((j->0->'Plan'->'Plans'->0->>'Actual Rows')::bigint, 0);
    IF node_type = 'Nested Loop' AND removed > GREATEST(returned, 1) * 100 THEN
        RETURN 'IC11 SHAPE REGRESSED: ' || node_type || ' discarded ' || removed;
    END IF;
    RETURN 'ok';
END $$;

SELECT pg_temp.v36_ic11_shape() AS ic11_plan_shape;

-- ------------------------------------------------------------------------------
-- The estimator returns no estimate rather than loading the store.
--
-- The support function runs at PLAN time and must not fault in the store's
-- mmap, so it reads only an already-mapped header.  When the store is not
-- mapped in this backend it returns no estimate and the planner falls back
-- to prorows.
--
-- prorows must therefore be the SRF (set-returning function) default
-- (1000), not a ROWS clause: a ROWS value here would silently change the
-- fallback for every call the estimator cannot price, a choice separate
-- from per-call estimation.
-- ------------------------------------------------------------------------------
SELECT prorows = 1000 AS fallback_is_the_srf_default,
       prosupport::regproc::text AS support_handler
FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'plexaridb' AND p.proname = 'pdb_friends_within';

-- A non-Const depth has no plan-time value, so the estimator returns no
-- estimate and the planner uses the fallback rather than guessing.
--
-- Reaching that case needs a GENERIC plan.  Passing a plpgsql variable via
-- EXECUTE ... USING does NOT reach it: the parameter is folded to a Const
-- before planning, the estimator sees a literal, and it estimates normally.
-- A test that asserts the fallback that way fails because it cannot reach
-- the no-estimate path, not because the path is broken.
PREPARE v36_generic(int) AS
    SELECT * FROM pdb_friends_within(936001, $1, 'V36Knows');
SET plan_cache_mode = force_generic_plan;

CREATE OR REPLACE FUNCTION pg_temp.v36_est_generic() RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE j json;
BEGIN
    EXECUTE 'EXPLAIN (FORMAT JSON) EXECUTE v36_generic(2)' INTO j;
    RETURN (j->0->'Plan'->>'Plan Rows')::bigint;
END $$;

SELECT pg_temp.v36_est_generic() = 1000 AS non_const_depth_declines_to_fallback;

RESET plan_cache_mode;
DEALLOCATE v36_generic;

-- The statistic itself is reported, so an operator can see whether estimates
-- are available.
SELECT pdb_graph_store_info() LIKE '%degree%' AS store_info_reports_degree_stats;
-- A backend that has mapped nothing reads the slot's shared statistics
-- block, so a connection's first statement is priced too; the info string
-- says whether the block stands for the current build.  The cold case
-- itself is a TAP test (a fresh backend per statement):
-- 020_cold_plan_estimates.pl.
SELECT pdb_graph_store_info() LIKE '%plan_stats=shared%' AS store_info_reports_shared_plan_stats;

-- A store-backed node row is priced as one page: a row is
-- assembled from the store's columns at about a page read's cost, so a
-- label scan's total cost carries at least seq_page_cost per row it
-- fetches, and a handful of by-id probes win over a label-wide scan.
CREATE OR REPLACE FUNCTION pg_temp.v36_label_cost() RETURNS boolean
LANGUAGE plpgsql AS $$
DECLARE j json; c numeric; n bigint;
BEGIN
    SELECT count(*) INTO n FROM pdb_nodes WHERE node_labels @> ARRAY['V36Node']::text[];
    EXECUTE 'EXPLAIN (FORMAT JSON) SELECT node_id FROM pdb_nodes '
            'WHERE node_labels @> ARRAY[''V36Node'']::text[]' INTO j;
    c := (j->0->'Plan'->>'Total Cost')::numeric;
    RETURN n > 0 AND c >= n * current_setting('seq_page_cost')::numeric;
END $$;
SELECT pg_temp.v36_label_cost() AS label_scan_priced_a_page_a_row;

-- ------------------------------------------------------------------------------
-- pdb_csr_expand is priced by its type and by the array's producer.
--
-- Two things the estimate must get right.  The degree term is the type's
-- own per-direction mean, not the global mean, which on a social graph can
-- sit an order of magnitude below one type's mean out of one label; and an
-- anchor array that a CTE aggregates is priced from its producer, not the
-- SRF default (1000).  At the default a two-hop neighbourhood's messages are
-- priced at 1000 rows however large the neighbourhood, and the join above
-- nested-loops one full-text probe per message where a hash join is right.
--
-- Fixture: 40 V36Fan nodes, each with 300 V36Likes edges into the V36Node
-- block (12,000 edges) -- a type whose per-direction mean (300 out of a fan,
-- 13.3 into a node) sits far from the global mean either side of it.  The
-- store is rebuilt so the tallies and endpoint types carry the new type.
-- Ids 939xxx (fans) and 940001-952000 (likes) are this test's own.
-- ------------------------------------------------------------------------------
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 939000+g, 'V36Fan', ARRAY['V36Fan'], '{}'::jsonb
FROM generate_series(1,40) g;

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 940000+g, 939000+((g-1)/300+1), 936000+((g-1) % 900)+1, 'V36Likes'
FROM generate_series(1,12000) g;

SELECT public.test_store_build() IS NOT NULL AS csr_rebuilt_with_fans;
SELECT count(*) > 0 AS store_warmed_again
FROM pdb_csr_expand(ARRAY[939001::bigint], 'V36Likes', 0);

-- The estimate of the expansion aliased c in a statement: Plan Rows of the
-- function scan itself (per loop, so unaffected by what feeds it).
CREATE OR REPLACE FUNCTION pg_temp.v36_expand_est(sql text) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE j jsonb;
BEGIN
    EXECUTE 'EXPLAIN (FORMAT JSON) ' || sql INTO j;
    RETURN (SELECT (p->>'Plan Rows')::bigint
            FROM jsonb_path_query(j, '$.** ? (@."Function Name" == "pdb_csr_expand" && @."Alias" == "c")') p
            LIMIT 1);
END $$;

-- The 40 fans as a literal array, for the "priced as the literal" checks.
CREATE OR REPLACE FUNCTION pg_temp.v36_fans_literal() RETURNS text
LANGUAGE sql AS $$
    SELECT 'ARRAY[' || string_agg(x::text, ',' ORDER BY x) || ']::bigint[]'
    FROM generate_series(939001, 939040) x;
$$;

-- (a) The per-type mean, per side.  Out of a fan: 12000 / 40 = 300 (the
-- global mean is about 13).  Out of a V36Node over V36Knows: 605 / 900,
-- clamped to 1 (the global mean would say 13).  Into a V36Node over
-- V36Likes: 12000 / 900 = 13.3.
SELECT pg_temp.v36_expand_est('SELECT * FROM pdb_csr_expand(ARRAY[939001::bigint], ''V36Likes'', 0) c')
       BETWEEN 150 AND 600 AS likes_out_of_a_fan_priced_by_its_type;
SELECT pg_temp.v36_expand_est('SELECT * FROM pdb_csr_expand(ARRAY[936001::bigint], ''V36Knows'', 0) c')
       <= 2 AS knows_out_of_a_node_priced_by_its_type_not_the_global_mean;
SELECT pg_temp.v36_expand_est('SELECT * FROM pdb_csr_expand(ARRAY[936001::bigint], ''V36Likes'', 1) c')
       BETWEEN 6 AND 27 AS likes_into_a_node_priced_by_the_destination_side;

-- (b) An anchor array from a CTE is priced as the same literal array is:
-- materialized (the CTE's plan), inlined (the sub-planner's path), a
-- subquery in FROM, and under COALESCE.  None of them is the SRF default.
SELECT pg_temp.v36_expand_est('SELECT * FROM pdb_csr_expand(' || pg_temp.v36_fans_literal() || ', ''V36Likes'', 0) c')
       AS literal_fed_estimate \gset
SELECT :literal_fed_estimate BETWEEN 6000 AND 24000 AS literal_fed_estimate_is_40_fans_worth;

SELECT pg_temp.v36_expand_est('WITH fans AS MATERIALIZED (SELECT array_agg(x) AS ids FROM generate_series(939001::bigint, 939040) x) '
                              'SELECT * FROM fans, pdb_csr_expand(fans.ids, ''V36Likes'', 0) c')
       = :literal_fed_estimate AS materialized_cte_priced_as_the_literal;
SELECT pg_temp.v36_expand_est('WITH fans AS (SELECT array_agg(x) AS ids FROM generate_series(939001::bigint, 939040) x) '
                              'SELECT * FROM fans, pdb_csr_expand(fans.ids, ''V36Likes'', 0) c')
       = :literal_fed_estimate AS inlined_cte_priced_as_the_literal;
SELECT pg_temp.v36_expand_est('SELECT * FROM (SELECT array_agg(x) AS ids FROM generate_series(939001::bigint, 939040) x) fans, '
                              'pdb_csr_expand(fans.ids, ''V36Likes'', 0) c')
       = :literal_fed_estimate AS from_subquery_priced_as_the_literal;
SELECT pg_temp.v36_expand_est('WITH fans AS MATERIALIZED (SELECT COALESCE(array_agg(x), ''{}''::bigint[]) AS ids FROM generate_series(939001::bigint, 939040) x) '
                              'SELECT * FROM fans, pdb_csr_expand(fans.ids, ''V36Likes'', 0) c')
       = :literal_fed_estimate AS coalesced_aggregate_priced_as_the_literal;

-- (b2) An anchor array a sublink computes -- ARRAY(SELECT ...) and
-- (SELECT array_agg(...)), the forms in which the Cypher executor's
-- generated SQL passes anchors to every expansion -- is an initplan's
-- parameter at plan time, neither a literal nor a column; it is priced
-- from the initplan's rows,
-- as the literal is, and never at the default.  With a DISTINCT in the
-- sublink the rows it saw are the count (the safe side; the population
-- bound below holds it).
SELECT pg_temp.v36_expand_est('SELECT * FROM pdb_csr_expand(ARRAY(SELECT x FROM generate_series(939001::bigint, 939040) x), ''V36Likes'', 0) c')
       = :literal_fed_estimate AS array_sublink_priced_as_the_literal;
SELECT pg_temp.v36_expand_est('SELECT * FROM pdb_csr_expand(ARRAY(SELECT DISTINCT x FROM generate_series(939001::bigint, 939040) x), ''V36Likes'', 0) c')
       = :literal_fed_estimate AS distinct_array_sublink_priced_as_the_literal;
SELECT pg_temp.v36_expand_est('SELECT * FROM pdb_csr_expand((SELECT array_agg(x) FROM generate_series(939001::bigint, 939040) x), ''V36Likes'', 0) c')
       = :literal_fed_estimate AS array_agg_sublink_priced_as_the_literal;
SELECT pg_temp.v36_expand_est('WITH stage AS MATERIALIZED (SELECT c.to_node FROM pdb_csr_expand(ARRAY[939001::bigint], ''V36Likes'', 0) c) '
                              'SELECT * FROM pdb_csr_expand(ARRAY(SELECT DISTINCT to_node FROM stage), ''V36Likes'', 1) c')
       <> 1000 AS emitter_stage_seed_priced_not_defaulted;

-- (c) The estimate compounds, bounded by the anchor side's population: the
-- second level's anchors are the first's estimate (12,000 rows, of which
-- only 900 distinct V36Nodes exist), so the expansion into the nodes is
-- priced at 900 times the destination-side mean (13.3), not 12,000 times
-- it.  Without the bound, the joins above would be planned against more
-- rows than any expansion of that side can produce.
SELECT pg_temp.v36_expand_est('WITH fans AS MATERIALIZED (SELECT array_agg(x) AS ids FROM generate_series(939001::bigint, 939040) x), '
                              'liked AS MATERIALIZED (SELECT array_agg(DISTINCT l.to_node) AS ids FROM fans, pdb_csr_expand(fans.ids, ''V36Likes'', 0) l) '
                              'SELECT * FROM liked, pdb_csr_expand(liked.ids, ''V36Likes'', 1) c')
       AS second_level_estimate \gset
SELECT :second_level_estimate > :literal_fed_estimate / 4 AS second_level_priced_from_the_first,
       :second_level_estimate <= 900 * 27 AS second_level_capped_at_the_anchor_side_population;

-- (d) A column that is not an aggregate still gets the default estimate:
-- the producer says nothing about the array's length.
SELECT pg_temp.v36_expand_est('WITH fans AS MATERIALIZED (SELECT ARRAY[939001, 939002]::bigint[] AS ids) '
                              'SELECT * FROM fans, pdb_csr_expand(fans.ids, ''V36Likes'', 0) c')
       = 1000 AS non_aggregate_producer_declines_to_the_default;

-- (e) A CTE-fed expansion joined against a 150 K-row indexed side (with a
-- filter the index does not cover, so a probe fetches the heap) is not
-- probed once per expansion
-- row: the side is read once (a hash join), because the expansion is
-- priced at 12,000 rows and not 1,000.  random_page_cost is set low so
-- that a probe is cheap and the nested loop would win at the default
-- estimate of 1,000 rows, while the hash join wins at 12,000.  The
-- assertion is on how many times the side is read.
CREATE TEMP TABLE v36_side AS SELECT g::bigint AS id, g % 7 AS v FROM generate_series(850001, 1000000) g;
CREATE INDEX ON v36_side (id);
ANALYZE v36_side;
SET random_page_cost = 1.0;

CREATE OR REPLACE FUNCTION pg_temp.v36_side_reads(sql text) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE j jsonb;
BEGIN
    EXECUTE 'EXPLAIN (ANALYZE, FORMAT JSON) ' || sql INTO j;
    RETURN (SELECT (p->>'Actual Loops')::bigint
            FROM jsonb_path_query(j, '$.** ? (@."Relation Name" == "v36_side")') p
            LIMIT 1);
END $$;

SELECT pg_temp.v36_side_reads('SELECT count(*) FROM (SELECT array_agg(x) AS ids FROM generate_series(939001::bigint, 939040) x) fans, '
                              'pdb_csr_expand(fans.ids, ''V36Likes'', 0) c JOIN v36_side s ON s.id = c.to_node AND s.v = 3')
       = 1 AS cte_fed_expansion_does_not_probe_the_side_per_row;

RESET random_page_cost;
DROP TABLE v36_side;
DELETE FROM pdb_edges WHERE edge_type = 'V36Likes';
DELETE FROM pdb_nodes WHERE node_type = 'V36Fan';

-- Cleanup: scoped to this test's own label and id blocks.
DELETE FROM pdb_edges WHERE edge_type = 'V36Knows';
DELETE FROM pdb_nodes WHERE node_type = 'V36Node';

-- Rebuild so the next test does not inherit this fixture's store.  Return
-- value not asserted: it is false on an otherwise-empty database and true when
-- other tests' rows are present, so asserting it would make this test
-- order-dependent, and the suite must pass in any order.
SELECT public.test_store_build() IS NOT NULL AS csr_rebuild_attempted;
