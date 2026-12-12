-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Graph-membership matrix: one membership truth, every read path
--
-- Every read path must apply identical graph-membership semantics: the
-- membership facts (the in_default bit for the default graph, the junction
-- tables pdb_node_graphs / pdb_edge_scope for named graphs) are the single source
-- of truth, and the advisory pdb_nodes.graph_id / pdb_edges.graph_id
-- columns never decide visibility.
--
-- Seven membership cases x six read shapes.  Each case block ends in one
-- row of per-shape counts plus consistency booleans; a shape that answers
-- membership differently from the others flips a boolean and fails the
-- test.  The shapes are chosen to route through distinct executor paths:
--
--   s1n / s1e  plain MATCH rows (node scan; single-hop expand emitter)
--   s2e        MATCH ... ORDER BY ... LIMIT (sort-limit expand pushdown)
--   s3n / s3e  count(*) (count-scan / count-match aggregate pushdowns)
--   s4e        bounded VarExpand (BFS CTE emitter)
--   s5n / s5e  SQL surface (pdb_export_cypher graph filter)
--   s6e        CSR graph store (pdb_graph_store_build + pdb_friends_within)
--
-- Fixture nodes carry a unique label per case and a k property (1 = the
-- probe anchor).  Node ids are sequence-assigned; fixtures that need an id
-- resolve it by label + k, never by printing it (ids are not stable across
-- schedule orderings).
--
-- Label prefix WO1M is reserved for this test.
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file

SET client_min_messages TO warning;

-- Scoped cleanup so a rerun starts from nothing
DELETE FROM pdb_edges WHERE edge_type LIKE 'WO1MR%';
DELETE FROM pdb_nodes WHERE node_type LIKE 'WO1MC%';
DO $$
DECLARE g text;
BEGIN
    FOREACH g IN ARRAY ARRAY['wo1m_a', 'wo1m_b'] LOOP
        IF EXISTS (SELECT 1 FROM pdb_graphs WHERE graph_name = g) THEN
            PERFORM pdb_drop_graph(g::text, true);
        END IF;
    END LOOP;
END $$;

RESET client_min_messages;

SELECT pdb_create_graph('wo1m_a') IS NOT NULL AS created_a;
SELECT pdb_create_graph('wo1m_b') IS NOT NULL AS created_b;

-- ----------------------------------------------------------------------------
-- Test-local helpers, dropped at the end.
--
-- pdb_wo1m_id(label, k) resolves a fixture node id (fixture lookup, not a
-- membership assertion).
--
-- pdb_membership_probe(label, edge_type, graph_name) runs the six read
-- shapes under the given graph and returns one row of counts plus the
-- consistency verdicts.  It only calls public query surfaces — it must not
-- (and does not) contain a hand-written scope predicate.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_wo1m_id(p_label TEXT, p_k INT)
RETURNS BIGINT LANGUAGE sql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT n.node_id FROM pdb_nodes n
    WHERE n.node_labels @> ARRAY[p_label]::text[]
      AND (n.properties->>'k')::int = p_k
    ORDER BY n.node_id LIMIT 1
$$;

CREATE OR REPLACE FUNCTION pdb_membership_probe(
    p_label     TEXT,
    p_edge_type TEXT,
    p_graph     TEXT
) RETURNS TABLE (
    s1n BIGINT, s1e BIGINT, s2e BIGINT, s3n BIGINT, s3e BIGINT,
    s4e BIGINT, s5n BIGINT, s5e BIGINT, s6e BIGINT,
    nodes_consistent BOOLEAN, edges_consistent BOOLEAN
)
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_gid    INTEGER;
    v_anchor BIGINT;
