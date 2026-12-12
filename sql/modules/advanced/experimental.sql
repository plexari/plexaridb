-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Timezone Conversion — Index-Friendly Date Range Queries
--
-- Applying AT TIME ZONE to a stored column expression wraps the column in a
-- function call, defeating B-tree index pushdown. For example:
--   WHERE datetime(n.created_at).timezone('UTC') < datetime('2024-01-01')
-- generates:
--   WHERE (properties->>'created_at')::timestamptz AT TIME ZONE 'UTC' < ...
-- which cannot use a B-tree index on (properties->>'created_at'). These
-- functions convert the comparison bound instead of the column.
--
-- Solution: Provide index-friendly datetime range query functions that
-- convert the comparison value instead of the column, preserving index use.
-- Also provide an audit function to detect this pattern in existing queries.
-- ============================================================================

-- Index-friendly datetime range filter for nodes.
-- Instead of converting the stored value (which defeats index), converts
-- the comparison bound to match the stored format.
CREATE OR REPLACE FUNCTION pdb_datetime_range(
    p_property TEXT,
    p_from TEXT DEFAULT NULL,
    p_to TEXT DEFAULT NULL,
    p_timezone TEXT DEFAULT NULL,
    p_options JSONB DEFAULT '{}'::jsonb
)
RETURNS TABLE(node_id BIGINT, node_type TEXT, property_value TEXT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_schema TEXT;
    v_query TEXT;
    v_conditions TEXT := '';
    v_from_adjusted TEXT;
    v_to_adjusted TEXT;
    v_graph_id INT;
    v_node_type TEXT;
BEGIN
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY['graph_id', 'node_type']);
    v_schema := 'plexaridb';
    v_graph_id := COALESCE((p_options->>'graph_id')::int, 1);
    v_node_type := p_options->>'node_type';

    -- Key insight: instead of converting every row's property value,
    -- convert the comparison bounds to the stored timezone.
    -- This allows PostgreSQL to use the B-tree index on properties->>'prop'.
    IF p_timezone IS NOT NULL AND p_from IS NOT NULL THEN
        -- Convert the bound value to match stored format
        EXECUTE format(
            'SELECT (%L::timestamptz AT TIME ZONE %L)::text',
            p_from, p_timezone
        ) INTO v_from_adjusted;
    ELSE
        v_from_adjusted := p_from;
    END IF;

    IF p_timezone IS NOT NULL AND p_to IS NOT NULL THEN
        EXECUTE format(
            'SELECT (%L::timestamptz AT TIME ZONE %L)::text',
            p_to, p_timezone
        ) INTO v_to_adjusted;
    ELSE
        v_to_adjusted := p_to;
    END IF;

    -- Build index-friendly query: compare properties->>'prop' directly
    -- (no function wrapping on the column side)
    IF v_from_adjusted IS NOT NULL THEN
        v_conditions := v_conditions || format(
            ' AND n.properties->>%L >= %L',
            p_property, v_from_adjusted
        );
    END IF;

    IF v_to_adjusted IS NOT NULL THEN
        v_conditions := v_conditions || format(
            ' AND n.properties->>%L < %L',
            p_property, v_to_adjusted
        );
    END IF;

    v_query := format(
        'SELECT n.node_id, n.node_type, n.properties->>%L '
        'FROM %I.pdb_nodes n '
        'WHERE pdb_node_in_graph_id(n.node_id, %s) %s %s',
        p_property,
        v_schema,
        v_graph_id,
        v_conditions,
        CASE WHEN v_node_type IS NOT NULL
            THEN format('AND n.node_type = %L', v_node_type)
            ELSE ''
        END
    );

    RETURN QUERY EXECUTE v_query;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_datetime_range(TEXT, TEXT, TEXT, TEXT, JSONB) IS
'Index-friendly datetime range query that avoids timezone conversion on the column.

Instead of: WHERE (properties->>''ts'')::timestamptz AT TIME ZONE ''UTC'' < ...
Does:        WHERE properties->>''ts'' < (bound AT TIME ZONE stored_tz)

This preserves B-tree index use on the JSONB property.

