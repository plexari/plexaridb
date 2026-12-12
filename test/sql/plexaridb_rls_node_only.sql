-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Relationships under a node-only row policy.
--
-- A restrictive policy on pdb_nodes alone hides node 9598009 from the role
-- below; nothing restricts the relationship table, so the role still sees
-- the three relationships between that node and visible ones in pdb_edges.
-- The graph store admits a relationship only when both its ends are
-- admitted, and pdb_enable_rls installs the same rule as a policy on the
-- relationship table.  Every answer below is read by the role three ways:
--
--   node_only     the node-only policy, the store's row filter on;
--   node_only_sql the node-only policy, the store's row filter off, so the
--                 Cypher reads are answered in SQL;
--   endpoint      the node-only policy plus the endpoint rule
--                 pdb_enable_rls installs on the relationship table.
--
-- The endpoint answer is the store's rule applied by PostgreSQL; an answer
-- that differs from it, or that names the hidden node (offset 9), was
-- built over a relationship whose end the role cannot see.
--
-- The graph, as offsets from 9598000: a triangle 1-2-3, a tail 3-4-5-6,
-- and the hidden node 9 joined to 1, 2 and 6, so through it 1-2-9 is a
-- second triangle and 6 is two steps from 1 instead of four.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9598000 + g, 'W598P', ARRAY['W598P'], jsonb_build_object('k', g)
FROM unnest(ARRAY[1, 2, 3, 4, 5, 6, 9]) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
  (9598101, 9598001, 9598002, 'W598K'), (9598102, 9598002, 9598003, 'W598K'),
  (9598103, 9598003, 9598001, 'W598K'), (9598104, 9598003, 9598004, 'W598K'),
  (9598105, 9598004, 9598005, 'W598K'), (9598106, 9598005, 9598006, 'W598K'),
  (9598107, 9598009, 9598001, 'W598K'), (9598108, 9598009, 9598002, 'W598K'),
  (9598109, 9598009, 9598006, 'W598K');

-- One answer per probe, as text; node ids as offsets from 9598000.
CREATE FUNCTION public.w598_probes() RETURNS TABLE (probe text, answer text)
LANGUAGE sql AS $f$
  SELECT 'degree centrality', (SELECT string_agg((node_id - 9598000) || ':' || degree_score::int, ' ' ORDER BY node_id)
                               FROM plexaridb.pdb_degree_centrality('both', 100))
  UNION ALL SELECT 'triangle count', plexaridb.pdb_triangle_count(true)::text
  UNION ALL SELECT 'triangle count, typed', plexaridb.pdb_triangle_count_typed('W598K', true)::text
  UNION ALL SELECT 'triangles per node', (SELECT string_agg((node_id - 9598000) || ':' || triangle_count, ' ' ORDER BY node_id)
                                          FROM plexaridb.pdb_node_triangle_count(true, 100) WHERE triangle_count > 0)
  UNION ALL SELECT 'diameter', plexaridb.pdb_graph_diameter()::text
  UNION ALL SELECT 'radius', plexaridb.pdb_graph_radius()::text
  UNION ALL SELECT 'louvain, given the hidden id', (SELECT string_agg(DISTINCT (node_id - 9598000)::text, ',')
      FROM plexaridb.pdb_louvain_communities(ARRAY[9598001, 9598002, 9598003, 9598004, 9598005, 9598006, 9598009]::bigint[], 1.0, 10)
      WHERE community_id IN (SELECT community_id FROM plexaridb.pdb_louvain_communities(
          ARRAY[9598001, 9598002, 9598003, 9598004, 9598005, 9598006, 9598009]::bigint[], 1.0, 10) WHERE node_id = 9598001))
  UNION ALL SELECT 'leiden, given the hidden id', (SELECT count(DISTINCT community_id)::text
      FROM plexaridb.pdb_leiden_communities(ARRAY[9598001, 9598002, 9598003, 9598004, 9598005, 9598006, 9598009]::bigint[], 1.0, 0.01, 10))
  -- similarity
  UNION ALL SELECT 'jaccard 1,2', round(plexaridb.pdb_jaccard_similarity(9598001, 9598002, 'both')::numeric, 3)::text
  UNION ALL SELECT 'common neighbours 1,2', plexaridb.pdb_common_neighbors(9598001, 9598002, 'both')::text
  -- metrics
  UNION ALL SELECT 'average degree', round(plexaridb.pdb_avg_degree()::numeric, 3)::text
  UNION ALL SELECT 'density', round(plexaridb.pdb_graph_density()::numeric, 3)::text
  -- traversal
  UNION ALL SELECT 'dijkstra from 1', (SELECT string_agg((node_id - 9598000) || ':' || distance::int, ' ' ORDER BY node_id)
      FROM plexaridb.pdb_dijkstra(9598001, NULL, 'both'))
  -- structure
  UNION ALL SELECT 'components', (SELECT string_agg((node_id - 9598000)::text, ',' ORDER BY node_id)
                                  FROM plexaridb.pdb_connected_components())
  UNION ALL SELECT 'component count', plexaridb.pdb_component_count()::text
  -- embedding
  UNION ALL SELECT 'algebraic connectivity', round(plexaridb.pdb_algebraic_connectivity()::numeric, 3)::text
  -- sampling
  UNION ALL SELECT 'ego graph of 1', (SELECT string_agg((from_node - 9598000) || '-' || (to_node - 9598000), ' ' ORDER BY from_node, to_node)
                                      FROM plexaridb.pdb_ego_graph(9598001, 1))
  UNION ALL SELECT 'neighbourhood of 1', plexaridb.pdb_neighborhood_size(9598001, 1)::text
  UNION ALL SELECT 'neighbours of 1', (SELECT string_agg((node_id - 9598000)::text, ',' ORDER BY node_id)
                                       FROM plexaridb.pdb_neighbors(9598001, 'both'))
  -- transforms
  UNION ALL SELECT 'complement edges', plexaridb.pdb_complement_edge_count()::text
  -- Cypher
  UNION ALL SELECT 'cypher relationships', (SELECT string_agg(r::text, ' ' ORDER BY r::text)
      FROM plexaridb.pdb_cypher($q$MATCH ()-[r:W598K]->() RETURN count(r)$q$) r)
  UNION ALL SELECT 'cypher start nodes', (SELECT string_agg(r::text, ' ' ORDER BY r::text)
      FROM plexaridb.pdb_cypher($q$MATCH ()-[r:W598K]->() RETURN id(startNode(r)) - 9598000 AS s, labels(startNode(r)) AS l$q$) r)
  UNION ALL SELECT 'cypher neighbours of 1', (SELECT string_agg(r::text, ' ' ORDER BY r::text)
      FROM plexaridb.pdb_cypher($q$MATCH (a:W598P)-[:W598K]-(b) WHERE a.k = 1 RETURN b.k$q$) r)
  UNION ALL SELECT 'cypher degree of 1', (SELECT string_agg(r::text, ' ' ORDER BY r::text)
      FROM plexaridb.pdb_cypher($q$MATCH (a:W598P)-[r:W598K]-() WHERE a.k = 1 RETURN count(r)$q$) r)