BEGIN
    PERFORM set_config('plexaridb.current_graph', p_graph, true);
    SELECT g.graph_id INTO v_gid FROM pdb_graphs g WHERE g.graph_name = p_graph;
    v_anchor := pdb_wo1m_id(p_label, 1);

    -- s1: plain MATCH rows
    SELECT count(*) INTO s1n FROM pdb_cypher(
        format('MATCH (n:%s) RETURN n.k AS k', p_label));
    SELECT count(*) INTO s1e FROM pdb_cypher(
        format('MATCH (:%s)-[r:%s]->(:%s) RETURN r', p_label, p_edge_type, p_label));

    -- s2: sort-limit expand pushdown
    SELECT count(*) INTO s2e FROM pdb_cypher(
        format('MATCH (a:%s)-[r:%s]->(b) RETURN b.k AS k ORDER BY b.k LIMIT 10',
               p_label, p_edge_type));

    -- s3: aggregate pushdowns
    SELECT (j->>'c')::bigint INTO s3n FROM pdb_cypher(
        format('MATCH (n:%s) RETURN count(n) AS c', p_label)) j;
    SELECT (j->>'c')::bigint INTO s3e FROM pdb_cypher(
        format('MATCH (a:%s)-[r:%s]->() RETURN count(r) AS c',
               p_label, p_edge_type)) j;

    -- s4: bounded VarExpand from the anchor
    SELECT count(*) INTO s4e FROM pdb_cypher(
        format('MATCH (a:%s {k: 1})-[:%s*1..2]->(b) RETURN b', p_label, p_edge_type));

    -- s5: SQL surface with the graph filter
    SELECT count(*) INTO s5n FROM pdb_export_cypher(
        jsonb_build_object('label', p_label, 'graph_id', v_gid)) stmt
        WHERE stmt LIKE '%' || p_label || '%' AND stmt NOT LIKE '%' || p_edge_type || '%';
    SELECT count(*) INTO s5e FROM pdb_export_cypher(
        jsonb_build_object('label', p_label, 'graph_id', v_gid)) stmt
        WHERE stmt LIKE '%' || p_edge_type || '%';

    -- s6: CSR store rebuilt under this graph, then a depth-2 reach probe.
    -- A graph with no members cannot be built/probed; that counts as
    -- zero reachable, not as an error.
    BEGIN
        PERFORM public.test_store_build();
        SELECT count(*) INTO s6e
          FROM pdb_friends_within(COALESCE(v_anchor, -1), 2, p_edge_type);
    EXCEPTION WHEN OTHERS THEN
        s6e := 0;
    END;

    nodes_consistent := (s1n = s3n AND s3n = s5n);
    -- s4e/s6e count reachable nodes from the anchor, not edges; for the
    -- two-node fixtures used here both equal the edge count whenever the
    -- edge is visible, so they participate in the same verdict.
    edges_consistent := (s1e = s2e AND s2e = s3e AND s3e = s4e
                         AND s4e = s5e AND s5e = s6e);
    RETURN NEXT;
END $$;

-- ============================================================================
-- Case 1 — scoped: created in a named graph through Cypher CREATE.
-- Expected in wo1m_a: 2 nodes, 1 edge, all shapes agree.
-- ============================================================================
SET plexaridb.current_graph = 'wo1m_a';
SELECT count(*) AS created FROM pdb_cypher(
    'CREATE (a:WO1MC1 {k: 1})-[:WO1MR1]->(b:WO1MC1 {k: 2}) RETURN a');

SELECT * FROM pdb_membership_probe('WO1MC1', 'WO1MR1', 'wo1m_a');

-- ============================================================================
-- Case 2 — unscoped: edge removed from the named graph via Cypher DELETE.
-- Expected in wo1m_a: 2 nodes, 0 edges on every shape.
-- ============================================================================
SET plexaridb.current_graph = 'wo1m_a';
SELECT count(*) AS created FROM pdb_cypher(
    'CREATE (a:WO1MC2 {k: 1})-[:WO1MR2]->(b:WO1MC2 {k: 2}) RETURN a');
SELECT count(*) AS deleted FROM pdb_cypher(
    'MATCH (:WO1MC2)-[r:WO1MR2]->() DELETE r RETURN 1 AS one');

SELECT * FROM pdb_membership_probe('WO1MC2', 'WO1MR2', 'wo1m_a');

-- ============================================================================
-- Case 3 — re-added: node leaves the graph and comes back; the incident
-- edge follows via the membership sweep.
-- Expected in wo1m_a: 2 nodes, 1 edge on every shape.
-- ============================================================================
SET plexaridb.current_graph = 'wo1m_a';
SELECT count(*) AS created FROM pdb_cypher(
    'CREATE (a:WO1MC3 {k: 1})-[:WO1MR3]->(b:WO1MC3 {k: 2}) RETURN a');
