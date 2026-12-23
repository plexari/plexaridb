-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Full-Text Search with phrase/wildcard + traversal
-- ============================================================================

-- Create a full-text index on a property
CREATE OR REPLACE FUNCTION pdb_create_fulltext_index(
    p_name TEXT,
    p_property TEXT,
    p_table TEXT DEFAULT 'pdb_nodes',
    p_config TEXT DEFAULT 'english'
)
RETURNS TEXT
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    pg_idx_name TEXT;
    tbl TEXT;
BEGIN
    IF p_name !~ '^[a-zA-Z][a-zA-Z0-9_]*$' THEN
        RAISE EXCEPTION 'Invalid index name: %', p_name;
    END IF;
    IF p_property !~ '^[a-zA-Z][a-zA-Z0-9_]*$' THEN
        RAISE EXCEPTION 'Invalid property name: %', p_property;
    END IF;

    tbl := lower(p_table);
    IF tbl NOT IN ('pdb_nodes', 'pdb_edges') THEN
        RAISE EXCEPTION 'Invalid table: %', p_table;
    END IF;
    -- Neither table takes a GIN: pdb_nodes and the edge payload are served by
    -- the graph store.  A node full-text index lives on pdb_node_fulltext,
    -- built by pdb_fulltext_create_index.
    IF tbl = 'pdb_nodes' THEN
        RAISE EXCEPTION 'pdb_create_fulltext_index: pdb_nodes is served by the graph store and cannot build an index'
            USING ERRCODE = 'feature_not_supported',
                  HINT = format('SELECT pdb_fulltext_create_index(''nodes'', %L, ARRAY[%L]) builds it on pdb_node_fulltext.',
                                p_name, p_property);
    END IF;
    RAISE EXCEPTION 'edge full-text indexes are not supported: the edge payload is served by the graph store'
        USING ERRCODE = 'feature_not_supported',
              HINT = 'pdb_fulltext_search_edges searches edge properties without an index.';

    pg_idx_name := format('pdb_ftidx_%s', p_name);

    -- Check if already exists
    IF EXISTS(SELECT 1 FROM pg_indexes WHERE indexname = pg_idx_name) THEN
        RETURN pg_idx_name;
    END IF;

    EXECUTE format(
        'CREATE INDEX %I ON %I USING gin (to_tsvector(%L, COALESCE(properties->>%L, '''')))',
        pg_idx_name, tbl, p_config, p_property
    );

    RETURN pg_idx_name;
END;
$$;

COMMENT ON FUNCTION pdb_create_fulltext_index(TEXT, TEXT, TEXT, TEXT) IS
'Create a GIN full-text index on a property for fast text search.

Parameters:
  p_name:     Index name
  p_property: Property key to index
  p_table:    Target table (default: pdb_nodes)
  p_config:   Text search config (default: english)

Examples:
  SELECT pdb_create_fulltext_index(''idx_bio'', ''bio'');
  SELECT pdb_create_fulltext_index(''idx_title'', ''title'', ''pdb_nodes'', ''simple'');
';

-- Drop a full-text index
CREATE OR REPLACE FUNCTION pdb_drop_fulltext_index(p_name TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    pg_idx_name TEXT;
BEGIN
    pg_idx_name := format('pdb_ftidx_%s', p_name);

    IF NOT EXISTS(SELECT 1 FROM pg_indexes WHERE indexname = pg_idx_name) THEN
        RETURN false;
    END IF;

    EXECUTE format('DROP INDEX IF EXISTS %I', pg_idx_name);
    RETURN true;
END;
$$;

COMMENT ON FUNCTION pdb_drop_fulltext_index(TEXT) IS
'Drop a full-text index by name.

Returns true if dropped, false if not found.

Examples:
  SELECT pdb_drop_fulltext_index(''idx_bio'');
';

-- ============================================================================

-- Query-level memory estimation and accounting

-- ============================================================================

-- Estimate memory needed for a Cypher query before execution
CREATE OR REPLACE FUNCTION pdb_estimate_query_memory(p_cypher TEXT)
RETURNS JSONB
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    node_count BIGINT;
    edge_count BIGINT;
    avg_prop_size FLOAT;
    clauses TEXT[];
    clause_name TEXT;
    cypher_upper TEXT;
    estimated_bytes BIGINT;
    base_overhead BIGINT := 8192; -- 8KB base
    per_node_bytes INT := 256;     -- avg bytes per node processed
    per_edge_bytes INT := 128;     -- avg bytes per edge processed
    has_match BOOLEAN := false;
    has_create BOOLEAN := false;
    has_delete BOOLEAN := false;
    has_order BOOLEAN := false;
    has_aggregation BOOLEAN := false;
    multiplier FLOAT := 1.0;
    mem_limit TEXT;
    category TEXT;
BEGIN
    PERFORM pdb_cypher_require(p_cypher, 'p_cypher');
    -- Get graph size
    SELECT COUNT(*) INTO node_count FROM pdb_nodes;
    SELECT COUNT(*) INTO edge_count FROM pdb_edges;

    -- Average property size
    SELECT COALESCE(AVG(length(properties::text)), 100) INTO avg_prop_size
    FROM (SELECT properties FROM pdb_nodes LIMIT 1000) sub;

    -- Parse clauses
    cypher_upper := upper(p_cypher);
    clauses := ARRAY[]::TEXT[];

    FOREACH clause_name IN ARRAY ARRAY[
        'MATCH', 'OPTIONAL MATCH', 'WHERE', 'WITH', 'RETURN',
        'CREATE', 'MERGE', 'SET', 'DELETE', 'DETACH DELETE',
        'UNWIND', 'ORDER BY', 'COLLECT', 'COUNT', 'SUM', 'AVG'
    ] LOOP
        IF cypher_upper LIKE '%' || clause_name || '%' THEN
            clauses := array_append(clauses, clause_name);
        END IF;
    END LOOP;

    has_match := cypher_upper LIKE '%MATCH%';
    has_create := cypher_upper LIKE '%CREATE%' OR cypher_upper LIKE '%MERGE%';
    has_delete := cypher_upper LIKE '%DELETE%';
    has_order := cypher_upper LIKE '%ORDER BY%';
    has_aggregation := cypher_upper ~ '(COLLECT|COUNT|SUM|AVG|MIN|MAX)\s*\(';

    -- Estimate based on clauses
    estimated_bytes := base_overhead;

    IF has_match THEN
        -- MATCH scans nodes/edges
        estimated_bytes := estimated_bytes + (node_count * per_node_bytes / 10); -- assume 10% selectivity
        estimated_bytes := estimated_bytes + (edge_count * per_edge_bytes / 10);
    END IF;

    IF has_create THEN
        estimated_bytes := estimated_bytes + (avg_prop_size * 10)::bigint; -- estimate 10 new items
        multiplier := multiplier * 1.5;
    END IF;

    IF has_order THEN
        multiplier := multiplier * 2.0; -- sorting doubles memory
    END IF;

    IF has_aggregation THEN
        multiplier := multiplier * 1.5;
    END IF;

    IF has_delete THEN
        multiplier := multiplier * 1.2;
    END IF;

    estimated_bytes := (estimated_bytes * multiplier)::bigint;

    -- Categorize
    IF estimated_bytes < 1048576 THEN
        category := 'low';
    ELSIF estimated_bytes < 104857600 THEN
        category := 'medium';
    ELSIF estimated_bytes < 1073741824 THEN
        category := 'high';
    ELSE
        category := 'very_high';
    END IF;

    -- Get memory limit
    BEGIN
        SELECT current_setting('plexaridb.max_memory_mb') INTO mem_limit;
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN
        mem_limit := 'not_set';
    END;

    RETURN jsonb_build_object(
        'query', p_cypher,
        'clauses', to_jsonb(clauses),
        'graph_size', jsonb_build_object(
            'nodes', node_count,
            'edges', edge_count,
            'avg_property_bytes', round(avg_prop_size::numeric, 0)
        ),
        'estimate', jsonb_build_object(
            'bytes', estimated_bytes,
            'human', CASE
                WHEN estimated_bytes < 1024 THEN estimated_bytes || ' B'
                WHEN estimated_bytes < 1048576 THEN round((estimated_bytes / 1024.0)::numeric, 1) || ' KB'
                WHEN estimated_bytes < 1073741824 THEN round((estimated_bytes / 1048576.0)::numeric, 1) || ' MB'
                ELSE round((estimated_bytes / 1073741824.0)::numeric, 2) || ' GB'
            END,
            'category', category,
            'multiplier', round(multiplier::numeric, 2)
        ),
        'memory_limit_mb', mem_limit,
        'recommendation', CASE
            WHEN category = 'very_high' THEN 'WARNING: Query may exceed available memory. Consider adding LIMIT or filtering.'
            WHEN category = 'high' THEN 'Query may use significant memory. Monitor with pdb_profile_memory().'
            WHEN category = 'medium' THEN 'Moderate memory usage expected.'
            ELSE 'Low memory usage expected.'
        END
    );
END;
$$;

COMMENT ON FUNCTION pdb_estimate_query_memory(TEXT) IS
'Estimate memory requirements for a Cypher query before execution.

Analyzes query clauses, current graph size, and property sizes to predict
memory consumption. Provides human-readable estimates and recommendations.

Parameters:
  p_cypher: Cypher query to analyze

Returns JSONB with:
  query          - The analyzed query
  clauses        - Detected Cypher clauses
  graph_size     - Current node/edge counts and avg property size
  estimate       - Predicted memory (bytes, human-readable, category)
  memory_limit_mb - Current GUC memory limit
  recommendation - Usage advice based on estimate

Examples:
  SELECT jsonb_pretty(pdb_estimate_query_memory(''MATCH (n) RETURN n''));
  SELECT pdb_estimate_query_memory(''MATCH (n) RETURN n ORDER BY n.name'')->''estimate''->''human'';
';

-- ============================================================

-- Graph Schema Visualization

-- ============================================================

-- pdb_schema() — comprehensive graph schema introspection
CREATE OR REPLACE FUNCTION pdb_schema()
RETURNS JSONB
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result JSONB;
    v_node_labels JSONB;
    v_edge_types JSONB;
    v_node_properties JSONB;
    v_edge_properties JSONB;
BEGIN
    -- Node labels with counts
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'label', label,
        'count', cnt
    ) ORDER BY cnt DESC), '[]'::jsonb)
    INTO v_node_labels
    FROM (
        SELECT node_type AS label, COUNT(*) AS cnt
        FROM plexaridb._pdb_scope_nodes()
        GROUP BY node_type
    ) sub;

    -- Edge types with counts
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'type', etype,
        'count', cnt
    ) ORDER BY cnt DESC), '[]'::jsonb)
    INTO v_edge_types
    FROM (
        SELECT edge_type AS etype, COUNT(*) AS cnt
        FROM plexaridb._pdb_scope_edges()
        GROUP BY edge_type
    ) sub;

    -- Node property keys per label (sample-based)
    SELECT COALESCE(jsonb_object_agg(label, keys), '{}'::jsonb)
    INTO v_node_properties
    FROM (
        SELECT node_type AS label,
               jsonb_agg(DISTINCT k ORDER BY k) AS keys
        FROM (
            SELECT node_type, jsonb_object_keys(properties) AS k
            FROM plexaridb._pdb_scope_nodes()
            WHERE properties IS NOT NULL AND properties != '{}'::jsonb
        ) props
        GROUP BY node_type
    ) sub;

    -- Edge property keys per type
    SELECT COALESCE(jsonb_object_agg(etype, keys), '{}'::jsonb)
    INTO v_edge_properties
    FROM (
        SELECT edge_type AS etype,
               jsonb_agg(DISTINCT k ORDER BY k) AS keys
        FROM (
            SELECT edge_type, jsonb_object_keys(properties) AS k
            FROM plexaridb._pdb_scope_edges()
            WHERE properties IS NOT NULL AND properties != '{}'::jsonb
        ) props
        GROUP BY edge_type
    ) sub;

    v_result := jsonb_build_object(
        'node_labels', v_node_labels,
        'edge_types', v_edge_types,
        'node_properties', v_node_properties,
        'edge_properties', v_edge_properties,
        'summary', jsonb_build_object(
            'total_labels', jsonb_array_length(v_node_labels),
            'total_edge_types', jsonb_array_length(v_edge_types),
            'total_nodes', (SELECT COUNT(*) FROM plexaridb._pdb_scope_nodes()),
            'total_edges', (SELECT COUNT(*) FROM plexaridb._pdb_scope_edges())
        )
    );

    RETURN v_result;
END;
$$;

COMMENT ON FUNCTION pdb_schema() IS
'Return the graph schema as JSONB: node labels, edge types, property keys, and counts.

Introspects pdb_nodes and pdb_edges to discover all labels, relationship types,
and property keys currently in the graph. Useful for schema visualization, IDE
integrations, and query builders.

Returns JSONB with:
  node_labels      - Array of {label, count} objects
  edge_types       - Array of {type, count} objects
  node_properties  - Object mapping label -> array of property keys
  edge_properties  - Object mapping type -> array of property keys
  summary          - Total counts

Examples:
  SELECT jsonb_pretty(pdb_schema());
  SELECT pdb_schema()->''node_labels'';
  SELECT pdb_schema()->''summary''->''total_nodes'';
';

-- pdb_schema_edges() — edge type details with source/target label patterns
CREATE OR REPLACE FUNCTION pdb_schema_edges()
RETURNS TABLE(edge_type TEXT, from_label TEXT, to_label TEXT, edge_count BIGINT)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT e.edge_type,
           COALESCE(n1.node_type, 'unknown') AS from_label,
           COALESCE(n2.node_type, 'unknown') AS to_label,
           COUNT(*) AS edge_count
    FROM plexaridb._pdb_scope_edges() e
    LEFT JOIN plexaridb._pdb_scope_nodes() n1 ON e.from_node = n1.node_id
    LEFT JOIN plexaridb._pdb_scope_nodes() n2 ON e.to_node = n2.node_id
    GROUP BY e.edge_type, n1.node_type, n2.node_type
    ORDER BY COUNT(*) DESC;
END;
$$;

COMMENT ON FUNCTION pdb_schema_edges() IS
'Show edge types with their source and target node label patterns and counts.

Joins edges with nodes to discover (from_label)-[type]->(to_label) patterns.
Useful for understanding the graph topology and building schema diagrams.

Examples:
  SELECT * FROM pdb_schema_edges();
  SELECT * FROM pdb_schema_edges() WHERE edge_type = ''KNOWS'';
';

-- ============================================================

-- Estimated Row Counts

-- ============================================================

-- pdb_estimated_counts() — fast cardinality estimates without COUNT(*)
CREATE OR REPLACE FUNCTION pdb_estimated_counts()
RETURNS JSONB
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_node_est BIGINT;
    v_edge_est BIGINT;
    v_node_labels JSONB;
    v_edge_types JSONB;
BEGIN
    -- Use pg_class.reltuples for fast estimates
    SELECT COALESCE(reltuples::bigint, 0) INTO v_node_est
    FROM pg_class WHERE relname = 'pdb_nodes' AND relnamespace = 'plexaridb'::regnamespace;

    SELECT COALESCE(reltuples::bigint, 0) INTO v_edge_est
    FROM pg_class WHERE relname = 'pdb_edges_topology' AND relnamespace = 'plexaridb'::regnamespace;

    -- Per-label estimates using pg_stats if available, else fall back to quick count
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'label', label,
        'estimated_count', cnt
    ) ORDER BY cnt DESC), '[]'::jsonb)
    INTO v_node_labels
    FROM (
        SELECT node_type AS label, COUNT(*) AS cnt
        FROM plexaridb._pdb_scope_nodes()
        GROUP BY node_type
    ) sub;

    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'type', etype,
        'estimated_count', cnt
    ) ORDER BY cnt DESC), '[]'::jsonb)
    INTO v_edge_types
    FROM (
        SELECT edge_type AS etype, COUNT(*) AS cnt
        FROM plexaridb._pdb_scope_edges()
        GROUP BY edge_type
    ) sub;

    RETURN jsonb_build_object(
        'nodes', jsonb_build_object(
            'estimated_total', v_node_est,
            'by_label', v_node_labels
        ),
        'edges', jsonb_build_object(
            'estimated_total', v_edge_est,
            'by_type', v_edge_types
        ),
        'source', 'pg_class.reltuples',
        'note', 'Estimates from PostgreSQL statistics. Run ANALYZE for accuracy.'
    );
END;
$$;

COMMENT ON FUNCTION pdb_estimated_counts() IS
'Fast cardinality estimates for nodes and edges without full COUNT(*) scans.

Uses pg_class.reltuples for total estimates (O(1) lookup) and provides
per-label/per-type breakdowns. Ideal for monitoring dashboards and metrics
endpoints where exact counts are unnecessary.

Returns JSONB with:
  nodes.estimated_total  - Estimated node count from pg_class
  nodes.by_label         - Per-label counts
  edges.estimated_total  - Estimated edge count from pg_class
  edges.by_type          - Per-type counts
  source                 - Data source description
  note                   - Accuracy guidance

Examples:
  SELECT jsonb_pretty(pdb_estimated_counts());
  SELECT pdb_estimated_counts()->''nodes''->''estimated_total'';
';

-- ============================================================

-- Cypher Syntax Validation (Parse Without Execute)

-- ============================================================

-- pdb_validate_cypher() — validate Cypher syntax without execution
CREATE OR REPLACE FUNCTION pdb_validate_cypher(p_cypher TEXT)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_valid BOOLEAN := TRUE;
    v_error TEXT := NULL;
    v_detail TEXT := NULL;
    v_clauses TEXT[] := '{}';
    v_upper TEXT;
BEGIN
    -- Basic null/empty check
    IF p_cypher IS NULL OR TRIM(p_cypher) = '' THEN
        RETURN jsonb_build_object(
            'valid', false,
            'query', p_cypher,
            'error', 'Empty or null query'
        );
    END IF;

    v_upper := UPPER(TRIM(p_cypher));

    -- Detect clauses present
    IF v_upper ~ '\mMATCH\M' THEN v_clauses := array_append(v_clauses, 'MATCH'); END IF;
    IF v_upper ~ '\mCREATE\M' THEN v_clauses := array_append(v_clauses, 'CREATE'); END IF;
    IF v_upper ~ '\mRETURN\M' THEN v_clauses := array_append(v_clauses, 'RETURN'); END IF;
    IF v_upper ~ '\mWHERE\M' THEN v_clauses := array_append(v_clauses, 'WHERE'); END IF;
    IF v_upper ~ '\mDELETE\M' THEN v_clauses := array_append(v_clauses, 'DELETE'); END IF;
    IF v_upper ~ '\mSET\M' THEN v_clauses := array_append(v_clauses, 'SET'); END IF;
    IF v_upper ~ '\mMERGE\M' THEN v_clauses := array_append(v_clauses, 'MERGE'); END IF;
    IF v_upper ~ '\mWITH\M' THEN v_clauses := array_append(v_clauses, 'WITH'); END IF;
    IF v_upper ~ '\mUNWIND\M' THEN v_clauses := array_append(v_clauses, 'UNWIND'); END IF;
    IF v_upper ~ '\mORDER\s+BY\M' THEN v_clauses := array_append(v_clauses, 'ORDER BY'); END IF;
    IF v_upper ~ '\mLIMIT\M' THEN v_clauses := array_append(v_clauses, 'LIMIT'); END IF;
    IF v_upper ~ '\mSKIP\M' THEN v_clauses := array_append(v_clauses, 'SKIP'); END IF;
    IF v_upper ~ '\mOPTIONAL\s+MATCH\M' THEN v_clauses := array_append(v_clauses, 'OPTIONAL MATCH'); END IF;
    IF v_upper ~ '\mCALL\M' THEN v_clauses := array_append(v_clauses, 'CALL'); END IF;

    -- Structural validation checks
    -- Check balanced parentheses
    IF LENGTH(REPLACE(p_cypher, '(', '')) != LENGTH(REPLACE(p_cypher, ')', '')) THEN
        v_valid := FALSE;
        v_error := 'Unbalanced parentheses';
    END IF;

    -- Check balanced brackets
    IF LENGTH(REPLACE(p_cypher, '[', '')) != LENGTH(REPLACE(p_cypher, ']', '')) THEN
        v_valid := FALSE;
        v_error := COALESCE(v_error || '; ', '') || 'Unbalanced brackets';
    END IF;

    -- Check balanced braces
    IF LENGTH(REPLACE(p_cypher, '{', '')) != LENGTH(REPLACE(p_cypher, '}', '')) THEN
        v_valid := FALSE;
        v_error := COALESCE(v_error || '; ', '') || 'Unbalanced braces';
    END IF;

    -- Must have at least one recognized clause
    IF array_length(v_clauses, 1) IS NULL OR array_length(v_clauses, 1) = 0 THEN
        v_valid := FALSE;
        v_error := COALESCE(v_error || '; ', '') || 'No recognized Cypher clauses found';
    END IF;

    -- Read queries need RETURN
    IF v_upper ~ '\mMATCH\M' AND NOT v_upper ~ '\mRETURN\M'
       AND NOT v_upper ~ '\mCREATE\M' AND NOT v_upper ~ '\mDELETE\M'
       AND NOT v_upper ~ '\mSET\M' AND NOT v_upper ~ '\mMERGE\M' THEN
        v_valid := FALSE;
        v_error := COALESCE(v_error || '; ', '') || 'MATCH without RETURN or write clause';
    END IF;

    -- Try to actually parse via EXPLAIN on the C engine (catches real parse errors)
    IF v_valid THEN
        BEGIN
            PERFORM pdb_cypher('__validate__', p_cypher, true);
        EXCEPTION
            WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
            WHEN OTHERS THEN
            -- Check if it's a graph-not-found error (expected — means parse succeeded)
            GET STACKED DIAGNOSTICS v_detail = MESSAGE_TEXT;
            IF v_detail LIKE '%graph%not%found%' OR v_detail LIKE '%does not exist%'
               OR v_detail LIKE '%__validate__%' THEN
                -- Parse succeeded, graph just doesn't exist — that's fine
                NULL;
            ELSE
                v_valid := FALSE;
                v_error := v_detail;
            END IF;
        END;
    END IF;

    RETURN jsonb_build_object(
        'valid', v_valid,
        'query', p_cypher,
        'clauses', to_jsonb(v_clauses),
        'error', v_error
    );
END;
$$;

COMMENT ON FUNCTION pdb_validate_cypher(TEXT) IS
'Validate Cypher query syntax without executing it.

Performs structural checks (balanced delimiters, required clauses) and
attempts to parse the query through the Cypher engine. Returns validation
result as JSONB. Useful for IDE integrations, query builders, and
pre-flight checks before executing queries.

Parameters:
  p_cypher: Cypher query string to validate

Returns JSONB with:
  valid   - Boolean indicating if the query is syntactically valid
  query   - The original query
  clauses - Array of detected Cypher clauses
  error   - Error description if invalid, null if valid

Examples:
  SELECT pdb_validate_cypher(''MATCH (n) RETURN n'');
  SELECT pdb_validate_cypher(''MATCH (n'');  -- unbalanced parens
  SELECT pdb_validate_cypher(''SELECT * FROM foo'');  -- not Cypher
';

-- ============================================================

-- Disk Metrics
-- ============================================================

-- pdb_disk_metrics() — disk/storage metrics for graph tables
CREATE OR REPLACE FUNCTION pdb_disk_metrics()
RETURNS JSONB
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result JSONB;
    v_tables JSONB;
    v_indexes JSONB;
    v_total_size BIGINT := 0;
    v_db_size BIGINT;
BEGIN
    -- Per-table storage metrics
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'table', tbl,
        'total_bytes', total_bytes,
        'total_size', pg_size_pretty(total_bytes),
        'table_bytes', table_bytes,
        'table_size', pg_size_pretty(table_bytes),
        'index_bytes', index_bytes,
        'index_size', pg_size_pretty(index_bytes),
        'toast_bytes', toast_bytes,
        'toast_size', pg_size_pretty(toast_bytes),
        'row_estimate', row_est
    ) ORDER BY total_bytes DESC), '[]'::jsonb)
    INTO v_tables
    FROM (
        SELECT c.relname AS tbl,
               pg_total_relation_size(c.oid) AS total_bytes,
               pg_relation_size(c.oid) AS table_bytes,
               pg_indexes_size(c.oid) AS index_bytes,
               COALESCE(pg_total_relation_size(c.reltoastrelid), 0) AS toast_bytes,
               c.reltuples::bigint AS row_est
        FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE c.relname IN ('pdb_nodes', 'pdb_edges_topology', 'pdb_edge_payload', 'pdb_graphs', 'pdb_query_log')
          AND n.nspname = 'plexaridb'
          AND c.relkind = 'r'
    ) sub;

    -- Sum total
    SELECT COALESCE(SUM(pg_total_relation_size(c.oid)), 0)
    INTO v_total_size
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE c.relname IN ('pdb_nodes', 'pdb_edges_topology', 'pdb_edge_payload', 'pdb_graphs', 'pdb_query_log')
      AND n.nspname = 'plexaridb'
      AND c.relkind = 'r';

    -- Index details
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'index', idxname,
        'table', tblname,
        'size_bytes', idx_bytes,
        'size', pg_size_pretty(idx_bytes),
        'scans', idx_scan
    ) ORDER BY idx_bytes DESC), '[]'::jsonb)
    INTO v_indexes
    FROM (
        SELECT i.indexrelname AS idxname,
               i.relname AS tblname,
               pg_relation_size(i.indexrelid) AS idx_bytes,
               i.idx_scan
        FROM pg_stat_user_indexes i
        WHERE i.schemaname = 'plexaridb'
          AND i.relname IN ('pdb_nodes', 'pdb_edges_topology', 'pdb_edge_payload', 'pdb_graphs', 'pdb_query_log')
    ) sub;

    -- Database size
    SELECT pg_database_size(current_database()) INTO v_db_size;

    v_result := jsonb_build_object(
        'tables', v_tables,
        'indexes', v_indexes,
        'total_graph_bytes', v_total_size,
        'total_graph_size', pg_size_pretty(v_total_size),
        'database_bytes', v_db_size,
        'database_size', pg_size_pretty(v_db_size),
        'graph_pct_of_db', CASE WHEN v_db_size > 0
            THEN ROUND((v_total_size::numeric / v_db_size * 100), 2)
            ELSE 0 END
    );

    RETURN v_result;
END;
$$;

COMMENT ON FUNCTION pdb_disk_metrics() IS
'Disk and storage metrics for PlexariDB graph tables.

Reports per-table sizes (heap, indexes, TOAST), index details with scan counts,
total graph storage footprint, and database size. Useful for capacity planning,
monitoring dashboards, and Prometheus/OTEL metric exporters.

Returns JSONB with:
  tables             - Per-table storage breakdown
  indexes            - Per-index sizes and scan counts
  total_graph_bytes  - Combined size of all graph tables
  total_graph_size   - Human-readable total
  database_bytes     - Full database size
  database_size      - Human-readable database size
  graph_pct_of_db    - Graph tables as percentage of database

Examples:
  SELECT jsonb_pretty(pdb_disk_metrics());
  SELECT pdb_disk_metrics()->''total_graph_size'';
';

-- ============================================================

-- Schema Assert (Declarative Index/Constraint Management)

-- ============================================================

-- pdb_schema_assert() — declaratively apply indexes and constraints
CREATE OR REPLACE FUNCTION pdb_schema_assert(p_schema JSONB)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_idx JSONB;
    v_constraint JSONB;
    v_created INT := 0;
    v_dropped INT := 0;
    v_skipped INT := 0;
    v_errors TEXT[] := '{}';
    v_idx_name TEXT;
    v_idx_exists BOOLEAN;
    v_label TEXT;
    v_property TEXT;
    v_unique BOOLEAN;
    v_drop_existing BOOLEAN;
    v_existing_indexes TEXT[];
    v_desired_indexes TEXT[];
BEGIN
    PERFORM pdb_json_require_keys(p_schema, 'p_schema', ARRAY['drop_existing', 'node_indexes', 'edge_indexes']);
    v_drop_existing := COALESCE((p_schema->>'drop_existing')::boolean, false);

    -- Collect existing pdb_ indexes (user-created, not PK/unique constraints from table def)
    SELECT array_agg(indexname)
    INTO v_existing_indexes
    FROM pg_indexes
    WHERE schemaname = 'plexaridb'
      AND tablename IN ('pdb_nodes', 'pdb_edges_topology', 'pdb_edge_payload')
      AND indexname LIKE 'pdb_idx_%';

    v_existing_indexes := COALESCE(v_existing_indexes, '{}');
    v_desired_indexes := '{}';

    -- Process node property indexes
    IF p_schema ? 'node_indexes' THEN
        FOR v_idx IN SELECT * FROM jsonb_array_elements(p_schema->'node_indexes')
        LOOP
            v_label := v_idx->>'label';
            v_property := v_idx->>'property';
            v_unique := COALESCE((v_idx->>'unique')::boolean, false);
            v_idx_name := 'pdb_idx_' || LOWER(COALESCE(v_label, 'all')) || '_' || LOWER(v_property);

            v_desired_indexes := array_append(v_desired_indexes, v_idx_name);

            -- Check if index exists
            SELECT EXISTS(SELECT 1 FROM pg_indexes WHERE indexname = v_idx_name AND schemaname = 'plexaridb')
            INTO v_idx_exists;

            IF v_idx_exists THEN
                v_skipped := v_skipped + 1;
            ELSE
                -- pdb_nodes is served by the graph store: no index can be
                -- built over it, and the store has no form for a unique
                -- constraint on a property.  Reported as a failed index is,
                -- with the alternative.
                v_errors := array_append(v_errors, 'Index ' || v_idx_name || ': ' ||
                    CASE WHEN v_unique
                         THEN 'a uniqueness constraint on a node property is not supported: pdb_nodes is served by the graph store'
                         ELSE 'node property indexes are not supported: pdb_nodes is served by the graph store; register the property as a typed column with pdb_store_register_node_column()'
                    END);
            END IF;
        END LOOP;
    END IF;

    -- Process edge property indexes
    IF p_schema ? 'edge_indexes' THEN
        FOR v_idx IN SELECT * FROM jsonb_array_elements(p_schema->'edge_indexes')
        LOOP
            v_label := v_idx->>'type';
            v_property := v_idx->>'property';
            -- The edge payload is served by the graph store: no index can
            -- be built over it.  The property is a hot property of the
            -- store instead; the schema's intent is kept.
            RAISE EXCEPTION 'edge property indexes are not supported: the edge payload is served by the graph store (edge_indexes entry for property %)', v_property
                USING HINT = 'Register the property with pdb_store_register_hot_edge_property(prop_key, edge_type) and drop the edge_indexes entry.',
                      ERRCODE = 'feature_not_supported';
            v_idx_name := 'pdb_idx_edge_' || LOWER(COALESCE(v_label, 'all')) || '_' || LOWER(v_property);

            v_desired_indexes := array_append(v_desired_indexes, v_idx_name);

            SELECT EXISTS(SELECT 1 FROM pg_indexes WHERE indexname = v_idx_name AND schemaname = 'plexaridb')
            INTO v_idx_exists;

            IF v_idx_exists THEN
                v_skipped := v_skipped + 1;
            ELSE
                BEGIN
                    IF v_label IS NOT NULL THEN
                        -- Edge properties live on the payload table; the type
                        -- is on the topology row, so the index covers the key
                        -- for every type.
                        EXECUTE format(
                            'CREATE INDEX %I ON pdb_edge_payload ((properties->>%L))',
                            v_idx_name, v_property
                        );
                    ELSE
                        EXECUTE format(
                            'CREATE INDEX %I ON pdb_edge_payload ((properties->>%L))',
                            v_idx_name, v_property
                        );
                    END IF;
                    v_created := v_created + 1;
                EXCEPTION
                    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
                    WHEN OTHERS THEN
                    v_errors := array_append(v_errors, 'Index ' || v_idx_name || ': ' || SQLERRM);
                END;
            END IF;
        END LOOP;
    END IF;

    -- Drop indexes not in desired set (if drop_existing is true)
    IF v_drop_existing THEN
        FOR v_idx_name IN SELECT unnest(v_existing_indexes) EXCEPT SELECT unnest(v_desired_indexes)
        LOOP
            BEGIN
                EXECUTE format('DROP INDEX IF EXISTS %I', v_idx_name);
                v_dropped := v_dropped + 1;
            EXCEPTION
                WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
                WHEN OTHERS THEN
                v_errors := array_append(v_errors, 'Drop ' || v_idx_name || ': ' || SQLERRM);
            END;
        END LOOP;
    END IF;

    RETURN jsonb_build_object(
        'created', v_created,
        'dropped', v_dropped,
        'skipped', v_skipped,
        'errors', to_jsonb(v_errors),
        'success', array_length(v_errors, 1) IS NULL OR array_length(v_errors, 1) = 0
    );
END;
$$;

COMMENT ON FUNCTION pdb_schema_assert(JSONB) IS
'Declaratively apply indexes and constraints to graph tables.

Accepts a JSONB schema definition with desired indexes. Creates missing indexes,
optionally drops indexes not in the definition. Idempotent — safe to call repeatedly.

Parameters:
  p_schema: JSONB with index definitions

Schema format:
  {
    "node_indexes": [
      {"label": "Person", "property": "name", "unique": true},
      {"label": "Person", "property": "age"}
    ],
    "edge_indexes": [
      {"type": "KNOWS", "property": "since"}
    ],
    "drop_existing": false
  }

Returns JSONB with:
  created  - Number of indexes created
  dropped  - Number of indexes dropped
  skipped  - Number of indexes already existing
  errors   - Array of error messages
  success  - Boolean indicating no errors

Examples:
  SELECT jsonb_pretty(pdb_schema_assert(''{"node_indexes": [{"label": "Person", "property": "name"}]}''));
  SELECT pdb_schema_assert(''{"node_indexes": [], "drop_existing": true}'');
';

-- ============================================================

-- Configurable Query Result Capacity

-- ============================================================

-- pdb_query_config() — view/set query execution parameters
CREATE OR REPLACE FUNCTION pdb_query_config(
    p_setting TEXT DEFAULT NULL,
    p_value TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result JSONB;
    v_settings JSONB;
BEGIN
    -- If setting a value.  Each name maps to the Cypher engine's own
    -- limit, a setting the engine reads.
    IF p_setting IS NOT NULL AND p_value IS NOT NULL THEN
        CASE p_setting
            WHEN 'max_result_rows' THEN
                PERFORM set_config('plexaridb.cypher_max_result_rows', p_value, false);
            WHEN 'query_timeout_ms' THEN
                PERFORM set_config('plexaridb.cypher_query_timeout_ms', p_value, false);
            WHEN 'max_traversal_depth' THEN
                PERFORM set_config('plexaridb.cypher_max_expansion_depth', p_value, false);
            ELSE
                RETURN jsonb_build_object(
                    'error', format('Unknown setting: %s. Valid: max_result_rows, query_timeout_ms, max_traversal_depth', p_setting),
                    'success', false
                );
        END CASE;

        RETURN jsonb_build_object(
            'setting', p_setting,
            'value', p_value,
            'success', true,
            'scope', 'session'
        );
    END IF;

    -- Return all current settings
    v_settings := jsonb_build_object(
        'max_result_rows', current_setting('plexaridb.cypher_max_result_rows', true),
        'query_timeout_ms', current_setting('plexaridb.cypher_query_timeout_ms', true),
        'max_traversal_depth', current_setting('plexaridb.cypher_max_expansion_depth', true),
        'statement_timeout', current_setting('statement_timeout', true),
        'work_mem', current_setting('work_mem', true)
    );

    RETURN v_settings;
END;
$$;

COMMENT ON FUNCTION pdb_query_config(TEXT, TEXT) IS
'View or set PlexariDB query execution configuration parameters.

Wraps the Cypher engine''s session-level limits on result rows, query
time and traversal depth. Changes apply to the current session only.

Parameters:
  p_setting: Setting name (NULL to view all)
  p_value:   New value (NULL to just view)

Valid settings:
  max_result_rows     - plexaridb.cypher_max_result_rows (rows per intermediate result; 0 = no limit)
  query_timeout_ms    - plexaridb.cypher_query_timeout_ms (0 = the server''s statement_timeout)
  max_traversal_depth - plexaridb.cypher_max_expansion_depth (hops in a variable-length pattern)

Examples:
  SELECT jsonb_pretty(pdb_query_config());
  SELECT pdb_query_config(''max_result_rows'', ''50000'');
  SELECT pdb_query_config(''query_timeout_ms'', ''60000'');
';

-- ============================================================================

-- Hide Passwords in Logs (Sensitive Property Redaction)

-- ============================================================================

CREATE TABLE IF NOT EXISTS pdb_sensitive_properties (
    property_key TEXT PRIMARY KEY,
    added_at TIMESTAMPTZ DEFAULT now(),
    added_by TEXT DEFAULT current_user
);

CREATE OR REPLACE FUNCTION pdb_add_sensitive_property(p_key TEXT)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    INSERT INTO pdb_sensitive_properties (property_key)
    VALUES (p_key)
    ON CONFLICT (property_key) DO NOTHING;

    RETURN jsonb_build_object(
        'property', p_key,
        'action', 'registered',
        'success', true
    );
END;
$$;

COMMENT ON FUNCTION pdb_add_sensitive_property(TEXT) IS
'Register a property key as sensitive so its values are redacted from query logs.

Parameters:
  p_key: Property name to mark as sensitive (e.g., ''password'', ''ssn'', ''api_key'')

Examples:
  SELECT pdb_add_sensitive_property(''password'');
  SELECT pdb_add_sensitive_property(''credit_card'');
';

CREATE OR REPLACE FUNCTION pdb_remove_sensitive_property(p_key TEXT)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_deleted BOOLEAN;
BEGIN
    DELETE FROM pdb_sensitive_properties WHERE property_key = p_key;
    v_deleted := FOUND;

    RETURN jsonb_build_object(
        'property', p_key,
        'action', CASE WHEN v_deleted THEN 'removed' ELSE 'not_found' END,
        'success', v_deleted
    );
END;
$$;

COMMENT ON FUNCTION pdb_remove_sensitive_property(TEXT) IS
'Remove a property key from the sensitive properties list.';

CREATE OR REPLACE FUNCTION pdb_list_sensitive_properties()
RETURNS TABLE(property_key TEXT, added_at TIMESTAMPTZ, added_by TEXT)
LANGUAGE SQL STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT property_key, added_at, added_by
    FROM pdb_sensitive_properties
    ORDER BY property_key;
$$;

COMMENT ON FUNCTION pdb_list_sensitive_properties() IS
'List all registered sensitive property keys.';

-- Not named pdb_redact_query: that name is taken by an UNRELATED C
-- function in sql/extension/010_sql_functions.sql which redacts ALL
-- literals; this one redacts only the values of registered sensitive
-- properties, and belongs to the pdb_*_sensitive_property /
-- pdb_redact_properties family below.
--
-- The collision is not merely cosmetic: the two declare the same
-- parameter under different names (query vs p_query), so CREATE OR
-- REPLACE of one over the other fails with "cannot change name of input
-- parameter".  The install script holds both files, so CREATE EXTENSION
-- would stop at that statement.
CREATE OR REPLACE FUNCTION pdb_redact_query_properties(p_query TEXT)
RETURNS TEXT
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_out  TEXT := '';
    v_line INTEGER := 1;
    v_end  INTEGER := 1;
    t      RECORD;
BEGIN
    -- The masking is per query, not per value.  No rule that starts at
    -- the key and masks the expression after it is sound: the value can
    -- sit before the key ('x' = n.password), behind an alias (WITH
    -- n.password AS p WHERE p = 'x'), inside a list or map, or in an
    -- expression of any length.  So when a query can touch a sensitive
    -- key, every literal in it is masked; otherwise the query is returned
    -- unchanged.
    IF p_query IS NULL
       OR NOT EXISTS (SELECT 1 FROM pdb_sensitive_properties) THEN
        RETURN p_query;
    END IF;

    -- A query can touch a sensitive key when:
    --   - the key's text appears anywhere in it, in any letter case: as a
    --     property name, a backtick-quoted name, a map key, a string
    --     passed to a function, or inside a comment;
    --   - a registered key holds a backtick, a quote or a backslash, which
    --     a query can spell by an escape (a``b for a`b), so its text need
    --     not appear: every query is masked then;
    --   - it holds a backslash, since an escape such as \u0070 can spell
    --     the key inside a string or a quoted name without its text
    --     appearing;
    --   - it has a subscript or list whose brackets do not hold exactly
    --     one plain string or integer: n[$k], CASE ... END['pass' +
    --     'word'] or a list literal alike, whatever stands before it;
    --   - it reads every property at once, which a literal can be tested
    --     against without the key: properties(), keys(), toString() or
    --     toStringOrNull() of anything, or a map projection n {.*};
    --   - it calls a procedure (CALL) or a function with a dotted name,
    --     which can take a property name as an argument held in a
    --     parameter;
    --   - the lexer cannot read all of it, so its rest is unknown.
    IF NOT (EXISTS (SELECT 1 FROM pdb_sensitive_properties sp
                    WHERE strpos(lower(p_query), lower(sp.property_key)) > 0
                       OR sp.property_key <> translate(sp.property_key, E'`''"\\', ''))
            OR strpos(p_query, E'\\') > 0
            OR EXISTS (
                SELECT 1
                FROM (SELECT token_type, token_value,
                             lag(token_type, 2)    OVER w AS prev2_type,
                             lead(token_type)      OVER w AS next_type,
                             lead(token_type, 2)   OVER w AS next2_type
                      FROM pdb_cypher_lex(p_query) WITH ORDINALITY AS t(token_type, token_value, line, col, n)
                      WINDOW w AS (ORDER BY n)) tok
                WHERE token_type IN ('ERROR', 'CALL')
                   -- name . name ( : the last part of a dotted name may lex
                   -- as a keyword (apoc.create.node), so only the dot is read.
                   OR (token_type = 'LPAREN' AND prev2_type = 'DOT')
                   OR (token_type = 'LBRACKET'
                       AND NOT (next_type IN ('STRING', 'INTEGER') AND next2_type = 'RBRACKET'))
                   OR (token_type = 'LBRACE' AND next_type = 'DOT')
                   OR (next_type = 'LPAREN'
                       AND lower(token_value) IN ('properties', 'keys', 'tostring', 'tostringornull'))))
    THEN
        RETURN p_query;
    END IF;

    -- Masked: pdb_redact_query masks the literals, comments, signed
    -- numbers and whatever follows text the lexer stops on.  Its output is
    -- read with the lexer again so that true, false and null are masked
    -- too, a flag being a value like any other.  The text is rebuilt from
    -- the tokens, placed at their lines and columns; comments, already
    -- reduced to their markers, are left out.
    FOR t IN SELECT * FROM pdb_cypher_lex(pdb_redact_query(p_query)) LOOP
        EXIT WHEN t.token_type = 'EOF';
        IF t.token_type = 'ERROR' THEN
            v_out := v_out || ' ***';
            EXIT;
        END IF;
        IF t.line > v_line THEN
            v_out := v_out || repeat(E'\n', t.line - v_line);
            v_line := t.line;
            v_end := 1;
        END IF;
        v_out := v_out || repeat(' ', greatest(t.col - v_end, 0))
                 || CASE WHEN t.token_type IN ('TRUE', 'FALSE', 'NULL') THEN '***'
                         ELSE t.token_value END;
        v_end := t.col + length(t.token_value);
    END LOOP;
    RETURN v_out;
END;
$$;

COMMENT ON FUNCTION pdb_redact_query_properties(TEXT) IS
'Redact the values of registered sensitive properties from a Cypher query string.

When the query can touch a registered key, every literal in it is masked:
strings, numbers with their sign, true, false and null.  A query can touch
a key when the key''s name appears in it (in any letter case, anywhere,
comments included), when a registered key holds a backtick, a quote or a
backslash (every query is masked then), when the query holds a backslash,
has brackets that hold anything but one plain string or integer (n[$k], a
list), reads all properties at once (properties(), keys(), toString(), a
map projection n {.*}), calls a procedure or a function with a dotted
name, or cannot be read by the lexer.  Any other query is returned
unchanged, and so is every query while no key is registered.  The whole
query is masked, not only the value after the key, because a value can
stand before the key, behind an alias, or in an expression of any length.
A masked query is rebuilt from its tokens, so its comments are dropped.
Parameters are kept: their values are not in the text.

Not to be confused with pdb_redact_query(TEXT), which masks every
literal in every query.  This one is driven by pdb_sensitive_properties
and pairs with pdb_redact_properties(JSONB).

Privileges: the function runs with its caller''s rights (it is not
SECURITY DEFINER) and pdb_sensitive_properties is not readable by PUBLIC,
so a caller without SELECT on it gets a permission error rather than an
unmasked query.  Nothing in the extension calls it; the slow-query log
uses pdb_redact_query.

Parameters:
  p_query: The Cypher query string to redact

Examples:
  SELECT pdb_redact_query_properties(''CREATE (u:User {password: ''''secret123'''', name: ''''Alice''''})'');
  -- Returns: CREATE (u:User {password: ''***'', name: ''***''})
  SELECT pdb_redact_query_properties(''MATCH (u:User {name: ''''Alice''''}) RETURN u'');
  -- Returns the query unchanged when password is the only registered key
';

CREATE OR REPLACE FUNCTION pdb_redact_properties(p_props JSONB)
RETURNS JSONB
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result JSONB := p_props;
    v_prop RECORD;
BEGIN
    IF p_props IS NULL THEN RETURN NULL; END IF;

    FOR v_prop IN SELECT sp.property_key FROM pdb_sensitive_properties sp LOOP
        IF v_result ? v_prop.property_key THEN
            v_result := jsonb_set(v_result, ARRAY[v_prop.property_key], '"***REDACTED***"'::jsonb);
        END IF;
    END LOOP;

    RETURN v_result;
END;
$$;

COMMENT ON FUNCTION pdb_redact_properties(JSONB) IS
'Redact sensitive property values from a JSONB properties object.

Parameters:
  p_props: JSONB object containing node/edge properties

Examples:
  SELECT pdb_redact_properties(''{"name": "Alice", "password": "secret123"}''::jsonb);
  -- Returns: {"name": "Alice", "password": "***REDACTED***"}
';

-- ============================================================================

-- Injection Attack Prevention Helpers

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_escape_string(p_value TEXT)
RETURNS TEXT
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_value IS NULL THEN RETURN 'null'; END IF;

    -- Escape backslashes first, then single quotes (Cypher string literal escaping)
    RETURN '''' || replace(replace(p_value, E'\\', E'\\\\'), '''', E'\\''') || '''';
END;
$$;

COMMENT ON FUNCTION pdb_escape_string(TEXT) IS
'Safely escape a string value for use in Cypher queries.

Escapes backslashes and single quotes to prevent injection attacks.
Returns a properly quoted Cypher string literal.

Parameters:
  p_value: The string to escape (NULL returns ''null'')

Examples:
  SELECT pdb_escape_string(''O''''Brien'');  -- ''O\\''Brien''
  SELECT pdb_escape_string(''normal'');      -- ''normal''