Example:
  -- Find events between dates (index-friendly)
  SELECT * FROM pdb_datetime_range(''created_at'',
    ''2024-01-01'', ''2024-06-01'', ''UTC'');

  -- Filter by node type too
  SELECT * FROM pdb_datetime_range(''timestamp'',
    ''2024-01-01'', NULL, ''America/New_York'',
    ''{"node_type": "Event"}'');
';

-- Audit function: check if a property has an index that could be used
-- for range queries, and warn about timezone patterns that defeat it.
CREATE OR REPLACE FUNCTION pdb_datetime_index_audit(
    p_property TEXT DEFAULT NULL,
    p_options JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_schema TEXT;
    v_indexes JSONB;
    v_property_indexes JSONB;
    v_recommendations JSONB := '[]'::jsonb;
    v_has_btree BOOLEAN := false;
    v_has_gin BOOLEAN := false;
BEGIN
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY[]::text[]);
    v_schema := 'plexaridb';

    -- Find all indexes on pdb_nodes
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'name', indexname,
        'definition', indexdef
    )), '[]'::jsonb)
    INTO v_indexes
    FROM pg_indexes
    WHERE schemaname = v_schema
      AND tablename = 'pdb_nodes';

    -- Check for property-specific indexes
    IF p_property IS NOT NULL THEN
        SELECT COALESCE(jsonb_agg(jsonb_build_object(
            'name', indexname,
            'definition', indexdef
        )), '[]'::jsonb)
        INTO v_property_indexes
        FROM pg_indexes
        WHERE schemaname = v_schema
          AND tablename = 'pdb_nodes'
          AND indexdef LIKE '%' || p_property || '%';

        -- Check index types
        SELECT EXISTS(
            SELECT 1 FROM pg_indexes
            WHERE schemaname = v_schema
              AND tablename = 'pdb_nodes'
              AND indexdef LIKE '%btree%'
              AND indexdef LIKE '%' || p_property || '%'
        ) INTO v_has_btree;

        SELECT EXISTS(
            SELECT 1 FROM pg_indexes
            WHERE schemaname = v_schema
              AND tablename = 'pdb_nodes'
              AND indexdef LIKE '%gin%'
        ) INTO v_has_gin;

        -- Generate recommendations
        IF NOT v_has_btree AND p_property IS NOT NULL THEN
            v_recommendations := v_recommendations || jsonb_build_array(
                format('CREATE INDEX ON %I.pdb_nodes ((properties->>''%s'')) WHERE properties ? ''%s''',
                    v_schema, p_property, p_property)
            );
        END IF;

        IF v_has_btree THEN
            v_recommendations := v_recommendations || jsonb_build_array(
                'B-tree index exists. Use pdb_datetime_range() for timezone-safe queries that preserve index use.'
            );
        END IF;
    END IF;

    v_recommendations := v_recommendations || jsonb_build_array(
        'AVOID: (properties->>''prop'')::timestamptz AT TIME ZONE ''tz'' — defeats index',
        'USE: pdb_datetime_range(''prop'', from, to, ''tz'') — converts bounds instead of column',
        'USE: properties->>''prop'' >= ''2024-01-01'' — direct string comparison uses index'
    );

    RETURN jsonb_build_object(
        'schema', v_schema,
        'property', p_property,
        'total_indexes', jsonb_array_length(v_indexes),
        'property_indexes', COALESCE(v_property_indexes, '[]'::jsonb),
        'has_btree', v_has_btree,
        'has_gin', v_has_gin,
        'recommendations', v_recommendations
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_datetime_index_audit(TEXT, JSONB) IS
'Audit indexes for datetime properties and recommend index-friendly query patterns.

Detects whether B-tree or GIN indexes exist for a given property and
provides recommendations to avoid the timezone-conversion index miss pattern.

Example:
  SELECT pdb_datetime_index_audit(''created_at'');
';

-- Helper: create a B-tree expression index for a datetime property.
CREATE OR REPLACE FUNCTION pdb_datetime_create_index(
    p_property TEXT,
    p_options JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_schema TEXT;
    v_index_name TEXT;
    v_sql TEXT;
BEGIN
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY[]::text[]);
    -- pdb_nodes is served by the graph store: no index can be built on it.
    RAISE EXCEPTION 'pdb_datetime_create_index: node property indexes are not supported: pdb_nodes is served by the graph store'
        USING ERRCODE = 'feature_not_supported',
              HINT = 'Register the property as a typed column with pdb_store_register_node_column() to read it from the store''s columns.';
    v_schema := 'plexaridb';
    v_index_name := 'idx_pdb_nodes_' || replace(p_property, '.', '_');

    -- Create B-tree expression index on the property
    v_sql := format(
        'CREATE INDEX IF NOT EXISTS %I ON %I.pdb_nodes ((properties->>%L))',
        v_index_name, v_schema, p_property
    );

    EXECUTE v_sql;

    RETURN jsonb_build_object(
        'status', 'created',
        'index_name', v_index_name,
        'property', p_property,
        'definition', v_sql,
        'usage_hint', format(
            'Use pdb_datetime_range(''%s'', from, to, tz) for timezone-safe queries that use this index',
            p_property
        )
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_datetime_create_index(TEXT, JSONB) IS
'Create a B-tree expression index on a JSONB property for efficient datetime range queries.

Example:
  SELECT pdb_datetime_create_index(''created_at'');
  -- Then use: SELECT * FROM pdb_datetime_range(''created_at'', ''2024-01-01'', ''2024-06-01'', ''UTC'');
';

-- ============================================================================
-- Change Log for Staleness Tracking
-- ============================================================================


-- See the identical ALTER in sql/extension/010_sql_functions.sql:
-- CREATE TABLE IF NOT EXISTS will not change an existing column default,
-- so this ALTER is what sets it on a table that already exists.
ALTER TABLE pdb_view_change_log
    ALTER COLUMN changed_at SET DEFAULT clock_timestamp();

CREATE INDEX IF NOT EXISTS idx_pdb_view_change_log_time
    ON pdb_view_change_log (changed_at);

-- Install triggers (AFTER, statement-level for low overhead)
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_trigger WHERE tgname = 'pdb_view_track_nodes'
    ) THEN
        CREATE TRIGGER pdb_view_track_nodes
            AFTER INSERT OR UPDATE OR DELETE ON pdb_nodes
            FOR EACH STATEMENT
            EXECUTE FUNCTION pdb_view_track_nodes_changes();
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_trigger WHERE tgname = 'pdb_view_track_edges'
    ) THEN
        CREATE TRIGGER pdb_view_track_edges
            AFTER INSERT OR UPDATE OR DELETE ON pdb_edges_topology
            FOR EACH STATEMENT
            EXECUTE FUNCTION pdb_view_track_edges_changes();
    END IF;
