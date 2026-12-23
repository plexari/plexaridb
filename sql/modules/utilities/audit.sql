-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0
--
-- audit.sql -- The audit log: the partitioned pdb_audit_log table the enterprise extension
-- builds on, its trigger, and the functions that write, query and purge it.

-- Change Audit Trail / Change Feed

-- Track graph mutations with source attribution
-- ============================================================================

-- pdb_audit_log is RANGE partitioned by changed_at (one partition per month).
-- Partitioning lets retention drop a whole month's rows by dropping that
-- month's partition -- a catalog operation -- instead of a DELETE that
-- leaves dead tuples for autovacuum.  The enterprise audit_retention
-- module (enterprise/sql/360_audit_retention.sql) uses that path.
--
-- The partition key (changed_at) MUST be part of the primary key, so the key
-- is (id, changed_at) rather than id alone.  id stays globally unique because
-- every id comes from one sequence; idx_pdb_audit_log_id gives the
-- tamper-evident chain (enterprise audit_integrity) an index on id alone for
-- its prev_id -> id self-join.
--
-- Ids are drawn by pdb_audit_next_id(), which gives the inserting transaction
-- its transaction id first and only then takes the next value of
-- pdb_audit_log_id_seq.  So a transaction that holds an audit id always has a
-- transaction id older than any transaction that started after the id was
-- drawn.  A reader that ships the log in id order (the enterprise SIEM export)
-- relies on that to know when every id below some value has committed or
-- rolled back: it waits for the transactions older than the one that read the
-- sequence.  The order holds for every row that takes the column default,
-- however it arrives: through pdb_audit_log or straight into a partition, by
-- INSERT or COPY, and with session_replication_role = replica, where triggers
-- do not fire.  A row that supplies its own id bypasses it.
--
--
-- The log is the user's, not the extension's.  pdb_audit_log_create() makes
-- the sequence, the table, its indexes and its partitions when it is called,
-- so they are ordinary objects of the database: pg_dump writes them whole,
-- partitions made later included, and a restore creates the table, loads
-- its rows and only then creates the triggers on it.  The enterprise
-- extension's hash chain depends on that order: a trigger present before
-- the rows load would link every restored row into a new chain.  Tables
-- the install script created would belong to the extension instead, and
-- pg_dump would write neither them nor their rows.

CREATE OR REPLACE FUNCTION pdb_audit_next_id()
RETURNS BIGINT
LANGUAGE plpgsql
VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM pg_current_xact_id();
    RETURN nextval('pdb_audit_log_id_seq'::regclass);
END $$;

COMMENT ON FUNCTION pdb_audit_next_id() IS
'The default of pdb_audit_log.id: gives the transaction its transaction id,
then draws the next audit id, so an audit id is never held by a transaction
younger than the read of the sequence that passed it.';

-- ----------------------------------------------------------------------------
-- Partition management.
--
-- pdb_audit_log_ensure_partition(month) creates the monthly partition covering
-- a given timestamp if it does not already exist, named pdb_audit_log_pYYYYMM.
-- A DEFAULT partition catches rows outside any explicit month so inserts never
-- fail for a missing partition (e.g. a backdated changed_at); operators who
-- want every row in a month partition can pre-create them.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_audit_log_ensure_partition(p_when TIMESTAMPTZ DEFAULT now())
RETURNS TEXT
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_start TIMESTAMPTZ := date_trunc('month', p_when);
    v_end   TIMESTAMPTZ := date_trunc('month', p_when) + INTERVAL '1 month';
    v_name  TEXT := 'pdb_audit_log_p' || to_char(v_start, 'YYYYMM');
BEGIN
    IF to_regclass(v_name) IS NULL THEN
        EXECUTE format(
            'CREATE TABLE %I PARTITION OF pdb_audit_log FOR VALUES FROM (%L) TO (%L)',
            v_name, v_start, v_end);
    END IF;
    RETURN v_name;
END $$;