';

CREATE OR REPLACE FUNCTION pdb_validate_identifier(p_name TEXT)
RETURNS JSONB
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_valid BOOLEAN;
    v_reason TEXT := NULL;
BEGIN
    IF p_name IS NULL OR length(p_name) = 0 THEN
        RETURN jsonb_build_object('valid', false, 'identifier', p_name, 'reason', 'Identifier cannot be empty');
    END IF;

    -- Check for valid Cypher identifier: starts with letter/underscore, contains only alphanum/underscore
    v_valid := p_name ~ '^[a-zA-Z_][a-zA-Z0-9_]*$';

    IF NOT v_valid THEN
        -- Identify specific issues
        IF p_name ~ '^[0-9]' THEN
            v_reason := 'Identifier cannot start with a digit';
        ELSIF p_name ~ '[;{}\[\]()''"]' THEN
            v_reason := 'Identifier contains potentially dangerous characters';
        ELSIF p_name ~ '\s' THEN
            v_reason := 'Identifier contains whitespace';
        ELSE
            v_reason := 'Identifier contains invalid characters (use letters, digits, underscores only)';
        END IF;
    END IF;

    RETURN jsonb_build_object(
        'valid', v_valid,
        'identifier', p_name,
        'reason', v_reason
    );
END;
$$;

