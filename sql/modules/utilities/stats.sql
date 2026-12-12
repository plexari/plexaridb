-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0
--
-- stats.sql -- Graph statistics: counts, approximate aggregates, histograms, metrics,
-- downsampling, partitions and storage sizes.

-- ============================================================================

-- Connection Statistics

-- Track active connections, peak concurrency, and connection history
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_connection_status()
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result JSONB;
BEGIN
    SELECT jsonb_build_object(
        'current', jsonb_build_object(
            'active', count(*) FILTER (WHERE state = 'active'),
            'idle', count(*) FILTER (WHERE state = 'idle'),
            'idle_in_transaction', count(*) FILTER (WHERE state = 'idle in transaction'),
            'total', count(*),
            'max_connections', current_setting('max_connections')::int,
            'utilization_pct', ROUND(count(*)::numeric / GREATEST(current_setting('max_connections')::int, 1) * 100, 1)
        ),
        'by_user', (
            SELECT COALESCE(jsonb_object_agg(u, c), '{}'::jsonb)
            FROM (SELECT usename::text AS u, count(*)::int AS c FROM pg_stat_activity WHERE backend_type = 'client backend' GROUP BY usename) sub
        ),
        'by_database', (
            SELECT COALESCE(jsonb_object_agg(d, c), '{}'::jsonb)
            FROM (SELECT datname::text AS d, count(*)::int AS c FROM pg_stat_activity WHERE backend_type = 'client backend' GROUP BY datname) sub
        ),
        'longest_running', (
            SELECT COALESCE(jsonb_agg(jsonb_build_object(
                'pid', pid,
                'user', usename,
                'duration', EXTRACT(EPOCH FROM now() - query_start)::int,
                'state', state,
                'query_preview', left(query, 80)
            )), '[]'::jsonb)
            FROM (
                SELECT pid, usename, query_start, state, query
                FROM pg_stat_activity
                WHERE state = 'active' AND pid != pg_backend_pid()
                ORDER BY query_start ASC NULLS LAST
                LIMIT 5
            ) sub
        )
    ) INTO v_result
    FROM pg_stat_activity
    WHERE backend_type = 'client backend';

    RETURN v_result;
END;
$$;

COMMENT ON FUNCTION pdb_connection_status() IS
'Get comprehensive connection status: current counts, per-user/database breakdown, longest running queries.

Examples:
  SELECT pdb_connection_status();
';

-- ============================================================================

-- LTTB Downsampling Algorithm

-- Largest Triangle Three Buckets for time-series data reduction
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_downsample_lttb(
    p_query TEXT,
    p_x_col TEXT DEFAULT 'x',
    p_y_col TEXT DEFAULT 'y',
    p_threshold INT DEFAULT 100
)
RETURNS TABLE(x DOUBLE PRECISION, y DOUBLE PRECISION, bucket INT)
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_data DOUBLE PRECISION[][];
    v_count INT;
    v_bucket_size DOUBLE PRECISION;
    v_a_x DOUBLE PRECISION;
    v_a_y DOUBLE PRECISION;
    v_max_area DOUBLE PRECISION;
    v_area DOUBLE PRECISION;
    v_avg_x DOUBLE PRECISION;
    v_avg_y DOUBLE PRECISION;
    v_best_idx INT;
    v_start INT;
    v_end INT;
    v_avg_count INT;
    v_bucket_idx INT := 0;
    v_rec RECORD;
    v_idx INT := 0;
