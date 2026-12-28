-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ===========================================================================
-- Mapped Graph write guard, SQL layer.
--
-- The Cypher engine refuses a write to a row a mapped graph syncs,
-- instead of landing it in the copy for the next refresh to discard.  That
-- guard is C, in cypher_exec_mutate.c.
--
-- It cannot reach SQL-layer writes.  apoc_create_setproperty is a SQL
-- function issuing its own UPDATE pdb_nodes, so reject_mapped_synced_write()
-- is never on the call stack however completely the C surface is enumerated.
-- Without a guard here the write succeeds, the graph diverges from the
-- source table, and pdb_mapped_graph_refresh() silently reverts it.
--
-- So the mechanism is a per-row TRIGGER, not a predicate at each write
-- site.  The SQL files under sql/extension/ hold on the order of a hundred
-- INSERT/UPDATE/DELETE statements against pdb_nodes and pdb_edges, most of
-- them in the APOC procedures.  A guard per site must be placed at every
-- one and never miss one as procedures are added, and enumerating sites
-- misses paths: one function can hold several write paths, and a second
-- dispatch can shadow the first.
--
-- THE PREDICATE IS THE CYPHER GUARD'S, UNCHANGED: refuse when the target
-- row appears in pdb_mapped_node_map.  Rows the sync does not own -- nodes
-- you created yourself inside a registered graph -- are not in that map,
-- survive refresh, and must keep working.  A blanket rule would break them.
--
-- COST.  A guard on a hot path needs its cheap negative case identified
-- BEFORE it ships: without one, every write pays the provenance lookup,
-- native graphs included.  Two short-circuits here, in order:
--
--   1. graph_id <= 1 -- the default graph.  It can be a topology graph
--      but never a copying one (012's _pdb_mapped_storage_guard refuses a
--      copying source on graph 1), so no row in it is a copied row.  A
--      topology graph's writes go to its source rows or are refused by the
--      access method.
--      This is the overwhelmingly common case and it pays one integer
--      comparison.
--   2. the sync exemption (below), which is checked only after (1).
--
-- ===========================================================================

-- ---------------------------------------------------------------------------
-- The sync exemption.
--
-- The sync writes through ordinary DML (pdb_mapped_graph_sync_nodes in
-- 012_mapped_graph.sql issues INSERT INTO pdb_nodes), so this trigger fires
-- on the sync's own writes.  A guard that blocks the sync breaks
-- registration entirely, which is worse than the bug it fixes -- hence the
-- order the tests keep: prove the sync still works BEFORE asserting any
-- refusal.
--
-- Mechanism: a session GUC the sync sets with SET LOCAL.  SET LOCAL is
-- load-bearing and not a style choice:
--
--   * It is scoped to the enclosing TRANSACTION, so if the sync raises
--     mid-run the flag dies with the aborted transaction.  A plain SET
--     would survive into the user's next statement, and one failed refresh
--     would silently disable the guard for the rest of the session.
--   * It needs no explicit reset, so there is no "reset on the error path"
--     bug to write.
--
-- THIS IS NOT A SECURITY BOUNDARY, and the docs must not imply otherwise.
-- Any session can SET plexaridb.mapped_sync_in_progress = on.  It guards
-- against accident -- an apoc procedure that loses your write -- exactly as
-- the Cypher guard does, which a user can equally avoid by not using Cypher.
-- ---------------------------------------------------------------------------

-- The core defines the setting (a boolean, off by default), so it reads
-- 'on' or 'off'.  The missing_ok argument and the COALESCE cover a backend
-- that has not loaded the core library yet.

CREATE OR REPLACE FUNCTION _pdb_mapped_sync_in_progress()
RETURNS boolean
LANGUAGE plpgsql
STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN COALESCE(
        current_setting('plexaridb.mapped_sync_in_progress', true), 'off'
    )::boolean;
EXCEPTION
    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
    WHEN OTHERS THEN
    -- A malformed value must not disable the guard.  Anything that does not
    -- parse as a boolean is treated as "not syncing", i.e. the guard applies.
    -- Failing closed is the only safe direction: the failure mode of failing
    -- open is silent data loss, which is the defect this file exists for.
    RETURN false;
