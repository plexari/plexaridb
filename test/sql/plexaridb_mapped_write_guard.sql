-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ===========================================================================
-- Mapped Graph write guard, SQL layer.
--
-- The Cypher engine's C guard cannot reach SQL-layer writes:
-- apoc_create_setproperty is a SQL function issuing its own UPDATE pdb_nodes,
-- so the C guard is never on the call stack.  Unguarded, the write succeeds,
-- the store diverges from the source, and the next refresh silently discards
-- it.  Triggers on pdb_nodes and pdb_edges close that path.
--
-- The assertions below run in a FIXED order.  The order is not cosmetic: a
-- guard that blocks the sync breaks registration entirely, which is worse
-- than the lost write it prevents, so the sync is shown working BEFORE any
-- refusal is asserted.
--
--   1. the sync still works
--   2. the exemption dies on error
--   3. the refusals
--   4. native (non-synced) rows stay writable
--
-- The labels this file creates start with W26 and its ids with 927.
-- ===========================================================================

CREATE EXTENSION IF NOT EXISTS plexaridb;
SET search_path = plexaridb, public;

CREATE SCHEMA IF NOT EXISTS w26app;
DROP TABLE IF EXISTS w26app.w26_child, w26app.w26_parent CASCADE;
CREATE TABLE w26app.w26_parent (id BIGINT PRIMARY KEY, v TEXT);
CREATE TABLE w26app.w26_child  (id BIGINT PRIMARY KEY,
                                parent_id BIGINT REFERENCES w26app.w26_parent(id));
INSERT INTO w26app.w26_parent VALUES (1, 'a'), (2, 'b');
INSERT INTO w26app.w26_child  VALUES (10, 1), (11, 2);

-- ---------------------------------------------------------------------------
-- STEP 1: the sync must still work.  Asserted FIRST, per the order above.
--
-- The edge count is the load-bearing half: if the sync exemption were
-- broken, registration would sync 0 edges rather than fail loudly, and a
-- node-only assertion would pass on that broken state.  (Edges are guarded
-- by the RESERVED-TYPE rule, not by node provenance -- see the per-type edge
-- guard section below.)
-- ---------------------------------------------------------------------------
SELECT total_tables, total_fks, total_nodes > 0 AS has_nodes, total_edges > 0 AS has_edges
FROM pdb_mapped_graph_auto_register('w26g', ARRAY['w26app']);

-- Full refresh must work, and a source change must reach the graph.
UPDATE w26app.w26_parent SET v = 'CHANGED' WHERE id = 1;
SELECT sum(nodes_synced) > 0 AS refresh_synced_nodes
FROM pdb_mapped_graph_refresh('w26g');

SELECT n.properties->>'v' AS graph_sees_source_change
FROM pdb_nodes n
JOIN pdb_mapped_node_map m ON m.node_id = n.node_id
WHERE m.source_table = 'w26_parent' AND m.source_pk = ARRAY['1'];

-- ---------------------------------------------------------------------------
-- STEP 2: the exemption must not survive an error.
--
-- SET LOCAL is scoped to the transaction, so a sync that raises mid-run
-- cannot leave the guard disabled for the rest of the session.  Without this
-- property one failed refresh would silently turn the guard off -- a far
-- worse failure than the bug, because it is invisible.
-- ---------------------------------------------------------------------------
DO $$
BEGIN
    BEGIN
        PERFORM pdb_mapped_graph_sync_nodes('no_such_graph_w26', 'w26app', 'w26_parent');
    EXCEPTION WHEN OTHERS THEN
        NULL;   -- expected; the check is the flag afterwards
    END;
END $$;

SELECT _pdb_mapped_sync_in_progress() AS flag_after_failed_sync;

-- ---------------------------------------------------------------------------
-- STEP 3: the refusals.  Three SQL-layer write paths.
-- ---------------------------------------------------------------------------

-- 3a. apoc.create.setProperty -- the SQL-layer write the C guard cannot see.
SET plexaridb.current_graph = 'w26g';
DO $$
DECLARE ok BOOLEAN := false;
BEGIN
    BEGIN
        PERFORM pdb_cypher('MATCH (n:W26_parent) CALL apoc.create.setProperty(n, "v", "APOC") YIELD node RETURN 1');  -- label-absent: the mapped graph maps table w26_parent to this label
    EXCEPTION WHEN feature_not_supported THEN
        ok := true;
    END;
    RAISE NOTICE 'apoc write refused: %', ok;
END $$;

-- 3b. a raw SQL UPDATE, reaching the table with no procedure in between.
DO $$
DECLARE ok BOOLEAN := false;
BEGIN
    BEGIN
        UPDATE pdb_nodes SET properties = properties || '{"v":"RAW"}'::jsonb
         WHERE node_id IN (SELECT node_id FROM pdb_mapped_node_map
                            WHERE source_table = 'w26_parent');
    EXCEPTION WHEN feature_not_supported THEN
        ok := true;
    END;
    RAISE NOTICE 'raw UPDATE refused: %', ok;
END $$;

-- 3c. a raw SQL DELETE -- a separate trigger from 3b, so it needs its own
-- case.  (The two are split so neither tests TG_OP on its hot path.)
DO $$
DECLARE ok BOOLEAN := false;
BEGIN
    BEGIN
        DELETE FROM pdb_nodes
         WHERE node_id IN (SELECT node_id FROM pdb_mapped_node_map
                            WHERE source_table = 'w26_parent');
    EXCEPTION WHEN feature_not_supported THEN
        ok := true;
    END;
    RAISE NOTICE 'raw DELETE refused: %', ok;
