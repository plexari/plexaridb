-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Mapped Graph — Incremental Refresh
--
-- Trigger-based change log that lets pdb_mapped_graph_refresh() process
-- only (table, pk) pairs that changed since the last refresh instead of
-- rebuilding every registered table from scratch.
--
-- Design:
--   pdb_mapped_change_log     — append-only log of every source-table mutation
--   pdb_mapped_refresh_state  — when each graph last applied its changes
--   _pdb_vchange_stmt_*()       — statement triggers fired AFTER INSERT/UPDATE/
--                                DELETE on every registered source table
--   pdb_mapped_graph_install_triggers(graph) — adds triggers to all source
--                                               tables for a mapped graph
--   pdb_mapped_graph_refresh_incremental(graph) — re-syncs the changed rows
--                                                  and their relationships
--
-- A log row is applied once: the refresh marks the rows its snapshot sees, in
-- its own transaction, and syncs them there.  A row of a transaction still open
-- is not seen, so the next refresh takes it, whatever its place in the log; a
-- refresh that fails unmarks what it took.
--
-- Staleness contract under this mode: the graph is as fresh as the last
-- pdb_mapped_graph_refresh_incremental() call, so its freshness is set by
-- how often a scheduler (cron, the janitor's auto-refresh) calls it.
--
-- For freshness with no scheduled call, see the WAL-apply worker
-- (plexaridb.wal_apply_enabled), a separate, opt-in path that follows the
-- source tables through logical replication.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- Catalog: the change log itself
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS pdb_mapped_change_log (
    log_seq        BIGSERIAL PRIMARY KEY,
    graph_id       INTEGER NOT NULL,
    source_schema  TEXT NOT NULL,
    source_table   TEXT NOT NULL,
    source_pk      TEXT NOT NULL,  -- composite PKs joined via \x1F, same as node_map
    op             CHAR(1) NOT NULL CHECK (op IN ('I','U','D')),
    changed_at     TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    applied_at     TIMESTAMPTZ
);

-- Index for incremental refresh scans: "changes in graph X since log_seq Y"
CREATE INDEX IF NOT EXISTS idx_vchange_graph_seq
    ON pdb_mapped_change_log(graph_id, log_seq);
CREATE INDEX IF NOT EXISTS idx_vchange_pending
    ON pdb_mapped_change_log(graph_id) WHERE applied_at IS NULL;

-- Only its owner's role writes the log (the change-log triggers run as it, the
-- workers hold it), or a refresh inside the owner switch: a role granted the
-- table cannot forge a change for a refresh to read, or erase one.
DROP TRIGGER IF EXISTS _pdb_mapped_change_log_guard ON pdb_mapped_change_log;
CREATE TRIGGER _pdb_mapped_change_log_guard
    BEFORE INSERT OR UPDATE OR DELETE OR TRUNCATE ON pdb_mapped_change_log
    FOR EACH STATEMENT EXECUTE FUNCTION _pdb_mapped_change_log_guard();

-- Per graph: the highest log_seq a refresh has applied and when the last
-- refresh ran.  These are a record only; a refresh finds its work by the
-- log's applied_at, not by last_processed_seq.  The row is also the lock that
-- keeps two refreshes of one graph apart.  failures and retry_after: the
-- workers' back-off for a graph whose refresh fails, doubling to an hour; a
-- refresh that succeeds, or set_owner, resets it.
CREATE TABLE IF NOT EXISTS pdb_mapped_refresh_state (
    graph_id            INTEGER PRIMARY KEY,
    last_processed_seq  BIGINT NOT NULL DEFAULT 0,
    last_refreshed_at   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    failures            INTEGER NOT NULL DEFAULT 0,
    retry_after         TIMESTAMPTZ
);

-- A trigger's note that this transaction logged a change: the janitor hears of
-- it at commit (plexaridb.mapped_auto_refresh).
CREATE OR REPLACE FUNCTION _pdb_mapped_note_pending()
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_mapped_note_pending'
LANGUAGE C;

-- ----------------------------------------------------------------------------
-- Statement-level trigger functions: capture every mutation on a registered
-- source table.  The trigger arguments (TG_ARGV) carry graph_id, schema, the
-- id column names and the table, so the function can form the source_pk.  The
-- schema and table are the names the source was registered under, which the
-- log keys the change by: a renamed table keeps logging for its mapping.
--
-- Each is two functions.  The one a trigger names is written in C and
-- checks the trigger's event and transition tables; it hands the call to
-- the function of its name with _rows added, which writes the log as its
-- owner (SECURITY DEFINER), so a role that may write a registered table
-- need not reach the extension's schema.  The _rows function asks that the
-- table it fires on is the mapping's source, so a role that puts the
-- trigger on a table of its own, naming another graph, logs nothing.
--
-- AFTER STATEMENT triggers with REFERENCING NEW/OLD TABLE produce
-- a single bulk INSERT into pdb_mapped_change_log per source statement,
-- regardless of how many rows it changed. A per-row INSERT into the
-- changelog pays per-row btree-insert + WAL overhead on every row; the
-- bulk INSERT collapses that to one statement plan and one WAL record
-- per N rows.
--
-- Three separate functions because TG_OP only matches one branch and the
-- transition tables are op-specific (NEW TABLE for INSERT, OLD TABLE for
-- DELETE, both for UPDATE).
-- ----------------------------------------------------------------------------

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

-- The key columns a change-log trigger reads, once _pdb_vchange_source has
-- matched its table: the mapping's, as they are named now, since a rename of a topology source's key column renames them
-- in the mapping (_pdb_mapped_follow_renames); the trigger's own list when
-- no mapping names them.
CREATE OR REPLACE FUNCTION _pdb_vchange_key_columns(p_graph_id INTEGER, p_schema TEXT, p_table TEXT,
                                                    p_installed TEXT[])
RETURNS TEXT[]
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN COALESCE((SELECT COALESCE(m.id_columns, ARRAY[m.id_column])
                       FROM pdb_mapped_graph_mappings m
                      WHERE m.graph_id = p_graph_id AND m.source_schema = p_schema
                        AND m.source_table = p_table
                        AND (m.mapping_type = 'node' OR m.from_table IS NOT NULL)
                      LIMIT 1),
                    p_installed);
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_vchange_key_columns(INTEGER, TEXT, TEXT, TEXT[]) FROM PUBLIC;

-- A change-log key over a transition table's rows, as an SQL expression on
-- alias p_alias.  The triggers run as the log's owner, so the expression must
-- run no code the table's owner wrote: a built-in type is formatted as to_jsonb
-- formats it, and any other type by its output function, which only a
-- superuser can define.  to_jsonb on such a type would call a cast to json
-- that its owner may have created.  A key column the table no longer has
-- gives a null key, which logs nothing.
CREATE OR REPLACE FUNCTION _pdb_vchange_key_expr(p_relid OID, p_alias TEXT, p_columns TEXT[])
RETURNS TEXT
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_parts TEXT[] := ARRAY[]::TEXT[];
    v_col   TEXT;
    v_type  OID;