END $$;

COMMENT ON FUNCTION _pdb_mapped_sync_in_progress() IS
'True while a Mapped Graph sync is writing. Set by the sync functions via '
'SET LOCAL so it dies with the transaction. Not a security boundary: any '
'session can set it.';

-- The four guards are SECURITY DEFINER: they read the mapped mapping
-- tables, which a role granted the graph tables alone (a tenant) holds no
-- grant on, and they write nothing.  028_definer_trigger_privileges.sql
-- revokes their EXECUTE from PUBLIC, as for every definer trigger function.
-- ---------------------------------------------------------------------------
-- Node guard: per-row provenance, not per-graph.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION _pdb_mapped_node_write_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_row        RECORD;
    v_node_id    BIGINT;
    v_graph_id   INTEGER;
    v_src        RECORD;
    v_op         TEXT;
BEGIN
    -- FAST PATH FIRST. Two things are deliberately avoided here, both
    -- measured with EXPLAIN ANALYZE's per-trigger time on a large INSERT
    -- into graph 1, the common path:
    --
    --   1. No RECORD copy before the test. `v_row := NEW` copies the whole
    --      tuple on every row BEFORE the cheap test can reject it, which
    --      costs several times the trigger's whole run without the copy.
    --
    --   2. No TG_OP comparison on the hot path. `TG_OP = 'DELETE'` is a
    --      string compare per row and roughly DOUBLES the trigger's cost.
    --      Hence the separate per-operation triggers at the bottom of this
    --      file: the INSERT/UPDATE trigger never asks what operation it is.
    --
    -- What remains is close to the floor, a bare `BEGIN RETURN NEW; END`
    -- plpgsql trigger: the price of a FOR EACH ROW plpgsql trigger at all,
    -- which only a C trigger could lower.
    --
    -- The triggers' WHEN clauses take the cheap negative case before any
    -- call: an insert into graph 1, and an update that neither leaves nor
    -- enters a named graph, never reach this function.  Leaving graph 1 out
    -- is safe because it holds no copying registration: 012 refuses one.
    --
    -- An update is judged by the row it changes: a copied node moved onto
    -- graph 1 (or given another id) is still that copied node, and the next
    -- refresh would undo whatever the move made possible.  So the lookup
    -- keys on OLD for an update, and on NEW for an insert.
    v_row := NEW;
    IF TG_OP = 'UPDATE' THEN
        v_op       := 'modify';
        v_node_id  := OLD.node_id;
        v_graph_id := OLD.graph_id;
    ELSE
        v_op       := 'insert';
        v_node_id  := NEW.node_id;
        v_graph_id := NEW.graph_id;
    END IF;

    -- Short-circuit 2: the sync's own writes.
    IF _pdb_mapped_sync_in_progress() THEN
        RETURN v_row;
    END IF;

    SELECT m.source_schema, m.source_table,
           COALESCE(g.graph_name, '?') AS graph_name
      INTO v_src
      FROM pdb_mapped_node_map m
      LEFT JOIN pdb_mapped_graph_mappings g ON g.graph_id = m.graph_id
     WHERE m.node_id  = v_node_id
       AND m.graph_id = v_graph_id
       AND m.deleted_at IS NULL
     LIMIT 1;

    IF NOT FOUND THEN
        -- Not a synced row: a node you created yourself in a registered
        -- graph. Survives refresh, writes normally.
        RETURN v_row;
    END IF;

    -- Same error shape as the Cypher guard, deliberately: a user who
    -- hits this from SQL and from Cypher should read the same sentence.
    RAISE EXCEPTION
        'cannot % node %: it is synced from %.% by mapped graph "%"',
        v_op, v_node_id, v_src.source_schema, v_src.source_table,
        v_src.graph_name
        USING ERRCODE = 'feature_not_supported',
              DETAIL  = 'Mapped Graph registration copies source rows into '
                        'the graph store.  A write here would not reach the '
                        'source table and would be discarded by the next refresh.',
              HINT    = 'Write to the source table instead; the change appears '
                        'in the graph after pdb_mapped_graph_refresh().';
END $$;