END $$;

-- 3d. moving a copied node onto the default graph.  Every guard skips graph
-- 1, so a move there would leave the node writable; the update is judged by
-- the row it changes and refused, alone and with a value change.
UPDATE pdb_nodes SET graph_id = 1
 WHERE node_id IN (SELECT node_id FROM pdb_mapped_node_map
                    WHERE source_table = 'w26_parent');
UPDATE pdb_nodes SET graph_id = 1, properties = properties || '{"v":"MOVED"}'::jsonb
 WHERE node_id IN (SELECT node_id FROM pdb_mapped_node_map
                    WHERE source_table = 'w26_parent');
SELECT count(*) AS copied_parents_still_in_their_graph
  FROM pdb_mapped_node_map m
 WHERE m.source_table = 'w26_parent' AND pdb_node_in_graph_id(m.node_id, m.graph_id);

-- The write must not have landed.  Asserting the refusal alone would pass
-- if the guard raised AFTER the row changed.
SELECT n.properties->>'v' AS value_unchanged_after_refusals
FROM pdb_nodes n
JOIN pdb_mapped_node_map m ON m.node_id = n.node_id
WHERE m.source_table = 'w26_parent' AND m.source_pk = ARRAY['1'];

-- ---------------------------------------------------------------------------
-- STEP 4: native rows in a registered graph stay writable.
--
-- The case a graph-level blanket rule would silently break: a node
-- created directly in Cypher is NOT in pdb_mapped_node_map, survives
-- refresh, and behaves like any native row.  This is the discriminating test
-- for row-level vs graph-level guarding -- it fails on a blanket guard while
-- every assertion above still passes.
-- ---------------------------------------------------------------------------
SELECT pdb_cypher('CREATE (n:W26Native {v: "native", nid: 927001}) RETURN 1') IS NOT NULL AS created_native;

SELECT count(*) = 0 AS native_row_not_in_mapped_map
FROM pdb_nodes n
JOIN pdb_mapped_node_map m ON m.node_id = n.node_id
WHERE n.node_type = 'W26Native';

SELECT pdb_cypher('MATCH (n:W26Native) SET n.v = "updated" RETURN 1') IS NOT NULL AS native_row_still_writable;

SELECT properties->>'v' AS native_value_after_update
FROM pdb_nodes WHERE node_type = 'W26Native';

-- ---------------------------------------------------------------------------
-- The default graph pays nothing: graph_id <= 1 short-circuits before any
-- lookup.  Asserted because it is the fast path the whole design depends on.
-- ---------------------------------------------------------------------------
INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id, node_labels)
VALUES (927002, 'W26Default', '{"v":"default"}'::jsonb, 1, ARRAY['W26Default']);
UPDATE pdb_nodes SET properties = '{"v":"touched"}'::jsonb WHERE node_id = 927002;
SELECT properties->>'v' AS default_graph_write_unimpeded
FROM pdb_nodes WHERE node_id = 927002;

-- ===========================================================================
-- The edge guard is per-TYPE, not per-graph.
--
-- Registration reserves the edge types it generates from FKs, recording
-- them as mapping_type='edge' rows in pdb_mapped_graph_mappings.  Those
-- rows ARE the provenance: an edge of a reserved type is the sync's and is
-- refused; an edge of any other type belongs to whoever wrote it, is
-- writable, and survives refresh.  A per-graph rule refusing every edge write on a registered
-- graph would take that away.
--
-- Step 2 below is the DISCRIMINATING case: it fails on a blanket per-graph
-- rule while every other assertion in this file still passes.
-- ===========================================================================

-- The reserved set is registration's own mapping row, not a second table.
SELECT mapping_type, edge_type IS NOT NULL AS has_reserved_edge_type
FROM pdb_mapped_graph_mappings
WHERE graph_name = 'w26g' AND mapping_type = 'edge';

-- STEP 2 (DISCRIMINATING): a user edge of a NON-reserved type is writable.
-- Endpoints are the synced parent nodes; this test writes the EDGE, the sync
-- owns the nodes.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id)
SELECT 927101,
       (SELECT node_id FROM pdb_mapped_node_map
         WHERE graph_id = m.graph_id AND source_table = 'w26_parent'
           AND source_pk = ARRAY['1'] AND deleted_at IS NULL),
       (SELECT node_id FROM pdb_mapped_node_map
         WHERE graph_id = m.graph_id AND source_table = 'w26_parent'
           AND source_pk = ARRAY['2'] AND deleted_at IS NULL),
       'W26SimilarTo', m.graph_id
FROM pdb_mapped_graph_mappings m
WHERE m.graph_name = 'w26g' AND m.mapping_type = 'edge';

SELECT count(*) AS user_edge_written FROM pdb_edges WHERE edge_type = 'W26SimilarTo';

-- ...and survives a FULL refresh.
SELECT count(*) > 0 AS full_refresh_ran
FROM pdb_mapped_graph_refresh('w26g');
SELECT count(*) AS user_edge_survives_full_refresh
FROM pdb_edges WHERE edge_type = 'W26SimilarTo';

