-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- sessions.sql
--
-- Apache 2.0, part of the core extension (not the enterprise add-on).
--
-- =============================================================================

-- ============================================================================
-- On-Disconnect Queries
--
-- Session lifecycle hooks that execute registered queries when a Bolt client
-- disconnects. Supports presence tracking, lock release, and session cleanup.
--
-- Two scopes:
--   GLOBAL  — runs on every disconnect (e.g., cleanup orphaned locks)
--   SESSION — runs only when the registering session disconnects
--
-- The Bolt server calls _pdb_session_connect() on new connections and
-- _pdb_session_disconnect() during teardown, which dispatches all
-- registered disconnect queries for that session.
--
-- Usage:
--   -- Global: always runs on any disconnect
--   SELECT pdb_on_disconnect('DELETE FROM app_locks WHERE session = current_setting(''pdb.session_id'')');
--
--   -- Per-session: runs only when this session ends
--   SELECT pdb_on_session_disconnect('UPDATE users SET online = false WHERE id = 42');
--
--   -- Remove a registered query
--   SELECT pdb_remove_disconnect_query(1);
-- ============================================================================

-- Active session registry (populated by Bolt server)
CREATE TABLE IF NOT EXISTS pdb_sessions (
    session_id   TEXT PRIMARY KEY,
    client_ip    TEXT,
    user_agent   TEXT,
    connected_at TIMESTAMPTZ DEFAULT now(),
    last_active  TIMESTAMPTZ DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_pdb_sessions_connected
    ON pdb_sessions (connected_at);

-- The cluster's system identifier, which initdb derives from the time and
-- its process id, and which pg_controldata prints.  A disconnect hook is stamped with it when
-- it is registered, and runs only in a cluster that answers the same.  A
-- hook's role is held by identifier, and identifiers are local to a
-- cluster: a dropped role's hook, written by pg_dump as a bare number,
-- would bind on restore to whichever role holds that number in the target.
-- The stamp makes every hook that arrives from another cluster, by a
-- restore or by pg_upgrade (which gives the new cluster its own
-- identifier), run for no one until it is registered again.  A physical
-- copy (a base backup, a standby, a copied data directory) keeps the
-- identifier, so the stamp does not tell such a copy from its source.
-- It runs with the caller's rights.  PostgreSQL lets PUBLIC run
-- pg_control_system(); where an administrator has revoked that, the stamp
-- is NULL for the caller: a hook then cannot be registered (the column is
-- NOT NULL), none runs and none is swept, and the session functions that
-- read the stamp still end sessions.
CREATE OR REPLACE FUNCTION _pdb_cluster_stamp()
RETURNS BIGINT
STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF NOT pg_catalog.has_function_privilege('pg_catalog.pg_control_system()', 'EXECUTE') THEN
        RETURN NULL;
    END IF;
    RETURN (SELECT system_identifier::bigint FROM pg_catalog.pg_control_system());
END;
$$ LANGUAGE plpgsql;

-- Disconnect query registry
CREATE TABLE IF NOT EXISTS pdb_disconnect_queries (
    query_id      SERIAL PRIMARY KEY,
    session_id    TEXT DEFAULT NULL,  -- NULL = global (all sessions)
    query_text    TEXT NOT NULL,
    description   TEXT DEFAULT '',
    priority      INT DEFAULT 100,   -- lower = runs first
    enabled       BOOLEAN DEFAULT true,
    registered_at TIMESTAMPTZ DEFAULT now(),
    -- A hook runs as the role that registered it, and only in a session of
    -- that role: the session id is a setting a client could name, so a
    -- hook stored under another session's id never runs as that session's
    -- role.  The role is held by identifier (regrole), so a renamed role
    -- keeps its hooks and a new role created under an old name runs none
    -- of the old role's stored SQL.
    registered_by REGROLE NOT NULL DEFAULT to_regrole(quote_ident(current_user))
        CHECK (registered_by::oid <> 0),
    -- The system identifier of the cluster the hook was registered in
    -- (_pdb_cluster_stamp above); a hook runs only where it matches.
    cluster_stamp BIGINT NOT NULL DEFAULT _pdb_cluster_stamp()
);

CREATE INDEX IF NOT EXISTS idx_pdb_disconnect_session
    ON pdb_disconnect_queries (session_id, enabled);

-- Remove the hooks of roles that no longer exist.  The runner matches the
-- session's role by identifier, so they run for no one; they are removed
-- so that a role later given the same identifier (after PostgreSQL's
-- identifier counter wraps round) cannot run them.  Whether a hook goes
-- depends on its role's existence alone.  _pdb_session_forget runs it as
-- the registry's owner at the end of every Bolt session; the owner may
-- run it at any time, and should before a pg_dump: the table belongs to
-- the extension and is marked for pg_dump (sql/dump_manifest.toml), which
-- therefore writes its rows, and a dropped role's hook would be written as
-- a bare identifier that another cluster may give to another role.
CREATE OR REPLACE FUNCTION _pdb_disconnect_rows_sweep()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_gone BIGINT;
BEGIN
    DELETE FROM pdb_disconnect_queries g
     WHERE g.registered_by::oid <> 0
       AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles r WHERE r.oid = g.registered_by::oid);
    GET DIAGNOSTICS v_gone = ROW_COUNT;
    RETURN v_gone;