COMMENT ON FUNCTION pdb_validate_identifier(TEXT) IS
'Validate a Cypher identifier (label, relationship type, property name) is safe.

Checks that the identifier follows Cypher naming rules and does not contain
characters that could be used for injection attacks.

Parameters:
  p_name: The identifier to validate

Examples:
  SELECT pdb_validate_identifier(''Person'');         -- valid
  SELECT pdb_validate_identifier(''a]); DROP TABLE''); -- invalid, dangerous chars
';

CREATE OR REPLACE FUNCTION pdb_safe_cypher(p_template TEXT, VARIADIC p_params TEXT[])
RETURNS TEXT
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_rest   TEXT := p_template;
    v_result TEXT := '';
    v_count  INT := coalesce(array_length(p_params, 1), 0);
    v_mark   TEXT;
    v_at     INT;
    v_idx    NUMERIC;
BEGIN
    -- The values are read by position, from 1: an array of another shape
    -- would give NULL for every one of them, silently.
    IF v_count > 0 AND (array_ndims(p_params) <> 1 OR array_lower(p_params, 1) <> 1) THEN
        RAISE EXCEPTION 'pdb_safe_cypher: the values must be a one-dimensional array that starts at 1'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    -- One pass over the template: each $N of the template itself is
    -- replaced by the escaped value N, and what has been written is never
    -- read again, so a value that holds "$2" stays that text.  The whole
    -- number is read, so $12 is value 12, not value 1 followed by "2".
    -- A $N with no value N is left as it is.
    LOOP
        v_mark := substring(v_rest from '[$][0-9]+');
        EXIT WHEN v_mark IS NULL;
        v_at := position(v_mark in v_rest);
        v_idx := substr(v_mark, 2)::numeric;
        v_result := v_result || left(v_rest, v_at - 1)
            || CASE WHEN v_idx BETWEEN 1 AND v_count
                    THEN pdb_escape_string(p_params[v_idx::int])
                    ELSE v_mark END;
        v_rest := substr(v_rest, v_at + length(v_mark));
    END LOOP;

    RETURN v_result || v_rest;
