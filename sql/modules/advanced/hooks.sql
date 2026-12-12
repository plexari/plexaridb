-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- hooks.sql
--
-- Apache 2.0, part of the core extension (not the enterprise add-on).
--
-- =============================================================================

-- ============================================================================
-- Graph-Level Hooks
--
-- Pre/post hooks at the graph operation layer (node create, edge relate,
-- delete, update) that complement PostgreSQL triggers for graph-aware
-- automation.
--
-- Users register PL/pgSQL callback functions that receive graph-aware
-- context (labels, edge type, properties) and are invoked on matching
-- graph mutations.
--
-- Hook types:
--   BEFORE — can reject mutations by raising an exception
--   AFTER  — for side effects (logging, cascading updates, notifications)
--
-- Usage:
--   SELECT pdb_register_hook('before_node_create', 'Person', 'my_validate_person');
--   SELECT pdb_register_hook('after_edge_create', 'KNOWS', 'my_notify_new_friend');
--   SELECT pdb_list_hooks();
--   SELECT pdb_unregister_hook(1);
-- ============================================================================

-- Hook registry table
CREATE TABLE IF NOT EXISTS pdb_graph_hooks (
    hook_id     SERIAL PRIMARY KEY,
    event_type  TEXT NOT NULL CHECK (event_type IN (
        'before_node_create', 'after_node_create',
        'before_node_update', 'after_node_update',
        'before_node_delete', 'after_node_delete',
        'before_edge_create', 'after_edge_create',
        'before_edge_delete', 'after_edge_delete'
    )),
    label_or_type TEXT DEFAULT NULL,   -- node label or edge type filter (NULL = all)
    callback_fn   TEXT NOT NULL,       -- name of PL/pgSQL function to call
    priority      INT DEFAULT 100,     -- lower = runs first
    enabled       BOOLEAN DEFAULT true,
    description   TEXT DEFAULT '',
    created_at    TIMESTAMPTZ DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_pdb_hooks_event
    ON pdb_graph_hooks (event_type, enabled);

-- ============================================================================
-- Hook Management API
-- ============================================================================

-- Register a new hook
CREATE OR REPLACE FUNCTION pdb_register_hook(
    p_event_type  TEXT,
    p_label_or_type TEXT DEFAULT NULL,
    p_callback_fn TEXT DEFAULT NULL,
    p_priority    INT DEFAULT 100,
    p_description TEXT DEFAULT ''
) RETURNS INT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_hook_id INT;
BEGIN
    -- Validate event type
    IF p_event_type NOT IN (
        'before_node_create', 'after_node_create',
        'before_node_update', 'after_node_update',
        'before_node_delete', 'after_node_delete',
        'before_edge_create', 'after_edge_create',
        'before_edge_delete', 'after_edge_delete'
    ) THEN
        RAISE EXCEPTION 'Invalid event_type: %. Valid: before/after_node/edge_create/update/delete', p_event_type;
    END IF;

    IF p_callback_fn IS NULL OR p_callback_fn = '' THEN
        RAISE EXCEPTION 'callback_fn is required';
    END IF;

    INSERT INTO pdb_graph_hooks (event_type, label_or_type, callback_fn, priority, description)
    VALUES (p_event_type, p_label_or_type, p_callback_fn, p_priority, p_description)
    RETURNING hook_id INTO v_hook_id;

    RETURN v_hook_id;
END;
$$ LANGUAGE plpgsql;

-- Unregister a hook by ID
CREATE OR REPLACE FUNCTION pdb_unregister_hook(p_hook_id INT)
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_deleted INT;
BEGIN
    DELETE FROM pdb_graph_hooks WHERE hook_id = p_hook_id;
    GET DIAGNOSTICS v_deleted = ROW_COUNT;
    RETURN v_deleted > 0;
END;
$$ LANGUAGE plpgsql;

-- Enable/disable a hook
CREATE OR REPLACE FUNCTION pdb_enable_hook(p_hook_id INT, p_enabled BOOLEAN DEFAULT true)
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_updated INT;
BEGIN
    UPDATE pdb_graph_hooks SET enabled = p_enabled WHERE hook_id = p_hook_id;
    GET DIAGNOSTICS v_updated = ROW_COUNT;
    RETURN v_updated > 0;
END;
$$ LANGUAGE plpgsql;

-- List all registered hooks
CREATE OR REPLACE FUNCTION pdb_list_hooks(p_event_type TEXT DEFAULT NULL)
RETURNS TABLE (
    hook_id       INT,
    event_type    TEXT,
    label_or_type TEXT,
    callback_fn   TEXT,
    priority      INT,
    enabled       BOOLEAN,
    description   TEXT,
    created_at    TIMESTAMPTZ
) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT h.hook_id, h.event_type, h.label_or_type, h.callback_fn,
           h.priority, h.enabled, h.description, h.created_at
    FROM pdb_graph_hooks h
    WHERE p_event_type IS NULL OR h.event_type = p_event_type
    ORDER BY h.event_type, h.priority, h.hook_id;
END;
$$ LANGUAGE plpgsql;

-- ============================================================================
-- Hook Dispatch Functions
--
-- These internal trigger functions look up registered hooks and execute
-- the user's callback functions with graph-aware context.
--
-- Callback functions receive a JSONB context argument:
--   {
--     "event": "node_create",
--     "timing": "before",
--     "node_id": 123,
--     "node_type": "Person",
--     "labels": ["Person", "Employee"],
--     "properties": {"name": "Alice", "age": 30},
--     "graph_id": 1
--   }
--
-- For edges:
--   {
--     "event": "edge_create",
--     "timing": "after",
--     "edge_id": 456,
--     "edge_type": "KNOWS",
--     "from_node": 123,
--     "to_node": 789,
--     "properties": {"since": 2020},
--     "graph_id": 1
--   }
-- ============================================================================

-- Internal: dispatch hooks for a given event
CREATE OR REPLACE FUNCTION _pdb_dispatch_hooks(
    p_event_type TEXT,
    p_label_or_type TEXT,
    p_context JSONB
) RETURNS VOID 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    hook RECORD;
    v_sql TEXT;
BEGIN
    -- A restore through pdb_graph_dump writes rows whose hooks ran when the
    -- dumped database wrote them; running them again would repeat their
    -- side effects, a log row for each restored row.
    IF _pdb_graph_dump_applying() THEN
        RETURN;
    END IF;
    FOR hook IN
        SELECT h.callback_fn
        FROM pdb_graph_hooks h
        WHERE h.event_type = p_event_type
          AND h.enabled = true
          AND (h.label_or_type IS NULL OR h.label_or_type = p_label_or_type)
        ORDER BY h.priority, h.hook_id
    LOOP
        -- Call the user's function with the context JSONB
        v_sql := format('SELECT %I($1)', hook.callback_fn);
        EXECUTE v_sql USING p_context;
    END LOOP;
END;
$$ LANGUAGE plpgsql;

-- ============================================================================
-- BEFORE triggers on pdb_nodes — pre-hooks
-- ============================================================================
CREATE OR REPLACE FUNCTION _pdb_node_before_hook() RETURNS trigger
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_event TEXT;
    v_context JSONB;
    v_label TEXT;
    v_row RECORD;
BEGIN
    IF TG_OP = 'INSERT' THEN
        v_event := 'before_node_create'; v_row := NEW;
    ELSIF TG_OP = 'UPDATE' THEN
        v_event := 'before_node_update'; v_row := NEW;
    ELSE
        v_event := 'before_node_delete'; v_row := OLD;
    END IF;
    v_label := v_row.node_type;

    -- The registry first: the context is built only for a row a hook
    -- will be called for.
    IF NOT EXISTS (
        SELECT 1 FROM pdb_graph_hooks
        WHERE event_type = v_event AND enabled = true
          AND (label_or_type IS NULL OR label_or_type = v_label)
    ) THEN
        RETURN v_row;
    END IF;
    v_context := jsonb_build_object(
        'event', CASE TG_OP WHEN 'INSERT' THEN 'node_create'
                           WHEN 'UPDATE' THEN 'node_update'
                           ELSE 'node_delete' END,
        'timing', 'before',
        'node_id', v_row.node_id, 'node_type', v_row.node_type,
        'labels', to_jsonb(v_row.node_labels),
        'properties', COALESCE(v_row.properties, '{}'::jsonb),
        'graph_id', v_row.graph_id
    );
    IF TG_OP = 'UPDATE' THEN
        v_context := v_context || jsonb_build_object(
            'old_properties', COALESCE(OLD.properties, '{}'::jsonb));
    END IF;
    PERFORM _pdb_dispatch_hooks(v_event, v_label, v_context);

    RETURN v_row;
END;
$$ LANGUAGE plpgsql;
REVOKE EXECUTE ON FUNCTION _pdb_node_before_hook() FROM PUBLIC;  -- a definer trigger: no role attaches it at will

-- ============================================================================
-- AFTER triggers on pdb_nodes — post-hooks
-- ============================================================================
CREATE OR REPLACE FUNCTION _pdb_node_after_hook() RETURNS trigger 
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_event TEXT;
    v_context JSONB;
    v_label TEXT;
    v_row RECORD;
BEGIN
    IF TG_OP = 'INSERT' THEN
        v_event := 'after_node_create'; v_row := NEW;
    ELSIF TG_OP = 'UPDATE' THEN
        v_event := 'after_node_update'; v_row := NEW;
    ELSE
        v_event := 'after_node_delete'; v_row := OLD;
    END IF;
    v_label := v_row.node_type;

    -- The registry first: the context is built only for a row a hook
    -- will be called for.
    IF NOT EXISTS (
        SELECT 1 FROM pdb_graph_hooks
        WHERE event_type = v_event AND enabled = true
          AND (label_or_type IS NULL OR label_or_type = v_label)
    ) THEN
        RETURN NULL;
    END IF;
    v_context := jsonb_build_object(
        'event', CASE TG_OP WHEN 'INSERT' THEN 'node_create'
                           WHEN 'UPDATE' THEN 'node_update'
                           ELSE 'node_delete' END,
        'timing', 'after',
        'node_id', v_row.node_id, 'node_type', v_row.node_type,
        'labels', to_jsonb(v_row.node_labels),
        'properties', COALESCE(v_row.properties, '{}'::jsonb),
        'graph_id', v_row.graph_id
    );
    IF TG_OP = 'UPDATE' THEN
        v_context := v_context || jsonb_build_object(
            'old_properties', COALESCE(OLD.properties, '{}'::jsonb));
    END IF;
    PERFORM _pdb_dispatch_hooks(v_event, v_label, v_context);

    RETURN NULL;
END;
$$ LANGUAGE plpgsql;
REVOKE EXECUTE ON FUNCTION _pdb_node_after_hook() FROM PUBLIC;  -- a definer trigger: no role attaches it at will

-- ============================================================================
-- BEFORE triggers on pdb_edges — pre-hooks
-- ============================================================================
CREATE OR REPLACE FUNCTION _pdb_edge_before_hook() RETURNS trigger
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_event TEXT;
    v_context JSONB;
    v_etype TEXT;
    v_row RECORD;
BEGIN
    IF TG_OP = 'INSERT' THEN
        v_event := 'before_edge_create'; v_row := NEW;
    ELSE
        v_event := 'before_edge_delete'; v_row := OLD;
    END IF;

    -- The registry first: the type name and the properties are read only
    -- for a row a hook will be called for.
    IF NOT EXISTS (SELECT 1 FROM pdb_graph_hooks
                    WHERE event_type = v_event AND enabled = true) THEN
        RETURN v_row;
    END IF;
    v_etype := _pdb_edge_type_name(v_row.edge_type_id);
    IF EXISTS (
        SELECT 1 FROM pdb_graph_hooks
        WHERE event_type = v_event AND enabled = true
          AND (label_or_type IS NULL OR label_or_type = v_etype)
    ) THEN
        v_context := jsonb_build_object(
            'event', CASE WHEN TG_OP = 'INSERT' THEN 'edge_create' ELSE 'edge_delete' END,
            'timing', 'before',
            'edge_id', v_row.edge_id, 'edge_type', v_etype,
            'from_node', v_row.from_node, 'to_node', v_row.to_node,
            'properties', _pdb_edge_props(v_row.edge_id),
            'graph_id', v_row.graph_id
        );
        PERFORM _pdb_dispatch_hooks(v_event, v_etype, v_context);
    END IF;

    RETURN v_row;
END;
$$ LANGUAGE plpgsql;
REVOKE EXECUTE ON FUNCTION _pdb_edge_before_hook() FROM PUBLIC;  -- a definer trigger: no role attaches it at will

-- ============================================================================
-- AFTER triggers on pdb_edges — post-hooks
-- ============================================================================
CREATE OR REPLACE FUNCTION _pdb_edge_after_hook() RETURNS trigger 
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_event TEXT;
    v_context JSONB;
    v_etype TEXT;
    v_row RECORD;
BEGIN
    IF TG_OP = 'INSERT' THEN
        v_event := 'after_edge_create'; v_row := NEW;
    ELSE
        v_event := 'after_edge_delete'; v_row := OLD;
    END IF;

    -- The registry first, as in the before hook.
    IF NOT EXISTS (SELECT 1 FROM pdb_graph_hooks
                    WHERE event_type = v_event AND enabled = true) THEN
        RETURN NULL;
    END IF;
    v_etype := _pdb_edge_type_name(v_row.edge_type_id);
    IF EXISTS (
        SELECT 1 FROM pdb_graph_hooks
        WHERE event_type = v_event AND enabled = true
          AND (label_or_type IS NULL OR label_or_type = v_etype)
    ) THEN
        v_context := jsonb_build_object(
            'event', CASE WHEN TG_OP = 'INSERT' THEN 'edge_create' ELSE 'edge_delete' END,
            'timing', 'after',
            'edge_id', v_row.edge_id, 'edge_type', v_etype,
            'from_node', v_row.from_node, 'to_node', v_row.to_node,
            'properties', _pdb_edge_props(v_row.edge_id),
            'graph_id', v_row.graph_id
        );
        PERFORM _pdb_dispatch_hooks(v_event, v_etype, v_context);
    END IF;

    RETURN NULL;
END;
$$ LANGUAGE plpgsql;
REVOKE EXECUTE ON FUNCTION _pdb_edge_after_hook() FROM PUBLIC;  -- a definer trigger: no role attaches it at will

-- ============================================================================
-- The hook triggers: each exists only while an enabled hook needs it, with
-- exactly the events those hooks name.  A row trigger calls its function
-- for every row of every write; with no hook registered, the common case,
-- that would be a PL/pgSQL call per row with nothing to do.
--
-- _pdb_hooks_attach() brings the four triggers in line with the registry.
-- The registry's statement trigger runs it after any change to
-- pdb_graph_hooks (the register, unregister and enable functions, or DML),
-- and the module runs it once below, so re-applying the module converges.
--
-- Two syncs never interleave: each locks the registry SHARE UPDATE
-- EXCLUSIVE until commit, a mode that conflicts with itself and not with
-- the registry's own writes, and that a role without rights on the table
-- cannot take.  Under READ COMMITTED the registry and the triggers are read
-- after the lock, under a snapshot that sees every change committed before
-- it and this transaction's own; one still running elsewhere syncs after
-- this one commits, and decides from this one's result.  Under a stricter
-- isolation level the snapshot can predate another session's change, of
-- the registry or of the triggers, so a sync there reads neither: it
-- attaches all four triggers with every event (CREATE OR REPLACE acts on
-- the catalog as it is), always correct, and a later READ COMMITTED sync
-- narrows them.
--
-- Under READ COMMITTED, DDL runs only where something changes: DROP
-- TRIGGER locks its table ACCESS EXCLUSIVE until commit, and a change to
-- the node hooks must not lock the edge table.  (Outside it every sync
-- replaces all four, locking both tables SHARE ROW EXCLUSIVE.)  A change
-- waits at most 5 seconds for its table's
-- lock and then fails, the registry change with it, rather than queue every
-- later statement on the graph behind it (a caller's own shorter
-- lock_timeout stands).  The statements name only constants; no registry
-- text reaches them.  The names sort before the change log's triggers, so
-- the hooks run first.
--
-- The registry's trigger is ENABLE ALWAYS, so it runs under
-- session_replication_role = replica and in logical replication's apply as
-- well.  A registry loaded with its triggers disabled (pg_restore
-- --disable-triggers) needs one SELECT plexaridb._pdb_hooks_attach(), as the
-- owner; re-applying this module runs it.
-- ============================================================================
CREATE OR REPLACE FUNCTION _pdb_hooks_attach() RETURNS void
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_exact  boolean := current_setting('transaction_isolation') = 'read committed';
    v_wait   text := current_setting('lock_timeout');
    t        record;
    v_events text;
    v_mask   integer;
    v_type   integer;
    v_fn     oid;
    v_have   boolean;
BEGIN
    LOCK TABLE pdb_graph_hooks IN SHARE UPDATE EXCLUSIVE MODE;
    IF v_wait = '0' THEN
        PERFORM set_config('lock_timeout', '5s', true);
    END IF;
    FOR t IN
        SELECT * FROM (VALUES
            ('aaa_pdb_node_before_hook', 'pdb_nodes', 'BEFORE', 'before', 'node',
             '_pdb_node_before_hook'),
            ('aab_pdb_node_after_hook', 'pdb_nodes', 'AFTER', 'after', 'node',
             '_pdb_node_after_hook'),
            ('aaa_pdb_edge_before_hook', 'pdb_edges_topology', 'BEFORE', 'before', 'edge',
             '_pdb_edge_before_hook'),
            ('aab_pdb_edge_after_hook', 'pdb_edges_topology', 'AFTER', 'after', 'edge',
             '_pdb_edge_after_hook')
        ) AS v(trg, tbl, timing, prefix, kind, fn)
    LOOP
        -- The events, as pg_trigger.tgtype's bits: _create is INSERT,
        -- _delete DELETE, _update UPDATE (a node's only).
        SELECT string_agg(e.ev, ' OR ' ORDER BY e.bit), COALESCE(sum(e.bit), 0)::integer
          INTO v_events, v_mask
          FROM (VALUES ('INSERT', 'create', 4), ('DELETE', 'delete', 8),
                       ('UPDATE', 'update', 16)) AS e(ev, op, bit)
         WHERE (t.kind = 'node' OR e.op <> 'update')
           AND (NOT v_exact OR EXISTS (
                SELECT 1 FROM pdb_graph_hooks h
                 WHERE h.enabled
                   AND h.event_type = t.prefix || '_' || t.kind || '_' || e.op));
        -- Outside READ COMMITTED the trigger is not read: it is replaced
        -- with every event whatever this snapshot shows of it.
        v_have := false;
        IF v_exact THEN
            SELECT tg.tgtype::integer, tg.tgfoid INTO v_type, v_fn
              FROM pg_trigger tg
             WHERE tg.tgrelid = t.tbl::regclass AND tg.tgname = t.trg;
            v_have := FOUND;
        END IF;
        BEGIN
            IF v_mask = 0 THEN
                IF v_have THEN
                    EXECUTE format('DROP TRIGGER %I ON %I', t.trg, t.tbl);
                END IF;
            ELSIF NOT v_have
                  OR v_type <> (1 | v_mask | CASE t.timing WHEN 'BEFORE' THEN 2 ELSE 0 END)
                  OR v_fn <> (t.fn || '()')::regprocedure THEN
                -- 1: FOR EACH ROW; 2: BEFORE
                EXECUTE format('CREATE OR REPLACE TRIGGER %I %s %s ON %I '
                               'FOR EACH ROW EXECUTE FUNCTION %I()',
                               t.trg, t.timing, v_events, t.tbl, t.fn);
            END IF;
        EXCEPTION WHEN lock_not_available THEN
            RAISE EXCEPTION 'the hook triggers on % could not be changed: the table is in use', t.tbl
                USING ERRCODE = 'lock_not_available',
                      HINT = 'A hook change locks the graph table its trigger is on and waits '
                             'at most 5 seconds for it; run it again when fewer statements '
                             'hold the table.';
        END;
    END LOOP;
    PERFORM set_config('lock_timeout', v_wait, true);
END $$ LANGUAGE plpgsql;
REVOKE EXECUTE ON FUNCTION _pdb_hooks_attach() FROM PUBLIC;  -- DDL as the owner: the owner runs it

CREATE OR REPLACE FUNCTION _pdb_hooks_changed() RETURNS trigger
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM _pdb_hooks_attach();
    RETURN NULL;
END $$ LANGUAGE plpgsql;
REVOKE EXECUTE ON FUNCTION _pdb_hooks_changed() FROM PUBLIC;  -- a definer trigger: no role attaches it at will

CREATE OR REPLACE TRIGGER pdb_graph_hooks_changed
    AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE ON pdb_graph_hooks
    FOR EACH STATEMENT EXECUTE FUNCTION _pdb_hooks_changed();
ALTER TABLE pdb_graph_hooks ENABLE ALWAYS TRIGGER pdb_graph_hooks_changed;

DO $$ BEGIN PERFORM _pdb_hooks_attach(); END $$;

-- ============================================================================
-- Documentation
-- ============================================================================

COMMENT ON TABLE pdb_graph_hooks IS
'Registry of graph-level hooks (pre/post callbacks on graph mutations).

Registered functions are called with a JSONB context containing:
  event, timing, node_id/edge_id, type, labels, properties, graph_id.

Before-hooks can reject mutations by raising an exception.
After-hooks run side effects (logging, cascading, notifications).';

COMMENT ON FUNCTION pdb_register_hook(TEXT, TEXT, TEXT, INT, TEXT) IS
'Register a graph-level hook.

Parameters:
  p_event_type    — e.g. before_node_create, after_edge_delete
  p_label_or_type — filter by node label or edge type (NULL = all)
  p_callback_fn   — PL/pgSQL function name (receives JSONB context)
  p_priority      — execution order (lower = first, default 100)
  p_description   — human-readable description

Returns: hook_id

Example:
  SELECT pdb_register_hook(''after_node_create'', ''Person'', ''my_audit_fn'');
  SELECT pdb_register_hook(''before_edge_create'', NULL, ''my_validate_edge'');';

COMMENT ON FUNCTION pdb_list_hooks(TEXT) IS
'List registered graph hooks, optionally filtered by event type.

Example:
  SELECT * FROM pdb_list_hooks();
  SELECT * FROM pdb_list_hooks(''before_node_create'');';
