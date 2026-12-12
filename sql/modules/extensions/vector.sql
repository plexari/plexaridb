-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Vector Search (SQL-level, callable via Cypher CALL/YIELD)
-- ============================================================================

-- ============================================================================
-- Named Vector Indexes and Scoped Search
-- ============================================================================
-- A named vector index covers every node whose embedding has a pgvector
-- copy.  A scope (labels, matched against node_type, and property filters)
-- is applied at search time, by pdb_vector_search_scoped.  It cannot be an
-- index predicate: the index is built on pdb_node_embeddings, and a partial
-- index there cannot filter on node_type or properties, which live on
-- pdb_nodes.  Building an unscoped index under a scoped name would look
-- the same and answer differently (after the index scan, a selective scope
-- can leave fewer than k rows), so a scoped index is refused.


-- ============================================================================
-- Large Vector Sets: Partitioned Vector Storage
-- ============================================================================
-- Metadata for vector sets split over PostgreSQL declarative partitions,
-- each with its own HNSW/IVFFlat index; pdb_vector_scale_info() reports on
-- them.

-- Metadata table tracking partitioned vector tables.
CREATE TABLE IF NOT EXISTS pdb_vector_partitions (
    partition_set TEXT PRIMARY KEY,
    table_prefix TEXT NOT NULL,
    partition_strategy TEXT NOT NULL DEFAULT 'hash',
    partition_count INTEGER NOT NULL DEFAULT 16,
    dims INTEGER NOT NULL DEFAULT 1536,
    metric TEXT NOT NULL DEFAULT 'cosine',
    index_type TEXT NOT NULL DEFAULT 'hnsw',
    total_inserted BIGINT NOT NULL DEFAULT 0,
    created_at TIMESTAMP DEFAULT NOW()
);