-- ...and survives INCREMENTAL refresh too.  Full and incremental are a
-- parallel family over one concern: both route through
-- pdb_mapped_graph_sync_edges, and a fix proven on one alone is not a fix.
-- client_min_messages: the DROP-IF-EXISTS notices this emits name the
-- trigger as _pdb_vchange_<graph_id>_..., and graph_id depends on how many
-- graphs were created before this one.  Pinning it would assert a format,
-- not a behaviour; the boolean below is the assertion.
SET client_min_messages = warning;
SELECT pdb_mapped_graph_install_triggers('w26g') > 0 AS triggers_installed;
RESET client_min_messages;
INSERT INTO w26app.w26_child VALUES (12, 1);
SELECT count(*) > 0 AS incremental_ran
FROM pdb_mapped_graph_refresh_incremental('w26g');
SELECT count(*) AS user_edge_survives_incremental
FROM pdb_edges WHERE edge_type = 'W26SimilarTo';

-- STEP 3: a RESERVED type still refuses, on UPDATE and on DELETE.
--
-- The NOTICE is raised AFTER the block, not inside the handler, so the
-- success path is not silent: a guard that stopped refusing prints
-- "refused: f" instead of printing nothing.  (Printing only from inside
-- the handler fails open for any change that makes the statement match
-- zero rows -- an FK rename, a change in auto_register's naming.)
DO $$
DECLARE ok BOOLEAN := false;
BEGIN
    BEGIN
        UPDATE pdb_edges SET weight = 9
         WHERE edge_type = 'W26_CHILD_PARENT_ID_FKEY';
    EXCEPTION WHEN feature_not_supported THEN ok := true;
    END;
    RAISE NOTICE 'reserved-type UPDATE refused: %', ok;
END $$;

DO $$
DECLARE ok BOOLEAN := false;
BEGIN
    BEGIN
        DELETE FROM pdb_edges WHERE edge_type = 'W26_CHILD_PARENT_ID_FKEY';
    EXCEPTION WHEN feature_not_supported THEN ok := true;
    END;
    RAISE NOTICE 'reserved-type DELETE refused: %', ok;
END $$;

-- ...and the reserved edges are actually still there, unchanged.  A guard
-- that raised AFTER mutating would pass every assertion above.
SELECT count(*) AS reserved_edges_intact,
       count(*) FILTER (WHERE weight = 9) AS reserved_edges_mutated
FROM pdb_edges WHERE edge_type = 'W26_CHILD_PARENT_ID_FKEY';

-- The payload table directly, in statements of several rows: an update, a
-- delete or an insert that reaches a synced edge refuses, with the user
-- edge in the same statement, and every row stays as it was.  The guard
-- reads the statement's rows after it; the refusal undoes them.  The
-- payload rows are written first as the sync writes them (which the guard
-- lets through), for every watched edge but one synced edge, so the insert
-- has a row to try.
CREATE TEMP TABLE w26_watched AS
SELECT edge_id, edge_type FROM pdb_edges
 WHERE edge_type IN ('W26_CHILD_PARENT_ID_FKEY', 'W26SimilarTo');
DO $$ BEGIN
    PERFORM set_config('plexaridb.mapped_sync_in_progress', 'on', true);
    INSERT INTO pdb_edge_payload (edge_id, properties)
    SELECT edge_id, jsonb_build_object('seed', edge_id) FROM w26_watched
     WHERE edge_id <> (SELECT min(edge_id) FROM w26_watched
                        WHERE edge_type = 'W26_CHILD_PARENT_ID_FKEY');
END $$;
CREATE TEMP TABLE w26_payload_before AS
SELECT w.edge_id, p.properties, p.weight
  FROM w26_watched w LEFT JOIN pdb_edge_payload p ON p.edge_id = w.edge_id;
SELECT count(*) AS edges_watched,
       count(properties) AS with_payload_row
  FROM w26_payload_before;
DO $$
DECLARE ok BOOLEAN := false;
BEGIN
    BEGIN
        UPDATE pdb_edge_payload SET properties = '{"raw": 1}'
         WHERE edge_id IN (SELECT edge_id FROM w26_payload_before);
    EXCEPTION WHEN feature_not_supported THEN ok := true;
    END;
    RAISE NOTICE 'payload UPDATE reaching a synced edge refused: %', ok;
END $$;
DO $$
DECLARE ok BOOLEAN := false;
BEGIN
    BEGIN
        DELETE FROM pdb_edge_payload
         WHERE edge_id IN (SELECT edge_id FROM w26_payload_before);
    EXCEPTION WHEN feature_not_supported THEN ok := true;
    END;
    RAISE NOTICE 'payload DELETE reaching a synced edge refused: %', ok;
END $$;
DO $$
DECLARE ok BOOLEAN := false;
BEGIN
    BEGIN
        INSERT INTO pdb_edge_payload (edge_id, properties)
        SELECT edge_id, '{"raw": 1}' FROM w26_payload_before
         WHERE properties IS NULL;
    EXCEPTION WHEN feature_not_supported THEN ok := true;
    END;
    RAISE NOTICE 'payload INSERT for a synced edge refused: %', ok;
END $$;
SELECT count(*) AS payload_rows_changed
  FROM w26_payload_before b
  LEFT JOIN pdb_edge_payload p ON p.edge_id = b.edge_id
 WHERE p.properties IS DISTINCT FROM b.properties
    OR p.weight IS DISTINCT FROM b.weight;
-- The seeded rows go again, as the sync removes them.
DO $$ BEGIN
    PERFORM set_config('plexaridb.mapped_sync_in_progress', 'on', true);
    DELETE FROM pdb_edge_payload WHERE edge_id IN (SELECT edge_id FROM w26_watched);
END $$;
SELECT count(*) AS seeded_rows_left
  FROM pdb_edge_payload WHERE edge_id IN (SELECT edge_id FROM w26_watched);
DROP TABLE w26_payload_before, w26_watched;

-- An UPDATE that RENAMES a synced edge out of the reserved set must
-- refuse.  A guard that tests only the NEW image lets it succeed: the
-- edge escapes the guard, becomes permanently user-writable, AND falls
-- outside the refresh rebuild's DELETE scope -- surviving as a ghost row
-- diverged from the source forever.  The guard tests BOTH images; this
-- pins that.
DO $$
DECLARE ok BOOLEAN := false;
BEGIN
    BEGIN
        UPDATE pdb_edges SET edge_type = 'W26Escaped'
         WHERE edge_type = 'W26_CHILD_PARENT_ID_FKEY';
    EXCEPTION WHEN feature_not_supported THEN ok := true;
    END;
    RAISE NOTICE 'synced edge rename-out refused: %', ok;
END $$;

-- Same class, the other column: moving a synced edge to graph 1 would slip
-- past a fast path that reads only NEW.graph_id.
DO $$
DECLARE ok BOOLEAN := false;
BEGIN
    BEGIN
        UPDATE pdb_edges SET graph_id = 1
         WHERE edge_type = 'W26_CHILD_PARENT_ID_FKEY';
    EXCEPTION WHEN feature_not_supported THEN ok := true;
    END;
    RAISE NOTICE 'synced edge graph-move refused: %', ok;
END $$;

SELECT count(*) AS no_escaped_edges FROM pdb_edges WHERE edge_type = 'W26Escaped';

-- The anti-capture direction still holds: a user edge may not be renamed
-- INTO the reserved set.  The NEW-image test covers this direction; the
-- two directions are different properties, so each has its own check.
DO $$
DECLARE ok BOOLEAN := false;
BEGIN
    BEGIN
        UPDATE pdb_edges SET edge_type = 'W26_CHILD_PARENT_ID_FKEY'
         WHERE edge_type = 'W26SimilarTo';
    EXCEPTION WHEN feature_not_supported THEN ok := true;
    END;
    RAISE NOTICE 'user edge capture-into-reserved refused: %', ok;
END $$;

-- The user edge remains writable after all of that -- the per-type rule is
-- live in both directions within one graph.
UPDATE pdb_edges SET weight = 2 WHERE edge_type = 'W26SimilarTo';
SELECT weight AS user_edge_still_writable
FROM pdb_edges WHERE edge_type = 'W26SimilarTo';

-- RESERVING a type must not silently destroy edges that already use it.
-- An add_relation that inserted the mapping row and let sync_edges' rebuild
-- run would delete them -- yet the guard legitimately ALLOWED those
-- writes, because the type was not reserved when they happened.  The
-- reserved set grows over time, so the RESERVATION is what must fail loud.
CREATE TABLE w26app.w26_extra (id BIGINT PRIMARY KEY,
                               pid BIGINT REFERENCES w26app.w26_parent(id));
INSERT INTO w26app.w26_extra VALUES (20, 1);
SELECT nodes_synced > 0 AS extra_registered
FROM pdb_mapped_graph_create('w26g', 'w26app.w26_extra', ARRAY['id']);

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id)
SELECT 927103,
       (SELECT node_id FROM pdb_mapped_node_map
         WHERE graph_id = m.graph_id AND source_table = 'w26_parent'
           AND source_pk = ARRAY['1'] AND deleted_at IS NULL),
       (SELECT node_id FROM pdb_mapped_node_map
         WHERE graph_id = m.graph_id AND source_table = 'w26_parent'
           AND source_pk = ARRAY['2'] AND deleted_at IS NULL),
       'W26FutureFkey', m.graph_id