BEGIN
    FOREACH v_col IN ARRAY p_columns LOOP
        SELECT a.atttypid INTO v_type FROM pg_attribute a
         WHERE a.attrelid = p_relid AND a.attname = v_col AND a.attnum > 0 AND NOT a.attisdropped;
        IF v_type IS NULL THEN
            RETURN 'NULL::text';
        END IF;
        -- A domain reads as its base, through every level of domain.
        WHILE (SELECT t.typbasetype FROM pg_type t WHERE t.oid = v_type) <> 0 LOOP
            v_type := (SELECT t.typbasetype FROM pg_type t WHERE t.oid = v_type);
        END LOOP;
        v_parts := v_parts || CASE
            WHEN v_type < 16384 THEN format('(pg_catalog.to_jsonb(%I.%I) #>> ''{}'')', p_alias, v_col)
            ELSE format('(CASE WHEN pg_catalog.num_nulls(%1$I.%2$I) = 0 THEN pg_catalog.format(''%%s'', %1$I.%2$I) END)',
                        p_alias, v_col)
        END;
    END LOOP;
    IF array_length(v_parts, 1) = 1 THEN
        RETURN v_parts[1];
    END IF;
    RETURN format('(CASE WHEN pg_catalog.num_nulls(%s) = 0 THEN %s END)',
                  array_to_string(v_parts, ', '), array_to_string(v_parts, ' || E''\x1F'' || '));
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_vchange_key_expr(OID, TEXT, TEXT[]) FROM PUBLIC;

CREATE OR REPLACE FUNCTION _pdb_vchange_stmt_insert_rows()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_graph_id INTEGER;
    v_schema   TEXT;
    v_table    TEXT;
    v_id_cols  TEXT[];
BEGIN
    PERFORM _pdb_trigger_forwarded('_pdb_vchange_stmt_insert_rows');
    v_graph_id := TG_ARGV[0]::INTEGER;
    v_schema := TG_ARGV[1];
    v_table := TG_ARGV[3];
    v_id_cols := _pdb_vchange_key_columns(v_graph_id, v_schema, v_table,
        string_to_array(TG_ARGV[2], ','));
    IF NOT _pdb_vchange_source(v_graph_id, v_schema, v_table, TG_RELID) THEN
        RETURN NULL;
    END IF;
    EXECUTE format('INSERT INTO pdb_mapped_change_log (graph_id, source_schema, source_table, source_pk, op)
                    SELECT $1, $2, $3, k, ''I'' FROM (SELECT %s AS k FROM new_rows n) x WHERE k IS NOT NULL',
                   _pdb_vchange_key_expr(TG_RELID, 'n', v_id_cols))
        USING v_graph_id, v_schema, v_table;
    -- A graph a restore brought back and nothing has verified yet keeps
    -- the change for the first refresh after the verify, and wakes no
    -- worker meanwhile.
    IF _pdb_mapped_verified(v_graph_id) THEN
        PERFORM _pdb_mapped_note_pending();
    END IF;
    RETURN NULL;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_vchange_stmt_insert_rows() FROM PUBLIC;

-- The trigger's function: it checks what transition tables the trigger
-- names, then hands the call to _pdb_vchange_stmt_insert_rows, which checks
-- that the table is a registered source.
CREATE OR REPLACE FUNCTION _pdb_vchange_stmt_insert() RETURNS trigger
AS 'MODULE_PATHNAME', 'pdb_definer_trigger' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION _pdb_vchange_stmt_insert() FROM PUBLIC;

CREATE OR REPLACE FUNCTION _pdb_vchange_stmt_delete_rows()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_graph_id INTEGER;
    v_schema   TEXT;
    v_table    TEXT;
    v_id_cols  TEXT[];
BEGIN
    PERFORM _pdb_trigger_forwarded('_pdb_vchange_stmt_delete_rows');
    v_graph_id := TG_ARGV[0]::INTEGER;
    v_schema := TG_ARGV[1];
    v_table := TG_ARGV[3];
    v_id_cols := _pdb_vchange_key_columns(v_graph_id, v_schema, v_table,
        string_to_array(TG_ARGV[2], ','));
    IF NOT _pdb_vchange_source(v_graph_id, v_schema, v_table, TG_RELID) THEN
        RETURN NULL;
    END IF;
    EXECUTE format('INSERT INTO pdb_mapped_change_log (graph_id, source_schema, source_table, source_pk, op)
                    SELECT $1, $2, $3, k, ''D'' FROM (SELECT %s AS k FROM old_rows o) x WHERE k IS NOT NULL',
                   _pdb_vchange_key_expr(TG_RELID, 'o', v_id_cols))
        USING v_graph_id, v_schema, v_table;
    -- A graph a restore brought back and nothing has verified yet keeps
    -- the change for the first refresh after the verify, and wakes no
    -- worker meanwhile.
    IF _pdb_mapped_verified(v_graph_id) THEN
        PERFORM _pdb_mapped_note_pending();
    END IF;
    RETURN NULL;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_vchange_stmt_delete_rows() FROM PUBLIC;

-- The trigger's function: it checks what transition tables the trigger
-- names, then hands the call to _pdb_vchange_stmt_delete_rows, which checks
-- that the table is a registered source.
CREATE OR REPLACE FUNCTION _pdb_vchange_stmt_delete() RETURNS trigger
AS 'MODULE_PATHNAME', 'pdb_definer_trigger' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION _pdb_vchange_stmt_delete() FROM PUBLIC;

-- enable_nestloop = off: the NOT EXISTS reads new_rows for every row of
-- old_rows, in a plan the session keeps from the first statement that fired
-- the trigger, sized by that statement; after a one-row UPDATE it nests for
-- every later one -- N^2 key comparisons on the user's source table.  With
-- nested loops off it is a hash anti-join (scripts/check-transition-table-ctes.sh).
-- The old key is logged as a delete when the update changed it; the new key
-- always as an update.
CREATE OR REPLACE FUNCTION _pdb_vchange_stmt_update_rows()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
SET enable_nestloop = off
AS $$
DECLARE
    v_graph_id INTEGER;
    v_schema   TEXT;
    v_table    TEXT;
    v_id_cols  TEXT[];
    v_old      TEXT;
    v_new      TEXT;
BEGIN
    PERFORM _pdb_trigger_forwarded('_pdb_vchange_stmt_update_rows');
    v_graph_id := TG_ARGV[0]::INTEGER;
    v_schema := TG_ARGV[1];
    v_table := TG_ARGV[3];
    v_id_cols := _pdb_vchange_key_columns(v_graph_id, v_schema, v_table,
        string_to_array(TG_ARGV[2], ','));
    v_old := _pdb_vchange_key_expr(TG_RELID, 'o', v_id_cols);
    v_new := _pdb_vchange_key_expr(TG_RELID, 'n', v_id_cols);
    IF NOT _pdb_vchange_source(v_graph_id, v_schema, v_table, TG_RELID) THEN
        RETURN NULL;
    END IF;
    EXECUTE format('WITH ok AS MATERIALIZED (SELECT %s AS k FROM old_rows o),
                         nk AS MATERIALIZED (SELECT %s AS k FROM new_rows n)
                    INSERT INTO pdb_mapped_change_log (graph_id, source_schema, source_table, source_pk, op)
                    SELECT $1, $2, $3, ok.k, ''D'' FROM ok
                     WHERE ok.k IS NOT NULL AND NOT EXISTS (SELECT 1 FROM nk WHERE nk.k = ok.k)
                    UNION ALL
                    SELECT $1, $2, $3, nk.k, ''U'' FROM nk WHERE nk.k IS NOT NULL',
                   v_old, v_new)
        USING v_graph_id, v_schema, v_table;
    -- A graph a restore brought back and nothing has verified yet keeps
    -- the change for the first refresh after the verify, and wakes no
    -- worker meanwhile.
    IF _pdb_mapped_verified(v_graph_id) THEN
        PERFORM _pdb_mapped_note_pending();
    END IF;
    RETURN NULL;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_vchange_stmt_update_rows() FROM PUBLIC;