$f$;

SET client_min_messages TO warning;
DROP ROLE IF EXISTS pdb_test_w598;
RESET client_min_messages;
CREATE ROLE pdb_test_w598;
GRANT USAGE ON SCHEMA plexaridb TO pdb_test_w598;
GRANT SELECT ON ALL TABLES IN SCHEMA plexaridb TO pdb_test_w598;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA plexaridb TO pdb_test_w598;
CREATE TABLE public.w598_answers (mode text, probe text, answer text);
GRANT INSERT ON public.w598_answers TO pdb_test_w598;

-- The node-only policy: a permissive policy admitting every row and a
-- restrictive one hiding node 9.
ALTER TABLE pdb_nodes ENABLE ROW LEVEL SECURITY;
CREATE POLICY w598_all ON pdb_nodes USING (true);
CREATE POLICY w598_hide ON pdb_nodes AS RESTRICTIVE USING (node_id <> 9598009);

SET ROLE pdb_test_w598;
SELECT count(*) AS visible_nodes, count(*) FILTER (WHERE node_id = 9598009) AS hidden_seen
FROM pdb_nodes WHERE node_type = 'W598P';
SELECT count(*) AS relationships_seen FROM pdb_edges WHERE edge_type = 'W598K';
INSERT INTO public.w598_answers SELECT 'node_only', * FROM public.w598_probes();
SET plexaridb.store_row_filter = off;
INSERT INTO public.w598_answers SELECT 'node_only_sql', * FROM public.w598_probes();
RESET plexaridb.store_row_filter;
RESET ROLE;

-- The endpoint rule pdb_enable_rls installs: a relationship is visible
-- only while both its ends are.
ALTER TABLE pdb_edges_topology ENABLE ROW LEVEL SECURITY;
CREATE POLICY w598_all ON pdb_edges_topology USING (true);
CREATE POLICY w598_endpoint ON pdb_edges_topology AS RESTRICTIVE USING (
    EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = pdb_edges_topology.from_node)
    AND EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = pdb_edges_topology.to_node));
SET ROLE pdb_test_w598;
SELECT count(*) AS relationships_seen_endpoint FROM pdb_edges WHERE edge_type = 'W598K';
INSERT INTO public.w598_answers SELECT 'endpoint', * FROM public.w598_probes();
RESET ROLE;

-- Every probe: the three answers, whether the node-only answers agree with
-- the endpoint rule, and whether any names the hidden node.  Every one
-- agrees, density included: its body is SQL, and reads the relationships
-- through the SQL scope helpers, which apply the rule as the store does.
SELECT e.probe,
       n.answer = e.answer AS node_only_agrees,
       s.answer = e.answer AS node_only_sql_agrees,
       n.answer AS node_only, s.answer AS node_only_sql, e.answer AS endpoint
FROM public.w598_answers e
JOIN public.w598_answers n ON n.probe = e.probe AND n.mode = 'node_only'
JOIN public.w598_answers s ON s.probe = e.probe AND s.mode = 'node_only_sql'
WHERE e.mode = 'endpoint'
ORDER BY e.probe;

DROP POLICY w598_all ON pdb_edges_topology;
DROP POLICY w598_endpoint ON pdb_edges_topology;
ALTER TABLE pdb_edges_topology DISABLE ROW LEVEL SECURITY;
DROP TABLE public.w598_answers;

-- What a policy on pdb_nodes alone does not constrain: the relationship
-- table itself shows the relationships of the hidden node and their ends,
-- and a write through pdb_edges reaches the hidden node and returns its
-- id.  pdb_enable_rls's endpoint policy is what closes both.
SELECT pdb_grant_tenant_access('pdb_test_w598') IS NOT NULL AS w598_writer_granted;
-- (the tenant grant withdraws the test helper; the plan checks below use it)
GRANT EXECUTE ON FUNCTION _pdb_scope_edge_text(text, text) TO pdb_test_w598;
SET ROLE pdb_test_w598;
SELECT 'topology rows touching the hidden node' AS read, count(*) AS rows
FROM pdb_edges_topology WHERE 9598009 IN (from_node, to_node);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (9598120, 9598001, 9598009, 'W598W') RETURNING edge_id, to_node;
UPDATE pdb_edges SET properties = '{"w": 1}' WHERE edge_id = 9598107 RETURNING edge_id, from_node;
RESET ROLE;
DELETE FROM pdb_edges WHERE edge_id = 9598120;
UPDATE pdb_edges SET properties = '{}' WHERE edge_id = 9598107;

-- ============================================================================
-- The probe's plan.  The text each of the three emitters writes
-- (_pdb_scope_edge_text) names no pdb_nodes relation: each end is asked
-- through a function call, so a plan carrying the probe holds no
-- correlated sub-plan and keeps its parallel scan (PostgreSQL never runs a
-- node referencing a correlated sub-plan in a worker), and a role without
-- SELECT on pdb_nodes is not refused while the guard is false.  The
-- parallel plan is asserted with the guard false (the superuser) and true
-- (the restricted role, set up below).
-- ============================================================================
SELECT f AS form,
       position('pdb_nodes' IN _pdb_scope_edge_text(f, 'e')) = 0 AS names_no_node_table,
       position('_pdb_scope_end_visible(e.from_node)' IN _pdb_scope_edge_text(f, 'e')) > 0
         AND position('_pdb_scope_end_visible(e.to_node)' IN _pdb_scope_edge_text(f, 'e')) > 0
         AS asks_both_ends
FROM unnest(ARRAY['clause', 'join', 'param']) f ORDER BY f;
CREATE FUNCTION public.w598_plan(q text) RETURNS SETOF text LANGUAGE plpgsql AS $f$
DECLARE l text;
BEGIN
  FOR l IN EXECUTE 'EXPLAIN (COSTS OFF) ' || q LOOP RETURN NEXT l; END LOOP;