FROM pdb_mapped_graph_mappings m
WHERE m.graph_name = 'w26g' AND m.mapping_type = 'edge' LIMIT 1;

DO $$
DECLARE ok BOOLEAN := false;
BEGIN
    BEGIN
        PERFORM pdb_mapped_graph_add_relation(
            'w26g', 'w26app.w26_extra', ARRAY['pid'],
            'w26app.w26_parent', 'W26FutureFkey');
    EXCEPTION WHEN feature_not_supported THEN ok := true;
    END;
    RAISE NOTICE 'reserving a type with existing edges refused: %', ok;
END $$;

SELECT count(*) AS preexisting_edge_survived_reservation
FROM pdb_edges WHERE edge_id = 927103;

-- A same-named edge OUTSIDE any mapped graph is unaffected: the guard's
-- fast path (graph_id <= 1) returns before the reserved-set lookup.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, graph_id)
VALUES (927201, 'W26Native', ARRAY['W26Native'], 1),
       (927202, 'W26Native', ARRAY['W26Native'], 1);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id)
VALUES (927202, 927201, 927202, 'W26_CHILD_PARENT_ID_FKEY', 1);
SELECT count(*) AS reserved_name_outside_mapped_graph_allowed
FROM pdb_edges WHERE edge_id = 927202;

-- ===========================================================================
-- The OTHER edge-deletion paths must not reach a user-owned edge.
--
-- The per-type edge guard makes user-owned edges possible inside a
-- registered mapped graph.  Nothing guarantees that such data cannot
-- exist, so every DELETE against pdb_edges elsewhere in the extension
-- that would rely on that guarantee is in scope: each one must leave an
-- edge the sync does not own alone.
--
-- These assertions pin the SAFE dispositions.  They are cheap and they fail
-- loudly if any of those paths is later rescoped to reach user data.
-- ===========================================================================