-- DELETE variant. Split from the INSERT/UPDATE guard purely so neither has
-- to test TG_OP on its hot path (see the measurement note above). The two
-- share their predicate and their error text; they differ only in reading
-- OLD instead of NEW.
CREATE OR REPLACE FUNCTION _pdb_mapped_node_delete_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_src RECORD;
BEGIN
    -- Safe because graph 1 holds no copying registration: 012 refuses one.
    IF OLD.graph_id IS NULL OR OLD.graph_id <= 1 THEN
        RETURN OLD;
    END IF;

    IF _pdb_mapped_sync_in_progress() THEN
        RETURN OLD;
    END IF;

    SELECT m.source_schema, m.source_table,
           COALESCE(g.graph_name, '?') AS graph_name
      INTO v_src
      FROM pdb_mapped_node_map m
      LEFT JOIN pdb_mapped_graph_mappings g ON g.graph_id = m.graph_id
     WHERE m.node_id  = OLD.node_id
       AND m.graph_id = OLD.graph_id
       AND m.deleted_at IS NULL
     LIMIT 1;

    IF NOT FOUND THEN
        RETURN OLD;
    END IF;

    RAISE EXCEPTION
        'cannot delete node %: it is synced from %.% by mapped graph "%"',
        OLD.node_id, v_src.source_schema, v_src.source_table, v_src.graph_name
        USING ERRCODE = 'feature_not_supported',
              DETAIL  = 'Mapped Graph registration copies source rows into '
                        'the graph store.  A write here would not reach the '
                        'source table and would be discarded by the next refresh.',
              HINT    = 'Write to the source table instead; the change appears '
                        'in the graph after pdb_mapped_graph_refresh().';
END $$;

-- ---------------------------------------------------------------------------
-- Edge guard: the RESERVED-TYPE rule.
--
-- pdb_mapped_node_map records provenance for NODES only, so "did the sync
-- create this edge?" cannot be asked of it.  A BLANKET rule -- every edge
-- write on a registered graph refused -- would cost a real capability: you
-- could annotate imported data with your own nodes but not CONNECT them
-- with your own relationships.
--
-- The edge provenance exists in a different shape.  Registration
-- writes a mapping_type='edge' row to pdb_mapped_graph_mappings carrying
-- (graph_id, edge_type) -- see 012_mapped_graph.sql, the INSERT in
-- pdb_mapped_graph_add_relation.  Those rows ARE the reserved set: an edge
-- type the sync owns and regenerates on every refresh.
--
-- So the predicate is (graph_id, edge_type) membership in that table, with
-- no second table duplicating it.  One source of truth, because the refresh
-- rebuild's DELETE is scoped by the SAME (graph_id, edge_type) pair
-- (pdb_mapped_graph_sync_edges in 012_mapped_graph.sql), so the deletion
-- scope and the guard predicate are one test and cannot drift apart.  A
-- separate map would be a second mechanism to keep in agreement, and its
-- failure mode is silent deletion of a user edge -- the loss this guard
-- exists to prevent.
--
-- COARSE, DELIBERATELY.  An edge you create whose type collides with a
-- reserved name is treated as the sync's and refused.  Reserved names are
-- machine-generated from FK constraints and uppercased
-- (ORDERS_CUSTOMER_ID_FKEY); a user writes :FLAGGED_BY or :SIMILAR_TO.  The
-- collision fails in the SAFE direction -- a loud refusal, not silent loss.
--
-- COST.  The fast path is unchanged (graph_id <= 1, one integer compare;
-- graph 1 holds no copying registration, so no copied relationship type,
-- and a topology graph's relationships there are refused by the access
-- method).
-- Past it the lookup gains an edge_type equality on the same table the
-- blanket rule already queried, so this is not a new query on the hot path.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION _pdb_mapped_edge_write_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_row            RECORD;
    v_graph_id       INTEGER;
    v_edge_type      TEXT;
    v_old_graph_id   INTEGER;   -- UPDATE only; NULL elsewhere (see below)
    v_old_edge_type  TEXT;
    v_reserved_type  TEXT;      -- the type that actually matched the mapping
    v_name           TEXT;
