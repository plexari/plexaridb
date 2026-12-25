-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Vector Search (SQL-level, callable via Cypher CALL/YIELD)
-- ============================================================================

-- Search for k nearest nodes by cosine similarity to a query vector.
-- Uses existing SIMD-accelerated pdb_cosine_similarity as fallback.
-- When pgvector column exists (via pdb_vector_setup), uses pgvector operators
-- which leverage HNSW/IVFFLAT indexes for O(log n) approximate nearest neighbor.
CREATE OR REPLACE FUNCTION pdb_vector_search(
    query_vector REAL[],
    k INTEGER DEFAULT 10,
    metric TEXT DEFAULT 'cosine'
) RETURNS TABLE (node_id BIGINT, similarity DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    has_pgvector_col BOOLEAN;
    previous JSONB;
    m TEXT;
BEGIN
    m := COALESCE(metric, 'cosine');

    -- Check if pgvector_embedding column exists on pdb_node_embeddings
    SELECT EXISTS(
        SELECT 1 FROM pg_attribute
        WHERE attrelid = 'pdb_node_embeddings'::regclass
          AND attname = 'pgvector_embedding'
          AND NOT attisdropped
    ) INTO has_pgvector_col;

    IF has_pgvector_col THEN
        -- pgvector path: use native distance operators (index-accelerated).
        -- The index scan may return the rows out of order (_pdb_ann_reach),
        -- so they are sorted again; adding 0 keeps the planner from taking
        -- the scan's order for that sort.
        previous := _pdb_ann_reach(k);
        IF m = 'cosine' THEN
            RETURN QUERY EXECUTE format(
                'SELECT q.node_id, (1.0 - q.distance)::DOUBLE PRECISION
                 FROM (SELECT n.node_id, ne.pgvector_embedding OPERATOR(%1$I.<=>) $1::%1$I.vector AS distance
                       FROM pdb_nodes n
                       JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
                       WHERE ne.pgvector_embedding IS NOT NULL
                       ORDER BY ne.pgvector_embedding OPERATOR(%1$I.<=>) $1::%1$I.vector
                       LIMIT $2) q
                 ORDER BY q.distance + 0',
                pdb_pgvector_schema())
                USING query_vector, k;
        ELSIF m = 'euclidean' THEN
            RETURN QUERY EXECUTE format(
                'SELECT q.node_id, (1.0 / (1.0 + q.distance))::DOUBLE PRECISION
                 FROM (SELECT n.node_id, ne.pgvector_embedding OPERATOR(%1$I.<->) $1::%1$I.vector AS distance
                       FROM pdb_nodes n
                       JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
                       WHERE ne.pgvector_embedding IS NOT NULL
                       ORDER BY ne.pgvector_embedding OPERATOR(%1$I.<->) $1::%1$I.vector
                       LIMIT $2) q
                 ORDER BY q.distance + 0',
                pdb_pgvector_schema())
                USING query_vector, k;
        ELSIF m = 'inner_product' OR m = 'ip' THEN
            RETURN QUERY EXECUTE format(
                'SELECT q.node_id, (-q.distance)::DOUBLE PRECISION
                 FROM (SELECT n.node_id, ne.pgvector_embedding OPERATOR(%1$I.<#>) $1::%1$I.vector AS distance
                       FROM pdb_nodes n
                       JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
                       WHERE ne.pgvector_embedding IS NOT NULL
                       ORDER BY ne.pgvector_embedding OPERATOR(%1$I.<#>) $1::%1$I.vector
                       LIMIT $2) q
                 ORDER BY q.distance + 0',
                pdb_pgvector_schema())
                USING query_vector, k;
        ELSE
            RAISE EXCEPTION 'Unknown metric: %. Use cosine, euclidean, or inner_product.', m;
        END IF;
        PERFORM _pdb_ann_restore(previous);
    ELSE
        -- Brute-force fallback: SIMD-accelerated C functions
        IF m = 'cosine' THEN
            RETURN QUERY
            SELECT n.node_id, pdb_cosine_similarity(ne.embedding, query_vector)::DOUBLE PRECISION AS similarity
            FROM pdb_nodes n
            JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
            ORDER BY similarity DESC
            LIMIT k;
        ELSIF m = 'euclidean' THEN
            RETURN QUERY
            SELECT n.node_id, (1.0 / (1.0 + sqrt((SELECT sum((a - b)^2) FROM unnest(ne.embedding, query_vector) AS t(a, b)))))::DOUBLE PRECISION AS similarity
            FROM pdb_nodes n
            JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
            ORDER BY similarity DESC
            LIMIT k;
        ELSE
            RAISE EXCEPTION 'Unknown metric: %. Use cosine or euclidean.', m;
        END IF;
    END IF;
END;
$$ LANGUAGE plpgsql;

-- Compute similarity between two vectors with a specified metric.
CREATE OR REPLACE FUNCTION pdb_vector_similarity(
    v1 REAL[],
    v2 REAL[],
    metric TEXT DEFAULT 'cosine'
) RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF metric = 'cosine' OR metric IS NULL THEN
        RETURN pdb_cosine_similarity(v1, v2)::DOUBLE PRECISION;
    ELSIF metric = 'euclidean' THEN
        RETURN sqrt((SELECT sum((a - b)^2) FROM unnest(v1, v2) AS t(a, b)))::DOUBLE PRECISION;
    ELSE
        RAISE EXCEPTION 'Unknown metric: %. Use cosine or euclidean.', metric;
    END IF;
END;
$$ LANGUAGE plpgsql;

-- Vector search accepting JSONB array (for Cypher CALL/YIELD integration).
-- Converts JSONB array to REAL[] internally.
CREATE OR REPLACE FUNCTION pdb_vector_search_cypher(
    query_vector JSONB,
    k INTEGER DEFAULT 10,
    metric TEXT DEFAULT 'cosine'
) RETURNS TABLE (node_id BIGINT, similarity DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    real_vector REAL[];
BEGIN
    SELECT ARRAY(SELECT (elem::TEXT)::REAL FROM jsonb_array_elements(query_vector) AS elem)
    INTO real_vector;

    RETURN QUERY SELECT vs.node_id, vs.similarity
    FROM pdb_vector_search(real_vector, k, metric) vs;
END;
$$ LANGUAGE plpgsql;

-- Vector similarity accepting JSONB arrays (for Cypher CALL/YIELD integration).
CREATE OR REPLACE FUNCTION pdb_vector_similarity_cypher(
    v1 JSONB,
    v2 JSONB,
    metric TEXT DEFAULT 'cosine'
) RETURNS TABLE (similarity DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    real_v1 REAL[];
    real_v2 REAL[];
BEGIN
    SELECT ARRAY(SELECT (elem::TEXT)::REAL FROM jsonb_array_elements(v1) AS elem)
    INTO real_v1;
    SELECT ARRAY(SELECT (elem::TEXT)::REAL FROM jsonb_array_elements(v2) AS elem)
    INTO real_v2;

    RETURN QUERY SELECT pdb_vector_similarity(real_v1, real_v2, metric);
END;
$$ LANGUAGE plpgsql;

-- Check if pgvector extension is available (for runtime detection).
CREATE OR REPLACE FUNCTION pdb_has_pgvector()
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT EXISTS(SELECT 1 FROM pg_extension WHERE extname = 'vector');
$$ LANGUAGE sql;

-- The schema pgvector is installed in, NULL when it is not.  Every
-- statement this file composes names the type, its operators and its
-- operator classes through it: the functions carry SET search_path =
-- plexaridb, pg_catalog, pg_temp, and pgvector usually lives in public,
-- where an unqualified vector, <=> or vector_cosine_ops does not
-- resolve (an operator is looked up by name in the search path, never
-- through its operands' schema, hence OPERATOR(schema.<=>)).
CREATE OR REPLACE FUNCTION pdb_pgvector_schema()
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT n.nspname FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace
    WHERE e.extname = 'vector';
$$ LANGUAGE sql STABLE;

-- What pgvector itself says about one of its settings, such as
-- hnsw.ef_search or ivfflat.probes: the value in force in this session,
-- the value a session starts with, and the range pgvector accepts.  No
-- row comes back when the session cannot learn it: pgvector is not
-- installed in the database, it has no setting of that name, or its
-- library cannot be loaded here.
--
-- pgvector defines its settings when its library is loaded, and that
-- happens the first time a session touches the vector type.  Before
-- then PostgreSQL has never heard of the setting, so this function
-- reads a vector constant first.  That read runs as the caller, so it
-- is left out when the caller may not use the schema pgvector is in,
-- and it can fail for a reason that is the installation's: the library
-- file is missing, or the extension named vector has no such type.
-- Those two failures are not passed on, since the functions that call
-- this one report state and must still answer.  In each of these cases
-- the settings are read as they are, which finds them if an earlier
-- statement loaded the library.  Every default and limit the functions
-- below report or enforce comes from here: the numbers are pgvector's,
-- and they differ from one pgvector version to the next.
CREATE OR REPLACE FUNCTION pdb_pgvector_setting(p_name TEXT)
RETURNS TABLE (setting TEXT, boot_val TEXT, min_val TEXT, max_val TEXT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    vschema TEXT := pdb_pgvector_schema();
BEGIN
    IF vschema IS NULL THEN
        RETURN;
    END IF;
    IF has_schema_privilege(
           (SELECT e.extnamespace FROM pg_extension e WHERE e.extname = 'vector'),
           'USAGE') THEN
        BEGIN
            EXECUTE format('SELECT ''[0]''::%I.vector', vschema);
        EXCEPTION
            WHEN undefined_object OR undefined_file THEN
                NULL;
        END;
    END IF;
    RETURN QUERY
        SELECT s.setting, s.boot_val, s.min_val, s.max_val
        FROM pg_settings s
        WHERE s.name = p_name
          AND (s.name LIKE 'hnsw.%' OR s.name LIKE 'ivfflat.%');
END;
$$ LANGUAGE plpgsql;

-- Make this transaction's HNSW and IVFFlat index scans able to return
-- p_rows rows, and return the settings that were changed with the values
-- they had, for _pdb_ann_restore.
--
-- An index scan of pgvector's can stop by itself, whatever the LIMIT above
-- it asks for: an HNSW scan after hnsw.ef_search rows and an IVFFlat scan
-- after ivfflat.probes lists, unless iterative scans are on.  By default
-- they are off for both before pgvector 1.0, and still off for IVFFlat from
-- 1.0.  A search for 100 neighbours would get 40 and no sign that there are
-- more.  So:
--   - hnsw.ef_search, the length of the candidate list, is as long as the
--     answer, up to the longest pgvector accepts;
--   - a scan that runs out goes on for more, for a small p_rows as well,
--     since deleted rows, a scope and row security take rows out of the
--     list.  It goes on in relaxed order, which may return a row nearer
--     than the one before it; strict order leaves such a row out.  Every
--     caller sorts the rows afterwards;
--   - an HNSW scan ends after hnsw.max_scan_tuples rows, or when it has
--     used hnsw.scan_mem_multiplier times work_mem.  The first is above
--     p_rows, and the second allows a kilobyte, more than the scan keeps,
--     for each of those rows, up to the largest multiplier pgvector
--     accepts.  Where work_mem is small and p_rows large, that can be too
--     little, and the scan ends early.
-- A larger number that the caller chose is kept.  A setting the installed
-- pgvector does not have is left out: before 0.8 there are no iterative
-- scans, and a scan that runs out ends there.
--
-- Every search calls this, so it reads the settings one by one and not
-- through pg_settings, which costs more than a search through an index.
CREATE OR REPLACE FUNCTION _pdb_ann_reach(p_rows INTEGER)
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    -- LIMIT NULL is no limit.
    rows_wanted  BIGINT := COALESCE(p_rows, 2147483647);
    vschema      TEXT := pdb_pgvector_schema();
    names        TEXT[] := ARRAY['hnsw.ef_search', 'hnsw.max_scan_tuples', 'hnsw.scan_mem_multiplier'];
    wanted       NUMERIC[];
    had          TEXT;
    item         TEXT;
    previous     JSONB := '{}'::jsonb;
BEGIN
    IF rows_wanted < 1 OR vschema IS NULL OR NOT has_schema_privilege(vschema, 'USAGE') THEN
        RETURN previous;
    END IF;
    -- pgvector defines its settings when its library is loaded, which a
    -- read of the vector type does.
    EXECUTE format('SELECT ''[0]''::%I.vector', vschema);

    wanted := ARRAY[
        rows_wanted,
        rows_wanted * 2,
        ceil(GREATEST(rows_wanted * 2, current_setting('hnsw.max_scan_tuples', true)::BIGINT) * 1024.0
             / pg_size_bytes(current_setting('work_mem')))];
    FOR i IN 1 .. array_length(names, 1) LOOP
        had := current_setting(names[i], true);
        IF had::NUMERIC < wanted[i] THEN
            previous := previous || jsonb_build_object(names[i], had);
            BEGIN
                PERFORM set_config(names[i], wanted[i]::TEXT, true);
            EXCEPTION WHEN invalid_parameter_value THEN
                -- More than pgvector accepts: take the most it does.
                PERFORM set_config(names[i], s.max_val, true)
                   FROM pg_settings s WHERE s.name = names[i];
            END;
        END IF;
    END LOOP;

    FOREACH item IN ARRAY ARRAY['hnsw.iterative_scan', 'ivfflat.iterative_scan'] LOOP
        had := current_setting(item, true);
        IF had <> 'relaxed_order' THEN
            previous := previous || jsonb_build_object(item, had);
            PERFORM set_config(item, 'relaxed_order', true);
        END IF;
    END LOOP;
    RETURN previous;
END;
$$ LANGUAGE plpgsql;

-- Give the settings _pdb_ann_reach changed the values they had.  A search
-- that fails in between needs no call: PostgreSQL takes the settings back
-- with the transaction or the savepoint.
CREATE OR REPLACE FUNCTION _pdb_ann_restore(p_previous JSONB)
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    item RECORD;
BEGIN
    FOR item IN SELECT key, value FROM jsonb_each_text(p_previous) LOOP
        PERFORM set_config(item.key, item.value, true);
    END LOOP;
END;
$$ LANGUAGE plpgsql;

-- ============================================================================
-- pgvector Integration: Approximate Nearest Neighbor (ANN) Indexing
-- ============================================================================
-- These functions add optional pgvector acceleration to pdb_vector_search().
-- pgvector is detected at runtime; without it, brute-force SIMD search is used.

-- Sync trigger on pdb_node_embeddings: copies embedding (REAL[]) →
-- pgvector_embedding (vector) on INSERT or UPDATE. Catches dimension
-- mismatches silently.  The assignment goes through the catalog's
-- assignment cast (real[] to vector), so the type is never named and
-- pgvector's schema need not be on the search path.
CREATE OR REPLACE FUNCTION pdb_vector_sync_trigger()
RETURNS trigger
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        BEGIN
            NEW.pgvector_embedding := NEW.embedding;
        EXCEPTION
            WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
            WHEN OTHERS THEN
            NEW.pgvector_embedding := NULL;
        END;
    ELSIF TG_OP = 'UPDATE' THEN
        IF NEW.embedding IS DISTINCT FROM OLD.embedding THEN
            BEGIN
                NEW.pgvector_embedding := NEW.embedding;
            EXCEPTION
                WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
                WHEN OTHERS THEN
                NEW.pgvector_embedding := NULL;
            END;
        END IF;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- Set up pgvector column and sync trigger on pdb_node_embeddings.
-- Adds pgvector_embedding vector(dims) column, syncs existing data,
-- and creates a BEFORE INSERT OR UPDATE trigger for ongoing sync.
-- Requires: CREATE EXTENSION vector (pgvector must be installed).
CREATE OR REPLACE FUNCTION pdb_vector_setup(
    dims INTEGER DEFAULT 1536
) RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    col_exists BOOLEAN;
    synced_count INTEGER;
BEGIN
    -- Require pgvector
    IF NOT pdb_has_pgvector() THEN
        RAISE EXCEPTION 'pgvector extension not installed. Run: CREATE EXTENSION vector;';
    END IF;

    -- Check if column already exists
    SELECT EXISTS(
        SELECT 1 FROM pg_attribute
        WHERE attrelid = 'pdb_node_embeddings'::regclass
          AND attname = 'pgvector_embedding'
          AND NOT attisdropped
    ) INTO col_exists;

    IF NOT col_exists THEN
        -- Add the pgvector column
        EXECUTE format('ALTER TABLE pdb_node_embeddings ADD COLUMN pgvector_embedding %I.vector(%s)', pdb_pgvector_schema(), dims);
    END IF;

    -- Sync existing REAL[] embeddings that match the dimension
    EXECUTE format(
        'UPDATE pdb_node_embeddings SET pgvector_embedding = embedding::%I.vector
         WHERE array_length(embedding, 1) = %s
           AND pgvector_embedding IS NULL',
        pdb_pgvector_schema(), dims
    );
    GET DIAGNOSTICS synced_count = ROW_COUNT;

    -- Create or replace the sync trigger (check existence to avoid NOTICE)
    IF EXISTS(SELECT 1 FROM pg_trigger WHERE tgname = 'trg_pdb_vector_sync'
              AND tgrelid = 'pdb_node_embeddings'::regclass) THEN
        DROP TRIGGER trg_pdb_vector_sync ON pdb_node_embeddings;
    END IF;
    CREATE TRIGGER trg_pdb_vector_sync
        BEFORE INSERT OR UPDATE ON pdb_node_embeddings
        FOR EACH ROW
        EXECUTE FUNCTION pdb_vector_sync_trigger();

    RETURN format('pgvector setup complete: column vector(%s), %s embeddings synced, trigger active',
                  dims, synced_count);
END;
$$ LANGUAGE plpgsql;

-- Create an HNSW or IVFFLAT index on the pgvector_embedding column.
-- Auto-calls pdb_vector_setup(dims) if the column doesn't exist.
-- metric: 'cosine' | 'euclidean' | 'l2' | 'inner_product' | 'ip'
-- index_type: 'hnsw' | 'ivfflat'
CREATE OR REPLACE FUNCTION pdb_vector_index_create(
    dims INTEGER DEFAULT 1536,
    metric TEXT DEFAULT 'cosine',
    index_type TEXT DEFAULT 'hnsw'
) RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    col_exists BOOLEAN;
    ops_class TEXT;
    row_count BIGINT;
    lists_count INTEGER;
    idx_sql TEXT;
BEGIN
    -- Require pgvector
    IF NOT pdb_has_pgvector() THEN
        RAISE EXCEPTION 'pgvector extension not installed. Run: CREATE EXTENSION vector;';
    END IF;

    -- Auto-setup if needed
    SELECT EXISTS(
        SELECT 1 FROM pg_attribute
        WHERE attrelid = 'pdb_node_embeddings'::regclass
          AND attname = 'pgvector_embedding'
          AND NOT attisdropped
    ) INTO col_exists;

    IF NOT col_exists THEN
        PERFORM pdb_vector_setup(dims);
    END IF;

    -- Map metric to ops class
    CASE metric
        WHEN 'cosine' THEN ops_class := 'vector_cosine_ops';
        WHEN 'euclidean', 'l2' THEN ops_class := 'vector_l2_ops';
        WHEN 'inner_product', 'ip' THEN ops_class := 'vector_ip_ops';
        ELSE RAISE EXCEPTION 'Unknown metric: %. Use cosine, euclidean/l2, or inner_product/ip.', metric;
    END CASE;

    -- Drop existing index (check first to avoid NOTICE)
    IF EXISTS(SELECT 1 FROM pg_indexes WHERE indexname = 'idx_pdb_nodes_pgvector') THEN
        DROP INDEX idx_pdb_nodes_pgvector;
    END IF;

    -- Create index
    IF index_type = 'hnsw' THEN
        idx_sql := format(
            'CREATE INDEX idx_pdb_nodes_pgvector ON pdb_node_embeddings USING hnsw (pgvector_embedding %I.%I) WITH (m = 16, ef_construction = 200)',
            pdb_pgvector_schema(), ops_class
        );
    ELSIF index_type = 'ivfflat' THEN
        -- Scale lists with data size: sqrt(n) capped at reasonable range
        SELECT count(*) INTO row_count FROM pdb_node_embeddings WHERE pgvector_embedding IS NOT NULL;
        lists_count := GREATEST(1, LEAST(SQRT(row_count)::INTEGER, 1000));
        idx_sql := format(
            'CREATE INDEX idx_pdb_nodes_pgvector ON pdb_node_embeddings USING ivfflat (pgvector_embedding %I.%I) WITH (lists = %s)',
            pdb_pgvector_schema(), ops_class, lists_count
        );
    ELSE
        RAISE EXCEPTION 'Unknown index_type: %. Use hnsw or ivfflat.', index_type;
    END IF;

    EXECUTE idx_sql;

    RETURN format('%s index created with %s on pgvector_embedding', upper(index_type), ops_class);
END;
$$ LANGUAGE plpgsql;

-- Drop the pgvector index if it exists.
CREATE OR REPLACE FUNCTION pdb_vector_index_drop()
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF EXISTS(SELECT 1 FROM pg_indexes WHERE indexname = 'idx_pdb_nodes_pgvector') THEN
        DROP INDEX idx_pdb_nodes_pgvector;
        RETURN 'Index idx_pdb_nodes_pgvector dropped';
    ELSE
        RETURN 'No index idx_pdb_nodes_pgvector found';
    END IF;
END;
$$ LANGUAGE plpgsql;

-- Return metadata about the pgvector index and setup status.
CREATE OR REPLACE FUNCTION pdb_vector_index_info()
RETURNS TABLE (
    index_exists BOOLEAN,
    index_type TEXT,
    ops_class TEXT,
    pgvector_installed BOOLEAN,
    pgvector_column_exists BOOLEAN,
    indexed_rows BIGINT
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    _index_exists BOOLEAN := FALSE;
    _index_type TEXT := NULL;
    _ops_class TEXT := NULL;
    _pgvector_installed BOOLEAN;
    _pgvector_column_exists BOOLEAN;
    _indexed_rows BIGINT := 0;
BEGIN
    -- Check pgvector installed
    _pgvector_installed := pdb_has_pgvector();

    -- Check column exists
    SELECT EXISTS(
        SELECT 1 FROM pg_attribute
        WHERE attrelid = 'pdb_node_embeddings'::regclass
          AND attname = 'pgvector_embedding'
          AND NOT attisdropped
    ) INTO _pgvector_column_exists;

    -- Check index
    SELECT TRUE, am.amname, opc.opcname
    INTO _index_exists, _index_type, _ops_class
    FROM pg_index idx
    JOIN pg_class ic ON ic.oid = idx.indexrelid
    JOIN pg_am am ON am.oid = ic.relam
    JOIN pg_opclass opc ON opc.oid = idx.indclass[0]
    WHERE idx.indrelid = 'pdb_node_embeddings'::regclass
      AND ic.relname = 'idx_pdb_nodes_pgvector';

    IF _index_exists IS NULL THEN
        _index_exists := FALSE;
    END IF;

    -- Count indexed rows
    IF _pgvector_column_exists THEN
        SELECT count(*) INTO _indexed_rows
        FROM pdb_nodes n
        JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
        WHERE ne.pgvector_embedding IS NOT NULL;
    END IF;

    RETURN QUERY SELECT _index_exists, _index_type, _ops_class,
                        _pgvector_installed, _pgvector_column_exists, _indexed_rows;
END;
$$ LANGUAGE plpgsql;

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

-- Metadata table tracking named vector indexes and their scope definitions.
CREATE TABLE IF NOT EXISTS pdb_vector_indexes (
    index_name TEXT PRIMARY KEY,
    labels TEXT[],
    property_filters JSONB,
    dims INTEGER NOT NULL DEFAULT 1536,
    metric TEXT NOT NULL DEFAULT 'cosine',
    index_type TEXT NOT NULL DEFAULT 'hnsw',
    pg_index_name TEXT NOT NULL,
    where_clause TEXT,
    created_at TIMESTAMP DEFAULT NOW()
);

-- Create a named vector index over every node's embedding.
-- labels, property_filters: must be NULL or empty; a scope is refused (see
-- the section comment above) and belongs in pdb_vector_search_scoped.
-- Example:
--   SELECT pdb_create_vector_index('all_nodes', NULL, NULL, 1536, 'cosine', 'hnsw');
CREATE OR REPLACE FUNCTION pdb_create_vector_index(
    p_index_name TEXT,
    p_labels TEXT[] DEFAULT NULL,
    p_property_filters JSONB DEFAULT NULL,
    p_dims INTEGER DEFAULT 1536,
    p_metric TEXT DEFAULT 'cosine',
    p_index_type TEXT DEFAULT 'hnsw'
) RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    col_exists BOOLEAN;
    ops_class TEXT;
    where_clause TEXT;
    pg_idx_name TEXT;
    idx_sql TEXT;
    row_count BIGINT;
    lists_count INTEGER;
BEGIN
    -- Require pgvector
    IF NOT pdb_has_pgvector() THEN
        RAISE EXCEPTION 'pgvector extension not installed. Run: CREATE EXTENSION vector;';
    END IF;

    -- Validate index name (must be safe for SQL identifiers)
    IF p_index_name IS NULL OR p_index_name = '' THEN
        RAISE EXCEPTION 'Index name must not be empty';
    END IF;
    IF p_index_name !~ '^[a-zA-Z_][a-zA-Z0-9_]*$' THEN
        RAISE EXCEPTION 'Index name must be a valid identifier: %', p_index_name;
    END IF;

    -- Refuse a scope before anything is created (see the section comment)
    IF (p_labels IS NOT NULL AND array_length(p_labels, 1) > 0)
       OR (p_property_filters IS NOT NULL AND p_property_filters != '{}'::jsonb) THEN
        RAISE EXCEPTION 'a vector index cannot be scoped to labels or properties'
            USING ERRCODE = 'feature_not_supported',
                  DETAIL = 'The index is built on pdb_node_embeddings; labels and properties live on pdb_nodes, which a partial index there cannot filter on.',
                  HINT = 'Create the index with labels and property_filters NULL, and pass the scope to pdb_vector_search_scoped.';
    END IF;

    -- Check for duplicate
    IF EXISTS(SELECT 1 FROM pdb_vector_indexes WHERE index_name = p_index_name) THEN
        RAISE EXCEPTION 'Vector index "%" already exists. Drop it first with pdb_drop_vector_index.', p_index_name;
    END IF;

    -- Auto-setup pgvector column if needed
    SELECT EXISTS(
        SELECT 1 FROM pg_attribute
        WHERE attrelid = 'pdb_node_embeddings'::regclass
          AND attname = 'pgvector_embedding'
          AND NOT attisdropped
    ) INTO col_exists;
    IF NOT col_exists THEN
        PERFORM pdb_vector_setup(p_dims);
    END IF;

    -- Map metric to operator class
    CASE p_metric
        WHEN 'cosine' THEN ops_class := 'vector_cosine_ops';
        WHEN 'euclidean', 'l2' THEN ops_class := 'vector_l2_ops';
        WHEN 'inner_product', 'ip' THEN ops_class := 'vector_ip_ops';
        ELSE RAISE EXCEPTION 'Unknown metric: %. Use cosine, euclidean/l2, or inner_product/ip.', p_metric;
    END CASE;

    -- The index holds every node whose embedding has a pgvector copy
    where_clause := 'pgvector_embedding IS NOT NULL';

    -- Generate PostgreSQL index name
    pg_idx_name := 'idx_pdb_vec_' || p_index_name;

    -- Drop if PG index already exists (shouldn't, but safety)
    IF EXISTS(SELECT 1 FROM pg_indexes WHERE indexname = pg_idx_name) THEN
        EXECUTE format('DROP INDEX %I', pg_idx_name);
    END IF;

    -- Create the partial index
    IF p_index_type = 'hnsw' THEN
        idx_sql := format(
            'CREATE INDEX %I ON pdb_node_embeddings USING hnsw (pgvector_embedding %I.%I) WITH (m = 16, ef_construction = 200) WHERE %s',
            pg_idx_name, pdb_pgvector_schema(), ops_class, where_clause
        );
    ELSIF p_index_type = 'ivfflat' THEN
        EXECUTE format(
            'SELECT count(*) FROM pdb_node_embeddings WHERE %s', where_clause
        ) INTO row_count;
        lists_count := GREATEST(1, LEAST(SQRT(COALESCE(row_count, 0))::INTEGER, 1000));
        idx_sql := format(
            'CREATE INDEX %I ON pdb_node_embeddings USING ivfflat (pgvector_embedding %I.%I) WITH (lists = %s) WHERE %s',
            pg_idx_name, pdb_pgvector_schema(), ops_class, lists_count, where_clause
        );
    ELSE
        RAISE EXCEPTION 'Unknown index_type: %. Use hnsw or ivfflat.', p_index_type;
    END IF;

    EXECUTE idx_sql;

    -- Record in metadata table
    INSERT INTO pdb_vector_indexes (index_name, labels, property_filters, dims, metric, index_type, pg_index_name, where_clause)
    VALUES (p_index_name, p_labels, p_property_filters, p_dims, p_metric, p_index_type, pg_idx_name, where_clause);

    RETURN format('Vector index "%s" created (%s %s, scope: all nodes)',
                  p_index_name, upper(p_index_type), ops_class);
END;
$$ LANGUAGE plpgsql;

-- Drop a named vector index (both the PG index and metadata).
CREATE OR REPLACE FUNCTION pdb_drop_vector_index(
    p_index_name TEXT
) RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    pg_idx_name TEXT;
BEGIN
    -- Look up the index
    SELECT vi.pg_index_name INTO pg_idx_name
    FROM pdb_vector_indexes vi
    WHERE vi.index_name = p_index_name;

    IF pg_idx_name IS NULL THEN
        RAISE EXCEPTION 'Vector index "%" not found', p_index_name;
    END IF;

    -- Drop the PostgreSQL index
    IF EXISTS(SELECT 1 FROM pg_indexes WHERE indexname = pg_idx_name) THEN
        EXECUTE format('DROP INDEX %I', pg_idx_name);
    END IF;

    -- Remove metadata
    DELETE FROM pdb_vector_indexes WHERE index_name = p_index_name;

    RETURN format('Vector index "%s" dropped', p_index_name);
END;
$$ LANGUAGE plpgsql;

-- The rows a named vector index holds.  Every index is built over
-- pdb_node_embeddings WHERE pgvector_embedding IS NOT NULL (a scope is
-- refused at creation), so this is that count, read through the caller's
-- row security; NULL while the pgvector column is not there.  The column
-- exists only after pdb_vector_setup, so the count is planned at run time.
CREATE OR REPLACE FUNCTION _pdb_vector_index_rows()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    n BIGINT;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_attribute
                   WHERE attrelid = 'pdb_node_embeddings'::regclass
                     AND attname = 'pgvector_embedding' AND NOT attisdropped) THEN
        RETURN NULL;
    END IF;
    EXECUTE 'SELECT count(*) FROM pdb_node_embeddings WHERE pgvector_embedding IS NOT NULL'
        INTO n;
    RETURN n;
END;
$$ LANGUAGE plpgsql STABLE;

-- List all named vector indexes with their scope and status.
CREATE OR REPLACE FUNCTION pdb_list_vector_indexes()
RETURNS TABLE (
    index_name TEXT,
    labels TEXT[],
    property_filters JSONB,
    dims INTEGER,
    metric TEXT,
    index_type TEXT,
    pg_index_name TEXT,
    pg_index_exists BOOLEAN,
    indexed_rows BIGINT,
    created_at TIMESTAMP
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT
        vi.index_name,
        vi.labels,
        vi.property_filters,
        vi.dims,
        vi.metric,
        vi.index_type,
        vi.pg_index_name,
        EXISTS(SELECT 1 FROM pg_indexes pi WHERE pi.indexname = vi.pg_index_name) AS pg_index_exists,
        _pdb_vector_index_rows() AS indexed_rows,
        vi.created_at
    FROM pdb_vector_indexes vi
    ORDER BY vi.created_at;
END;
$$ LANGUAGE plpgsql;

-- Search for k nearest nodes within a label+property scope.
-- The scope filters pdb_nodes (node_type, properties) joined to the
-- embeddings; no index can carry it (see the section comment above).  With
-- pgvector 0.8 or later an index scan goes on past the rows the scope turns
-- away, but an HNSW scan stops after about hnsw.max_scan_tuples rows; before
-- 0.8 a scan ends where it runs out.  Either way a scope few nodes pass can
-- yield fewer than k.
-- Falls back to brute-force SIMD if pgvector is not set up.
CREATE OR REPLACE FUNCTION pdb_vector_search_scoped(
    query_vector REAL[],
    k INTEGER DEFAULT 10,
    p_labels TEXT[] DEFAULT NULL,
    p_property_filters JSONB DEFAULT NULL,
    p_metric TEXT DEFAULT 'cosine'
) RETURNS TABLE (node_id BIGINT, similarity DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    has_pgvector_col BOOLEAN;
    m TEXT;
    where_parts TEXT[] := '{}';
    where_clause TEXT := '';
    op TEXT;
    order_expr TEXT;
    sim_expr TEXT;
    kk TEXT;
    vv TEXT;
    full_sql TEXT;
    previous JSONB;
BEGIN
    PERFORM pdb_json_require(p_property_filters, 'object', 'p_property_filters');
    m := COALESCE(p_metric, 'cosine');

    -- Check if pgvector column exists
    SELECT EXISTS(
        SELECT 1 FROM pg_attribute
        WHERE attrelid = 'pdb_node_embeddings'::regclass
          AND attname = 'pgvector_embedding'
          AND NOT attisdropped
    ) INTO has_pgvector_col;

    -- Build scope WHERE conditions
    IF p_labels IS NOT NULL AND array_length(p_labels, 1) > 0 THEN
        IF array_length(p_labels, 1) = 1 THEN
            where_parts := array_append(where_parts,
                format('n.node_type = %L', p_labels[1]));
        ELSE
            where_parts := array_append(where_parts,
                format('n.node_type = ANY(%L::text[])', p_labels));
        END IF;
    END IF;

    IF p_property_filters IS NOT NULL AND p_property_filters != '{}'::jsonb THEN
        FOR kk, vv IN SELECT * FROM jsonb_each_text(p_property_filters) LOOP
            where_parts := array_append(where_parts,
                format('n.properties->>%L = %L', kk, vv));
        END LOOP;
    END IF;

    IF has_pgvector_col THEN
        -- pgvector path with scope filtering
        where_parts := array_append(where_parts, 'ne.pgvector_embedding IS NOT NULL');

        CASE m
            WHEN 'cosine' THEN
                sim_expr := '(1.0 - q.distance)::DOUBLE PRECISION';
                order_expr := format('ne.pgvector_embedding OPERATOR(%1$I.<=>) $1::%1$I.vector', pdb_pgvector_schema());
            WHEN 'euclidean', 'l2' THEN
                sim_expr := '(1.0 / (1.0 + q.distance))::DOUBLE PRECISION';
                order_expr := format('ne.pgvector_embedding OPERATOR(%1$I.<->) $1::%1$I.vector', pdb_pgvector_schema());
            WHEN 'inner_product', 'ip' THEN
                sim_expr := '(-q.distance)::DOUBLE PRECISION';
                order_expr := format('ne.pgvector_embedding OPERATOR(%1$I.<#>) $1::%1$I.vector', pdb_pgvector_schema());
            ELSE
                RAISE EXCEPTION 'Unknown metric: %. Use cosine, euclidean/l2, or inner_product/ip.', m;
        END CASE;

        IF array_length(where_parts, 1) > 0 THEN
            where_clause := ' WHERE ' || array_to_string(where_parts, ' AND ');
        END IF;

        full_sql := format(
            'SELECT q.node_id, %1$s
             FROM (SELECT n.node_id, %3$s AS distance
                   FROM pdb_nodes n JOIN pdb_node_embeddings ne ON ne.nid = n.node_id%2$s
                   ORDER BY %3$s LIMIT $2) q
             ORDER BY q.distance + 0',
            sim_expr, where_clause, order_expr
        );

        -- As in pdb_vector_search, sort again what the index scan returns.
        previous := _pdb_ann_reach(k);
        RETURN QUERY EXECUTE full_sql USING query_vector, k;
        PERFORM _pdb_ann_restore(previous);
    ELSE
        -- Brute-force fallback with scope filtering
        IF array_length(where_parts, 1) > 0 THEN
            where_clause := ' WHERE ' || array_to_string(where_parts, ' AND ');
        END IF;

        IF m = 'cosine' THEN
            full_sql := format(
                'SELECT n.node_id, pdb_cosine_similarity(ne.embedding, $1)::DOUBLE PRECISION AS similarity FROM pdb_nodes n JOIN pdb_node_embeddings ne ON ne.nid = n.node_id%s ORDER BY similarity DESC LIMIT $2',
                where_clause
            );
        ELSIF m = 'euclidean' OR m = 'l2' THEN
            full_sql := format(
                'SELECT n.node_id, (1.0 / (1.0 + sqrt((SELECT sum((a - b)^2) FROM unnest(ne.embedding, $1) AS t(a, b)))))::DOUBLE PRECISION AS similarity FROM pdb_nodes n JOIN pdb_node_embeddings ne ON ne.nid = n.node_id%s ORDER BY similarity DESC LIMIT $2',
                where_clause
            );
        ELSE
            RAISE EXCEPTION 'Unknown metric: %. Use cosine or euclidean.', m;
        END IF;

        RETURN QUERY EXECUTE full_sql USING query_vector, k;
    END IF;
END;
$$ LANGUAGE plpgsql;

-- ============================================================================
-- ANN (Approximate Nearest Neighbor) Search
-- ============================================================================
-- Explicit ANN search with per-query tuning options. Unlike pdb_vector_search()
-- which silently falls back, this function:
--   1. Reports the search method used (hnsw, ivfflat, brute_force)
--   2. Accepts per-query options (ef_search, probes)
--   3. Applies them with SET LOCAL, so they stay in force until the
--      transaction ends

-- Set pgvector's two search-time settings for the rest of the session.
-- ef_search is the size of the candidate list an HNSW index scan keeps,
-- and probes is the number of lists an IVFFlat index scan visits; a
-- higher value of either finds more of the true neighbours and takes
-- longer.  Each is given as a count: at least 1, and at most what the
-- installed pgvector accepts for the setting.
--
-- Returns, for each setting given, the value it had before the call and
-- the value it has now.  The earlier value is pgvector's own and is not
-- always a count: pgvector may start a session with a value below 1
-- that means it chooses for each index.
CREATE OR REPLACE FUNCTION pdb_ann_configure(
    p_ef_search INTEGER DEFAULT NULL,
    p_probes INTEGER DEFAULT NULL
) RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    cur RECORD;
    result JSONB := '{}'::jsonb;
BEGIN
    IF p_ef_search IS NOT NULL THEN
        SELECT * INTO cur FROM pdb_pgvector_setting('hnsw.ef_search');
        IF NOT FOUND THEN
            RAISE EXCEPTION 'there is no hnsw.ef_search to set: pgvector is not installed in this database, or this session cannot load it';
        END IF;
        IF p_ef_search < 1 OR p_ef_search > cur.max_val::INTEGER THEN
            RAISE EXCEPTION 'ef_search must be between 1 and %, got %', cur.max_val, p_ef_search;
        END IF;
        EXECUTE format('SET hnsw.ef_search = %s', p_ef_search);
        result := result || jsonb_build_object(
            'previous_ef_search', cur.setting,
            'new_ef_search', p_ef_search
        );
    END IF;

    IF p_probes IS NOT NULL THEN
        SELECT * INTO cur FROM pdb_pgvector_setting('ivfflat.probes');
        IF NOT FOUND THEN
            RAISE EXCEPTION 'there is no ivfflat.probes to set: pgvector is not installed in this database, or this session cannot load it';
        END IF;
        IF p_probes < 1 OR p_probes > cur.max_val::INTEGER THEN
            RAISE EXCEPTION 'probes must be between 1 and %, got %', cur.max_val, p_probes;
        END IF;
        EXECUTE format('SET ivfflat.probes = %s', p_probes);
        result := result || jsonb_build_object(
            'previous_probes', cur.setting,
            'new_probes', p_probes
        );
    END IF;

    RETURN result;
END;
$$ LANGUAGE plpgsql;

-- ANN search status: report current ANN capability and configuration.
CREATE OR REPLACE FUNCTION pdb_ann_status()
RETURNS TABLE (
    pgvector_installed BOOLEAN,
    pgvector_column_exists BOOLEAN,
    hnsw_index_exists BOOLEAN,
    ivfflat_index_exists BOOLEAN,
    ef_search INTEGER,
    probes INTEGER,
    indexed_rows BIGINT,
    search_method TEXT
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    _pgvector BOOLEAN;
    _pgvcol BOOLEAN;
    _hnsw BOOLEAN := FALSE;
    _ivfflat BOOLEAN := FALSE;
    _ef INTEGER;
    _probes INTEGER;
    _rows BIGINT := 0;
    _method TEXT;
BEGIN
    _pgvector := pdb_has_pgvector();

    SELECT EXISTS(
        SELECT 1 FROM pg_attribute
        WHERE attrelid = 'pdb_node_embeddings'::regclass
          AND attname = 'pgvector_embedding'
          AND NOT attisdropped
    ) INTO _pgvcol;

    -- Check for HNSW and IVFFLAT indexes
    IF _pgvcol THEN
        SELECT EXISTS(
            SELECT 1 FROM pg_index idx
            JOIN pg_class ic ON ic.oid = idx.indexrelid
            JOIN pg_am am ON am.oid = ic.relam
            WHERE idx.indrelid = 'pdb_node_embeddings'::regclass
              AND am.amname = 'hnsw'
        ) INTO _hnsw;

        SELECT EXISTS(
            SELECT 1 FROM pg_index idx
            JOIN pg_class ic ON ic.oid = idx.indexrelid
            JOIN pg_am am ON am.oid = ic.relam
            WHERE idx.indrelid = 'pdb_node_embeddings'::regclass
              AND am.amname = 'ivfflat'
        ) INTO _ivfflat;

        SELECT count(*) INTO _rows
        FROM pdb_nodes n
        JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
        WHERE ne.pgvector_embedding IS NOT NULL;
    END IF;

    -- The two settings as pgvector reports them for this session; both
    -- stay NULL when pgvector is not installed or this session cannot
    -- load it.
    SELECT s.setting::INTEGER INTO _ef FROM pdb_pgvector_setting('hnsw.ef_search') s;
    SELECT s.setting::INTEGER INTO _probes FROM pdb_pgvector_setting('ivfflat.probes') s;

    -- Determine effective search method
    IF _hnsw THEN
        _method := 'hnsw';
    ELSIF _ivfflat THEN
        _method := 'ivfflat';
    ELSIF _pgvcol THEN
        _method := 'exact_pgvector';
    ELSE
        _method := 'brute_force_simd';
    END IF;

    RETURN QUERY SELECT _pgvector, _pgvcol, _hnsw, _ivfflat, _ef, _probes, _rows, _method;
END;
$$ LANGUAGE plpgsql;

-- Explicit ANN search with per-query tuning and method reporting.
-- options: JSONB with optional keys:
--   ef_search (integer): HNSW recall parameter for this query, from 1
--     up to the most the installed pgvector accepts; the search itself
--     uses at least k, or that most if k is larger
--   probes (integer): IVFFLAT probes for this query, within the same
--     kind of range
--   force_exact (boolean): force brute-force even if index exists
CREATE OR REPLACE FUNCTION pdb_ann_search(
    query_vector REAL[],
    k INTEGER DEFAULT 10,
    metric TEXT DEFAULT 'cosine',
    options JSONB DEFAULT NULL
) RETURNS TABLE (node_id BIGINT, similarity DOUBLE PRECISION, search_method TEXT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    has_pgvector_col BOOLEAN;
    has_hnsw BOOLEAN := FALSE;
    has_ivfflat BOOLEAN := FALSE;
    m TEXT;
    _method TEXT;
    max_ef INTEGER;
    max_probes INTEGER;
    opt_ef INTEGER;
    opt_probes INTEGER;
    opt_force_exact BOOLEAN := FALSE;
    previous JSONB;
BEGIN
    PERFORM pdb_json_require_keys(options, 'options', ARRAY['ef_search', 'probes', 'force_exact']);
    m := COALESCE(metric, 'cosine');

    -- Parse options
    IF options IS NOT NULL THEN
        opt_ef := (options->>'ef_search')::INTEGER;
        opt_probes := (options->>'probes')::INTEGER;
        opt_force_exact := COALESCE((options->>'force_exact')::BOOLEAN, FALSE);
    END IF;

    -- Check pgvector column
    SELECT EXISTS(
        SELECT 1 FROM pg_attribute
        WHERE attrelid = 'pdb_node_embeddings'::regclass
          AND attname = 'pgvector_embedding'
          AND NOT attisdropped
    ) INTO has_pgvector_col;

    -- Check index types
    IF has_pgvector_col AND NOT opt_force_exact THEN
        SELECT EXISTS(
            SELECT 1 FROM pg_index idx
            JOIN pg_class ic ON ic.oid = idx.indexrelid
            JOIN pg_am am ON am.oid = ic.relam
            WHERE idx.indrelid = 'pdb_node_embeddings'::regclass
              AND am.amname = 'hnsw'
        ) INTO has_hnsw;

        SELECT EXISTS(
            SELECT 1 FROM pg_index idx
            JOIN pg_class ic ON ic.oid = idx.indexrelid
            JOIN pg_am am ON am.oid = ic.relam
            WHERE idx.indrelid = 'pdb_node_embeddings'::regclass
              AND am.amname = 'ivfflat'
        ) INTO has_ivfflat;
    END IF;

    -- Set per-query GUCs if requested
    IF opt_ef IS NOT NULL AND has_hnsw THEN
        SELECT s.max_val::INTEGER INTO max_ef
        FROM pdb_pgvector_setting('hnsw.ef_search') s;
        IF max_ef IS NULL THEN
            RAISE EXCEPTION 'there is no hnsw.ef_search to set: this session cannot load pgvector';
        END IF;
        IF opt_ef < 1 OR opt_ef > max_ef THEN
            RAISE EXCEPTION 'ef_search must be between 1 and %, got %', max_ef, opt_ef;
        END IF;
        EXECUTE format('SET LOCAL hnsw.ef_search = %s', opt_ef);
    END IF;

    IF opt_probes IS NOT NULL AND has_ivfflat THEN
        SELECT s.max_val::INTEGER INTO max_probes
        FROM pdb_pgvector_setting('ivfflat.probes') s;
        IF max_probes IS NULL THEN
            RAISE EXCEPTION 'there is no ivfflat.probes to set: this session cannot load pgvector';
        END IF;
        IF opt_probes < 1 OR opt_probes > max_probes THEN
            RAISE EXCEPTION 'probes must be between 1 and %, got %', max_probes, opt_probes;
        END IF;
        EXECUTE format('SET LOCAL ivfflat.probes = %s', opt_probes);
    END IF;

    -- Determine search method
    IF opt_force_exact THEN
        _method := 'brute_force_simd';
    ELSIF has_hnsw THEN
        _method := 'hnsw';
    ELSIF has_ivfflat THEN
        _method := 'ivfflat';
    ELSIF has_pgvector_col THEN
        _method := 'exact_pgvector';
    ELSE
        _method := 'brute_force_simd';
    END IF;

    -- Execute search with method reporting
    IF has_pgvector_col AND NOT opt_force_exact THEN
        -- As in pdb_vector_search, sort again what the index scan returns.
        previous := _pdb_ann_reach(k);
        IF m = 'cosine' THEN
            RETURN QUERY EXECUTE format(
                'SELECT q.node_id, (1.0 - q.distance)::DOUBLE PRECISION, $3::TEXT
                 FROM (SELECT n.node_id, ne.pgvector_embedding OPERATOR(%1$I.<=>) $1::%1$I.vector AS distance
                       FROM pdb_nodes n
                       JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
                       WHERE ne.pgvector_embedding IS NOT NULL
                       ORDER BY ne.pgvector_embedding OPERATOR(%1$I.<=>) $1::%1$I.vector
                       LIMIT $2) q
                 ORDER BY q.distance + 0',
                pdb_pgvector_schema())
                USING query_vector, k, _method;
        ELSIF m = 'euclidean' OR m = 'l2' THEN
            RETURN QUERY EXECUTE format(
                'SELECT q.node_id, (1.0 / (1.0 + q.distance))::DOUBLE PRECISION, $3::TEXT
                 FROM (SELECT n.node_id, ne.pgvector_embedding OPERATOR(%1$I.<->) $1::%1$I.vector AS distance
                       FROM pdb_nodes n
                       JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
                       WHERE ne.pgvector_embedding IS NOT NULL
                       ORDER BY ne.pgvector_embedding OPERATOR(%1$I.<->) $1::%1$I.vector
                       LIMIT $2) q
                 ORDER BY q.distance + 0',
                pdb_pgvector_schema())
                USING query_vector, k, _method;
        ELSIF m = 'inner_product' OR m = 'ip' THEN
            RETURN QUERY EXECUTE format(
                'SELECT q.node_id, (-q.distance)::DOUBLE PRECISION, $3::TEXT
                 FROM (SELECT n.node_id, ne.pgvector_embedding OPERATOR(%1$I.<#>) $1::%1$I.vector AS distance
                       FROM pdb_nodes n
                       JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
                       WHERE ne.pgvector_embedding IS NOT NULL
                       ORDER BY ne.pgvector_embedding OPERATOR(%1$I.<#>) $1::%1$I.vector
                       LIMIT $2) q
                 ORDER BY q.distance + 0',
                pdb_pgvector_schema())
                USING query_vector, k, _method;
        ELSE
            RAISE EXCEPTION 'Unknown metric: %. Use cosine, euclidean/l2, or inner_product/ip.', m;
        END IF;
        PERFORM _pdb_ann_restore(previous);
    ELSE
        -- Brute-force SIMD fallback
        IF m = 'cosine' THEN
            RETURN QUERY
            SELECT n.node_id,
                   pdb_cosine_similarity(ne.embedding, query_vector)::DOUBLE PRECISION AS similarity,
                   _method AS search_method
            FROM pdb_nodes n
            JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
            ORDER BY similarity DESC
            LIMIT k;
        ELSIF m = 'euclidean' OR m = 'l2' THEN
            RETURN QUERY
            SELECT n.node_id,
                   (1.0 / (1.0 + sqrt((SELECT sum((a - b)^2) FROM unnest(ne.embedding, query_vector) AS t(a, b)))))::DOUBLE PRECISION AS similarity,
                   _method AS search_method
            FROM pdb_nodes n
            JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
            ORDER BY similarity DESC
            LIMIT k;
        ELSE
            RAISE EXCEPTION 'Unknown metric: %. Use cosine or euclidean.', m;
        END IF;
    END IF;
END;
$$ LANGUAGE plpgsql;

-- ANN search accepting JSONB (for Cypher CALL/YIELD integration).
CREATE OR REPLACE FUNCTION pdb_ann_search_cypher(
    query_vector JSONB,
    k INTEGER DEFAULT 10,
    metric TEXT DEFAULT 'cosine',
    options JSONB DEFAULT NULL
) RETURNS TABLE (node_id BIGINT, similarity DOUBLE PRECISION, search_method TEXT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    real_vector REAL[];
BEGIN
    PERFORM pdb_json_require(options, 'object', 'options');
    SELECT ARRAY(SELECT (elem::TEXT)::REAL FROM jsonb_array_elements(query_vector) AS elem)
    INTO real_vector;

    RETURN QUERY SELECT a.node_id, a.similarity, a.search_method
    FROM pdb_ann_search(real_vector, k, metric, options) a;
END;
$$ LANGUAGE plpgsql;

-- Masked/partial vector similarity: compute similarity only over active dimensions.
-- mask: array of dimension indices to INCLUDE (1-based), or NULL for all.
-- Useful for multi-field embeddings: restricts comparison to a subset.
CREATE OR REPLACE FUNCTION pdb_vector_similarity_masked(
    v1 REAL[],
    v2 REAL[],
    active_dims INTEGER[] DEFAULT NULL,
    metric TEXT DEFAULT 'cosine'
) RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    m1 REAL[];
    m2 REAL[];
    i INTEGER;
    dim INTEGER;
    dot DOUBLE PRECISION := 0;
    norm1 DOUBLE PRECISION := 0;
    norm2 DOUBLE PRECISION := 0;
    d DOUBLE PRECISION := 0;
BEGIN
    IF v1 IS NULL OR v2 IS NULL THEN
        RETURN NULL;
    END IF;

    -- If no mask, use full vectors with SIMD acceleration
    IF active_dims IS NULL THEN
        IF metric = 'cosine' OR metric IS NULL THEN
            RETURN pdb_cosine_similarity(v1, v2)::DOUBLE PRECISION;
        ELSIF metric = 'euclidean' OR metric = 'l2' THEN
            RETURN sqrt((SELECT sum((a - b)^2) FROM unnest(v1, v2) AS t(a, b)))::DOUBLE PRECISION;
        ELSE
            RAISE EXCEPTION 'Unknown metric: %. Use cosine or euclidean/l2.', metric;
        END IF;
    END IF;

    -- Extract masked dimensions
    IF metric = 'cosine' OR metric IS NULL THEN
        FOR i IN 1..array_length(active_dims, 1) LOOP
            dim := active_dims[i];
            IF dim >= 1 AND dim <= LEAST(array_length(v1, 1), array_length(v2, 1)) THEN
                dot := dot + v1[dim]::DOUBLE PRECISION * v2[dim]::DOUBLE PRECISION;
                norm1 := norm1 + v1[dim]::DOUBLE PRECISION * v1[dim]::DOUBLE PRECISION;
                norm2 := norm2 + v2[dim]::DOUBLE PRECISION * v2[dim]::DOUBLE PRECISION;
            END IF;
        END LOOP;

        IF norm1 = 0 OR norm2 = 0 THEN
            RETURN 0;
        END IF;

        RETURN dot / (sqrt(norm1) * sqrt(norm2));

    ELSIF metric = 'euclidean' OR metric = 'l2' THEN
        FOR i IN 1..array_length(active_dims, 1) LOOP
            dim := active_dims[i];
            IF dim >= 1 AND dim <= LEAST(array_length(v1, 1), array_length(v2, 1)) THEN
                d := d + (v1[dim]::DOUBLE PRECISION - v2[dim]::DOUBLE PRECISION) ^2;
            END IF;
        END LOOP;

        RETURN sqrt(d);
    ELSE
        RAISE EXCEPTION 'Unknown metric: %. Use cosine or euclidean/l2.', metric;
    END IF;
END;
$$ LANGUAGE plpgsql;

-- Masked ANN search: search using only specified dimensions of vectors.
-- Useful for multi-field similarity where different dimensions represent different features.
CREATE OR REPLACE FUNCTION pdb_ann_search_masked(
    query_vector REAL[],
    k INTEGER DEFAULT 10,
    active_dims INTEGER[] DEFAULT NULL,
    metric TEXT DEFAULT 'cosine'
) RETURNS TABLE (node_id BIGINT, similarity DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- When no mask, delegate to optimized path
    IF active_dims IS NULL THEN
        RETURN QUERY
        SELECT a.node_id, a.similarity
        FROM pdb_ann_search(query_vector, k, metric) a;
        RETURN;
    END IF;

    -- Masked search: brute-force over masked dimensions
    IF metric = 'cosine' OR metric IS NULL THEN
        RETURN QUERY
        SELECT n.node_id,
               pdb_vector_similarity_masked(ne.embedding, query_vector, active_dims, 'cosine') AS similarity
        FROM pdb_nodes n
        JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
        ORDER BY similarity DESC
        LIMIT k;
    ELSIF metric = 'euclidean' OR metric = 'l2' THEN
        RETURN QUERY
        SELECT n.node_id,
               pdb_vector_similarity_masked(ne.embedding, query_vector, active_dims, 'euclidean') AS similarity
        FROM pdb_nodes n
        JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
        ORDER BY similarity ASC
        LIMIT k;
    ELSE
        RAISE EXCEPTION 'Unknown metric: %. Use cosine or euclidean/l2.', metric;
    END IF;
END;
$$ LANGUAGE plpgsql;

-- ============================================================================
-- PostGIS Geospatial Integration
-- ============================================================================
-- No geometry on pdb_nodes: the graph access method holds exactly the node
-- table's columns and builds no GiST index, so the setup and index functions
-- refuse, with a hint to keep coordinates as node properties.

-- A PostGIS geom column on pdb_nodes: refused.  pdb_nodes is on the graph
-- access method, which holds exactly the node table's columns and cannot
-- build a GiST index, and the store has no form for a geometry.
CREATE OR REPLACE FUNCTION pdb_postgis_setup(srid INTEGER DEFAULT 4326)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RAISE EXCEPTION 'pdb_postgis_setup: pdb_nodes cannot take a geom column'
        USING ERRCODE = 'feature_not_supported',
              DETAIL = 'pdb_nodes is on the graph access method, which holds exactly the node table''s columns and cannot build a GiST index.',
              HINT = 'Keep the coordinates as node properties (lat, lon) and filter on them.';
END;
$$ LANGUAGE plpgsql;

-- A spatial index on pdb_nodes: refused, as pdb_postgis_setup is.
CREATE OR REPLACE FUNCTION pdb_spatial_index_create(
    index_type TEXT DEFAULT 'gist'
)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- Refused with the column it would index (pdb_postgis_setup).
    RAISE EXCEPTION 'pdb_spatial_index_create: pdb_nodes has no geom column to index'
        USING ERRCODE = 'feature_not_supported',
              DETAIL = 'pdb_nodes is on the graph access method, which holds exactly the node table''s columns and cannot build a GiST or SP-GiST index.',
              HINT = 'Keep the coordinates as node properties (lat, lon) and filter on them.';
END;
$$ LANGUAGE plpgsql;