-- A user-owned edge, of a type the sync does not reserve.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id)
SELECT 927105,
       (SELECT node_id FROM pdb_mapped_node_map
         WHERE graph_id = m.graph_id AND source_table = 'w26_parent'
           AND source_pk = ARRAY['1'] AND deleted_at IS NULL),
       (SELECT node_id FROM pdb_mapped_node_map
         WHERE graph_id = m.graph_id AND source_table = 'w26_parent'
           AND source_pk = ARRAY['2'] AND deleted_at IS NULL),
       'W26Audit', m.graph_id
FROM pdb_mapped_graph_mappings m
WHERE m.graph_name = 'w26g' AND m.mapping_type = 'edge' LIMIT 1;

-- It carries a pdb_edge_scope row, which is WHY the scope garbage
-- collection (GC) paths cannot see it: pdb_scope_gc, pdb_scope_gc_edge and
-- pdb_scope_gc_node in 015_multigraph_ops.sql delete only edges with NO
-- pdb_edge_scope row.  Assert the premise, not just the outcome -- if this
-- ever stops being true those three dispositions silently stop holding.
SELECT count(*) AS user_edge_has_scope_row
FROM pdb_edge_scope WHERE edge_id = 927105;

SELECT pdb_scope_gc() IS NOT NULL AS scope_gc_ran;
SELECT count(*) AS survives_scope_gc FROM pdb_edges WHERE edge_id = 927105;

-- Called directly, these two refuse: they collect only a row a delete in
-- this transaction has just taken out of a graph, and no delete took these.
-- The row-count assertion after each one is what discriminates; the refusal
-- shows the call ran.
SELECT pdb_scope_gc_edge(927105) AS scope_gc_edge_declined;
SELECT count(*) AS survives_scope_gc_edge FROM pdb_edges WHERE edge_id = 927105;

SELECT pdb_scope_gc_node(
    (SELECT from_node FROM pdb_edges WHERE edge_id = 927105)
) AS scope_gc_node_declined;
SELECT count(*) AS survives_scope_gc_node FROM pdb_edges WHERE edge_id = 927105;

-- THE SCOPELESS CASE, which is the only one that reaches the sweep at all.
-- The block above builds an edge WITH a scope row -- immune by construction,
-- and therefore proof of nothing.  pdb_remove_node_from_graph strips the
-- junction row through an ordinary API call, no GUC and no privilege, and
-- that is the state in which a GC inferring ownership from a missing
-- scope row would delete a live user edge.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id)
SELECT 927106,
       (SELECT node_id FROM pdb_mapped_node_map
         WHERE graph_id = m.graph_id AND source_table = 'w26_parent'
           AND source_pk = ARRAY['1'] AND deleted_at IS NULL),
       (SELECT node_id FROM pdb_mapped_node_map
         WHERE graph_id = m.graph_id AND source_table = 'w26_parent'
           AND source_pk = ARRAY['2'] AND deleted_at IS NULL),
       'W26Scopeless', m.graph_id
FROM pdb_mapped_graph_mappings m
WHERE m.graph_name = 'w26g' AND m.mapping_type = 'edge' LIMIT 1;

SELECT count(*) AS scopeless_setup_has_scope_row
FROM pdb_edge_scope WHERE edge_id = 927106;

SELECT pdb_remove_node_from_graph(
    (SELECT from_node FROM pdb_edges WHERE edge_id = 927106), 'w26g') > 0
    AS endpoint_removed_from_graph;

SELECT count(*) AS scope_row_after_removal
FROM pdb_edge_scope WHERE edge_id = 927106;

-- Two mechanisms share the scope-GC name, and they treat this state
-- differently.
--
-- pdb_scope_gc(), the database-wide sweep, deletes nothing: a scope row's
-- absence is not evidence of ownership, and a sweep that inferred it
-- would destroy live user edges reachable through an ordinary
-- pdb_remove_node_from_graph() call.
--
-- The PRIMITIVE called below collects only for its real callers
-- (pdb_delete_*_in_graph, the APOC delete helpers, and Cypher DELETE),
-- which have just removed the membership and proved that the row is
-- leaving its last graph -- the established fact the sweep lacks.
-- Deleting a row's last membership garbage-collects it with its
-- now-scopeless incident edges; that is a documented guarantee.
--
-- Called directly, as here, it has no such proof, so it refuses and the
-- scopeless user edge stays.  The sweep's behaviour and the primitives'
-- refusal are pinned in plexaridb_scope_gc_safety.sql; this file keeps
-- only the guard's view.
SELECT pdb_scope_gc_edge(927106) AS primitive_refuses_without_a_delete;
SELECT count(*) AS scopeless_user_edge_after_primitive
FROM pdb_edges WHERE edge_id = 927106;

-- The apoc deletion paths (024_apoc_refactor_procs.sql,
-- 025_apoc_meta_graph_procs.sql) are user-DIRECTED: they name an edge_id or
-- detach-delete a named node, so the guard's per-row predicate governs them.
-- Both directions, since they are different properties:
--   * a SYNCED edge is refused even when addressed by endpoint
DO $$
DECLARE ok BOOLEAN := false;
BEGIN
    BEGIN
        DELETE FROM pdb_edges
         WHERE from_node IN (SELECT node_id FROM pdb_mapped_node_map
                              WHERE source_table = 'w26_child');
    EXCEPTION WHEN feature_not_supported THEN ok := true;
    END;
    RAISE NOTICE 'synced edge refused via endpoint delete: %', ok;