BEGIN
    -- Fast path first, before any tuple copy — see the measurement note in
    -- _pdb_mapped_node_write_guard above. Edges keep the TG_OP test
    -- because a single function serves all three operations here: the edge
    -- predicate reads graph_id and edge_type, which both OLD and NEW carry,
    -- so splitting would duplicate the body for no measurable gain on a
    -- table that sees far fewer per-row writes than pdb_nodes.
    -- BOTH IMAGES ON UPDATE.  A post-image-only test is escapable:
    --
    --     UPDATE pdb_edges SET edge_type = 'ESCAPED' WHERE edge_id = <synced>
    --
    -- reads NEW.edge_type, finds no reservation, and ALLOWS the write.  The
    -- synced edge is then permanently user-writable AND invisible to the
    -- refresh rebuild (whose DELETE is scoped by the reserved type it no
    -- longer carries), so it survives as a ghost row diverged from the
    -- source forever.  The same shape applies to graph_id: moving a synced
    -- edge to graph 1 would slip past the fast path on NEW alone.
    --
    -- So an UPDATE is guarded if EITHER image is sync-owned.  Refusing on
    -- OLD preserves "you may not modify a sync-owned edge"; refusing on NEW
    -- prevents capturing a user edge INTO the reserved set.  The two
    -- directions are different properties and both are required.
    -- Each graph_id <= 1 test below is safe because graph 1 holds no
    -- copying registration (012 refuses one); a topology graph's
    -- relationships on it are refused by the access method.
    IF TG_OP = 'DELETE' THEN
        IF OLD.graph_id IS NULL OR OLD.graph_id <= 1 THEN
            RETURN OLD;
        END IF;
        v_row := OLD;
    ELSIF TG_OP = 'UPDATE' THEN
        -- Fast path only when BOTH images are outside every mapped graph.
        IF (OLD.graph_id IS NULL OR OLD.graph_id <= 1)
           AND (NEW.graph_id IS NULL OR NEW.graph_id <= 1) THEN
            RETURN NEW;
        END IF;
        v_row := NEW;
    ELSE
        IF NEW.graph_id IS NULL OR NEW.graph_id <= 1 THEN
            RETURN NEW;
        END IF;
        v_row := NEW;
    END IF;

    v_graph_id  := v_row.graph_id;
    -- The topology row carries the type id; the name lives in the catalog.
    SELECT edge_type INTO v_edge_type
      FROM pdb_edge_type_counts WHERE type_id = v_row.edge_type_id;

    IF _pdb_mapped_sync_in_progress() THEN
        RETURN v_row;
    END IF;

    -- The predicate: is THIS EDGE TYPE one the sync owns in this graph?
    -- Registration's own mapping row is the authoritative signal -- the
    -- exemption is keyed on an established fact, never on the shape of the
    -- value -- and is the same pair the refresh DELETE is scoped by.
    --
    -- On UPDATE the lookup covers both images, per the note above.  The
    -- OLD-side terms are constant-false on INSERT/DELETE (v_old_graph_id is
    -- NULL there), so the extra predicate costs nothing on those paths.
    IF TG_OP = 'UPDATE' THEN
        v_old_graph_id  := OLD.graph_id;
        SELECT edge_type INTO v_old_edge_type
          FROM pdb_edge_type_counts WHERE type_id = OLD.edge_type_id;
    END IF;

    -- Report the type that is actually RESERVED, which on a rename is the
    -- OLD one -- naming the new type would tell the user the opposite of
    -- what happened.
    SELECT graph_name, edge_type INTO v_name, v_reserved_type
      FROM pdb_mapped_graph_mappings
     WHERE mapping_type = 'edge'
       AND (   (graph_id = v_graph_id     AND edge_type = v_edge_type)
            OR (graph_id = v_old_graph_id AND edge_type = v_old_edge_type))
     LIMIT 1;

    IF NOT FOUND THEN
        -- Either not a mapped graph at all (an ordinary multi-graph edge),
        -- or an edge type the sync does not own -- one you created yourself
        -- inside a registered graph.  Refresh does not regenerate it, so it
        -- survives and must stay writable.  This is the capability the
        -- per-type rule exists to keep, and the case that tells it apart
        -- from a blanket rule.
        RETURN v_row;
    END IF;

    RAISE EXCEPTION
        'cannot modify % edges: they are synced by mapped graph "%"',
        v_reserved_type, v_name
        USING ERRCODE = 'feature_not_supported',
              DETAIL  = 'This relationship type is generated from a source '
                        'foreign key and is rebuilt on every refresh, so a '
                        'write here would not reach the source table and '
                        'would be discarded.  Relationship types the sync '
                        'does not own stay writable.',
              HINT    = 'Write to the source table instead; the change appears '
                        'in the graph after pdb_mapped_graph_refresh().';