-- Scale diagnostics: memory estimate, partition stats, index health.
CREATE OR REPLACE FUNCTION pdb_vector_scale_info()
RETURNS TABLE (
    partition_set TEXT,
    partition_count INTEGER,
    dims INTEGER,
    metric TEXT,
    index_type TEXT,
    total_inserted BIGINT,
    estimated_memory_mb DOUBLE PRECISION,
    partitions_with_index INTEGER,
    created_at TIMESTAMP
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT
        vp.partition_set,
        vp.partition_count,
        vp.dims,
        vp.metric,
        vp.index_type,
        vp.total_inserted,
        -- Memory estimate: vector bytes + HNSW graph overhead (~1.5x for m=16)
        ROUND(((vp.total_inserted::DOUBLE PRECISION * (vp.dims * 4 + 64)) * 1.5 / (1024.0 * 1024.0))::numeric, 2)::DOUBLE PRECISION
            AS estimated_memory_mb,
        (SELECT count(*)::INTEGER
         FROM pg_indexes pi
         WHERE pi.indexname LIKE 'idx_' || vp.table_prefix || '_p%')
            AS partitions_with_index,
        vp.created_at
    FROM pdb_vector_partitions vp
    ORDER BY vp.created_at;
END;
$$ LANGUAGE plpgsql;

-- ============================================================================
-- Vector DDL (Data Definition Language) Statements
-- Cypher-compatible vector DDL for schema and index management
-- ============================================================================
--
-- Provides Cypher-style DDL for vector operations:
--   CREATE VECTOR INDEX:  pdb_vector_ddl_create_index(spec TEXT, options JSONB)
--   DROP VECTOR INDEX:    pdb_vector_ddl_drop_index(index_name TEXT, if_exists BOOLEAN)
--   SHOW VECTOR INDEXES:  pdb_vector_ddl_show_indexes(filter TEXT)
--   ALTER VECTOR INDEX:   pdb_vector_ddl_alter_index(index_name TEXT, options JSONB)
--   CREATE VECTOR SCHEMA: pdb_vector_ddl_create_schema(label TEXT, property TEXT, dims INT, options JSONB)
--   SHOW VECTOR SCHEMAS:  pdb_vector_ddl_show_schemas(filter TEXT)
--   DROP VECTOR SCHEMA:   pdb_vector_ddl_drop_schema(label TEXT, property TEXT)
--   VECTOR DDL PARSE:     pdb_vector_ddl_parse(statement TEXT) — parse Cypher-style DDL
--   VECTOR DDL EXECUTE:   pdb_vector_ddl_execute(statement TEXT) — parse and execute DDL
--
-- Usage examples:
--   -- Cypher-style string DDL:
--   SELECT pdb_vector_ddl_execute('CREATE VECTOR INDEX movie_embed FOR (n:Movie) ON (n.embedding) OPTIONS {dims: 384, metric: cosine, type: hnsw}');
--   SELECT pdb_vector_ddl_execute('DROP VECTOR INDEX movie_embed');
--   SELECT pdb_vector_ddl_execute('CREATE VECTOR INDEX IF NOT EXISTS article_embed FOR (n:Article) ON (n.embedding) OPTIONS {dims: 768}');
--
--   -- Function-based DDL:
--   SELECT pdb_vector_ddl_create_index('movie_embed FOR (n:Movie) ON (n.embedding)', '{"dims": 384}');
--   SELECT * FROM pdb_vector_ddl_show_indexes();

-- ============================================================================

-- Vector schema registry: tracks which labels have vector properties
CREATE TABLE IF NOT EXISTS pdb_vector_schemas (
    label TEXT NOT NULL,
    property TEXT NOT NULL,
    dimensions INTEGER NOT NULL,
    metric TEXT NOT NULL DEFAULT 'cosine',
    description TEXT,
    created_at TIMESTAMP DEFAULT NOW(),
    PRIMARY KEY (label, property)
);

-- ============================================================================
-- pdb_vector_ddl_parse: Parse a Cypher-style DDL statement into structured JSONB
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_vector_ddl_parse(
    p_statement TEXT
) RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    stmt TEXT;
    result JSONB;
    idx_name TEXT;
    label TEXT;
    property TEXT;
    opts_str TEXT;
    opts JSONB;
    if_not_exists BOOLEAN := FALSE;
    if_exists BOOLEAN := FALSE;
    k TEXT;
    v TEXT;
BEGIN
    stmt := trim(p_statement);

    -- CREATE VECTOR INDEX [IF NOT EXISTS] <name> FOR (n:<Label>) ON (n.<prop>) [OPTIONS {...}]
    IF stmt ~* '^CREATE\s+VECTOR\s+INDEX' THEN
        -- Check IF NOT EXISTS
        IF stmt ~* 'IF\s+NOT\s+EXISTS' THEN
            if_not_exists := TRUE;
            stmt := regexp_replace(stmt, 'IF\s+NOT\s+EXISTS\s*', '', 'i');
        END IF;

        -- Extract index name
        idx_name := (regexp_match(stmt, 'CREATE\s+VECTOR\s+INDEX\s+(\w+)', 'i'))[1];
        IF idx_name IS NULL THEN
            RAISE EXCEPTION 'Invalid CREATE VECTOR INDEX: missing index name. Expected: CREATE VECTOR INDEX <name> FOR (n:<Label>) ON (n.<property>)';
        END IF;

        -- Extract label from FOR (n:Label) or FOR (:Label)
        label := (regexp_match(stmt, 'FOR\s*\(\s*\w*:(\w+)\s*\)', 'i'))[1];
        IF label IS NULL THEN
            RAISE EXCEPTION 'Invalid CREATE VECTOR INDEX: missing label. Expected: FOR (n:<Label>)';
        END IF;

        -- Extract property from ON (n.property) or ON (.property)
        property := (regexp_match(stmt, 'ON\s*\(\s*\w*\.(\w+)\s*\)', 'i'))[1];
        IF property IS NULL THEN
            RAISE EXCEPTION 'Invalid CREATE VECTOR INDEX: missing property. Expected: ON (n.<property>)';
        END IF;

        -- Extract OPTIONS {...} or OPTIONS({...})
        opts_str := (regexp_match(stmt, 'OPTIONS\s*\{([^}]*)\}', 'i'))[1];
        opts := '{}'::jsonb;
        IF opts_str IS NOT NULL THEN
            -- Parse key: value pairs (supports key: value and "key": "value")
            -- Convert to JSON-compatible format
            opts_str := regexp_replace(opts_str, '(\w+)\s*:', '"\1":', 'g');
            -- Wrap unquoted values
            opts_str := regexp_replace(opts_str, ':\s*(\w+)', ': "\1"', 'g');
            -- Fix numeric values that got quoted
            opts_str := regexp_replace(opts_str, ':\s*"(\d+)"', ': \1', 'g');
            BEGIN
                opts := ('{' || opts_str || '}')::jsonb;
            EXCEPTION
                WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
                WHEN OTHERS THEN
                RAISE EXCEPTION 'Invalid OPTIONS syntax. Use: OPTIONS {dims: 384, metric: cosine, type: hnsw}';
            END;
        END IF;

        result := jsonb_build_object(
            'action', 'CREATE_VECTOR_INDEX',
            'index_name', idx_name,
            'label', label,
            'property', property,
            'if_not_exists', if_not_exists,
            'options', opts
        );

    -- DROP VECTOR INDEX [IF EXISTS] <name>
    ELSIF stmt ~* '^DROP\s+VECTOR\s+INDEX' THEN
        IF stmt ~* 'IF\s+EXISTS' THEN
            if_exists := TRUE;
            stmt := regexp_replace(stmt, 'IF\s+EXISTS\s*', '', 'i');
        END IF;

        idx_name := (regexp_match(stmt, 'DROP\s+VECTOR\s+INDEX\s+(\w+)', 'i'))[1];
        IF idx_name IS NULL THEN
            RAISE EXCEPTION 'Invalid DROP VECTOR INDEX: missing index name';
        END IF;

        result := jsonb_build_object(
            'action', 'DROP_VECTOR_INDEX',
            'index_name', idx_name,
            'if_exists', if_exists
        );

    -- SHOW VECTOR INDEX[ES] [<filter>]
    ELSIF stmt ~* '^SHOW\s+VECTOR\s+INDEX' THEN
        idx_name := (regexp_match(stmt, 'SHOW\s+VECTOR\s+INDEX(?:ES)?\s+(\w+)', 'i'))[1];
        result := jsonb_build_object(
            'action', 'SHOW_VECTOR_INDEXES',
            'filter', COALESCE(idx_name, '*')
        );

    -- ALTER VECTOR INDEX <name> SET OPTIONS {...}
    ELSIF stmt ~* '^ALTER\s+VECTOR\s+INDEX' THEN
        idx_name := (regexp_match(stmt, 'ALTER\s+VECTOR\s+INDEX\s+(\w+)', 'i'))[1];
        IF idx_name IS NULL THEN
            RAISE EXCEPTION 'Invalid ALTER VECTOR INDEX: missing index name';
        END IF;

        opts_str := (regexp_match(stmt, 'SET\s+OPTIONS?\s*\{([^}]*)\}', 'i'))[1];
        opts := '{}'::jsonb;
        IF opts_str IS NOT NULL THEN
            opts_str := regexp_replace(opts_str, '(\w+)\s*:', '"\1":', 'g');
            opts_str := regexp_replace(opts_str, ':\s*(\w+)', ': "\1"', 'g');
            opts_str := regexp_replace(opts_str, ':\s*"(\d+)"', ': \1', 'g');
            BEGIN
                opts := ('{' || opts_str || '}')::jsonb;
            EXCEPTION
                WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
                WHEN OTHERS THEN
                RAISE EXCEPTION 'Invalid SET OPTIONS syntax';
            END;
        END IF;

        result := jsonb_build_object(
            'action', 'ALTER_VECTOR_INDEX',
            'index_name', idx_name,
            'options', opts
        );

    ELSE
        RAISE EXCEPTION 'Unknown DDL statement. Supported: CREATE VECTOR INDEX, DROP VECTOR INDEX, SHOW VECTOR INDEXES, ALTER VECTOR INDEX';
    END IF;

    RETURN result;
END;
$$ LANGUAGE plpgsql STABLE;

-- ============================================================================
-- pdb_vector_ddl_create_index: Create a vector index with Cypher-style spec
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_vector_ddl_create_index(
    p_spec TEXT,
    p_options JSONB DEFAULT '{}'::jsonb
) RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    parsed JSONB;
    idx_name TEXT;
    label TEXT;
    property TEXT;
    dims INTEGER;
    metric TEXT;
    idx_type TEXT;
    if_not_exists BOOLEAN;
    merged_opts JSONB;
    result TEXT;
BEGIN
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY['dims', 'dimensions', 'metric', 'type', 'index_type']);
    -- Parse the spec as a CREATE VECTOR INDEX statement
    parsed := pdb_vector_ddl_parse('CREATE VECTOR INDEX ' || p_spec);

    idx_name := parsed->>'index_name';
    label := parsed->>'label';
    property := parsed->>'property';
    if_not_exists := COALESCE((parsed->>'if_not_exists')::boolean, FALSE);

    -- Merge parsed options with explicit options (explicit wins)
    merged_opts := COALESCE(parsed->'options', '{}'::jsonb) || COALESCE(p_options, '{}'::jsonb);
    -- The statement's own OPTIONS take the same keys as p_options.
    PERFORM pdb_json_require_keys(merged_opts, 'the index options', ARRAY['dims', 'dimensions', 'metric', 'type', 'index_type']);

    dims := COALESCE((merged_opts->>'dims')::integer, (merged_opts->>'dimensions')::integer, 1536);
    metric := COALESCE(merged_opts->>'metric', 'cosine');
    idx_type := COALESCE(merged_opts->>'type', merged_opts->>'index_type', 'hnsw');

    -- Handle IF NOT EXISTS
    IF if_not_exists AND EXISTS(SELECT 1 FROM pdb_vector_indexes WHERE index_name = idx_name) THEN
        RETURN format('Vector index "%s" already exists (IF NOT EXISTS)', idx_name);
    END IF;

    -- Register the vector schema
    INSERT INTO pdb_vector_schemas (label, property, dimensions, metric, description)
    VALUES (label, property, dims, metric, format('Auto-created by DDL for index %s', idx_name))
    ON CONFLICT (label, property) DO UPDATE
        SET dimensions = EXCLUDED.dimensions,
            metric = EXCLUDED.metric;

    -- Delegate to existing pdb_create_vector_index
    result := pdb_create_vector_index(
        idx_name,
        ARRAY[label],
        NULL,
        dims,
        metric,
        idx_type
    );

    RETURN result;
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ============================================================================
-- pdb_vector_ddl_drop_index: Drop a vector index with optional IF EXISTS
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_vector_ddl_drop_index(
    p_index_name TEXT,
    p_if_exists BOOLEAN DEFAULT FALSE
) RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    idx_info RECORD;
BEGIN
    -- Check if index exists
    SELECT * INTO idx_info FROM pdb_vector_indexes WHERE index_name = p_index_name;

    IF NOT FOUND THEN
        IF p_if_exists THEN
            RETURN format('Vector index "%s" does not exist (IF EXISTS)', p_index_name);
        ELSE
            RAISE EXCEPTION 'Vector index "%" does not exist', p_index_name;
        END IF;
    END IF;

    -- Delegate to existing drop function
    RETURN pdb_drop_vector_index(p_index_name);
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ============================================================================
-- pdb_vector_ddl_show_indexes: Show vector indexes with optional filter
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_vector_ddl_show_indexes(
    p_filter TEXT DEFAULT '*'
) RETURNS TABLE (
    index_name TEXT,
    labels TEXT[],
    dimensions INTEGER,
    metric TEXT,
    index_type TEXT,
    pg_index_name TEXT,
    has_pg_index BOOLEAN,
    created_at TIMESTAMP
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT
        vi.index_name,
        vi.labels,
        vi.dims,
        vi.metric,
        vi.index_type,
        vi.pg_index_name,
        EXISTS(SELECT 1 FROM pg_indexes pi WHERE pi.indexname = vi.pg_index_name) AS has_pg_index,
        vi.created_at
    FROM pdb_vector_indexes vi
    WHERE p_filter = '*'
       OR vi.index_name ILIKE '%' || p_filter || '%'
       OR EXISTS (SELECT 1 FROM unnest(vi.labels) l WHERE l ILIKE '%' || p_filter || '%')
    ORDER BY vi.created_at DESC;
END;
$$ LANGUAGE plpgsql STABLE;

-- ============================================================================
-- pdb_vector_ddl_alter_index: Alter a vector index (rebuild with new options)
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_vector_ddl_alter_index(
    p_index_name TEXT,
    p_options JSONB DEFAULT '{}'::jsonb
) RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    idx_info RECORD;
    new_metric TEXT;
    new_type TEXT;
    new_dims INTEGER;
    result TEXT;
BEGIN
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY['dims', 'dimensions', 'metric', 'type', 'index_type']);
    SELECT * INTO idx_info FROM pdb_vector_indexes WHERE index_name = p_index_name;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Vector index "%" does not exist', p_index_name;
    END IF;

    new_metric := COALESCE(p_options->>'metric', idx_info.metric);
    new_type := COALESCE(p_options->>'type', p_options->>'index_type', idx_info.index_type);
    new_dims := COALESCE((p_options->>'dims')::integer, (p_options->>'dimensions')::integer, idx_info.dims);

    -- Drop old index
    PERFORM pdb_drop_vector_index(p_index_name);

    -- Recreate with new options
    result := pdb_create_vector_index(
        p_index_name,
        idx_info.labels,
        idx_info.property_filters,
        new_dims,
        new_metric,
        new_type
    );

    RETURN format('Altered vector index "%s": metric=%s, type=%s, dims=%s', p_index_name, new_metric, new_type, new_dims);
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ============================================================================
-- pdb_vector_ddl_create_schema: Define vector property schema for a label
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_vector_ddl_create_schema(
    p_label TEXT,
    p_property TEXT DEFAULT 'embedding',
    p_dimensions INTEGER DEFAULT 1536,
    p_options JSONB DEFAULT '{}'::jsonb
) RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    metric TEXT;
    description TEXT;