-- ----------------------------------------------------------------------------
-- pdb_audit_log_create(): create the audit log where it does not exist.
-- Safe to run again.  It runs with the caller's rights and the caller owns
-- the log, so only a superuser or the extension's owner may create it: the
-- owner of the log can truncate it and drop its triggers, which are the
-- acts an audit log exists to record.  pdb_enable_audit() calls it; call
-- it yourself before the first pdb_audit_record() or before CREATE
-- EXTENSION plexaridb_enterprise, which adds to the log it finds.  Never
-- call it from an extension's script: the tables would become that
-- extension's.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_audit_log_create()
RETURNS VOID
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
-- Quiet the "already exists, skipping" notices of a second run.
SET client_min_messages = warning
AS $$
DECLARE
    v_owner OID;
BEGIN
    IF to_regclass('plexaridb.pdb_audit_log') IS NULL THEN
        SELECT extowner INTO v_owner FROM pg_extension WHERE extname = 'plexaridb';
        IF NOT (SELECT rolsuper FROM pg_roles WHERE rolname = current_user)
           AND NOT pg_has_role(current_user, v_owner, 'MEMBER') THEN
            RAISE EXCEPTION 'the audit log does not exist, and only a superuser or the owner of the plexaridb extension may create it'
                USING ERRCODE = 'insufficient_privilege',
                      HINT = 'Have that role run SELECT plexaridb.pdb_audit_log_create().';
        END IF;
        -- The sequence hands out one id at a time (CACHE 1).  A larger cache
        -- lets a session draw ids from its cache later without the sequence
        -- moving, which would break the order of ids described above.
        CREATE SEQUENCE IF NOT EXISTS pdb_audit_log_id_seq AS BIGINT CACHE 1;

        CREATE TABLE IF NOT EXISTS pdb_audit_log (
            id BIGINT NOT NULL DEFAULT pdb_audit_next_id(),
            operation TEXT NOT NULL,         -- INSERT, UPDATE, DELETE
            table_name TEXT NOT NULL,
            row_id TEXT,
            old_data JSONB,
            new_data JSONB,
            changed_by TEXT NOT NULL DEFAULT current_user,
            changed_at TIMESTAMPTZ NOT NULL DEFAULT now(),
            source TEXT,                      -- application, migration, manual, etc.
            session_id TEXT DEFAULT pg_backend_pid()::text,
            PRIMARY KEY (id, changed_at)
        ) PARTITION BY RANGE (changed_at);

        -- The sequence belongs to the column, so pg_get_serial_sequence
        -- finds it and dropping the table drops it.
        ALTER SEQUENCE pdb_audit_log_id_seq OWNED BY pdb_audit_log.id;

        -- An index on id alone, for the hash chain, which links each row to
        -- the one before it by id.  PostgreSQL forbids a unique index that
        -- omits the partition key, so this one is plain; id is unique all
        -- the same, because one sequence feeds it and never reissues a
        -- value.
        CREATE INDEX IF NOT EXISTS idx_pdb_audit_log_id ON pdb_audit_log (id);
        CREATE INDEX IF NOT EXISTS idx_pdb_audit_log_table ON pdb_audit_log (table_name, changed_at);
        CREATE INDEX IF NOT EXISTS idx_pdb_audit_log_time ON pdb_audit_log (changed_at);
        CREATE INDEX IF NOT EXISTS idx_pdb_audit_log_user ON pdb_audit_log (changed_by);

        CREATE TABLE IF NOT EXISTS pdb_audit_log_default PARTITION OF pdb_audit_log DEFAULT;
    END IF;

    -- This month and the next, so that rows land in a month partition and
    -- not in the default one.
    PERFORM pdb_audit_log_ensure_partition(now());
    PERFORM pdb_audit_log_ensure_partition(now() + INTERVAL '1 month');
END $$;

COMMENT ON FUNCTION pdb_audit_log_create() IS
'Creates the audit log (pdb_audit_log, its id sequence, indexes and partitions) where it does not exist, as tables of the database and not of the extension, so pg_dump writes them. pdb_enable_audit() calls it.';