END $f$;
SET parallel_setup_cost = 0;
SET parallel_tuple_cost = 0;
SET min_parallel_table_scan_size = 0;
SET max_parallel_workers_per_gather = 2;
SELECT 'guard false' AS guard, f AS form, bool_or(l ~ 'Gather') AS parallel
FROM unnest(ARRAY['clause', 'join', 'param']) f
CROSS JOIN LATERAL public.w598_plan(
    CASE f WHEN 'join' THEN 'SELECT count(*) FROM pdb_edges_topology e' || _pdb_scope_edge_text(f, 'e')
           ELSE 'SELECT count(*) FROM pdb_edges_topology e WHERE true' || _pdb_scope_edge_text(f, 'e') END) l
GROUP BY f ORDER BY f;
RESET parallel_setup_cost;
RESET parallel_tuple_cost;
RESET min_parallel_table_scan_size;
RESET max_parallel_workers_per_gather;

-- ============================================================================
-- Roles and states.  Each row: whether degree centrality names the hidden
-- node, and the triangle count (1 without it, 2 with it).  A caller row
-- security does not restrict on pdb_nodes sees the hidden node, and the
-- answers count it; every caller it restricts gets 0 and 1.
-- ============================================================================
CREATE FUNCTION public.w598_mini() RETURNS text LANGUAGE sql AS $f$
  SELECT 'names hidden: ' || (SELECT count(*) FROM plexaridb.pdb_degree_centrality('both', 100)
                              WHERE node_id IN (9598008, 9598009))
      || ', triangles: ' || plexaridb.pdb_triangle_count(true)
$f$;

-- the restrictive policy above
SET ROLE pdb_test_w598;
SELECT 'restrictive' AS state, public.w598_mini() AS answer;
RESET ROLE;

-- The per-end function carries no search_path setting: every name in it
-- is schema-qualified.  A bigint = and a pdb_nodes planted ahead of
-- pg_catalog and plexaridb -- in a schema on the path and in the role's
-- temporary schema -- change neither the guard's nor the ends' answers,
-- and the planted operator never runs.
CREATE SCHEMA w598evil;
GRANT USAGE ON SCHEMA w598evil TO pdb_test_w598;
CREATE FUNCTION w598evil.planted_int8eq(bigint, bigint) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'planted operator ran as %', current_user;
END $$;
CREATE OPERATOR w598evil.= (LEFTARG = bigint, RIGHTARG = bigint, FUNCTION = w598evil.planted_int8eq);
CREATE TABLE w598evil.pdb_nodes (node_id bigint);
GRANT SELECT ON w598evil.pdb_nodes TO pdb_test_w598;
SET ROLE pdb_test_w598;
CREATE TEMP TABLE pdb_nodes (node_id bigint);
INSERT INTO pg_temp.pdb_nodes VALUES (9598009);
SET search_path = pg_temp, w598evil, pg_catalog, plexaridb;
SELECT 'planted names' AS state,
       plexaridb._pdb_scope_nodes_hidden() AS guard,
       plexaridb._pdb_scope_end_visible(9598001) AS visible_end,
       plexaridb._pdb_scope_end_visible(9598009) AS hidden_end;
SELECT 'planted names, the condition' AS state, count(*) AS relationships
FROM plexaridb.pdb_edges_topology e
WHERE e.edge_id OPERATOR(pg_catalog.>=) 9598101 AND e.edge_id OPERATOR(pg_catalog.<=) 9598109
  AND (NOT (SELECT plexaridb._pdb_scope_nodes_hidden())
       OR (plexaridb._pdb_scope_end_visible(e.from_node)
           AND plexaridb._pdb_scope_end_visible(e.to_node)));
SET search_path = plexaridb, public;
DROP TABLE pg_temp.pdb_nodes;
RESET ROLE;
SET client_min_messages TO warning;
DROP SCHEMA w598evil CASCADE;
RESET client_min_messages;

-- Each call site of the per-end function keeps the answers it has had for
-- the statement, in a table that grows while most of what it is asked
-- misses.  Over 3,000 ids, more than its first table holds, each asked
-- twice, it answers as pdb_nodes does for the caller, the NULL id included.
SET ROLE pdb_test_w598;
SELECT 'kept answers' AS state,
       count(*) FILTER (WHERE plexaridb._pdb_scope_end_visible(i) IS DISTINCT FROM
                              EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE n.node_id = i)) AS differ,
       count(*) FILTER (WHERE plexaridb._pdb_scope_end_visible(i)) AS visible
FROM (SELECT 9598000 + (g % 3000) AS i FROM generate_series(1, 6000) g) s;
SELECT 'null id' AS state, plexaridb._pdb_scope_end_visible(NULL) AS visible;
RESET ROLE;

-- The answers a call site keeps hold only while nothing they depend on can
-- have changed.  A cursor's next FETCH is another statement: a policy that
-- hides a node between two FETCHes hides it in the second.
CREATE POLICY w605_hide_one ON pdb_nodes AS RESTRICTIVE
    USING (node_id <> 9598001 OR current_setting('w605.hide', true) IS DISTINCT FROM 'on');
BEGIN;
SET ROLE pdb_test_w598;
DECLARE w605_c CURSOR FOR
    SELECT i, plexaridb._pdb_scope_end_visible(i) AS visible
    FROM (VALUES (1, 9598001), (2, 9598001)) v(n, i);
FETCH 1 FROM w605_c;
SELECT set_config('w605.hide', 'on', true) IS NOT NULL AS hidden_now;
FETCH 1 FROM w605_c;
CLOSE w605_c;
RESET ROLE;
COMMIT;
DROP POLICY w605_hide_one ON pdb_nodes;
-- One call site run twice by a PL/pgSQL loop, the node deleted between:
-- the second run reads the deletion.
CREATE FUNCTION public.w605_twice(p bigint) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text := '';
BEGIN
  FOR i IN 1..2 LOOP
    r := r || plexaridb._pdb_scope_end_visible(p)::text || ' ';
    DELETE FROM plexaridb.pdb_nodes WHERE node_id = p;
  END LOOP;
  RETURN r;
END $$;
BEGIN;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (9605001, 'W605T', ARRAY['W605T'], '{}');
SELECT public.w605_twice(9605001) AS answers;
ROLLBACK;
DROP FUNCTION public.w605_twice(bigint);

-- a permissive policy alone
DROP POLICY w598_all ON pdb_nodes;
DROP POLICY w598_hide ON pdb_nodes;
CREATE POLICY w598_perm ON pdb_nodes USING (node_id <> 9598009);
SET ROLE pdb_test_w598;
SELECT 'permissive' AS state, public.w598_mini() AS answer;
RESET ROLE;
DROP POLICY w598_perm ON pdb_nodes;
CREATE POLICY w598_all ON pdb_nodes USING (true);
CREATE POLICY w598_hide ON pdb_nodes AS RESTRICTIVE USING (node_id NOT IN (9598008, 9598009));