END $$;

--   * the user's OWN edge is deletable by the user
DELETE FROM pdb_edges WHERE edge_id = 927105;
SELECT count(*) AS user_edge_deletable_by_owner
FROM pdb_edges WHERE edge_id = 927105;

-- ---------------------------------------------------------------------------
-- Replace-mode bulk load refuses EARLY and LEGIBLY on a registered
-- graph.
--
-- Without the early check, the guard refuses the replace-mode DELETE deep
-- inside the load and the whole call aborts with `cannot modify <TYPE>
-- edges` -- an error naming an edge type when the real cause is "this graph
-- is registered and replace mode does not apply to it".  Nothing is lost;
-- the cost is diagnosis.
--
-- Both directions, because the second is the one a "make it safer" change
-- silently breaks: the refusal must fire on a REGISTERED graph and must NOT
-- fire on an ordinary one.
-- ---------------------------------------------------------------------------
-- Caught in a DO block: the assertion is the message/detail/hint, not the
-- CONTEXT line number, which moves whenever the generated length of
-- pdb_graph_bulk_load changes (the index manifest generates part of it).
DO $w33guard$
BEGIN
    PERFORM pdb_graph_bulk_load(
        edges_query := 'SELECT NULL::bigint AS edge_id, 1::bigint AS from_node,
                               2::bigint AS to_node, ''W33X''::text AS edge_type,
                               NULL::jsonb AS properties, NULL::real AS weight
                        WHERE false',
        graph_name  := 'w26g',
        mode        := 'replace');
    RAISE NOTICE 'w33_replace_guard_fired: %', false;
EXCEPTION WHEN OTHERS THEN
    DECLARE v_msg text; v_detail text; v_hint text;
    BEGIN
        GET STACKED DIAGNOSTICS v_msg = MESSAGE_TEXT,
                                v_detail = PG_EXCEPTION_DETAIL,
                                v_hint = PG_EXCEPTION_HINT;
        RAISE NOTICE 'w33_replace_guard_fired: %', true;
        RAISE NOTICE 'w33_msg_names_graph: %', (v_msg LIKE '%replace mode is not supported on mapped graph "w26g"%');
        RAISE NOTICE 'w33_detail_names_sync: %', (v_detail LIKE '%synced from the source tables%');
        RAISE NOTICE 'w33_hint_names_refresh: %', (v_hint LIKE '%pdb_mapped_graph_refresh()%');
    END;
END
$w33guard$;

-- The same call on an ordinary graph is UNAFFECTED.  An empty edges_query
-- keeps this about the refusal rather than about loading.
SELECT (pdb_graph_bulk_load(
    edges_query := 'SELECT NULL::bigint AS edge_id, 1::bigint AS from_node,
                           2::bigint AS to_node, ''W33X''::text AS edge_type,
                           NULL::jsonb AS properties, NULL::real AS weight
                    WHERE false',
    graph_name  := 'w33ordinary',
    mode        := 'replace')) ->> 'mode' AS w33_ordinary_replace_still_works;

-- Append mode on a registered graph is NOT subject to the early refusal.
-- A loaded edge of the user's own type between two nodes the sync owns is
-- accepted: every edge type the sync does not own is the user's, and
-- Cypher and SQL accept such an edge.  The loader's endpoint insert skips
-- endpoints that already exist; an insert written only with ON CONFLICT DO
-- NOTHING would still fire the node guard's BEFORE INSERT trigger for a
-- sync-owned endpoint and refuse the load for the wrong reason.  An
-- edge of a type the sync owns is still refused, by the edge guard, so a
-- later change that "fixes" replace by loosening the registration test
-- still cannot quietly take append with it.
--
-- The endpoints are resolved FROM THE MAP rather than hardcoded.  Literal
-- ids such as 1 and 2 are sync-owned only while nothing else has advanced
-- the node id sequence, so naming them would assert state the test does not
-- own, not a behaviour.
DO $w33$
DECLARE ok BOOLEAN := false;
        v_synced BIGINT;
        v_reserved TEXT;
        v_edges BIGINT;
BEGIN
    SELECT node_id INTO v_synced
    FROM pdb_mapped_node_map
    WHERE source_table = 'w26_parent'
    ORDER BY node_id
    LIMIT 1;

    PERFORM pdb_graph_bulk_load(
        edges_query := format(
            'SELECT NULL::bigint AS edge_id, %s::bigint AS from_node,
                    %s::bigint AS to_node, ''W33Mine''::text AS edge_type,
                    NULL::jsonb AS properties, NULL::real AS weight',
            v_synced, v_synced),
        graph_name  := 'w26g',
        mode        := 'append',
        rebuild_csr := false);
    SELECT count(*) INTO v_edges FROM pdb_edges WHERE edge_type = 'W33Mine';
    RAISE NOTICE 'w33 append of a user edge between sync-owned nodes accepted: %',
        v_edges = 1;

    SELECT edge_type INTO v_reserved
    FROM pdb_mapped_graph_mappings
    WHERE graph_name = 'w26g' AND mapping_type = 'edge'
    ORDER BY edge_type
    LIMIT 1;
    BEGIN
        PERFORM pdb_graph_bulk_load(
            edges_query := format(
                'SELECT NULL::bigint AS edge_id, %s::bigint AS from_node,
                        %s::bigint AS to_node, %L::text AS edge_type,
                        NULL::jsonb AS properties, NULL::real AS weight',
                v_synced, v_synced, v_reserved),
            graph_name  := 'w26g',
            mode        := 'append',
            rebuild_csr := false);
    EXCEPTION WHEN OTHERS THEN
        ok := SQLERRM LIKE 'cannot modify % edges: they are synced by mapped graph "w26g"';
    END;
    RAISE NOTICE 'w33 append of an edge type the sync owns still refused: %', ok;

    DELETE FROM pdb_edges WHERE edge_type = 'W33Mine';
    DELETE FROM pdb_edge_type_counts WHERE edge_type = 'W33Mine';