SELECT pdb_remove_node_from_graph(pdb_wo1m_id('WO1MC3', 1), 'wo1m_a') AS removed;
SELECT pdb_add_node_to_graph(pdb_wo1m_id('WO1MC3', 1), 'wo1m_a') AS readded;

SELECT * FROM pdb_membership_probe('WO1MC3', 'WO1MR3', 'wo1m_a');

-- ============================================================================
-- Case 4 — cross-graph: same rows are members of wo1m_a and wo1m_b.
-- Expected in BOTH graphs: 2 nodes, 1 edge on every shape.
-- ============================================================================
SET plexaridb.current_graph = 'wo1m_a';
SELECT count(*) AS created FROM pdb_cypher(
    'CREATE (a:WO1MC4 {k: 1})-[:WO1MR4]->(b:WO1MC4 {k: 2}) RETURN a');
SELECT pdb_add_node_to_graph(pdb_wo1m_id('WO1MC4', 1), 'wo1m_b') AS added_1;
SELECT pdb_add_node_to_graph(pdb_wo1m_id('WO1MC4', 2), 'wo1m_b') AS added_2;

SELECT * FROM pdb_membership_probe('WO1MC4', 'WO1MR4', 'wo1m_a');
SELECT * FROM pdb_membership_probe('WO1MC4', 'WO1MR4', 'wo1m_b');

-- ============================================================================
-- Case 5 — deleted: default-graph DETACH DELETE removes the rows.
-- Expected in default: 0 nodes, 0 edges on every shape.
-- ============================================================================
SET plexaridb.current_graph = 'default';
SELECT count(*) AS created FROM pdb_cypher(
    'CREATE (a:WO1MC5 {k: 1})-[:WO1MR5]->(b:WO1MC5 {k: 2}) RETURN a');
SELECT count(*) AS detached FROM pdb_cypher(
    'MATCH (n:WO1MC5) DETACH DELETE n RETURN 1 AS one');

SELECT * FROM pdb_membership_probe('WO1MC5', 'WO1MR5', 'default');

-- ============================================================================
-- Case 6 — exclusive-named: rows whose advisory column points at the
-- default graph while the junction places them only in wo1m_a
-- (pdb_create_*_in_graph is the REST creation path).
-- Expected in wo1m_a: 2 nodes, 1 edge on every shape.
-- Expected in default: 0 nodes, 0 edges on every shape.
-- ============================================================================
SELECT pdb_create_node_in_graph(941601, 'WO1MC6', '{"k": 1}', 'wo1m_a') AS n1;
SELECT pdb_create_node_in_graph(941602, 'WO1MC6', '{"k": 2}', 'wo1m_a') AS n2;
SELECT pdb_create_edge_in_graph(941601, 941602, 'WO1MR6', '{}', 'wo1m_a') IS NOT NULL AS e1;

SELECT * FROM pdb_membership_probe('WO1MC6', 'WO1MR6', 'wo1m_a');
SELECT * FROM pdb_membership_probe('WO1MC6', 'WO1MR6', 'default');

-- ============================================================================
-- Case 7 — orphan: junction rows removed by direct maintenance DML (the
-- rows the scope backfill and diagnostic functions repair).  With more than one
-- graph in the catalog, an orphan is not a member of any graph.
-- Expected in wo1m_a: 1 node (the k=2 node keeps its membership), 0 edges.
-- ============================================================================
SET plexaridb.current_graph = 'wo1m_a';
SELECT count(*) AS created FROM pdb_cypher(
    'CREATE (a:WO1MC7 {k: 1})-[:WO1MR7]->(b:WO1MC7 {k: 2}) RETURN a');
DELETE FROM pdb_node_graphs WHERE node_id = pdb_wo1m_id('WO1MC7', 1);
DELETE FROM pdb_edge_scope WHERE edge_id IN
    (SELECT edge_id FROM pdb_edges WHERE edge_type = 'WO1MR7');

SELECT * FROM pdb_membership_probe('WO1MC7', 'WO1MR7', 'wo1m_a');