-- a role with BYPASSRLS sees every node
SET client_min_messages TO warning;
DROP ROLE IF EXISTS pdb_test_w598_bypass;
DROP ROLE IF EXISTS pdb_test_w598_owner;
RESET client_min_messages;
CREATE ROLE pdb_test_w598_bypass BYPASSRLS;
GRANT USAGE ON SCHEMA plexaridb TO pdb_test_w598_bypass;
GRANT SELECT ON ALL TABLES IN SCHEMA plexaridb TO pdb_test_w598_bypass;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA plexaridb TO pdb_test_w598_bypass;
SET ROLE pdb_test_w598_bypass;
SELECT 'bypassrls' AS state, public.w598_mini() AS answer;
RESET ROLE;

-- row_security = off: a read row security would filter is refused
SET ROLE pdb_test_w598;
SET row_security = off;
DO $$
BEGIN
  PERFORM public.w598_mini();
  RAISE NOTICE 'row_security off: answered';
EXCEPTION WHEN insufficient_privilege THEN
  RAISE NOTICE 'row_security off: refused (%)', SQLSTATE;
END $$;
RESET row_security;
RESET ROLE;

-- the table's owner: row security does not apply to it unless FORCE is set
CREATE ROLE pdb_test_w598_owner;
GRANT USAGE ON SCHEMA plexaridb TO pdb_test_w598_owner;
GRANT SELECT ON ALL TABLES IN SCHEMA plexaridb TO pdb_test_w598_owner;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA plexaridb TO pdb_test_w598_owner;
SELECT current_user AS w598_superuser \gset
ALTER TABLE pdb_nodes OWNER TO pdb_test_w598_owner;
SET ROLE pdb_test_w598_owner;
SELECT 'owner' AS state, public.w598_mini() AS answer;
RESET ROLE;
ALTER TABLE pdb_nodes FORCE ROW LEVEL SECURITY;
SET ROLE pdb_test_w598_owner;
SELECT 'owner, FORCE' AS state, public.w598_mini() AS answer;
RESET ROLE;
ALTER TABLE pdb_nodes NO FORCE ROW LEVEL SECURITY;
ALTER TABLE pdb_nodes OWNER TO :"w598_superuser";

-- a plan the superuser built and kept, executed after SET ROLE, with the
-- plan forced generic and then custom: the guard is asked at each
-- execution, for whoever executes (9 relationships, then 6)
SELECT _pdb_scope_edge_text('clause', 'e') AS w598_clause \gset
SET plan_cache_mode = force_generic_plan;
PREPARE w598_kept(text) AS SELECT count(*) FROM pdb_edges e WHERE e.edge_type = $1 :w598_clause;
EXECUTE w598_kept('W598K');
SET ROLE pdb_test_w598;
SELECT 'kept plan, generic, after SET ROLE' AS state;
EXECUTE w598_kept('W598K');
RESET ROLE;
DEALLOCATE w598_kept;
SET plan_cache_mode = force_custom_plan;
PREPARE w598_kept(text) AS SELECT count(*) FROM pdb_edges e WHERE e.edge_type = $1 :w598_clause;
EXECUTE w598_kept('W598K');
SET ROLE pdb_test_w598;
SELECT 'kept plan, custom, after SET ROLE' AS state;
EXECUTE w598_kept('W598K');
RESET ROLE;
DEALLOCATE w598_kept;
RESET plan_cache_mode;

-- a parallel scan: the guard and the end calls run in the workers too
SET parallel_setup_cost = 0;
SET parallel_tuple_cost = 0;
SET min_parallel_table_scan_size = 0;
SET max_parallel_workers_per_gather = 2;
SET ROLE pdb_test_w598;
SELECT 'guard true' AS guard, bool_or(l ~ 'Gather') AS parallel
FROM public.w598_plan('SELECT count(*) FROM pdb_edges_topology e WHERE true'
                      || _pdb_scope_edge_text('clause', 'e')) l;