END;
$$ LANGUAGE plpgsql;
REVOKE EXECUTE ON FUNCTION _pdb_disconnect_rows_sweep() FROM PUBLIC;

-- Remove the hooks registered in another cluster: those whose stamp is not
-- this cluster's system identifier, which arrived by a restore or by
-- pg_upgrade.  The runner already ignores them; they are removed so that
-- they do not travel on in later dumps.  It runs with
-- _pdb_disconnect_rows_sweep, and with the same rights.
CREATE OR REPLACE FUNCTION _pdb_disconnect_foreign_sweep()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_gone BIGINT;
BEGIN
    DELETE FROM pdb_disconnect_queries g
     WHERE g.cluster_stamp <> _pdb_cluster_stamp();
    GET DIAGNOSTICS v_gone = ROW_COUNT;
    RETURN v_gone;
END;
$$ LANGUAGE plpgsql;
REVOKE EXECUTE ON FUNCTION _pdb_disconnect_foreign_sweep() FROM PUBLIC;

-- A role given write access to the registry may write only its own hooks.
-- The registry is the owner's alone until the owner grants on it; a
-- grantee who could store a hook under another role's identifier, or
-- rewrite or remove another role's hook, would have its SQL run as that
-- role when that role's session ends.  The table's owner, and any member of
-- the owner role (superusers included), may write any row: the session
-- functions that run as the owner need that, and so does an administrator
-- cleaning up.  The check runs AFTER each row is written, so it reads the
-- row as stored, past every BEFORE trigger; TRUNCATE, which fires no row
-- trigger, is refused to other roles outright.  Grant a role SELECT,
-- INSERT, UPDATE and DELETE on the table and nothing more: TRIGGER would
-- let it attach a function that runs as whichever role writes the table
-- next, the owner included.
CREATE OR REPLACE FUNCTION _pdb_disconnect_owner_guard()
RETURNS trigger
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_me OID := (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = current_user);
BEGIN
    IF pg_catalog.pg_has_role(current_user,
           (SELECT c.relowner FROM pg_catalog.pg_class c WHERE c.oid = TG_RELID), 'MEMBER') THEN
        RETURN NULL;
    END IF;
    IF TG_OP = 'TRUNCATE' THEN
        RAISE EXCEPTION 'only the owner of the disconnect hooks may truncate them'
            USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF TG_OP IN ('UPDATE', 'DELETE') AND OLD.registered_by::oid IS DISTINCT FROM v_me THEN
        RAISE EXCEPTION 'disconnect hook % belongs to another role', OLD.query_id
            USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF TG_OP IN ('INSERT', 'UPDATE') AND NEW.registered_by::oid IS DISTINCT FROM v_me THEN
        RAISE EXCEPTION 'a disconnect hook is registered only under the writing role'
            USING ERRCODE = 'insufficient_privilege';
    END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE TRIGGER pdb_disconnect_owner_guard
    AFTER INSERT OR UPDATE OR DELETE ON pdb_disconnect_queries
    FOR EACH ROW EXECUTE FUNCTION _pdb_disconnect_owner_guard();
