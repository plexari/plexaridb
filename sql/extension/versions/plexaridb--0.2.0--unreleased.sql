-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- What ALTER EXTENSION plexaridb UPDATE runs in a database that holds the
-- release named first in this file's name.  It must leave the database with
-- the same objects as a fresh install: a definition here is a copy of the
-- one in sql/extension/ or sql/modules/, and
-- test/tap/t/087_extension_update.pl compares the two catalogs.

-- ============================================================================
-- Dropping a mapped or topology graph takes its change-log triggers with it.
-- One left behind by an earlier drop of the default graph's registration no
-- longer refuses writes to its table, unless the table was renamed and
-- registered again since, or another registered table has its old name.
-- ============================================================================

-- The statements that drop a graph's change-log triggers from one table, or
-- NULL when it has none.  Each trigger is found by its function and its first
-- argument, the graph's id, whatever the table is called now.
CREATE OR REPLACE FUNCTION _pdb_vchange_drop_statements(p_graph_id INTEGER, p_relid OID)
RETURNS TEXT
LANGUAGE sql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT string_agg(format('DROP TRIGGER %I ON %s;', t.tgname, p_relid::regclass), ' '
                      ORDER BY t.tgname)
      FROM pg_trigger t
     WHERE t.tgrelid = p_relid
       AND t.tgfoid IN ('_pdb_vchange_stmt_insert()'::regprocedure,
                        '_pdb_vchange_stmt_update()'::regprocedure,
                        '_pdb_vchange_stmt_delete()'::regprocedure)
       AND split_part(encode(t.tgargs, 'escape'), E'\\000', 1) = p_graph_id::text;
$$;

-- Drops every change-log trigger a graph has, for pdb_mapped_graph_drop.  It
-- looks for the triggers and not for the graph's registered tables, so one on
-- a table no longer registered goes too.  Only a table's owner may drop its
-- triggers; the owner of a graph needs no more than TRIGGER to install them.
-- Those on another role's table stay, with a WARNING that says what drops
-- them; _pdb_vchange_source says what a write does then.  An error, a lock timeout
-- among them, ends the drop of the graph.
-- Any role may call it, as pdb_mapped_graph_drop's caller does: it drops no
-- trigger the caller could not drop by hand.
CREATE OR REPLACE FUNCTION _pdb_vchange_drop_all(p_graph_id INTEGER)
RETURNS VOID
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_table RECORD;
BEGIN
    FOR v_table IN
        SELECT c.oid,
               pg_has_role(current_user, c.relowner, 'USAGE')
               AND has_schema_privilege(c.relnamespace, 'USAGE') AS may_drop,
               _pdb_vchange_drop_statements(p_graph_id, c.oid) AS drops
          FROM pg_class c
         WHERE c.oid IN (SELECT t.tgrelid FROM pg_trigger t
                          WHERE t.tgfoid IN ('_pdb_vchange_stmt_insert()'::regprocedure,
                                             '_pdb_vchange_stmt_update()'::regprocedure,
                                             '_pdb_vchange_stmt_delete()'::regprocedure))
         ORDER BY c.oid
    LOOP
        CONTINUE WHEN v_table.drops IS NULL;
        IF v_table.may_drop THEN
            EXECUTE v_table.drops;
        ELSE
            RAISE WARNING 'the change-log triggers on % stay: dropping them takes its owner, with USAGE on its schema',
                v_table.oid::regclass
                USING HINT = 'As the table''s owner: ' || v_table.drops;
        END IF;
    END LOOP;
END $$;

-- Whether a change-log trigger's change is logged.  A trigger whose graph no
-- longer exists logs nothing and lets the write through, with a warning that
-- names it and how to drop it: pg_dump carries the triggers with the user's
-- table, and a restore without their graph (a dump that left registered
-- graphs out, a partial restore) would otherwise make the table refuse every
-- write.  Logging nothing is safe: a restore sets the graph id sequence past
-- every graph id the dump's source held, so no graph made later takes the
-- id and inherits the trigger.  A trigger whose graph exists but has no such
-- table logs nothing either, with the same warning.  One that names a table
-- the graph has, from another table, is refused: a role must not log a change
-- for a graph from a table of its own.  So is one left on a table that was
-- renamed since and registered again under its new name.
CREATE OR REPLACE FUNCTION _pdb_vchange_source(p_graph_id INTEGER, p_schema TEXT, p_table TEXT,
                                               p_relid OID)