END;
$$;
-- ---------------------------------------------------------------------------
-- pdb_property_size_audit: Find nodes/edges with oversized properties
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_property_size_audit(
    p_graph_id INTEGER DEFAULT 1,
    p_threshold_mb NUMERIC DEFAULT 10,
    p_limit INTEGER DEFAULT 100
)
RETURNS TABLE(
    entity_type TEXT,
    entity_id BIGINT,
    labels TEXT,
    property_key TEXT,
    size_bytes BIGINT,
    size_mb NUMERIC
) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_threshold_bytes BIGINT := (p_threshold_mb * 1024 * 1024)::BIGINT;
BEGIN
    -- Check nodes
    RETURN QUERY
    SELECT
        'node'::TEXT AS entity_type,
        n.node_id AS entity_id,
        array_to_string(n.node_labels, ',') AS labels,
        k.key AS property_key,
        octet_length(n.properties::TEXT)::BIGINT AS size_bytes,
        ROUND(octet_length(n.properties::TEXT)::NUMERIC / (1024 * 1024), 2) AS size_mb
    FROM pdb_nodes n,
         LATERAL jsonb_each_text(n.properties) AS k(key, value)
    WHERE (p_graph_id IS NULL OR pdb_node_in_graph_id(n.node_id, p_graph_id))
      AND octet_length(k.value) > v_threshold_bytes
    ORDER BY octet_length(k.value) DESC
    LIMIT p_limit;

    -- Check edges
    RETURN QUERY
    SELECT
        'edge'::TEXT AS entity_type,
        e.edge_id AS entity_id,
        e.edge_type AS labels,
        k.key AS property_key,
        octet_length(e.properties::TEXT)::BIGINT AS size_bytes,
        ROUND(octet_length(e.properties::TEXT)::NUMERIC / (1024 * 1024), 2) AS size_mb
    FROM plexaridb._pdb_visible_edges() e,
         LATERAL jsonb_each_text(e.properties) AS k(key, value)
    WHERE (p_graph_id IS NULL OR pdb_edge_in_graph_id(e.edge_id, p_graph_id))
      AND octet_length(k.value) > v_threshold_bytes
    ORDER BY octet_length(k.value) DESC
    LIMIT p_limit;