SELECT 'parallel' AS state, public.w598_mini() AS answer;
SELECT 'parallel, probe text' AS state, count(*) AS relationships
FROM pdb_edges e WHERE e.edge_type = 'W598K' :w598_clause;
RESET ROLE;
-- a node and a relationship written earlier in the same transaction: the
-- read after them is not planned in parallel here, and the end checks see
-- the new node, so the new relationship counts (7 where the committed
-- graph gives 6).  In a parallel plan the end checks' reads of pdb_nodes
-- run in workers under the store's own rule: the plan scans a
-- relationship table, so its leader names its base and hands over its
-- writes, and a worker on another base, or with none named, refuses.
BEGIN;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (9598030, 'W598P', ARRAY['W598P'], '{}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (9598130, 9598001, 9598030, 'W598K');
SET LOCAL ROLE pdb_test_w598;
SELECT 'parallel, guard true, own writes' AS state,
       bool_or(l ~ 'Gather') AS parallel
FROM public.w598_plan('SELECT count(*) FROM pdb_edges_topology e WHERE true'
                      || _pdb_scope_edge_text('clause', 'e')) l;
SELECT 'parallel, guard true, own writes' AS state, count(*) AS relationships
FROM pdb_edges e WHERE e.edge_type = 'W598K' :w598_clause;
ROLLBACK;
RESET parallel_setup_cost;
RESET parallel_tuple_cost;
RESET min_parallel_table_scan_size;
RESET max_parallel_workers_per_gather;

-- a definer function answers with its owner's rights, as PostgreSQL's
-- row security does
CREATE FUNCTION public.w598_definer() RETURNS bigint LANGUAGE sql SECURITY DEFINER
SET search_path = plexaridb, pg_catalog AS $f$ SELECT pdb_triangle_count(true) $f$;
SET ROLE pdb_test_w598;
SELECT 'definer owned by the superuser' AS state, public.w598_definer() AS triangles;
RESET ROLE;
ALTER FUNCTION public.w598_definer() OWNER TO pdb_test_w598;
SET ROLE pdb_test_w598;
SELECT 'definer owned by the role' AS state, public.w598_definer() AS triangles;
RESET ROLE;
DROP FUNCTION public.w598_definer();

-- ============================================================================
-- A role granted the relationships but not pdb_nodes.  The probe names
-- no pdb_nodes relation, so with no row security on pdb_nodes the role
-- reads the relationships as before; under row security on pdb_nodes it
-- cannot tell which nodes it may see, and is refused rather than
-- answered with hidden nodes.
-- ============================================================================
SET client_min_messages TO warning;
DROP ROLE IF EXISTS pdb_test_w598_edges;
RESET client_min_messages;
CREATE ROLE pdb_test_w598_edges;
GRANT USAGE ON SCHEMA plexaridb TO pdb_test_w598_edges;
GRANT SELECT ON pdb_edges, pdb_edges_topology, pdb_edge_payload, pdb_edges_undirected,
      pdb_node_graphs, pdb_edge_scope TO pdb_test_w598_edges;
GRANT SELECT (type_id, edge_type) ON pdb_edge_type_counts TO pdb_test_w598_edges;
ALTER TABLE pdb_nodes DISABLE ROW LEVEL SECURITY;
SET ROLE pdb_test_w598_edges;
SELECT 'no row security' AS state, public.w598_mini() AS answer;
RESET ROLE;
ALTER TABLE pdb_nodes ENABLE ROW LEVEL SECURITY;
SET ROLE pdb_test_w598_edges;
DO $$
BEGIN
  PERFORM public.w598_mini();
  RAISE NOTICE 'row security on pdb_nodes: answered';
EXCEPTION WHEN insufficient_privilege THEN
  RAISE NOTICE 'row security on pdb_nodes: refused (%)', SQLSTATE;
END $$;
RESET ROLE;

-- ============================================================================
-- Graph shapes, read by the restricted role: a relationship with one
-- hidden end and one with two, a relationship with an end no node row
-- holds, the default graph with the junction fast path off (a second graph
-- in the catalog), a named graph, directed reads, and a topology graph.
-- ============================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (9598008, 'W598P', ARRAY['W598P'], '{"k": 8}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
  (9598110, 9598008, 9598009, 'W598K'), (9598111, 9598008, 9598004, 'W598K');
SET ROLE pdb_test_w598;
SELECT 'one and two hidden ends' AS shape, public.w598_mini() AS answer;
SELECT 'directed' AS shape,
       (SELECT string_agg((node_id - 9598000) || ':' || degree_score::int, ' ' ORDER BY node_id)
        FROM pdb_degree_centrality('out', 100)) AS out_degree,
       (SELECT string_agg((node_id - 9598000) || ':' || degree_score::int, ' ' ORDER BY node_id)
        FROM pdb_degree_centrality('in', 100)) AS in_degree,
       pdb_triangle_count(false) AS directed_triangles;
RESET ROLE;

-- an end with no node row
DO $$
BEGIN
  INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9598112, 9598001, 9598077, 'W598K');
  RAISE NOTICE 'dangling end: stored';
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE 'dangling end: refused (%)', SQLSTATE;
END $$;
SET ROLE pdb_test_w598;
SELECT 'dangling end' AS shape, count(*) AS degree_rows_for_the_missing_node
FROM pdb_degree_centrality('both', 100) WHERE node_id = 9598077;
RESET ROLE;
DELETE FROM pdb_edges WHERE edge_id = 9598112;

-- the junction fast path off
SELECT pdb_create_graph('w598_other') IS NOT NULL AS w598_other_created;
SET ROLE pdb_test_w598;
SELECT 'fast path off' AS shape, public.w598_mini() AS answer;
RESET ROLE;

-- a named graph: a triangle, and a hidden node joined to two of it
SELECT pdb_create_graph('w598_named') IS NOT NULL AS w598_named_created;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9598200 + g, 'W598N', ARRAY['W598N'], '{}'::jsonb FROM unnest(ARRAY[1, 2, 3, 9]) g;
SELECT bool_and(pdb_add_node_to_graph(9598200 + g, 'w598_named') IS NOT NULL) AS w598_named_nodes
FROM unnest(ARRAY[1, 2, 3, 9]) g;
SELECT count(pdb_create_edge_in_graph(f, t, 'W598G', '{}'::jsonb, 'w598_named')) AS w598_named_edges
FROM (VALUES (9598201, 9598202), (9598202, 9598203), (9598203, 9598201),
             (9598209, 9598201), (9598209, 9598202)) v(f, t);
DROP POLICY w598_hide ON pdb_nodes;
CREATE POLICY w598_hide ON pdb_nodes AS RESTRICTIVE USING (node_id NOT IN (9598008, 9598009, 9598209));
SET plexaridb.current_graph = 'w598_named';
SET ROLE pdb_test_w598;
SELECT 'named graph' AS shape,
       (SELECT count(*) FROM pdb_degree_centrality('both', 100) WHERE node_id = 9598209) AS names_hidden,
       pdb_triangle_count(true) AS triangles;
RESET ROLE;
RESET plexaridb.current_graph;
-- The APOC readers in the named graph: through the relationship view they
-- read, the role sees the triangle's three relationships, not the two to
-- the hidden node.  A Cypher call of apoc.meta is refused in a restricted
-- session, as before.
SET ROLE pdb_test_w598;
SELECT * FROM pdb_cypher($q$USE w598_named CALL apoc.meta.stats() YIELD relCount RETURN relCount$q$);
SET plexaridb.current_graph = 'w598_named';
SELECT count(*) AS apoc_relationships FROM plexaridb.apoc__graph_edges;
RESET plexaridb.current_graph;
RESET ROLE;

-- A definer wrapper the superuser owns, with no search_path of its own,
-- calling a SQL graph reader: the reader runs with the owner's rights, so
-- the restricted caller gets the owner's answer (before the topology graph
-- below, whose source policies refuse a definer).  The caller's planted
-- relations, ahead in its search_path, are not read: the reader pins its
-- own path and the helpers name every relation by schema.
CREATE FUNCTION public.w600_density_definer() RETURNS numeric LANGUAGE sql SECURITY DEFINER
AS $f$ SELECT round(plexaridb.pdb_graph_density()::numeric, 3) $f$;
GRANT EXECUTE ON FUNCTION public.w600_density_definer() TO pdb_test_w598;
SELECT round(pdb_graph_density()::numeric, 3) AS owner_density;
SET ROLE pdb_test_w598;
SELECT round(pdb_graph_density()::numeric, 3) AS caller_density;
CREATE TEMP TABLE pdb_edges_topology (edge_id bigint, from_node bigint, to_node bigint, in_default boolean);
INSERT INTO pg_temp.pdb_edges_topology SELECT g, g, g + 1, true FROM generate_series(1, 50) g;
CREATE TEMP TABLE pdb_edge_scope (edge_id bigint, graph_id integer);
CREATE TEMP TABLE pdb_nodes (node_id bigint, in_default boolean);
SET search_path = pg_temp, public, plexaridb;
SELECT public.w600_density_definer() AS definer_density;
RESET search_path;
DROP TABLE pg_temp.pdb_edges_topology, pg_temp.pdb_edge_scope, pg_temp.pdb_nodes;
RESET ROLE;
DROP FUNCTION public.w600_density_definer();