BEGIN
    -- Load data into array
    EXECUTE format(
        'SELECT array_agg(ARRAY[%I::double precision, %I::double precision] ORDER BY %I)
         FROM (%s) sub',
        p_x_col, p_y_col, p_x_col, p_query
    ) INTO v_data;

    IF v_data IS NULL THEN RETURN; END IF;

    v_count := array_length(v_data, 1);

    -- If fewer points than threshold, return all
    IF v_count <= p_threshold THEN
        FOR v_idx IN 1..v_count LOOP
            x := v_data[v_idx][1];
            y := v_data[v_idx][2];
            bucket := v_idx;
            RETURN NEXT;
        END LOOP;
        RETURN;
    END IF;

    v_bucket_size := (v_count - 2)::double precision / (p_threshold - 2);

    -- Always include first point
    x := v_data[1][1];
    y := v_data[1][2];
    bucket := 0;
    RETURN NEXT;

    v_a_x := v_data[1][1];
    v_a_y := v_data[1][2];

    FOR v_bucket_idx IN 1..(p_threshold - 2) LOOP
        -- Calculate average point for next bucket
        v_start := FLOOR((v_bucket_idx) * v_bucket_size)::int + 2;
        v_end := LEAST(FLOOR((v_bucket_idx + 1) * v_bucket_size)::int + 2, v_count);

        v_avg_x := 0;
        v_avg_y := 0;
        v_avg_count := 0;
        FOR v_idx IN v_start..v_end LOOP
            v_avg_x := v_avg_x + v_data[v_idx][1];
            v_avg_y := v_avg_y + v_data[v_idx][2];
            v_avg_count := v_avg_count + 1;
        END LOOP;
        IF v_avg_count > 0 THEN
            v_avg_x := v_avg_x / v_avg_count;
            v_avg_y := v_avg_y / v_avg_count;
        END IF;

        -- Find point in current bucket with max triangle area
        v_start := FLOOR((v_bucket_idx - 1) * v_bucket_size)::int + 2;
        v_end := LEAST(FLOOR(v_bucket_idx * v_bucket_size)::int + 2, v_count);

        v_max_area := -1;
        v_best_idx := v_start;

        FOR v_idx IN v_start..v_end LOOP
            v_area := abs(
                (v_a_x - v_avg_x) * (v_data[v_idx][2] - v_a_y) -
                (v_a_x - v_data[v_idx][1]) * (v_avg_y - v_a_y)
            ) * 0.5;
            IF v_area > v_max_area THEN
                v_max_area := v_area;
                v_best_idx := v_idx;
            END IF;
        END LOOP;

        x := v_data[v_best_idx][1];
        y := v_data[v_best_idx][2];
        bucket := v_bucket_idx;
        RETURN NEXT;

        v_a_x := v_data[v_best_idx][1];
        v_a_y := v_data[v_best_idx][2];
    END LOOP;

    -- Always include last point
    x := v_data[v_count][1];
    y := v_data[v_count][2];
    bucket := p_threshold - 1;
    RETURN NEXT;
END;
$$;

COMMENT ON FUNCTION pdb_downsample_lttb(TEXT, TEXT, TEXT, INT) IS
'Downsample time-series data using the Largest Triangle Three Buckets (LTTB) algorithm.
Preserves visual shape while reducing point count.

Parameters:
  p_query: SQL query returning the data to downsample
  p_x_col: X-axis column name (default: x)
  p_y_col: Y-axis column name (default: y)
  p_threshold: Target number of output points (default: 100)

Examples:
  SELECT * FROM pdb_downsample_lttb(''SELECT ts AS x, value AS y FROM metrics'', ''x'', ''y'', 50);
  SELECT * FROM pdb_downsample_lttb(''SELECT epoch AS x, temperature AS y FROM readings ORDER BY epoch'');

Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_downsample_lttb(text, text, text, integer) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_downsample_minmax(
    p_query TEXT,
    p_x_col TEXT DEFAULT 'x',
    p_y_col TEXT DEFAULT 'y',
    p_buckets INT DEFAULT 100
)
RETURNS TABLE(x_min DOUBLE PRECISION, x_max DOUBLE PRECISION, y_min DOUBLE PRECISION, y_max DOUBLE PRECISION, bucket INT)
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY EXECUTE format(
        'WITH numbered AS (
            SELECT %I::double precision AS xv, %I::double precision AS yv,
                   ntile($1) OVER (ORDER BY %I) AS bkt
            FROM (%s) sub
        )
        SELECT min(xv), max(xv), min(yv), max(yv), bkt
        FROM numbered
        GROUP BY bkt
        ORDER BY bkt',
        p_x_col, p_y_col, p_x_col, p_query
    ) USING p_buckets;
END;
$$;

COMMENT ON FUNCTION pdb_downsample_minmax(TEXT, TEXT, TEXT, INT) IS
'Downsample data using min-max bucketing. Returns min/max of x and y per bucket.

Parameters:
  p_query: SQL query returning the data
  p_x_col: X-axis column (default: x)
  p_y_col: Y-axis column (default: y)
  p_buckets: Number of buckets (default: 100)

Examples:
  SELECT * FROM pdb_downsample_minmax(''SELECT ts AS x, value AS y FROM metrics'', ''x'', ''y'', 50);

Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_downsample_minmax(text, text, text, integer) FROM PUBLIC;

-- ============================================================================