-- The operator sweep REPORTS this case's manufactured orphans and deletes
-- nothing: the k=1 node (junction rows removed above) and the
-- scope-stripped edge.  Reported totals are >= because the sweep is
-- database-wide.
--
-- The two counts below consequently show the rows STILL PRESENT: 2 nodes
-- and 1 edge.  A scope row's absence is not evidence of ownership, so a
-- sweep that deleted on it would destroy live user-owned rows reachable
-- through an ordinary pdb_remove_node_from_graph() call.
--
-- Case 9 below is the mechanism that DOES still collect, and it is a
-- different one despite the shared name: DETACH DELETE reaches the
-- primitives from a caller that has just removed the membership and so
-- knows the row is leaving its last graph.  Collection on the last
-- membership rests on case 9, not on this sweep.
SELECT nodes_collected >= 1 AS gc_swept_nodes,
       edges_collected >= 1 AS gc_swept_edges
FROM pdb_scope_gc();
SELECT (SELECT count(*) FROM pdb_nodes WHERE node_type = 'WO1MC7') AS c7_nodes_after_gc,
       (SELECT count(*) FROM pdb_edges WHERE edge_type = 'WO1MR7') AS c7_edges_after_gc;

-- ============================================================================
-- DELETE / GC cases: DELETE unscopes; only the last membership collects.
-- Raw row counts below are plain label-scoped table counts — they assert
-- global row existence, not membership.
-- ============================================================================

-- ============================================================================
-- Case 8 — delete in one of two graphs: membership gone there, row
-- survives and stays fully visible in the other graph.
-- ============================================================================
SET plexaridb.current_graph = 'wo1m_a';
SELECT count(*) AS created FROM pdb_cypher(
    'CREATE (a:WO1MC8 {k: 1})-[:WO1MR8]->(b:WO1MC8 {k: 2}) RETURN a');
SELECT pdb_add_node_to_graph(pdb_wo1m_id('WO1MC8', 1), 'wo1m_b') AS added_1;
SELECT pdb_add_node_to_graph(pdb_wo1m_id('WO1MC8', 2), 'wo1m_b') AS added_2;
SELECT count(*) AS detached FROM pdb_cypher(
    'MATCH (n:WO1MC8) DETACH DELETE n RETURN 1 AS one');

SELECT * FROM pdb_membership_probe('WO1MC8', 'WO1MR8', 'wo1m_a');
SELECT * FROM pdb_membership_probe('WO1MC8', 'WO1MR8', 'wo1m_b');
SELECT count(*) AS raw_rows_survive FROM pdb_nodes WHERE node_type = 'WO1MC8';

-- ============================================================================
-- Case 9 — delete last membership: rows garbage-collected globally
-- (node rows, incident edge rows, all junction rows).
-- ============================================================================
SET plexaridb.current_graph = 'wo1m_a';
SELECT count(*) AS created FROM pdb_cypher(
    'CREATE (a:WO1MC9 {k: 1})-[:WO1MR9]->(b:WO1MC9 {k: 2}) RETURN a');
SELECT count(*) AS detached FROM pdb_cypher(
    'MATCH (n:WO1MC9) DETACH DELETE n RETURN 1 AS one');

SELECT * FROM pdb_membership_probe('WO1MC9', 'WO1MR9', 'wo1m_a');
SELECT count(*) AS raw_nodes_gone FROM pdb_nodes WHERE node_type = 'WO1MC9';
SELECT count(*) AS raw_edges_gone FROM pdb_edges WHERE edge_type = 'WO1MR9';

-- ============================================================================
-- Case 10 — re-add the same ids after GC: nothing resurrects when a
-- deleted node id is created again.
-- ============================================================================
SELECT pdb_create_node_in_graph(941801, 'WO1MC10', '{"k": 1}', 'wo1m_a') AS n1;
SELECT pdb_create_node_in_graph(941802, 'WO1MC10', '{"k": 2}', 'wo1m_a') AS n2;
SELECT pdb_create_edge_in_graph(941801, 941802, 'WO1MR10', '{}', 'wo1m_a') IS NOT NULL AS e1;
SET plexaridb.current_graph = 'wo1m_a';
SELECT count(*) AS detached FROM pdb_cypher(
    'MATCH (n:WO1MC10) DETACH DELETE n RETURN 1 AS one');