CREATE OR REPLACE TRIGGER pdb_disconnect_truncate_guard
    BEFORE TRUNCATE ON pdb_disconnect_queries
    FOR EACH STATEMENT EXECUTE FUNCTION _pdb_disconnect_owner_guard();

-- ============================================================================
-- Public API
-- ============================================================================

-- Register a global disconnect query (fires on every disconnect)
CREATE OR REPLACE FUNCTION pdb_on_disconnect(
    p_query       TEXT,
    p_description TEXT DEFAULT '',
    p_priority    INT DEFAULT 100
) RETURNS INT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_id INT;
BEGIN
    IF p_query IS NULL OR p_query = '' THEN
        RAISE EXCEPTION 'query_text is required';
    END IF;

    INSERT INTO pdb_disconnect_queries (session_id, query_text, description, priority)
    VALUES (NULL, p_query, p_description, p_priority)
    RETURNING query_id INTO v_id;

    RETURN v_id;
END;
$$ LANGUAGE plpgsql;

-- Register a per-session disconnect query (fires only when current session ends)
CREATE OR REPLACE FUNCTION pdb_on_session_disconnect(
    p_query       TEXT,
    p_description TEXT DEFAULT '',
    p_priority    INT DEFAULT 100
) RETURNS INT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_id INT;
    v_session TEXT;
BEGIN
    IF p_query IS NULL OR p_query = '' THEN
        RAISE EXCEPTION 'query_text is required';
    END IF;

    -- Get current session from GUC set by Bolt server
    v_session := current_setting('pdb.session_id', true);
    IF v_session IS NULL OR v_session = '' THEN
        RAISE EXCEPTION 'No active session (pdb.session_id not set). '
                        'Use pdb_on_disconnect() for global hooks or connect via Bolt.';
    END IF;

    INSERT INTO pdb_disconnect_queries (session_id, query_text, description, priority)
    VALUES (v_session, p_query, p_description, p_priority)
    RETURNING query_id INTO v_id;

    RETURN v_id;
END;
$$ LANGUAGE plpgsql;

-- Remove a disconnect query
CREATE OR REPLACE FUNCTION pdb_remove_disconnect_query(p_query_id INT)
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_deleted INT;
BEGIN
    DELETE FROM pdb_disconnect_queries WHERE query_id = p_query_id;
    GET DIAGNOSTICS v_deleted = ROW_COUNT;
    RETURN v_deleted > 0;
END;
$$ LANGUAGE plpgsql;

-- ============================================================================
-- Internal: Session Lifecycle (called by Bolt server C code)
-- ============================================================================

-- Register a new Bolt session.  The Bolt server calls it as its pool login,
-- before it switches to the role the session's credential proved: the
-- registry's functions are withheld from PUBLIC (below), since any role
-- could otherwise take over another session's row or forget its hooks.  It
-- runs as the registry's owner, and writes only the registry row and the
-- session's own pdb.session_id.
CREATE OR REPLACE FUNCTION _pdb_session_connect(
    p_session_id TEXT,
    p_client_ip  TEXT DEFAULT '',
    p_user_agent TEXT DEFAULT ''
) RETURNS VOID 
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    INSERT INTO pdb_sessions (session_id, client_ip, user_agent)
    VALUES (p_session_id, p_client_ip, p_user_agent)
    ON CONFLICT (session_id) DO UPDATE
        SET connected_at = now(), last_active = now(),
            client_ip = p_client_ip, user_agent = p_user_agent;

    -- Set session GUC for use in disconnect queries
    PERFORM set_config('pdb.session_id', p_session_id, false);
END;
$$ LANGUAGE plpgsql;

-- Forget a session: its registry row and its per-session hooks, and the
-- hooks of roles dropped since and of other clusters
-- (_pdb_disconnect_rows_sweep, _pdb_disconnect_foreign_sweep).  As the
-- registry's owner; called by the Bolt server as its pool login after it
-- returns from the session's role.
-- Withheld from PUBLIC with _pdb_session_connect.
CREATE OR REPLACE FUNCTION _pdb_session_forget(p_session_id TEXT)
RETURNS VOID
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    DELETE FROM pdb_disconnect_queries WHERE session_id = p_session_id;
    DELETE FROM pdb_sessions WHERE session_id = p_session_id;
    PERFORM _pdb_disconnect_rows_sweep();
    PERFORM _pdb_disconnect_foreign_sweep();