END $w33$;

-- The refusal has NO side effects: it precedes the graph auto-create, and
-- the node key is untouched.
--
-- Both assertions must EXERCISE the path they claim: one runs a replace
-- load, the other calls bulk_load with a never-seen name.  Asserting the
-- outcomes without taking either path makes both counts true trivially,
-- and they would stay true with the refusal moved after the side effects.

-- Same DO-block shape as the first refusal: assert the behavior, not the
-- CONTEXT line number.
DO $w33guard2$
BEGIN
    PERFORM pdb_graph_bulk_load(
        edges_query := 'SELECT NULL::bigint AS edge_id, 1::bigint AS from_node,
                               2::bigint AS to_node, ''W33X''::text AS edge_type,
                               NULL::jsonb AS properties, NULL::real AS weight
                        WHERE false',
        graph_name        := 'w26g',
        mode              := 'replace');
    RAISE NOTICE 'w33_unsafe_replace_guard_fired: %', false;
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'w33_unsafe_replace_guard_fired: %',
        (SQLERRM LIKE '%replace mode is not supported on mapped graph "w26g"%');
END
$w33guard2$;

SELECT count(*) AS w33_secondary_indexes_intact
FROM pg_indexes
WHERE schemaname = 'plexaridb'
  -- What a load must never touch is the node key, so the check names it.
  AND indexname IN ('pdb_nodes_pkey');

-- The refusal precedes the auto-create, and a name that has never existed
-- is NOT the mapped path, so the refusal must let it through.  The call
-- is actually made: it SUCCEEDS and the pdb_graphs row is created, proving
-- the auto-create after the refusal check still works.
SELECT (pdb_graph_bulk_load(
    edges_query := 'SELECT NULL::bigint AS edge_id, 1::bigint AS from_node,
                           2::bigint AS to_node, ''W33X''::text AS edge_type,
                           NULL::jsonb AS properties, NULL::real AS weight
                    WHERE false',
    graph_name  := 'w33never',
    mode        := 'replace')) ->> 'mode' AS w33_unregistered_name_autocreates;

SELECT count(*) AS w33_autocreated_row_present
FROM pdb_graphs WHERE graph_name = 'w33never';

DELETE FROM pdb_node_graphs
 WHERE graph_id IN (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'w33never');
DELETE FROM pdb_graphs WHERE graph_name = 'w33never';

-- REGISTERED but holding NOTHING the sync owns.  Registering over source
-- tables that are empty produces mappings and no synced rows, so there is
-- nothing for the guard to protect and replace must still work.  Keying
-- the refusal on registration alone would take this away: a caller who
-- appended their own rows could no longer reload them.
CREATE SCHEMA IF NOT EXISTS w33empty;
DROP TABLE IF EXISTS w33empty.c, w33empty.p CASCADE;
CREATE TABLE w33empty.p (id BIGINT PRIMARY KEY);
CREATE TABLE w33empty.c (id BIGINT PRIMARY KEY,
                         pid BIGINT REFERENCES w33empty.p(id));
SELECT total_nodes AS w33_empty_registration_synced_nothing
FROM pdb_mapped_graph_auto_register('w33eg', ARRAY['w33empty']);

SELECT count(*) > 0 AS w33_empty_reg_has_mappings
FROM pdb_mapped_graph_mappings WHERE graph_name = 'w33eg';

SELECT (pdb_graph_bulk_load(
    edges_query := 'SELECT NULL::bigint AS edge_id, 927801::bigint AS from_node,
                           927802::bigint AS to_node, ''W33Own''::text AS edge_type,
                           NULL::jsonb AS properties, NULL::real AS weight',
    graph_name  := 'w33eg',
    mode        := 'replace')) ->> 'edges_loaded' AS w33_empty_reg_replace_still_works;

SELECT pdb_mapped_graph_drop('w33eg');
DROP TABLE IF EXISTS w33empty.c, w33empty.p CASCADE;
DROP SCHEMA IF EXISTS w33empty CASCADE;

DELETE FROM pdb_node_graphs
 WHERE graph_id IN (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'w33ordinary');
DELETE FROM pdb_graphs WHERE graph_name = 'w33ordinary';