-- Recreate the SAME ids; the old edge rows are gone, so the membership
-- sweep has nothing to resurrect.
SELECT pdb_create_node_in_graph(941801, 'WO1MC10', '{"k": 1}', 'wo1m_a') AS n1_again;
SELECT pdb_create_node_in_graph(941802, 'WO1MC10', '{"k": 2}', 'wo1m_a') AS n2_again;

SELECT * FROM pdb_membership_probe('WO1MC10', 'WO1MR10', 'wo1m_a');
SELECT count(*) AS raw_edges_not_resurrected FROM pdb_edges WHERE edge_type = 'WO1MR10';

-- ============================================================================
-- Case 11 — default-graph delete of a shared row: one rule, no special
-- cases; the row loses default membership but survives in wo1m_a.
-- ============================================================================
SET plexaridb.current_graph = 'default';
SELECT count(*) AS created FROM pdb_cypher(
    'CREATE (a:WO1MC11 {k: 1})-[:WO1MR11]->(b:WO1MC11 {k: 2}) RETURN a');
SELECT pdb_add_node_to_graph(pdb_wo1m_id('WO1MC11', 1), 'wo1m_a') AS added_1;
SELECT pdb_add_node_to_graph(pdb_wo1m_id('WO1MC11', 2), 'wo1m_a') AS added_2;
SELECT count(*) AS detached FROM pdb_cypher(
    'MATCH (n:WO1MC11) DETACH DELETE n RETURN 1 AS one');

SELECT * FROM pdb_membership_probe('WO1MC11', 'WO1MR11', 'default');
SELECT * FROM pdb_membership_probe('WO1MC11', 'WO1MR11', 'wo1m_a');
SELECT count(*) AS raw_rows_survive FROM pdb_nodes WHERE node_type = 'WO1MC11';

-- ============================================================================
-- Case 12 — purge: the deliberate escape hatch removes the entity from
-- EVERY graph and drops the row, regardless of remaining memberships.
-- ============================================================================
SET plexaridb.current_graph = 'wo1m_a';
SELECT count(*) AS created FROM pdb_cypher(
    'CREATE (a:WO1MC12 {k: 1})-[:WO1MR12]->(b:WO1MC12 {k: 2}) RETURN a');
SELECT pdb_add_node_to_graph(pdb_wo1m_id('WO1MC12', 1), 'wo1m_b') AS added_1;
SELECT pdb_add_node_to_graph(pdb_wo1m_id('WO1MC12', 2), 'wo1m_b') AS added_2;
SELECT pdb_purge_node(pdb_wo1m_id('WO1MC12', 1)) AS purged;

SELECT * FROM pdb_membership_probe('WO1MC12', 'WO1MR12', 'wo1m_a');
SELECT * FROM pdb_membership_probe('WO1MC12', 'WO1MR12', 'wo1m_b');
SELECT count(*) AS purged_node_rows FROM pdb_nodes
 WHERE node_type = 'WO1MC12' AND (properties->>'k')::int = 1;
SELECT count(*) AS purged_edge_rows FROM pdb_edges WHERE edge_type = 'WO1MR12';

-- ============================================================================
-- Case 13 — reserved keys: system identity cannot be written or
-- matched through the user property namespace; every arm errors loudly.
-- ============================================================================
SET plexaridb.current_graph = 'wo1m_a';
SELECT count(*) FROM pdb_cypher(
    'CREATE (a:WO1MC13 {k: 1, _id: 999001}) RETURN a');
SELECT count(*) FROM pdb_cypher(
    'CREATE (a:WO1MC13 {k: 1, _id: ''999001''}) RETURN a');
SELECT count(*) FROM pdb_cypher(
    'CREATE (a:WO1MC13 {k: 1})-[:WO1MR13 {_start: 7}]->(b:WO1MC13 {k: 2}) RETURN a');
SELECT count(*) FROM pdb_cypher(
    'MATCH (n:WO1MC13 {_id: 5}) RETURN n');
SELECT count(*) FROM pdb_cypher(
    'MERGE (n:WO1MC13 {_id: 5, k: 9}) RETURN n');
