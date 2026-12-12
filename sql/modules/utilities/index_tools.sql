-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0
--
-- index_tools.sql -- Index helpers over the graph tables: catalogues, health and bloat,
-- recommendations, hints and priorities.

CREATE OR REPLACE FUNCTION pdb_index_usage(p_table TEXT DEFAULT NULL)
RETURNS TABLE(
    index_name TEXT,
    table_name TEXT,
    index_size TEXT,
    idx_scan BIGINT,
    idx_tup_read BIGINT,
    idx_tup_fetch BIGINT,
    usage_status TEXT
)
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT
        i.indexrelname::TEXT,
        i.relname::TEXT,
        pg_size_pretty(pg_relation_size(i.indexrelid))::TEXT,
        i.idx_scan,
        i.idx_tup_read,
        i.idx_tup_fetch,
        CASE
            WHEN i.idx_scan = 0 THEN 'unused'
            WHEN i.idx_scan < 10 THEN 'rarely_used'
            WHEN i.idx_scan < 100 THEN 'moderate'
            ELSE 'active'
        END::TEXT
    FROM pg_stat_user_indexes i
    WHERE (p_table IS NULL OR i.relname = p_table)
    ORDER BY i.idx_scan ASC, pg_relation_size(i.indexrelid) DESC;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_unused_indexes(p_min_size_bytes BIGINT DEFAULT 8192)
RETURNS TABLE(
    index_name TEXT,
    table_name TEXT,
    index_size TEXT,
    recommendation TEXT
)
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT
        i.indexrelname::TEXT,
        i.relname::TEXT,
        pg_size_pretty(pg_relation_size(i.indexrelid))::TEXT,
        format('DROP INDEX %I -- unused, %s wasted', i.indexrelname, pg_size_pretty(pg_relation_size(i.indexrelid)))::TEXT
    FROM pg_stat_user_indexes i
    JOIN pg_index pi ON pi.indexrelid = i.indexrelid
    WHERE i.idx_scan = 0
      AND NOT pi.indisprimary
      AND NOT pi.indisunique
      AND pg_relation_size(i.indexrelid) >= p_min_size_bytes
    ORDER BY pg_relation_size(i.indexrelid) DESC;
END;
$$;

COMMENT ON FUNCTION pdb_index_usage(TEXT) IS
'Show index usage statistics for user tables.

Examples:
  SELECT * FROM pdb_index_usage();
  SELECT * FROM pdb_index_usage(''pdb_nodes'');
';

COMMENT ON FUNCTION pdb_unused_indexes(BIGINT) IS 'Find unused indexes wasting disk space.';

-- =============================================================================

-- List indexes convenience function

-- =============================================================================

-- ============================================================================

-- Index Schema Management

-- ============================================================================