-- MEDIAN Aggregate Function

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_median(p_table TEXT, p_property TEXT, p_type TEXT DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_median FLOAT;
    v_count BIGINT;
    v_sql TEXT;
BEGIN
    IF p_table IN ('nodes', 'pdb_nodes') THEN
        v_sql := format(
            'SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY (properties->>%L)::FLOAT), count(*) FROM plexaridb._pdb_scope_nodes() WHERE properties ? %L AND ((%L IS NULL) OR node_type = %L)',
            p_property, p_property, p_type, p_type
        );
    ELSIF p_table IN ('edges', 'pdb_edges') THEN
        v_sql := format(
            'SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY (properties->>%L)::FLOAT), count(*) FROM plexaridb._pdb_scope_edges() WHERE properties ? %L AND ((%L IS NULL) OR edge_type = %L)',
            p_property, p_property, p_type, p_type
        );
    ELSE
        RETURN jsonb_build_object('error', 'table must be nodes or edges');
    END IF;

    EXECUTE v_sql INTO v_median, v_count;

    RETURN jsonb_build_object('median', _pdb_float_jsonb(v_median), 'count', v_count, 'property', p_property);
END;
$$;

CREATE OR REPLACE FUNCTION pdb_percentile(p_table TEXT, p_property TEXT, p_percentile FLOAT DEFAULT 0.5, p_type TEXT DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result FLOAT;
    v_count BIGINT;
    v_sql TEXT;
BEGIN
    IF p_percentile < 0 OR p_percentile > 1 THEN
        RETURN jsonb_build_object('error', 'percentile must be between 0 and 1');
    END IF;

    IF p_table IN ('nodes', 'pdb_nodes') THEN
        v_sql := format(
            'SELECT percentile_cont(%s) WITHIN GROUP (ORDER BY (properties->>%L)::FLOAT), count(*) FROM plexaridb._pdb_scope_nodes() WHERE properties ? %L AND ((%L IS NULL) OR node_type = %L)',
            p_percentile, p_property, p_property, p_type, p_type
        );
    ELSIF p_table IN ('edges', 'pdb_edges') THEN
        v_sql := format(
            'SELECT percentile_cont(%s) WITHIN GROUP (ORDER BY (properties->>%L)::FLOAT), count(*) FROM plexaridb._pdb_scope_edges() WHERE properties ? %L AND ((%L IS NULL) OR edge_type = %L)',
            p_percentile, p_property, p_property, p_type, p_type
        );
    ELSE
        RETURN jsonb_build_object('error', 'table must be nodes or edges');
    END IF;

    EXECUTE v_sql INTO v_result, v_count;

    RETURN jsonb_build_object('percentile', _pdb_float_jsonb(p_percentile), 'value', _pdb_float_jsonb(v_result), 'count', v_count, 'property', p_property);
END;
$$;

COMMENT ON FUNCTION pdb_median(TEXT, TEXT, TEXT) IS
'Calculate the median of a numeric JSONB property.

Examples:
  SELECT pdb_median(''pdb_nodes'', ''age'');
  SELECT pdb_median(''pdb_nodes'', ''salary'', ''Employee'');
';

COMMENT ON FUNCTION pdb_percentile(TEXT, TEXT, FLOAT, TEXT) IS
'Calculate any percentile of a numeric JSONB property.

Examples:
  SELECT pdb_percentile(''pdb_nodes'', ''age'', 0.75);
  SELECT pdb_percentile(''pdb_nodes'', ''score'', 0.95, ''Student'');
';

-- ============================================================================

-- Approximate Aggregations

-- ============================================================================

-- Approximate count distinct using hash-based estimation
CREATE OR REPLACE FUNCTION pdb_approx_count_distinct(
    p_query TEXT
) RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_count BIGINT;
BEGIN
    EXECUTE 'SELECT count(DISTINCT hashtext(row_to_json(t)::text)) FROM (' || p_query || ') t' INTO v_count;
    RETURN v_count;
END;
$$ LANGUAGE plpgsql;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_approx_count_distinct(text) FROM PUBLIC;

-- Approximate percentile using ordered sampling
CREATE OR REPLACE FUNCTION pdb_approx_percentile(
    p_query TEXT,
    p_column TEXT,
    p_percentile DOUBLE PRECISION DEFAULT 0.5
) RETURNS DOUBLE PRECISION 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result DOUBLE PRECISION;
BEGIN
    EXECUTE format(
        'SELECT percentile_cont(%s) WITHIN GROUP (ORDER BY (%s)::double precision) FROM (%s) t',
        p_percentile, p_column, p_query
    ) INTO v_result;
    RETURN v_result;
END;
$$ LANGUAGE plpgsql;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_approx_percentile(text, text, double precision) FROM PUBLIC;

-- Top-K frequent values
CREATE OR REPLACE FUNCTION pdb_approx_top_k(
    p_query TEXT,
    p_column TEXT,
    p_k INTEGER DEFAULT 10
) RETURNS TABLE(value TEXT, freq BIGINT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY EXECUTE format(
        'SELECT (%s)::text AS value, count(*) AS freq FROM (%s) t GROUP BY 1 ORDER BY 2 DESC LIMIT %s',
        p_column, p_query, p_k
    );
END;
$$ LANGUAGE plpgsql;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_approx_top_k(text, text, integer) FROM PUBLIC;

-- Histogram with equal-width buckets
CREATE OR REPLACE FUNCTION pdb_histogram(
    p_query TEXT,
    p_column TEXT,
    p_buckets INTEGER DEFAULT 10
) RETURNS TABLE(bucket_min DOUBLE PRECISION, bucket_max DOUBLE PRECISION, bucket_count BIGINT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_min DOUBLE PRECISION;
    v_max DOUBLE PRECISION;
    v_width DOUBLE PRECISION;
BEGIN
    EXECUTE format(
        'SELECT min((%s)::double precision), max((%s)::double precision) FROM (%s) t',
        p_column, p_column, p_query
    ) INTO v_min, v_max;

    IF v_min IS NULL OR v_max IS NULL OR v_min = v_max THEN
        bucket_min := v_min;
        bucket_max := v_max;
        EXECUTE format('SELECT count(*) FROM (%s) t', p_query) INTO bucket_count;
        RETURN NEXT;
        RETURN;
    END IF;

    v_width := (v_max - v_min) / p_buckets;

    RETURN QUERY EXECUTE format(
        'SELECT (floor(((%s)::double precision - %s) / %s) * %s + %s) AS bucket_min,
                (floor(((%s)::double precision - %s) / %s) * %s + %s + %s) AS bucket_max,
                count(*) AS bucket_count
         FROM (%s) t
         GROUP BY floor(((%s)::double precision - %s) / %s)
         ORDER BY 1',
        p_column, v_min, v_width, v_width, v_min,
        p_column, v_min, v_width, v_width, v_min, v_width,
        p_query,
        p_column, v_min, v_width
    );
END;
$$ LANGUAGE plpgsql;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_histogram(text, text, integer) FROM PUBLIC;

-- Summary statistics for a numeric column
CREATE OR REPLACE FUNCTION pdb_stats_summary(
    p_query TEXT,
    p_column TEXT
) RETURNS TABLE(
    stat_count BIGINT,
    stat_min DOUBLE PRECISION,
    stat_max DOUBLE PRECISION,
    stat_avg DOUBLE PRECISION,
    stat_stddev DOUBLE PRECISION,
    stat_median DOUBLE PRECISION
) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY EXECUTE format(
        'SELECT count(*)::bigint,
                min((%s)::double precision),
                max((%s)::double precision),
                avg((%s)::double precision),
                stddev((%s)::double precision),
                percentile_cont(0.5) WITHIN GROUP (ORDER BY (%s)::double precision)
         FROM (%s) t',
        p_column, p_column, p_column, p_column, p_column, p_query
    );
END;
$$ LANGUAGE plpgsql;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_stats_summary(text, text) FROM PUBLIC;

COMMENT ON FUNCTION pdb_approx_count_distinct(TEXT) IS 'Approximate count distinct using hash-based estimation. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
COMMENT ON FUNCTION pdb_approx_percentile(TEXT, TEXT, DOUBLE PRECISION) IS 'Approximate percentile of a numeric column. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
COMMENT ON FUNCTION pdb_approx_top_k(TEXT, TEXT, INTEGER) IS 'Top-K most frequent values in a column. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
COMMENT ON FUNCTION pdb_histogram(TEXT, TEXT, INTEGER) IS 'Equal-width histogram of a numeric column. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
COMMENT ON FUNCTION pdb_stats_summary(TEXT, TEXT) IS 'Summary statistics (count, min, max, avg, stddev, median). Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';

-- ============================================================================

-- Graph Database Metrics

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_metrics()
RETURNS TABLE(metric_name TEXT, metric_value NUMERIC, unit TEXT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- Node count
    RETURN QUERY SELECT 'nodes_total'::text, count(*)::numeric, 'count'::text FROM plexaridb._pdb_scope_nodes();

    -- Edge count
    RETURN QUERY SELECT 'edges_total'::text, count(*)::numeric, 'count'::text FROM plexaridb._pdb_scope_edges();

    -- Node types
    RETURN QUERY SELECT 'node_types'::text, count(DISTINCT node_type)::numeric, 'count'::text FROM plexaridb._pdb_scope_nodes();

    -- Edge types
    RETURN QUERY SELECT 'edge_types'::text, count(DISTINCT edge_type)::numeric, 'count'::text FROM plexaridb._pdb_scope_edges();

    -- Database size
    RETURN QUERY SELECT 'db_size_bytes'::text, pg_database_size(current_database())::numeric, 'bytes'::text;

    -- Nodes table size
    RETURN QUERY SELECT 'nodes_size_bytes'::text,
        pg_total_relation_size('pdb_nodes')::numeric, 'bytes'::text;

    -- Edges table size
    RETURN QUERY SELECT 'edges_size_bytes'::text,
        pg_total_relation_size('pdb_edges')::numeric, 'bytes'::text;

    -- Active connections
    RETURN QUERY SELECT 'active_connections'::text,
        count(*)::numeric, 'count'::text
        FROM pg_stat_activity WHERE state = 'active';

    -- Cache hit ratio
    RETURN QUERY SELECT 'cache_hit_ratio'::text,
        CASE WHEN sum(blks_hit) + sum(blks_read) > 0 THEN
            round(sum(blks_hit)::numeric / (sum(blks_hit) + sum(blks_read))::numeric * 100, 2)
        ELSE 100 END,
        'percent'::text
        FROM pg_stat_database WHERE datname = current_database();
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_metrics_json()
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result JSONB := '{}'::jsonb;
    v_rec RECORD;
BEGIN
    FOR v_rec IN SELECT * FROM pdb_metrics() LOOP
        v_result := jsonb_set(v_result, ARRAY[v_rec.metric_name],
            jsonb_build_object('value', v_rec.metric_value, 'unit', v_rec.unit));
    END LOOP;
    RETURN v_result;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_metrics() IS 'Get all graph database metrics as rows.';
COMMENT ON FUNCTION pdb_metrics_json() IS 'Get all metrics as a JSONB object.';

-- =============================================================================

-- Graph-Aware Table Partitioning Helpers

-- =============================================================================

CREATE OR REPLACE FUNCTION pdb_list_partitions(p_parent TEXT)
RETURNS TABLE(partition_name TEXT, partition_expr TEXT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT c.relname::text, pg_get_expr(c.relpartbound, c.oid)
    FROM pg_class c
    JOIN pg_inherits i ON c.oid = i.inhrelid
    JOIN pg_class p ON i.inhparent = p.oid
    WHERE p.relname = p_parent AND p.relnamespace = 'plexaridb'::regnamespace
    ORDER BY c.relname;
END;
$$ LANGUAGE plpgsql;
COMMENT ON FUNCTION pdb_list_partitions(TEXT) IS 'List partitions of a partitioned table.';

-- =============================================================================

-- Count with Deduplication

-- =============================================================================

CREATE OR REPLACE FUNCTION pdb_count_distinct_nodes(p_label TEXT DEFAULT NULL)
RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_count BIGINT;
BEGIN
    IF p_label IS NULL THEN
        SELECT count(DISTINCT node_id) INTO v_count FROM pdb_nodes;
    ELSE
        SELECT count(DISTINCT node_id) INTO v_count FROM pdb_nodes WHERE node_type = p_label;
    END IF;
    RETURN v_count;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_count_distinct_edges(p_type TEXT DEFAULT NULL)
RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_count BIGINT;
BEGIN
    IF p_type IS NULL THEN
        SELECT count(DISTINCT edge_id) INTO v_count FROM plexaridb._pdb_scope_edges();
    ELSE
        SELECT count(DISTINCT edge_id) INTO v_count FROM plexaridb._pdb_scope_edges() WHERE edge_type = p_type;
    END IF;
    RETURN v_count;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_count_distinct_property(p_table TEXT, p_property TEXT)
RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_count BIGINT;
BEGIN
    EXECUTE format('SELECT count(DISTINCT properties->>%L) FROM %I', p_property, p_table) INTO v_count;
    RETURN v_count;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_count_distinct_nodes(TEXT) IS 'Count distinct nodes, optionally filtered by label.';
COMMENT ON FUNCTION pdb_count_distinct_edges(TEXT) IS 'Count distinct edges, optionally filtered by type.';
COMMENT ON FUNCTION pdb_count_distinct_property(TEXT, TEXT) IS 'Count distinct values of a property in a table.';

-- pdb_vector_partitions — list vector index partitions
CREATE OR REPLACE FUNCTION pdb_vector_partitions()
RETURNS TABLE(partition_set text, partition_strategy text,
              partition_count integer, dims integer, metric text,
              index_type text, total_inserted bigint, created_at timestamp)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY SELECT v.partition_set, v.partition_strategy,
           v.partition_count, v.dims, v.metric,
           v.index_type, v.total_inserted, v.created_at
    FROM pdb_vector_partitions v ORDER BY v.partition_set;
END;
$$;