END;
$$ LANGUAGE plpgsql;

REVOKE EXECUTE ON FUNCTION _pdb_session_connect(TEXT, TEXT, TEXT) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION _pdb_session_forget(TEXT) FROM PUBLIC;

-- Execute all disconnect queries for a session.  It runs as the session's
-- role, and runs only the hooks that role registered in this cluster,
-- matched by the role's identifier and the cluster's stamp.
CREATE OR REPLACE FUNCTION _pdb_session_disconnect(p_session_id TEXT)
RETURNS INT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_query RECORD;
    v_count INT := 0;
    v_has_queries BOOLEAN;
    v_me OID := (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = current_user);
    v_stamp BIGINT := _pdb_cluster_stamp();
BEGIN
    -- Fast path: check if ANY disconnect queries exist for this session
    -- before doing expensive work. Most sessions have zero hooks.
    SELECT EXISTS (
        SELECT 1 FROM pdb_disconnect_queries d
        WHERE d.enabled = true
          AND (d.session_id IS NULL OR d.session_id = p_session_id)
          AND d.registered_by::oid = v_me
          AND d.cluster_stamp = v_stamp
        LIMIT 1
    ) INTO v_has_queries;

    IF v_has_queries THEN
        -- Set session context so queries can reference it
        PERFORM set_config('pdb.session_id', p_session_id, false);

        -- Execute matching queries: global (session_id IS NULL) + per-session
        FOR v_query IN
            SELECT d.query_id, d.query_text
            FROM pdb_disconnect_queries d
            WHERE d.enabled = true
              AND (d.session_id IS NULL OR d.session_id = p_session_id)
              AND d.registered_by::oid = v_me
              AND d.cluster_stamp = v_stamp
            ORDER BY d.priority, d.query_id
        LOOP
            BEGIN
                EXECUTE v_query.query_text;
                v_count := v_count + 1;
            EXCEPTION
                WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
                WHEN OTHERS THEN
                RAISE WARNING 'Disconnect query #% failed: %', v_query.query_id, SQLERRM;
            END;
        END LOOP;

    END IF;

    -- The registry row and the per-session hooks go with
    -- _pdb_session_forget, which the caller runs as a role that may: the
    -- Bolt server as its pool login, after it leaves the session's role.
    RETURN v_count;
END;
$$ LANGUAGE plpgsql;

-- ============================================================================
-- Documentation
-- ============================================================================

COMMENT ON TABLE pdb_sessions IS
'Active Bolt session registry. Populated by the Bolt server on connect,
cleaned up on disconnect. Used for presence tracking and disconnect query dispatch.';

COMMENT ON TABLE pdb_disconnect_queries IS
'Registry of queries to execute when a Bolt session disconnects.
Global queries (session_id IS NULL) run on every disconnect.
Per-session queries run only when the registering session ends.
A query runs as the role that registered it, in that role''s sessions only,
and only in the cluster where it was registered (cluster_stamp): register
hooks again after pg_upgrade or a move to another cluster.  A role granted
write access writes only its own hooks; grant SELECT, INSERT, UPDATE and
DELETE, never TRIGGER.';

COMMENT ON FUNCTION pdb_on_disconnect(TEXT, TEXT, INT) IS
'Register a global disconnect query that runs when ANY session disconnects.
The query can reference current_setting(''pdb.session_id'') for the disconnecting session.

Example:
  SELECT pdb_on_disconnect(
    ''DELETE FROM app_locks WHERE holder = current_setting(''''pdb.session_id'''')'',
    ''Release locks on disconnect''
  );';

COMMENT ON FUNCTION pdb_on_session_disconnect(TEXT, TEXT, INT) IS
'Register a per-session disconnect query that runs only when the CURRENT session ends.
Requires an active Bolt connection (pdb.session_id must be set).

Example:
  SELECT pdb_on_session_disconnect(
    ''UPDATE users SET online = false WHERE id = 42'',
    ''Mark user offline''
  );';