END;
$$ LANGUAGE plpgsql STABLE;

-- ---------------------------------------------------------------------------
-- pdb_property_size_stats: Summary statistics for property sizes
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_property_size_stats(
    p_graph_id INTEGER DEFAULT 1
)
RETURNS TABLE(
    entity_type TEXT,
    total_count BIGINT,
    avg_property_bytes NUMERIC,
    max_property_bytes BIGINT,
    p95_property_bytes BIGINT,
    nodes_over_1mb BIGINT,
    nodes_over_10mb BIGINT,
    nodes_over_100mb BIGINT
) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- Node stats
    RETURN QUERY
    SELECT
        'node'::TEXT,
        COUNT(*)::BIGINT,
        ROUND(AVG(octet_length(n.properties::TEXT))::NUMERIC, 0),
        MAX(octet_length(n.properties::TEXT))::BIGINT,
        (PERCENTILE_CONT(0.95) WITHIN GROUP (ORDER BY octet_length(n.properties::TEXT)))::BIGINT,
        COUNT(*) FILTER (WHERE octet_length(n.properties::TEXT) > 1048576)::BIGINT,
        COUNT(*) FILTER (WHERE octet_length(n.properties::TEXT) > 10485760)::BIGINT,
        COUNT(*) FILTER (WHERE octet_length(n.properties::TEXT) > 104857600)::BIGINT
    FROM pdb_nodes n
    WHERE (p_graph_id IS NULL OR pdb_node_in_graph_id(n.node_id, p_graph_id));

    -- Edge stats
    RETURN QUERY
    SELECT
        'edge'::TEXT,
        COUNT(*)::BIGINT,
        ROUND(AVG(octet_length(e.properties::TEXT))::NUMERIC, 0),
        MAX(octet_length(e.properties::TEXT))::BIGINT,
        (PERCENTILE_CONT(0.95) WITHIN GROUP (ORDER BY octet_length(e.properties::TEXT)))::BIGINT,
        COUNT(*) FILTER (WHERE octet_length(e.properties::TEXT) > 1048576)::BIGINT,
        COUNT(*) FILTER (WHERE octet_length(e.properties::TEXT) > 10485760)::BIGINT,
        COUNT(*) FILTER (WHERE octet_length(e.properties::TEXT) > 104857600)::BIGINT
    FROM plexaridb._pdb_visible_edges() e
    WHERE (p_graph_id IS NULL OR pdb_edge_in_graph_id(e.edge_id, p_graph_id));
END;
$$ LANGUAGE plpgsql STABLE;

-- ---------------------------------------------------------------------------
-- pdb_property_size_check: Check a specific node's property sizes
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_property_size_check(
    p_node_id BIGINT,
    p_graph_id INTEGER DEFAULT 1
)
RETURNS TABLE(
    property_key TEXT,
    value_type TEXT,
    size_bytes BIGINT,
    size_mb NUMERIC,
    exceeds_limit BOOLEAN
) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_limit_mb INTEGER;
BEGIN
    -- Get current GUC limit
    BEGIN
        v_limit_mb := current_setting('plexaridb.cypher_max_datum_size_mb')::INTEGER;
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN
        v_limit_mb := 256;
    END;

    RETURN QUERY
    SELECT
        k.key AS property_key,
        jsonb_typeof(n.properties -> k.key) AS value_type,
        octet_length(k.value)::BIGINT AS size_bytes,
        ROUND(octet_length(k.value)::NUMERIC / (1024 * 1024), 2) AS size_mb,
        octet_length(k.value) > (v_limit_mb * 1024 * 1024) AS exceeds_limit
    FROM pdb_nodes n,
         LATERAL jsonb_each_text(n.properties) AS k(key, value)
    WHERE pdb_node_in_graph_id(n.node_id, p_graph_id)
      AND n.node_id = p_node_id
    ORDER BY octet_length(k.value) DESC;
