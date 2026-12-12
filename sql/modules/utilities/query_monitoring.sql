-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================

-- Execute a Cypher write query and return mutation statistics
CREATE OR REPLACE FUNCTION pdb_cypher_with_stats(
    p_query TEXT
)
RETURNS JSONB
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    nodes_before BIGINT;
    edges_before BIGINT;
    nodes_after BIGINT;
    edges_after BIGINT;
    nodes_created BIGINT := 0;
    nodes_deleted BIGINT := 0;
    edges_created BIGINT := 0;
    edges_deleted BIGINT := 0;
BEGIN
    SELECT COUNT(*) INTO nodes_before FROM pdb_nodes;
    SELECT COUNT(*) INTO edges_before FROM pdb_edges;

    PERFORM pdb_cypher(p_query);

    SELECT COUNT(*) INTO nodes_after FROM pdb_nodes;
    SELECT COUNT(*) INTO edges_after FROM pdb_edges;

    IF nodes_after > nodes_before THEN
        nodes_created := nodes_after - nodes_before;
    ELSIF nodes_after < nodes_before THEN
        nodes_deleted := nodes_before - nodes_after;
    END IF;

    IF edges_after > edges_before THEN
        edges_created := edges_after - edges_before;
    ELSIF edges_after < edges_before THEN
        edges_deleted := edges_before - edges_after;
    END IF;

    RETURN jsonb_build_object(
        'nodes_created', nodes_created,
        'nodes_deleted', nodes_deleted,
        'edges_created', edges_created,
        'edges_deleted', edges_deleted,
        'total_mutations', nodes_created + nodes_deleted + edges_created + edges_deleted,
        'nodes_total', nodes_after,
        'edges_total', edges_after
    );
END;
$$;

COMMENT ON FUNCTION pdb_cypher_with_stats(TEXT) IS
'Execute a Cypher write query and return mutation statistics.

Returns JSONB with counts of nodes/edges created and deleted,
similar to MySQL''s affected-rows or Neo4j''s query statistics.

Examples:
  SELECT pdb_cypher_with_stats(''CREATE (n:Test {name: "Alice"})'');
  SELECT pdb_cypher_with_stats(''MATCH (n:Test) DELETE n'');
';

-- Batch write with per-statement stats
CREATE OR REPLACE FUNCTION pdb_cypher_batch_with_stats(
    p_queries TEXT[]
)
RETURNS JSONB
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    q TEXT;
    stmt_stats JSONB;
    all_stats JSONB := '[]'::jsonb;
    total_nodes_created BIGINT := 0;
    total_nodes_deleted BIGINT := 0;
    total_edges_created BIGINT := 0;
    total_edges_deleted BIGINT := 0;
    i INTEGER := 0;
BEGIN
    FOREACH q IN ARRAY p_queries LOOP
        i := i + 1;
        stmt_stats := pdb_cypher_with_stats(q);
        all_stats := all_stats || jsonb_build_object(
            'statement', i,
            'query', q,
            'stats', stmt_stats
        );
        total_nodes_created := total_nodes_created + (stmt_stats->>'nodes_created')::bigint;
        total_nodes_deleted := total_nodes_deleted + (stmt_stats->>'nodes_deleted')::bigint;
        total_edges_created := total_edges_created + (stmt_stats->>'edges_created')::bigint;
        total_edges_deleted := total_edges_deleted + (stmt_stats->>'edges_deleted')::bigint;
    END LOOP;

    RETURN jsonb_build_object(
        'statements', all_stats,
        'summary', jsonb_build_object(
            'total_nodes_created', total_nodes_created,
            'total_nodes_deleted', total_nodes_deleted,
            'total_edges_created', total_edges_created,
            'total_edges_deleted', total_edges_deleted,
            'statement_count', i
        )
    );
END;
$$;

COMMENT ON FUNCTION pdb_cypher_batch_with_stats(TEXT[]) IS
'Execute multiple Cypher queries and return per-statement and total mutation statistics.

Examples:
  SELECT pdb_cypher_batch_with_stats(ARRAY[
    ''CREATE (a:Test {name: "Alice"})'',
    ''CREATE (b:Test {name: "Bob"})''
  ]);
';

-- SQL write with stats (INSERT/UPDATE/DELETE on pdb_nodes/pdb_edges)
CREATE OR REPLACE FUNCTION pdb_write_with_stats(
    p_sql TEXT
)
RETURNS JSONB
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    nodes_before BIGINT;
    edges_before BIGINT;
    nodes_after BIGINT;
    edges_after BIGINT;
    row_count BIGINT;
BEGIN
    SELECT COUNT(*) INTO nodes_before FROM pdb_nodes;
    SELECT COUNT(*) INTO edges_before FROM pdb_edges;

    EXECUTE p_sql;
    GET DIAGNOSTICS row_count = ROW_COUNT;

    SELECT COUNT(*) INTO nodes_after FROM pdb_nodes;
    SELECT COUNT(*) INTO edges_after FROM pdb_edges;

    RETURN jsonb_build_object(
        'rows_affected', row_count,
        'nodes_created', GREATEST(nodes_after - nodes_before, 0),
        'nodes_deleted', GREATEST(nodes_before - nodes_after, 0),
        'edges_created', GREATEST(edges_after - edges_before, 0),
        'edges_deleted', GREATEST(edges_before - edges_after, 0),
        'nodes_total', nodes_after,
        'edges_total', edges_after
    );
END;
$$;

COMMENT ON FUNCTION pdb_write_with_stats(TEXT) IS
'Execute a SQL write statement and return mutation statistics.

Returns rows_affected (like MySQL) plus node/edge creation/deletion counts.

