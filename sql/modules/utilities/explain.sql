-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0
--
-- explain.sql -- Query plans and profiles: EXPLAIN wrappers, plan readers, the EXPLAIN
-- log, the slow-query log and the Cypher linter.

-- ============================================================================

-- Index Utilization in Query Explain

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_explain_query(p_query TEXT)
RETURNS TABLE(plan_line TEXT)
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY EXECUTE 'EXPLAIN (FORMAT TEXT) ' || p_query;
END;
$$;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_explain_query(text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_explain_analyze_query(p_query TEXT)
RETURNS TABLE(plan_line TEXT)
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY EXECUTE 'EXPLAIN (ANALYZE, FORMAT TEXT) ' || p_query;
END;
$$;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_explain_analyze_query(text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_explain_json(p_query TEXT)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE v_result JSONB;
BEGIN
    EXECUTE 'EXPLAIN (FORMAT JSON) ' || p_query INTO v_result;
    RETURN v_result;
END;
$$;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_explain_json(text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_query_indexes_used(p_query TEXT)
RETURNS TABLE(index_name TEXT, index_type TEXT, scan_type TEXT)
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_line TEXT;
BEGIN
    FOR v_line IN EXECUTE 'EXPLAIN ' || p_query
    LOOP
        IF v_line LIKE '%Index Scan%' OR v_line LIKE '%Index Only Scan%' OR v_line LIKE '%Bitmap Index Scan%' THEN
            index_name := substring(v_line FROM 'using ([^ ]+)');
            scan_type := CASE
                WHEN v_line LIKE '%Index Only Scan%' THEN 'index_only'
                WHEN v_line LIKE '%Bitmap Index Scan%' THEN 'bitmap'
                ELSE 'index'
            END;
            index_type := CASE
                WHEN index_name LIKE '%gin%' OR index_name LIKE '%props%' THEN 'gin'
                WHEN index_name LIKE '%pkey%' THEN 'primary'
                ELSE 'btree'
            END;
            RETURN NEXT;
        END IF;
    END LOOP;
END;
$$;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_query_indexes_used(text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_query_cost(p_query TEXT)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE v_plan JSONB; v_top JSONB;
BEGIN
    EXECUTE 'EXPLAIN (FORMAT JSON) ' || p_query INTO v_plan;
    v_top := v_plan->0->'Plan';
    RETURN jsonb_build_object(
        'startup_cost', v_top->'Startup Cost',
        'total_cost', v_top->'Total Cost',
        'plan_rows', v_top->'Plan Rows',
        'plan_width', v_top->'Plan Width',
        'node_type', v_top->'Node Type'
    );
END;
$$;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_query_cost(text) FROM PUBLIC;

-- Comments
COMMENT ON FUNCTION pdb_explain_query(TEXT) IS 'Show query execution plan. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
COMMENT ON FUNCTION pdb_explain_analyze_query(TEXT) IS 'Show query plan with execution stats. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
COMMENT ON FUNCTION pdb_explain_json(TEXT) IS 'Get query plan as JSON. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
COMMENT ON FUNCTION pdb_query_indexes_used(TEXT) IS 'Show which indexes a query uses. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
COMMENT ON FUNCTION pdb_query_cost(TEXT) IS 'Get estimated cost metrics for a query. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';

-- ============================================================================

-- Query Output Introspection

-- ============================================================================

-- Get column names and types from a query
CREATE OR REPLACE FUNCTION pdb_query_columns(
    p_query TEXT
) RETURNS TABLE(column_name TEXT, column_type TEXT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_cursor REFCURSOR;
    v_rec RECORD;
BEGIN
    OPEN v_cursor FOR EXECUTE p_query || ' LIMIT 0';
    FOR i IN 0..1023 LOOP
        BEGIN
            column_name := (SELECT attname FROM pg_attribute
                           WHERE attrelid = (SELECT oid FROM pg_class WHERE relname = 'pg_cursors' LIMIT 0)
                           LIMIT 0);
        EXCEPTION
            WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
            WHEN OTHERS THEN
            EXIT;
        END;
    END LOOP;
    CLOSE v_cursor;

    -- Use a simpler approach: create temp view
    EXECUTE 'CREATE OR REPLACE TEMP VIEW _pdb_introspect AS ' || p_query || ' LIMIT 0';

    RETURN QUERY
    SELECT a.attname::text AS column_name,
           pg_catalog.format_type(a.atttypid, a.atttypmod)::text AS column_type
    FROM pg_attribute a
    JOIN pg_class c ON a.attrelid = c.oid
    WHERE c.relname = '_pdb_introspect'
      AND a.attnum > 0
      AND NOT a.attisdropped
    ORDER BY a.attnum;

    EXECUTE 'DROP VIEW IF EXISTS _pdb_introspect';
END;
$$ LANGUAGE plpgsql;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_query_columns(text) FROM PUBLIC;

-- Estimate row count for a query using EXPLAIN
CREATE OR REPLACE FUNCTION pdb_query_estimate(
    p_query TEXT
) RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_plan JSONB;
    v_rows BIGINT;
BEGIN
    EXECUTE 'EXPLAIN (FORMAT JSON) ' || p_query INTO v_plan;
    v_rows := (v_plan->0->'Plan'->>'Plan Rows')::bigint;
    RETURN v_rows;
END;
$$ LANGUAGE plpgsql;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_query_estimate(text) FROM PUBLIC;

COMMENT ON FUNCTION pdb_query_columns(TEXT) IS 'Get column names and types from a query. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
COMMENT ON FUNCTION pdb_query_estimate(TEXT) IS 'Estimate row count for a query using EXPLAIN. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';

-- ============================================================================

-- Query Profiling with Timing

-- ============================================================================

-- Profile a query with timing breakdown
CREATE OR REPLACE FUNCTION pdb_query_profile(
    p_query TEXT
) RETURNS TABLE(
    stage TEXT,
    elapsed_ms DOUBLE PRECISION,
    rows_affected BIGINT,
    details JSONB
) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_start TIMESTAMPTZ;
    v_plan_end TIMESTAMPTZ;
    v_exec_end TIMESTAMPTZ;
    v_plan JSONB;
    v_rows BIGINT;
BEGIN
    -- Planning phase
    v_start := clock_timestamp();
    EXECUTE 'EXPLAIN (FORMAT JSON) ' || p_query INTO v_plan;
    v_plan_end := clock_timestamp();

    stage := 'planning';
    elapsed_ms := extract(epoch from (v_plan_end - v_start)) * 1000;
    rows_affected := 0;
    details := jsonb_build_object(
        'estimated_rows', (v_plan->0->'Plan'->>'Plan Rows')::bigint,
        'estimated_cost', _pdb_float_jsonb((v_plan->0->'Plan'->>'Total Cost')::double precision)
    );
    RETURN NEXT;

    -- Execution phase
    v_start := clock_timestamp();
    EXECUTE p_query;
    v_exec_end := clock_timestamp();
    GET DIAGNOSTICS v_rows = ROW_COUNT;

    stage := 'execution';
    elapsed_ms := extract(epoch from (v_exec_end - v_start)) * 1000;
    rows_affected := v_rows;
    details := jsonb_build_object('node_type', v_plan->0->'Plan'->>'Node Type');
    RETURN NEXT;

    -- Total
    stage := 'total';
    elapsed_ms := extract(epoch from (v_exec_end - v_plan_end)) * 1000 +
                  extract(epoch from (v_plan_end - v_start)) * 1000;
    rows_affected := v_rows;
    details := '{}'::jsonb;
    RETURN NEXT;
END;
$$ LANGUAGE plpgsql;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_query_profile(text) FROM PUBLIC;

-- Profile with EXPLAIN ANALYZE output
CREATE OR REPLACE FUNCTION pdb_query_explain(
    p_query TEXT,
    p_analyze BOOLEAN DEFAULT FALSE
) RETURNS TABLE(explain_line TEXT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_analyze THEN
        RETURN QUERY EXECUTE 'EXPLAIN (ANALYZE, BUFFERS, TIMING) ' || p_query;
    ELSE
        RETURN QUERY EXECUTE 'EXPLAIN (VERBOSE, COSTS) ' || p_query;
    END IF;
END;
$$ LANGUAGE plpgsql;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_query_explain(text, boolean) FROM PUBLIC;

COMMENT ON FUNCTION pdb_query_profile(TEXT) IS 'Profile a query with planning/execution timing breakdown. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
COMMENT ON FUNCTION pdb_query_explain(TEXT, BOOLEAN) IS 'Get EXPLAIN output for a query. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';

-- ============================================================================

-- Query Plan with Column Names

-- ============================================================================

-- Get query plan with annotated column names
CREATE OR REPLACE FUNCTION pdb_explain_columns(
    p_query TEXT
) RETURNS TABLE(plan_node TEXT, output_columns TEXT[], estimated_rows BIGINT, total_cost DOUBLE PRECISION) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_plan JSONB;
BEGIN
    EXECUTE 'EXPLAIN (FORMAT JSON, VERBOSE) ' || p_query INTO v_plan;

    RETURN QUERY
    WITH RECURSIVE plan_nodes AS (
        SELECT v_plan->0->'Plan' AS node, 0 AS depth
        UNION ALL
        SELECT child, pn.depth + 1
        FROM plan_nodes pn,
             jsonb_array_elements(pn.node->'Plans') AS child
        WHERE pn.node->'Plans' IS NOT NULL
    )
    SELECT (repeat('  ', pn.depth) || (pn.node->>'Node Type'))::text AS plan_node,
           ARRAY(SELECT jsonb_array_elements_text(COALESCE(pn.node->'Output', '[]'::jsonb)))::text[] AS output_columns,
           (pn.node->>'Plan Rows')::bigint AS estimated_rows,
           (pn.node->>'Total Cost')::double precision AS total_cost
    FROM plan_nodes pn;
END;
$$ LANGUAGE plpgsql;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_explain_columns(text) FROM PUBLIC;

-- Get just the output columns of a query
CREATE OR REPLACE FUNCTION pdb_plan_columns(
    p_query TEXT
) RETURNS TEXT[] 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_plan JSONB;
BEGIN
    EXECUTE 'EXPLAIN (FORMAT JSON, VERBOSE) ' || p_query INTO v_plan;
    RETURN ARRAY(SELECT jsonb_array_elements_text(COALESCE(v_plan->0->'Plan'->'Output', '[]'::jsonb)));
END;
$$ LANGUAGE plpgsql;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_plan_columns(text) FROM PUBLIC;

COMMENT ON FUNCTION pdb_explain_columns(TEXT) IS 'Get query plan with output column names per node. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
COMMENT ON FUNCTION pdb_plan_columns(TEXT) IS 'Get output columns of a query from its plan. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';

-- ============================================================================

-- EXPLAIN ANALYZE Logger

-- ============================================================================

CREATE TABLE IF NOT EXISTS pdb_explain_log (
    log_id SERIAL PRIMARY KEY,
    query_text TEXT NOT NULL,
    plan_json JSONB,
    plan_text TEXT,
    execution_time_ms NUMERIC,
    logged_at TIMESTAMPTZ DEFAULT now(),
    notes TEXT DEFAULT ''
);

CREATE OR REPLACE FUNCTION pdb_explain_log_query(p_query TEXT, p_notes TEXT DEFAULT '')
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_plan JSONB;
    v_plan_text TEXT := '';
    v_row RECORD;
    v_exec_time NUMERIC;
BEGIN
    FOR v_row IN EXECUTE 'EXPLAIN (FORMAT JSON) ' || p_query LOOP
        v_plan := v_row."QUERY PLAN";
    END LOOP;

    v_exec_time := (v_plan->0->'Plan'->>'Total Cost')::numeric;

    INSERT INTO pdb_explain_log(query_text, plan_json, execution_time_ms, notes)
    VALUES (p_query, v_plan, v_exec_time, p_notes);

    RETURN v_plan;
END;
$$ LANGUAGE plpgsql;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_explain_log_query(text, text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_explain_recent(p_limit INTEGER DEFAULT 10)
RETURNS TABLE(log_id INTEGER, query_text TEXT, execution_time_ms NUMERIC, logged_at TIMESTAMPTZ, notes TEXT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT l.log_id, left(l.query_text, 200), l.execution_time_ms, l.logged_at, l.notes
    FROM pdb_explain_log l
    ORDER BY l.logged_at DESC
    LIMIT p_limit;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_explain_slow_queries(p_threshold_ms NUMERIC DEFAULT 100)
RETURNS TABLE(log_id INTEGER, query_text TEXT, execution_time_ms NUMERIC, logged_at TIMESTAMPTZ) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT l.log_id, left(l.query_text, 200), l.execution_time_ms, l.logged_at
    FROM pdb_explain_log l
    WHERE l.execution_time_ms > p_threshold_ms
    ORDER BY l.execution_time_ms DESC;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_explain_log_query(TEXT, TEXT) IS 'Log EXPLAIN plan for a query. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
COMMENT ON FUNCTION pdb_explain_recent(INTEGER) IS 'Show recent explain log entries.';
COMMENT ON FUNCTION pdb_explain_slow_queries(NUMERIC) IS 'Find slow queries from explain log.';

-- ============================================================================

-- Query Profiling / DB Hits Counter

-- ============================================================================

CREATE TABLE IF NOT EXISTS pdb_query_profile (
    profile_id SERIAL PRIMARY KEY,
    query_text TEXT NOT NULL,
    total_rows BIGINT DEFAULT 0,
    seq_scans_before BIGINT DEFAULT 0,
    seq_scans_after BIGINT DEFAULT 0,
    idx_scans_before BIGINT DEFAULT 0,
    idx_scans_after BIGINT DEFAULT 0,
    blocks_hit_before BIGINT DEFAULT 0,
    blocks_hit_after BIGINT DEFAULT 0,
    blocks_read_before BIGINT DEFAULT 0,
    blocks_read_after BIGINT DEFAULT 0,
    execution_ms NUMERIC DEFAULT 0,
    profiled_at TIMESTAMPTZ DEFAULT now()
);


-- ============================================================================

-- Execution Time Percentages in Query Plans

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_plan_with_percentages(p_query TEXT)
RETURNS TABLE(node_type TEXT, total_cost NUMERIC, pct_of_total NUMERIC, rows_estimate NUMERIC, startup_cost NUMERIC) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_plan JSONB;
    v_row RECORD;
    v_total NUMERIC;
BEGIN
    FOR v_row IN EXECUTE 'EXPLAIN (FORMAT JSON) ' || p_query LOOP
        v_plan := v_row."QUERY PLAN";
    END LOOP;

    v_total := GREATEST((v_plan->0->'Plan'->>'Total Cost')::numeric, 0.001);

    RETURN QUERY
    WITH RECURSIVE plan_nodes AS (
        SELECT
            v_plan->0->'Plan' AS node,
            0 AS depth
        UNION ALL
        SELECT
            jsonb_array_elements(pn.node->'Plans'),
            pn.depth + 1
        FROM plan_nodes pn
        WHERE pn.node ? 'Plans'
    )
    SELECT
        (pn.node->>'Node Type')::text,
        (pn.node->>'Total Cost')::numeric,
        round((pn.node->>'Total Cost')::numeric / v_total * 100, 1),
        (pn.node->>'Plan Rows')::numeric,
        (pn.node->>'Startup Cost')::numeric
    FROM plan_nodes pn;
END;
$$ LANGUAGE plpgsql;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_plan_with_percentages(text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_plan_bottleneck(p_query TEXT)
RETURNS TABLE(node_type TEXT, total_cost NUMERIC, pct_of_total NUMERIC) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT pp.node_type, pp.total_cost, pp.pct_of_total
    FROM pdb_plan_with_percentages(p_query) pp
    ORDER BY pp.total_cost DESC
    LIMIT 3;
END;
$$ LANGUAGE plpgsql;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_plan_bottleneck(text) FROM PUBLIC;

COMMENT ON FUNCTION pdb_plan_with_percentages(TEXT) IS 'Show query plan nodes with cost percentages. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
COMMENT ON FUNCTION pdb_plan_bottleneck(TEXT) IS 'Find top 3 most expensive plan nodes. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';

-- ============================================================================

-- Query Optimization Details

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_plan_details(p_query TEXT)
RETURNS TABLE(detail_key TEXT, detail_value TEXT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_plan JSONB;
    v_row RECORD;
    v_node JSONB;
BEGIN
    FOR v_row IN EXECUTE 'EXPLAIN (FORMAT JSON) ' || p_query LOOP
        v_plan := v_row."QUERY PLAN";
    END LOOP;

    v_node := v_plan->0->'Plan';

    detail_key := 'node_type'; detail_value := v_node->>'Node Type'; RETURN NEXT;
    detail_key := 'total_cost'; detail_value := v_node->>'Total Cost'; RETURN NEXT;
    detail_key := 'startup_cost'; detail_value := v_node->>'Startup Cost'; RETURN NEXT;
    detail_key := 'plan_rows'; detail_value := v_node->>'Plan Rows'; RETURN NEXT;
    detail_key := 'plan_width'; detail_value := v_node->>'Plan Width'; RETURN NEXT;

    IF v_node ? 'Index Name' THEN
        detail_key := 'index_used'; detail_value := v_node->>'Index Name'; RETURN NEXT;
    END IF;
    IF v_node ? 'Index Cond' THEN
        detail_key := 'index_cond'; detail_value := v_node->>'Index Cond'; RETURN NEXT;
    END IF;
    IF v_node ? 'Filter' THEN
        detail_key := 'filter'; detail_value := v_node->>'Filter'; RETURN NEXT;
    END IF;
    IF v_node ? 'Hash Cond' THEN
        detail_key := 'hash_cond'; detail_value := v_node->>'Hash Cond'; RETURN NEXT;
    END IF;
    IF v_node ? 'Join Type' THEN
        detail_key := 'join_type'; detail_value := v_node->>'Join Type'; RETURN NEXT;
    END IF;
END;
$$ LANGUAGE plpgsql;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_plan_details(text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_plan_index_usage(p_query TEXT)
RETURNS TABLE(scan_type TEXT, index_name TEXT, cost NUMERIC) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_plan JSONB;
    v_row RECORD;
BEGIN
    FOR v_row IN EXECUTE 'EXPLAIN (FORMAT JSON) ' || p_query LOOP
        v_plan := v_row."QUERY PLAN";
    END LOOP;

    RETURN QUERY
    WITH RECURSIVE plan_nodes AS (
        SELECT v_plan->0->'Plan' AS node
        UNION ALL
        SELECT jsonb_array_elements(pn.node->'Plans')
        FROM plan_nodes pn WHERE pn.node ? 'Plans'
    )
    SELECT
        (pn.node->>'Node Type')::text AS scan_type,
        COALESCE(pn.node->>'Index Name', '')::text AS index_name,
        (pn.node->>'Total Cost')::numeric AS cost
    FROM plan_nodes pn
    WHERE pn.node->>'Node Type' LIKE '%Scan%';
END;
$$ LANGUAGE plpgsql;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_plan_index_usage(text) FROM PUBLIC;

COMMENT ON FUNCTION pdb_plan_details(TEXT) IS 'Show detailed query optimization decisions. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
COMMENT ON FUNCTION pdb_plan_index_usage(TEXT) IS 'Show index usage in query plan. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';

-- ============================================================================

-- EXPLAIN Plan Readability Tools

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_explain_readable(p_query TEXT)
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_plan JSONB;
    v_row RECORD;
    v_result TEXT := '';
    v_total NUMERIC;
BEGIN
    FOR v_row IN EXECUTE 'EXPLAIN (FORMAT JSON) ' || p_query LOOP
        v_plan := v_row."QUERY PLAN";
    END LOOP;
    v_total := GREATEST((v_plan->0->'Plan'->>'Total Cost')::numeric, 0.001);

    WITH RECURSIVE plan_nodes AS (
        SELECT v_plan->0->'Plan' AS node, 0 AS depth
        UNION ALL
        SELECT jsonb_array_elements(pn.node->'Plans'), pn.depth + 1
        FROM plan_nodes pn WHERE pn.node ? 'Plans'
    )
    SELECT string_agg(
        repeat('  ', pn.depth) || '-> ' || (pn.node->>'Node Type') ||
        ' (cost=' || (pn.node->>'Total Cost') ||
        ', rows=' || (pn.node->>'Plan Rows') ||
        ', ' || round((pn.node->>'Total Cost')::numeric / v_total * 100, 0) || '%)',
        E'\n' ORDER BY pn.depth
    ) INTO v_result
    FROM plan_nodes pn;
    RETURN COALESCE(v_result, 'Empty plan');
END;
$$ LANGUAGE plpgsql;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_explain_readable(text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_explain_warnings(p_query TEXT)
RETURNS TABLE(warning_type TEXT, detail TEXT, severity TEXT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_plan JSONB;
    v_row RECORD;
    v_node JSONB;
BEGIN
    FOR v_row IN EXECUTE 'EXPLAIN (FORMAT JSON) ' || p_query LOOP
        v_plan := v_row."QUERY PLAN";
    END LOOP;
    FOR v_node IN
        WITH RECURSIVE pn AS (
            SELECT v_plan->0->'Plan' AS node
            UNION ALL
            SELECT jsonb_array_elements(p.node->'Plans') FROM pn p WHERE p.node ? 'Plans'
        )
        SELECT pn.node FROM pn WHERE pn.node->>'Node Type' = 'Seq Scan'
    LOOP
        IF (v_node->>'Plan Rows')::numeric > 1000 THEN
            warning_type := 'SEQ_SCAN';
            detail := 'Sequential scan on ' || COALESCE(v_node->>'Relation Name', 'unknown') || ' (' || (v_node->>'Plan Rows') || ' rows)';
            severity := 'WARNING';
            RETURN NEXT;
        END IF;
    END LOOP;
    IF (v_plan->0->'Plan'->>'Total Cost')::numeric > 10000 THEN
        warning_type := 'HIGH_COST';
        detail := 'Total cost ' || (v_plan->0->'Plan'->>'Total Cost') || ' exceeds threshold';
        severity := 'WARNING';
        RETURN NEXT;
    END IF;
END;
$$ LANGUAGE plpgsql;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_explain_warnings(text) FROM PUBLIC;

COMMENT ON FUNCTION pdb_explain_readable(TEXT) IS 'Human-readable EXPLAIN output with cost percentages. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
COMMENT ON FUNCTION pdb_explain_warnings(TEXT) IS 'Detect potential issues in query plan (seq scans, high cost). Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';

-- ============================================================================

-- Unsatisfiable Predicate Detection

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_predicate_satisfiable(p_conditions JSONB)
RETURNS TABLE(satisfiable BOOLEAN, reason TEXT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_cond JSONB;
    v_field TEXT;
    v_op TEXT;
    v_val JSONB;
    v_mins JSONB := '{}'::jsonb;
    v_maxs JSONB := '{}'::jsonb;
    v_eqs JSONB := '{}'::jsonb;
    v_neqs JSONB := '{}'::jsonb;
BEGIN
    PERFORM pdb_json_require(p_conditions, 'array', 'p_conditions');
    FOR v_cond IN SELECT jsonb_array_elements(p_conditions) LOOP
        v_field := v_cond->>'field';
        v_op := v_cond->>'op';
        v_val := v_cond->'value';

        CASE v_op
            WHEN '=' THEN
                IF v_eqs ? v_field AND v_eqs->v_field != v_val THEN
                    satisfiable := FALSE;
                    reason := 'Contradictory equality on ' || v_field || ': ' || (v_eqs->v_field)::text || ' vs ' || v_val::text;
                    RETURN NEXT; RETURN;
                END IF;
                v_eqs := jsonb_set(v_eqs, ARRAY[v_field], v_val);
            WHEN '!=' THEN
                IF v_eqs ? v_field AND v_eqs->v_field = v_val THEN
                    satisfiable := FALSE;
                    reason := v_field || ' cannot be both = and != ' || v_val::text;
                    RETURN NEXT; RETURN;
                END IF;
            WHEN '>' THEN
                v_mins := jsonb_set(v_mins, ARRAY[v_field], v_val);
            WHEN '<' THEN
                v_maxs := jsonb_set(v_maxs, ARRAY[v_field], v_val);
            ELSE NULL;
        END CASE;
    END LOOP;

    -- Check min > max contradictions
    FOR v_field IN SELECT jsonb_object_keys(v_mins) INTERSECT SELECT jsonb_object_keys(v_maxs) LOOP
        IF (v_mins->>v_field)::numeric >= (v_maxs->>v_field)::numeric THEN
            satisfiable := FALSE;
            reason := 'Contradictory range on ' || v_field || ': > ' || (v_mins->>v_field) || ' AND < ' || (v_maxs->>v_field);
            RETURN NEXT; RETURN;
        END IF;
    END LOOP;

    satisfiable := TRUE; reason := 'OK'; RETURN NEXT;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

COMMENT ON FUNCTION pdb_predicate_satisfiable(JSONB) IS 'Check if a set of predicates can be simultaneously satisfied.';

-- ============================================================================

-- Query Stage Profiling

-- ============================================================================

-- pdb_query_profile table already exists with columns:
-- profile_id, query_text, total_rows, seq/idx scans, blocks, execution_ms, profiled_at

CREATE OR REPLACE FUNCTION pdb_profile_query(p_query TEXT)
RETURNS TABLE(stage TEXT, duration_ms DOUBLE PRECISION, details JSONB) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_start TIMESTAMPTZ;
    v_parse_end TIMESTAMPTZ;
    v_plan_end TIMESTAMPTZ;
    v_exec_end TIMESTAMPTZ;
    v_profile_id BIGINT;
BEGIN
    -- Parse stage
    v_start := clock_timestamp();
    BEGIN
        EXECUTE 'EXPLAIN ' || p_query;
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN
        NULL;
    END;
    v_parse_end := clock_timestamp();

    -- Plan stage (EXPLAIN without ANALYZE)
    BEGIN
        EXECUTE 'EXPLAIN (FORMAT JSON) ' || p_query;
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN
        NULL;
    END;
    v_plan_end := clock_timestamp();

    -- Execute stage
    BEGIN
        EXECUTE p_query;
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN
        NULL;
    END;
    v_exec_end := clock_timestamp();

    RETURN QUERY
    SELECT 'parse'::text, EXTRACT(EPOCH FROM (v_parse_end - v_start)) * 1000,
           jsonb_build_object('stage', 'parse')
    UNION ALL
    SELECT 'plan'::text, EXTRACT(EPOCH FROM (v_plan_end - v_parse_end)) * 1000,
           jsonb_build_object('stage', 'plan')
    UNION ALL
    SELECT 'execute'::text, EXTRACT(EPOCH FROM (v_exec_end - v_plan_end)) * 1000,
           jsonb_build_object('stage', 'execute');
END;
$$ LANGUAGE plpgsql;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_profile_query(text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_profile_history(p_limit INTEGER DEFAULT 10)
RETURNS TABLE(profile_id INTEGER, query_text TEXT, execution_ms NUMERIC, profiled_at TIMESTAMPTZ) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT p.profile_id, p.query_text, p.execution_ms, p.profiled_at
    FROM pdb_query_profile p
    ORDER BY p.profiled_at DESC
    LIMIT p_limit;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_profile_query(TEXT) IS 'Profile query execution by stage (parse, plan, execute). Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
COMMENT ON FUNCTION pdb_profile_history(INTEGER) IS 'View recent query profiles.';

-- Register C function for Cypher linter
CREATE OR REPLACE FUNCTION pdb_cypher_lint(query TEXT) RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_cypher_lint' LANGUAGE C STRICT;

-- Slow query log functions
CREATE OR REPLACE FUNCTION pdb_slow_query_clear()
RETURNS BIGINT LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE v_count BIGINT;
BEGIN
    SELECT COUNT(*) INTO v_count FROM pdb_query_log;
    DELETE FROM pdb_query_log;
    RETURN v_count;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_slow_query_log(p_limit INTEGER DEFAULT 100)
RETURNS SETOF JSONB LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT jsonb_build_object(
        'id', log_id,
        'query', query_text,
        'elapsed_ms', _pdb_float_jsonb(elapsed_ms),
        'rows', rows_affected,
        'status', status,
        'logged_at', logged_at
    )
    FROM pdb_query_log
    ORDER BY elapsed_ms DESC
    LIMIT p_limit;
END;
$$;