-- ---------------------------------------------------------------------------
-- The default graph holds no copying registration.
--
-- Every guard above returns at once for graph 1, so a write to the default
-- graph costs no lookup.  That is safe only because no writer can register a
-- copying source there: the create functions refuse it, and the mapping
-- table's own trigger refuses it for any other writer, a restore's load of
-- the table included.  (A topology graph over the default graph is allowed,
-- and plexaridb_topology_default tests it: the access method refuses its
-- writes, with no graph-1 skip.)
-- ---------------------------------------------------------------------------
RESET plexaridb.current_graph;
CREATE SCHEMA w681s;
CREATE TABLE w681s.p (id BIGINT PRIMARY KEY, v TEXT);
CREATE TABLE w681s.c (id BIGINT PRIMARY KEY, p_id BIGINT REFERENCES w681s.p (id));
INSERT INTO w681s.p VALUES (1, 'a'), (2, 'b');
INSERT INTO w681s.c VALUES (10, 1);

-- The create functions, plpgsql and C, and registration of a whole schema.
SELECT * FROM pdb_mapped_graph_create('default', 'w681s.p', ARRAY['id'], 'W681P');
SELECT * FROM pdb_mapped_graph_create_c('default', 'w681s.p', ARRAY['id']);
SELECT total_nodes FROM pdb_mapped_graph_auto_register('default', ARRAY['w681s']);
-- A direct write of a mapping row, as a restore's load of the table makes one.
INSERT INTO pdb_mapped_graph_mappings
       (graph_name, graph_id, mapping_type, source_schema, source_table, id_column, id_columns)
VALUES ('default', 1, 'node', 'w681s', 'p', 'id', ARRAY['id']);
-- Moving a copying graph's mapping onto graph 1.
UPDATE pdb_mapped_graph_mappings SET graph_id = 1
 WHERE graph_name = 'w26g' AND mapping_type = 'node';
-- None of them left a row behind.
SELECT count(*) AS default_graph_mappings FROM pdb_mapped_graph_mappings WHERE graph_id = 1;
SELECT count(*) AS default_graph_copied_nodes FROM pdb_mapped_node_map WHERE graph_id = 1;

-- On a named copying graph each Cypher write to a copied row is refused, and
-- the plain UPDATE of 3b above is the same refusal through PostgreSQL's own
-- path.  The writes the earlier cases do not cover: REMOVE, DELETE and
-- DETACH DELETE of a copied node, and SET and DELETE of a copied
-- relationship.
SET plexaridb.current_graph = 'w26g';
SELECT * FROM pdb_cypher('MATCH (n:W26_parent {v: ''b''}) REMOVE n.v RETURN n.v AS v');  -- label-absent: the mapped graph maps table w26_parent to this label
SELECT * FROM pdb_cypher('MATCH (n:W26_parent {v: ''b''}) DELETE n');  -- label-absent: the mapped graph maps table w26_parent to this label
SELECT * FROM pdb_cypher('MATCH (n:W26_parent {v: ''b''}) DETACH DELETE n');  -- label-absent: the mapped graph maps table w26_parent to this label
SELECT * FROM pdb_cypher('MATCH ()-[r:W26_CHILD_PARENT_ID_FKEY]->() SET r.w = 1 RETURN count(*) AS n');
SELECT * FROM pdb_cypher('MATCH ()-[r:W26_CHILD_PARENT_ID_FKEY]->() DELETE r');
SELECT count(*) AS copied_parents_still_there
  FROM pdb_mapped_node_map WHERE source_table = 'w26_parent' AND deleted_at IS NULL;

-- On the default graph, which no copying source can hold, every guard's
-- graph-1 skip lets a node and a relationship of the user's own be written,
-- through Cypher and through SQL.
RESET plexaridb.current_graph;
SELECT * FROM pdb_cypher('CREATE (a:W681Own {k: 1})-[:W681_REL {w: 1}]->(b:W681Own {k: 2})');
SELECT * FROM pdb_cypher('MATCH (:W681Own)-[r:W681_REL]->(:W681Own) SET r.w = 2 RETURN r.w AS w');
SELECT * FROM pdb_cypher('MATCH (n:W681Own {k: 1}) REMOVE n.k SET n.m = 1 RETURN n.m AS m');
UPDATE pdb_edges SET properties = '{"w": 3}' WHERE edge_type = 'W681_REL';
SELECT properties->>'w' AS default_edge_w FROM pdb_edges WHERE edge_type = 'W681_REL';
SELECT * FROM pdb_cypher('MATCH (:W681Own)-[r:W681_REL]->(:W681Own) DELETE r');
SELECT * FROM pdb_cypher('MATCH (n:W681Own) DETACH DELETE n');
SELECT count(*) AS default_own_rows_left FROM pdb_nodes WHERE node_type = 'W681Own';
DROP SCHEMA w681s CASCADE;

-- ---------------------------------------------------------------------------
-- Cleanup, scoped to this file's rows: never an unscoped DELETE FROM pdb_nodes.
-- Dropping the graph is itself a test of the guard -- pdb_mapped_graph_drop
-- deletes synced nodes and edges, so the guard must exempt it; refusing it
-- would leave every registered mapped graph undroppable.
-- ---------------------------------------------------------------------------
DELETE FROM pdb_edges WHERE edge_id IN (927101, 927103, 927106, 927107, 927108, 927109, 927110, 927202);
SELECT pdb_mapped_graph_drop('w26g');
DELETE FROM pdb_nodes WHERE node_id = 927002;
DELETE FROM pdb_nodes WHERE node_id IN (927201, 927202, 927210, 927211, 927212);
DELETE FROM pdb_nodes WHERE node_type = 'W26Native';
DROP TABLE IF EXISTS w26app.w26_extra, w26app.w26_child, w26app.w26_parent CASCADE;
DROP SCHEMA IF EXISTS w26app CASCADE;
RESET plexaridb.current_graph;