-- List all indexes on pdb tables
CREATE OR REPLACE FUNCTION pdb_index_catalog()
RETURNS TABLE(index_name TEXT, table_name TEXT, index_type TEXT, index_def TEXT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT i.relname::text AS index_name,
           t.relname::text AS table_name,
           am.amname::text AS index_type,
           pg_get_indexdef(i.oid)::text AS index_def
    FROM pg_index ix
    JOIN pg_class i ON i.oid = ix.indexrelid
    JOIN pg_class t ON t.oid = ix.indrelid
    JOIN pg_am am ON i.relam = am.oid
    WHERE t.relname LIKE 'pdb_%'
    ORDER BY t.relname, i.relname;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_index_catalog() IS 'List all indexes on PlexariDB tables.';

-- ============================================================================

-- Index Diagnostic Tools

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_index_health()
RETURNS TABLE(
    index_name TEXT,
    table_name TEXT,
    index_size TEXT,
    is_valid BOOLEAN,
    is_unique BOOLEAN,
    index_scans BIGINT,
    tuples_read BIGINT,
    tuples_fetched BIGINT
) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT
        i.indexrelid::regclass::text AS index_name,
        i.indrelid::regclass::text AS table_name,
        pg_size_pretty(pg_relation_size(i.indexrelid)) AS index_size,
        i.indisvalid AS is_valid,
        i.indisunique AS is_unique,
        COALESCE(s.idx_scan, 0) AS index_scans,
        COALESCE(s.idx_tup_read, 0) AS tuples_read,
        COALESCE(s.idx_tup_fetch, 0) AS tuples_fetched
    FROM pg_index i
    JOIN pg_class c ON c.oid = i.indrelid
    LEFT JOIN pg_stat_user_indexes s ON s.indexrelid = i.indexrelid
    WHERE c.relname LIKE 'pdb_%'
    ORDER BY pg_relation_size(i.indexrelid) DESC;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_index_unused(p_min_scans BIGINT DEFAULT 0)
RETURNS TABLE(index_name TEXT, table_name TEXT, index_size TEXT, index_scans BIGINT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT
        s.indexrelname::text AS index_name,
        s.relname::text AS table_name,
        pg_size_pretty(pg_relation_size(s.indexrelid)) AS index_size,
        s.idx_scan AS index_scans
    FROM pg_stat_user_indexes s
    WHERE s.relname LIKE 'pdb_%'
    AND s.idx_scan <= p_min_scans
    ORDER BY pg_relation_size(s.indexrelid) DESC;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_index_bloat()
RETURNS TABLE(index_name TEXT, table_name TEXT, index_size TEXT, estimated_bloat_pct NUMERIC) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT
        ci.relname::text AS index_name,
        ct.relname::text AS table_name,
        pg_size_pretty(pg_relation_size(ci.oid)) AS index_size,
        CASE WHEN ct.reltuples > 0 AND pg_relation_size(ci.oid) > 0 THEN
            round(((1.0 - (ct.reltuples * 8.0 / (pg_relation_size(ci.oid) / 1024.0))) * 100)::numeric, 1)
        ELSE 0 END AS estimated_bloat_pct
    FROM pg_index i
    JOIN pg_class ci ON ci.oid = i.indexrelid
    JOIN pg_class ct ON ct.oid = i.indrelid
    WHERE ct.relname LIKE 'pdb_%'
    ORDER BY pg_relation_size(ci.oid) DESC;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_index_health() IS 'Show health metrics for all PlexariDB indexes.';
COMMENT ON FUNCTION pdb_index_unused(BIGINT) IS 'Find unused or rarely-used indexes.';
COMMENT ON FUNCTION pdb_index_bloat() IS 'Estimate index bloat for PlexariDB tables.';

-- ============================================================================

-- Index Build Progress

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_index_progress()
RETURNS TABLE(
    phase TEXT,
    blocks_total BIGINT,
    blocks_done BIGINT,
    tuples_total BIGINT,
    tuples_done BIGINT
) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT
        p.phase::text,
        p.blocks_total,
        p.blocks_done,
        p.tuples_total,
        p.tuples_done
    FROM pg_stat_progress_create_index p;
END;
$$ LANGUAGE plpgsql;
COMMENT ON FUNCTION pdb_index_progress() IS 'Show progress of ongoing index builds.';

-- ============================================================================

-- Index Selectivity Estimation
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_index_recommend(p_table TEXT)
RETURNS TABLE(column_name TEXT, n_distinct REAL, null_frac REAL, has_index BOOLEAN, recommendation TEXT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT
        s.attname::text AS column_name,
        s.n_distinct,
        s.null_frac,
        EXISTS(
            SELECT 1 FROM pg_index i
            JOIN pg_class c ON c.oid = i.indrelid
            JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum = ANY(i.indkey)
            WHERE c.relname = p_table AND a.attname = s.attname
        ) AS has_index,
        CASE
            WHEN s.n_distinct > 100 AND NOT EXISTS(
                SELECT 1 FROM pg_index i
                JOIN pg_class c ON c.oid = i.indrelid
                JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum = ANY(i.indkey)
                WHERE c.relname = p_table AND a.attname = s.attname
            ) THEN 'RECOMMEND: High cardinality, no index'
            WHEN s.n_distinct BETWEEN 2 AND 10 THEN 'PARTIAL: Low cardinality, consider partial index'
            WHEN s.n_distinct = 1 THEN 'SKIP: Single value column'
            ELSE 'OK'
        END AS recommendation
    FROM pg_stats s
    WHERE s.tablename = p_table
    ORDER BY s.n_distinct DESC NULLS LAST;
END;
$$ LANGUAGE plpgsql;
COMMENT ON FUNCTION pdb_index_recommend(TEXT) IS 'Recommend indexes for a table based on statistics.';

-- ============================================================================

-- Index Selection Hints

-- ============================================================================

-- Schema declaration for pdb_index_hints: graph_name scoping, CHECK and
-- UNIQUE constraints, and a reason column.  One table name, one shape: a
-- second API family declaring this table with an incompatible schema
-- turns its callers' writes into runtime errors.  Functions for this
-- table live below at pdb_add_index_hint / pdb_remove_index_hint /
-- pdb_should_use_index.
CREATE TABLE IF NOT EXISTS pdb_index_hints (
    hint_id SERIAL PRIMARY KEY,
    graph_name TEXT NOT NULL DEFAULT 'default',
    index_name TEXT NOT NULL,
    hint_type TEXT NOT NULL CHECK (hint_type IN ('use', 'avoid', 'force')),
    reason TEXT,
    created_at TIMESTAMPTZ DEFAULT now(),
    UNIQUE (graph_name, index_name)
);

-- ============================================================================

-- Index Priority Management

-- ============================================================================

CREATE TABLE IF NOT EXISTS pdb_index_priorities (
    table_name TEXT NOT NULL,
    index_name TEXT NOT NULL,
    priority INTEGER NOT NULL DEFAULT 50,
    notes TEXT DEFAULT '',
    updated_at TIMESTAMPTZ DEFAULT now(),
    PRIMARY KEY (table_name, index_name)
);

-- =============================================================================

-- Negative Index Hints

-- =============================================================================

CREATE OR REPLACE FUNCTION pdb_add_index_hint(p_index TEXT, p_type TEXT, p_graph TEXT DEFAULT 'default', p_reason TEXT DEFAULT NULL)
RETURNS INTEGER 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_id INTEGER;
BEGIN
    IF p_type NOT IN ('use', 'avoid', 'force') THEN
        RAISE EXCEPTION 'Invalid hint type: %. Must be use, avoid, or force', p_type;
    END IF;
    INSERT INTO pdb_index_hints (graph_name, index_name, hint_type, reason)
    VALUES (p_graph, p_index, p_type, p_reason)
    ON CONFLICT (graph_name, index_name) DO UPDATE SET
        hint_type = EXCLUDED.hint_type,
        reason = EXCLUDED.reason,
        created_at = now()
    RETURNING hint_id INTO v_id;
    RETURN v_id;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_remove_index_hint(p_index TEXT, p_graph TEXT DEFAULT 'default')
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    DELETE FROM pdb_index_hints WHERE graph_name = p_graph AND index_name = p_index;
    RETURN FOUND;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_should_use_index(p_index TEXT, p_graph TEXT DEFAULT 'default')
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_type TEXT;
BEGIN
    SELECT hint_type INTO v_type FROM pdb_index_hints WHERE graph_name = p_graph AND index_name = p_index;
    IF NOT FOUND THEN RETURN true; END IF;
    RETURN v_type != 'avoid';
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_add_index_hint(TEXT, TEXT, TEXT, TEXT) IS 'Add index hint (use, avoid, force) for query planning.';
COMMENT ON FUNCTION pdb_remove_index_hint(TEXT, TEXT) IS 'Remove an index hint.';
COMMENT ON FUNCTION pdb_should_use_index(TEXT, TEXT) IS 'Check if an index should be used based on hints.';

-- =============================================================================
-- pdb_list_indexes: List all indexes with details
-- =============================================================================
CREATE OR REPLACE FUNCTION pdb_list_indexes(p_table TEXT DEFAULT NULL)
RETURNS TABLE(
    index_name TEXT,
    table_name TEXT,
    index_columns TEXT,
    is_unique BOOLEAN,
    index_size TEXT,
    index_scans BIGINT,
    index_definition TEXT
) LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT
        i.relname::TEXT AS index_name,
        t.relname::TEXT AS table_name,
        pg_get_indexdef(i.oid, 0, false)::TEXT AS index_columns,
        ix.indisunique AS is_unique,
        pg_size_pretty(pg_relation_size(i.oid))::TEXT AS index_size,
        COALESCE(s.idx_scan, 0)::BIGINT AS index_scans,
        pg_get_indexdef(i.oid)::TEXT AS index_definition
    FROM pg_index ix
    JOIN pg_class i ON i.oid = ix.indexrelid
    JOIN pg_class t ON t.oid = ix.indrelid
    LEFT JOIN pg_stat_user_indexes s ON s.indexrelid = i.oid
    WHERE t.relkind = 'r'
      AND (p_table IS NULL OR t.relname = p_table)
    ORDER BY t.relname, i.relname;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_list_graph_indexes()
RETURNS TABLE(
    index_name TEXT,
    table_name TEXT,
    index_columns TEXT,
    is_unique BOOLEAN,
    index_size TEXT,
    index_scans BIGINT,
    index_definition TEXT
) LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT li.* FROM pdb_list_indexes() li
    WHERE li.table_name IN ('pdb_nodes', 'pdb_edges');
END;
$$;

COMMENT ON FUNCTION pdb_list_graph_indexes() IS
'List indexes on pdb_nodes and pdb_edges with usage statistics.';