BEGIN
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY['metric', 'description']);
    IF p_label IS NULL OR p_label = '' THEN
        RAISE EXCEPTION 'Label must not be empty';
    END IF;
    IF p_property IS NULL OR p_property = '' THEN
        RAISE EXCEPTION 'Property must not be empty';
    END IF;
    IF p_dimensions < 1 OR p_dimensions > 65536 THEN
        RAISE EXCEPTION 'Dimensions must be between 1 and 65536, got %', p_dimensions;
    END IF;

    metric := COALESCE(p_options->>'metric', 'cosine');
    description := p_options->>'description';

    INSERT INTO pdb_vector_schemas (label, property, dimensions, metric, description)
    VALUES (p_label, p_property, p_dimensions, metric, description)
    ON CONFLICT (label, property) DO UPDATE
        SET dimensions = EXCLUDED.dimensions,
            metric = EXCLUDED.metric,
            description = COALESCE(EXCLUDED.description, pdb_vector_schemas.description);

    RETURN format('Vector schema defined: (%s).%s [%sD, %s]', p_label, p_property, p_dimensions, metric);
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ============================================================================
-- pdb_vector_ddl_show_schemas: Show registered vector property schemas
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_vector_ddl_show_schemas(
    p_filter TEXT DEFAULT '*'
) RETURNS TABLE (
    label TEXT,
    property TEXT,
    dimensions INTEGER,
    metric TEXT,
    description TEXT,
    has_index BOOLEAN,
    index_name TEXT,
    created_at TIMESTAMP
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT
        vs.label,
        vs.property,
        vs.dimensions,
        vs.metric,
        vs.description,
        EXISTS(SELECT 1 FROM pdb_vector_indexes vi WHERE vs.label = ANY(vi.labels)) AS has_index,
        (SELECT vi.index_name FROM pdb_vector_indexes vi WHERE vs.label = ANY(vi.labels) LIMIT 1) AS index_name,
        vs.created_at
    FROM pdb_vector_schemas vs
    WHERE p_filter = '*'
       OR vs.label ILIKE '%' || p_filter || '%'
       OR vs.property ILIKE '%' || p_filter || '%'
    ORDER BY vs.label, vs.property;
END;
$$ LANGUAGE plpgsql STABLE;

-- ============================================================================
-- pdb_vector_ddl_drop_schema: Remove a vector property schema definition
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_vector_ddl_drop_schema(
    p_label TEXT,
    p_property TEXT DEFAULT 'embedding'
) RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    DELETE FROM pdb_vector_schemas WHERE label = p_label AND property = p_property;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'No vector schema found for (%s).%s', p_label, p_property;
    END IF;

    RETURN format('Vector schema dropped: (%s).%s', p_label, p_property);
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ============================================================================
-- pdb_vector_ddl_execute: Parse and execute a Cypher-style DDL statement
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_vector_ddl_execute(
    p_statement TEXT
) RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    parsed JSONB;
    action TEXT;
    idx_name TEXT;
    label TEXT;
    property TEXT;
    dims INTEGER;
    metric TEXT;
    idx_type TEXT;
    if_not_exists BOOLEAN;
    if_exists BOOLEAN;
    opts JSONB;
    result TEXT;
    rec RECORD;
    output_lines TEXT[] := '{}';
BEGIN
    parsed := pdb_vector_ddl_parse(p_statement);
    action := parsed->>'action';
    opts := COALESCE(parsed->'options', '{}'::jsonb);

    CASE action
    WHEN 'CREATE_VECTOR_INDEX' THEN
        idx_name := parsed->>'index_name';
        label := parsed->>'label';
        property := parsed->>'property';
        if_not_exists := COALESCE((parsed->>'if_not_exists')::boolean, FALSE);
        PERFORM pdb_json_require_keys(opts, 'OPTIONS', ARRAY['dims', 'dimensions', 'metric', 'type', 'index_type']);
        dims := COALESCE((opts->>'dims')::integer, (opts->>'dimensions')::integer, 1536);
        metric := COALESCE(opts->>'metric', 'cosine');
        idx_type := COALESCE(opts->>'type', opts->>'index_type', 'hnsw');

        -- Handle IF NOT EXISTS
        IF if_not_exists AND EXISTS(SELECT 1 FROM pdb_vector_indexes WHERE index_name = idx_name) THEN
            RETURN format('Vector index "%s" already exists (IF NOT EXISTS)', idx_name);
        END IF;

        -- Register schema
        INSERT INTO pdb_vector_schemas (label, property, dimensions, metric, description)
        VALUES (label, property, dims, metric, format('Auto-created by DDL for index %s', idx_name))
        ON CONFLICT (label, property) DO UPDATE
            SET dimensions = EXCLUDED.dimensions,
                metric = EXCLUDED.metric;

        -- Create index
        result := pdb_create_vector_index(idx_name, ARRAY[label], NULL, dims, metric, idx_type);
        RETURN result;

    WHEN 'DROP_VECTOR_INDEX' THEN
        idx_name := parsed->>'index_name';
        if_exists := COALESCE((parsed->>'if_exists')::boolean, FALSE);
        RETURN pdb_vector_ddl_drop_index(idx_name, if_exists);

    WHEN 'SHOW_VECTOR_INDEXES' THEN
        FOR rec IN SELECT * FROM pdb_vector_ddl_show_indexes(COALESCE(parsed->>'filter', '*')) LOOP
            output_lines := array_append(output_lines,
                format('%s [%s] %sD %s (%s) pg=%s',
                    rec.index_name,
                    array_to_string(rec.labels, ','),
                    rec.dimensions,
                    rec.metric,
                    rec.index_type,
                    CASE WHEN rec.has_pg_index THEN 'active' ELSE 'missing' END
                )
            );
        END LOOP;
        IF array_length(output_lines, 1) IS NULL THEN
            RETURN 'No vector indexes found';
        END IF;
        RETURN array_to_string(output_lines, E'\n');

    WHEN 'ALTER_VECTOR_INDEX' THEN
        idx_name := parsed->>'index_name';
        RETURN pdb_vector_ddl_alter_index(idx_name, opts);

    ELSE
        RAISE EXCEPTION 'Unsupported DDL action: %', action;
    END CASE;
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ============================================================================
-- Vector Dimension Validation
--
-- Problem: PlexariDB stores embeddings as REAL[] with no enforced dimension
-- constraint. If a vector index expects 1536 dimensions but embeddings of 768
-- dimensions are inserted, the mismatch silently produces wrong k-nearest
-- neighbor (KNN) results.
--
-- Solution: Add dimension validation at insert/update time via:
--   1. Extend pdb_vector_indexes with enforce_check column
--   2. pdb_vector_dimension_check() — trigger function enforcing dimensions
--   3. pdb_vector_validate_all() — audit existing data for mismatches
--   4. pdb_vector_index_register/unregister — manage index registry
-- ============================================================================

-- Add enforce_check column to existing pdb_vector_indexes if not present.
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_name = 'pdb_vector_indexes' AND column_name = 'enforce_check'
    ) THEN
        ALTER TABLE pdb_vector_indexes ADD COLUMN enforce_check BOOLEAN DEFAULT true;
    END IF;
