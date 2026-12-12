-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ===========================================================================
-- WAL-apply monitoring: the slot name must match the one the worker creates.
--
-- The worker builds a per-database slot name, `<prefix>_<database>`, so
-- pdb_wal_apply_status() must look up that name, not the bare configured
-- prefix.  With the defaults the worker owns `pdb_apply_mydb` in database
-- mydb; a monitor asking about `pdb_apply` would read slot_exists false
-- and slot_lag_bytes NULL on a healthy install.
--
-- slot_lag is the WAL-retention alarm: a replication slot whose consumer
-- stops retains WAL indefinitely on a default install
-- (max_slot_wal_keep_size = -1) until the disk fills and the server stops
-- accepting writes.  With slot_lag_bytes NULL,
-- pdb_wal_apply_health_check() would grade that check `warn` forever and
-- never reach `fail`.
--
-- A wrong lookup still returns a row, with the wrong values in it, so the
-- assertions below check values: the resolved name, and that a slot
-- created under that name is found with a non-NULL lag.
--
-- The test creates its own logical slot rather than depending on the
-- background worker, which needs wal_level=logical and a restart and so
-- cannot run in pg_regress.  A slot created by hand under the same name
-- exercises the lookup, which is what is under test.  The test drops the
-- slot again.
-- ===========================================================================

CREATE EXTENSION IF NOT EXISTS plexaridb;
SET search_path = plexaridb, public;

-- ---------------------------------------------------------------------------
-- The resolved name is per-database, matching the name the worker (in C)
-- builds.
--
-- It is compared with current_database() rather than a literal, so the
-- test holds in whatever database it runs in.
-- ---------------------------------------------------------------------------
SELECT _pdb_wal_apply_slot_name() = 'pdb_apply_' || current_database()
    AS slot_name_is_per_database;

-- The prefix half of the rule is not asserted here.
-- plexaridb.wal_apply_slot_name is PGC_POSTMASTER, so `SET` raises
-- "cannot be changed without restarting the server": the setting keeps
-- its default, and a comparison after it would check nothing.  Testing a
-- configured prefix needs a cluster with the setting given at startup (a
-- TAP test), not pg_regress.

-- pdb_wal_apply_status() reports that same name, not the bare prefix.
-- This is the assertion a lookup by prefix fails.
SELECT slot_name = _pdb_wal_apply_slot_name() AS status_reports_resolved_name
FROM pdb_wal_apply_status();

SELECT slot_name <> 'pdb_apply' AS status_is_not_the_bare_prefix
FROM pdb_wal_apply_status();

-- ---------------------------------------------------------------------------
-- With a real slot present under that name, the lookup must FIND it and
-- report a non-NULL lag.
--
-- A lookup under another name would report slot_exists=false and
-- slot_lag_bytes=NULL with the slot present, which a check that only
-- "slot_exists is a boolean" or "the query runs" would pass.
--
-- pg_create_logical_replication_slot() raises an error below
-- wal_level=logical, so on such a server the slot half is skipped (with a
-- NOTICE) rather than failing.  The name assertions above run on every
-- server.
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    v_slot   TEXT := _pdb_wal_apply_slot_name();
    v_exists BOOLEAN;
    v_lag    BIGINT;
BEGIN
    IF current_setting('wal_level') <> 'logical' THEN
        RAISE NOTICE 'slot lookup: SKIPPED (wal_level=%, needs logical)',
                     current_setting('wal_level');
        RETURN;
    END IF;

    PERFORM pg_create_logical_replication_slot(v_slot, 'pdb_logical');

    SELECT slot_exists, slot_lag_bytes INTO v_exists, v_lag
    FROM pdb_wal_apply_status();

    RAISE NOTICE 'slot lookup: found=% lag_is_non_null=%',
                 v_exists, (v_lag IS NOT NULL);

    PERFORM pg_drop_replication_slot(v_slot);
END $$;

-- ---------------------------------------------------------------------------
-- health_check must return its five graded checks, and slot_lag must be one
-- of them: that check is the WAL-retention alarm, and without it a slot
-- that retains WAL would go unreported.
-- ---------------------------------------------------------------------------
SELECT count(*) = 5 AS health_check_returns_five_checks
FROM pdb_wal_apply_health_check();

SELECT bool_and(status IN ('ok', 'warn', 'fail')) AS all_statuses_are_graded
FROM pdb_wal_apply_health_check();

SELECT count(*) = 1 AS slot_lag_check_present
FROM pdb_wal_apply_health_check()
WHERE check_name = 'slot_lag';

-- recent_events is callable and returns the shape its callers expect.
SELECT count(*) <= 5 AS within_its_limit
FROM pdb_wal_apply_recent_events(5);