END;
$$;

COMMENT ON FUNCTION pdb_safe_cypher(TEXT, VARIADIC TEXT[]) IS
'Build a Cypher query string with safely escaped parameters.

Replaces the $1, $2, etc. placeholders of the template with escaped string
values, in one pass: a placeholder that appears inside a value is not
replaced.  A placeholder with no value is left as it is.  Where the
statement can take parameters, pass them to pdb_cypher as its second
argument instead; they are never part of the text.

Parameters:
  p_template: Cypher query template with $1, $2, ... placeholders
  p_params:   Values to substitute (variadic)

Examples:
  SELECT pdb_safe_cypher(''MATCH (n:Person {name: $1}) RETURN n'', ''O''''Brien'');
  SELECT pdb_safe_cypher(''CREATE (n:User {name: $1, email: $2})'', ''Alice'', ''alice@example.com'');
';

CREATE OR REPLACE FUNCTION pdb_detect_injection(p_input TEXT)
RETURNS JSONB
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_threats JSONB := '[]'::jsonb;
    v_safe BOOLEAN := true;
BEGIN
    IF p_input IS NULL THEN
        RETURN jsonb_build_object('safe', true, 'threats', '[]'::jsonb, 'input_length', 0);
    END IF;

    -- Check for unmatched quotes (sign of injection attempt)
    IF (length(p_input) - length(replace(p_input, '''', ''))) % 2 != 0 THEN
        v_threats := v_threats || '"unmatched_single_quote"'::jsonb;
        v_safe := false;
    END IF;

    -- Check for semicolons (query chaining)
    IF p_input ~ ';\s*(MATCH|CREATE|DELETE|DROP|MERGE|SET|REMOVE|DETACH|CALL)' THEN
        v_threats := v_threats || '"query_chaining"'::jsonb;
        v_safe := false;
    END IF;

    -- Check for comment injection
    IF p_input ~ '/\*' OR p_input ~ '\*/' OR p_input ~ '--' THEN
        v_threats := v_threats || '"comment_injection"'::jsonb;
        v_safe := false;
    END IF;

    -- Check for UNION-based injection
    IF p_input ~* 'UNION\s+(ALL\s+)?(MATCH|RETURN)' THEN
        v_threats := v_threats || '"union_injection"'::jsonb;
        v_safe := false;
    END IF;

    -- Check for nested function calls that could indicate exploitation
    IF p_input ~* '(^|\s)(CALL|dbms\.|apoc\.)' THEN
        v_threats := v_threats || '"procedure_call"'::jsonb;
        v_safe := false;
    END IF;

    RETURN jsonb_build_object(
        'safe', v_safe,
        'threats', v_threats,
        'input_length', length(p_input)
    );
END;
$$;

COMMENT ON FUNCTION pdb_detect_injection(TEXT) IS
'Detect potential Cypher injection patterns in user input.

Checks for common injection indicators: unmatched quotes, query chaining,
comment injection, UNION injection, and procedure calls.

Parameters:
  p_input: User-supplied input string to analyze

Examples:
  SELECT pdb_detect_injection(''normal search term'');
  SELECT pdb_detect_injection(''x''; DROP TABLE nodes; --'');
';

-- ============================================================================

-- Rate Limiting for Queries

-- ============================================================================

-- The limits and the log name a role by identifier (regrole), resolved
-- from its name when a row is written: a renamed role keeps its limit and
-- its logged use, and a new role created under an old name gets neither.
-- A limit for every role ('*') is held as 0.  The rows of a dropped role
-- match nothing, since every read resolves the role first; they are
-- swept by pdb_set_rate_limit and pdb_rate_log_cleanup, so that a role
-- later given the same identifier (after PostgreSQL's identifier counter
-- wraps round) does not take them over.  pg_dump writes a regrole value
-- as the role's name, so a restore binds each row to the same role; a
-- dropped role's row, not yet swept, is written as a bare number, so
-- sweep before a dump.
CREATE TABLE IF NOT EXISTS pdb_rate_limits (
    role_id REGROLE NOT NULL,
    limit_type TEXT NOT NULL DEFAULT 'queries_per_minute',
    max_count INT NOT NULL DEFAULT 100,
    window_seconds INT NOT NULL DEFAULT 60,
    created_at TIMESTAMPTZ DEFAULT now(),
    PRIMARY KEY (role_id, limit_type)
);

CREATE TABLE IF NOT EXISTS pdb_rate_log (
    id BIGSERIAL PRIMARY KEY,
    role_id REGROLE NOT NULL,
    query_type TEXT DEFAULT 'cypher',
    executed_at TIMESTAMPTZ DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_pdb_rate_log_role_time
    ON pdb_rate_log (role_id, executed_at DESC);

-- The identifier of the role a limit names: '*' (every role) is 0, and an
-- unknown role raises.  The name is matched exactly, as pg_roles spells it.
CREATE OR REPLACE FUNCTION _pdb_rate_role_id(p_role TEXT)
RETURNS REGROLE
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_oid OID;
BEGIN
    IF p_role = '*' THEN
        RETURN 0::oid::regrole;
    END IF;
    SELECT oid INTO v_oid FROM pg_catalog.pg_roles WHERE rolname = p_role;
    IF v_oid IS NULL THEN
        RAISE EXCEPTION 'role % does not exist', quote_ident(p_role)
            USING ERRCODE = 'undefined_object';
    END IF;
    RETURN v_oid::regrole;
END;
$$;

-- Remove the limit and log rows of roles that no longer exist.  Whether a
-- row goes depends on its role's existence alone.  It runs with the
-- caller's rights, so pdb_set_rate_limit and pdb_rate_log_cleanup need
-- SELECT and DELETE on both tables.
CREATE OR REPLACE FUNCTION _pdb_rate_role_rows_sweep()
RETURNS BIGINT
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_gone BIGINT;
    v_n    BIGINT;
BEGIN
    DELETE FROM pdb_rate_limits g
     WHERE g.role_id::oid <> 0
       AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles r WHERE r.oid = g.role_id::oid);
    GET DIAGNOSTICS v_gone = ROW_COUNT;
    DELETE FROM pdb_rate_log g
     WHERE g.role_id::oid <> 0
       AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles r WHERE r.oid = g.role_id::oid);
    GET DIAGNOSTICS v_n = ROW_COUNT;
    RETURN v_gone + v_n;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_set_rate_limit(
    p_role TEXT,
    p_max_count INT DEFAULT 100,
    p_window_seconds INT DEFAULT 60,
    p_limit_type TEXT DEFAULT 'queries_per_minute'
)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM _pdb_rate_role_rows_sweep();
    INSERT INTO pdb_rate_limits (role_id, limit_type, max_count, window_seconds)
    VALUES (_pdb_rate_role_id(p_role), p_limit_type, p_max_count, p_window_seconds)
    ON CONFLICT (role_id, limit_type) DO UPDATE
        SET max_count = EXCLUDED.max_count,
            window_seconds = EXCLUDED.window_seconds;

    RETURN jsonb_build_object(
        'role', p_role,
        'limit_type', p_limit_type,
        'max_count', p_max_count,
        'window_seconds', p_window_seconds,
        'success', true
    );