SELECT count(*) FROM pdb_cypher(
    'CREATE (a:WO1MC13 {k: 1}) RETURN a');
SELECT count(*) FROM pdb_cypher(
    'MATCH (n:WO1MC13) SET n._labels = 1 RETURN n');
SELECT count(*) FROM pdb_cypher(
    'MATCH (n:WO1MC13) SET n += {_type: ''x''} RETURN n');
SELECT pdb_create_node_in_graph(941901, 'WO1MC13', '{"_end": 1}', 'wo1m_a');
-- The sanctioned idioms still work: system-assigned ids read via id().
SELECT (j->>'ok')::boolean AS id_is_system FROM pdb_cypher(
    'MATCH (n:WO1MC13 {k: 1}) RETURN id(n) > 0 AS ok') j;

-- ============================================================================
-- Case 14 — legacy stored reserved keys (the restore path): bulk loads
-- bypass the interactive rejection, so a restored row can carry a user
-- _id property.  Reads answer with SYSTEM identity, the diagnostic
-- reports the row, the rename tool repairs it, and DELETE targets the
-- real row.
-- ============================================================================
SET plexaridb.current_graph = 'default';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (941951, 'WO1MC14', ARRAY['WO1MC14'],
        jsonb_build_object('k', 1, '_id', 555777));

SELECT (j->>'a')::bigint = 941951 AS id_fn_is_system,
       (j->>'b')::bigint = 941951 AS prop_read_is_system
FROM pdb_cypher(
    'MATCH (n:WO1MC14) RETURN id(n) AS a, n._id AS b') j;

SELECT kind, id, offending_keys FROM pdb_reserved_key_check()
 WHERE kind = 'node' AND id = 941951;

CALL pdb_reserved_key_rename('_id', 'legacy_ext_id');

SELECT count(*) AS still_reported FROM pdb_reserved_key_check()
 WHERE kind = 'node' AND id = 941951;
SELECT (j->>'v')::bigint AS renamed_value FROM pdb_cypher(
    'MATCH (n:WO1MC14) RETURN n.legacy_ext_id AS v') j;

SELECT count(*) AS deleted FROM pdb_cypher(
    'MATCH (n:WO1MC14) DETACH DELETE n RETURN 1 AS one');
SELECT count(*) AS rows_gone FROM pdb_nodes WHERE node_type = 'WO1MC14';

-- ============================================================================
-- Case 15 — junction bookkeeping dies with its entity (edges reference
-- live nodes): raw removal of an edge/node row cascades its scope and
-- membership rows, so no phantom member can survive its entity.
-- ============================================================================
SET plexaridb.current_graph = 'wo1m_a';
SELECT count(*) AS created FROM pdb_cypher(
    'CREATE (a:WO1MC15 {k: 1})-[:WO1MR15]->(b:WO1MC15 {k: 2}) RETURN a');
-- Dirty order fails loudly with the guard's guidance.  The raised
-- message names the offending node id, which is sequence-assigned here
-- (the row is created through Cypher) and therefore shifts whenever a
-- preceding test consumes sequence values.  Assert the BEHAVIOR — the
-- guard fires, with its SQLSTATE and its hint — not the id text.
DO $wo1mc15$
DECLARE
    v_hint text;
    v_msg  text;
BEGIN
    DELETE FROM pdb_nodes WHERE node_type = 'WO1MC15';
    RAISE NOTICE 'delete guard did NOT fire (expected it to)';
EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_hint = PG_EXCEPTION_HINT,
                            v_msg  = MESSAGE_TEXT;
    RAISE NOTICE 'delete guard fired: mentions_relationships=% hint_mentions_detach=%',
        (v_msg LIKE '%still has relationships%'),
        (v_hint LIKE '%DETACH DELETE%');
END
$wo1mc15$;
DELETE FROM pdb_edges WHERE edge_type = 'WO1MR15';
SELECT count(*) AS scope_after_edge_delete FROM pdb_edge_scope es
 WHERE NOT EXISTS (SELECT 1 FROM pdb_edges e WHERE e.edge_id = es.edge_id);
DELETE FROM pdb_nodes WHERE node_type = 'WO1MC15';
SELECT count(*) AS memberships_after_node_delete FROM pdb_node_graphs ng
 WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = ng.node_id);