-- A row trigger's audit record.  row_id is the row's key: the columns
-- pdb_enable_audit named in the trigger's argument, an array's text (the
-- table's primary key, or the graph's own node_id and edge_id), read from
-- the row as JSON so a table of any shape is written through, joined by ','
-- for a key of several; NULL for a table with no key.
CREATE OR REPLACE FUNCTION pdb_audit_trigger_func()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_row   JSONB := CASE WHEN TG_OP = 'DELETE' THEN to_jsonb(OLD) ELSE to_jsonb(NEW) END;
    v_key   TEXT;
BEGIN
    IF TG_NARGS > 0 THEN
        SELECT string_agg(v_row ->> k, ',' ORDER BY o) INTO v_key
          FROM unnest(TG_ARGV[0]::text[]) WITH ORDINALITY u(k, o);
    END IF;
    -- The log is named with its schema: it is created on demand, and while it
    -- does not exist a bare name would be looked up further along the path,
    -- in the caller's temporary schema.
    IF TG_OP = 'INSERT' THEN
        INSERT INTO plexaridb.pdb_audit_log (operation, table_name, row_id, new_data, source)
        VALUES ('INSERT', TG_TABLE_NAME, v_key, v_row,
                current_setting('pdb.audit_source', true));
        RETURN NEW;
    ELSIF TG_OP = 'UPDATE' THEN
        INSERT INTO plexaridb.pdb_audit_log (operation, table_name, row_id, old_data, new_data, source)
        VALUES ('UPDATE', TG_TABLE_NAME, v_key, to_jsonb(OLD), v_row,
                current_setting('pdb.audit_source', true));
        RETURN NEW;
    ELSIF TG_OP = 'DELETE' THEN
        INSERT INTO plexaridb.pdb_audit_log (operation, table_name, row_id, old_data, source)
        VALUES ('DELETE', TG_TABLE_NAME, v_key, v_row,
                current_setting('pdb.audit_source', true));
        RETURN OLD;
    END IF;
    RETURN NULL;
END;
$$;
REVOKE EXECUTE ON FUNCTION pdb_audit_trigger_func() FROM PUBLIC;  -- a definer trigger: no role attaches it at will