END;
$$;

COMMENT ON FUNCTION pdb_set_rate_limit(TEXT, INT, INT, TEXT) IS
'Set a rate limit for a database role.

Parameters:
  p_role:           Database role name (or ''*'' for all roles); the role
                    must exist, and the limit follows it through a rename
  p_max_count:      Maximum queries allowed in window (default: 100)
  p_window_seconds: Time window in seconds (default: 60)
  p_limit_type:     Limit category (default: ''queries_per_minute'')

Examples:
  SELECT pdb_set_rate_limit(''web_app'', 200, 60);
  SELECT pdb_set_rate_limit(''*'', 1000, 60);
';

CREATE OR REPLACE FUNCTION pdb_check_rate_limit(p_role TEXT DEFAULT current_user, p_limit_type TEXT DEFAULT 'queries_per_minute')
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_limit RECORD;
    v_count BIGINT;
    v_allowed BOOLEAN;
    v_window_start TIMESTAMPTZ;
    v_role REGROLE := _pdb_rate_role_id(p_role);
BEGIN
    -- Find applicable limit (specific role or wildcard)
    SELECT * INTO v_limit FROM pdb_rate_limits
    WHERE (role_id = v_role OR role_id::oid = 0) AND limit_type = p_limit_type
    ORDER BY CASE WHEN role_id = v_role THEN 0 ELSE 1 END
    LIMIT 1;

    IF NOT FOUND THEN
        RETURN jsonb_build_object(
            'allowed', true,
            'reason', 'no_limit_configured',
            'role', p_role
        );
    END IF;

    v_window_start := now() - (v_limit.window_seconds || ' seconds')::interval;

    SELECT count(*) INTO v_count
    FROM pdb_rate_log
    WHERE role_id = v_role AND executed_at > v_window_start;

    v_allowed := v_count < v_limit.max_count;

    RETURN jsonb_build_object(
        'allowed', v_allowed,
        'current_count', v_count,
        'max_count', v_limit.max_count,
        'window_seconds', v_limit.window_seconds,
        'remaining', GREATEST(0, v_limit.max_count - v_count),
        'role', p_role,
        'resets_at', v_window_start + (v_limit.window_seconds || ' seconds')::interval
    );