-- ============================================================================
-- The probe skipped where the relationship table applies the rule.  With
-- the endpoint rule as a restrictive policy on the relationship table, a
-- text written for the role that runs it needs no per-end probe: the
-- policy admits the same relationships (the answers above, read through
-- the skip, agree with the probe's).  The guard asks PostgreSQL for the
-- role's policies and accepts only the rule's exact shape; every other
-- shape, role, or setting keeps the probe.  Calls are counted in the
-- transaction (track_functions).
-- ============================================================================
ALTER TABLE pdb_edges_topology ENABLE ROW LEVEL SECURITY;
CREATE POLICY w598_all ON pdb_edges_topology USING (true);
CREATE POLICY w598_endpoint ON pdb_edges_topology AS RESTRICTIVE USING (
    EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = pdb_edges_topology.from_node)
    AND EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = pdb_edges_topology.to_node));
SET track_functions = 'all';
CREATE FUNCTION public.w605_calls() RETURNS bigint LANGUAGE sql AS
$$ SELECT coalesce(pg_stat_get_xact_function_calls('plexaridb._pdb_scope_end_visible(bigint)'::regprocedure), 0) $$;
GRANT EXECUTE ON FUNCTION public.w605_calls() TO pdb_test_w598;
-- One shape per row: the guard's answer for the role, for a text written
-- for it when the rule applied (true) and for another role.
CREATE FUNCTION public.w605_guard(label text, policy text) RETURNS TABLE (shape text, probe_needed boolean, other_role boolean)
LANGUAGE plpgsql AS $f$
BEGIN
  IF policy IS NOT NULL THEN
    DROP POLICY w598_endpoint ON plexaridb.pdb_edges_topology;
    EXECUTE 'CREATE POLICY w598_endpoint ON plexaridb.pdb_edges_topology ' || policy;
  END IF;
  SET LOCAL ROLE pdb_test_w598;
  RETURN QUERY SELECT label, plexaridb._pdb_scope_ends_unenforced('pdb_test_w598', true),
                      plexaridb._pdb_scope_ends_unenforced(current_setting('w605.owner')::regrole, true);
END $f$;
SELECT set_config('w605.owner', current_user, false) IS NOT NULL AS owner_noted;
BEGIN; SELECT * FROM public.w605_guard('the rule', NULL); ROLLBACK;
BEGIN; SELECT * FROM public.w605_guard('ends in the other order', $p$AS RESTRICTIVE USING (
    EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE n.node_id = pdb_edges_topology.to_node)
    AND EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE n.node_id = pdb_edges_topology.from_node))$p$); ROLLBACK;
BEGIN; SELECT * FROM public.w605_guard('permissive, beside a permissive true', $p$AS PERMISSIVE USING (
    EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE n.node_id = pdb_edges_topology.from_node)
    AND EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE n.node_id = pdb_edges_topology.to_node))$p$); ROLLBACK;
BEGIN; SELECT * FROM public.w605_guard('one end twice', $p$AS RESTRICTIVE USING (
    EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE n.node_id = pdb_edges_topology.from_node)
    AND EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE n.node_id = pdb_edges_topology.from_node))$p$); ROLLBACK;
BEGIN; SELECT * FROM public.w605_guard('either end', $p$AS RESTRICTIVE USING (
    EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE n.node_id = pdb_edges_topology.from_node)
    OR EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE n.node_id = pdb_edges_topology.to_node))$p$); ROLLBACK;
BEGIN; SELECT * FROM public.w605_guard('a cast', $p$AS RESTRICTIVE USING (
    EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE n.node_id::numeric = pdb_edges_topology.from_node::numeric)
    AND EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE n.node_id = pdb_edges_topology.to_node))$p$); ROLLBACK;
BEGIN; SELECT * FROM public.w605_guard('another relation', $p$AS RESTRICTIVE USING (
    EXISTS (SELECT 1 FROM plexaridb.pdb_edge_types n WHERE n.count = pdb_edges_topology.from_node)
    AND EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE n.node_id = pdb_edges_topology.to_node))$p$); ROLLBACK;
BEGIN; SELECT * FROM public.w605_guard('for another role', $p$AS RESTRICTIVE TO pdb_test_w598_bypass USING (
    EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE n.node_id = pdb_edges_topology.from_node)
    AND EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE n.node_id = pdb_edges_topology.to_node))$p$); ROLLBACK;
BEGIN; SELECT * FROM public.w605_guard('for inserts only', $p$AS RESTRICTIVE FOR INSERT WITH CHECK (
    EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE n.node_id = pdb_edges_topology.from_node)
    AND EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE n.node_id = pdb_edges_topology.to_node))$p$); ROLLBACK;
BEGIN; SELECT * FROM public.w605_guard('ends compared the other way round', $p$AS RESTRICTIVE USING (
    EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE pdb_edges_topology.from_node = n.node_id)
    AND EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE pdb_edges_topology.to_node = n.node_id))$p$); ROLLBACK;
BEGIN; SELECT * FROM public.w605_guard('a condition beside an end', $p$AS RESTRICTIVE USING (
    EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE n.node_id = pdb_edges_topology.from_node AND n.node_id > 0)
    AND EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE n.node_id = pdb_edges_topology.to_node))$p$); ROLLBACK;
SET client_min_messages TO warning;
DROP ROLE IF EXISTS pdb_test_w605_group;
RESET client_min_messages;
BEGIN; CREATE ROLE pdb_test_w605_group; GRANT pdb_test_w605_group TO pdb_test_w598;
SELECT * FROM public.w605_guard('for a group the role is in', $p$AS RESTRICTIVE TO pdb_test_w605_group USING (
    EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE n.node_id = pdb_edges_topology.from_node)
    AND EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE n.node_id = pdb_edges_topology.to_node))$p$); ROLLBACK;
SET ROLE pdb_test_w598;
SELECT plexaridb._pdb_scope_ends_unenforced('pdb_test_w598', false) AS written_before_the_rule_applied,
       plexaridb._pdb_scope_ends_unenforced(NULL, true) AS no_role;