RETURNS BOOLEAN
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pdb_graphs g WHERE g.graph_id = p_graph_id) THEN
        RAISE WARNING 'a change-log trigger on % names graph %, which does not exist: the change is not logged',
            p_relid::regclass, p_graph_id
            USING HINT = 'Drop the triggers the graph left behind: '
                         || COALESCE(_pdb_vchange_drop_statements(p_graph_id, p_relid), '(none found)');
        RETURN false;
    END IF;
    -- The default graph outlives its registration, and may be registered
    -- again over other tables.  A trigger the first one left behind names a
    -- table the graph does not have: it logs nothing, and must not refuse the
    -- table's writes.
    IF NOT EXISTS (SELECT 1 FROM pdb_mapped_graph_mappings m
                    WHERE m.graph_id = p_graph_id
                      AND (m.source_oid = p_relid
                           OR (m.source_schema = p_schema AND m.source_table = p_table))) THEN
        RAISE WARNING 'a change-log trigger on % names graph %, which does not have the table: the change is not logged',
            p_relid::regclass, p_graph_id
            USING HINT = 'Drop the triggers the graph left behind: '
                         || COALESCE(_pdb_vchange_drop_statements(p_graph_id, p_relid), '(none found)');
        RETURN false;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pdb_mapped_graph_mappings m
                    WHERE m.graph_id = p_graph_id AND m.source_schema = p_schema
                      AND m.source_table = p_table AND m.source_oid = p_relid) THEN
        RAISE EXCEPTION 'a change-log trigger on % names %.% of graph %, which is another table',
            p_relid::regclass, p_schema, p_table, p_graph_id
            USING ERRCODE = 'object_not_in_prerequisite_state',
                  HINT = 'In one transaction, so that no write goes unlogged: '
                         || COALESCE(_pdb_vchange_drop_statements(p_graph_id, p_relid), '(none found)')
                         || ' Then pdb_mapped_graph_install_triggers() for the graph.';
    END IF;
    RETURN true;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_vchange_source(INTEGER, TEXT, TEXT, OID) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_mapped_graph_drop(p_graph_name TEXT)
RETURNS VOID
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_graph_id INTEGER;
BEGIN
    -- Exempt from the mapped write guard (027_mapped_write_guard.sql).
    -- Dropping a registered graph deliberately removes its synced nodes and
    -- edges; there is no write to lose, because the graph itself is going
    -- away.  Without this the guard refuses drop() outright.
    SET LOCAL plexaridb.mapped_sync_in_progress = 'on';

    SELECT g.graph_id INTO v_graph_id
    FROM pdb_graphs g WHERE g.graph_name = p_graph_name;
    IF v_graph_id IS NULL THEN
        RAISE EXCEPTION 'Mapped graph "%" does not exist', p_graph_name;
    END IF;
    -- The owner, or a superuser, whose drop also clears a graph whose owner
    -- role is gone.
    IF EXISTS (SELECT 1 FROM pdb_mapped_graph_mappings m WHERE m.graph_id = v_graph_id)
       AND NOT _pdb_mapped_owns(v_graph_id)
       AND NOT (SELECT r.rolsuper FROM pg_roles r WHERE r.rolname = current_user) THEN
        PERFORM _pdb_mapped_owner_check(v_graph_id);
    END IF;

    -- A topology graph's anchors go first, so the tables are free again.
    PERFORM _pdb_mapped_anchor_drop(v_graph_id, a.anchor_oid, NULL)
       FROM (SELECT DISTINCT m.anchor_oid FROM pdb_mapped_graph_mappings m
              WHERE m.graph_id = v_graph_id AND m.anchor_oid IS NOT NULL) a;

    -- The default graph is never dropped, and its rows may not all be this
    -- registration's: only what the map names goes, and the graph stays.
    IF v_graph_id = 1 THEN
        -- pdb-edge-delete-ok: the edges of the registration's own nodes.
        DELETE FROM pdb_edges_topology e
         WHERE e.from_node IN (SELECT m.node_id FROM pdb_mapped_node_map m WHERE m.graph_id = 1)
            OR e.to_node IN (SELECT m.node_id FROM pdb_mapped_node_map m WHERE m.graph_id = 1);
        DELETE FROM pdb_nodes n
         WHERE n.node_id IN (SELECT m.node_id FROM pdb_mapped_node_map m WHERE m.graph_id = 1);
        DELETE FROM pdb_mapped_node_map WHERE graph_id = 1;
        DELETE FROM pdb_mapped_graph_mappings WHERE graph_name = p_graph_name;
        PERFORM _pdb_mapped_release_owner(1);
        PERFORM _pdb_vchange_drop_all(1);
        RETURN;
    END IF;

    -- pdb-edge-delete-ok: dropping the whole graph. Every edge in it goes,
    -- user-created ones included -- that is what "drop" means, and the
    -- caller asked for it explicitly by name.
    DELETE FROM pdb_edges_topology e
     WHERE EXISTS (SELECT 1 FROM pdb_nodes n
                   WHERE n.graph_id = v_graph_id
                     AND (e.from_node = n.node_id OR e.to_node = n.node_id));
    -- pdb-edge-delete-ok: same drop, second sweep for edges whose endpoints
    -- were already gone.
    DELETE FROM pdb_edges_topology WHERE graph_id = v_graph_id;
    DELETE FROM pdb_nodes WHERE graph_id = v_graph_id;
    DELETE FROM pdb_mapped_node_map WHERE graph_id = v_graph_id;
    DELETE FROM pdb_mapped_graph_mappings WHERE graph_name = p_graph_name;
    PERFORM _pdb_mapped_release_owner(v_graph_id);
    PERFORM pdb_drop_graph(p_graph_name);
    -- The change-log triggers go with the graph: left behind, they would warn
    -- at every write to the user's tables.  Last, because dropping one keeps
    -- everyone from the table until the transaction ends, and the deletes
    -- above can take long.
    PERFORM _pdb_vchange_drop_all(v_graph_id);