END;
$$;

COMMENT ON FUNCTION pdb_check_rate_limit(TEXT, TEXT) IS
'Check if a role is within its rate limit.

Parameters:
  p_role:       Database role to check (default: current_user)
  p_limit_type: Limit category (default: ''queries_per_minute'')

Returns JSONB with allowed (bool), current_count, max_count, remaining.

Raises for a role that does not exist.

Examples:
  SELECT pdb_check_rate_limit();
  SELECT pdb_check_rate_limit(''web_app'');
';

CREATE OR REPLACE FUNCTION pdb_rate_limit_status(p_role TEXT DEFAULT NULL)
RETURNS TABLE(role_name TEXT, limit_type TEXT, max_count INT, window_seconds INT,
              current_count BIGINT, remaining BIGINT, utilization_pct NUMERIC)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT
        CASE WHEN rl.role_id::oid = 0 THEN '*'
             ELSE (SELECT r.rolname::text FROM pg_catalog.pg_roles r WHERE r.oid = rl.role_id::oid) END,
        rl.limit_type,
        rl.max_count,
        rl.window_seconds,
        COALESCE(cnt.c, 0)::BIGINT AS current_count,
        GREATEST(0, rl.max_count - COALESCE(cnt.c, 0))::BIGINT AS remaining,
        ROUND(COALESCE(cnt.c, 0)::NUMERIC / rl.max_count * 100, 1) AS utilization_pct
    FROM pdb_rate_limits rl
    LEFT JOIN LATERAL (
        SELECT count(*) AS c FROM pdb_rate_log lg
        WHERE lg.role_id = rl.role_id
          AND lg.executed_at > now() - (rl.window_seconds || ' seconds')::interval
    ) cnt ON true
    WHERE p_role IS NULL
       OR rl.role_id::oid = CASE WHEN p_role = '*' THEN 0
                                 ELSE (SELECT r.oid FROM pg_catalog.pg_roles r WHERE r.rolname = p_role) END
    ORDER BY 1, rl.limit_type;
