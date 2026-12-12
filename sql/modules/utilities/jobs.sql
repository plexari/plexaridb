-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0
--
-- jobs.sql -- Long-running operations: progress records for imports and exports.

-- ============================================================================

-- Export/Import Progress Tracking

-- ============================================================================

CREATE TABLE IF NOT EXISTS pdb_operation_progress (
    operation_id BIGSERIAL PRIMARY KEY,
    operation_type TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'running',
    total_items BIGINT DEFAULT 0,
    processed_items BIGINT DEFAULT 0,
    started_at TIMESTAMPTZ DEFAULT now(),
    updated_at TIMESTAMPTZ DEFAULT now(),
    completed_at TIMESTAMPTZ,
    details JSONB DEFAULT '{}'::jsonb
);

CREATE OR REPLACE FUNCTION pdb_operation_start(p_type TEXT, p_total BIGINT DEFAULT 0, p_details JSONB DEFAULT '{}'::jsonb)
RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_id BIGINT;
BEGIN
    PERFORM pdb_json_require(p_details, 'object', 'p_details');
    INSERT INTO pdb_operation_progress(operation_type, total_items, details)
    VALUES (p_type, p_total, p_details)
    RETURNING operation_id INTO v_id;
    RETURN v_id;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_operation_update(p_id BIGINT, p_processed BIGINT)
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    UPDATE pdb_operation_progress
    SET processed_items = p_processed, updated_at = now()
    WHERE operation_id = p_id AND status = 'running';
    RETURN FOUND;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_operation_complete(p_id BIGINT, p_status TEXT DEFAULT 'completed')
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    UPDATE pdb_operation_progress
    SET status = p_status, completed_at = now(), updated_at = now()
    WHERE operation_id = p_id;
    RETURN FOUND;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_operation_progress(p_id BIGINT)
RETURNS TABLE(operation_id BIGINT, operation_type TEXT, status TEXT, total_items BIGINT,
              processed_items BIGINT, pct_complete NUMERIC, elapsed_secs NUMERIC, started_at TIMESTAMPTZ) 
              SET search_path = plexaridb, pg_catalog, pg_temp
              AS $$
BEGIN
    RETURN QUERY
    SELECT o.operation_id, o.operation_type, o.status, o.total_items, o.processed_items,
           CASE WHEN o.total_items > 0 THEN ROUND((o.processed_items::numeric / o.total_items) * 100, 1) ELSE 0 END,
           ROUND(EXTRACT(EPOCH FROM (COALESCE(o.completed_at, now()) - o.started_at))::numeric, 1),
           o.started_at
    FROM pdb_operation_progress o
    WHERE o.operation_id = p_id;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_operation_start(TEXT, BIGINT, JSONB) IS 'Start tracking a long-running operation.';
COMMENT ON FUNCTION pdb_operation_update(BIGINT, BIGINT) IS 'Update operation progress count.';
COMMENT ON FUNCTION pdb_operation_complete(BIGINT, TEXT) IS 'Mark operation as completed.';
COMMENT ON FUNCTION pdb_operation_progress(BIGINT) IS 'Get operation progress with percentage and elapsed time.';
