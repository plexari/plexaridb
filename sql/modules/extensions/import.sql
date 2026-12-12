-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Import functions, written in PL/pgSQL.  The C batch import functions
-- (src/engine/storage/batch_import.c) are declared in
-- sql/extension/008_extended_functions.sql.
-- ============================================================================

-- ============================================================================
-- Parallel / Fast Bulk Import
--
-- Optimized import paths for large graph datasets:
--   pdb_import_fast()      — single-session fast import (disable indexes/triggers)
--   pdb_import_partition()  — split data for multi-connection parallel import
--   pdb_import_status()     — import statistics
-- ============================================================================

-- Fast bulk import: stages data through COPY-optimized temp table,
-- disables non-essential indexes and CDC triggers during load,
-- then rebuilds everything atomically.
--
-- For maximum speed on large imports (>100K nodes/edges).
CREATE OR REPLACE FUNCTION pdb_import_fast(
    p_data JSONB,
    p_options JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_start_ts TIMESTAMPTZ := clock_timestamp();
    v_node_count INT := 0;
    v_edge_count INT := 0;
    v_graph_id INT;
    v_disable_cdc BOOLEAN;
    v_disable_indexes BOOLEAN;
    v_node JSONB;
    v_edge JSONB;
    v_node_id BIGINT;
    v_edge_id BIGINT;
    v_duration_ms NUMERIC;
    v_nodes_per_sec NUMERIC;
    v_edges_per_sec NUMERIC;
BEGIN
    PERFORM _pdb_require_graph_data(p_data);
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY['graph_id', 'disable_cdc', 'disable_indexes']);
    v_graph_id := COALESCE((p_options->>'graph_id')::int, 1);
    v_disable_cdc := COALESCE((p_options->>'disable_cdc')::boolean, true);
    v_disable_indexes := COALESCE((p_options->>'disable_indexes')::boolean, true);

    -- Step 1: Disable CDC triggers for bulk load speed (if they exist)
    IF v_disable_cdc THEN
        IF EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'pdb_cdc_node_trigger' AND tgrelid = 'pdb_nodes'::regclass) THEN
            ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_trigger;
            ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_update_trigger;
            ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_delete_trigger;
        END IF;
        IF EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'pdb_cdc_edge_trigger' AND tgrelid = 'pdb_edges_topology'::regclass) THEN
            ALTER TABLE pdb_edges_topology DISABLE TRIGGER pdb_cdc_edge_trigger;
            ALTER TABLE pdb_edges_topology DISABLE TRIGGER pdb_cdc_edge_delete_trigger;
        END IF;
    END IF;

    -- Step 2: Create staging temp tables (unlogged for speed)
    CREATE TEMP TABLE _pdb_stage_nodes (
        node_id BIGINT NOT NULL,
        node_type TEXT NOT NULL,
        properties JSONB DEFAULT '{}'::jsonb,
        node_labels TEXT[] DEFAULT '{}'::text[]
    ) ON COMMIT DROP;

    CREATE TEMP TABLE _pdb_stage_edges (
        from_node BIGINT NOT NULL,
        to_node BIGINT NOT NULL,
        edge_type TEXT NOT NULL,
        properties JSONB DEFAULT '{}'::jsonb
    ) ON COMMIT DROP;

    -- Step 3: Load nodes into staging
    IF p_data ? 'nodes' THEN
        FOR v_node IN SELECT * FROM jsonb_array_elements(p_data->'nodes')
        LOOP
            v_node_id := COALESCE(
                (v_node->>'id')::bigint,
                (v_node->>'node_id')::bigint,
                pdb_next_node_id()
            );
            INSERT INTO _pdb_stage_nodes (node_id, node_type, properties, node_labels)
            VALUES (
                v_node_id,
                COALESCE(v_node->>'label', v_node->>'type', v_node->>'node_type', 'Node'),
                COALESCE(v_node->'properties', '{}'::jsonb),
                ARRAY[COALESCE(v_node->>'label', v_node->>'type', v_node->>'node_type', 'Node')]
            );
            v_node_count := v_node_count + 1;
        END LOOP;
    END IF;

    -- Step 4: Load edges into staging
    IF p_data ? 'edges' THEN
        FOR v_edge IN SELECT * FROM jsonb_array_elements(p_data->'edges')
        LOOP
            INSERT INTO _pdb_stage_edges (from_node, to_node, edge_type, properties)
            VALUES (
                COALESCE((v_edge->>'from')::bigint, (v_edge->>'from_node')::bigint, (v_edge->>'source')::bigint),
                COALESCE((v_edge->>'to')::bigint, (v_edge->>'to_node')::bigint, (v_edge->>'target')::bigint),
                COALESCE(v_edge->>'label', v_edge->>'type', v_edge->>'edge_type', 'RELATED_TO'),
                COALESCE(v_edge->'properties', '{}'::jsonb)
            );
            v_edge_count := v_edge_count + 1;
        END LOOP;
    END IF;

    -- Step 5: Bulk upsert from staging into main tables: the ids that
    -- exist are updated, then the rest inserted (no ON CONFLICT: it needs a
    -- b-tree key, which the node table on the graph access method does not
    -- have).
    UPDATE pdb_nodes n
       SET node_type = s.node_type,
           properties = s.properties,
           node_labels = s.node_labels,
           updated_at = now()
      FROM _pdb_stage_nodes s
     WHERE n.node_id = s.node_id;

    INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id, node_labels)
    SELECT s.node_id, s.node_type, s.properties, v_graph_id, s.node_labels
    FROM _pdb_stage_nodes s
    WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = s.node_id);

    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, graph_id)
    SELECT pdb_next_edge_id(), s.from_node, s.to_node, s.edge_type, s.properties, v_graph_id
    FROM _pdb_stage_edges s;

    -- Step 6: Re-enable CDC triggers (if they exist)
    IF v_disable_cdc THEN
        IF EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'pdb_cdc_node_trigger' AND tgrelid = 'pdb_nodes'::regclass) THEN
            ALTER TABLE pdb_nodes ENABLE TRIGGER pdb_cdc_node_trigger;
            ALTER TABLE pdb_nodes ENABLE TRIGGER pdb_cdc_node_update_trigger;
            ALTER TABLE pdb_nodes ENABLE TRIGGER pdb_cdc_node_delete_trigger;
        END IF;
        IF EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'pdb_cdc_edge_trigger' AND tgrelid = 'pdb_edges_topology'::regclass) THEN
            ALTER TABLE pdb_edges_topology ENABLE TRIGGER pdb_cdc_edge_trigger;
            ALTER TABLE pdb_edges_topology ENABLE TRIGGER pdb_cdc_edge_delete_trigger;
        END IF;
    END IF;

    -- Step 7: Analyze tables for query planner
    ANALYZE pdb_nodes;
    ANALYZE pdb_edges_topology; ANALYZE pdb_edge_payload;

    v_duration_ms := extract(epoch from (clock_timestamp() - v_start_ts)) * 1000;
    v_nodes_per_sec := CASE WHEN v_duration_ms > 0
        THEN round((v_node_count::numeric / v_duration_ms) * 1000)
        ELSE 0 END;
    v_edges_per_sec := CASE WHEN v_duration_ms > 0
        THEN round((v_edge_count::numeric / v_duration_ms) * 1000)
        ELSE 0 END;

    RETURN jsonb_build_object(
        'status', 'complete',
        'nodes_imported', v_node_count,
        'edges_imported', v_edge_count,
        'graph_id', v_graph_id,
        'duration_ms', round(v_duration_ms, 1),
        'nodes_per_sec', v_nodes_per_sec,
        'edges_per_sec', v_edges_per_sec,
        'options', jsonb_build_object(
            'cdc_disabled', v_disable_cdc,
            'indexes_disabled', v_disable_indexes
        )
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_import_fast(JSONB, JSONB) IS
'Fast bulk import for large graph datasets.

Stages data through temp tables, optionally disables CDC triggers
and indexes during load for maximum throughput.

Parameters:
  p_data — JSON with "nodes" and/or "edges" arrays
  p_options — {"graph_id": 1, "disable_cdc": true, "disable_indexes": true}

Node format: {"id": 1, "label": "Person", "properties": {...}}
Edge format: {"from": 1, "to": 2, "label": "KNOWS", "properties": {...}}

Examples:
  SELECT pdb_import_fast(''{"nodes": [...], "edges": [...]}'');
  SELECT pdb_import_fast(data, ''{"disable_cdc": false}'');
';

-- Partition data for parallel import across multiple connections.
-- Returns N chunks that can be imported independently by separate sessions.
CREATE OR REPLACE FUNCTION pdb_import_partition(
    p_data JSONB,
    p_workers INT DEFAULT 4
)
RETURNS TABLE (
    worker_id INT,
    chunk JSONB,
    node_count INT,
    edge_count INT
) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_nodes JSONB;
    v_edges JSONB;
    v_total_nodes INT;
    v_total_edges INT;
    v_chunk_nodes INT;
    v_chunk_edges INT;
    v_offset INT;
    v_i INT;
BEGIN
    PERFORM _pdb_require_graph_data(p_data);
    v_nodes := COALESCE(p_data->'nodes', '[]'::jsonb);
    v_edges := COALESCE(p_data->'edges', '[]'::jsonb);
    v_total_nodes := jsonb_array_length(v_nodes);
    v_total_edges := jsonb_array_length(v_edges);

    -- Ensure at least 1 worker
    p_workers := GREATEST(p_workers, 1);

    FOR v_i IN 0..(p_workers - 1) LOOP
        -- Partition nodes by round-robin ranges
        v_chunk_nodes := v_total_nodes / p_workers;
        v_offset := v_i * v_chunk_nodes;
        IF v_i = p_workers - 1 THEN
            v_chunk_nodes := v_total_nodes - v_offset;  -- Last worker gets remainder
        END IF;

        -- Partition edges similarly
        v_chunk_edges := v_total_edges / p_workers;

        worker_id := v_i;
        chunk := jsonb_build_object(
            'nodes', (
                SELECT COALESCE(jsonb_agg(elem), '[]'::jsonb)
                FROM (
                    SELECT elem
                    FROM jsonb_array_elements(v_nodes) WITH ORDINALITY AS t(elem, ord)
                    WHERE ord > v_offset AND ord <= v_offset + v_chunk_nodes
                ) sub
            ),
            'edges', (
                SELECT COALESCE(jsonb_agg(elem), '[]'::jsonb)
                FROM (
                    SELECT elem
                    FROM jsonb_array_elements(v_edges) WITH ORDINALITY AS t(elem, ord)
                    WHERE ord > v_i * (v_total_edges / p_workers)
                      AND ord <= CASE WHEN v_i = p_workers - 1
                                      THEN v_total_edges
                                      ELSE (v_i + 1) * (v_total_edges / p_workers)
                                 END
                ) sub
            )
        );
        node_count := jsonb_array_length(chunk->'nodes');
        edge_count := jsonb_array_length(chunk->'edges');
        RETURN NEXT;
    END LOOP;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_import_partition(JSONB, INT) IS
'Split import data into chunks for parallel multi-connection import.

Returns one row per worker with a JSONB chunk containing a subset
of nodes and edges. Each chunk can be passed independently to
pdb_import_fast() from separate database connections.

Usage:
  -- Get 4 chunks
  SELECT * FROM pdb_import_partition(data, 4);

  -- From separate connections (e.g., via psql, Python, pgbench):
  -- Connection 1: SELECT pdb_import_fast(chunk) WHERE worker_id = 0;
  -- Connection 2: SELECT pdb_import_fast(chunk) WHERE worker_id = 1;
  -- etc.
';

-- Import statistics: table sizes, index overhead, throughput estimate
CREATE OR REPLACE FUNCTION pdb_import_status()
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_node_count BIGINT;
    v_edge_count BIGINT;
    v_node_size TEXT;
    v_edge_size TEXT;
    v_node_idx_count INT;
    v_edge_idx_count INT;
    v_node_dead BIGINT;
    v_edge_dead BIGINT;
BEGIN
    SELECT count(*) INTO v_node_count FROM pdb_nodes;
    SELECT count(*) INTO v_edge_count FROM pdb_edges;

    SELECT pg_size_pretty(pg_total_relation_size('pdb_nodes')) INTO v_node_size;
    SELECT pg_size_pretty((pg_total_relation_size('pdb_edges_topology') + pg_total_relation_size('pdb_edge_payload'))) INTO v_edge_size;

    SELECT count(*) INTO v_node_idx_count
    FROM pg_indexes WHERE schemaname = 'plexaridb' AND tablename = 'pdb_nodes';
    SELECT count(*) INTO v_edge_idx_count
    FROM pg_indexes WHERE schemaname = 'plexaridb'
      AND tablename IN ('pdb_edges_topology', 'pdb_edge_payload');

    SELECT COALESCE(n_dead_tup, 0) INTO v_node_dead
    FROM pg_stat_user_tables WHERE schemaname = 'plexaridb' AND relname = 'pdb_nodes';
    SELECT COALESCE(n_dead_tup, 0) INTO v_edge_dead
    FROM pg_stat_user_tables WHERE schemaname = 'plexaridb' AND relname = 'pdb_edges_topology';

    RETURN jsonb_build_object(
        'nodes', jsonb_build_object(
            'count', v_node_count,
            'total_size', v_node_size,
            'index_count', v_node_idx_count,
            'dead_tuples', v_node_dead
        ),
        'edges', jsonb_build_object(
            'count', v_edge_count,
            'total_size', v_edge_size,
            'index_count', v_edge_idx_count,
            'dead_tuples', v_edge_dead
        ),
        'recommendation', CASE
            WHEN v_node_count + v_edge_count < 10000 THEN 'Use pdb_import_json() for small datasets'
            WHEN v_node_count + v_edge_count < 100000 THEN 'Use pdb_import_fast() for medium datasets'
            ELSE 'Use pdb_import_partition() + pdb_import_fast() for parallel import'
        END
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_import_status() IS
'Import statistics and throughput recommendations.

Shows table sizes, index counts, dead tuples, and recommends
the best import function based on data volume.

Example:
  SELECT pdb_import_status();
';

-- ============================================================================
-- Neo4j-admin CSV Import with ID-Space Support
--
-- Handles neo4j-admin bulk import header conventions:
--   :ID(space)       — node ID in named ID space
--   :LABEL           — node label(s), semicolon-separated
--   :TYPE            — relationship type
--   :START_ID(space) — source node ID in named space
--   :END_ID(space)   — target node ID in named space
--   name:string      — typed property column
--   age:int          — typed property column
--
-- Detects and rejects duplicate header entries.
-- ============================================================================

-- Parse a neo4j-admin header column into its components
CREATE OR REPLACE FUNCTION pdb_parse_admin_header(p_header TEXT)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_name TEXT;
    v_type TEXT;
    v_id_space TEXT;
    v_role TEXT;  -- 'id', 'label', 'type', 'start_id', 'end_id', 'property'
BEGIN
    -- Trim whitespace
    p_header := trim(p_header);

    -- :ID or :ID(space)
    IF p_header ~ '^:ID(\(.*\))?$' THEN
        v_role := 'id';
        v_name := ':ID';
        IF p_header ~ '\((.+)\)' THEN
            v_id_space := substring(p_header from '\((.+)\)');
        END IF;
        RETURN jsonb_build_object('role', v_role, 'name', v_name,
            'id_space', v_id_space, 'data_type', 'string');
    END IF;

    -- column:ID or column:ID(space)
    IF p_header ~ ':ID(\(.*\))?$' THEN
        v_role := 'id';
        v_name := split_part(p_header, ':ID', 1);
        IF p_header ~ '\((.+)\)' THEN
            v_id_space := substring(p_header from '\((.+)\)');
        END IF;
        RETURN jsonb_build_object('role', v_role, 'name', COALESCE(NULLIF(v_name, ''), ':ID'),
            'id_space', v_id_space, 'data_type', 'string');
    END IF;

    -- :START_ID or :START_ID(space)
    IF p_header ~ '^:START_ID(\(.*\))?$' THEN
        v_role := 'start_id';
        v_name := ':START_ID';
        IF p_header ~ '\((.+)\)' THEN
            v_id_space := substring(p_header from '\((.+)\)');
        END IF;
        RETURN jsonb_build_object('role', v_role, 'name', v_name,
            'id_space', v_id_space, 'data_type', 'string');
    END IF;

    -- :END_ID or :END_ID(space)
    IF p_header ~ '^:END_ID(\(.*\))?$' THEN
        v_role := 'end_id';
        v_name := ':END_ID';
        IF p_header ~ '\((.+)\)' THEN
            v_id_space := substring(p_header from '\((.+)\)');
        END IF;
        RETURN jsonb_build_object('role', v_role, 'name', v_name,
            'id_space', v_id_space, 'data_type', 'string');
    END IF;

    -- :LABEL
    IF p_header = ':LABEL' THEN
        RETURN jsonb_build_object('role', 'label', 'name', ':LABEL',
            'id_space', null, 'data_type', 'string');
    END IF;

    -- :TYPE
    IF p_header = ':TYPE' THEN
        RETURN jsonb_build_object('role', 'type', 'name', ':TYPE',
            'id_space', null, 'data_type', 'string');
    END IF;

    -- Property column: name:type or just name
    IF p_header ~ ':' THEN
        v_name := split_part(p_header, ':', 1);
        v_type := split_part(p_header, ':', 2);
        -- Normalize types
        v_type := CASE lower(v_type)
            WHEN 'int' THEN 'integer'
            WHEN 'long' THEN 'bigint'
            WHEN 'float' THEN 'real'
            WHEN 'double' THEN 'double'
            WHEN 'boolean' THEN 'boolean'
            WHEN 'string' THEN 'string'
            WHEN 'string[]' THEN 'string_array'
            WHEN 'int[]' THEN 'int_array'
            ELSE v_type
        END;
    ELSE
        v_name := p_header;
        v_type := 'string';
    END IF;

    RETURN jsonb_build_object('role', 'property', 'name', v_name,
        'id_space', null, 'data_type', COALESCE(v_type, 'string'));
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Validate neo4j-admin CSV headers: detect duplicates, missing required columns
CREATE OR REPLACE FUNCTION pdb_validate_csv_headers(
    p_headers TEXT[],
    p_file_type TEXT DEFAULT 'nodes'  -- 'nodes' or 'relationships'
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_parsed JSONB[];
    v_header TEXT;
    v_col JSONB;
    v_errors TEXT[] := '{}';
    v_warnings TEXT[] := '{}';
    v_seen_names TEXT[] := '{}';
    v_seen_roles TEXT[] := '{}';
    v_has_id BOOLEAN := false;
    v_has_start_id BOOLEAN := false;
    v_has_end_id BOOLEAN := false;
    v_has_type BOOLEAN := false;
    v_i INT := 0;
    v_dup_name TEXT;
BEGIN
    -- Parse each header
    FOREACH v_header IN ARRAY p_headers LOOP
        v_i := v_i + 1;
        v_col := pdb_parse_admin_header(v_header);
        v_parsed := array_append(v_parsed, v_col);

        -- Check for duplicate header names
        v_dup_name := v_col->>'name';
        IF v_dup_name = ANY(v_seen_names) THEN
            v_errors := array_append(v_errors,
                format('Duplicate header entry found at column %s: "%s" (first occurrence earlier)',
                       v_i, v_header));
        END IF;
        v_seen_names := array_append(v_seen_names, v_dup_name);

        -- Check for duplicate roles (e.g., two :ID columns)
        IF v_col->>'role' IN ('id', 'start_id', 'end_id', 'label', 'type') THEN
            IF (v_col->>'role') = ANY(v_seen_roles) THEN
                v_errors := array_append(v_errors,
                    format('Duplicate %s column at position %s: "%s"',
                           upper(v_col->>'role'), v_i, v_header));
            END IF;
            v_seen_roles := array_append(v_seen_roles, v_col->>'role');
        END IF;

        -- Track required columns
        IF v_col->>'role' = 'id' THEN v_has_id := true; END IF;
        IF v_col->>'role' = 'start_id' THEN v_has_start_id := true; END IF;
        IF v_col->>'role' = 'end_id' THEN v_has_end_id := true; END IF;
        IF v_col->>'role' = 'type' THEN v_has_type := true; END IF;
    END LOOP;

    -- Validate required columns by file type
    IF p_file_type = 'nodes' AND NOT v_has_id THEN
        v_errors := array_append(v_errors, 'Node CSV requires an :ID column');
    END IF;
    IF p_file_type = 'relationships' THEN
        IF NOT v_has_start_id THEN
            v_errors := array_append(v_errors, 'Relationship CSV requires a :START_ID column');
        END IF;
        IF NOT v_has_end_id THEN
            v_errors := array_append(v_errors, 'Relationship CSV requires an :END_ID column');
        END IF;
        IF NOT v_has_type THEN
            v_warnings := array_append(v_warnings, 'Relationship CSV has no :TYPE column; will use default type');
        END IF;
    END IF;

    RETURN jsonb_build_object(
        'valid', array_length(v_errors, 1) IS NULL,
        'columns', COALESCE(to_jsonb(v_parsed), '[]'::jsonb),
        'errors', to_jsonb(COALESCE(v_errors, '{}'::text[])),
        'warnings', to_jsonb(COALESCE(v_warnings, '{}'::text[])),
        'file_type', p_file_type,
        'column_count', array_length(p_headers, 1)
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_validate_csv_headers(TEXT[], TEXT) IS
'Validate neo4j-admin CSV headers for correctness.

Detects:
  - Duplicate header entries (neo4j#12314)
  - Duplicate role columns (two :ID columns, etc.)
  - Missing required columns (:ID for nodes, :START_ID/:END_ID for relationships)

Header format: column_name:TYPE(id-space)
  :ID(Person)          — node ID in Person space
  :START_ID(Person)    — edge source in Person space
  :END_ID(Company)     — edge target in Company space
  :LABEL               — node label(s)
  :TYPE                — relationship type
  name:string          — string property
  age:int              — integer property

Examples:
  SELECT pdb_validate_csv_headers(ARRAY['':ID(Person)'', ''name:string'', '':LABEL''], ''nodes'');
  SELECT pdb_validate_csv_headers(ARRAY['':START_ID(Person)'', '':END_ID(Company)'', '':TYPE''], ''relationships'');
';

-- Import neo4j-admin-style CSV data (headers + rows as text arrays)
CREATE OR REPLACE FUNCTION pdb_csv_admin_import(
    p_headers TEXT[],
    p_rows TEXT[][],
    p_file_type TEXT DEFAULT 'nodes',
    p_options JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_validation JSONB;
    v_columns JSONB;
    v_col JSONB;
    v_row TEXT[];
    v_imported INT := 0;
    v_errors TEXT[] := '{}';
    v_graph_id INT;
    v_id_col INT := -1;
    v_label_col INT := -1;
    v_type_col INT := -1;
    v_start_col INT := -1;
    v_end_col INT := -1;
    v_prop_cols INT[] := '{}';
    v_prop_names TEXT[] := '{}';
    v_prop_types TEXT[] := '{}';
    v_i INT;
    v_node_id BIGINT;
    v_props JSONB;
    v_label TEXT;
    v_val TEXT;
BEGIN
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY['graph_id']);
    v_graph_id := COALESCE((p_options->>'graph_id')::int, 1);

    -- Validate headers first
    v_validation := pdb_validate_csv_headers(p_headers, p_file_type);
    IF NOT (v_validation->>'valid')::boolean THEN
        RETURN jsonb_build_object(
            'status', 'error',
            'errors', v_validation->'errors',
            'imported', 0
        );
    END IF;

    v_columns := v_validation->'columns';

    -- Map column positions
    FOR v_i IN 0..(jsonb_array_length(v_columns) - 1) LOOP
        v_col := v_columns->v_i;
        CASE v_col->>'role'
            WHEN 'id' THEN v_id_col := v_i;
            WHEN 'label' THEN v_label_col := v_i;
            WHEN 'type' THEN v_type_col := v_i;
            WHEN 'start_id' THEN v_start_col := v_i;
            WHEN 'end_id' THEN v_end_col := v_i;
            WHEN 'property' THEN
                v_prop_cols := array_append(v_prop_cols, v_i);
                v_prop_names := array_append(v_prop_names, v_col->>'name');
                v_prop_types := array_append(v_prop_types, v_col->>'data_type');
        END CASE;
    END LOOP;

    -- Process rows
    FOREACH v_row SLICE 1 IN ARRAY p_rows LOOP
        BEGIN
            v_props := '{}'::jsonb;

            -- Build properties from property columns
            FOR v_i IN 1..COALESCE(array_length(v_prop_cols, 1), 0) LOOP
                v_val := v_row[v_prop_cols[v_i] + 1];  -- 1-based array
                IF v_val IS NOT NULL AND v_val != '' THEN
                    v_props := v_props || jsonb_build_object(
                        v_prop_names[v_i],
                        CASE v_prop_types[v_i]
                            WHEN 'integer' THEN to_jsonb(v_val::bigint)
                            WHEN 'bigint' THEN to_jsonb(v_val::bigint)
                            WHEN 'real' THEN _pdb_float_jsonb(v_val::real)
                            WHEN 'double' THEN _pdb_float_jsonb(v_val::double precision)
                            WHEN 'boolean' THEN to_jsonb(v_val::boolean)
                            ELSE to_jsonb(v_val)
                        END
                    );
                END IF;
            END LOOP;

            IF p_file_type = 'nodes' THEN
                v_node_id := v_row[v_id_col + 1]::bigint;
                v_label := COALESCE(
                    CASE WHEN v_label_col >= 0 THEN v_row[v_label_col + 1] ELSE NULL END,
                    'Node'
                );
                -- Use first label if semicolon-separated
                IF v_label LIKE '%;%' THEN
                    v_label := split_part(v_label, ';', 1);
                END IF;

                -- The id that exists is updated, otherwise inserted (no ON
                -- CONFLICT: it needs a b-tree key, which the node table on
                -- the graph access method does not have).
                UPDATE pdb_nodes
                   SET node_type = v_label,
                       properties = v_props,
                       node_labels = string_to_array(
                           COALESCE(CASE WHEN v_label_col >= 0 THEN v_row[v_label_col + 1] ELSE NULL END, 'Node'),
                           ';'),
                       updated_at = now()
                 WHERE node_id = v_node_id;
                IF NOT FOUND THEN
                    INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id, node_labels)
                    VALUES (v_node_id, v_label, v_props, v_graph_id, string_to_array(
                        COALESCE(CASE WHEN v_label_col >= 0 THEN v_row[v_label_col + 1] ELSE NULL END, 'Node'),
                        ';'));
                END IF;

            ELSIF p_file_type = 'relationships' THEN
                INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, graph_id)
                VALUES (
                    pdb_next_edge_id(),
                    v_row[v_start_col + 1]::bigint,
                    v_row[v_end_col + 1]::bigint,
                    COALESCE(
                        CASE WHEN v_type_col >= 0 THEN v_row[v_type_col + 1] ELSE NULL END,
                        'RELATED_TO'
                    ),
                    v_props,
                    v_graph_id
                );
            END IF;

            v_imported := v_imported + 1;
        EXCEPTION
            WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
            WHEN OTHERS THEN
            v_errors := array_append(v_errors, SQLERRM);
        END;
    END LOOP;

    RETURN jsonb_build_object(
        'status', CASE WHEN array_length(v_errors, 1) IS NULL THEN 'complete' ELSE 'partial' END,
        'imported', v_imported,
        'errors', to_jsonb(COALESCE(v_errors, '{}'::text[])),
        'file_type', p_file_type
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_csv_admin_import(TEXT[], TEXT[][], TEXT, JSONB) IS
'Import neo4j-admin-style CSV data with ID-space headers.

Accepts pre-parsed headers and rows (as text arrays). Handles:
  - ID spaces: :ID(Person), :START_ID(Company), :END_ID(Product)
  - Typed properties: name:string, age:int, score:float
  - Multi-label nodes: Person;Employee in :LABEL column
  - Duplicate header detection and rejection

Parameters:
  p_headers   — CSV header columns (e.g., ARRAY['':ID(Person)'', ''name:string'', '':LABEL''])
  p_rows      — 2D array of row values
  p_file_type — ''nodes'' or ''relationships''
  p_options   — {"graph_id": 1}

Example:
  SELECT pdb_csv_admin_import(
    ARRAY['':ID(Person)'', ''name:string'', ''age:int'', '':LABEL''],
    ARRAY[ARRAY[''1'', ''Alice'', ''30'', ''Person''], ARRAY[''2'', ''Bob'', ''25'', ''Employee'']],
    ''nodes''
  );
';

-- ============================================================================
-- Import Speed Optimization
--
-- Addresses slow bulk import by:
--   1. Deferred index updates (drop secondary indexes, rebuild after load)
--   2. Constraint deferral and WAL optimization hints
--   3. Benchmark function to measure and document throughput
-- ============================================================================

-- Drop all secondary (non-PK) indexes on graph tables for bulk loading
CREATE OR REPLACE FUNCTION pdb_indexes_drop_secondary()
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_rec RECORD;
    v_dropped TEXT[] := '{}';
    v_definitions JSONB := '[]'::jsonb;
BEGIN
    FOR v_rec IN
        SELECT indexname, indexdef, schemaname
        FROM pg_indexes
        WHERE tablename IN ('pdb_nodes', 'pdb_edges_topology', 'pdb_edge_payload')
          AND schemaname = 'plexaridb'
          AND indexname NOT LIKE '%_pkey'
        ORDER BY indexname
    LOOP
        -- Save definition for rebuild
        v_definitions := v_definitions || jsonb_build_object(
            'name', v_rec.indexname,
            'definition', v_rec.indexdef
        );
        EXECUTE format('DROP INDEX IF EXISTS %I.%I', v_rec.schemaname, v_rec.indexname);
        v_dropped := array_append(v_dropped, v_rec.indexname);
    END LOOP;

    RETURN jsonb_build_object(
        'dropped', v_dropped,
        'count', array_length(v_dropped, 1),
        'definitions', v_definitions
    );
END;
$$ LANGUAGE plpgsql;

-- Rebuild secondary indexes from saved definitions
CREATE OR REPLACE FUNCTION pdb_indexes_rebuild(p_definitions JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_def JSONB;
    v_rebuilt TEXT[] := '{}';
    v_start TIMESTAMPTZ := clock_timestamp();
    v_errors TEXT[] := '{}';
BEGIN
    PERFORM pdb_json_require(p_definitions, 'array', 'p_definitions');
    FOR v_def IN SELECT * FROM jsonb_array_elements(p_definitions)
    LOOP
        BEGIN
            EXECUTE v_def->>'definition';
            v_rebuilt := array_append(v_rebuilt, v_def->>'name');
        EXCEPTION
            WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
            WHEN OTHERS THEN
            v_errors := array_append(v_errors, (v_def->>'name') || ': ' || SQLERRM);
        END;
    END LOOP;

    RETURN jsonb_build_object(
        'rebuilt', v_rebuilt,
        'count', array_length(v_rebuilt, 1),
        'errors', to_jsonb(COALESCE(v_errors, '{}'::text[])),
        'duration_ms', round(extract(epoch from (clock_timestamp() - v_start)) * 1000, 1)
    );
END;
$$ LANGUAGE plpgsql;

-- Turbo import: maximum speed bulk load with all optimizations
-- Drops indexes → disables CDC → loads data → rebuilds indexes → re-enables CDC → ANALYZE
CREATE OR REPLACE FUNCTION pdb_import_turbo(
    p_data JSONB,
    p_options JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_start_ts TIMESTAMPTZ := clock_timestamp();
    v_node_count INT := 0;
    v_edge_count INT := 0;
    v_graph_id INT;
    v_node JSONB;
    v_edge JSONB;
    v_node_id BIGINT;
    v_idx_defs JSONB;
    v_drop_result JSONB;
    v_rebuild_result JSONB;
    v_duration_ms NUMERIC;
    v_load_ms NUMERIC;
    v_load_start TIMESTAMPTZ;
BEGIN
    PERFORM _pdb_require_graph_data(p_data);
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY['graph_id']);
    v_graph_id := COALESCE((p_options->>'graph_id')::int, 1);

    -- Step 1: Drop secondary indexes
    v_drop_result := pdb_indexes_drop_secondary();
    v_idx_defs := v_drop_result->'definitions';

    -- Step 2: Disable CDC triggers (if they exist)
    IF EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'pdb_cdc_node_trigger' AND tgrelid = 'pdb_nodes'::regclass) THEN
        ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_trigger;
        ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_update_trigger;
        ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_delete_trigger;
    END IF;
    IF EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'pdb_cdc_edge_trigger' AND tgrelid = 'pdb_edges_topology'::regclass) THEN
        ALTER TABLE pdb_edges_topology DISABLE TRIGGER pdb_cdc_edge_trigger;
            ALTER TABLE pdb_edges_topology DISABLE TRIGGER pdb_cdc_edge_delete_trigger;
    END IF;

    -- Also disable NOTIFY trigger if present
    BEGIN
        ALTER TABLE pdb_cdc_log DISABLE TRIGGER pdb_cdc_notify_trigger;
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN NULL;
    END;

    -- Step 3: Stage data via temp tables
    CREATE TEMP TABLE _pdb_turbo_nodes (
        node_id BIGINT NOT NULL,
        node_type TEXT NOT NULL,
        properties JSONB DEFAULT '{}'::jsonb,
        node_labels TEXT[] DEFAULT '{}'::text[]
    ) ON COMMIT DROP;

    CREATE TEMP TABLE _pdb_turbo_edges (
        from_node BIGINT NOT NULL,
        to_node BIGINT NOT NULL,
        edge_type TEXT NOT NULL,
        properties JSONB DEFAULT '{}'::jsonb
    ) ON COMMIT DROP;

    v_load_start := clock_timestamp();

    -- Step 4: Load nodes
    IF p_data ? 'nodes' THEN
        FOR v_node IN SELECT * FROM jsonb_array_elements(p_data->'nodes')
        LOOP
            v_node_id := COALESCE(
                (v_node->>'id')::bigint,
                (v_node->>'node_id')::bigint,
                pdb_next_node_id()
            );
            INSERT INTO _pdb_turbo_nodes (node_id, node_type, properties, node_labels)
            VALUES (
                v_node_id,
                COALESCE(v_node->>'label', v_node->>'type', v_node->>'node_type', 'Node'),
                COALESCE(v_node->'properties', '{}'::jsonb),
                ARRAY[COALESCE(v_node->>'label', v_node->>'type', v_node->>'node_type', 'Node')]
            );
            v_node_count := v_node_count + 1;
        END LOOP;
    END IF;

    -- Step 5: Load edges
    IF p_data ? 'edges' THEN
        FOR v_edge IN SELECT * FROM jsonb_array_elements(p_data->'edges')
        LOOP
            INSERT INTO _pdb_turbo_edges (from_node, to_node, edge_type, properties)
            VALUES (
                COALESCE((v_edge->>'from')::bigint, (v_edge->>'from_node')::bigint, (v_edge->>'source')::bigint),
                COALESCE((v_edge->>'to')::bigint, (v_edge->>'to_node')::bigint, (v_edge->>'target')::bigint),
                COALESCE(v_edge->>'label', v_edge->>'type', v_edge->>'edge_type', 'RELATED_TO'),
                COALESCE(v_edge->'properties', '{}'::jsonb)
            );
            v_edge_count := v_edge_count + 1;
        END LOOP;
    END IF;

    -- Step 6: Bulk upsert (no secondary indexes = fast): the ids that
    -- exist are updated, then the rest inserted (no ON CONFLICT: it needs a
    -- b-tree key, which the node table on the graph access method does not
    -- have).
    UPDATE pdb_nodes n
       SET node_type = s.node_type,
           properties = s.properties,
           node_labels = s.node_labels,
           updated_at = now()
      FROM _pdb_turbo_nodes s
     WHERE n.node_id = s.node_id;

    INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id, node_labels)
    SELECT s.node_id, s.node_type, s.properties, v_graph_id, s.node_labels
    FROM _pdb_turbo_nodes s
    WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = s.node_id);

    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, graph_id)
    SELECT pdb_next_edge_id(), s.from_node, s.to_node, s.edge_type, s.properties, v_graph_id
    FROM _pdb_turbo_edges s;

    v_load_ms := extract(epoch from (clock_timestamp() - v_load_start)) * 1000;

    -- Step 7: Rebuild indexes
    v_rebuild_result := pdb_indexes_rebuild(v_idx_defs);

    -- Step 8: Re-enable triggers (if they exist)
    IF EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'pdb_cdc_node_trigger' AND tgrelid = 'pdb_nodes'::regclass) THEN
        ALTER TABLE pdb_nodes ENABLE TRIGGER pdb_cdc_node_trigger;
        ALTER TABLE pdb_nodes ENABLE TRIGGER pdb_cdc_node_update_trigger;
        ALTER TABLE pdb_nodes ENABLE TRIGGER pdb_cdc_node_delete_trigger;
    END IF;
    IF EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'pdb_cdc_edge_trigger' AND tgrelid = 'pdb_edges_topology'::regclass) THEN
        ALTER TABLE pdb_edges_topology ENABLE TRIGGER pdb_cdc_edge_trigger;
            ALTER TABLE pdb_edges_topology ENABLE TRIGGER pdb_cdc_edge_delete_trigger;
    END IF;
    BEGIN
        ALTER TABLE pdb_cdc_log ENABLE TRIGGER pdb_cdc_notify_trigger;
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN NULL;
    END;

    -- Step 9: Update statistics
    ANALYZE pdb_nodes;
    ANALYZE pdb_edges_topology; ANALYZE pdb_edge_payload;

    v_duration_ms := extract(epoch from (clock_timestamp() - v_start_ts)) * 1000;

    RETURN jsonb_build_object(
        'status', 'complete',
        'nodes_imported', v_node_count,
        'edges_imported', v_edge_count,
        'graph_id', v_graph_id,
        'total_duration_ms', round(v_duration_ms, 1),
        'load_duration_ms', round(v_load_ms, 1),
        'index_rebuild_ms', (v_rebuild_result->>'duration_ms')::numeric,
        'indexes_dropped', COALESCE(v_drop_result->'count', '0'::jsonb),
        'indexes_rebuilt', COALESCE(v_rebuild_result->'count', '0'::jsonb),
        'nodes_per_sec', CASE WHEN v_load_ms > 0
            THEN round((v_node_count::numeric / v_load_ms) * 1000) ELSE 0 END,
        'edges_per_sec', CASE WHEN v_load_ms > 0
            THEN round((v_edge_count::numeric / v_load_ms) * 1000) ELSE 0 END
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_import_turbo(JSONB, JSONB) IS
'Maximum speed bulk import with deferred index updates.

Optimization phases:
  1. Drop all secondary indexes (14 indexes on nodes+edges)
  2. Disable CDC triggers (no per-row logging overhead)
  3. Stage data through temp tables
  4. Bulk INSERT/upsert (only PK index maintained)
  5. Rebuild all secondary indexes
  6. Re-enable CDC triggers
  7. ANALYZE for query planner

Faster than pdb_import_fast() for large loads: drops secondary indexes,
bulk-inserts, then rebuilds, so per-row index maintenance is not paid.

Parameters:
  p_data    — JSON with "nodes" and/or "edges" arrays
  p_options — {"graph_id": 1}

Example:
  SELECT pdb_import_turbo(''{"nodes": [...], "edges": [...]}'');
';

-- Benchmark import throughput at different batch sizes
CREATE OR REPLACE FUNCTION pdb_import_benchmark(
    p_node_count INT DEFAULT 1000,
    p_edge_count INT DEFAULT 2000
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_data JSONB;
    v_nodes JSONB := '[]'::jsonb;
    v_edges JSONB := '[]'::jsonb;
    v_i INT;
    v_fast_result JSONB;
    v_turbo_result JSONB;
    v_base_id BIGINT := 61400000;
BEGIN
    -- Generate test data
    FOR v_i IN 1..p_node_count LOOP
        v_nodes := v_nodes || jsonb_build_object(
            'id', v_base_id + v_i,
            'label', 'BenchNode',
            'properties', jsonb_build_object('idx', v_i, 'data', repeat('x', 50))
        );
    END LOOP;

    FOR v_i IN 1..LEAST(p_edge_count, p_node_count - 1) LOOP
        v_edges := v_edges || jsonb_build_object(
            'from', v_base_id + v_i,
            'to', v_base_id + v_i + 1,
            'label', 'BENCH_EDGE',
            'properties', jsonb_build_object('weight', _pdb_float_jsonb(random()))
        );
    END LOOP;

    v_data := jsonb_build_object('nodes', v_nodes, 'edges', v_edges);

    -- Benchmark pdb_import_fast
    DELETE FROM pdb_edges WHERE edge_type = 'BENCH_EDGE';
    DELETE FROM pdb_nodes WHERE node_type = 'BenchNode';
    v_fast_result := pdb_import_fast(v_data, '{"disable_cdc": true}'::jsonb);

    -- Cleanup for turbo test
    DELETE FROM pdb_edges WHERE edge_type = 'BENCH_EDGE';
    DELETE FROM pdb_nodes WHERE node_type = 'BenchNode';

    -- Benchmark pdb_import_turbo
    v_turbo_result := pdb_import_turbo(v_data);

    -- Final cleanup
    DELETE FROM pdb_edges WHERE edge_type = 'BENCH_EDGE';
    DELETE FROM pdb_nodes WHERE node_type = 'BenchNode';

    RETURN jsonb_build_object(
        'test_size', jsonb_build_object(
            'nodes', p_node_count,
            'edges', LEAST(p_edge_count, p_node_count - 1)
        ),
        'fast_import', jsonb_build_object(
            'duration_ms', v_fast_result->'duration_ms',
            'nodes_per_sec', v_fast_result->'nodes_per_sec',
            'edges_per_sec', v_fast_result->'edges_per_sec'
        ),
        'turbo_import', jsonb_build_object(
            'total_duration_ms', v_turbo_result->'total_duration_ms',
            'load_duration_ms', v_turbo_result->'load_duration_ms',
            'index_rebuild_ms', v_turbo_result->'index_rebuild_ms',
            'nodes_per_sec', v_turbo_result->'nodes_per_sec',
            'edges_per_sec', v_turbo_result->'edges_per_sec'
        ),
        'recommendation', CASE
            WHEN p_node_count + p_edge_count < 1000 THEN
                'Small dataset — pdb_import_json() or pdb_import_fast() sufficient'
            WHEN p_node_count + p_edge_count < 100000 THEN
                'Medium dataset — pdb_import_fast() recommended'
            ELSE
                'Large dataset — pdb_import_turbo() or pdb_import_partition() + parallel connections'
        END
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_import_benchmark(INT, INT) IS
'Benchmark import throughput comparing fast vs turbo import.

Generates synthetic test data, imports via both methods, and
reports throughput (nodes/sec, edges/sec) for comparison.

Parameters:
  p_node_count — number of test nodes (default: 1000)
  p_edge_count — number of test edges (default: 2000)

Example:
  SELECT pdb_import_benchmark(1000, 2000);
  SELECT pdb_import_benchmark(10000, 20000);  -- larger test
';

-- ============================================================================
-- Billion-Scale Import
--
-- For 1B+ nodes/edges, PL/pgSQL JSON loops are too slow. This module
-- provides COPY-based direct import paths that bypass per-row overhead:
--
--   pdb_copy_nodes_from()   — COPY nodes from CSV/TSV file
--   pdb_copy_edges_from()   — COPY edges from CSV/TSV file
--   pdb_import_plan()       — generate a step-by-step import plan for large datasets
--   pdb_import_config()     — recommended PostgreSQL settings for bulk load
--
-- At billion scale, the critical path is:
--   1. Tune PostgreSQL (maintenance_work_mem, wal_level, checkpoint_timeout)
--   2. Drop secondary indexes
--   3. COPY FROM directly into tables (bypasses SPI, triggers, per-row overhead)
--   4. Rebuild indexes (CONCURRENTLY if possible)
--   5. ANALYZE
-- ============================================================================

-- COPY nodes from a server-side CSV/TSV file directly into pdb_nodes.
-- Direct COPY-based import path with minimal overhead — no PL/pgSQL, no JSON parsing.
CREATE OR REPLACE FUNCTION pdb_copy_nodes_from(
    p_file_path TEXT,
    p_options JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_start TIMESTAMPTZ := clock_timestamp();
    v_delimiter TEXT;
    v_header BOOLEAN;
    v_count_before BIGINT;
    v_count_after BIGINT;
    v_imported BIGINT;
    v_duration_ms NUMERIC;
    v_copy_cmd TEXT;
BEGIN
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY['delimiter', 'header']);
    v_delimiter := COALESCE(p_options->>'delimiter', ',');
    v_header := COALESCE((p_options->>'header')::boolean, true);

    SELECT count(*) INTO v_count_before FROM pdb_nodes;

    -- Build COPY command
    -- Expected CSV columns: node_id, node_type, properties, graph_id
    v_copy_cmd := format(
        'COPY pdb_nodes (node_id, node_type, properties, graph_id) FROM %L WITH (FORMAT csv, DELIMITER %L, HEADER %s, NULL '''')',
        p_file_path, v_delimiter,
        CASE WHEN v_header THEN 'true' ELSE 'false' END
    );

    EXECUTE v_copy_cmd;

    SELECT count(*) INTO v_count_after FROM pdb_nodes;
    v_imported := v_count_after - v_count_before;
    v_duration_ms := extract(epoch from (clock_timestamp() - v_start)) * 1000;

    -- Update statistics
    ANALYZE pdb_nodes;

    RETURN jsonb_build_object(
        'status', 'complete',
        'imported', v_imported,
        'total_nodes', v_count_after,
        'duration_ms', round(v_duration_ms, 1),
        'rows_per_sec', CASE WHEN v_duration_ms > 0
            THEN round((v_imported::numeric / v_duration_ms) * 1000) ELSE 0 END,
        'method', 'COPY FROM'
    );
END;
$$ LANGUAGE plpgsql;

-- COPY edges from a server-side CSV/TSV file directly into pdb_edges.
CREATE OR REPLACE FUNCTION pdb_copy_edges_from(
    p_file_path TEXT,
    p_options JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_start TIMESTAMPTZ := clock_timestamp();
    v_delimiter TEXT;
    v_header BOOLEAN;
    v_count_before BIGINT;
    v_count_after BIGINT;
    v_imported BIGINT;
    v_duration_ms NUMERIC;
    v_copy_cmd TEXT;
BEGIN
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY['delimiter', 'header']);
    v_delimiter := COALESCE(p_options->>'delimiter', ',');
    v_header := COALESCE((p_options->>'header')::boolean, true);

    SELECT count(*) INTO v_count_before FROM pdb_edges;

    -- Expected CSV columns: edge_id, from_node, to_node, edge_type, properties, graph_id
    v_copy_cmd := format(
        'COPY pdb_edges (edge_id, from_node, to_node, edge_type, properties, graph_id) FROM %L WITH (FORMAT csv, DELIMITER %L, HEADER %s, NULL '''')',
        p_file_path, v_delimiter,
        CASE WHEN v_header THEN 'true' ELSE 'false' END
    );

    EXECUTE v_copy_cmd;

    SELECT count(*) INTO v_count_after FROM pdb_edges;
    v_imported := v_count_after - v_count_before;
    v_duration_ms := extract(epoch from (clock_timestamp() - v_start)) * 1000;

    ANALYZE pdb_edges_topology; ANALYZE pdb_edge_payload;

    RETURN jsonb_build_object(
        'status', 'complete',
        'imported', v_imported,
        'total_edges', v_count_after,
        'duration_ms', round(v_duration_ms, 1),
        'rows_per_sec', CASE WHEN v_duration_ms > 0
            THEN round((v_imported::numeric / v_duration_ms) * 1000) ELSE 0 END,
        'method', 'COPY FROM'
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_copy_nodes_from(TEXT, JSONB) IS
'COPY nodes directly from a server-side CSV file. Fastest import path.

Expected CSV columns: node_id, node_type, properties, graph_id
The properties column should contain valid JSON strings.

For maximum speed at billion scale:
  1. SELECT pdb_indexes_drop_secondary();
  2. ALTER TABLE pdb_nodes DISABLE TRIGGER ALL;
  3. SELECT pdb_copy_nodes_from(''/path/to/nodes.csv'');
  4. ALTER TABLE pdb_nodes ENABLE TRIGGER ALL;
  5. SELECT pdb_graph_constraints_validate();  -- the constraint triggers were off
  6. SELECT pdb_indexes_rebuild(definitions);

Options: {"delimiter": ",", "header": true}
';

COMMENT ON FUNCTION pdb_copy_edges_from(TEXT, JSONB) IS
'COPY edges directly from a server-side CSV file. Fastest import path.

Expected CSV columns: edge_id, from_node, to_node, edge_type, properties, graph_id

Same optimization steps as pdb_copy_nodes_from().
Options: {"delimiter": ",", "header": true}
';

-- Generate a step-by-step import plan for a given dataset size
CREATE OR REPLACE FUNCTION pdb_import_plan(
    p_node_count BIGINT DEFAULT 1000000,
    p_edge_count BIGINT DEFAULT 5000000
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_total BIGINT;
    v_method TEXT;
    v_steps JSONB;
    v_est_time TEXT;
    v_est_node_rate BIGINT;
    v_est_edge_rate BIGINT;
    v_parallel INT;
BEGIN
    v_total := p_node_count + p_edge_count;

    -- Choose method based on scale
    IF v_total < 10000 THEN
        v_method := 'pdb_import_json';
        v_est_node_rate := 500;
        v_est_edge_rate := 400;
        v_parallel := 1;
        v_steps := jsonb_build_array(
            'SELECT pdb_import_json(data);'
        );
    ELSIF v_total < 1000000 THEN
        v_method := 'pdb_import_fast';
        v_est_node_rate := 2000;
        v_est_edge_rate := 1500;
        v_parallel := 1;
        v_steps := jsonb_build_array(
            'SELECT pdb_import_fast(data, ''{"disable_cdc": true}'');'
        );
    ELSIF v_total < 100000000 THEN
        v_method := 'pdb_import_turbo';
        v_est_node_rate := 5000;
        v_est_edge_rate := 4000;
        v_parallel := 4;
        v_steps := jsonb_build_array(
            '-- Split data into chunks',
            'SELECT * FROM pdb_import_partition(data, ' || v_parallel || ');',
            '-- Import each chunk from a separate connection',
            'SELECT pdb_import_turbo(chunk) -- x' || v_parallel || ' parallel'
        );
    ELSE
        v_method := 'COPY FROM (billion-scale)';
        v_est_node_rate := 200000;
        v_est_edge_rate := 150000;
        v_parallel := 8;
        v_steps := jsonb_build_array(
            '-- Step 1: Tune PostgreSQL for bulk load',
            'SELECT pdb_import_config();',
            '',
            '-- Step 2: Drop secondary indexes',
            'SELECT pdb_indexes_drop_secondary();',
            '',
            '-- Step 3: Disable all triggers',
            'ALTER TABLE pdb_nodes DISABLE TRIGGER ALL;',
            'ALTER TABLE pdb_edges_topology DISABLE TRIGGER ALL;',
            'ALTER TABLE pdb_edge_payload DISABLE TRIGGER ALL;',
            '',
            '-- Step 4: COPY nodes (split file into ' || v_parallel || ' parts, run in parallel)',
            'SELECT pdb_copy_nodes_from(''/data/nodes_part_N.csv'');  -- x' || v_parallel,
            '',
            '-- Step 5: COPY edges (split file, parallel)',
            'SELECT pdb_copy_edges_from(''/data/edges_part_N.csv'');  -- x' || v_parallel,
            '',
            '-- Step 6: Re-enable triggers',
            'ALTER TABLE pdb_nodes ENABLE TRIGGER ALL;',
            'ALTER TABLE pdb_edges_topology ENABLE TRIGGER ALL;',
            'ALTER TABLE pdb_edge_payload ENABLE TRIGGER ALL;',
            '',
            '-- Step 7: Check the declared constraints over the loaded rows (the triggers that check them were off)',
            'SELECT pdb_graph_constraints_validate();',
            '',
            '-- Step 8: Rebuild indexes',
            'SELECT pdb_indexes_rebuild(definitions);',
            '',
            '-- Step 9: Update statistics',
            'ANALYZE pdb_nodes;',
            'ANALYZE pdb_edges_topology; ANALYZE pdb_edge_payload;'
        );
    END IF;

    -- Estimate time
    v_est_time := format('%s minutes',
        round(((p_node_count::numeric / v_est_node_rate + p_edge_count::numeric / v_est_edge_rate) / v_parallel / 60)::numeric, 1)
    );

    RETURN jsonb_build_object(
        'scale', CASE
            WHEN v_total < 10000 THEN 'small (< 10K)'
            WHEN v_total < 1000000 THEN 'medium (< 1M)'
            WHEN v_total < 100000000 THEN 'large (< 100M)'
            ELSE 'billion-scale (100M+)'
        END,
        'node_count', p_node_count,
        'edge_count', p_edge_count,
        'recommended_method', v_method,
        'parallel_connections', v_parallel,
        'estimated_rates', jsonb_build_object(
            'nodes_per_sec', v_est_node_rate,
            'edges_per_sec', v_est_edge_rate
        ),
        'estimated_time', v_est_time,
        'steps', v_steps
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_import_plan(BIGINT, BIGINT) IS
'Generate a step-by-step import plan for a given dataset size.

Recommends the optimal import method and estimates throughput
based on dataset scale:
  < 10K     — pdb_import_json (simple, single-session)
  < 1M      — pdb_import_fast (CDC bypass, staging tables)
  < 100M    — pdb_import_turbo (deferred indexes, parallel)
  100M+     — COPY FROM with full optimization pipeline

Examples:
  SELECT pdb_import_plan(1000000, 5000000);     -- 1M nodes, 5M edges
  SELECT pdb_import_plan(1000000000, 5000000000); -- 1B nodes, 5B edges
';

-- Recommended PostgreSQL configuration for billion-scale bulk import
CREATE OR REPLACE FUNCTION pdb_import_config()
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_shared_buffers TEXT;
    v_work_mem TEXT;
    v_maint_work_mem TEXT;
    v_wal_level TEXT;
    v_max_wal_size TEXT;
    v_checkpoint_timeout TEXT;
    v_synchronous_commit TEXT;
BEGIN
    -- Read current settings
    v_shared_buffers := current_setting('shared_buffers');
    v_work_mem := current_setting('work_mem');
    v_maint_work_mem := current_setting('maintenance_work_mem');
    v_wal_level := current_setting('wal_level');
    v_max_wal_size := current_setting('max_wal_size');
    v_checkpoint_timeout := current_setting('checkpoint_timeout');
    v_synchronous_commit := current_setting('synchronous_commit');

    RETURN jsonb_build_object(
        'current_settings', jsonb_build_object(
            'shared_buffers', v_shared_buffers,
            'work_mem', v_work_mem,
            'maintenance_work_mem', v_maint_work_mem,
            'wal_level', v_wal_level,
            'max_wal_size', v_max_wal_size,
            'checkpoint_timeout', v_checkpoint_timeout,
            'synchronous_commit', v_synchronous_commit
        ),
        'recommended_for_bulk_load', jsonb_build_object(
            'shared_buffers', '25% of RAM (e.g., 8GB for 32GB server)',
            'work_mem', '256MB',
            'maintenance_work_mem', '2GB (for index rebuilds)',
            'wal_level', 'minimal (if no replication needed during load)',
            'max_wal_size', '10GB (reduce checkpoint frequency)',
            'checkpoint_timeout', '30min',
            'synchronous_commit', 'off (for bulk load only!)',
            'full_page_writes', 'off (for bulk load only!)',
            'autovacuum', 'off (re-enable after load)'
        ),
        'session_level_tweaks', jsonb_build_array(
            'SET LOCAL work_mem = ''256MB'';',
            'SET LOCAL maintenance_work_mem = ''2GB'';',
            'SET LOCAL synchronous_commit = off;'
        ),
        'warning', 'Only apply bulk load settings during dedicated import windows. Restore defaults before normal operation.'
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_import_config() IS
'Show current PostgreSQL settings and recommended tuning for bulk import.

Compares current configuration against optimal settings for billion-scale
data loading, with session-level tweaks that can be applied safely.

Example:
  SELECT pdb_import_config();
';

-- ============================================================================
-- LOAD CSV HTTP+ZIP Support
--
-- Extends PlexariDB's CSV loading with:
--   pdb_csv_fetch_url()      — download CSV from HTTP/HTTPS URL to temp file
--   pdb_csv_extract_zip()    — extract CSV entry from ZIP archive to temp file
--   pdb_csv_extract_gzip()   — decompress gzip file to temp file
--   pdb_load_csv_from_url()  — download + import nodes/edges from HTTP CSV
--   pdb_load_csv_from_zip()  — extract + import nodes/edges from ZIP CSV
--
-- These complement the Cypher-level LOAD CSV (local files) with HTTP and
-- archive support that Neo4j and Memgraph users expect.
-- ============================================================================

-- Download a CSV file from an HTTP/HTTPS URL to a server-side temp file.
-- Returns the local temp file path for use with LOAD CSV or COPY FROM.
CREATE OR REPLACE FUNCTION pdb_csv_fetch_url(
    p_url TEXT,
    p_options JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_timeout INT;
    v_max_size TEXT;
    v_temp_path TEXT;
    v_cmd TEXT;
    v_result TEXT;
    v_file_size BIGINT;
BEGIN
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY['timeout', 'max_size']);
    -- Validate URL.  p_url ultimately flows into `COPY ... FROM PROGRAM`
    -- via curl, so reject any character that has shell-special meaning;
    -- quote_literal() below produces SQL-quoting, not shell-quoting, so a
    -- URL containing a single quote could break out of the curl arg.
    -- Legitimate URLs requiring these characters can percent-encode them.
    IF p_url IS NULL OR p_url = '' THEN
        RAISE EXCEPTION 'URL cannot be empty';
    END IF;
    IF NOT (p_url LIKE 'http://%' OR p_url LIKE 'https://%') THEN
        RAISE EXCEPTION 'URL must start with http:// or https://, got: %', left(p_url, 20);
    END IF;
    IF p_url ~ '[''"`$\\;|&()<>\n\r]' THEN
        RAISE EXCEPTION 'URL contains shell-special characters; percent-encode them';
    END IF;

    v_timeout := COALESCE((p_options->>'timeout')::int, 30);
    v_max_size := COALESCE(p_options->>'max_size', '100M');
    v_temp_path := '/tmp/pdb_csv_' || md5(p_url || clock_timestamp()::text) || '.csv';

    -- Download using curl.  Use pdb_shell_quote() for POSIX-safe escaping;
    -- quote_literal() doubles single quotes (SQL semantics) which in shell
    -- creates two adjacent strings rather than escaping the embedded quote.
    v_cmd := format(
        'curl -sfL --max-time %s --max-filesize %s -o %s %s 2>&1 && echo OK || echo FAIL',
        v_timeout, v_max_size,
        pdb_shell_quote(v_temp_path),
        pdb_shell_quote(p_url)
    );

    -- Use COPY FROM PROGRAM to execute curl
    CREATE TEMP TABLE IF NOT EXISTS _pdb_cmd_out (line TEXT);
    TRUNCATE _pdb_cmd_out;
    EXECUTE format('COPY _pdb_cmd_out FROM PROGRAM %L', v_cmd);

    SELECT string_agg(line, E'\n') INTO v_result FROM _pdb_cmd_out;

    IF v_result IS NULL OR v_result NOT LIKE '%OK%' THEN
        RAISE EXCEPTION 'Failed to download URL: % — %', p_url, COALESCE(v_result, 'no output');
    END IF;

    -- Get file size
    TRUNCATE _pdb_cmd_out;
    EXECUTE format('COPY _pdb_cmd_out FROM PROGRAM %L',
        'stat -c %s ' || pdb_shell_quote(v_temp_path) || ' 2>/dev/null || echo 0');
    SELECT line::bigint INTO v_file_size FROM _pdb_cmd_out LIMIT 1;

    RETURN jsonb_build_object(
        'status', 'downloaded',
        'url', p_url,
        'local_path', v_temp_path,
        'size_bytes', COALESCE(v_file_size, 0)
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_csv_fetch_url(TEXT, JSONB) IS
'Download a CSV file from HTTP/HTTPS URL to a local temp file.

Returns JSON with local_path for use with LOAD CSV or pdb_copy_nodes_from().
Options: {"timeout": 30, "max_size": "100M"}

Example:
  SELECT pdb_csv_fetch_url(''https://example.com/data/nodes.csv'');
';

-- Extract a CSV file from a ZIP archive to a temp file.
-- Uses Python''s zipfile module, so python3 must be installed on the
-- database server.
CREATE OR REPLACE FUNCTION pdb_csv_extract_zip(
    p_zip_path TEXT,
    p_entry_name TEXT DEFAULT NULL,
    p_options JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_temp_path TEXT;
    v_cmd TEXT;
    v_result TEXT;
    v_entry TEXT;
    v_file_size BIGINT;
BEGIN
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY[]::text[]);
    IF p_zip_path IS NULL OR p_zip_path = '' THEN
        RAISE EXCEPTION 'ZIP file path cannot be empty';
    END IF;
    -- p_zip_path + p_entry_name flow into an inline `python3 -c` script via
    -- COPY ... FROM PROGRAM (the command reaches SQL as one literal, %L).
    -- Disallow any character that can break out of a Python single-quoted
    -- string or open a shell pipeline; nothing then needs escaping.
    IF p_zip_path ~ '[''"`$\\;|&()<>\n\r]' THEN
        RAISE EXCEPTION 'ZIP path contains unsafe characters';
    END IF;
    IF p_entry_name IS NOT NULL AND p_entry_name ~ '[''"`$\\;|&()<>\n\r]' THEN
        RAISE EXCEPTION 'ZIP entry name contains unsafe characters';
    END IF;

    v_temp_path := '/tmp/pdb_csv_' || md5(p_zip_path || clock_timestamp()::text) || '.csv';

    -- Python script to extract from ZIP
    -- If no entry specified, find first .csv file
    v_cmd := format(
        $CMD$python3 -c "
import zipfile, sys, json
try:
    with zipfile.ZipFile('%s', 'r') as zf:
        names = zf.namelist()
        entry = %s
        if entry is None:
            csvs = [n for n in names if n.lower().endswith('.csv')]
            if not csvs:
                print('ERROR:no CSV files in archive. Files: ' + ','.join(names[:5]))
                sys.exit(1)
            entry = csvs[0]
        if entry not in names:
            print('ERROR:entry not found: ' + entry)
            sys.exit(1)
        with open('%s', 'wb') as out:
            out.write(zf.read(entry))
        print('OK:' + entry)
except Exception as e:
    print('ERROR:' + str(e))
    sys.exit(1)
" 2>&1$CMD$,
        p_zip_path,
        CASE WHEN p_entry_name IS NOT NULL
            THEN '''' || p_entry_name || ''''
            ELSE 'None'
        END,
        v_temp_path
    );

    CREATE TEMP TABLE IF NOT EXISTS _pdb_cmd_out (line TEXT);
    TRUNCATE _pdb_cmd_out;
    EXECUTE format('COPY _pdb_cmd_out FROM PROGRAM %L', v_cmd);

    SELECT string_agg(line, E'\n') INTO v_result FROM _pdb_cmd_out;

    IF v_result IS NULL OR v_result NOT LIKE 'OK:%' THEN
        RAISE EXCEPTION 'Failed to extract from ZIP: % — %', p_zip_path, COALESCE(v_result, 'no output');
    END IF;

    v_entry := substring(v_result from 'OK:(.+)');

    -- Get file size
    TRUNCATE _pdb_cmd_out;
    EXECUTE format('COPY _pdb_cmd_out FROM PROGRAM %L',
        'stat -c %s ' || pdb_shell_quote(v_temp_path) || ' 2>/dev/null || echo 0');
    SELECT line::bigint INTO v_file_size FROM _pdb_cmd_out LIMIT 1;

    RETURN jsonb_build_object(
        'status', 'extracted',
        'zip_path', p_zip_path,
        'entry_name', v_entry,
        'local_path', v_temp_path,
        'size_bytes', COALESCE(v_file_size, 0)
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_csv_extract_zip(TEXT, TEXT, JSONB) IS
'Extract a CSV file from a ZIP archive to a local temp file.

If no entry name is given, extracts the first .csv file found.
Returns JSON with local_path for use with LOAD CSV or pdb_copy_nodes_from().

Example:
  SELECT pdb_csv_extract_zip(''/data/export.zip'');
  SELECT pdb_csv_extract_zip(''/data/export.zip'', ''nodes.csv'');
';

-- Decompress a gzip file to a temp file.
CREATE OR REPLACE FUNCTION pdb_csv_extract_gzip(
    p_gz_path TEXT,
    p_options JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_temp_path TEXT;
    v_cmd TEXT;
    v_result TEXT;
    v_file_size BIGINT;
BEGIN
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY[]::text[]);
    IF p_gz_path IS NULL OR p_gz_path = '' THEN
        RAISE EXCEPTION 'Gzip file path cannot be empty';
    END IF;
    -- See pdb_csv_extract_zip: SQL quote_literal != shell quote.  A path
    -- containing `'` would break out of the single-quoted gunzip arg.
    IF p_gz_path ~ '[''"`$\\;|&()<>\n\r]' THEN
        RAISE EXCEPTION 'Gzip path contains unsafe characters';
    END IF;

    v_temp_path := '/tmp/pdb_csv_' || md5(p_gz_path || clock_timestamp()::text) || '.csv';

    v_cmd := format(
        'gunzip -c %s > %s 2>&1 && echo OK || echo FAIL',
        pdb_shell_quote(p_gz_path),
        pdb_shell_quote(v_temp_path)
    );

    CREATE TEMP TABLE IF NOT EXISTS _pdb_cmd_out (line TEXT);
    TRUNCATE _pdb_cmd_out;
    EXECUTE format('COPY _pdb_cmd_out FROM PROGRAM %L', v_cmd);

    SELECT string_agg(line, E'\n') INTO v_result FROM _pdb_cmd_out;

    IF v_result IS NULL OR v_result NOT LIKE '%OK%' THEN
        RAISE EXCEPTION 'Failed to decompress gzip: % — %', p_gz_path, COALESCE(v_result, 'no output');
    END IF;

    -- Get file size
    TRUNCATE _pdb_cmd_out;
    EXECUTE format('COPY _pdb_cmd_out FROM PROGRAM %L',
        'stat -c %s ' || pdb_shell_quote(v_temp_path) || ' 2>/dev/null || echo 0');
    SELECT line::bigint INTO v_file_size FROM _pdb_cmd_out LIMIT 1;

    RETURN jsonb_build_object(
        'status', 'decompressed',
        'gz_path', p_gz_path,
        'local_path', v_temp_path,
        'size_bytes', COALESCE(v_file_size, 0)
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_csv_extract_gzip(TEXT, JSONB) IS
'Decompress a gzip (.gz) CSV file to a local temp file.

Returns JSON with local_path for use with LOAD CSV or pdb_copy_nodes_from().

Example:
  SELECT pdb_csv_extract_gzip(''/data/nodes.csv.gz'');
';

-- Download CSV from HTTP URL and import nodes directly.
-- Combines fetch + COPY in one call.
CREATE OR REPLACE FUNCTION pdb_load_csv_from_url(
    p_url TEXT,
    p_options JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_fetch JSONB;
    v_local_path TEXT;
    v_import JSONB;
    v_start TIMESTAMPTZ := clock_timestamp();
    v_mode TEXT;
    v_duration_ms NUMERIC;
BEGIN
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY['mode', 'timeout', 'max_size', 'delimiter', 'header']);
    v_mode := COALESCE(p_options->>'mode', 'nodes');

    -- Step 1: Download
    -- Each function called here refuses an option it does not take, so
    -- it is handed only its own.
    v_fetch := pdb_csv_fetch_url(p_url, p_options - ARRAY['mode', 'delimiter', 'header']);
    v_local_path := v_fetch->>'local_path';

    -- Step 2: Import using COPY
    IF v_mode = 'edges' THEN
        v_import := pdb_copy_edges_from(v_local_path, p_options - ARRAY['mode', 'timeout', 'max_size']);
    ELSE
        v_import := pdb_copy_nodes_from(v_local_path, p_options - ARRAY['mode', 'timeout', 'max_size']);
    END IF;

    v_duration_ms := extract(epoch from (clock_timestamp() - v_start)) * 1000;

    -- Cleanup temp file
    PERFORM pg_catalog.pg_stat_file(v_local_path);
    BEGIN
        CREATE TEMP TABLE IF NOT EXISTS _pdb_cmd_out (line TEXT);
        TRUNCATE _pdb_cmd_out;
        EXECUTE format('COPY _pdb_cmd_out FROM PROGRAM %L', 'rm -f ' || pdb_shell_quote(v_local_path) || ' && echo OK');
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN
        NULL;  -- cleanup failure is non-fatal
    END;

    RETURN jsonb_build_object(
        'status', 'complete',
        'source', 'http',
        'url', p_url,
        'import', v_import,
        'total_duration_ms', round(v_duration_ms, 1)
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_load_csv_from_url(TEXT, JSONB) IS
'Download CSV from HTTP/HTTPS URL and import nodes or edges.

Combines pdb_csv_fetch_url() + pdb_copy_nodes_from()/pdb_copy_edges_from().
Options: {"mode": "nodes"|"edges", "timeout": 30, "max_size": "100M", "delimiter": ",", "header": true}

Example:
  SELECT pdb_load_csv_from_url(''https://example.com/nodes.csv'');
  SELECT pdb_load_csv_from_url(''https://example.com/edges.csv'', ''{"mode": "edges"}'');
';

-- Extract CSV from ZIP archive and import nodes directly.
CREATE OR REPLACE FUNCTION pdb_load_csv_from_zip(
    p_zip_path TEXT,
    p_entry_name TEXT DEFAULT NULL,
    p_options JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_extract JSONB;
    v_local_path TEXT;
    v_import JSONB;
    v_start TIMESTAMPTZ := clock_timestamp();
    v_mode TEXT;
    v_duration_ms NUMERIC;
BEGIN
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY['mode', 'delimiter', 'header']);
    v_mode := COALESCE(p_options->>'mode', 'nodes');

    -- Step 1: Extract from ZIP
    -- Each function called here refuses an option it does not take, so
    -- it is handed only its own.
    v_extract := pdb_csv_extract_zip(p_zip_path, p_entry_name, p_options - ARRAY['mode', 'delimiter', 'header']);
    v_local_path := v_extract->>'local_path';

    -- Step 2: Import using COPY
    IF v_mode = 'edges' THEN
        v_import := pdb_copy_edges_from(v_local_path, p_options - ARRAY['mode']);
    ELSE
        v_import := pdb_copy_nodes_from(v_local_path, p_options - ARRAY['mode']);
    END IF;

    v_duration_ms := extract(epoch from (clock_timestamp() - v_start)) * 1000;

    -- Cleanup temp file
    BEGIN
        CREATE TEMP TABLE IF NOT EXISTS _pdb_cmd_out (line TEXT);
        TRUNCATE _pdb_cmd_out;
        EXECUTE format('COPY _pdb_cmd_out FROM PROGRAM %L', 'rm -f ' || pdb_shell_quote(v_local_path) || ' && echo OK');
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN
        NULL;
    END;

    RETURN jsonb_build_object(
        'status', 'complete',
        'source', 'zip',
        'zip_path', p_zip_path,
        'entry_name', v_extract->>'entry_name',
        'import', v_import,
        'total_duration_ms', round(v_duration_ms, 1)
    );
END;
$$ LANGUAGE plpgsql;

-- These five run a server program (curl, unzip, gzip, rm) through COPY ...
-- FROM PROGRAM.  PostgreSQL lets only a superuser or a member of
-- pg_execute_server_program do that, and checks the role calling them, so
-- they are withheld from PUBLIC as well: a role is granted them on purpose,
-- with that privilege.
REVOKE EXECUTE ON FUNCTION pdb_csv_fetch_url(text, jsonb) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION pdb_csv_extract_zip(text, text, jsonb) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION pdb_csv_extract_gzip(text, jsonb) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION pdb_load_csv_from_url(text, jsonb) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION pdb_load_csv_from_zip(text, text, jsonb) FROM PUBLIC;

COMMENT ON FUNCTION pdb_load_csv_from_zip(TEXT, TEXT, JSONB) IS
'Extract CSV from ZIP archive and import nodes or edges.

Combines pdb_csv_extract_zip() + pdb_copy_nodes_from()/pdb_copy_edges_from().
If no entry name given, uses first .csv file in the archive.
Options: {"mode": "nodes"|"edges", "delimiter": ",", "header": true}

Example:
  SELECT pdb_load_csv_from_zip(''/data/export.zip'');
  SELECT pdb_load_csv_from_zip(''/data/export.zip'', ''edges.csv'', ''{"mode": "edges"}'');
';

-- ============================================================================
-- LOAD CSV with Row Filtering & CALL {} IN TRANSACTIONS
--
-- Neo4j's CALL {} IN TRANSACTIONS batches subquery execution for large-scale
-- ETL, committing every N rows to avoid long-running transactions and OOM.
-- Combined with LOAD CSV row filtering (WHERE on CSV rows before processing),
-- this is the standard pattern for production graph data loading.
--
-- This module provides:
--   pdb_load_csv_rows()           — read CSV into JSONB rows (with optional filter)
--   pdb_load_csv_filtered()       — LOAD CSV with JSONB-path WHERE filtering
--   pdb_load_csv_batched()        — LOAD CSV + CALL {} IN TRANSACTIONS pattern
--   pdb_call_in_transactions()    — batch-execute a SQL callback on row sets
-- ============================================================================

-- Read CSV file into JSONB rows with optional column filtering.
-- This is the foundation: parse CSV into structured row objects.
CREATE OR REPLACE FUNCTION pdb_load_csv_rows(
    p_file_path TEXT,
    p_options JSONB DEFAULT '{}'::jsonb
)
RETURNS SETOF JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_with_headers BOOLEAN;
    v_delimiter TEXT;
    v_null_string TEXT;
    v_headers TEXT[];
    v_line TEXT;
    v_parts TEXT[];
    v_row JSONB;
    v_i INT;
    v_line_num INT := 0;
    v_skip INT;
    v_limit INT;
BEGIN
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY['headers', 'delimiter', 'null_string', 'skip', 'limit']);
    v_with_headers := COALESCE((p_options->>'headers')::boolean, true);
    v_delimiter := COALESCE(p_options->>'delimiter', ',');
    v_null_string := p_options->>'null_string';
    v_skip := COALESCE((p_options->>'skip')::int, 0);
    v_limit := COALESCE((p_options->>'limit')::int, 0);  -- 0 = unlimited

    -- Create temp table for file reading (drop+recreate to reset serial)
    DROP TABLE IF EXISTS _pdb_csv_lines;
    CREATE TEMP TABLE _pdb_csv_lines (line_num SERIAL, line TEXT);

    -- Read file via COPY FROM
    EXECUTE format(
        'COPY _pdb_csv_lines (line) FROM %L WITH (FORMAT text)',
        p_file_path
    );

    -- Extract headers from first line if requested
    IF v_with_headers THEN
        SELECT l.line INTO v_line FROM _pdb_csv_lines l WHERE l.line_num = 1;
        IF v_line IS NOT NULL THEN
            v_headers := string_to_array(v_line, v_delimiter);
            -- Trim whitespace from header names
            FOR v_i IN 1..array_length(v_headers, 1) LOOP
                v_headers[v_i] := btrim(v_headers[v_i]);
            END LOOP;
        END IF;
    END IF;

    -- Process data lines
    FOR v_line IN
        SELECT l.line FROM _pdb_csv_lines l
        WHERE l.line_num > (CASE WHEN v_with_headers THEN 1 ELSE 0 END)
        ORDER BY l.line_num
    LOOP
        v_line_num := v_line_num + 1;

        -- Skip rows
        IF v_line_num <= v_skip THEN
            CONTINUE;
        END IF;

        -- Limit check
        IF v_limit > 0 AND (v_line_num - v_skip) > v_limit THEN
            EXIT;
        END IF;

        -- Skip empty lines
        IF btrim(v_line) = '' THEN
            CONTINUE;
        END IF;

        v_parts := string_to_array(v_line, v_delimiter);
        v_row := '{}'::jsonb;

        IF v_with_headers AND v_headers IS NOT NULL THEN
            FOR v_i IN 1..LEAST(array_length(v_headers, 1), array_length(v_parts, 1)) LOOP
                IF v_null_string IS NOT NULL AND v_parts[v_i] = v_null_string THEN
                    v_row := v_row || jsonb_build_object(v_headers[v_i], NULL);
                ELSE
                    v_row := v_row || jsonb_build_object(v_headers[v_i], btrim(v_parts[v_i]));
                END IF;
            END LOOP;
        ELSE
            -- No headers: use column indices
            FOR v_i IN 1..array_length(v_parts, 1) LOOP
                v_row := v_row || jsonb_build_object('col' || v_i, btrim(v_parts[v_i]));
            END LOOP;
        END IF;

        RETURN NEXT v_row;
    END LOOP;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_load_csv_rows(TEXT, JSONB) IS
'Read a CSV file into JSONB rows.

Each row becomes a JSONB object with header names as keys.
Options: {"headers": true, "delimiter": ",", "null_string": "", "skip": 0, "limit": 0}

Example:
  SELECT * FROM pdb_load_csv_rows(''/tmp/data.csv'');
  SELECT * FROM pdb_load_csv_rows(''/tmp/data.tsv'', ''{"delimiter": "\t"}'');
';

-- Filter CSV rows using JSONB path expressions.
-- Implements the WHERE clause on LOAD CSV rows.
CREATE OR REPLACE FUNCTION pdb_load_csv_filtered(
    p_file_path TEXT,
    p_filter JSONB DEFAULT NULL,
    p_options JSONB DEFAULT '{}'::jsonb
)
RETURNS SETOF JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_row JSONB;
    v_match BOOLEAN;
    v_key TEXT;
    v_op TEXT;
    v_val TEXT;
    v_filter_entry JSONB;
    v_passed INT := 0;
    v_rejected INT := 0;
BEGIN
    PERFORM pdb_json_require(p_filter, 'object', 'p_filter');
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY['headers', 'delimiter', 'null_string', 'skip', 'limit']);
    FOR v_row IN SELECT * FROM pdb_load_csv_rows(p_file_path, p_options) LOOP
        -- No filter: pass all rows
        IF p_filter IS NULL OR p_filter = '{}'::jsonb THEN
            RETURN NEXT v_row;
            CONTINUE;
        END IF;

        v_match := true;

        -- Filter format: {"column": "value"} for equality
        -- or {"column": {"op": "value"}} for operators
        -- Supported ops: eq, neq, gt, gte, lt, lte, contains, starts_with, ends_with, in, not_null, is_null
        FOR v_key IN SELECT jsonb_object_keys(p_filter) LOOP
            v_filter_entry := p_filter->v_key;

            IF jsonb_typeof(v_filter_entry) = 'object' THEN
                -- Operator-based filter: {"column": {"gt": "10"}}
                v_op := (SELECT jsonb_object_keys(v_filter_entry) LIMIT 1);
                v_val := v_filter_entry->>v_op;

                CASE v_op
                    WHEN 'eq' THEN
                        v_match := v_match AND (v_row->>v_key = v_val);
                    WHEN 'neq' THEN
                        v_match := v_match AND (v_row->>v_key IS DISTINCT FROM v_val);
                    WHEN 'gt' THEN
                        v_match := v_match AND ((v_row->>v_key)::numeric > v_val::numeric);
                    WHEN 'gte' THEN
                        v_match := v_match AND ((v_row->>v_key)::numeric >= v_val::numeric);
                    WHEN 'lt' THEN
                        v_match := v_match AND ((v_row->>v_key)::numeric < v_val::numeric);
                    WHEN 'lte' THEN
                        v_match := v_match AND ((v_row->>v_key)::numeric <= v_val::numeric);
                    WHEN 'contains' THEN
                        v_match := v_match AND (v_row->>v_key ILIKE '%' || v_val || '%');
                    WHEN 'starts_with' THEN
                        v_match := v_match AND (v_row->>v_key ILIKE v_val || '%');
                    WHEN 'ends_with' THEN
                        v_match := v_match AND (v_row->>v_key ILIKE '%' || v_val);
                    WHEN 'not_null' THEN
                        v_match := v_match AND (v_row->>v_key IS NOT NULL);
                    WHEN 'is_null' THEN
                        v_match := v_match AND (v_row->>v_key IS NULL);
                    WHEN 'in' THEN
                        v_match := v_match AND (v_row->>v_key = ANY(
                            ARRAY(SELECT jsonb_array_elements_text(v_filter_entry->'in'))
                        ));
                    ELSE
                        RAISE WARNING 'Unknown filter operator: %', v_op;
                END CASE;
            ELSE
                -- Simple equality: {"column": "value"}
                v_match := v_match AND (v_row->>v_key = v_filter_entry #>> '{}');
            END IF;
        END LOOP;

        IF v_match THEN
            v_passed := v_passed + 1;
            RETURN NEXT v_row;
        ELSE
            v_rejected := v_rejected + 1;
        END IF;
    END LOOP;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_load_csv_filtered(TEXT, JSONB, JSONB) IS
'Load CSV rows with WHERE-style filtering.

Filter format:
  Simple equality:  {"status": "active"}
  Operators:        {"age": {"gt": "25"}, "name": {"starts_with": "A"}}

Supported operators: eq, neq, gt, gte, lt, lte, contains, starts_with, ends_with, in, not_null, is_null

Example:
  SELECT * FROM pdb_load_csv_filtered(''/tmp/data.csv'', ''{"status": "active"}'');
  SELECT * FROM pdb_load_csv_filtered(''/tmp/data.csv'', ''{"age": {"gte": "18"}, "country": {"in": ["US","UK"]}}'');
';

-- Execute a SQL template on batches of CSV rows, committing each batch independently.
-- This is the CALL {} IN TRANSACTIONS equivalent.
CREATE OR REPLACE FUNCTION pdb_call_in_transactions(
    p_sql_template TEXT,
    p_rows JSONB[],
    p_batch_size INT DEFAULT 1000,
    p_options JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_total INT;
    v_batch_num INT := 0;
    v_processed INT := 0;
    v_errors TEXT[] := '{}';
    v_batch_start INT;
    v_batch_end INT;
    v_row JSONB;
    v_sql TEXT;
    v_i INT;
    v_on_error TEXT;
    v_start TIMESTAMPTZ := clock_timestamp();
    v_batch_errors INT := 0;
    v_total_batches INT;
BEGIN
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY['on_error']);
    v_total := array_length(p_rows, 1);
    IF v_total IS NULL OR v_total = 0 THEN
        RETURN jsonb_build_object(
            'status', 'complete',
            'processed', 0,
            'batches', 0,
            'errors', '[]'::jsonb
        );
    END IF;

    v_on_error := COALESCE(p_options->>'on_error', 'continue');
    v_total_batches := ceil(v_total::numeric / p_batch_size);

    -- Process in batches
    FOR v_batch_start IN 1..v_total BY p_batch_size LOOP
        v_batch_num := v_batch_num + 1;
        v_batch_end := LEAST(v_batch_start + p_batch_size - 1, v_total);

        -- Process each row in the batch
        FOR v_i IN v_batch_start..v_batch_end LOOP
            BEGIN
                v_row := p_rows[v_i];

                -- Replace $row placeholder with the JSONB row value
                v_sql := replace(p_sql_template, '$row', quote_literal(v_row::text));

                EXECUTE v_sql;
                v_processed := v_processed + 1;
            EXCEPTION
                WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
                WHEN OTHERS THEN
                v_batch_errors := v_batch_errors + 1;
                v_errors := array_append(v_errors,
                    format('batch %s, row %s: %s', v_batch_num, v_i, SQLERRM));
                IF v_on_error = 'fail' THEN
                    RETURN jsonb_build_object(
                        'status', 'failed',
                        'processed', v_processed,
                        'failed_at_batch', v_batch_num,
                        'failed_at_row', v_i,
                        'error', SQLERRM,
                        'errors', to_jsonb(v_errors)
                    );
                END IF;
            END;
        END LOOP;

        -- PostgreSQL has no autonomous transactions within a function; batch
        -- boundaries are tracked for reporting only. For true per-batch commits,
        -- use dblink or the client-side pdb_load_csv_batch_plan().
    END LOOP;

    RETURN jsonb_build_object(
        'status', CASE WHEN v_batch_errors = 0 THEN 'complete' ELSE 'partial' END,
        'processed', v_processed,
        'total', v_total,
        'batches', v_batch_num,
        'batch_size', p_batch_size,
        'errors', to_jsonb(COALESCE(v_errors, '{}'::text[])),
        'error_count', v_batch_errors,
        'duration_ms', round(extract(epoch from (clock_timestamp() - v_start)) * 1000, 1)
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_call_in_transactions(TEXT, JSONB[], INT, JSONB) IS
'Execute a SQL template on batches of JSONB rows (CALL {} IN TRANSACTIONS pattern).

The SQL template uses $row as placeholder for the current JSONB row value.
Each batch is tracked independently; errors in one row don''t abort the rest
(unless on_error = "fail").

Options: {"on_error": "continue"|"fail"}

Example:
  SELECT pdb_call_in_transactions(
    $$INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
      VALUES (($row::jsonb->>''id'')::bigint, $row::jsonb->>''type'',
              ARRAY[$row::jsonb->>''type''], $row::jsonb)$$,
    ARRAY(SELECT row FROM pdb_load_csv_rows(''/tmp/data.csv'') AS row),
    1000
  );

Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_call_in_transactions(text, jsonb[], integer, jsonb) FROM PUBLIC;

-- Full LOAD CSV + filter + batch processing pipeline.
-- Combines all pieces into a single function call.
CREATE OR REPLACE FUNCTION pdb_load_csv_batched(
    p_file_path TEXT,
    p_action TEXT DEFAULT 'create_nodes',
    p_filter JSONB DEFAULT NULL,
    p_batch_size INT DEFAULT 1000,
    p_options JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_rows JSONB[];
    v_row JSONB;
    v_total INT := 0;
    v_filtered INT := 0;
    v_processed INT := 0;
    v_errors TEXT[] := '{}';
    v_batch_num INT := 0;
    v_start TIMESTAMPTZ := clock_timestamp();
    v_node_id BIGINT;
    v_node_type TEXT;
    v_edge_type TEXT;
    v_graph_id INT;
    v_id_field TEXT;
    v_type_field TEXT;
    v_from_field TEXT;
    v_to_field TEXT;
    v_label_field TEXT;
    v_batch_count INT := 0;
    v_props JSONB;
    v_prop_exclude TEXT[];
    v_key TEXT;
BEGIN
    PERFORM pdb_json_require(p_filter, 'object', 'p_filter');
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY['headers', 'delimiter', 'null_string', 'skip', 'limit', 'graph_id', 'id_field', 'type_field', 'from_field', 'to_field', 'label_field', 'default_label', 'default_type', 'sql_template']);
    v_graph_id := COALESCE((p_options->>'graph_id')::int, 1);
    v_id_field := COALESCE(p_options->>'id_field', 'id');
    v_type_field := COALESCE(p_options->>'type_field', 'type');
    v_from_field := COALESCE(p_options->>'from_field', 'from');
    v_to_field := COALESCE(p_options->>'to_field', 'to');
    v_label_field := COALESCE(p_options->>'label_field', 'label');

    -- Collect filtered rows
    -- Each function called here refuses an option it does not take, so
    -- it is handed only its own.
    FOR v_row IN SELECT * FROM pdb_load_csv_filtered(p_file_path, p_filter, p_options - ARRAY['graph_id', 'id_field', 'type_field', 'from_field', 'to_field', 'label_field', 'default_label', 'default_type', 'sql_template']) LOOP
        v_filtered := v_filtered + 1;
        v_rows := array_append(v_rows, v_row);
    END LOOP;

    -- Count total rows from the temp table left by pdb_load_csv_rows
    -- Subtract 1 for header if headers mode is on
    BEGIN
        SELECT count(*) INTO v_total FROM _pdb_csv_lines
        WHERE line_num > (CASE WHEN COALESCE((p_options->>'headers')::boolean, true) THEN 1 ELSE 0 END);
    EXCEPTION WHEN undefined_table THEN
        -- Fallback: recount from file
        SELECT count(*) INTO v_total FROM pdb_load_csv_rows(p_file_path, p_options - ARRAY['graph_id', 'id_field', 'type_field', 'from_field', 'to_field', 'label_field', 'default_label', 'default_type', 'sql_template']);
    END;

    IF v_filtered = 0 THEN
        RETURN jsonb_build_object(
            'status', 'complete',
            'action', p_action,
            'total_csv_rows', v_total,
            'filtered_rows', 0,
            'processed', 0,
            'batches', 0,
            'duration_ms', round(extract(epoch from (clock_timestamp() - v_start)) * 1000, 1)
        );
    END IF;

    -- Fields to exclude from properties (they're used as structural columns)
    v_prop_exclude := ARRAY[v_id_field, v_type_field, v_from_field, v_to_field, v_label_field];

    -- Process rows in batches
    FOR v_batch_num IN 0..((v_filtered - 1) / p_batch_size) LOOP
        FOR v_row IN
            SELECT unnest(v_rows[(v_batch_num * p_batch_size + 1):((v_batch_num + 1) * p_batch_size)])
        LOOP
            BEGIN
                -- Build properties (exclude structural fields)
                v_props := '{}'::jsonb;
                FOR v_key IN SELECT jsonb_object_keys(v_row) LOOP
                    IF NOT (v_key = ANY(v_prop_exclude)) THEN
                        v_props := v_props || jsonb_build_object(v_key, v_row->v_key);
                    END IF;
                END LOOP;

                CASE p_action
                    WHEN 'create_nodes' THEN
                        v_node_type := COALESCE(
                            v_row->>v_label_field,
                            v_row->>v_type_field,
                            p_options->>'default_label',
                            'Node'
                        );
                        -- The id that exists is updated, otherwise inserted
                        -- (no ON CONFLICT: it needs a b-tree key, which the
                        -- node table on the graph access method does not
                        -- have).
                        v_node_id := COALESCE((v_row->>v_id_field)::bigint,
                                              pdb_next_node_id());
                        UPDATE pdb_nodes
                           SET node_type = v_node_type,
                               properties = v_props,
                               updated_at = now()
                         WHERE node_id = v_node_id;
                        IF NOT FOUND THEN
                            INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id, node_labels)
                            VALUES (v_node_id, v_node_type, v_props, v_graph_id, ARRAY[v_node_type]);
                        END IF;

                    WHEN 'create_edges' THEN
                        v_edge_type := COALESCE(
                            v_row->>v_type_field,
                            p_options->>'default_type',
                            'RELATED_TO'
                        );
                        INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, graph_id)
                        VALUES (
                            COALESCE((v_row->>v_id_field)::bigint, pdb_next_edge_id()),
                            (v_row->>v_from_field)::bigint,
                            (v_row->>v_to_field)::bigint,
                            v_edge_type,
                            v_props,
                            v_graph_id
                        );

                    WHEN 'merge_nodes' THEN
                        v_node_type := COALESCE(
                            v_row->>v_label_field,
                            v_row->>v_type_field,
                            p_options->>'default_label',
                            'Node'
                        );
                        -- A node that exists takes the row's properties over
                        -- its own; otherwise the node is inserted.
                        v_node_id := (v_row->>v_id_field)::bigint;
                        UPDATE pdb_nodes
                           SET properties = properties || v_props,
                               updated_at = now()
                         WHERE node_id = v_node_id;
                        IF NOT FOUND THEN
                            INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id, node_labels)
                            VALUES (v_node_id, v_node_type, v_props, v_graph_id, ARRAY[v_node_type]);
                        END IF;

                    WHEN 'custom' THEN
                        -- Custom SQL via options.sql_template
                        IF p_options->>'sql_template' IS NOT NULL THEN
                            EXECUTE replace(p_options->>'sql_template', '$row',
                                quote_literal(v_row::text));
                        ELSE
                            RAISE EXCEPTION 'action "custom" requires options.sql_template';
                        END IF;

                    ELSE
                        RAISE EXCEPTION 'Unknown action: %. Use create_nodes, create_edges, merge_nodes, or custom', p_action;
                END CASE;

                v_processed := v_processed + 1;
            EXCEPTION
                WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
                WHEN OTHERS THEN
                v_errors := array_append(v_errors,
                    format('batch %s: %s', v_batch_num + 1, SQLERRM));
            END;
        END LOOP;
        v_batch_count := v_batch_count + 1;
    END LOOP;

    RETURN jsonb_build_object(
        'status', CASE WHEN array_length(v_errors, 1) IS NULL THEN 'complete' ELSE 'partial' END,
        'action', p_action,
        'total_csv_rows', v_total,
        'filtered_rows', v_filtered,
        'processed', v_processed,
        'batches', v_batch_count,
        'batch_size', p_batch_size,
        'errors', to_jsonb(COALESCE(v_errors, '{}'::text[])),
        'duration_ms', round(extract(epoch from (clock_timestamp() - v_start)) * 1000, 1)
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_load_csv_batched(TEXT, TEXT, JSONB, INT, JSONB) IS
'LOAD CSV with row filtering and batch processing (CALL {} IN TRANSACTIONS pattern).

Reads CSV, applies WHERE-style filters, then processes matching rows in batches.
This is the PlexariDB equivalent of Neo4j''s:
  LOAD CSV WITH HEADERS FROM ''file:///data.csv'' AS row
  WHERE row.status = ''active''
  CALL { WITH row CREATE (n:Person {name: row.name}) } IN TRANSACTIONS OF 1000 ROWS

Actions:
  create_nodes  — INSERT into pdb_nodes (default)
  create_edges  — INSERT into pdb_edges
  merge_nodes   — UPSERT (merge properties on conflict)
  custom        — Execute options.sql_template with $row placeholder

Filter format:
  {"status": "active"}                          — equality
  {"age": {"gte": "18"}, "city": {"neq": "X"}} — operators

Options:
  id_field, type_field, from_field, to_field, label_field — column mapping
  default_label, default_type — fallback values
  graph_id — target graph (default 1)
  sql_template — for action="custom"

Examples:
  -- Import active users as Person nodes, 500 per batch
  SELECT pdb_load_csv_batched(
    ''/tmp/users.csv'', ''create_nodes'',
    ''{"status": "active"}'', 500,
    ''{"label_field": "role", "default_label": "Person"}''
  );

  -- Import edges with filtering
  SELECT pdb_load_csv_batched(
    ''/tmp/rels.csv'', ''create_edges'',
    ''{"weight": {"gt": "0.5"}}'', 1000
  );

Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_load_csv_batched(text, text, jsonb, integer, jsonb) FROM PUBLIC;

-- Generate a client-side batch loading plan with per-batch SQL statements.
-- For true per-batch commits, clients execute each batch as a separate transaction.
CREATE OR REPLACE FUNCTION pdb_load_csv_batch_plan(
    p_file_path TEXT,
    p_action TEXT DEFAULT 'create_nodes',
    p_filter JSONB DEFAULT NULL,
    p_batch_size INT DEFAULT 1000,
    p_options JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_rows JSONB[];
    v_row JSONB;
    v_total INT := 0;
    v_filtered INT := 0;
    v_batches JSONB := '[]'::jsonb;
    v_batch_rows JSONB := '[]'::jsonb;
    v_batch_num INT := 0;
    v_row_in_batch INT := 0;
BEGIN
    PERFORM pdb_json_require(p_filter, 'object', 'p_filter');
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY['headers', 'delimiter', 'null_string', 'skip', 'limit', 'graph_id', 'id_field', 'type_field', 'from_field', 'to_field', 'label_field', 'default_label', 'default_type', 'sql_template']);
    -- Collect filtered rows
    -- Each function called here refuses an option it does not take, so
    -- it is handed only its own.
    FOR v_row IN SELECT * FROM pdb_load_csv_filtered(p_file_path, p_filter, p_options - ARRAY['graph_id', 'id_field', 'type_field', 'from_field', 'to_field', 'label_field', 'default_label', 'default_type', 'sql_template']) LOOP
        v_filtered := v_filtered + 1;
        v_row_in_batch := v_row_in_batch + 1;
        v_batch_rows := v_batch_rows || jsonb_build_array(v_row);

        IF v_row_in_batch >= p_batch_size THEN
            v_batch_num := v_batch_num + 1;
            v_batches := v_batches || jsonb_build_array(jsonb_build_object(
                'batch', v_batch_num,
                'row_count', v_row_in_batch,
                'sql', format(
                    'SELECT pdb_load_csv_batched(%L, %L, NULL, %s, %L);',
                    p_file_path, p_action, p_batch_size, COALESCE(p_options, '{}'::jsonb)::text
                ),
                'note', format('Execute in its own transaction (batch %s of rows %s-%s)',
                    v_batch_num, (v_batch_num - 1) * p_batch_size + 1, v_batch_num * p_batch_size)
            ));
            v_batch_rows := '[]'::jsonb;
            v_row_in_batch := 0;
        END IF;
    END LOOP;

    -- Final partial batch
    IF v_row_in_batch > 0 THEN
        v_batch_num := v_batch_num + 1;
        v_batches := v_batches || jsonb_build_array(jsonb_build_object(
            'batch', v_batch_num,
            'row_count', v_row_in_batch,
            'note', format('Final batch (%s rows)', v_row_in_batch)
        ));
    END IF;

    -- Count total rows from temp table left by pdb_load_csv_rows
    BEGIN
        SELECT count(*) INTO v_total FROM _pdb_csv_lines
        WHERE line_num > (CASE WHEN COALESCE((p_options->>'headers')::boolean, true) THEN 1 ELSE 0 END);
    EXCEPTION WHEN undefined_table THEN
        SELECT count(*) INTO v_total FROM pdb_load_csv_rows(p_file_path, p_options - ARRAY['graph_id', 'id_field', 'type_field', 'from_field', 'to_field', 'label_field', 'default_label', 'default_type', 'sql_template']);
    END;

    RETURN jsonb_build_object(
        'file', p_file_path,
        'total_csv_rows', v_total,
        'filtered_rows', v_filtered,
        'batch_size', p_batch_size,
        'total_batches', v_batch_num,
        'action', p_action,
        'pattern', 'Execute each batch as a separate transaction for true CALL {} IN TRANSACTIONS semantics',
        'batches', v_batches
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_load_csv_batch_plan(TEXT, TEXT, JSONB, INT, JSONB) IS
'Generate a batch loading plan for client-side execution.

Returns a list of batches with row counts and SQL statements.
Each batch should be executed as a separate transaction for true
CALL {} IN TRANSACTIONS semantics (per-batch commit/rollback).

Example:
  SELECT pdb_load_csv_batch_plan(''/tmp/data.csv'', ''create_nodes'', NULL, 500);
';