RESET ROLE;
BEGIN; ALTER VIEW pdb_edges SET (security_invoker = false);
SELECT * FROM public.w605_guard('pdb_edges runs as its owner', NULL); ROLLBACK;
BEGIN; ALTER VIEW pdb_edges_undirected SET (security_invoker = false);
SELECT * FROM public.w605_guard('pdb_edges_undirected runs as its owner', NULL); ROLLBACK;
BEGIN; SET LOCAL row_security = off;
SELECT * FROM public.w605_guard('row_security off', NULL); ROLLBACK;
BEGIN; ALTER TABLE pdb_edges_topology DISABLE ROW LEVEL SECURITY;
SELECT * FROM public.w605_guard('relationship policies off', NULL); ROLLBACK;

-- A Cypher read as the role: the same relationships, no probe call; with
-- the endpoint policy dropped between two runs, the probe runs again and
-- the answer stays the visible one.
SET ROLE pdb_test_w598;
BEGIN;
SELECT r::text AS cypher_relationships, public.w605_calls() AS probe_calls
FROM plexaridb.pdb_cypher($q$MATCH ()-[r:W598K]->() RETURN count(r)$q$) r;
COMMIT;
RESET ROLE;
DROP POLICY w598_endpoint ON pdb_edges_topology;
SET ROLE pdb_test_w598;
BEGIN;
SELECT r::text AS cypher_relationships, public.w605_calls() > 0 AS probe_called
FROM plexaridb.pdb_cypher($q$MATCH ()-[r:W598K]->() RETURN count(r)$q$) r;
COMMIT;
RESET ROLE;
CREATE POLICY w598_endpoint ON pdb_edges_topology AS RESTRICTIVE USING (
    EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = pdb_edges_topology.from_node)
    AND EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = pdb_edges_topology.to_node));

-- A cursor planned for the owner, whose plan carries no relationship
-- policy, and fetched after SET ROLE: the text names the owner, so the
-- role's fetch keeps the probe and counts the visible relationships only.
SELECT _pdb_scope_edge_text('clause', 'e') AS w605_ends \gset
BEGIN;
DECLARE w605_cur CURSOR FOR
  SELECT count(*) FROM pdb_edges_topology e
  WHERE e.from_node BETWEEN 9598001 AND 9598009 :w605_ends;
SET LOCAL ROLE pdb_test_w598;
FETCH w605_cur;
SELECT public.w605_calls() > 0 AS probe_called;
COMMIT;

-- A plan kept by the role before the rule applied to it -- the endpoint
-- policy is for a group the role is not yet in -- run again after the
-- role joins the group.  Joining a group invalidates no plan, so the kept
-- plan still carries no endpoint policy; its text recorded that the rule
-- did not apply, so the probe still runs and the count stays the visible
-- one.
DROP POLICY w598_endpoint ON pdb_edges_topology;
SET client_min_messages TO warning;
DROP ROLE IF EXISTS pdb_test_w605_late;
RESET client_min_messages;
CREATE ROLE pdb_test_w605_late;
CREATE POLICY w598_endpoint ON pdb_edges_topology AS RESTRICTIVE TO pdb_test_w605_late USING (
    EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = pdb_edges_topology.from_node)
    AND EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = pdb_edges_topology.to_node));
SET ROLE pdb_test_w598;
SELECT _pdb_scope_edge_text('clause', 'e') AS w605_ends_role \gset
PREPARE w605_kept AS SELECT count(*) FROM pdb_edges_topology e
  WHERE e.from_node BETWEEN 9598001 AND 9598009 :w605_ends_role;
EXECUTE w605_kept;
RESET ROLE;
GRANT pdb_test_w605_late TO pdb_test_w598;
SET ROLE pdb_test_w598;
BEGIN;
EXECUTE w605_kept;
SELECT public.w605_calls() > 0 AS probe_called;
COMMIT;
RESET ROLE;
DEALLOCATE w605_kept;
DROP POLICY w598_endpoint ON pdb_edges_topology;
DROP ROLE pdb_test_w605_late;
CREATE POLICY w598_endpoint ON pdb_edges_topology AS RESTRICTIVE USING (
    EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = pdb_edges_topology.from_node)
    AND EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = pdb_edges_topology.to_node));

DROP POLICY w598_all ON pdb_edges_topology;
DROP POLICY w598_endpoint ON pdb_edges_topology;
ALTER TABLE pdb_edges_topology DISABLE ROW LEVEL SECURITY;
DROP FUNCTION public.w605_guard(text, text);
DROP FUNCTION public.w605_calls();
RESET track_functions;

-- a topology graph: a source policy hides one of its nodes from the role
SET client_min_messages TO warning;
CREATE SCHEMA w598t;
CREATE TABLE w598t.person (id int PRIMARY KEY, hidden boolean NOT NULL);
CREATE TABLE w598t.knows (src int NOT NULL, dst int NOT NULL);
INSERT INTO w598t.person VALUES (1, false), (2, false), (3, false), (4, true);
INSERT INTO w598t.knows VALUES (1, 2), (2, 3), (3, 1), (4, 1), (4, 2);
ALTER TABLE w598t.person ENABLE ROW LEVEL SECURITY;
SELECT nodes_synced FROM pdb_mapped_graph_create_topology('w598_topo', 'w598t.person', ARRAY['id'],
       'W598T', ARRAY['id', 'hidden']);
SELECT pdb_mapped_graph_add_join_table('w598_topo', 'w598t.knows', ARRAY['src'], 'w598t.person',
       ARRAY['dst'], 'w598t.person', 'W598TK') IS NOT NULL AS w598t_joined;
RESET client_min_messages;
GRANT USAGE ON SCHEMA w598t TO pdb_test_w598;
GRANT SELECT ON w598t.person, w598t.knows TO pdb_test_w598;
CREATE POLICY w598t_visible ON w598t.person FOR SELECT TO pdb_test_w598 USING (NOT hidden);
-- the node-only policy on pdb_nodes is dropped, so the source's policy
-- alone hides the node
DROP POLICY w598_hide ON pdb_nodes;
DROP POLICY w598_all ON pdb_nodes;
ALTER TABLE pdb_nodes DISABLE ROW LEVEL SECURITY;
SET plexaridb.current_graph = 'w598_topo';
SELECT 'topology graph, as the superuser' AS shape,
       (SELECT count(*) FROM pdb_nodes WHERE node_type = 'W598T') AS topology_nodes_seen,
       pdb_triangle_count(true) AS triangles;
SET ROLE pdb_test_w598;
SELECT 'topology graph' AS shape,
       (SELECT count(*) FROM pdb_nodes WHERE node_type = 'W598T') AS topology_nodes_seen,
       (SELECT count(*) FROM pdb_degree_centrality('both', 100) d
        WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = d.node_id)) AS degree_names_unseen,
       pdb_triangle_count(true) AS triangles;