END $$;

-- ============================================================================
-- Dropping a table no graph is registered on takes no lock on the mappings.
-- ============================================================================

CREATE OR REPLACE FUNCTION _pdb_mapped_forget_dropped()
RETURNS event_trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_src   RECORD;
    v_cols  TEXT[];
    v_ids   INTEGER[];
    v_props TEXT[];
    v_m     RECORD;
    v_rels  OID[];      -- the relations dropped whole
BEGIN
    IF to_regclass('pdb_mapped_graph_mappings') IS NULL THEN
        RETURN;     -- the extension itself is being dropped
    END IF;
    IF _pdb_mapped_anchor_internal() THEN
        RETURN;     -- an anchor function replacing or removing an anchor
    END IF;
    SELECT COALESCE(array_agg(d.objid), '{}') INTO v_rels
      FROM pg_event_trigger_dropped_objects() d
     WHERE d.classid = 'pg_class'::regclass AND d.objsubid = 0;

    -- Only where there is one: an UPDATE of no row still locks the table until
    -- the transaction ends, and the WAL apply worker waits for that lock.
    IF EXISTS (SELECT 1 FROM pdb_mapped_graph_mappings m
                WHERE NOT _pdb_mapped_is_topology(m.graph_id)
                  AND m.source_oid = ANY (v_rels)) THEN
        UPDATE pdb_mapped_graph_mappings m SET source_oid = NULL
         WHERE NOT _pdb_mapped_is_topology(m.graph_id)
           AND m.source_oid = ANY (v_rels);
    END IF;

    FOR v_src IN
        SELECT DISTINCT m.graph_id, m.graph_name, m.source_schema, m.source_table,
               m.source_oid, m.anchor_oid
          FROM pdb_mapped_graph_mappings m
         WHERE _pdb_mapped_is_topology(m.graph_id)
           AND (m.source_oid = ANY (v_rels)
                OR m.anchor_oid = ANY (v_rels))
         ORDER BY m.graph_id, m.source_schema, m.source_table
    LOOP
        -- Removed already with an earlier source of this statement.
        CONTINUE WHEN NOT EXISTS (
            SELECT 1 FROM pdb_mapped_graph_mappings m
             WHERE m.graph_id = v_src.graph_id AND m.source_schema = v_src.source_schema
               AND m.source_table = v_src.source_table);
        v_ids := NULL;
        IF v_src.source_oid = ANY (v_rels) THEN
            v_ids := _pdb_mapped_source_mappings(v_src.graph_id, v_src.source_schema,
                                                   v_src.source_table);
            RAISE NOTICE '%.% was dropped, and its nodes and relationships left graph "%"',
                v_src.source_schema, v_src.source_table, v_src.graph_name;
            PERFORM _pdb_mapped_mappings_forget(v_src.graph_id, v_ids);
            CONTINUE;
        END IF;

        SELECT array_agg(d.address_names[3]) INTO v_cols
          FROM pg_event_trigger_dropped_objects() d
         WHERE d.classid = 'pg_class'::regclass AND d.objid = v_src.source_oid AND d.objsubid > 0;
        IF v_cols IS NULL THEN
            RAISE EXCEPTION 'the view dropped is the anchor of %.%, a source of topology graph "%"',
                v_src.source_schema, v_src.source_table, v_src.graph_name
                USING ERRCODE = 'dependent_objects_still_exist',
                      HINT = 'Release it with pdb_mapped_source_release() around a change to the table, or remove the source with pdb_mapped_source_unregister().';
        END IF;

        -- A key column, or a join table's column: the source goes.
        IF EXISTS (SELECT 1 FROM pdb_mapped_graph_mappings m
                    WHERE m.graph_id = v_src.graph_id AND m.source_schema = v_src.source_schema
                      AND m.source_table = v_src.source_table
                      AND (m.mapping_type = 'node' OR m.from_table IS NOT NULL)
                      AND COALESCE(m.id_columns, '{}') || COALESCE(m.fk_columns, '{}') && v_cols) THEN
            v_ids := _pdb_mapped_source_mappings(v_src.graph_id, v_src.source_schema,
                                                   v_src.source_table);
            RAISE NOTICE 'a key column of %.% was dropped, and its nodes and relationships left graph "%"',
                v_src.source_schema, v_src.source_table, v_src.graph_name;
            PERFORM _pdb_mapped_mappings_forget(v_src.graph_id, v_ids);
            CONTINUE;
        END IF;

        -- A foreign-key column: the relations that read it go.
        SELECT array_agg(m.mapping_id) INTO v_ids FROM pdb_mapped_graph_mappings m
         WHERE m.graph_id = v_src.graph_id AND m.source_schema = v_src.source_schema
           AND m.source_table = v_src.source_table AND m.mapping_type = 'edge'
           AND m.from_table IS NULL AND COALESCE(m.fk_columns, '{}') && v_cols;
        IF v_ids IS NOT NULL THEN
            RAISE NOTICE 'a foreign-key column of %.% was dropped, and the % relationships left graph "%"',
                v_src.source_schema, v_src.source_table,
                (SELECT string_agg(m.edge_type, ', ' ORDER BY m.edge_type)
                   FROM pdb_mapped_graph_mappings m WHERE m.mapping_id = ANY (v_ids)),
                v_src.graph_name;
            PERFORM _pdb_mapped_mappings_forget(v_src.graph_id, v_ids);
        END IF;

        -- Listed property columns: the properties go.
        FOR v_m IN SELECT m.mapping_id,
                          (SELECT array_agg(p.name ORDER BY p.ord)
                             FROM unnest(m.properties_columns,
                                         COALESCE(m.properties_sources, m.properties_columns))
                                  WITH ORDINALITY AS p(name, col, ord)
                            WHERE p.col = ANY (v_cols)) AS gone
                     FROM pdb_mapped_graph_mappings m
                    WHERE m.graph_id = v_src.graph_id AND m.source_schema = v_src.source_schema
                      AND m.source_table = v_src.source_table AND m.mapping_type = 'node'
                      AND m.properties_columns IS NOT NULL LOOP
            IF v_m.gone IS NOT NULL THEN
                PERFORM _pdb_mapped_drop_properties(v_m.mapping_id, v_m.gone);
            END IF;
        END LOOP;
        -- The anchor went with the column; make it again over what is left.
        IF NOT EXISTS (SELECT 1 FROM pdb_mapped_graph_mappings m
                         JOIN pg_class c ON c.oid = m.anchor_oid
                        WHERE m.graph_id = v_src.graph_id AND m.source_schema = v_src.source_schema
                          AND m.source_table = v_src.source_table) THEN
            PERFORM _pdb_mapped_anchor_set(v_src.graph_id, v_src.source_schema, v_src.source_table);
        END IF;
    END LOOP;
EXCEPTION
    -- A privilege refusal, a cancel, a serialization failure and its own
    -- refusal go as they are.
    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
    WHEN dependent_objects_still_exist THEN RAISE;
    WHEN others THEN
        RAISE EXCEPTION 'a topology graph could not follow the drop: %', SQLERRM
            USING ERRCODE = SQLSTATE,
                  HINT = 'Remove the source first with pdb_mapped_source_unregister(), or drop the graph with pdb_mapped_graph_drop().';
END $$;