Examples:
  SELECT pdb_write_with_stats(''INSERT INTO pdb_nodes (node_type, node_labels, properties, graph_id) VALUES (''''Test'''', ARRAY[''''Test''''], ''''{}''''::jsonb, 1)'');
  SELECT pdb_write_with_stats(''DELETE FROM pdb_nodes WHERE node_type = ''''Test'''''');

Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_write_with_stats(text) FROM PUBLIC;

-- Graph mutation summary (current counts)
CREATE OR REPLACE FUNCTION pdb_graph_counts()
RETURNS JSONB
LANGUAGE SQL STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_object(
        'nodes', (SELECT COUNT(*) FROM plexaridb._pdb_scope_nodes()),
        'edges', (SELECT COUNT(*) FROM plexaridb._pdb_scope_edges()),
        'node_labels', (SELECT COUNT(DISTINCT lbl) FROM plexaridb._pdb_scope_nodes(), unnest(node_labels) AS lbl),
        'edge_types', (SELECT COUNT(DISTINCT edge_type) FROM plexaridb._pdb_scope_edges())
    );
$$;

COMMENT ON FUNCTION pdb_graph_counts() IS
'Return current graph counts (nodes, edges, labels, types) as JSONB.

Examples:
  SELECT pdb_graph_counts();
';

-- ============================================================================
-- Index Usage Analytics
-- ============================================================================
-- Functions to inspect index usage, detect unused/missing indexes,
-- and provide query optimization suggestions for graph tables.
-- ============================================================================

-- Index usage statistics and unused indexes are pdb_index_usage and
-- pdb_unused_indexes in index_tools.sql.  Each takes one argument with a
-- default, so a no-argument overload here would make a call ambiguous.

-- Table scan analysis (detect sequential scans on graph tables)
CREATE OR REPLACE FUNCTION pdb_table_scan_stats()
RETURNS TABLE(
    table_name TEXT,
    seq_scan BIGINT,
    seq_tup_read BIGINT,
    idx_scan BIGINT,
    idx_tup_fetch BIGINT,
    n_live_tup BIGINT,
    seq_scan_pct NUMERIC
)
LANGUAGE SQL STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT
        s.relname::TEXT,
        s.seq_scan,
        s.seq_tup_read,
        s.idx_scan,
        s.idx_tup_fetch,
        s.n_live_tup,
        CASE WHEN (s.seq_scan + s.idx_scan) > 0
            THEN ROUND(100.0 * s.seq_scan / (s.seq_scan + s.idx_scan), 1)
            ELSE 0
        END AS seq_scan_pct
    FROM pg_stat_user_tables s
    WHERE s.schemaname = 'plexaridb'
      AND s.relname IN ('pdb_nodes', 'pdb_edges_topology', 'pdb_edge_payload')
    ORDER BY s.seq_scan DESC;
$$;

COMMENT ON FUNCTION pdb_table_scan_stats() IS
'Show sequential vs index scan statistics for graph tables.

High seq_scan_pct indicates queries are not using indexes effectively.
Consider adding indexes on frequently queried properties.

Examples:
  SELECT * FROM pdb_table_scan_stats();
';

-- Missing index suggestions based on table/query patterns
CREATE OR REPLACE FUNCTION pdb_index_suggestions()
RETURNS TABLE(
    suggestion TEXT,
    reason TEXT,
    create_command TEXT
)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    n_nodes BIGINT;
    n_edges BIGINT;
    node_seq_pct NUMERIC;
    edge_seq_pct NUMERIC;
    has_trgm BOOLEAN;
    has_pgvector BOOLEAN;
    node_has_type_idx BOOLEAN;
    edge_has_type_idx BOOLEAN;
    found_any BOOLEAN := false;
BEGIN
    SELECT COUNT(*) INTO n_nodes FROM pdb_nodes;
    SELECT COUNT(*) INTO n_edges FROM pdb_edges;

    -- Check seq scan percentages
    SELECT CASE WHEN (s.seq_scan + s.idx_scan) > 0
            THEN 100.0 * s.seq_scan / (s.seq_scan + s.idx_scan) ELSE 0 END
    INTO node_seq_pct
    FROM pg_stat_user_tables s WHERE s.schemaname = 'plexaridb' AND s.relname = 'pdb_nodes';

    SELECT CASE WHEN (s.seq_scan + s.idx_scan) > 0
            THEN 100.0 * s.seq_scan / (s.seq_scan + s.idx_scan) ELSE 0 END
    INTO edge_seq_pct
    FROM pg_stat_user_tables s WHERE s.schemaname = 'plexaridb' AND s.relname = 'pdb_edges_topology';

    -- Check available extensions
    SELECT EXISTS(SELECT 1 FROM pg_extension WHERE extname = 'pg_trgm') INTO has_trgm;
    SELECT EXISTS(SELECT 1 FROM pg_extension WHERE extname = 'vector') INTO has_pgvector;

    -- Check for common indexes
    SELECT EXISTS(
        SELECT 1 FROM pg_indexes WHERE schemaname = 'plexaridb' AND tablename = 'pdb_nodes'
        AND indexdef LIKE '%node_type%' AND indexdef NOT LIKE '%PRIMARY%'
    ) INTO node_has_type_idx;

    SELECT EXISTS(
        SELECT 1 FROM pg_indexes WHERE schemaname = 'plexaridb' AND tablename = 'pdb_edges_topology'
        AND indexdef LIKE '%edge_type%' AND indexdef NOT LIKE '%PRIMARY%'
    ) INTO edge_has_type_idx;

    -- Suggest node_type index if missing and table is large
    IF NOT node_has_type_idx AND n_nodes > 1000 THEN
        suggestion := 'Add index on node_type';
        reason := n_nodes || ' nodes without node_type index — label-filtered queries will be slow';
        create_command := '-- node_type and label filters are served by the graph store (pdb_nodes_labels reads its label-keyed section); no index to add';
        RETURN NEXT;
        found_any := true;
    END IF;

    -- Suggest edge_type index if missing and table is large
    IF NOT edge_has_type_idx AND n_edges > 1000 THEN
        suggestion := 'Add index on edge_type';
        reason := n_edges || ' edges without edge_type index — type-filtered traversals will be slow';
        create_command := '-- edge_type_id filters are served by the graph store; no index to add';
        RETURN NEXT;
        found_any := true;
    END IF;

    -- Warn about high sequential scan percentage
    IF node_seq_pct > 80 AND n_nodes > 10000 THEN
        suggestion := 'High sequential scan rate on pdb_nodes';
        reason := 'seq_scan_pct=' || ROUND(node_seq_pct, 1) || '% — consider adding property indexes';
        create_command := 'SELECT pdb_create_fuzzy_index(''name'') -- or other frequently queried property';
        RETURN NEXT;
        found_any := true;
    END IF;

    IF edge_seq_pct > 80 AND n_edges > 10000 THEN
        suggestion := 'High sequential scan rate on pdb_edges';
        reason := 'seq_scan_pct=' || ROUND(edge_seq_pct, 1) || '% — consider adding property indexes';
        -- The edge payload is served by the graph store and takes no GIN;
        -- a hot property is the store's answer.
        create_command := 'SELECT pdb_store_register_hot_edge_property(''<property>'', ''<edge type>'')';
        RETURN NEXT;
        found_any := true;
    END IF;

    -- Suggest pg_trgm if not installed
    IF NOT has_trgm THEN
        suggestion := 'Install pg_trgm extension';
        reason := 'Required for fuzzy string matching on properties';
        create_command := 'CREATE EXTENSION IF NOT EXISTS pg_trgm';
        RETURN NEXT;
        found_any := true;
    END IF;

    -- Suggest vector index if pgvector available but no vector index
    IF has_pgvector AND n_nodes > 5000 THEN
        IF NOT EXISTS(
            SELECT 1 FROM pg_indexes WHERE schemaname = 'plexaridb' AND tablename = 'pdb_nodes'
            AND (indexdef LIKE '%hnsw%' OR indexdef LIKE '%ivfflat%')
        ) THEN
            suggestion := 'Add vector index for ANN search';
            reason := n_nodes || ' nodes with pgvector but no HNSW/IVFFlat index';
            create_command := 'SELECT pdb_vector_index_create(NULL, ''cosine'', ''hnsw'')';
            RETURN NEXT;
            found_any := true;
        END IF;
    END IF;

    -- Always return at least one row
    IF NOT found_any THEN
        suggestion := 'No issues found';
        reason := 'Index configuration looks good';
        create_command := '';
        RETURN NEXT;
    END IF;
END;
$$;

COMMENT ON FUNCTION pdb_index_suggestions() IS
'Analyze graph table indexes and suggest optimizations.

Checks for missing common indexes, high sequential scan rates,
and available extensions. Returns actionable suggestions with
ready-to-run CREATE INDEX commands.

Examples:
  SELECT * FROM pdb_index_suggestions();
';

-- Comprehensive index health report
CREATE OR REPLACE FUNCTION pdb_index_report()
RETURNS JSONB
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    result JSONB;
BEGIN
    SELECT jsonb_build_object(
        'indexes', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'name', iu.index_name,
                'table', iu.table_name,
                'size', iu.index_size,
                'scans', iu.idx_scan,
                'status', iu.usage_status
            ) ORDER BY iu.idx_scan DESC)
            FROM pdb_index_usage(NULL::TEXT) iu
        ), '[]'::jsonb),
        'table_stats', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'table', ts.table_name,
                'seq_scans', ts.seq_scan,
                'idx_scans', ts.idx_scan,
                'seq_scan_pct', ts.seq_scan_pct,
                'live_tuples', ts.n_live_tup
            ))
            FROM pdb_table_scan_stats() ts
        ), '[]'::jsonb),
        'unused_indexes', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'name', ui.index_name,
                'table', ui.table_name,
                'size', ui.index_size
            ))
            FROM pdb_unused_indexes(8192::BIGINT) ui
        ), '[]'::jsonb),
        'suggestions', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'suggestion', s.suggestion,
                'reason', s.reason,
                'command', s.create_command
            ))
            FROM pdb_index_suggestions() s
        ), '[]'::jsonb)
    ) INTO result;

    RETURN result;
END;
$$;

COMMENT ON FUNCTION pdb_index_report() IS
'Generate a comprehensive index health report as JSONB.

Combines index usage stats, table scan analysis, unused index detection,
and optimization suggestions into a single report.

Examples:
  SELECT jsonb_pretty(pdb_index_report());
';

-- ============================================================================
-- Database Cache Metrics
-- ============================================================================
-- Expose PostgreSQL buffer cache hit rates, bgwriter stats, and
-- per-table memory estimates for operational monitoring.
-- ============================================================================

-- Buffer cache hit ratio for graph tables
CREATE OR REPLACE FUNCTION pdb_cache_hit_ratio()
RETURNS TABLE(
    table_name TEXT,
    heap_blks_read BIGINT,
    heap_blks_hit BIGINT,
    hit_ratio NUMERIC,
    idx_blks_read BIGINT,
    idx_blks_hit BIGINT,
    idx_hit_ratio NUMERIC
)
LANGUAGE SQL STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT
        s.relname::TEXT,
        s.heap_blks_read,
        s.heap_blks_hit,
        CASE WHEN (s.heap_blks_hit + s.heap_blks_read) > 0
            THEN ROUND(100.0 * s.heap_blks_hit / (s.heap_blks_hit + s.heap_blks_read), 2)
            ELSE 100.0
        END AS hit_ratio,
        s.idx_blks_read,
        s.idx_blks_hit,
        CASE WHEN (s.idx_blks_hit + s.idx_blks_read) > 0
            THEN ROUND(100.0 * s.idx_blks_hit / (s.idx_blks_hit + s.idx_blks_read), 2)
            ELSE 100.0
        END AS idx_hit_ratio
    FROM pg_statio_user_tables s
    WHERE s.schemaname = 'plexaridb'
      AND s.relname IN ('pdb_nodes', 'pdb_edges_topology', 'pdb_edge_payload')
    ORDER BY s.relname;
$$;

COMMENT ON FUNCTION pdb_cache_hit_ratio() IS
'Show buffer cache hit ratios for graph tables.

Reports heap and index block reads vs hits. A hit_ratio below 99%
on production systems indicates insufficient shared_buffers.

Examples:
  SELECT * FROM pdb_cache_hit_ratio();
';

-- Background writer and checkpoint stats
CREATE OR REPLACE FUNCTION pdb_bgwriter_stats()
RETURNS JSONB
LANGUAGE SQL STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_object(
        'checkpoints_timed', checkpoints_timed,
        'checkpoints_req', checkpoints_req,
        'buffers_checkpoint', buffers_checkpoint,
        'buffers_clean', buffers_clean,
        'buffers_backend', buffers_backend,
        'buffers_alloc', buffers_alloc,
        'stats_reset', stats_reset::TEXT
    )
    FROM pg_stat_bgwriter;
$$;

COMMENT ON FUNCTION pdb_bgwriter_stats() IS
'Return background writer and checkpoint statistics.

High buffers_backend indicates backends are writing dirty buffers
themselves (too few bgwriter rounds or small shared_buffers).

Examples:
  SELECT jsonb_pretty(pdb_bgwriter_stats());
';

-- Per-table storage size estimates
CREATE OR REPLACE FUNCTION pdb_table_sizes()
RETURNS TABLE(
    table_name TEXT,
    row_count BIGINT,
    table_size TEXT,
    index_size TEXT,
    total_size TEXT,
    table_bytes BIGINT
)
LANGUAGE SQL STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT
        c.relname::TEXT,
        c.reltuples::BIGINT,
        pg_size_pretty(pg_table_size(c.oid))::TEXT,
        pg_size_pretty(pg_indexes_size(c.oid))::TEXT,
        pg_size_pretty(pg_total_relation_size(c.oid))::TEXT,
        pg_table_size(c.oid)
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'plexaridb'
      AND c.relname IN ('pdb_nodes', 'pdb_edges_topology', 'pdb_edge_payload',
                         'pdb_semantic_annotations', 'pdb_semantic_examples',
                         'pdb_algorithm_limits')
      AND c.relkind = 'r'
    ORDER BY pg_total_relation_size(c.oid) DESC;
$$;

COMMENT ON FUNCTION pdb_table_sizes() IS
'Show storage sizes for graph and metadata tables.

Reports row counts, table size, index size, and total size.

Examples:
  SELECT * FROM pdb_table_sizes();
';

-- Comprehensive cache and memory metrics report
CREATE OR REPLACE FUNCTION pdb_cache_metrics()
RETURNS JSONB
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    result JSONB;
    db_size TEXT;
    shared_buffers TEXT;
    effective_cache TEXT;
BEGIN
    SELECT pg_size_pretty(pg_database_size(current_database())) INTO db_size;

    -- Get memory settings
    SELECT current_setting('shared_buffers') INTO shared_buffers;
    SELECT current_setting('effective_cache_size') INTO effective_cache;

    SELECT jsonb_build_object(
        'database', jsonb_build_object(
            'name', current_database(),
            'size', db_size,
            'shared_buffers', shared_buffers,
            'effective_cache_size', effective_cache
        ),
        'cache_hit_ratios', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'table', chr.table_name,
                'heap_hit_ratio', chr.hit_ratio,
                'idx_hit_ratio', chr.idx_hit_ratio,
                'heap_reads', chr.heap_blks_read,
                'heap_hits', chr.heap_blks_hit
            ))
            FROM pdb_cache_hit_ratio() chr
        ), '[]'::jsonb),
        'bgwriter', pdb_bgwriter_stats(),
        'table_sizes', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'table', ts.table_name,
                'rows', ts.row_count,
                'table_size', ts.table_size,
                'index_size', ts.index_size,
                'total_size', ts.total_size
            ) ORDER BY ts.table_bytes DESC)
            FROM pdb_table_sizes() ts
        ), '[]'::jsonb)
    ) INTO result;

    RETURN result;
END;
$$;

COMMENT ON FUNCTION pdb_cache_metrics() IS
'Generate comprehensive database cache and memory metrics report.

Combines buffer cache hit ratios, bgwriter stats, table sizes,
and PostgreSQL memory configuration into a single JSONB report.

Examples:
  SELECT jsonb_pretty(pdb_cache_metrics());
';

-- ============================================================================
-- Query Tracking / Slow Query Log
-- ============================================================================
-- Persistent query log table with timing, slow query detection, and
-- timed-out query tracking. Provides production observability.
-- ============================================================================

CREATE TABLE IF NOT EXISTS pdb_query_log (
    log_id      BIGSERIAL PRIMARY KEY,
    query_text  TEXT NOT NULL,
    query_type  TEXT DEFAULT 'cypher',  -- 'cypher', 'sql'
    elapsed_ms  FLOAT8 NOT NULL,
    status      TEXT NOT NULL DEFAULT 'completed',  -- 'completed', 'slow', 'timed_out', 'error'
    error_msg   TEXT,
    rows_affected BIGINT DEFAULT 0,
    logged_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_pdb_query_log_status ON pdb_query_log (status);
CREATE INDEX IF NOT EXISTS idx_pdb_query_log_logged_at ON pdb_query_log (logged_at DESC);
CREATE INDEX IF NOT EXISTS idx_pdb_query_log_elapsed ON pdb_query_log (elapsed_ms DESC);

COMMENT ON TABLE pdb_query_log IS
'Persistent log of graph query executions with timing and status.
Used for slow query detection and timed-out query tracking.';

-- Execute Cypher with timing and auto-logging.  An error is logged and
-- returned as its JSON, except a privilege refusal, a cancel or a
-- statement timeout, and a serialization failure or deadlock: those raise
-- as themselves and leave no log row (the statement's rollback takes it).
CREATE OR REPLACE FUNCTION pdb_cypher_timed(
    p_query TEXT,
    p_slow_threshold_ms FLOAT8 DEFAULT 1000.0,
    p_timeout_ms INTEGER DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    t_start TIMESTAMPTZ;
    t_end TIMESTAMPTZ;
    elapsed FLOAT8;
    v_status TEXT := 'completed';
    v_error TEXT := NULL;
BEGIN
    -- A statement_timeout set inside a running statement does not re-arm
    -- its timer, so the call cannot bound itself.
    IF p_timeout_ms IS NOT NULL THEN
        RAISE WARNING 'pdb_cypher_timed: p_timeout_ms has no effect; the session''s statement_timeout bounds the call';
    END IF;

    t_start := clock_timestamp();

    BEGIN
        PERFORM pdb_cypher(p_query);
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN
            t_end := clock_timestamp();
            elapsed := EXTRACT(EPOCH FROM (t_end - t_start)) * 1000.0;
            v_status := 'error';
            v_error := SQLERRM;

            INSERT INTO pdb_query_log (query_text, query_type, elapsed_ms, status, error_msg)
            VALUES (p_query, 'cypher', elapsed, v_status, v_error);

            RETURN jsonb_build_object(
                'status', v_status,
                'elapsed_ms', ROUND(elapsed::numeric, 2),
                'error', v_error,
                'query', p_query
            );
    END;

    t_end := clock_timestamp();
    elapsed := EXTRACT(EPOCH FROM (t_end - t_start)) * 1000.0;

    -- Classify as slow if over threshold
    IF p_slow_threshold_ms > 0 AND elapsed >= p_slow_threshold_ms THEN
        v_status := 'slow';
    END IF;

    -- Log if slow or always log (threshold=0 means log everything)
    IF v_status = 'slow' OR p_slow_threshold_ms = 0 THEN
        INSERT INTO pdb_query_log (query_text, query_type, elapsed_ms, status)
        VALUES (p_query, 'cypher', elapsed, v_status);
    END IF;

    RETURN jsonb_build_object(
        'status', v_status,
        'elapsed_ms', ROUND(elapsed::numeric, 2),
        'query', p_query
    );
END;
$$;

COMMENT ON FUNCTION pdb_cypher_timed(TEXT, FLOAT8, INTEGER) IS
'Execute Cypher with timing and slow query detection.

Logs slow queries (exceeding threshold) and failed queries to the
pdb_query_log table, and returns a failure as {"status": "error", ...}.
A privilege refusal (42501), a cancel or statement timeout (57014) and a
serialization failure or deadlock (class 40) raise as themselves instead,
and leave no log row.

Parameters:
  p_query              — Cypher query to execute
  p_slow_threshold_ms  — log queries slower than this (default 1000ms, 0=log all)
  p_timeout_ms         — has no effect (a WARNING says so when set); bound the
                         call with the session''s statement_timeout

Examples:
  SELECT pdb_cypher_timed(''MATCH (n) RETURN count(n)'');
  SELECT pdb_cypher_timed(''MATCH (n) RETURN n'', 500);
  SET statement_timeout = ''5s'';
  SELECT pdb_cypher_timed(''MATCH (n)-[*5]-(m) RETURN count(*)'', 1000);
';

-- View slow queries
CREATE OR REPLACE FUNCTION pdb_slow_queries(
    p_limit INTEGER DEFAULT 50,
    p_min_elapsed_ms FLOAT8 DEFAULT 0
)
RETURNS TABLE(
    log_id BIGINT,
    query_text TEXT,
    elapsed_ms FLOAT8,
    status TEXT,
    error_msg TEXT,
    logged_at TIMESTAMPTZ
)
LANGUAGE SQL STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT log_id, query_text, elapsed_ms, status, error_msg, logged_at
    FROM pdb_query_log
    WHERE status IN ('slow', 'timed_out', 'error')
      AND elapsed_ms >= p_min_elapsed_ms
    ORDER BY logged_at DESC
    LIMIT p_limit;
$$;

COMMENT ON FUNCTION pdb_slow_queries(INTEGER, FLOAT8) IS
'View slow and timed-out queries from the query log.

Parameters:
  p_limit          — max results (default 50)
  p_min_elapsed_ms — minimum elapsed time filter (default 0)

Examples:
  SELECT * FROM pdb_slow_queries();
  SELECT * FROM pdb_slow_queries(10, 500);
';

-- View timed-out queries specifically
CREATE OR REPLACE FUNCTION pdb_timed_out_queries(
    p_limit INTEGER DEFAULT 50
)
RETURNS TABLE(
    log_id BIGINT,
    query_text TEXT,
    elapsed_ms FLOAT8,
    error_msg TEXT,
    logged_at TIMESTAMPTZ
)
LANGUAGE SQL STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT log_id, query_text, elapsed_ms, error_msg, logged_at
    FROM pdb_query_log
    WHERE status = 'timed_out'
    ORDER BY logged_at DESC
    LIMIT p_limit;
$$;

COMMENT ON FUNCTION pdb_timed_out_queries(INTEGER) IS
'View pdb_query_log rows with status timed_out. pdb_cypher_timed writes none:
a cancel or statement timeout raises (57014) and leaves no log row.

Examples:
  SELECT * FROM pdb_timed_out_queries();
';

-- Clear the query log
CREATE OR REPLACE FUNCTION pdb_query_log_clear(
    p_older_than INTERVAL DEFAULT NULL
)
RETURNS BIGINT
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    deleted BIGINT;
BEGIN
    IF p_older_than IS NULL THEN
        DELETE FROM pdb_query_log;
    ELSE
        DELETE FROM pdb_query_log WHERE logged_at < now() - p_older_than;
    END IF;
    GET DIAGNOSTICS deleted = ROW_COUNT;
    RETURN deleted;
END;
$$;

COMMENT ON FUNCTION pdb_query_log_clear(INTERVAL) IS
'Clear entries from the query log.

Parameters:
  p_older_than — optional: only clear entries older than this interval

Examples:
  SELECT pdb_query_log_clear();              -- clear all
  SELECT pdb_query_log_clear(''7 days'');    -- clear entries older than 7 days
';

-- Query log statistics
CREATE OR REPLACE FUNCTION pdb_query_log_stats()
RETURNS JSONB
LANGUAGE SQL STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_object(
        'total_entries', (SELECT COUNT(*) FROM pdb_query_log),
        'by_status', COALESCE((
            SELECT jsonb_object_agg(status, cnt)
            FROM (SELECT status, COUNT(*) AS cnt FROM pdb_query_log GROUP BY status) sub
        ), '{}'::jsonb),
        'avg_elapsed_ms', COALESCE(
            (SELECT ROUND(AVG(elapsed_ms)::numeric, 2) FROM pdb_query_log), 0
        ),
        'max_elapsed_ms', COALESCE(
            (SELECT ROUND(MAX(elapsed_ms)::numeric, 2) FROM pdb_query_log), 0
        ),
        'slowest_query', COALESCE(
            (SELECT query_text FROM pdb_query_log ORDER BY elapsed_ms DESC LIMIT 1), ''
        ),
        'oldest_entry', (SELECT MIN(logged_at)::TEXT FROM pdb_query_log),
        'newest_entry', (SELECT MAX(logged_at)::TEXT FROM pdb_query_log)
    );
$$;

COMMENT ON FUNCTION pdb_query_log_stats() IS
'Return query log statistics as JSONB.

Shows total entries, breakdown by status, average/max elapsed times,
and the slowest query.

Examples:
  SELECT jsonb_pretty(pdb_query_log_stats());
';

-- ============================================================================
-- Edge Unique Constraints
-- ============================================================================
-- Creating one is refused: the topology is served by the graph store, which
-- carries no unique index.  A relationship's constraints are declared in
-- Cypher (CREATE CONSTRAINT FOR ()-[r:T]-() REQUIRE ...), recorded in
-- pdb_declared_constraints, and listed by pdb_list_edge_constraints.
-- ============================================================================

-- Create a unique edge constraint (one edge of type per node pair)
CREATE OR REPLACE FUNCTION pdb_create_edge_constraint(
    p_constraint_name TEXT,
    p_edge_type TEXT,
    p_directed BOOLEAN DEFAULT true
)
RETURNS TEXT
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    idx_name TEXT;
BEGIN
    -- Validate constraint name
    IF p_constraint_name !~ '^[a-zA-Z_][a-zA-Z0-9_]*$' THEN
        RAISE EXCEPTION 'Invalid constraint name: %', p_constraint_name;
    END IF;

    idx_name := 'uq_edge_' || p_constraint_name;
    -- The topology is a pdb_graph_am table: the partial unique index this
    -- constraint is built as cannot exist over it, and the store does not
    -- enforce uniqueness at insert, so the call is refused.
    PERFORM p_directed;
    RAISE EXCEPTION 'relationship uniqueness constraints are not available on the store-backed topology'
        USING DETAIL = format('Constraint %s on type %s would need a unique index over pdb_edges_topology.', idx_name, p_edge_type),
              HINT = 'Enforce the uniqueness in the application, or with MERGE.';
    RETURN idx_name;
END;
$$;

COMMENT ON FUNCTION pdb_create_edge_constraint(TEXT, TEXT, BOOLEAN) IS
'Refused: a relationship uniqueness constraint would need a unique index over
the store-backed topology, which the graph store does not carry, so every call
raises.  Enforce the uniqueness with MERGE or in the application.  The
constraints a relationship can carry (IS NOT NULL, IS :: <type>) are declared
with Cypher CREATE CONSTRAINT FOR ()-[r:TYPE]-() REQUIRE ..., listed by
pdb_list_edge_constraints and dropped by pdb_drop_edge_constraint.';

-- Drop a declared constraint of the session's graph by name through Cypher
-- DROP CONSTRAINT, so the checks and the cleanup are that statement's (the
-- store index a uniqueness constraint owns goes with it).  p_entity is
-- 'node' or 'edge': a constraint of the other entity is refused, so a
-- node function never drops a relationship's constraint, and a name the
-- graph does not declare raises as DROP CONSTRAINT does.
CREATE OR REPLACE FUNCTION _pdb_drop_declared_constraint(p_name TEXT, p_entity TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_entity TEXT;
BEGIN
    SELECT c->>'entity' INTO v_entity
      FROM pdb_cypher('SHOW CONSTRAINTS') AS s(j),
           jsonb_array_elements(s.j->'constraints') AS c
     WHERE c->>'constraint_name' = p_name;
    IF v_entity IS NOT NULL AND v_entity <> p_entity THEN
        RAISE EXCEPTION 'constraint "%" is a % constraint', p_name,
                        CASE v_entity WHEN 'edge' THEN 'relationship' ELSE 'node' END
            USING ERRCODE = 'wrong_object_type',
                  HINT = format('Drop it with %s.', CASE v_entity WHEN 'edge'
                                THEN 'pdb_drop_edge_constraint' ELSE 'pdb_drop_node_constraint' END);
    END IF;
    PERFORM pdb_cypher(format('DROP CONSTRAINT `%s`', replace(p_name, '`', '``')));
    RETURN true;
END;
$$;

-- Drop an edge constraint
CREATE OR REPLACE FUNCTION pdb_drop_edge_constraint(
    p_constraint_name TEXT
)
RETURNS BOOLEAN
LANGUAGE SQL VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT _pdb_drop_declared_constraint(p_constraint_name, 'edge');
$$;

COMMENT ON FUNCTION pdb_drop_edge_constraint(TEXT) IS
'Drop a relationship constraint declared with Cypher CREATE CONSTRAINT, by its
name, in the session''s graph, as Cypher DROP CONSTRAINT does.  A node
constraint''s name is refused (pdb_drop_node_constraint drops it), and a name
the graph does not declare raises.  Returns true.

Examples:
  SELECT pdb_drop_edge_constraint(''one_follows'');
';

-- The text of a declared constraint's requirement, as Cypher writes it
-- after REQUIRE, with the properties named as they are declared.
CREATE OR REPLACE FUNCTION _pdb_declared_constraint_text(
    p_kind TEXT, p_properties TEXT[], p_type_name TEXT)
RETURNS TEXT
LANGUAGE SQL IMMUTABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT '(' || array_to_string(p_properties, ', ') || ') ' ||
           CASE p_kind
               WHEN 'NOT_NULL' THEN 'IS NOT NULL'
               WHEN 'TYPE' THEN 'IS :: ' || p_type_name
               WHEN 'UNIQUE' THEN 'IS UNIQUE'
               WHEN 'NODE_KEY' THEN 'IS NODE KEY'
               ELSE p_kind
           END;
$$;

-- List edge constraints
CREATE OR REPLACE FUNCTION pdb_list_edge_constraints()
RETURNS TABLE(
    constraint_name TEXT,
    index_name TEXT,
    edge_type TEXT,
    directed BOOLEAN,
    index_definition TEXT
)
LANGUAGE SQL STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- A declared relationship constraint stands on no index and has no
    -- direction: index_name and directed are NULL, and index_definition
    -- holds the constraint's requirement.
    SELECT
        c.constraint_name,
        NULL::TEXT AS index_name,
        c.label AS edge_type,
        NULL::BOOLEAN AS directed,
        _pdb_declared_constraint_text(c.kind, c.properties, c.type_name) AS index_definition
    FROM pdb_declared_constraints c
    WHERE c.entity = 'edge'
    ORDER BY c.graph_id, c.constraint_name;
$$;

COMMENT ON FUNCTION pdb_list_edge_constraints() IS
'List the relationship constraints declared with Cypher CREATE CONSTRAINT, in
every graph: the name, the relationship type, and in index_definition the
requirement (IS NOT NULL, IS :: <type>, ...) over the properties.  They stand
on no index and have no direction, so index_name and directed are NULL.

Examples:
  SELECT * FROM pdb_list_edge_constraints();
';

-- Check if an edge would violate a constraint
CREATE OR REPLACE FUNCTION pdb_check_edge_unique(
    p_from_node BIGINT,
    p_to_node BIGINT,
    p_edge_type TEXT
)
RETURNS BOOLEAN
LANGUAGE SQL STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT NOT EXISTS(
        SELECT 1 FROM pdb_edges
        WHERE from_node = p_from_node
          AND to_node = p_to_node
          AND edge_type = p_edge_type
    );
$$;

COMMENT ON FUNCTION pdb_check_edge_unique(BIGINT, BIGINT, TEXT) IS
'Check if an edge can be created without violating uniqueness.

Returns true if no existing edge matches the (from, to, type) triple.

Examples:
  SELECT pdb_check_edge_unique(1, 2, ''FOLLOWS'');
';

-- ============================================================================
-- Node Property Uniqueness Constraints
-- ============================================================================
-- Creating one here is refused: pdb_nodes is served by the graph store,
-- which carries no unique index.  A node's constraints are declared in
-- Cypher (CREATE CONSTRAINT FOR (n:L) REQUIRE ...), recorded in
-- pdb_declared_constraints, and listed by pdb_list_node_constraints.
-- ============================================================================

-- Create a node property uniqueness constraint
CREATE OR REPLACE FUNCTION pdb_create_node_constraint(
    p_constraint_name TEXT,
    p_property_key TEXT,
    p_label TEXT DEFAULT NULL
)
RETURNS TEXT
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    idx_name TEXT;
BEGIN
    IF p_constraint_name !~ '^[a-zA-Z_][a-zA-Z0-9_]*$' THEN
        RAISE EXCEPTION 'Invalid constraint name: %', p_constraint_name;
    END IF;
    IF p_property_key !~ '^[a-zA-Z_][a-zA-Z0-9_]*$' THEN
        RAISE EXCEPTION 'Invalid property key: %', p_property_key;
    END IF;

    -- pdb_nodes is served by the graph store: a unique index cannot be
    -- built over it, and the store has no form for a unique constraint on a
    -- property.
    RAISE EXCEPTION 'a uniqueness constraint on a node property is not supported: pdb_nodes is served by the graph store'
        USING ERRCODE = 'feature_not_supported',
              HINT = 'The store has no form for one; enforce the uniqueness where the nodes are written.';
END;
$$;

COMMENT ON FUNCTION pdb_create_node_constraint(TEXT, TEXT, TEXT) IS
'Refused: pdb_nodes is served by the graph store, which builds no unique index,
so every call raises.  A node constraint, uniqueness included, is declared
with Cypher CREATE CONSTRAINT FOR (n:Label) REQUIRE n.key IS UNIQUE (or IS NOT
NULL, IS :: <type>, IS NODE KEY), listed by pdb_list_node_constraints and
dropped by pdb_drop_node_constraint.';

-- Drop a node property constraint
CREATE OR REPLACE FUNCTION pdb_drop_node_constraint(
    p_constraint_name TEXT
)
RETURNS BOOLEAN
LANGUAGE SQL VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT _pdb_drop_declared_constraint(p_constraint_name, 'node');
$$;

COMMENT ON FUNCTION pdb_drop_node_constraint(TEXT) IS
'Drop a node constraint declared with Cypher CREATE CONSTRAINT, by its name, in
the session''s graph, as Cypher DROP CONSTRAINT does (the store index a
uniqueness constraint owns goes with it).  A relationship constraint''s name
is refused (pdb_drop_edge_constraint drops it), and a name the graph does
not declare raises.  Returns true.

Examples:
  SELECT pdb_drop_node_constraint(''unique_email'');
';

-- List node property constraints
CREATE OR REPLACE FUNCTION pdb_list_node_constraints()
RETURNS TABLE(
    constraint_name TEXT,
    index_name TEXT,
    property_key TEXT,
    label_scope TEXT,
    index_definition TEXT
)
LANGUAGE SQL STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- index_name is the store index a uniqueness constraint owns, if any;
    -- property_key the declared properties, comma-separated.
    SELECT
        c.constraint_name,
        (SELECT string_agg(i.index_name, ', ' ORDER BY i.index_name)
           FROM pdb_store_node_indexes i
          WHERE i.owning_constraint = c.constraint_name) AS index_name,
        array_to_string(c.properties, ', ') AS property_key,
        c.label AS label_scope,
        _pdb_declared_constraint_text(c.kind, c.properties, c.type_name) AS index_definition
    FROM pdb_declared_constraints c
    WHERE c.entity = 'node'
    ORDER BY c.graph_id, c.constraint_name;
$$;

COMMENT ON FUNCTION pdb_list_node_constraints() IS
'List the node constraints declared with Cypher CREATE CONSTRAINT, in every
graph: the name, the store index a uniqueness constraint owns (NULL for
none), the properties, the label, and in index_definition the requirement
(IS UNIQUE, IS NOT NULL, IS :: <type>, IS NODE KEY) over the properties.

Examples:
  SELECT * FROM pdb_list_node_constraints();
';

-- Combined constraint listing (nodes + edges)
CREATE OR REPLACE FUNCTION pdb_list_constraints()
RETURNS TABLE(
    constraint_name TEXT,
    constraint_type TEXT,
    target TEXT,
    index_definition TEXT
)
LANGUAGE SQL STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT
        nc.constraint_name,
        'node'::TEXT AS constraint_type,
        COALESCE(nc.label_scope || '.' || nc.property_key, nc.property_key) AS target,
        nc.index_definition
    FROM pdb_list_node_constraints() nc
    UNION ALL
    SELECT
        ec.constraint_name,
        'edge'::TEXT,
        ec.edge_type,
        ec.index_definition
    FROM pdb_list_edge_constraints() ec
    ORDER BY constraint_type, constraint_name;
$$;

COMMENT ON FUNCTION pdb_list_constraints() IS
'List the declared constraints of nodes (constraint_type node) and of
relationships (edge), with the label or relationship type and the property
in target and the requirement in index_definition.

Examples:
  SELECT * FROM pdb_list_constraints();
';

-- ============================================================================
-- Plan Cache Management
-- ============================================================================
-- User-facing plan cache reset and statistics functions.
-- ============================================================================

-- Reset all plan caches and return status
CREATE OR REPLACE FUNCTION pdb_reset_plan_cache()
RETURNS JSONB
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    stats_before JSONB;
    stats_after JSONB;
BEGIN
    SELECT pdb_cypher_cache_stats() INTO stats_before;

    PERFORM pdb_cypher_cache_clear();
    DISCARD PLANS;

    SELECT pdb_cypher_cache_stats() INTO stats_after;

    RETURN jsonb_build_object(
        'status', 'reset_complete',
        'cypher_cache', jsonb_build_object(
            'entries_cleared', COALESCE((stats_before->>'entries')::int, 0),
            'before', stats_before,
            'after', stats_after
        ),
        'pg_plans_discarded', true
    );
END;
$$;

COMMENT ON FUNCTION pdb_reset_plan_cache() IS
'Reset all query plan caches (Cypher, PostgreSQL).

Clears the Cypher plan cache and discards PostgreSQL prepared
statement plans.

Examples:
  SELECT jsonb_pretty(pdb_reset_plan_cache());
';

-- Plan cache status
CREATE OR REPLACE FUNCTION pdb_plan_cache_status()
RETURNS JSONB
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    cypher_stats JSONB;
    cache_size TEXT;
BEGIN
    SELECT pdb_cypher_cache_stats() INTO cypher_stats;

    BEGIN
        SELECT current_setting('plexaridb.cypher_plan_cache_size') INTO cache_size;
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN
        cache_size := 'unknown';
    END;

    RETURN jsonb_build_object(
        'cypher_cache', jsonb_build_object(
            'max_size', cache_size,
            'entries', (cypher_stats->>'entries')::int,
            'hits', (cypher_stats->>'hits')::int,
            'misses', (cypher_stats->>'misses')::int,
            'hit_rate', _pdb_float_jsonb((cypher_stats->>'hit_rate')::float)
        ),
        'pg_prepared_statements', (
            SELECT COUNT(*) FROM pg_prepared_statements
        )
    );
END;
$$;

COMMENT ON FUNCTION pdb_plan_cache_status() IS
'Show plan cache status (entries, hits, misses, hit rate).

Examples:
  SELECT jsonb_pretty(pdb_plan_cache_status());
';

-- ============================================================================
-- pdb_zone_maps — JSONB property statistics (min/max/null/distinct per key)
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_zone_maps()
RETURNS TABLE(table_name text, column_name text, min_val text, max_val text, null_count bigint, distinct_count bigint)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT
        'pdb_nodes'::text AS table_name,
        kv.key AS column_name,
        min(kv.value) AS min_val,
        max(kv.value) AS max_val,
        count(*) FILTER (WHERE kv.value IS NULL) AS null_count,
        count(DISTINCT kv.value) AS distinct_count
    FROM pdb_nodes n, jsonb_each_text(n.properties) AS kv(key, value)
    GROUP BY kv.key
    ORDER BY kv.key COLLATE "C";
END;
$$;

COMMENT ON FUNCTION pdb_zone_maps() IS
'Compute zone map statistics (min, max, null count, distinct count) for each JSONB property key in pdb_nodes.

Examples:
  SELECT * FROM pdb_zone_maps();
  SELECT * FROM pdb_zone_maps() WHERE column_name = ''age'';
';

-- ============================================================================
-- Constraint Violations
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_constraint_violations()
RETURNS TABLE(violation_type text, entity_type text, entity_id bigint, details text)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- A hidden end would look dangling: refuse for a restricted caller.
    PERFORM plexaridb._pdb_scope_refuse_restricted('pdb_constraint_violations');
    -- Orphan edges: from_node references non-existent node
    RETURN QUERY
    SELECT
        'orphan_edge_from'::text AS violation_type,
        'edge'::text AS entity_type,
        e.edge_id AS entity_id,
        format('from_node %s does not exist', e.from_node) AS details
    FROM pdb_edges e
    LEFT JOIN pdb_nodes n ON e.from_node = n.node_id
    WHERE n.node_id IS NULL;

    -- Orphan edges: to_node references non-existent node
    RETURN QUERY
    SELECT
        'orphan_edge_to'::text AS violation_type,
        'edge'::text AS entity_type,
        e.edge_id AS entity_id,
        format('to_node %s does not exist', e.to_node) AS details
    FROM pdb_edges e
    LEFT JOIN pdb_nodes n ON e.to_node = n.node_id
    WHERE n.node_id IS NULL;

    -- Nodes with NULL or empty node_type
    RETURN QUERY
    SELECT
        'missing_label'::text AS violation_type,
        'node'::text AS entity_type,
        n.node_id AS entity_id,
        'node_type is NULL or empty'::text AS details
    FROM pdb_nodes n
    WHERE n.node_type IS NULL OR n.node_type = '';
END;
$$;

-- ============================================================================