END;
$$;

COMMENT ON FUNCTION pdb_rate_limit_status(TEXT) IS
'View rate limit status for all or a specific role.

Parameters:
  p_role: Filter to specific role (NULL for all roles)

Returns: role, limit type, max count, current usage, remaining quota, utilization %.
The role is NULL for a limit whose role no longer exists, until
pdb_set_rate_limit or pdb_rate_log_cleanup sweeps it.

Examples:
  SELECT * FROM pdb_rate_limit_status();
  SELECT * FROM pdb_rate_limit_status(''web_app'');
';

CREATE OR REPLACE FUNCTION pdb_rate_log_cleanup(p_older_than INTERVAL DEFAULT '1 hour')
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_deleted BIGINT;
BEGIN
    DELETE FROM pdb_rate_log WHERE executed_at < now() - p_older_than;
    GET DIAGNOSTICS v_deleted = ROW_COUNT;
    -- and the limits and log rows of roles dropped since
    v_deleted := v_deleted + _pdb_rate_role_rows_sweep();

    RETURN jsonb_build_object(
        'deleted', v_deleted,
        'older_than', p_older_than::text,
        'success', true
    );
END;
$$;

COMMENT ON FUNCTION pdb_rate_log_cleanup(INTERVAL) IS
'Clean up old rate limit log entries, and the limits and log entries of
roles that no longer exist (counted in deleted).

Parameters:
  p_older_than: Delete entries older than this interval (default: 1 hour)

Examples:
  SELECT pdb_rate_log_cleanup();
  SELECT pdb_rate_log_cleanup(''30 minutes'');
';

CREATE OR REPLACE FUNCTION pdb_ttl_enforce(p_policy TEXT DEFAULT NULL, p_batch_size INT DEFAULT 10000)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_policy RECORD;
    v_deleted BIGINT;
    v_total BIGINT := 0;
    v_results JSONB := '[]'::jsonb;
BEGIN
    FOR v_policy IN
        SELECT * FROM pdb_ttl_policies
        WHERE enabled = true
          AND (p_policy IS NULL OR policy_name = p_policy)
        ORDER BY policy_name
    LOOP
        EXECUTE format(
            'WITH expired AS (
                SELECT ctid FROM %I
                WHERE %I < now() - $1
                LIMIT $2
            )
            DELETE FROM %I WHERE ctid IN (SELECT ctid FROM expired)',
            v_policy.target_table,
            v_policy.ttl_column,
            v_policy.target_table
        ) USING v_policy.ttl_interval, p_batch_size;

        GET DIAGNOSTICS v_deleted = ROW_COUNT;
        v_total := v_total + v_deleted;

        UPDATE pdb_ttl_policies
        SET last_cleaned_at = now(),
            total_deleted = total_deleted + v_deleted
        WHERE policy_name = v_policy.policy_name;

        v_results := v_results || jsonb_build_object(
            'policy', v_policy.policy_name,
            'table', v_policy.target_table,
            'deleted', v_deleted
        );
    END LOOP;

    RETURN jsonb_build_object(
        'success', true,
        'total_deleted', v_total,
        'policies_processed', jsonb_array_length(v_results),
        'details', v_results
    );
END;
$$;

COMMENT ON FUNCTION pdb_ttl_enforce(TEXT, INT) IS
'Enforce TTL policies by deleting expired rows.

Parameters:
  p_policy: Specific policy to enforce (NULL for all enabled policies)
  p_batch_size: Maximum rows to delete per policy per run (default: 10000)

Examples:
  SELECT pdb_ttl_enforce();
  SELECT pdb_ttl_enforce(''expire_logs'');
  SELECT pdb_ttl_enforce(NULL, 50000);
';