CREATE OR REPLACE FUNCTION pdb_enable_audit(p_table TEXT, p_operations TEXT DEFAULT 'INSERT,UPDATE,DELETE')
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_trigger_name TEXT;
    v_key          TEXT[];
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_class WHERE relname = p_table AND relkind = 'r') THEN
        RETURN jsonb_build_object('success', false, 'error', 'Table ' || p_table || ' not found');
    END IF;

    -- The log is created on first use, by a role that may create it.
    IF to_regclass('plexaridb.pdb_audit_log') IS NULL THEN
        PERFORM pdb_audit_log_create();
    END IF;

    v_trigger_name := 'pdb_audit_' || p_table;
    -- The row's key, for the trigger to record: the graph's own tables have
    -- no primary key (their rows are the store's), so theirs are named.
    v_key := CASE p_table
                 WHEN 'pdb_nodes' THEN ARRAY['node_id']
                 WHEN 'pdb_edges_topology' THEN ARRAY['edge_id']
                 WHEN 'pdb_edge_payload' THEN ARRAY['edge_id']
             END;
    IF v_key IS NULL THEN
        SELECT array_agg(a.attname::text ORDER BY k.o) INTO v_key
          FROM pg_index i
          CROSS JOIN LATERAL unnest(i.indkey::int2[]) WITH ORDINALITY k(attnum, o)
          JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = k.attnum
         WHERE i.indrelid = p_table::regclass AND i.indisprimary;
    END IF;

    -- Drop existing trigger if any
    EXECUTE format('DROP TRIGGER IF EXISTS %I ON %I', v_trigger_name, p_table);

    -- Create trigger for specified operations: each one a keyword from the
    -- allowlist (a row trigger fires on INSERT, UPDATE or DELETE)
    EXECUTE format(
        'CREATE TRIGGER %I AFTER %s ON %I FOR EACH ROW EXECUTE FUNCTION pdb_audit_trigger_func(%s)',
        v_trigger_name,
        pdb_sql_keyword_list(p_operations, ARRAY['INSERT', 'UPDATE', 'DELETE'], ',', ' OR '),
        p_table,
        COALESCE(quote_literal(v_key::text), '')
    );

    RETURN jsonb_build_object(
        'success', true,
        'table', p_table,
        'trigger', v_trigger_name,
        'operations', p_operations
    );
END;
$$;

COMMENT ON FUNCTION pdb_enable_audit(TEXT, TEXT) IS
'Enable audit trail logging for a table.

Parameters:
  p_table: Table to audit
  p_operations: Comma-separated operations to track (default: INSERT,UPDATE,DELETE)

Each record''s row_id is the row''s key: the table''s primary key (its
columns joined by '','' for a key of several), node_id for pdb_nodes,
edge_id for the edge tables, NULL for a table with no key.

Examples:
  SELECT pdb_enable_audit(''customers'');
  SELECT pdb_enable_audit(''orders'', ''INSERT,DELETE'');
';

CREATE OR REPLACE FUNCTION pdb_disable_audit(p_table TEXT)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_trigger_name TEXT;
BEGIN
    v_trigger_name := 'pdb_audit_' || p_table;
    EXECUTE format('DROP TRIGGER IF EXISTS %I ON %I', v_trigger_name, p_table);

    RETURN jsonb_build_object('success', true, 'table', p_table, 'audit', 'disabled');
END;
$$;

CREATE OR REPLACE FUNCTION pdb_audit_stats()
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result JSONB;
BEGIN
    SELECT jsonb_build_object(
        'total_entries', (SELECT count(*) FROM pdb_audit_log),
        'by_operation', COALESCE((
            SELECT jsonb_object_agg(op, cnt)
            FROM (SELECT operation AS op, count(*) AS cnt FROM pdb_audit_log GROUP BY operation) sub
        ), '{}'::jsonb),
        'by_table', COALESCE((
            SELECT jsonb_object_agg(t, c)
            FROM (SELECT table_name AS t, count(*) AS c FROM pdb_audit_log GROUP BY table_name ORDER BY c DESC LIMIT 20) sub
        ), '{}'::jsonb),
        'oldest_entry', (SELECT min(a.changed_at) FROM pdb_audit_log a),
        'newest_entry', (SELECT max(a.changed_at) FROM pdb_audit_log a),
        'audited_tables', COALESCE((
            SELECT jsonb_agg(DISTINCT tgrelid::regclass::text)
            FROM pg_trigger WHERE tgname LIKE 'pdb_audit_%'
        ), '[]'::jsonb)
    ) INTO v_result;

    RETURN COALESCE(v_result, jsonb_build_object('total_entries', 0, 'audited_tables', '[]'::jsonb));
END;
$$;

COMMENT ON FUNCTION pdb_audit_stats() IS
'Get audit trail statistics: entry counts by operation and table, plus list of audited tables.

Examples:
  SELECT pdb_audit_stats();
';

-- ============================================================================

-- Audit Logging

-- ============================================================================

-- Uses existing pdb_audit_log table (id, operation, table_name, row_id, old_data, new_data, changed_by, changed_at, source, session_id)

-- Log an audit event
CREATE OR REPLACE FUNCTION pdb_audit_log_event(
    p_action TEXT,
    p_entity_type TEXT DEFAULT NULL,
    p_entity_id BIGINT DEFAULT NULL,
    p_details JSONB DEFAULT '{}'::jsonb
) RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_id BIGINT;
BEGIN
    PERFORM pdb_json_require(p_details, 'object', 'p_details');
    INSERT INTO plexaridb.pdb_audit_log(operation, table_name, row_id, new_data, source)
    VALUES (p_action, COALESCE(p_entity_type, 'unknown'), COALESCE(p_entity_id::text, ''), p_details, 'api')
    RETURNING id INTO v_id;
    RETURN v_id;
END;
$$ LANGUAGE plpgsql;

-- Query audit log
CREATE OR REPLACE FUNCTION pdb_audit_query(
    p_action TEXT DEFAULT NULL,
    p_entity_type TEXT DEFAULT NULL,
    p_since TIMESTAMPTZ DEFAULT NULL,
    p_limit INTEGER DEFAULT 100
) RETURNS TABLE(log_id BIGINT, logged_at TIMESTAMPTZ, action TEXT, entity_type TEXT, entity_id TEXT, user_name TEXT, details JSONB) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT al.id, al.changed_at, al.operation, al.table_name, al.row_id, al.changed_by, COALESCE(al.new_data, '{}'::jsonb)
    FROM pdb_audit_log al
    WHERE (p_action IS NULL OR al.operation = p_action)
      AND (p_entity_type IS NULL OR al.table_name = p_entity_type)
      AND (p_since IS NULL OR al.changed_at >= p_since)
    ORDER BY al.changed_at DESC
    LIMIT p_limit;
END;
$$ LANGUAGE plpgsql;

-- Clean old audit entries
CREATE OR REPLACE FUNCTION pdb_audit_cleanup(
    p_older_than INTERVAL DEFAULT '90 days'::interval
) RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_count BIGINT;
BEGIN
    DELETE FROM pdb_audit_log WHERE changed_at < now() - p_older_than;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    RETURN v_count;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_audit_log_event(TEXT, TEXT, BIGINT, JSONB) IS 'Log an audit event.';
COMMENT ON FUNCTION pdb_audit_query(TEXT, TEXT, TIMESTAMPTZ, INTEGER) IS 'Query audit log with filters.';
COMMENT ON FUNCTION pdb_audit_cleanup(INTERVAL) IS 'Clean old audit log entries.';

-- ============================================================================

-- Fine-Grained Auditing

-- ============================================================================

-- pdb_audit_log table already exists with columns:
-- id, operation, table_name, row_id, old_data, new_data, changed_by, changed_at, source, session_id

CREATE OR REPLACE FUNCTION pdb_audit_record(p_operation TEXT, p_table_name TEXT, p_row_id TEXT DEFAULT NULL,
    p_old JSONB DEFAULT NULL, p_new JSONB DEFAULT NULL, p_source TEXT DEFAULT NULL)
RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_id BIGINT;
BEGIN
    INSERT INTO plexaridb.pdb_audit_log(operation, table_name, row_id, old_data, new_data, source)
    VALUES (p_operation, p_table_name, p_row_id, p_old, p_new, p_source)
    RETURNING id INTO v_id;
    RETURN v_id;
END;
$$ LANGUAGE plpgsql;
-- pdb_audit_query has one definition, the 4-arg one above.  A second
-- overload with a leading TEXT would make a call with one positional TEXT
-- (e.g. 'CREATE') ambiguous, or bind it to the wrong filter column.

CREATE OR REPLACE FUNCTION pdb_audit_summary(p_since TIMESTAMPTZ DEFAULT now() - INTERVAL '24 hours')
RETURNS TABLE(operation TEXT, table_name TEXT, count BIGINT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT a.operation, a.table_name, count(*)::bigint
    FROM pdb_audit_log a
    WHERE a.changed_at >= p_since
    GROUP BY a.operation, a.table_name
    ORDER BY count(*) DESC;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_audit_purge(p_older_than INTERVAL DEFAULT '90 days')
RETURNS INTEGER 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_count INTEGER;
BEGIN
    DELETE FROM pdb_audit_log WHERE changed_at < now() - p_older_than;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    RETURN v_count;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_audit_record(TEXT, TEXT, TEXT, JSONB, JSONB, TEXT) IS 'Record a fine-grained audit log entry.';
COMMENT ON FUNCTION pdb_audit_summary(TIMESTAMPTZ) IS 'Summarize audit actions in time period.';
COMMENT ON FUNCTION pdb_audit_purge(INTERVAL) IS 'Purge old audit log entries.';