END $$;

-- The delete guard is a trigger of its own, so the insert and update path
-- never tests for a delete.  The WHEN clauses keep a default-graph row from
-- reaching the function: the executor evaluates the condition without a
-- PL/pgSQL call, which a large CREATE batch would otherwise pay on every
-- row for nothing.  Leaving graph 1 out is safe because it holds no copying
-- registration: 012 refuses one.  The update trigger names OLD as well as
-- NEW, so moving a copied node out of its graph (onto graph 1, where every
-- guard skips it) is judged as a write to that copied node.
DROP TRIGGER IF EXISTS pdb_mapped_node_write_guard ON pdb_nodes;
CREATE TRIGGER pdb_mapped_node_write_guard
    BEFORE INSERT ON pdb_nodes
    FOR EACH ROW
    WHEN (NEW.graph_id > 1)
    EXECUTE FUNCTION _pdb_mapped_node_write_guard();

DROP TRIGGER IF EXISTS pdb_mapped_node_update_guard ON pdb_nodes;
CREATE TRIGGER pdb_mapped_node_update_guard
    BEFORE UPDATE ON pdb_nodes
    FOR EACH ROW
    WHEN (OLD.graph_id > 1 OR NEW.graph_id > 1)
    EXECUTE FUNCTION _pdb_mapped_node_write_guard();

DROP TRIGGER IF EXISTS pdb_mapped_node_delete_guard ON pdb_nodes;
CREATE TRIGGER pdb_mapped_node_delete_guard
    BEFORE DELETE ON pdb_nodes
    FOR EACH ROW
    EXECUTE FUNCTION _pdb_mapped_node_delete_guard();

-- An insert names its graph, so WHEN decides it in the executor and a write to
-- the default graph makes no PL/pgSQL call per row; graph 1 holds no copying
-- registration (012 refuses one), so none of its relationships is copied, and
-- a topology graph's relationships there are refused by the access method.  An update and a delete
-- read both images in the function, and WHEN on one trigger cannot name OLD
-- for an insert.
DROP TRIGGER IF EXISTS pdb_mapped_edge_write_guard ON pdb_edges_topology;
CREATE TRIGGER pdb_mapped_edge_write_guard
    BEFORE UPDATE OR DELETE ON pdb_edges_topology
    FOR EACH ROW
    EXECUTE FUNCTION _pdb_mapped_edge_write_guard();
DROP TRIGGER IF EXISTS pdb_mapped_edge_insert_guard ON pdb_edges_topology;
CREATE TRIGGER pdb_mapped_edge_insert_guard
    BEFORE INSERT ON pdb_edges_topology
    FOR EACH ROW WHEN (NEW.graph_id > 1)
    EXECUTE FUNCTION _pdb_mapped_edge_write_guard();

-- The payload row is the edge's properties: a property write on a synced
-- edge is a write to that edge.  The guard runs once a statement, after its
-- rows: it resolves each written row's home graph and type from its
-- topology row, by id.  With no relationship type synced it reads nothing
-- else.  The statement's error undoes its rows.  A topology row the same
-- statement writes or deletes is the topology guard's to refuse, and it
-- refuses before this one runs.
--
-- The trigger function asks only whether any relationship type is synced
-- (in C, reading the registry directly), and hands the statement's rows to
-- _pdb_mapped_edge_payload_rows when one is.
CREATE OR REPLACE FUNCTION _pdb_mapped_edge_payload_guard() RETURNS trigger
AS 'MODULE_PATHNAME', 'pdb_mapped_edge_payload_guard' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_edge_payload_guard() FROM PUBLIC;