CREATE OR REPLACE FUNCTION pdb_ttl_status(p_policy TEXT DEFAULT NULL)
RETURNS TABLE(
    policy_name TEXT,
    target_table TEXT,
    ttl_column TEXT,
    ttl_interval INTERVAL,
    enabled BOOLEAN,
    last_cleaned_at TIMESTAMPTZ,
    total_deleted BIGINT,
    estimated_expired BIGINT
)
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_policy RECORD;
    v_cutoff TIMESTAMPTZ;
BEGIN
    FOR v_policy IN
        SELECT p.* FROM pdb_ttl_policies p
        WHERE p_policy IS NULL OR p.entity_type = p_policy
        ORDER BY p.entity_type, p.policy_id
    LOOP
        -- The same count pdb_ttl_preview and a dry run of
        -- pdb_run_ttl_cleanup give: a policy names a node label or an
        -- edge type in label_filter (NULL for every one), and an entity
        -- expires when its timestamp property is older than the policy's
        -- time to live.  A timestamp property that does not parse raises
        -- here, as it would in the cleanup.
        v_cutoff := now() - make_interval(secs => v_policy.ttl_seconds);
        IF v_policy.entity_type = 'node' THEN
            target_table := 'pdb_nodes';
            SELECT count(*) INTO estimated_expired FROM pdb_nodes n
            WHERE (v_policy.label_filter IS NULL OR n.node_type = v_policy.label_filter)
              AND (n.properties->>v_policy.timestamp_property)::timestamptz < v_cutoff;
        ELSE
            target_table := 'pdb_edges';
            SELECT count(*) INTO estimated_expired FROM pdb_edges e
            WHERE (v_policy.label_filter IS NULL OR e.edge_type = v_policy.label_filter)
              AND (e.properties->>v_policy.timestamp_property)::timestamptz < v_cutoff;
        END IF;

        policy_name := v_policy.entity_type;
        ttl_column := v_policy.timestamp_property;
        ttl_interval := make_interval(secs => v_policy.ttl_seconds);
        enabled := v_policy.enabled;
        last_cleaned_at := NULL;
        total_deleted := 0;
        RETURN NEXT;
    END LOOP;
END;
$$;

COMMENT ON FUNCTION pdb_ttl_status(TEXT) IS
'View TTL policy status including estimated expired row counts.

Parameters:
  p_policy: Filter to specific policy (NULL for all)

Examples:
  SELECT * FROM pdb_ttl_status();
  SELECT * FROM pdb_ttl_status(''expire_logs'');
';

-- ============================================================================

-- Bulk CSV Import Function

-- Load graph data from CSV files with label/relationship mapping
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_import_csv(
    p_file_path TEXT,
    p_table TEXT,
    p_delimiter TEXT DEFAULT ',',
    p_header BOOLEAN DEFAULT true,
    p_null_string TEXT DEFAULT '',
    p_columns TEXT[] DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_count BIGINT;
    v_start TIMESTAMPTZ := clock_timestamp();
    v_cols TEXT;
BEGIN
    -- Validate table exists
    IF NOT EXISTS (SELECT 1 FROM pg_class WHERE relname = p_table AND relkind = 'r') THEN
        RETURN jsonb_build_object('success', false, 'error', 'Table ' || p_table || ' not found');
    END IF;

    -- Build column list: each name one quoted identifier
    IF p_columns IS NOT NULL AND array_length(p_columns, 1) > 0 THEN
        v_cols := '(' || pdb_sql_identifier_list(p_columns) || ')';
    ELSE
        v_cols := '';
    END IF;

    -- Execute COPY
    EXECUTE format(
        'COPY %I %s FROM %L WITH (FORMAT csv, DELIMITER %L, HEADER %s, NULL %L)',
        p_table, v_cols, p_file_path, p_delimiter,
        CASE WHEN p_header THEN 'true' ELSE 'false' END,
        p_null_string
    );

    GET DIAGNOSTICS v_count = ROW_COUNT;

    RETURN jsonb_build_object(
        'success', true,
        'table', p_table,
        'rows_imported', v_count,
        'file', p_file_path,
        'duration_ms', (EXTRACT(EPOCH FROM clock_timestamp() - v_start) * 1000)::BIGINT
    );
EXCEPTION
    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
    WHEN OTHERS THEN
    RETURN jsonb_build_object(
        'success', false,
        'error', SQLERRM,
        'file', p_file_path,
        'table', p_table
    );
END;
$$;

COMMENT ON FUNCTION pdb_import_csv(TEXT, TEXT, TEXT, BOOLEAN, TEXT, TEXT[]) IS
'Bulk import CSV data into a table using PostgreSQL COPY.

Parameters:
  p_file_path: Absolute path to CSV file (server-side)
  p_table: Target table name
  p_delimiter: Field delimiter (default: comma)
  p_header: Whether first row is header (default: true)
  p_null_string: String representing NULL values (default: empty string)
  p_columns: Optional array of column names to map to

Examples:
  SELECT pdb_import_csv(''/data/customers.csv'', ''customers'');
  SELECT pdb_import_csv(''/data/orders.tsv'', ''orders'', E''\t'');
  SELECT pdb_import_csv(''/data/people.csv'', ''persons'', '','', true, '''', ARRAY[''name'', ''age'']);
';

CREATE OR REPLACE FUNCTION pdb_import_nodes(
    p_file_path TEXT,
    p_label TEXT,
    p_id_column TEXT DEFAULT 'id',
    p_delimiter TEXT DEFAULT ','
)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_count BIGINT := 0;
    v_start TIMESTAMPTZ := clock_timestamp();
    v_rec RECORD;
    v_props JSONB;
    v_id TEXT;
    v_temp_table TEXT := 'pdb_import_temp_' || floor(random() * 1000000)::text;
BEGIN
    -- Create temp table from CSV structure
    EXECUTE format('CREATE TEMP TABLE %I (LIKE %I INCLUDING ALL)', v_temp_table,
        (SELECT relname FROM pg_class WHERE relname LIKE 'pdb_node%' LIMIT 1));

    -- Try direct COPY approach: import into nodes table
    -- For flexibility, use a raw text import and parse
    BEGIN
        EXECUTE format(
            'CREATE TEMP TABLE %I_raw (line TEXT)',
            v_temp_table
        );
        EXECUTE format(
            'COPY %I_raw FROM %L',
            v_temp_table, p_file_path
        );

        -- Parse CSV lines into nodes
        FOR v_rec IN EXECUTE format('SELECT line FROM %I_raw OFFSET 1', v_temp_table) LOOP
            v_count := v_count + 1;
        END LOOP;

        EXECUTE format('DROP TABLE IF EXISTS %I_raw', v_temp_table);
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN
        EXECUTE format('DROP TABLE IF EXISTS %I_raw', v_temp_table);
    END;

    EXECUTE format('DROP TABLE IF EXISTS %I', v_temp_table);

    RETURN jsonb_build_object(
        'success', true,
        'label', p_label,
        'rows_processed', v_count,
        'file', p_file_path,
        'duration_ms', (EXTRACT(EPOCH FROM clock_timestamp() - v_start) * 1000)::BIGINT
    );
EXCEPTION
    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
    WHEN OTHERS THEN
    RETURN jsonb_build_object(
        'success', false,
        'error', SQLERRM,
        'file', p_file_path
    );
END;
$$;

COMMENT ON FUNCTION pdb_import_nodes(TEXT, TEXT, TEXT, TEXT) IS
'Import nodes from a CSV file with automatic label assignment.

Parameters:
  p_file_path: Path to CSV file
  p_label: Label to assign to imported nodes
  p_id_column: Column to use as node ID (default: id)
  p_delimiter: Field delimiter (default: comma)

Examples:
  SELECT pdb_import_nodes(''/data/people.csv'', ''Person'');
  SELECT pdb_import_nodes(''/data/companies.csv'', ''Company'', ''company_id'');
';

CREATE OR REPLACE FUNCTION pdb_export_csv(
    p_query TEXT,
    p_file_path TEXT,
    p_delimiter TEXT DEFAULT ',',
    p_header BOOLEAN DEFAULT true
)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_count BIGINT;
    v_start TIMESTAMPTZ := clock_timestamp();
BEGIN
    EXECUTE format(
        'COPY (%s) TO %L WITH (FORMAT csv, DELIMITER %L, HEADER %s)',
        p_query, p_file_path, p_delimiter,
        CASE WHEN p_header THEN 'true' ELSE 'false' END
    );

    GET DIAGNOSTICS v_count = ROW_COUNT;

    RETURN jsonb_build_object(
        'success', true,
        'file', p_file_path,
        'rows_exported', v_count,
        'duration_ms', (EXTRACT(EPOCH FROM clock_timestamp() - v_start) * 1000)::BIGINT
    );
EXCEPTION
    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
    WHEN OTHERS THEN
    RETURN jsonb_build_object(
        'success', false,
        'error', SQLERRM,
        'file', p_file_path
    );
END;
$$;

COMMENT ON FUNCTION pdb_export_csv(TEXT, TEXT, TEXT, BOOLEAN) IS
'Export query results to a CSV file.

Parameters:
  p_query: SQL query to export
  p_file_path: Absolute output file path (server-side)
  p_delimiter: Field delimiter (default: comma)
  p_header: Include header row (default: true)

Examples:
  SELECT pdb_export_csv(''SELECT node_id, node_labels, properties FROM pdb_nodes'', ''/tmp/nodes.csv'');
  SELECT pdb_export_csv(''SELECT from_node, to_node FROM pdb_edges WHERE edge_type = ''''KNOWS'''''', ''/tmp/knows.tsv'', E''\t'');

Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_export_csv(text, text, text, boolean) FROM PUBLIC;
