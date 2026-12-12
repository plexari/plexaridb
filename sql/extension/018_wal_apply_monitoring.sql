-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- WAL-apply monitoring helpers
--
-- One-stop SQL for answering "is my WAL-apply pipeline healthy?"
-- Wraps pg_replication_slots, pg_stat_activity, and the changelog into
-- a shape that doesn't require knowing PostgreSQL internals.
--
-- Usage:
--   SELECT * FROM pdb_wal_apply_status();
--
-- Returns one row with the slot lag, worker liveness, and recent
-- changelog activity. Use it from a monitoring system (Prometheus
-- exporter, etc.) or eyeball it during incident response.
--
-- For deeper drill-in:
--   SELECT * FROM pdb_wal_apply_recent_events(20);
--   SELECT * FROM pdb_wal_apply_health_check();
-- ============================================================================

-- ----------------------------------------------------------------------------
-- _pdb_wal_apply_slot_name — the slot name for THIS database.
--
-- The name is one rule written in two languages.  The worker builds a
-- PER-DATABASE name (pdb_wal_apply_worker.c, pdb_wal_apply_worker_main):
--
--     snprintf(slot_name, "%s_%s", plexaridb_wal_apply_slot_name, db_name);
--     ... else snprintf(slot_name, "pdb_apply_%s", db_name);
--
-- A monitor that looks up the bare configured prefix instead finds no slot
-- on a healthy install: slot_exists reads false and slot_lag_bytes NULL,
-- and the slot-lag check, the alarm for a slot whose retained WAL fills the
-- disk, can then never reach `fail`.
--
-- The SQL side of the rule lives in this one function rather than at each
-- call site, so every caller gets the name the worker uses, and a change to
-- the C rule has one place to follow it here.
--
-- The database is current_database(), not the wal_apply_database GUC: that
-- GUC may name several databases, each with its own worker and its own slot,
-- and the slot relevant to a session is its own database's.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION _pdb_wal_apply_slot_name()
RETURNS TEXT
LANGUAGE sql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT COALESCE(
               NULLIF(current_setting('plexaridb.wal_apply_slot_name', true), ''),
               'pdb_apply')
           || '_' || current_database();
$$;

COMMENT ON FUNCTION _pdb_wal_apply_slot_name() IS
'Slot name the WAL-apply worker uses for THIS database: <prefix>_<database>. '
'Mirrors the C rule in pdb_wal_apply_worker.c — keep the two in step.';

-- ----------------------------------------------------------------------------
-- pdb_wal_apply_status — one-row health summary.
--
-- Columns:
--   enabled            bool — plexaridb.wal_apply_enabled
--   worker_running     bool — bgworker process visible in pg_stat_activity
--   worker_pid         int  — its pid (or NULL)
--   slot_name          text — this database's slot: <prefix>_<database>
--   slot_exists        bool
--   slot_active        bool — currently being consumed
--   slot_restart_lsn   pg_lsn
--   slot_confirmed_lsn pg_lsn
--   slot_lag_bytes     bigint — WAL bytes between restart_lsn and current
--   changelog_pending  bigint — rows in changelog awaiting refresh_incremental
--   changelog_recent_1m bigint — rows added in the last minute
--   last_event_at      timestamptz
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_wal_apply_status()
RETURNS TABLE (
    enabled              BOOLEAN,
    worker_running       BOOLEAN,
    worker_pid           INTEGER,
    slot_name            TEXT,
    slot_exists          BOOLEAN,
    slot_active          BOOLEAN,
    slot_restart_lsn     TEXT,
    slot_confirmed_lsn   TEXT,
    slot_lag_bytes       BIGINT,
    changelog_pending    BIGINT,
    changelog_recent_1m  BIGINT,
    last_event_at        TIMESTAMPTZ
)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_slot_name TEXT;
BEGIN
    v_slot_name := _pdb_wal_apply_slot_name();

    RETURN QUERY
    SELECT
        current_setting('plexaridb.wal_apply_enabled', true) = 'on'
            AS enabled,
        EXISTS (SELECT 1 FROM pg_stat_activity
                WHERE backend_type = 'pdb_wal_apply')
            AS worker_running,
        (SELECT pid::INTEGER FROM pg_stat_activity
          WHERE backend_type = 'pdb_wal_apply'
          LIMIT 1) AS worker_pid,
        v_slot_name AS slot_name,
        EXISTS (SELECT 1 FROM pg_replication_slots s
                WHERE s.slot_name = v_slot_name)
            AS slot_exists,
        COALESCE((SELECT s.active FROM pg_replication_slots s
                   WHERE s.slot_name = v_slot_name), false)
            AS slot_active,
        (SELECT s.restart_lsn::text FROM pg_replication_slots s
          WHERE s.slot_name = v_slot_name) AS slot_restart_lsn,
        (SELECT s.confirmed_flush_lsn::text FROM pg_replication_slots s
          WHERE s.slot_name = v_slot_name) AS slot_confirmed_lsn,
        (SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), s.restart_lsn)
           FROM pg_replication_slots s
          WHERE s.slot_name = v_slot_name)::BIGINT
            AS slot_lag_bytes,
        (SELECT count(*) FROM pdb_mapped_change_log)::BIGINT
            AS changelog_pending,
        (SELECT count(*) FROM pdb_mapped_change_log
          WHERE changed_at > NOW() - INTERVAL '1 minute')::BIGINT
            AS changelog_recent_1m,
        (SELECT max(changed_at) FROM pdb_mapped_change_log)
            AS last_event_at;