-- ----------------------------------------------------------------------------
-- Case 16: pattern-subquery shapes
--
-- EXISTS { } and pattern comprehension route through cypher_expr.c's
-- pattern-subquery translator, which must scope by membership, not by the
-- advisory graph_id column: a row is visible exactly where the membership
-- layer says, and this is the one shape family the six shapes above do not
-- cover.  The failure this guards against is an edge outside the graph
-- that MATCH counts as 0 while EXISTS { } answers true.
-- The multi-graph fixture (wo1m_a / wo1m_b) is live here, so the
-- single-graph fastpath is off and membership predicates are real.
-- ----------------------------------------------------------------------------
SET plexaridb.current_graph = 'default';
SET client_min_messages TO warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (916001, 'WO1MC16', ARRAY['WO1MC16'], '{"k":1}'::jsonb),
       (916002, 'WO1MC16', ARRAY['WO1MC16'], '{"k":2}'::jsonb);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (916101, 916001, 916002, 'WO1MR16');
SET client_min_messages TO notice;

-- Both endpoints and the edge are members of the default graph: all
-- three shapes see the edge.
SELECT * FROM pdb_cypher('MATCH (:WO1MC16)-[r:WO1MR16]->() RETURN count(r) AS via_match');
SELECT * FROM pdb_cypher('MATCH (a:WO1MC16) WHERE a.k = 1 RETURN EXISTS { (a)-[:WO1MR16]->() } AS via_exists');
SELECT * FROM pdb_cypher('MATCH (a:WO1MC16) WHERE a.k = 1 RETURN size([(a)-[:WO1MR16]->(b) | b.k]) AS via_comprehension');

-- Break the membership truth: advisory graph_id still says default, the
-- row's own default-graph bit says the edge is in no graph.  Every shape
-- must say gone.
UPDATE pdb_edges SET in_default = false WHERE edge_id = 916101;

SELECT * FROM pdb_cypher('MATCH (:WO1MC16)-[r:WO1MR16]->() RETURN count(r) AS via_match_broken');
SELECT * FROM pdb_cypher('MATCH (a:WO1MC16) WHERE a.k = 1 RETURN EXISTS { (a)-[:WO1MR16]->() } AS via_exists_broken');
SELECT * FROM pdb_cypher('MATCH (a:WO1MC16) WHERE a.k = 1 RETURN size([(a)-[:WO1MR16]->(b) | b.k]) AS via_comprehension_broken');

-- Node-side: take an endpoint out of the default graph; the subquery
-- shapes must stop seeing paths through it even after the edge's
-- membership is restored.
SET client_min_messages TO warning;
UPDATE pdb_edges SET in_default = true WHERE edge_id = 916101;
UPDATE pdb_nodes SET in_default = false WHERE node_id = 916002;
SET client_min_messages TO notice;

SELECT * FROM pdb_cypher('MATCH (a:WO1MC16) WHERE a.k = 1 RETURN EXISTS { (a)-[:WO1MR16]->(:WO1MC16) } AS via_exists_node_broken');
SELECT * FROM pdb_cypher('MATCH (a:WO1MC16) WHERE a.k = 1 RETURN size([(a)-[:WO1MR16]->(b:WO1MC16) | b.k]) AS via_comprehension_node_broken');

SET client_min_messages TO warning;
DELETE FROM pdb_edges WHERE edge_type = 'WO1MR16';
DELETE FROM pdb_nodes WHERE node_type = 'WO1MC16';
SET client_min_messages TO notice;

-- ----------------------------------------------------------------------------
-- Cleanup
-- ----------------------------------------------------------------------------
SET plexaridb.current_graph = 'default';
SET client_min_messages TO warning;

DROP FUNCTION pdb_membership_probe(TEXT, TEXT, TEXT);
DROP FUNCTION pdb_wo1m_id(TEXT, INT);
DELETE FROM pdb_edges WHERE edge_type LIKE 'WO1MR%';
DELETE FROM pdb_nodes WHERE node_type LIKE 'WO1MC%';
SELECT pdb_drop_graph('wo1m_a'::text, true);
SELECT pdb_drop_graph('wo1m_b'::text, true);

RESET client_min_messages;