-- The trigger's function: it checks what transition tables the trigger
-- names, then hands the call to _pdb_vchange_stmt_update_rows, which checks
-- that the table is a registered source.
CREATE OR REPLACE FUNCTION _pdb_vchange_stmt_update() RETURNS trigger
AS 'MODULE_PATHNAME', 'pdb_definer_trigger' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION _pdb_vchange_stmt_update() FROM PUBLIC;

-- ----------------------------------------------------------------------------
-- pdb_mapped_graph_install_triggers(graph_name)
--
-- For every node mapping in the graph, install the change-log trigger on
-- the source table, and on a join table, whose log holds from keys.
-- Idempotent — re-running drops and re-installs.
-- Views and foreign tables skip trigger installation (can't be triggered).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_mapped_graph_install_triggers(p_graph_name TEXT)
RETURNS INTEGER
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_mapping    RECORD;
    v_id_cols    TEXT;
    v_trg_name   TEXT;
    v_installed  INTEGER := 0;
    v_relkind    CHAR(1);
    v_rel        TEXT;
BEGIN
    PERFORM _pdb_mapped_owner_check(m.graph_id)
       FROM pdb_mapped_graph_mappings m WHERE m.graph_name = p_graph_name LIMIT 1;
    FOR v_mapping IN
        SELECT * FROM pdb_mapped_graph_mappings
        WHERE graph_name = p_graph_name AND (mapping_type = 'node' OR from_table IS NOT NULL)
    LOOP
        -- Check relkind — skip views/matviews/foreign tables
        -- By the mapping's OID: the table may have been renamed since.
        SELECT c.relkind, c.oid::regclass::text INTO v_relkind, v_rel
        FROM pg_class c WHERE c.oid = v_mapping.source_oid;

        IF v_relkind IS NULL OR v_relkind NOT IN ('r','p') THEN
            CONTINUE;  -- not a mutable table
        END IF;

        v_id_cols := array_to_string(
            COALESCE(v_mapping.id_columns, ARRAY[v_mapping.id_column]), ',');

        v_trg_name := '_pdb_vchange_' || v_mapping.graph_id || '_' ||
                       replace(v_mapping.source_schema, '"', '') || '_' ||
                       replace(v_mapping.source_table, '"', '');

        -- Drop both the older row-level trigger name and the
        -- statement-level ones, if either is installed (idempotent
        -- re-install).
        EXECUTE format('DROP TRIGGER IF EXISTS %I ON %s',
            v_trg_name, v_rel);
        EXECUTE format('DROP TRIGGER IF EXISTS %I ON %s',
            v_trg_name || '_ins', v_rel);
        EXECUTE format('DROP TRIGGER IF EXISTS %I ON %s',
            v_trg_name || '_upd', v_rel);
        EXECUTE format('DROP TRIGGER IF EXISTS %I ON %s',
            v_trg_name || '_del', v_rel);

        -- Statement-level triggers with REFERENCING transition tables.
        -- One bulk INSERT into the changelog per source statement, regardless
        -- of how many rows it changed, where a row-level trigger's overhead
        -- would scale with the size of the source statement.
        EXECUTE format(
            'CREATE TRIGGER %I '
            'AFTER INSERT ON %s '
            'REFERENCING NEW TABLE AS new_rows '
            'FOR EACH STATEMENT EXECUTE FUNCTION _pdb_vchange_stmt_insert(%L, %L, %L, %L)',
            v_trg_name || '_ins',
            v_rel,
            v_mapping.graph_id::text,
            v_mapping.source_schema,
            v_id_cols,
            v_mapping.source_table
        );

        EXECUTE format(
            'CREATE TRIGGER %I '
            'AFTER UPDATE ON %s '
            'REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows '
            'FOR EACH STATEMENT EXECUTE FUNCTION _pdb_vchange_stmt_update(%L, %L, %L, %L)',
            v_trg_name || '_upd',
            v_rel,
            v_mapping.graph_id::text,
            v_mapping.source_schema,
            v_id_cols,
            v_mapping.source_table
        );

        EXECUTE format(
            'CREATE TRIGGER %I '
            'AFTER DELETE ON %s '
            'REFERENCING OLD TABLE AS old_rows '
            'FOR EACH STATEMENT EXECUTE FUNCTION _pdb_vchange_stmt_delete(%L, %L, %L, %L)',
            v_trg_name || '_del',
            v_rel,
            v_mapping.graph_id::text,
            v_mapping.source_schema,
            v_id_cols,
            v_mapping.source_table
        );
        v_installed := v_installed + 1;
    END LOOP;

    -- Ensure a refresh_state row exists for this graph
    INSERT INTO pdb_mapped_refresh_state (graph_id, last_processed_seq)
    SELECT DISTINCT graph_id, 0
    FROM pdb_mapped_graph_mappings
    WHERE graph_name = p_graph_name
    ON CONFLICT (graph_id) DO NOTHING;

    RETURN v_installed;
END $$;

-- ----------------------------------------------------------------------------
-- pdb_mapped_graph_uninstall_triggers(graph_name) — reverse of above
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_mapped_graph_uninstall_triggers(p_graph_name TEXT)
RETURNS INTEGER
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_mapping   RECORD;
    v_trg_name  TEXT;
    v_removed   INTEGER := 0;
    v_rel       TEXT;
BEGIN
    PERFORM _pdb_mapped_owner_check(m.graph_id)
       FROM pdb_mapped_graph_mappings m WHERE m.graph_name = p_graph_name LIMIT 1;
    FOR v_mapping IN
        SELECT * FROM pdb_mapped_graph_mappings
        WHERE graph_name = p_graph_name AND (mapping_type = 'node' OR from_table IS NOT NULL)
    LOOP
        v_trg_name := '_pdb_vchange_' || v_mapping.graph_id || '_' ||
                       replace(v_mapping.source_schema, '"', '') || '_' ||
                       replace(v_mapping.source_table, '"', '');
        -- By the mapping's OID: the table may have been renamed since, and
        -- another may now hold its name.  A dropped one took its triggers.
        SELECT c.oid::regclass::text INTO v_rel FROM pg_class c WHERE c.oid = v_mapping.source_oid;
        CONTINUE WHEN v_rel IS NULL;
        BEGIN
            -- Drop both the older row-level and the statement-level triggers.
            EXECUTE format('DROP TRIGGER IF EXISTS %I ON %s',
                v_trg_name, v_rel);
            EXECUTE format('DROP TRIGGER IF EXISTS %I ON %s',
                v_trg_name || '_ins', v_rel);
            EXECUTE format('DROP TRIGGER IF EXISTS %I ON %s',
                v_trg_name || '_upd', v_rel);
            EXECUTE format('DROP TRIGGER IF EXISTS %I ON %s',
                v_trg_name || '_del', v_rel);
            v_removed := v_removed + 1;
        EXCEPTION
            WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
            WHEN others THEN
            -- Source table may have been dropped — ignore
        END;
    END LOOP;
    RETURN v_removed;
END $$;

-- ----------------------------------------------------------------------------
-- Keyed re-sync: the pieces pdb_mapped_graph_refresh_incremental (below)
-- uses to re-sync only the source rows the change log names.  For each
-- distinct (source_table, source_pk) that changed, it re-syncs the affected
-- nodes and relationships, so the cost is O(changed rows), not
-- O(registered rows).
-- ----------------------------------------------------------------------------
-- A change-log key as the node map's TEXT[]: a one-column key whole, since it
-- may hold anything, a composite one split at the unit separator.
CREATE OR REPLACE FUNCTION _pdb_mapped_key_array(p_expr TEXT, p_columns INT)
RETURNS TEXT
LANGUAGE sql IMMUTABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE WHEN p_columns = 1 THEN 'ARRAY[' || p_expr || ']::text[]'
                ELSE 'string_to_array(' || p_expr || ', chr(31))' END
$$;

-- The rows of a source p_rel whose key columns p_columns match one of the
-- keys bound as $1, as a subquery.  It joins the source on its own key
-- columns, typed, so the table's key index serves it; a composite key in $1
-- arrives joined by the unit separator.  p_rel is the name
-- _pdb_mapped_source_rel answered, so the caller calls
-- _pdb_mapped_source_held after the read.
CREATE OR REPLACE FUNCTION _pdb_mapped_keyed_source(
    p_rel     TEXT,
    p_columns TEXT[]
)
RETURNS TEXT
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_rel   REGCLASS := to_regclass(p_rel);
    v_cols  TEXT[] := ARRAY[]::TEXT[];
    v_on    TEXT[] := ARRAY[]::TEXT[];
    v_type  TEXT;
    i       INT;
BEGIN
    FOR i IN 1 .. array_length(p_columns, 1) LOOP
        -- The key is cast to the column's type with every domain taken off:
        -- a cast to a domain evaluates the domain's constraints, which the
        -- source's rows passed when they were written and the keys need not
        -- pass again.  The column compares with its base type as it is.
        WITH RECURSIVE base(typ, typmod) AS (
            SELECT a.atttypid, a.atttypmod
              FROM pg_attribute a
             WHERE a.attrelid = v_rel AND a.attname = p_columns[i] AND NOT a.attisdropped
            UNION ALL
            SELECT t.typbasetype, t.typtypmod
              FROM base b JOIN pg_type t ON t.oid = b.typ
             WHERE t.typtype = 'd'
        )
        SELECT format_type(b.typ, b.typmod) INTO v_type
          FROM base b JOIN pg_type t ON t.oid = b.typ
         WHERE t.typtype <> 'd';
        IF v_type IS NULL THEN
            RAISE EXCEPTION 'column % not found on %', p_columns[i], v_rel;
        END IF;
        v_cols := v_cols || format('(k.pk)[%s]::%s AS k%s', i, v_type, i);
        v_on := v_on || format('s0.%I = keys.k%s', p_columns[i], i);
    END LOOP;
    RETURN format(
        '(SELECT s0.* FROM %s s0 JOIN (SELECT %s FROM (SELECT %s AS pk FROM unnest($1) x) k) keys ON %s)',
        v_rel, array_to_string(v_cols, ', '), _pdb_mapped_key_array('x', array_length(p_columns, 1)),
        array_to_string(v_on, ' AND '));
END $$;

-- pdb_mapped_graph_sync_nodes for the rows p_keys names: upserted from the
-- source, or tombstoned with their relationships where the source row is gone.
CREATE OR REPLACE FUNCTION _pdb_mapped_sync_nodes_keyed(
    p_graph_name    TEXT,
    p_source_schema TEXT,
    p_source_table  TEXT,
    p_keys          TEXT[]
)
RETURNS BIGINT
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_mapping    RECORD;
    v_props_expr TEXT;
    v_pk_expr    TEXT;
    v_id_cols    TEXT[];
    v_src        TEXT;
    v_key_expr   TEXT;
    v_synced     BIGINT := 0;
    v_dead       BIGINT[];
    v_rel        TEXT;
BEGIN
    PERFORM pdb_tenant_refuse_tool('mapped graph sync');
    SET LOCAL plexaridb.mapped_sync_in_progress = 'on';

    SELECT * INTO v_mapping
    FROM pdb_mapped_graph_mappings
    WHERE graph_name = p_graph_name
      AND source_schema = p_source_schema
      AND source_table  = p_source_table
      AND mapping_type  = 'node';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'No node mapping for %.% in graph "%"',
            p_source_schema, p_source_table, p_graph_name;
    END IF;

    v_rel := _pdb_mapped_source_rel(v_mapping.graph_id, p_source_schema, p_source_table);
    v_id_cols := COALESCE(v_mapping.id_columns, ARRAY[v_mapping.id_column]);
    v_pk_expr := _pdb_composite_pk_expr(v_id_cols);
    v_src := _pdb_mapped_keyed_source(v_rel, v_id_cols);
    v_key_expr := _pdb_mapped_key_array('x', array_length(v_id_cols, 1));
    IF v_mapping.storage = 'topology' THEN
        v_props_expr := '''{}''::jsonb';  -- the values stay in the source
    ELSIF v_mapping.properties_columns IS NOT NULL THEN
        SELECT string_agg(format('%L, s.%I', col, col), ', ') INTO v_props_expr
        FROM unnest(v_mapping.properties_columns) AS col;
        v_props_expr := 'jsonb_build_object(' || COALESCE(v_props_expr, '') || ')';
    ELSE
        v_props_expr := format('to_jsonb(s.*) %s',
            (SELECT string_agg(format('- %L', col), ' ') FROM unnest(v_id_cols) AS col));
    END IF;
    IF v_mapping.storage IS DISTINCT FROM 'topology' THEN
        -- pgvector columns as lists, not their text (_pdb_mapped_vector_props)
        v_props_expr := '(' || v_props_expr || ')' || _pdb_mapped_vector_props(
            v_mapping.source_oid, 's',
            CASE WHEN v_mapping.properties_columns IS NOT NULL THEN v_mapping.properties_columns END,
            CASE WHEN v_mapping.properties_columns IS NULL THEN v_id_cols END);
    END IF;

    EXECUTE format(
        'WITH src_prep AS MATERIALIZED ( '
        '    SELECT %s AS pk, %s AS props FROM %s s '
        '), '
        'allocated AS MATERIALIZED ( '
        '    SELECT sp.pk, sp.props, '
        '           COALESCE(m.node_id, pdb_next_node_id()) AS nid '
        '    FROM src_prep sp '
        '    LEFT JOIN pdb_mapped_node_map m '
        '        ON m.graph_id = %s '
        '       AND m.source_schema = %L '
        '       AND m.source_table  = %L '
        '       AND m.source_pk     = sp.pk '
        '), '
        'node_update AS ( '
        '    UPDATE pdb_nodes n SET '
        '        node_type   = %L, '
        '        properties  = a.props, '
        '        node_labels = ARRAY[%L], '
        '        updated_at  = NOW() '
        '    FROM allocated a WHERE n.node_id = a.nid '
        '), '
        'node_insert AS ( '
        '    INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id, node_labels) '
        '    SELECT a.nid, %L, a.props, %s, ARRAY[%L] FROM allocated a '
        '    WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = a.nid) '
        ') '
        'INSERT INTO pdb_mapped_node_map '
        '    (graph_id, source_schema, source_table, source_pk, node_id, deleted_at) '
        'SELECT %s, %L, %L, a.pk, a.nid, NULL FROM allocated a '
        'ON CONFLICT (graph_id, source_schema, source_table, source_pk) '
        'DO UPDATE SET deleted_at = NULL',
        replace(v_pk_expr, 'src.', 's.'), v_props_expr, v_src,
        v_mapping.graph_id, p_source_schema, p_source_table,
        v_mapping.label_expr, v_mapping.label_expr,
        v_mapping.label_expr, v_mapping.graph_id, v_mapping.label_expr,
        v_mapping.graph_id, p_source_schema, p_source_table
    ) USING p_keys;
    GET DIAGNOSTICS v_synced = ROW_COUNT;

    -- A key with no source row: its node goes, its relationships first (see
    -- pdb_mapped_graph_sync_nodes for why every type).
    EXECUTE format(
        'WITH live AS MATERIALIZED (SELECT %s AS pk FROM %s src), '
        'gone AS ( '
        '    UPDATE pdb_mapped_node_map m SET deleted_at = NOW() '
        '    FROM (SELECT %s AS pk FROM unnest($1) x) k '
        '    WHERE m.graph_id = %s AND m.source_schema = %L AND m.source_table = %L '
        '      AND m.source_pk = k.pk AND m.deleted_at IS NULL '
        '      AND NOT EXISTS (SELECT 1 FROM live l WHERE l.pk = m.source_pk) '
        '    RETURNING m.node_id '
        ') SELECT array_agg(node_id) FROM gone',
        v_pk_expr, v_src, v_key_expr,
        v_mapping.graph_id, p_source_schema, p_source_table
    ) INTO v_dead USING p_keys;
    PERFORM _pdb_mapped_source_held(v_mapping.graph_id, p_source_schema, p_source_table, v_rel);
    IF v_dead IS NOT NULL THEN
        -- pdb-edge-delete-ok: endpoint-forced node cascade, as in
        -- pdb_mapped_graph_sync_nodes.
        DELETE FROM pdb_edges_topology e
         WHERE e.from_node IN (SELECT unnest(v_dead))
            OR e.to_node IN (SELECT unnest(v_dead));
        DELETE FROM pdb_nodes
         WHERE graph_id = v_mapping.graph_id
           AND node_id IN (SELECT unnest(v_dead));
    END IF;

    IF v_mapping.graph_id <> 1 THEN
        EXECUTE format(
            'INSERT INTO pdb_node_graphs (node_id, graph_id) '
            'SELECT m.node_id, %s FROM pdb_mapped_node_map m '
            'JOIN (SELECT %s AS pk FROM unnest($1) x) k ON m.source_pk = k.pk '
            'WHERE m.graph_id = %s AND m.source_schema = %L AND m.source_table = %L '
            '  AND m.deleted_at IS NULL '
            'ON CONFLICT (node_id, graph_id) DO NOTHING',
            v_mapping.graph_id, v_key_expr, v_mapping.graph_id,
            p_source_schema, p_source_table
        ) USING p_keys;
    END IF;
    RETURN v_synced;
END $$;

-- pdb_mapped_graph_sync_edges for the source rows p_keys names: their
-- relationships of this type go, and the ones the rows hold now come back.
-- Others keep their ids, and the store is left to overlay what changed.
CREATE OR REPLACE FUNCTION _pdb_mapped_sync_edges_keyed(
    p_graph_name TEXT,
    p_src_schema TEXT,
    p_src_table  TEXT,
    p_fk_columns TEXT[],
    p_tgt_schema TEXT,
    p_tgt_table  TEXT,
    p_edge_type  TEXT,
    p_keys       TEXT[]
)
RETURNS BIGINT
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_graph_id    INTEGER;
    v_mapping     RECORD;
    v_id_cols     TEXT[];
    v_pk_expr     TEXT;
    v_fk_expr     TEXT;
    v_not_null    TEXT;
    v_nodes       BIGINT[];
    v_type_id     SMALLINT;
    v_synced      BIGINT := 0;
    v_rel         TEXT;
BEGIN
    PERFORM pdb_tenant_refuse_tool('mapped graph sync');
    SET LOCAL plexaridb.mapped_sync_in_progress = 'on';

    SELECT * INTO v_mapping
    FROM pdb_mapped_graph_mappings
    WHERE graph_name = p_graph_name AND source_schema = p_src_schema
      AND source_table = p_src_table AND mapping_type = 'node';
    v_graph_id := v_mapping.graph_id;
    v_rel := _pdb_mapped_source_rel(v_graph_id, p_src_schema, p_src_table);
    v_id_cols := COALESCE(v_mapping.id_columns, ARRAY[v_mapping.id_column]);
    v_pk_expr := _pdb_composite_pk_expr(v_id_cols);
    v_fk_expr := _pdb_composite_pk_expr(p_fk_columns);
    SELECT string_agg(format('src.%I IS NOT NULL', col), ' AND ') INTO v_not_null
    FROM unnest(p_fk_columns) AS col;
    v_type_id := pdb_edge_type_id(p_edge_type);

    EXECUTE format(
        'SELECT array_agg(m.node_id) FROM pdb_mapped_node_map m '
        'JOIN (SELECT %s AS pk FROM unnest($1) x) k ON m.source_pk = k.pk '
        'WHERE m.graph_id = %s AND m.source_schema = %L AND m.source_table = %L',
        _pdb_mapped_key_array('x', array_length(v_id_cols, 1)),
        v_graph_id, p_src_schema, p_src_table
    ) INTO v_nodes USING p_keys;

    -- (graph_id, edge_type) is the scope the write guard tests: see
    -- pdb_mapped_graph_sync_edges.
    IF v_nodes IS NOT NULL THEN
        DELETE FROM pdb_edges_topology
         WHERE graph_id = v_graph_id
           AND edge_type_id = v_type_id
           AND from_node IN (SELECT unnest(v_nodes));
    END IF;

    EXECUTE format(
        'INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id, graph_id) '
        'SELECT pdb_next_edge_id(), sm.node_id, tm.node_id, %s, %s '
        'FROM %s src '
        'JOIN pdb_mapped_node_map sm '
        '  ON sm.graph_id = %s AND sm.source_schema = %L AND sm.source_table = %L '
        ' AND sm.source_pk = %s AND sm.deleted_at IS NULL '
        'JOIN pdb_mapped_node_map tm '
        '  ON tm.graph_id = %s AND tm.source_schema = %L AND tm.source_table = %L '
        ' AND tm.source_pk = %s AND tm.deleted_at IS NULL '
        'WHERE %s',
        v_type_id, v_graph_id,
        _pdb_mapped_keyed_source(v_rel, v_id_cols),
        v_graph_id, p_src_schema, p_src_table, v_pk_expr,
        v_graph_id, p_tgt_schema, p_tgt_table, v_fk_expr,
        v_not_null
    ) USING p_keys;
    GET DIAGNOSTICS v_synced = ROW_COUNT;
    PERFORM _pdb_mapped_source_held(v_graph_id, p_src_schema, p_src_table, v_rel);
    RETURN v_synced;
END $$;

-- A join table's relationships: the whole table, or those leaving the nodes
-- p_keys names, which go and come back from the rows holding those from keys.
-- That needs no row's identity: such an edge has no readable column, so parallel
-- edges are interchangeable and a from key rebuilds all of them.
CREATE OR REPLACE FUNCTION _pdb_mapped_sync_join(p_mapping_id INTEGER, p_keys TEXT[] DEFAULT NULL)
RETURNS BIGINT
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_m        pdb_mapped_graph_mappings%ROWTYPE;
    v_type_id  SMALLINT;
    v_nodes    BIGINT[];
    v_not_null TEXT;
    v_src      TEXT;
    v_rel      TEXT;
    v_synced   BIGINT;
BEGIN
    PERFORM pdb_tenant_refuse_tool('mapped graph sync');
    SET LOCAL plexaridb.mapped_sync_in_progress = 'on';

    SELECT * INTO STRICT v_m FROM pdb_mapped_graph_mappings m WHERE m.mapping_id = p_mapping_id;
    v_rel := _pdb_mapped_source_rel(v_m.graph_id, v_m.source_schema, v_m.source_table);
    v_type_id := pdb_edge_type_id(v_m.edge_type);
    SELECT string_agg(format('src.%I IS NOT NULL', col), ' AND ') INTO v_not_null
    FROM unnest(v_m.id_columns || v_m.fk_columns) AS col;

    -- (graph_id, edge_type) is the scope the write guard tests: see
    -- pdb_mapped_graph_sync_edges.
    IF p_keys IS NULL THEN
        PERFORM _pdb_mapped_build_if_behind();
        DELETE FROM pdb_edges_topology
         WHERE graph_id = v_m.graph_id AND edge_type_id = v_type_id;
        PERFORM set_config('plexaridb.bulk_edge_insert', 'on', true);
        v_src := v_rel;
    ELSE
        EXECUTE format(
            'SELECT array_agg(m.node_id) FROM pdb_mapped_node_map m '
            'JOIN (SELECT %s AS pk FROM unnest($1) x) k ON m.source_pk = k.pk '
            'WHERE m.graph_id = %s AND m.source_schema = %L AND m.source_table = %L',
            _pdb_mapped_key_array('x', cardinality(v_m.id_columns)),
            v_m.graph_id, v_m.from_schema, v_m.from_table
        ) INTO v_nodes USING p_keys;
        IF v_nodes IS NOT NULL THEN
            DELETE FROM pdb_edges_topology
             WHERE graph_id = v_m.graph_id AND edge_type_id = v_type_id
               AND from_node IN (SELECT unnest(v_nodes));
        END IF;
        v_src := _pdb_mapped_keyed_source(v_rel, v_m.id_columns);
    END IF;

    EXECUTE format(
        'INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id, graph_id) '
        'SELECT pdb_next_edge_id(), fm.node_id, tm.node_id, %s, %s '
        'FROM %s src '
        'JOIN pdb_mapped_node_map fm '
        '  ON fm.graph_id = %s AND fm.source_schema = %L AND fm.source_table = %L '
        ' AND fm.source_pk = %s AND fm.deleted_at IS NULL '
        'JOIN pdb_mapped_node_map tm '
        '  ON tm.graph_id = %s AND tm.source_schema = %L AND tm.source_table = %L '
        ' AND tm.source_pk = %s AND tm.deleted_at IS NULL '
        'WHERE %s',
        v_type_id, v_m.graph_id, v_src,
        v_m.graph_id, v_m.from_schema, v_m.from_table, _pdb_composite_pk_expr(v_m.id_columns),
        v_m.graph_id, v_m.target_schema, v_m.target_table, _pdb_composite_pk_expr(v_m.fk_columns),
        v_not_null
    ) USING p_keys;
    GET DIAGNOSTICS v_synced = ROW_COUNT;
    PERFORM _pdb_mapped_source_held(v_m.graph_id, v_m.source_schema, v_m.source_table, v_rel);

    IF p_keys IS NULL THEN
        -- As pdb_mapped_graph_sync_edges: a bulk pass and its scope rows by
        -- hand for a named graph.  No build here: a build in this transaction
        -- would not see the rows just staged, so the caller runs one once it
        -- has committed.
        INSERT INTO pdb_edge_scope (edge_id, graph_id)
        SELECT edge_id, v_m.graph_id
        FROM pdb_edges_topology
        WHERE graph_id = v_m.graph_id AND v_m.graph_id <> 1 AND edge_type_id = v_type_id
        ON CONFLICT (edge_id, graph_id) DO NOTHING;
        PERFORM set_config('plexaridb.bulk_edge_insert', 'off', true);
        PERFORM _pdb_mapped_as_caller('analyze_edges');
    END IF;
    RETURN v_synced;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_sync_join(INTEGER, TEXT[]) FROM PUBLIC;

-- The relationship mappings of a graph over a batch of changed source keys,
-- [{s, t, keys}]: for each, the changed rows of its source, and the rows of its
-- source that name a changed row of its target.  With p_whole, every
-- relationship of a mapping the batch touches.  Answers each source table's
-- relationship count, {"schema.table": n}.
CREATE OR REPLACE FUNCTION _pdb_mapped_sync_edges_of(
    p_graph_name TEXT,
    p_batch      JSONB,
    p_whole      BOOLEAN
)
RETURNS JSONB
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_em        RECORD;
    v_map       RECORD;
    v_keys      TEXT[];
    v_more      TEXT[];
    v_edges     BIGINT;
    v_name      TEXT;
    v_join      BOOLEAN;
    v_key_cols  TEXT[];
    v_rel       TEXT;
    v_out       JSONB := '{}'::jsonb;
BEGIN
    FOR v_em IN
        SELECT * FROM pdb_mapped_graph_mappings m
        WHERE m.graph_name = p_graph_name AND m.mapping_type = 'edge'
    LOOP
        -- A join table's changes are from keys already, and so are its from
        -- table's.
        v_join := v_em.from_table IS NOT NULL;
        v_keys := ARRAY(
            SELECT jsonb_array_elements_text(e->'keys')
            FROM jsonb_array_elements(p_batch) e
            WHERE (e->>'s' = v_em.source_schema AND e->>'t' = v_em.source_table)
               OR (v_join AND e->>'s' = v_em.from_schema AND e->>'t' = v_em.from_table));
        v_more := ARRAY(
            SELECT jsonb_array_elements_text(e->'keys')
            FROM jsonb_array_elements(p_batch) e
            WHERE e->>'s' = v_em.target_schema AND e->>'t' = v_em.target_table);
        CONTINUE WHEN cardinality(v_keys) = 0 AND cardinality(v_more) = 0;

        IF p_whole THEN
            IF v_join THEN
                v_edges := _pdb_mapped_sync_join(v_em.mapping_id);
            ELSE
                v_edges := _pdb_mapped_sync_edges_body(
                    p_graph_name, v_em.source_schema, v_em.source_table,
                    COALESCE(v_em.fk_columns, ARRAY[v_em.fk_column]),
                    v_em.target_schema, v_em.target_table, v_em.edge_type);
            END IF;
        ELSE
            IF cardinality(v_more) > 0 THEN
                IF v_join THEN
                    v_key_cols := v_em.id_columns;
                ELSE
                    SELECT * INTO v_map FROM pdb_mapped_graph_mappings m
                    WHERE m.graph_name = p_graph_name AND m.mapping_type = 'node'
                      AND m.source_schema = v_em.source_schema
                      AND m.source_table = v_em.source_table;
                    v_key_cols := COALESCE(v_map.id_columns, ARRAY[v_map.id_column]);
                END IF;
                -- A row whose from key has a null names no node and has no
                -- edge to redo.
                v_rel := _pdb_mapped_source_rel(v_em.graph_id, v_em.source_schema,
                                                  v_em.source_table);
                EXECUTE format(
                    'SELECT array_agg(array_to_string(%s, chr(31))) FROM %s src WHERE %s',
                    _pdb_composite_pk_expr(v_key_cols),
                    _pdb_mapped_keyed_source(v_rel,
                        COALESCE(v_em.fk_columns, ARRAY[v_em.fk_column])),
                    (SELECT string_agg(format('src.%I IS NOT NULL', c), ' AND ')
                       FROM unnest(v_key_cols) AS c)
                ) INTO v_more USING v_more;
                PERFORM _pdb_mapped_source_held(v_em.graph_id, v_em.source_schema,
                                                  v_em.source_table, v_rel);
                v_keys := v_keys || COALESCE(v_more, ARRAY[]::TEXT[]);
            END IF;
            CONTINUE WHEN cardinality(v_keys) = 0;
            IF v_join THEN
                v_edges := _pdb_mapped_sync_join(v_em.mapping_id,
                    ARRAY(SELECT DISTINCT k FROM unnest(v_keys) k));
            ELSE
                v_edges := _pdb_mapped_sync_edges_keyed(
                    p_graph_name, v_em.source_schema, v_em.source_table,
                    COALESCE(v_em.fk_columns, ARRAY[v_em.fk_column]),
                    v_em.target_schema, v_em.target_table, v_em.edge_type,
                    ARRAY(SELECT DISTINCT k FROM unnest(v_keys) k));
            END IF;
        END IF;
        v_name := v_em.source_schema || '.' || v_em.source_table;
        v_out := jsonb_set(v_out, ARRAY[v_name],
            to_jsonb(COALESCE((v_out->>v_name)::BIGINT, 0) + COALESCE(v_edges, 0)));
    END LOOP;

    RETURN v_out;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_sync_edges_of(TEXT, JSONB, BOOLEAN) FROM PUBLIC;

-- A topology graph's node after a Cypher write inserted or deleted its source
-- row, in the writer's transaction: the node and its relationships synced as
-- the next refresh would sync them, for this one key.  p_pk is the key as the
-- node map holds it, and p_schema.p_table the name the source was registered
-- under; p_source_oid is the table the writer wrote, which must be the
-- mapping's.  Answers the node's id, or NULL when the row is gone.
CREATE OR REPLACE FUNCTION _pdb_mapped_follow_node(
    p_graph_id   INTEGER,
    p_source_oid OID,
    p_schema     TEXT,
    p_table      TEXT,
    p_pk         TEXT[]
)
RETURNS BIGINT
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_graph TEXT;
    v_key   TEXT;
    v_node  BIGINT;
BEGIN
    PERFORM pdb_tenant_refuse_tool('mapped graph sync');
    SELECT m.graph_name INTO v_graph
    FROM pdb_mapped_graph_mappings m
    WHERE m.graph_id = p_graph_id AND m.mapping_type = 'node'
      AND m.source_schema = p_schema AND m.source_table = p_table
      AND m.source_oid = p_source_oid;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'No node mapping for %.% in graph %', p_schema, p_table, p_graph_id;
    END IF;
    -- Runs only inside the owner switch, for this graph: the access method
    -- starts it there after a write it has checked.
    PERFORM _pdb_mapped_owner_guard(v_graph);

    -- The change log's form of the key: one column whole, several joined.
    v_key := CASE WHEN cardinality(p_pk) = 1 THEN p_pk[1] ELSE array_to_string(p_pk, chr(31)) END;
    PERFORM _pdb_mapped_sync_nodes_keyed(v_graph, p_schema, p_table, ARRAY[v_key]);
    PERFORM _pdb_mapped_sync_edges_of(v_graph,
        jsonb_build_array(jsonb_build_object('s', p_schema, 't', p_table,
                                             'keys', jsonb_build_array(v_key))),
        false);

    SELECT m.node_id INTO v_node
    FROM pdb_mapped_node_map m
    WHERE m.graph_id = p_graph_id AND m.source_schema = p_schema
      AND m.source_table = p_table AND m.source_pk = p_pk AND m.deleted_at IS NULL;
    RETURN v_node;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_follow_node(INTEGER, OID, TEXT, TEXT, TEXT[]) FROM PUBLIC;

-- ----------------------------------------------------------------------------
-- pdb_mapped_graph_refresh_incremental(graph_name)
--
-- Applies the changes this statement's snapshot sees and no earlier refresh
-- applied, row by row.  Past c_keyed_max changed rows of a table a whole-table
-- sync is the cheaper plan, and it takes that.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_mapped_graph_refresh_incremental(p_graph_name TEXT)
RETURNS TABLE(
    source_table       TEXT,
    changes_processed  BIGINT,
    nodes_affected     BIGINT,
    edges_affected     BIGINT
)
LANGUAGE sql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT r.source_table, r.changes_processed, r.nodes_affected, r.edges_affected
      FROM pg_catalog.jsonb_to_recordset(
               _pdb_mapped_as_owner(p_graph_name, 'refresh_incremental', NULL)::jsonb)
           AS r(source_table TEXT, changes_processed BIGINT, nodes_affected BIGINT,
                edges_affected BIGINT)
$$;

-- Runs only inside the owner switch, for its own graph (_pdb_mapped_owner_guard).
CREATE OR REPLACE FUNCTION _pdb_mapped_graph_refresh_incremental_body(p_graph_name TEXT)
RETURNS TABLE(
    source_table       TEXT,
    changes_processed  BIGINT,
    nodes_affected     BIGINT,
    edges_affected     BIGINT
)
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    c_keyed_max CONSTANT BIGINT := 100000;
    v_graph_id  INTEGER;
    v_batch     JSONB;
    v_t         JSONB;
    v_keys      TEXT[];
    v_nodes     BIGINT;
    v_whole     BOOLEAN;
    v_report    JSONB;
    v_name      TEXT;
    v_edges_of  JSONB;
BEGIN
    PERFORM _pdb_mapped_owner_guard(p_graph_name);
    SELECT DISTINCT m.graph_id INTO v_graph_id
    FROM pdb_mapped_graph_mappings m
    WHERE m.graph_name = p_graph_name
    LIMIT 1;

    IF v_graph_id IS NULL THEN
        RAISE EXCEPTION 'Mapped graph "%" does not exist', p_graph_name;
    END IF;

    -- One refresh of a graph at a time, by its state row: the second waits,
    -- then takes what is left, under a new statement.
    INSERT INTO pdb_mapped_refresh_state (graph_id, last_processed_seq)
    VALUES (v_graph_id, 0) ON CONFLICT (graph_id) DO NOTHING;
    PERFORM 1 FROM pdb_mapped_refresh_state rs
     WHERE rs.graph_id = v_graph_id FOR UPDATE;

    WITH taken AS (
        UPDATE pdb_mapped_change_log l SET applied_at = NOW()
         WHERE l.graph_id = v_graph_id AND l.applied_at IS NULL
        RETURNING l.source_schema, l.source_table, l.source_pk, l.log_seq
    ), grouped AS (
        SELECT t.source_schema AS s, t.source_table AS t, count(*) AS n,
               count(DISTINCT t.source_pk) AS nk,
               array_agg(DISTINCT t.source_pk) AS keys
        FROM taken t GROUP BY t.source_schema, t.source_table
    )
    SELECT COALESCE(jsonb_agg(g ORDER BY g.s, g.t), '[]'::jsonb) INTO v_batch FROM grouped g;

    IF jsonb_array_length(v_batch) = 0 THEN
        RETURN;
    END IF;

    v_whole := EXISTS (SELECT 1 FROM jsonb_array_elements(v_batch) e
                       WHERE (e->>'nk')::BIGINT > c_keyed_max);

    -- The nodes first: a relationship needs both ends.
    v_report := '{}'::jsonb;
    FOR v_t IN SELECT * FROM jsonb_array_elements(v_batch) LOOP
        v_keys := ARRAY(SELECT jsonb_array_elements_text(v_t->'keys'));
        IF NOT EXISTS (SELECT 1 FROM pdb_mapped_graph_mappings m
                        WHERE m.graph_name = p_graph_name AND m.mapping_type = 'node'
                          AND m.source_schema = v_t->>'s' AND m.source_table = v_t->>'t') THEN
            v_nodes := 0;       -- a join table: its rows are relationships
        ELSIF v_whole THEN
            v_nodes := _pdb_mapped_sync_nodes_body(p_graph_name, v_t->>'s', v_t->>'t');
        ELSE
            v_nodes := _pdb_mapped_sync_nodes_keyed(p_graph_name, v_t->>'s', v_t->>'t', v_keys);
        END IF;
        v_report := v_report || jsonb_build_object(
            (v_t->>'s') || '.' || (v_t->>'t'), jsonb_build_object('nodes', v_nodes, 'edges', 0));
    END LOOP;

    -- Each relationship mapping on a changed table.
    v_edges_of := _pdb_mapped_sync_edges_of(p_graph_name, v_batch, v_whole);
    FOR v_name IN SELECT jsonb_object_keys(v_edges_of) LOOP
        IF v_report ? v_name THEN
            v_report := jsonb_set(v_report, ARRAY[v_name, 'edges'],
                to_jsonb((v_report #>> ARRAY[v_name, 'edges'])::BIGINT
                         + (v_edges_of->>v_name)::BIGINT));
        END IF;
    END LOOP;

    IF v_whole THEN
        PERFORM _pdb_mapped_as_caller('build');
    END IF;

    UPDATE pdb_mapped_refresh_state rs
       SET last_processed_seq = (SELECT COALESCE(MAX(l.log_seq), 0)
                                 FROM pdb_mapped_change_log l
                                 WHERE l.graph_id = v_graph_id AND l.applied_at IS NOT NULL),
           last_refreshed_at = NOW(),
           failures = 0,
           retry_after = NULL
     WHERE rs.graph_id = v_graph_id;

    FOR v_t IN SELECT * FROM jsonb_array_elements(v_batch) LOOP
        v_name := (v_t->>'s') || '.' || (v_t->>'t');
        source_table := v_name;
        changes_processed := (v_t->>'n')::BIGINT;
        nodes_affected := (v_report #>> ARRAY[v_name, 'nodes'])::BIGINT;
        edges_affected := (v_report #>> ARRAY[v_name, 'edges'])::BIGINT;
        RETURN NEXT;
    END LOOP;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_graph_refresh_incremental_body(TEXT) FROM PUBLIC;

-- ----------------------------------------------------------------------------
-- pdb_mapped_refresh_pending() -- refreshes every graph the caller owns (has
-- the owner's privileges of) with changes not yet applied, each as its owner,
-- for a scheduler.  Another role's graphs are left, counted in a notice.  A
-- graph whose refresh fails (a dropped source) is warned of and left pending;
-- the others go on.  The janitor refreshes every graph in C
-- (pdb_mapped_refresh_isolated).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_mapped_refresh_pending()
RETURNS INTEGER
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_name   TEXT;
    v_id     INTEGER;
    v_done   INTEGER := 0;
    v_other  INTEGER := 0;
BEGIN
    FOR v_name, v_id IN
        SELECT DISTINCT m.graph_name, m.graph_id
        FROM pdb_mapped_graph_mappings m
        WHERE EXISTS (SELECT 1 FROM pdb_mapped_change_log l
                      WHERE l.graph_id = m.graph_id AND l.applied_at IS NULL)
        ORDER BY m.graph_name
    LOOP
        IF NOT _pdb_mapped_owns(v_id)
           AND NOT COALESCE((SELECT r.rolsuper FROM pg_roles r WHERE r.rolname = current_user), false) THEN
            v_other := v_other + 1;
            CONTINUE;
        END IF;
        BEGIN
            PERFORM 1 FROM pdb_mapped_graph_refresh_incremental(v_name);
            v_done := v_done + 1;
        EXCEPTION
            WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
            WHEN others THEN
                RAISE WARNING 'mapped graph "%" was not refreshed: %', v_name, SQLERRM;
        END;
    END LOOP;
    IF v_other > 0 THEN
        RAISE NOTICE '% mapped graph(s) with pending changes belong to another role', v_other;
    END IF;
    RETURN v_done;
END $$;

-- ----------------------------------------------------------------------------
-- pdb_mapped_change_log_prune(keep_days) — housekeeping
--
-- Drop log entries older than N days that a refresh has applied.  Call from a
-- daily job to prevent unbounded log growth.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_mapped_change_log_prune(p_keep_days INTEGER DEFAULT 7)
RETURNS BIGINT
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_deleted  BIGINT;
BEGIN
    -- A row no refresh has applied stays, however old.
    WITH d AS (
        DELETE FROM pdb_mapped_change_log
        WHERE applied_at IS NOT NULL
          AND changed_at < NOW() - (p_keep_days || ' days')::interval
        RETURNING 1
    )
    SELECT count(*) INTO v_deleted FROM d;

    RETURN v_deleted;
END $$;

-- ----------------------------------------------------------------------------
-- Wire up auto-register to call install_triggers at the end.
-- pdb_mapped_graph_auto_register_incremental() is the recommended one-shot
-- call that registers AND installs triggers, so
-- pdb_mapped_graph_auto_register itself stays free of change-log work.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_mapped_graph_auto_register_incremental(
    p_graph_name TEXT,
    p_schemas    TEXT[] DEFAULT ARRAY['public']
)
RETURNS TABLE(
    total_tables      INTEGER,
    total_fks         INTEGER,
    total_nodes       BIGINT,
    total_edges       BIGINT,
    triggers_installed INTEGER,
    skipped_tables    TEXT[]
)
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_base RECORD;
    v_trg  INTEGER;
BEGIN
    SELECT * INTO v_base
    FROM pdb_mapped_graph_auto_register(p_graph_name, p_schemas);

    v_trg := pdb_mapped_graph_install_triggers(p_graph_name);

    total_tables := v_base.total_tables;
    total_fks    := v_base.total_fks;
    total_nodes  := v_base.total_nodes;
    total_edges  := v_base.total_edges;
    triggers_installed := v_trg;
    skipped_tables := v_base.skipped_tables;
    RETURN NEXT;
END $$;

COMMENT ON FUNCTION pdb_mapped_change_log_prune(INTEGER) IS
'Deletes change-log entries a refresh has applied that are older than
p_keep_days days, and returns how many it deleted.  An entry no refresh has
applied stays however old.  Run it from a daily job so the log stays small.';

COMMENT ON FUNCTION pdb_mapped_graph_auto_register_incremental(TEXT, TEXT[]) IS
'Registers every table and foreign key in p_schemas as pdb_mapped_graph_auto_register
does, skipping the same tables, then installs the change-log triggers, so
pdb_mapped_graph_refresh_incremental(graph) applies later changes.';

COMMENT ON FUNCTION pdb_mapped_graph_refresh_incremental(TEXT) IS
'Incremental refresh: applies the changes this snapshot sees that no earlier
refresh applied, row by row.  Past 100,000 changed rows of one table it syncs
whole tables, the cheaper plan.
Requires pdb_mapped_graph_install_triggers(graph) to have been called.
Staleness: as of the last call, or about a janitor interval after a commit with
plexaridb.mapped_auto_refresh on.
For full re-sync, use pdb_mapped_graph_refresh(graph) instead.';