END;
$$;

COMMENT ON FUNCTION pdb_wal_apply_status() IS
'Returns one-row health summary of the WAL-apply pipeline. Use as a
monitoring probe — non-zero slot_lag_bytes growing without
worker_running=true is the alert signal.';


-- ----------------------------------------------------------------------------
-- pdb_wal_apply_recent_events — sliding window of recent changelog activity.
-- Useful for "is data flowing through the pipeline" debugging.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_wal_apply_recent_events(
    p_limit INTEGER DEFAULT 20
)
RETURNS TABLE (
    log_seq        BIGINT,
    graph_id       INTEGER,
    source_schema  TEXT,
    source_table   TEXT,
    source_pk      TEXT,
    op             CHAR,
    age_seconds    NUMERIC
)
LANGUAGE sql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT
        log_seq,
        graph_id,
        source_schema,
        source_table,
        source_pk,
        op,
        round(extract(epoch from (NOW() - changed_at))::numeric, 3)
            AS age_seconds
    FROM pdb_mapped_change_log
    ORDER BY log_seq DESC
    LIMIT p_limit
$$;

COMMENT ON FUNCTION pdb_wal_apply_recent_events(INTEGER) IS
'Returns the N most recent changelog rows with age. If empty, the
WAL-apply pipeline isn''t producing events — check pdb_wal_apply_status().';


-- ----------------------------------------------------------------------------
-- pdb_wal_apply_health_check — categorical pass/fail summary.
-- Returns a list of (check_name, status, detail) rows so a monitoring
-- system can alert on any non-OK row.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_wal_apply_health_check()
RETURNS TABLE (
    check_name TEXT,
    status     TEXT,    -- 'ok', 'warn', 'fail'
    detail     TEXT
)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_status RECORD;
BEGIN
    SELECT * INTO v_status FROM pdb_wal_apply_status();

    -- Check 1: enabled
    RETURN QUERY SELECT
        'enabled'::text,
        CASE WHEN v_status.enabled THEN 'ok' ELSE 'fail' END,
        CASE WHEN v_status.enabled
             THEN 'plexaridb.wal_apply_enabled = on'
             ELSE 'plexaridb.wal_apply_enabled = off — set to on and restart'
        END;

    -- Check 2: worker running
    RETURN QUERY SELECT
        'worker_running'::text,
        CASE WHEN v_status.worker_running THEN 'ok' ELSE 'fail' END,
        CASE WHEN v_status.worker_running
             THEN format('pdb_wal_apply pid=%s', v_status.worker_pid)
             ELSE 'bgworker not visible in pg_stat_activity — check Postgres logs'
        END;

    -- Check 3: slot exists
    RETURN QUERY SELECT
        'slot_exists'::text,
        CASE WHEN v_status.slot_exists THEN 'ok' ELSE 'warn' END,
        CASE WHEN v_status.slot_exists
             THEN format('slot "%s" present', v_status.slot_name)
             ELSE format('slot "%s" missing — bgworker should create it on next iteration',
                          v_status.slot_name)
        END;

    -- Check 4: slot lag — warn at 100MB, fail at 1GB
    RETURN QUERY SELECT
        'slot_lag'::text,
        CASE
            WHEN v_status.slot_lag_bytes IS NULL THEN 'warn'
            WHEN v_status.slot_lag_bytes > 1024*1024*1024 THEN 'fail'
            WHEN v_status.slot_lag_bytes > 100*1024*1024  THEN 'warn'
            ELSE 'ok'
        END,
        CASE
            WHEN v_status.slot_lag_bytes IS NULL
                THEN 'slot has no restart_lsn — never consumed?'
            ELSE format('%s WAL bytes pending consume',
                         pg_size_pretty(v_status.slot_lag_bytes))
        END;

    -- Check 5: events flowing.  With the pipeline enabled, warn when the
    -- change log has never had a row, or its newest row is more than five
    -- minutes old.  Silence may mean the worker is wedged or the database
    -- is truly idle; either way it is worth surfacing.
    RETURN QUERY SELECT
        'recent_activity'::text,
        CASE
            WHEN NOT v_status.enabled THEN 'ok'
            WHEN v_status.changelog_recent_1m > 0 THEN 'ok'
            WHEN v_status.last_event_at IS NULL THEN 'warn'
            WHEN v_status.last_event_at < NOW() - INTERVAL '5 minutes' THEN 'warn'
            ELSE 'ok'
        END,
        format('%s rows in last minute, last event %s ago',
                v_status.changelog_recent_1m,
                COALESCE(
                    extract(epoch from (NOW() - v_status.last_event_at))::text || 's',
                    'never'));
END;
$$;

COMMENT ON FUNCTION pdb_wal_apply_health_check() IS
'Returns categorical pass/fail health checks for the WAL-apply pipeline.
Alert on any row with status != ''ok''.';