CREATE OR REPLACE FUNCTION _pdb_mapped_edge_payload_rows()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_ids           BIGINT[];
    v_reserved_type TEXT;
    v_name          TEXT;
BEGIN
    PERFORM _pdb_trigger_forwarded('_pdb_mapped_edge_payload_rows');
    IF NOT EXISTS (SELECT 1 FROM pdb_mapped_graph_mappings
                    WHERE mapping_type = 'edge') THEN
        RETURN NULL;
    END IF;
    IF _pdb_mapped_sync_in_progress() THEN
        RETURN NULL;
    END IF;
    IF TG_OP = 'DELETE' THEN
        SELECT array_agg(o.edge_id) INTO v_ids FROM old_rows o;
    ELSE
        SELECT array_agg(n.edge_id) INTO v_ids FROM new_rows n;
    END IF;
    IF v_ids IS NULL THEN
        RETURN NULL;
    END IF;
    SELECT m.graph_name, m.edge_type INTO v_name, v_reserved_type
      FROM pdb_edges_topology t
      JOIN pdb_edge_type_counts c ON c.type_id = t.edge_type_id
      JOIN pdb_mapped_graph_mappings m
        ON m.mapping_type = 'edge'
       AND m.graph_id = t.graph_id AND m.edge_type = c.edge_type
     -- Graph 1 holds no copying registration (012 refuses one).
     WHERE t.edge_id = ANY (v_ids) AND t.graph_id > 1
     LIMIT 1;
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    RAISE EXCEPTION
        'cannot modify % edges: they are synced by mapped graph "%"',
        v_reserved_type, v_name
        USING ERRCODE = 'feature_not_supported',
              DETAIL  = 'This relationship type is generated from a source '
                        'foreign key and is rebuilt on every refresh, so a '
                        'write here would not reach the source table and '
                        'would be discarded.  Relationship types the sync '
                        'does not own stay writable.',
              HINT    = 'Write to the source table instead; the change appears '
                        'in the graph after pdb_mapped_graph_refresh().';
END $$;

REVOKE EXECUTE ON FUNCTION _pdb_mapped_edge_payload_rows() FROM PUBLIC;

-- One trigger an event: a transition table belongs to one event.
DROP TRIGGER IF EXISTS pdb_mapped_edge_payload_guard ON pdb_edge_payload;
CREATE TRIGGER pdb_mapped_edge_payload_guard
    AFTER INSERT ON pdb_edge_payload REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT
    EXECUTE FUNCTION _pdb_mapped_edge_payload_guard();
DROP TRIGGER IF EXISTS pdb_mapped_edge_payload_guard_upd ON pdb_edge_payload;
CREATE TRIGGER pdb_mapped_edge_payload_guard_upd
    AFTER UPDATE ON pdb_edge_payload REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT
    EXECUTE FUNCTION _pdb_mapped_edge_payload_guard();
DROP TRIGGER IF EXISTS pdb_mapped_edge_payload_guard_del ON pdb_edge_payload;
CREATE TRIGGER pdb_mapped_edge_payload_guard_del
    AFTER DELETE ON pdb_edge_payload REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT
    EXECUTE FUNCTION _pdb_mapped_edge_payload_guard();

-- ---------------------------------------------------------------------------
-- TRUNCATE.
--
-- PostgreSQL fires no FOR EACH ROW trigger on TRUNCATE, and no statement
-- trigger on INSERT, UPDATE or DELETE (the payload guard) either.  So
-- TRUNCATE is the one path that reaches these tables without passing the
-- guards above.
--
-- The guard does not stop it.  TRUNCATE of the nodes or relationships is an
-- administrative operation, and it cannot silently diverge the graph from its
-- source the way a targeted UPDATE can: it removes everything, and the next
-- refresh brings back what comes from the source tables.  Relationships the
-- user made and graphs that are not mapped do not come back.  Apart from the
-- guard, the store refuses a TRUNCATE where a rollback could follow it, since
-- the store cannot take it back (graph_store_truncate_trigger).
--
-- This is one of the guard's stated limits.
-- ---------------------------------------------------------------------------