END;
$$ LANGUAGE plpgsql STABLE;

-- ---------------------------------------------------------------------------
-- pdb_property_truncate: Truncate oversized properties to safe length
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_property_truncate(
    p_node_id BIGINT,
    p_property_key TEXT,
    p_max_bytes INTEGER DEFAULT 1048576,
    p_graph_id INTEGER DEFAULT 1,
    p_dry_run BOOLEAN DEFAULT TRUE
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_current_size INTEGER;
    v_props JSONB;
    v_value TEXT;
    v_result JSONB;
BEGIN
    SELECT properties INTO v_props
    FROM pdb_nodes
    WHERE graph_id = p_graph_id AND node_id = p_node_id;

    IF v_props IS NULL THEN
        RETURN jsonb_build_object('error', 'node not found');
    END IF;

    v_value := v_props ->> p_property_key;
    IF v_value IS NULL THEN
        RETURN jsonb_build_object('error', 'property not found');
    END IF;

    v_current_size := octet_length(v_value);

    IF v_current_size <= p_max_bytes THEN
        RETURN jsonb_build_object(
            'status', 'ok',
            'message', 'property already within limit',
            'size_bytes', v_current_size
        );
    END IF;

    IF p_dry_run THEN
        RETURN jsonb_build_object(
            'status', 'would_truncate',
            'current_bytes', v_current_size,
            'target_bytes', p_max_bytes,
            'bytes_to_remove', v_current_size - p_max_bytes
        );
    END IF;

    -- Actually truncate
    UPDATE pdb_nodes
    SET properties = properties || jsonb_build_object(
        p_property_key, left(v_value, p_max_bytes)
    )
    WHERE graph_id = p_graph_id AND node_id = p_node_id;

    RETURN jsonb_build_object(
        'status', 'truncated',
        'old_bytes', v_current_size,
        'new_bytes', p_max_bytes,
        'node_id', p_node_id,
        'property', p_property_key
    );
END;
$$ LANGUAGE plpgsql;

-- ---------------------------------------------------------------------------
-- pdb_datum_size_config: Show current out-of-memory (OOM) protection configuration
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_datum_size_config()
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_max_datum_mb INTEGER;
    v_max_memory_mb INTEGER;
    v_max_result_rows INTEGER;
BEGIN
    BEGIN
        v_max_datum_mb := current_setting('plexaridb.cypher_max_datum_size_mb')::INTEGER;
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN
        v_max_datum_mb := -1;
    END;

    BEGIN
        v_max_memory_mb := current_setting('plexaridb.max_memory_mb')::INTEGER;
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN
        v_max_memory_mb := -1;
    END;

    BEGIN
        v_max_result_rows := current_setting('plexaridb.cypher_max_result_rows')::INTEGER;
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN
        v_max_result_rows := -1;
    END;

    RETURN jsonb_build_object(
        'cypher_max_datum_size_mb', v_max_datum_mb,
        'max_memory_mb', v_max_memory_mb,
        'cypher_max_result_rows', v_max_result_rows,
        'protection_layers', jsonb_build_array(
            jsonb_build_object(
                'layer', 'per_datum_size',
                'guc', 'plexaridb.cypher_max_datum_size_mb',
                'current', v_max_datum_mb,
                'unit', 'MB',
                'description', 'Maximum size of a single JSONB property value. '
                    || 'Checked during row copy, aggregation, and string extraction. '
                    || 'Prevents OOM from individual large documents.'
            ),
            jsonb_build_object(
                'layer', 'total_memory',
                'guc', 'plexaridb.max_memory_mb',
                'current', v_max_memory_mb,
                'unit', 'MB',
                'description', 'Total memory budget for query execution. '
                    || 'Checked every 1024 rows added. '
                    || 'Prevents OOM from result set accumulation.'
            ),
            jsonb_build_object(
                'layer', 'result_rows',
                'guc', 'plexaridb.cypher_max_result_rows',
                'current', v_max_result_rows,
                'unit', 'rows',
                'description', 'Maximum rows per intermediate result set. '
                    || 'Prevents combinatorial explosion from UNWIND/Cartesian products.'
            )
        ),
        'recommendation', CASE
            WHEN v_max_datum_mb = 0 THEN
                'WARNING: Per-datum size limit is disabled (0). '
                || 'Large documents could trigger OOM. '
                || 'SET plexaridb.cypher_max_datum_size_mb = 256;'
            WHEN v_max_datum_mb > 512 THEN
                'Large datum limit (' || v_max_datum_mb || ' MB). '
                || 'Ensure adequate server memory.'
            ELSE 'Configuration looks safe.'
        END
    );
END;
$$ LANGUAGE plpgsql STABLE;

-- ---------------------------------------------------------------------------
-- Ranking Integrity: Audit and validation for graph ranking algorithms
--
-- These keep personalized PageRank and the other ranking algorithms from
-- returning node IDs that are not present in the graph.
--
-- C-level guards behind this feature:
--   1. personalized_pagerank: degree counting excludes dangling edges
--      (edges where one endpoint is not in pdb_nodes). Counted, they would
--      inflate degrees and leak probability mass during power iteration,
--      producing inaccurate scores.
--   2. simrank: get_neighbors skips edges with -1 endpoint indices,
--      preventing out-of-bounds memory access when dangling edges exist.
--
-- SQL-level functions below provide audit/validation tools.

-- =============================================================================
-- pdb_ranking_audit(): Check graph integrity for ranking algorithms
-- =============================================================================
-- Returns issues that could affect ranking accuracy:
--   - Dangling edges (from_node or to_node not in pdb_nodes)
--   - Orphan nodes (nodes with zero edges)
--   - Self-loops (may inflate self-scores)
-- Returns: (issue_type TEXT, detail TEXT, count BIGINT)
CREATE OR REPLACE FUNCTION pdb_ranking_audit()
RETURNS TABLE(issue_type TEXT, detail TEXT, count BIGINT)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- An integrity check must see every relationship; for a caller row
    -- security restricts, a hidden end would read as a violation.
    PERFORM plexaridb._pdb_scope_refuse_restricted('pdb_ranking_audit');
    -- Dangling edges: from_node not in node set
    RETURN QUERY
    SELECT 'dangling_edge_from'::TEXT,
           'Edges where from_node is not in pdb_nodes'::TEXT,
           COALESCE(cnt, 0)
    FROM (
        SELECT COUNT(*) AS cnt
        FROM pdb_edges e
        WHERE NOT EXISTS (
            SELECT 1 FROM pdb_nodes n WHERE n.node_id = e.from_node
        )
    ) sub;

    -- Dangling edges: to_node not in node set
    RETURN QUERY
    SELECT 'dangling_edge_to'::TEXT,
           'Edges where to_node is not in pdb_nodes'::TEXT,
           COALESCE(cnt, 0)
    FROM (
        SELECT COUNT(*) AS cnt
        FROM pdb_edges e
        WHERE NOT EXISTS (
            SELECT 1 FROM pdb_nodes n WHERE n.node_id = e.to_node
        )
    ) sub;

    -- Orphan nodes (no edges)
    RETURN QUERY
    SELECT 'orphan_nodes'::TEXT,
           'Nodes with no incident edges (will have zero ranking score)'::TEXT,
           COALESCE(cnt, 0)
    FROM (
        SELECT COUNT(*) AS cnt
        FROM pdb_nodes n
        WHERE NOT EXISTS (
            SELECT 1 FROM pdb_edges e
            WHERE e.from_node = n.node_id OR e.to_node = n.node_id
        )
    ) sub;

    -- Self-loops
    RETURN QUERY
    SELECT 'self_loops'::TEXT,
           'Edges where from_node = to_node (may inflate self-scores in ranking)'::TEXT,
           COALESCE(cnt, 0)
    FROM (
        SELECT COUNT(*) AS cnt
        FROM pdb_edges
        WHERE from_node = to_node
    ) sub;
END;
$$;

-- =============================================================================
-- pdb_personalized_pagerank_safe(): Validated wrapper for personalized pagerank
-- =============================================================================
-- Same interface as pdb_personalized_pagerank but guarantees all returned
-- node_ids exist in pdb_nodes. Also renormalizes scores after filtering.
CREATE OR REPLACE FUNCTION pdb_personalized_pagerank_safe(
    p_source_id BIGINT,
    p_damping DOUBLE PRECISION DEFAULT 0.85,
    p_max_iterations INTEGER DEFAULT 50,
    p_tolerance DOUBLE PRECISION DEFAULT 0.0001,
    p_top_k INTEGER DEFAULT 10
)
RETURNS TABLE(node_id BIGINT, score DOUBLE PRECISION)
LANGUAGE sql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- The inner call's scores for nodes that exist, renormalized to sum to 1.
    WITH raw AS (
        SELECT r.node_id AS nid, r.score AS raw_score
        FROM pdb_personalized_pagerank(p_source_id, p_damping, p_max_iterations, p_tolerance, p_top_k * 2) r
        WHERE EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = r.node_id)
    ), total AS (
        SELECT sum(raw_score) AS t FROM raw
    )
    SELECT raw.nid, raw.raw_score / total.t
    FROM raw, total
    WHERE total.t > 0
    ORDER BY raw.raw_score DESC
    LIMIT p_top_k;