END $$;

-- Register a vector index with expected dimensions for validation.
CREATE OR REPLACE FUNCTION pdb_vector_index_register(
    p_index_name TEXT,
    p_dimensions INT,
    p_options JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_metric TEXT;
    v_enforce BOOLEAN;
    v_index_type TEXT;
BEGIN
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY['metric', 'enforce_check', 'index_type']);
    IF p_dimensions <= 0 THEN
        RAISE EXCEPTION 'Dimensions must be positive, got: %', p_dimensions;
    END IF;

    v_metric := COALESCE(p_options->>'metric', 'cosine');
    v_enforce := COALESCE((p_options->>'enforce_check')::boolean, true);
    v_index_type := COALESCE(p_options->>'index_type', 'hnsw');

    INSERT INTO pdb_vector_indexes (index_name, dims, metric, index_type, pg_index_name, enforce_check)
    VALUES (p_index_name, p_dimensions, v_metric, v_index_type, p_index_name, v_enforce)
    ON CONFLICT (index_name) DO UPDATE SET
        dims = EXCLUDED.dims,
        metric = EXCLUDED.metric,
        enforce_check = EXCLUDED.enforce_check;

    RETURN jsonb_build_object(
        'status', 'registered',
        'index_name', p_index_name,
        'dimensions', p_dimensions,
        'metric', v_metric,
        'enforce_check', v_enforce
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_vector_index_register(TEXT, INT, JSONB) IS
'Register a vector index with expected dimensions for dimension validation.

Example:
  SELECT pdb_vector_index_register(''my_index'', 1536);
  SELECT pdb_vector_index_register(''small_index'', 768,
    ''{\"metric\": \"euclidean\", \"enforce_check\": true}'');
';

-- Trigger function: validate embedding dimensions on insert/update.
CREATE OR REPLACE FUNCTION pdb_vector_dimension_check()
RETURNS TRIGGER 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_actual_dims INT;
    v_rec RECORD;
BEGIN
    -- Check each registered index that enforces dimension checks
    FOR v_rec IN
        SELECT index_name, dims
        FROM pdb_vector_indexes
        WHERE enforce_check = true
    LOOP
        IF NEW.embedding IS NOT NULL THEN
            v_actual_dims := array_length(NEW.embedding, 1);
            IF v_actual_dims IS NOT NULL AND v_actual_dims != v_rec.dims THEN
                RAISE EXCEPTION 'Vector dimension mismatch for index "%": expected % dimensions, got %',
                    v_rec.index_name, v_rec.dims, v_actual_dims;
            END IF;
        END IF;
    END LOOP;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_vector_dimension_check() IS
'Trigger function that validates embedding dimensions against registered vector indexes.
Raises an exception if the embedding dimension does not match the expected dimension.';

-- Install the dimension-check trigger on pdb_node_embeddings.
CREATE OR REPLACE FUNCTION pdb_vector_enforce_dimensions(
    p_enable BOOLEAN DEFAULT true
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_enable THEN
        DROP TRIGGER IF EXISTS trg_vector_dimension_check ON pdb_node_embeddings;
        CREATE TRIGGER trg_vector_dimension_check
            BEFORE INSERT OR UPDATE OF embedding ON pdb_node_embeddings
            FOR EACH ROW
            WHEN (NEW.embedding IS NOT NULL)
            EXECUTE FUNCTION pdb_vector_dimension_check();

        RETURN jsonb_build_object(
            'status', 'enabled',
            'trigger', 'trg_vector_dimension_check',
            'table', 'pdb_node_embeddings',
            'event', 'BEFORE INSERT OR UPDATE OF embedding'
        );
    ELSE
        DROP TRIGGER IF EXISTS trg_vector_dimension_check ON pdb_node_embeddings;
        RETURN jsonb_build_object('status', 'disabled', 'trigger', 'trg_vector_dimension_check');
    END IF;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_vector_enforce_dimensions(BOOLEAN) IS
'Enable or disable the dimension-check trigger on pdb_node_embeddings.

Example:
  SELECT pdb_vector_enforce_dimensions(true);
  SELECT pdb_vector_enforce_dimensions(false);
';

-- Validate existing embeddings against registered dimensions.
CREATE OR REPLACE FUNCTION pdb_vector_validate_all(
    p_options JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_rec RECORD;
    v_mismatches JSONB := '[]'::jsonb;
    v_total_checked INT := 0;
    v_total_mismatched INT := 0;
    v_mismatch_count INT;
    v_sample JSONB;
    v_limit INT;
BEGIN
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY['sample_limit']);
    v_limit := COALESCE((p_options->>'sample_limit')::int, 5);

    FOR v_rec IN
        SELECT index_name, dims
        FROM pdb_vector_indexes
        WHERE enforce_check = true
    LOOP
        -- Count mismatches
        SELECT count(*) INTO v_mismatch_count
        FROM pdb_nodes n
        JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
        WHERE array_length(ne.embedding, 1) != v_rec.dims;

        v_total_checked := v_total_checked + (
            SELECT count(*)
            FROM pdb_nodes n
            JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
        );

        IF v_mismatch_count > 0 THEN
            v_total_mismatched := v_total_mismatched + v_mismatch_count;

            SELECT COALESCE(jsonb_agg(jsonb_build_object(
                'node_id', node_id,
                'actual_dims', array_length(embedding, 1)
            )), '[]'::jsonb) INTO v_sample
            FROM (
                SELECT n.node_id, ne.embedding
                FROM pdb_nodes n
                JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
                WHERE array_length(ne.embedding, 1) != v_rec.dims
                LIMIT v_limit
            ) sub;

            v_mismatches := v_mismatches || jsonb_build_array(jsonb_build_object(
                'index_name', v_rec.index_name,
                'expected_dims', v_rec.dims,
                'mismatched_count', v_mismatch_count,
                'sample_nodes', v_sample
            ));
        END IF;
    END LOOP;

    RETURN jsonb_build_object(
        'status', CASE WHEN v_total_mismatched = 0 THEN 'valid' ELSE 'mismatches_found' END,
        'total_checked', v_total_checked,
        'total_mismatched', v_total_mismatched,
        'mismatches', v_mismatches
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_vector_validate_all(JSONB) IS
'Audit all existing embeddings against registered vector index dimensions.

Returns a report of any dimension mismatches with sample node IDs.

Example:
  SELECT pdb_vector_validate_all();
  SELECT pdb_vector_validate_all(''{\"sample_limit\": 10}'');
';

-- Quick dimension check for a single embedding.
CREATE OR REPLACE FUNCTION pdb_vector_check_dims(
    p_embedding REAL[],
    p_expected_dims INT
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_actual INT;
BEGIN
    IF p_embedding IS NULL THEN
        RETURN jsonb_build_object('status', 'null', 'valid', true);
    END IF;

    v_actual := array_length(p_embedding, 1);

    IF v_actual = p_expected_dims THEN
        RETURN jsonb_build_object(
            'status', 'valid',
            'valid', true,
            'dimensions', v_actual
        );
    ELSE
        RETURN jsonb_build_object(
            'status', 'mismatch',
            'valid', false,
            'expected', p_expected_dims,
            'actual', v_actual
        );
    END IF;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_vector_check_dims(REAL[], INT) IS
'Check if an embedding has the expected number of dimensions.

Example:
  SELECT pdb_vector_check_dims(ARRAY[0.1, 0.2, 0.3]::real[], 3);
  SELECT pdb_vector_check_dims(ARRAY[0.1, 0.2]::real[], 3);
';