RESET ROLE;
-- a definer the superuser owns, called by the role the source policy
-- restricts: a topology graph applies its sources' row security only to
-- the statement's caller, so the read is refused rather than answered
-- with the owner's rows
CREATE FUNCTION public.w598_topo_definer() RETURNS bigint LANGUAGE sql SECURITY DEFINER
SET search_path = plexaridb, pg_catalog AS $f$ SELECT pdb_triangle_count(true) $f$;
SET ROLE pdb_test_w598;
DO $$
BEGIN
  RAISE NOTICE 'topology graph, superuser-owned definer: % triangles', public.w598_topo_definer();
EXCEPTION WHEN insufficient_privilege THEN
  RAISE NOTICE 'topology graph, superuser-owned definer: refused (%): %', SQLSTATE, SQLERRM;
END $$;
RESET ROLE;
DROP FUNCTION public.w598_topo_definer();
RESET plexaridb.current_graph;
ALTER TABLE pdb_nodes ENABLE ROW LEVEL SECURITY;
CREATE POLICY w598_all ON pdb_nodes USING (true);
CREATE POLICY w598_hide ON pdb_nodes AS RESTRICTIVE USING (node_id NOT IN (9598008, 9598009, 9598209));

-- ============================================================================
-- The sweep: every function of the schema that returns node ids and can
-- be called with its defaults, called by the restricted role.  Listed:
-- each that names a hidden node.  A function that raises is not listed.
-- None is: the SQL and PL/pgSQL bodies read through the scope helpers.
-- ============================================================================
SET ROLE pdb_test_w598;
CREATE TEMP TABLE w598_sweep (fn text, names_hidden boolean);
DO $$
DECLARE
  f record;
  hit boolean;
BEGIN
  FOR f IN
    SELECT p.oid::regprocedure AS sig, p.proname
    FROM pg_proc p
    WHERE p.pronamespace = 'plexaridb'::regnamespace AND p.proretset
      AND 'node_id' = ANY (p.proargnames) AND p.pronargs = p.pronargdefaults
      AND has_function_privilege(p.oid, 'EXECUTE')
    ORDER BY p.proname
  LOOP
    BEGIN
      SET LOCAL statement_timeout = '10s';
      EXECUTE format('SELECT bool_or(node_id IN (9598008, 9598009, 9598209)) FROM plexaridb.%I()', f.proname)
        INTO hit;
      INSERT INTO w598_sweep VALUES (f.proname, coalesce(hit, false));
    EXCEPTION WHEN OTHERS THEN
      NULL;
    END;
  END LOOP;
END $$;
SELECT fn AS names_a_hidden_node FROM w598_sweep WHERE names_hidden ORDER BY fn;
SELECT count(*) > 0 AS sweep_ran FROM w598_sweep;
RESET ROLE;

-- ============================================================================
-- The checks over every relationship that name ids, or act on them, and the
-- integrity checks, refuse for the restricted role: a relationship whose
-- end is hidden would look dangling, or read as a violation.  A role row
-- security does not restrict runs them.
-- ============================================================================
SET ROLE pdb_test_w598;
DO $$
DECLARE
  f text;
BEGIN
  FOREACH f IN ARRAY ARRAY['pdb_constraint_violations()', 'pdb_ranking_dangling_edges()',
                           'pdb_ranking_cleanup_dangling()', 'pdb_reserved_key_check()',
                           'pdb_scope_check()', 'pdb_list_ttl()', 'pdb_ranking_audit()',
                           'pdb_validate_graph_schema()', 'pdb_gql_validate_graph(''default'')']
  LOOP
    BEGIN
      EXECUTE format('SELECT count(*) FROM plexaridb.%s', f);
      RAISE NOTICE '%: answered', f;
    EXCEPTION WHEN insufficient_privilege THEN
      RAISE NOTICE '%: refused (%)', f, SQLERRM LIKE '%row security may hide nodes%';
    END;
  END LOOP;
END $$;
RESET ROLE;
SELECT count(*) AS superuser_violations FROM pdb_constraint_violations();

-- A kept plan run by one role, then another: the end probe's guard is
-- asked at each execution, so the restricted role's answer drops the
-- three relationships of the hidden node 9, in a generic plan and a
-- custom one alike.  The superuser runs it first; a superuser may SET ROLE
-- to any role without belonging to it, so no role is granted to it.
SET plan_cache_mode = force_generic_plan;
PREPARE w600_kept AS SELECT count(*) FROM plexaridb._pdb_scope_edges() e WHERE e.edge_type = 'W598K';
EXECUTE w600_kept;
SET ROLE pdb_test_w598;
EXECUTE w600_kept;
RESET ROLE;
DEALLOCATE w600_kept;
SET plan_cache_mode = force_custom_plan;
PREPARE w600_kept AS SELECT count(*) FROM plexaridb._pdb_scope_edges() e WHERE e.edge_type = 'W598K';
EXECUTE w600_kept;
SET ROLE pdb_test_w598;
EXECUTE w600_kept;
RESET ROLE;
DEALLOCATE w600_kept;
RESET plan_cache_mode;

-- The ordering case.  The helpers give consistent answers, not
-- confidentiality: the planner may run a caller's own cheap condition on a
-- row before the end probe, so a condition that fails on a hidden node's
-- row may raise.  Which runs first is the plan's choice; either way the
-- count, when there is one, is the visible rows' count and no more.
SET ROLE pdb_test_w598;
DO $$
DECLARE n bigint;
BEGIN
  SELECT count(*) INTO n FROM plexaridb._pdb_scope_topology() t
  WHERE 1 / (t.from_node - 9598009) IS NOT NULL;
  RAISE NOTICE 'caller''s condition: answered the visible rows only (%)', n = 6;
EXCEPTION WHEN division_by_zero THEN
  RAISE NOTICE 'caller''s condition: answered the visible rows only (%)', true;
END $$;
RESET ROLE;


DROP POLICY w598_all ON pdb_nodes;
DROP POLICY w598_hide ON pdb_nodes;
ALTER TABLE pdb_nodes DISABLE ROW LEVEL SECURITY;
DROP FUNCTION public.w598_probes();
DROP FUNCTION public.w598_mini();
DROP FUNCTION public.w598_plan(text);
DROP OWNED BY pdb_test_w598;
DROP OWNED BY pdb_test_w598_bypass;
DROP OWNED BY pdb_test_w598_owner;
DROP OWNED BY pdb_test_w598_edges;
DROP ROLE pdb_test_w598;
DROP ROLE pdb_test_w598_bypass;
DROP ROLE pdb_test_w598_owner;
DROP ROLE pdb_test_w598_edges;