$$;

-- =============================================================================
-- pdb_random_walk_restart_safe(): Validated wrapper for random walk with restart
-- =============================================================================
CREATE OR REPLACE FUNCTION pdb_random_walk_restart_safe(
    p_source_id BIGINT,
    p_num_steps INTEGER DEFAULT 10000,
    p_restart_prob DOUBLE PRECISION DEFAULT 0.15,
    p_top_k INTEGER DEFAULT 10
)
RETURNS TABLE(node_id BIGINT, score DOUBLE PRECISION)
LANGUAGE sql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- The inner call's scores for nodes that exist, renormalized to sum to 1.
    WITH raw AS (
        SELECT r.node_id AS nid, r.score AS raw_score
        FROM pdb_random_walk_restart(p_source_id, p_num_steps, p_restart_prob, p_top_k * 2) r
        WHERE EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = r.node_id)
    ), total AS (
        SELECT sum(raw_score) AS t FROM raw
    )
    SELECT raw.nid, raw.raw_score / total.t
    FROM raw, total
    WHERE total.t > 0
    ORDER BY raw.raw_score DESC
    LIMIT p_top_k;
$$;

-- =============================================================================
-- pdb_ranking_dangling_edges(): List specific dangling edges for cleanup
-- =============================================================================
CREATE OR REPLACE FUNCTION pdb_ranking_dangling_edges(p_limit INTEGER DEFAULT 100)
RETURNS TABLE(eid BIGINT, from_nd BIGINT, to_nd BIGINT,
              from_exists BOOLEAN, to_exists BOOLEAN)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- A hidden end would look dangling: refuse for a restricted caller.
    PERFORM plexaridb._pdb_scope_refuse_restricted('pdb_ranking_dangling_edges');
    RETURN QUERY
    SELECT e.edge_id, e.from_node, e.to_node,
           EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = e.from_node) AS from_exists,
           EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = e.to_node) AS to_exists
    FROM pdb_edges e
    WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = e.from_node)
       OR NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = e.to_node)
    LIMIT p_limit;
END;
$$;

-- =============================================================================
-- pdb_ranking_cleanup_dangling(): Remove dangling edges from the graph
-- =============================================================================
CREATE OR REPLACE FUNCTION pdb_ranking_cleanup_dangling()
RETURNS TABLE(removed_count BIGINT)
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    cnt BIGINT;
BEGIN
    -- A hidden end would look dangling: refuse for a restricted caller.
    PERFORM plexaridb._pdb_scope_refuse_restricted('pdb_ranking_cleanup_dangling');
    DELETE FROM pdb_edges e
    WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = e.from_node)
       OR NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = e.to_node);
    GET DIAGNOSTICS cnt = ROW_COUNT;
    removed_count := cnt;
    RETURN NEXT;
END;
$$;

-- ============================================================================
-- Mapped Graph Layer — see sql/extension/012_mapped_graph.sql
--
-- The canonical mapped-graph implementation lives in the extension
-- itself. Keep definitions out of this module file: a copy here, loaded via
-- tools/build_extension_sql.sh --reload, replaces the extension's and can
-- silently downgrade the schema (e.g. to a single-column TEXT source_pk).
--
-- For docs and API see docs/src/content/docs/concepts/mapped-graph.md and
-- docs/src/content/docs/reference/mapped.md.
-- ============================================================================
