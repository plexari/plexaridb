-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0
--
-- writes.sql -- Graph writes beyond CREATE/MERGE: guarded deletes, atomic property
-- operations, node merging and cloning, upserts, patches and fast inserts.

-- ============================================================================

-- Clone Node with Relationships
-- Deep-copy a node and optionally its edges
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_clone_node(
    p_table TEXT,
    p_node_id BIGINT,
    p_clone_edges BOOLEAN DEFAULT true,
    p_edge_table TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_new_id BIGINT;
    v_node_data JSONB;
    v_edge_count BIGINT := 0;
    v_incoming BIGINT := 0;
    v_cols TEXT;
    v_vals TEXT;
    v_col RECORD;
BEGIN
    -- Validate source table
    IF NOT EXISTS (SELECT 1 FROM pg_class WHERE relname = p_table AND relkind = 'r') THEN
        RETURN jsonb_build_object('success', false, 'error', 'Table ' || p_table || ' not found');
    END IF;

    -- Get the original node data
    EXECUTE format('SELECT to_jsonb(t.*) FROM %I t WHERE id = $1', p_table)
    USING p_node_id INTO v_node_data;

    IF v_node_data IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'Node ' || p_node_id || ' not found');
    END IF;

    -- Build column list excluding 'id' (auto-generated)
    SELECT string_agg(quote_ident(column_name), ', '),
           string_agg('(' || quote_literal(v_node_data->>column_name) || ')::' || data_type, ', ')
    INTO v_cols, v_vals
    FROM information_schema.columns
    WHERE table_name = p_table
      AND column_name != 'id'
      AND table_schema = current_schema();

    IF v_cols IS NULL THEN
        -- Fallback: just copy properties column if it exists
        EXECUTE format(
            'INSERT INTO %I (properties) SELECT properties FROM %I WHERE id = $1 RETURNING id',
            p_table, p_table
        ) USING p_node_id INTO v_new_id;
    ELSE
        EXECUTE format(
            'INSERT INTO %I (%s) SELECT %s FROM %I WHERE id = $1 RETURNING id',
            p_table, v_cols, v_cols, p_table
        ) USING p_node_id INTO v_new_id;
    END IF;

    -- Clone edges if requested
    IF p_clone_edges AND p_edge_table IS NOT NULL THEN
        IF EXISTS (SELECT 1 FROM pg_class WHERE relname = p_edge_table AND relkind = 'r') THEN
            -- Clone outgoing edges
            EXECUTE format(
                'INSERT INTO %I (start_id, end_id, edge_type, properties)
                 SELECT $1, end_id, edge_type, properties
                 FROM %I WHERE start_id = $2',
                p_edge_table, p_edge_table
            ) USING v_new_id, p_node_id;
            GET DIAGNOSTICS v_edge_count = ROW_COUNT;

            -- Clone incoming edges
            EXECUTE format(
                'INSERT INTO %I (start_id, end_id, edge_type, properties)
                 SELECT start_id, $1, edge_type, properties
                 FROM %I WHERE end_id = $2',
                p_edge_table, p_edge_table
            ) USING v_new_id, p_node_id;
            GET DIAGNOSTICS v_incoming = ROW_COUNT;
            v_edge_count := v_edge_count + v_incoming;
        END IF;
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'original_id', p_node_id,
        'clone_id', v_new_id,
        'edges_cloned', v_edge_count,
        'table', p_table
    );
EXCEPTION
    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
    WHEN OTHERS THEN
    RETURN jsonb_build_object('success', false, 'error', SQLERRM);
END;
$$;

COMMENT ON FUNCTION pdb_clone_node(TEXT, BIGINT, BOOLEAN, TEXT) IS
'Clone a node and optionally its relationships.

Parameters:
  p_table: Node table name
  p_node_id: ID of node to clone
  p_clone_edges: Whether to clone edges (default: true)
  p_edge_table: Edge table name (required if cloning edges)

Examples:
  SELECT pdb_clone_node(''persons'', 42);
  SELECT pdb_clone_node(''persons'', 42, true, ''knows'');
  SELECT pdb_clone_node(''persons'', 42, false);
';

-- ============================================================================

-- Rename Property Keys

-- Atomic property key rename for JSONB-stored graph properties
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_rename_property(
    p_table TEXT,
    p_old_key TEXT,
    p_new_key TEXT,
    p_column TEXT DEFAULT 'properties',
    p_where TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_updated BIGINT;
    v_where_clause TEXT := '';
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_class WHERE relname = p_table AND relkind = 'r') THEN
        RETURN jsonb_build_object('success', false, 'error', 'Table ' || p_table || ' not found');
    END IF;

    IF p_old_key = p_new_key THEN
        RETURN jsonb_build_object('success', false, 'error', 'Old and new key names are identical');
    END IF;

    IF p_where IS NOT NULL THEN
        v_where_clause := ' AND (' || p_where || ')';
    END IF;

    EXECUTE format(
        'UPDATE %I SET %I = (%I - $1) || jsonb_build_object($2, %I->$1)
         WHERE %I ? $1 %s',
        p_table, p_column, p_column, p_column, p_column, v_where_clause
    ) USING p_old_key, p_new_key;

    GET DIAGNOSTICS v_updated = ROW_COUNT;

    RETURN jsonb_build_object(
        'success', true,
        'table', p_table,
        'old_key', p_old_key,
        'new_key', p_new_key,
        'rows_updated', v_updated
    );
EXCEPTION
    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
    WHEN OTHERS THEN
    RETURN jsonb_build_object('success', false, 'error', SQLERRM);
END;
$$;

COMMENT ON FUNCTION pdb_rename_property(TEXT, TEXT, TEXT, TEXT, TEXT) IS
'Atomically rename a JSONB property key across all rows in a table.

Parameters:
  p_table: Table name
  p_old_key: Current property key name
  p_new_key: New property key name
  p_column: JSONB column name (default: properties)
  p_where: Optional WHERE clause filter

Examples:
  SELECT pdb_rename_property(''persons'', ''first_name'', ''firstName'');
  SELECT pdb_rename_property(''persons'', ''old_key'', ''new_key'', ''properties'', ''label = ''''Person'''''');

Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_rename_property(text, text, text, text, text) FROM PUBLIC;

-- ============================================================================

-- Directional Batch Delete

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_delete_outgoing_edges(
    p_node_ids BIGINT[],
    p_edge_type TEXT DEFAULT NULL,
    p_dry_run BOOLEAN DEFAULT FALSE
)
RETURNS TABLE(deleted_count BIGINT, edge_ids_deleted BIGINT[])
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_ids BIGINT[];
    v_count BIGINT;
BEGIN
    IF p_dry_run THEN
        IF p_edge_type IS NOT NULL THEN
            SELECT array_agg(edge_id), count(*)
            INTO v_ids, v_count
            FROM pdb_edges
            WHERE from_node = ANY(p_node_ids) AND edge_type = p_edge_type;
        ELSE
            SELECT array_agg(edge_id), count(*)
            INTO v_ids, v_count
            FROM pdb_edges
            WHERE from_node = ANY(p_node_ids);
        END IF;
    ELSE
        IF p_edge_type IS NOT NULL THEN
            WITH deleted AS (
                DELETE FROM pdb_edges
                WHERE from_node = ANY(p_node_ids) AND edge_type = p_edge_type
                RETURNING edge_id
            )
            SELECT array_agg(edge_id), count(*) INTO v_ids, v_count FROM deleted;
        ELSE
            WITH deleted AS (
                DELETE FROM pdb_edges
                WHERE from_node = ANY(p_node_ids)
                RETURNING edge_id
            )
            SELECT array_agg(edge_id), count(*) INTO v_ids, v_count FROM deleted;
        END IF;
    END IF;

    deleted_count := COALESCE(v_count, 0);
    edge_ids_deleted := COALESCE(v_ids, ARRAY[]::BIGINT[]);
    RETURN NEXT;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_delete_incoming_edges(
    p_node_ids BIGINT[],
    p_edge_type TEXT DEFAULT NULL,
    p_dry_run BOOLEAN DEFAULT FALSE
)
RETURNS TABLE(deleted_count BIGINT, edge_ids_deleted BIGINT[])
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_ids BIGINT[];
    v_count BIGINT;
BEGIN
    IF p_dry_run THEN
        IF p_edge_type IS NOT NULL THEN
            SELECT array_agg(edge_id), count(*)
            INTO v_ids, v_count
            FROM pdb_edges
            WHERE to_node = ANY(p_node_ids) AND edge_type = p_edge_type;
        ELSE
            SELECT array_agg(edge_id), count(*)
            INTO v_ids, v_count
            FROM pdb_edges
            WHERE to_node = ANY(p_node_ids);
        END IF;
    ELSE
        IF p_edge_type IS NOT NULL THEN
            WITH deleted AS (
                DELETE FROM pdb_edges
                WHERE to_node = ANY(p_node_ids) AND edge_type = p_edge_type
                RETURNING edge_id
            )
            SELECT array_agg(edge_id), count(*) INTO v_ids, v_count FROM deleted;
        ELSE
            WITH deleted AS (
                DELETE FROM pdb_edges
                WHERE to_node = ANY(p_node_ids)
                RETURNING edge_id
            )
            SELECT array_agg(edge_id), count(*) INTO v_ids, v_count FROM deleted;
        END IF;
    END IF;

    deleted_count := COALESCE(v_count, 0);
    edge_ids_deleted := COALESCE(v_ids, ARRAY[]::BIGINT[]);
    RETURN NEXT;
END;
$$;

COMMENT ON FUNCTION pdb_delete_outgoing_edges(BIGINT[], TEXT, BOOLEAN) IS
'Delete outgoing edges from specified nodes. Optionally filter by edge type. Supports dry_run.';
COMMENT ON FUNCTION pdb_delete_incoming_edges(BIGINT[], TEXT, BOOLEAN) IS
'Delete incoming edges to specified nodes. Optionally filter by edge type. Supports dry_run.';

-- ============================================================================

-- Merge nodes (apoc.refactor.mergeNodes equivalent)

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_merge_nodes(
    p_node_ids BIGINT[],
    p_merge_strategy TEXT DEFAULT 'combine'
)
RETURNS BIGINT
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_target_id BIGINT;
    v_source_id BIGINT;
    v_merged_props JSONB := '{}'::JSONB;
    v_node RECORD;
    v_i INTEGER;
BEGIN
    IF array_length(p_node_ids, 1) < 2 THEN
        RAISE EXCEPTION 'At least 2 node IDs required for merge';
    END IF;

    -- Target is first node
    v_target_id := p_node_ids[1];

    -- Verify all nodes exist
    FOR v_i IN 1..array_length(p_node_ids, 1) LOOP
        IF NOT EXISTS (SELECT 1 FROM pdb_nodes WHERE node_id = p_node_ids[v_i]) THEN
            RAISE EXCEPTION 'Node % does not exist', p_node_ids[v_i];
        END IF;
    END LOOP;

    -- Merge properties based on strategy
    IF p_merge_strategy = 'combine' THEN
        -- Later nodes override earlier ones, target gets first priority for conflicts
        FOR v_i IN REVERSE array_length(p_node_ids, 1)..1 LOOP
            SELECT properties INTO v_merged_props
            FROM (SELECT COALESCE(properties, '{}'::JSONB) AS properties FROM pdb_nodes WHERE node_id = p_node_ids[v_i]) sub;
            v_merged_props := v_merged_props || COALESCE(
                (SELECT properties FROM pdb_nodes WHERE node_id = v_target_id), '{}'::JSONB
            );
        END LOOP;
        -- Actually: combine all, target wins on conflicts
        v_merged_props := '{}'::JSONB;
        FOR v_i IN 1..array_length(p_node_ids, 1) LOOP
            v_merged_props := v_merged_props || COALESCE(
                (SELECT properties FROM pdb_nodes WHERE node_id = p_node_ids[v_i]), '{}'::JSONB
            );
        END LOOP;
    ELSIF p_merge_strategy = 'keep_first' THEN
        -- Keep only target's properties
        SELECT COALESCE(properties, '{}'::JSONB) INTO v_merged_props
        FROM pdb_nodes WHERE node_id = v_target_id;
    ELSIF p_merge_strategy = 'keep_last' THEN
        -- Keep only last node's properties
        SELECT COALESCE(properties, '{}'::JSONB) INTO v_merged_props
        FROM pdb_nodes WHERE node_id = p_node_ids[array_length(p_node_ids, 1)];
    ELSE
        RAISE EXCEPTION 'Unknown merge strategy: %. Use combine, keep_first, or keep_last', p_merge_strategy;
    END IF;

    -- Update target node properties
    UPDATE pdb_nodes SET properties = v_merged_props WHERE node_id = v_target_id;

    -- Redirect all edges from source nodes to target
    FOR v_i IN 2..array_length(p_node_ids, 1) LOOP
        v_source_id := p_node_ids[v_i];

        -- Redirect outgoing edges
        UPDATE pdb_edges SET from_node = v_target_id
        WHERE from_node = v_source_id;

        -- Redirect incoming edges
        UPDATE pdb_edges SET to_node = v_target_id
        WHERE to_node = v_source_id;

        -- Remove self-loops created by merge
        DELETE FROM pdb_edges
        WHERE from_node = v_target_id AND to_node = v_target_id
          AND edge_id IN (
              SELECT edge_id FROM pdb_edges
              WHERE from_node = v_target_id AND to_node = v_target_id
          );

        -- Delete source node
        DELETE FROM pdb_nodes WHERE node_id = v_source_id;
    END LOOP;

    RETURN v_target_id;
END;
$$;

COMMENT ON FUNCTION pdb_merge_nodes(BIGINT[], TEXT) IS
'Merge multiple nodes into one. Redirects edges, merges properties. Strategies: combine, keep_first, keep_last.';

-- ============================================================================

-- Range Delete (delete nodes/edges by key range)
-- ============================================================================

-- Delete nodes by type with optional property filter
CREATE OR REPLACE FUNCTION pdb_delete_nodes_by_type(
    p_node_type TEXT,
    p_filter JSONB DEFAULT NULL,
    p_cascade BOOLEAN DEFAULT TRUE,
    p_limit INTEGER DEFAULT NULL,
    p_dry_run BOOLEAN DEFAULT FALSE
) RETURNS TABLE(deleted_nodes BIGINT, deleted_edges BIGINT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_node_ids BIGINT[];
    v_node_count BIGINT;
    v_edge_count BIGINT := 0;
BEGIN
    PERFORM pdb_json_require(p_filter, 'object', 'p_filter');
    SELECT array_agg(node_id) INTO v_node_ids
    FROM (
        SELECT node_id FROM pdb_nodes
        WHERE node_type = p_node_type
          AND (p_filter IS NULL OR properties @> p_filter)
        ORDER BY node_id
        LIMIT p_limit
    ) sub;

    v_node_count := COALESCE(array_length(v_node_ids, 1), 0);

    IF v_node_count > 0 AND p_cascade THEN
        SELECT count(*) INTO v_edge_count
        FROM pdb_edges WHERE from_node = ANY(v_node_ids) OR to_node = ANY(v_node_ids);
    END IF;

    IF NOT p_dry_run AND v_node_count > 0 THEN
        IF p_cascade THEN
            DELETE FROM pdb_edges WHERE from_node = ANY(v_node_ids) OR to_node = ANY(v_node_ids);
        END IF;
        DELETE FROM pdb_nodes WHERE node_id = ANY(v_node_ids);
    END IF;

    deleted_nodes := v_node_count;
    deleted_edges := v_edge_count;
    RETURN NEXT;
END;
$$ LANGUAGE plpgsql;
COMMENT ON FUNCTION pdb_delete_nodes_by_type(TEXT, JSONB, BOOLEAN, INTEGER, BOOLEAN) IS
'Delete nodes by type with optional property filter, limit, cascade, and dry_run.';

-- ============================================================================

-- Throttled/Limited Delete

-- ============================================================================

-- Delete nodes with LIMIT (batch/throttled deletion)
CREATE OR REPLACE FUNCTION pdb_delete_nodes_limited(
    p_node_type TEXT DEFAULT NULL,
    p_filter JSONB DEFAULT NULL,
    p_limit INTEGER DEFAULT 100,
    p_cascade BOOLEAN DEFAULT TRUE,
    p_order_by TEXT DEFAULT 'node_id ASC'
) RETURNS TABLE(deleted_nodes BIGINT, deleted_edges BIGINT, remaining BIGINT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_ids BIGINT[];
    v_del_edges BIGINT := 0;
    v_remaining BIGINT;
BEGIN
    PERFORM pdb_json_require(p_filter, 'object', 'p_filter');
    -- Select nodes to delete
    EXECUTE format(
        'SELECT array_agg(node_id) FROM (SELECT node_id FROM pdb_nodes WHERE 1=1 %s %s ORDER BY %s LIMIT %s) sub',
        CASE WHEN p_node_type IS NOT NULL THEN format('AND node_type = %L', p_node_type) ELSE '' END,
        CASE WHEN p_filter IS NOT NULL THEN format('AND properties @> %L', p_filter::TEXT) ELSE '' END,
        p_order_by,
        p_limit
    ) INTO v_ids;

    IF v_ids IS NULL OR array_length(v_ids, 1) IS NULL THEN
        deleted_nodes := 0;
        deleted_edges := 0;
        remaining := 0;
        RETURN NEXT;
        RETURN;
    END IF;

    IF p_cascade THEN
        DELETE FROM pdb_edges WHERE from_node = ANY(v_ids) OR to_node = ANY(v_ids);
        GET DIAGNOSTICS v_del_edges = ROW_COUNT;
    END IF;

    DELETE FROM pdb_nodes WHERE node_id = ANY(v_ids);

    -- Count remaining
    EXECUTE format(
        'SELECT count(*) FROM pdb_nodes WHERE 1=1 %s %s',
        CASE WHEN p_node_type IS NOT NULL THEN format('AND node_type = %L', p_node_type) ELSE '' END,
        CASE WHEN p_filter IS NOT NULL THEN format('AND properties @> %L', p_filter::TEXT) ELSE '' END
    ) INTO v_remaining;

    deleted_nodes := array_length(v_ids, 1);
    deleted_edges := v_del_edges;
    remaining := v_remaining;
    RETURN NEXT;
END;
$$ LANGUAGE plpgsql;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_delete_nodes_limited(text, jsonb, integer, boolean, text) FROM PUBLIC;

COMMENT ON FUNCTION pdb_delete_nodes_limited(TEXT, JSONB, INTEGER, BOOLEAN, TEXT) IS
'Delete up to N nodes matching criteria, with cascade and remaining count. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';

-- ============================================================================

-- Atomic Property Operations (Redis-style)

-- ============================================================================

-- Atomic increment of a numeric property on a node
CREATE OR REPLACE FUNCTION pdb_node_incr(
    p_node_id BIGINT,
    p_key TEXT,
    p_delta NUMERIC DEFAULT 1
) RETURNS NUMERIC 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_new NUMERIC;
BEGIN
    UPDATE pdb_nodes
    SET properties = jsonb_set(
        properties,
        ARRAY[p_key],
        to_jsonb(COALESCE((properties->>p_key)::NUMERIC, 0) + p_delta)
    )
    WHERE node_id = p_node_id
    RETURNING (properties->>p_key)::NUMERIC INTO v_new;
    RETURN v_new;
END;
$$ LANGUAGE plpgsql;

-- Atomic set-if-not-exists (SETNX)
CREATE OR REPLACE FUNCTION pdb_node_setnx(
    p_node_id BIGINT,
    p_key TEXT,
    p_value JSONB
) RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_rows INTEGER;
BEGIN
    UPDATE pdb_nodes
    SET properties = properties || jsonb_build_object(p_key, p_value)
    WHERE node_id = p_node_id
      AND NOT (properties ? p_key);
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    RETURN v_rows > 0;
END;
$$ LANGUAGE plpgsql;

-- Atomic compare-and-swap (CAS)
CREATE OR REPLACE FUNCTION pdb_node_cas(
    p_node_id BIGINT,
    p_key TEXT,
    p_expected JSONB,
    p_new_value JSONB
) RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_rows INTEGER;
BEGIN
    UPDATE pdb_nodes
    SET properties = jsonb_set(properties, ARRAY[p_key], p_new_value)
    WHERE node_id = p_node_id
      AND properties->p_key = p_expected;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    RETURN v_rows > 0;
END;
$$ LANGUAGE plpgsql;

-- Atomic append to array property
CREATE OR REPLACE FUNCTION pdb_node_push(
    p_node_id BIGINT,
    p_key TEXT,
    p_value JSONB
) RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_arr JSONB;
BEGIN
    UPDATE pdb_nodes
    SET properties = jsonb_set(
        properties,
        ARRAY[p_key],
        COALESCE(properties->p_key, '[]'::jsonb) || jsonb_build_array(p_value)
    )
    WHERE node_id = p_node_id
    RETURNING properties->p_key INTO v_arr;
    RETURN v_arr;
END;
$$ LANGUAGE plpgsql;

-- Atomic pop from array property (removes last element)
CREATE OR REPLACE FUNCTION pdb_node_pop(
    p_node_id BIGINT,
    p_key TEXT
) RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_arr JSONB;
    v_popped JSONB;
    v_len INTEGER;
BEGIN
    SELECT properties->p_key INTO v_arr FROM pdb_nodes WHERE node_id = p_node_id;
    IF v_arr IS NULL OR jsonb_typeof(v_arr) != 'array' OR jsonb_array_length(v_arr) = 0 THEN
        RETURN NULL;
    END IF;
    v_len := jsonb_array_length(v_arr);
    v_popped := v_arr->(v_len - 1);
    UPDATE pdb_nodes
    SET properties = jsonb_set(properties, ARRAY[p_key], v_arr - (v_len - 1))
    WHERE node_id = p_node_id;
    RETURN v_arr->(v_len - 1);
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_node_incr(BIGINT, TEXT, NUMERIC) IS 'Atomic increment of a numeric node property (like Redis HINCRBY).';
COMMENT ON FUNCTION pdb_node_setnx(BIGINT, TEXT, JSONB) IS 'Set property only if it does not exist (like Redis HSETNX).';
COMMENT ON FUNCTION pdb_node_cas(BIGINT, TEXT, JSONB, JSONB) IS 'Compare-and-swap: update property only if current value matches expected.';
COMMENT ON FUNCTION pdb_node_push(BIGINT, TEXT, JSONB) IS 'Atomic append to an array property (like Redis RPUSH).';
COMMENT ON FUNCTION pdb_node_pop(BIGINT, TEXT) IS 'Atomic pop last element from an array property (like Redis RPOP).';

-- ============================================================================

-- Delete Vertex, Keep Edges (Orphan Edges)

-- ============================================================================

-- Detach node (remove all edges) without deleting the node
CREATE OR REPLACE FUNCTION pdb_detach_node(
    p_node_id BIGINT,
    p_edge_type TEXT DEFAULT NULL
) RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_count BIGINT;
BEGIN
    DELETE FROM pdb_edges
    WHERE (from_node = p_node_id OR to_node = p_node_id)
      AND (p_edge_type IS NULL OR edge_type = p_edge_type);
    GET DIAGNOSTICS v_count = ROW_COUNT;
    RETURN v_count;
END;
$$ LANGUAGE plpgsql;
COMMENT ON FUNCTION pdb_detach_node(BIGINT, TEXT) IS
'Remove all edges from a node without deleting it.';

-- ============================================================================

-- Boolean Write Results

-- ============================================================================

-- Create node only if it doesn't exist, return TRUE if created
CREATE OR REPLACE FUNCTION pdb_create_node_if_not_exists(
    p_node_id BIGINT,
    p_node_type TEXT,
    p_properties JSONB DEFAULT '{}'::jsonb
) RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_rows INTEGER;
    v_constraint TEXT;
BEGIN
    -- A node that is visible is skipped.  One a concurrent transaction
    -- inserts first raises the node key's unique violation, which counts as
    -- existing too (no ON CONFLICT: it needs a b-tree key, which the node
    -- table on the graph access method does not have).
    INSERT INTO pdb_nodes(node_id, node_type, properties, node_labels)
    SELECT p_node_id, p_node_type, p_properties, ARRAY[p_node_type]
    WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes WHERE node_id = p_node_id);
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    RETURN v_rows > 0;
EXCEPTION WHEN unique_violation THEN
    GET STACKED DIAGNOSTICS v_constraint = CONSTRAINT_NAME;
    IF v_constraint IS DISTINCT FROM 'pdb_nodes_pkey' THEN
        RAISE;
    END IF;
    RETURN FALSE;
END;
$$ LANGUAGE plpgsql;

-- Delete node if it exists, return TRUE if deleted
CREATE OR REPLACE FUNCTION pdb_delete_node_if_exists(
    p_node_id BIGINT
) RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_rows INTEGER;
BEGIN
    DELETE FROM pdb_edges WHERE from_node = p_node_id OR to_node = p_node_id;
    DELETE FROM pdb_nodes WHERE node_id = p_node_id;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    RETURN v_rows > 0;
END;
$$ LANGUAGE plpgsql;

-- Upsert a node, return TRUE if inserted, FALSE if updated
CREATE OR REPLACE FUNCTION pdb_upsert_node(
    p_node_id BIGINT,
    p_node_type TEXT,
    p_properties JSONB DEFAULT '{}'::jsonb
) RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_constraint TEXT;
BEGIN
    -- The node that exists is updated; otherwise it is inserted.  An insert
    -- of the same id by a concurrent transaction that commits first raises
    -- the node key's unique violation, and the second pass updates that
    -- node (no ON CONFLICT: it needs a b-tree key, which the node table on
    -- the graph access method does not have).
    FOR v_pass IN 1..2 LOOP
        UPDATE pdb_nodes
           SET node_type = p_node_type,
               properties = p_properties
         WHERE node_id = p_node_id;
        IF FOUND THEN
            RETURN FALSE;
        END IF;
        BEGIN
            INSERT INTO pdb_nodes(node_id, node_type, properties, node_labels)
            VALUES (p_node_id, p_node_type, p_properties, ARRAY[p_node_type]);
            RETURN TRUE;
        EXCEPTION WHEN unique_violation THEN
            GET STACKED DIAGNOSTICS v_constraint = CONSTRAINT_NAME;
            IF v_constraint IS DISTINCT FROM 'pdb_nodes_pkey' OR v_pass = 2 THEN
                RAISE;
            END IF;
        END;
    END LOOP;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_create_node_if_not_exists(BIGINT, TEXT, JSONB) IS 'Create node if not exists, return TRUE if created.';
COMMENT ON FUNCTION pdb_delete_node_if_exists(BIGINT) IS 'Delete node if exists, return TRUE if deleted.';
COMMENT ON FUNCTION pdb_upsert_node(BIGINT, TEXT, JSONB) IS 'Upsert node, return TRUE if inserted, FALSE if updated.';

-- ============================================================================

-- JSON Patch (RFC 6902) over a node's properties

-- ============================================================================

-- Apply a JSON Patch to a node's properties.  The patched document is
-- written as a property write: it must be a map; what changed goes through
-- apoc__crm_apply_props, so a value is checked, a top-level null removes
-- its key, and a write of one of the engine's own keys (pdb_engine_key:
-- the entity fields and the managed names) is refused.
CREATE OR REPLACE FUNCTION pdb_node_patch(
    p_node_id BIGINT,
    p_patch JSONB
) RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_props JSONB;
    v_patched JSONB;
    v_changes JSONB;
    v_result JSONB;
BEGIN
    PERFORM pdb_json_require(p_patch, 'array', 'p_patch');
    SELECT coalesce(properties, '{}'::jsonb) INTO v_props
      FROM pdb_nodes WHERE node_id = p_node_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Node % not found', p_node_id;
    END IF;

    v_patched := pdb_json_patch(v_props, p_patch);
    IF jsonb_typeof(v_patched) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'a node''s properties are a map, not %', coalesce(jsonb_typeof(v_patched), 'nothing')
            USING ERRCODE = 'datatype_mismatch';
    END IF;

    -- What the patch changed: a new or different value, or a removed key
    -- (null).
    SELECT coalesce(jsonb_object_agg(k, CASE WHEN v_patched ? k THEN v_patched -> k
                                             ELSE 'null'::jsonb END), '{}'::jsonb)
      INTO v_changes
      FROM (SELECT key AS k FROM jsonb_each(v_patched)
            UNION SELECT key FROM jsonb_each(v_props)) keys
     WHERE (v_props -> k) IS DISTINCT FROM (v_patched -> k);

    v_result := apoc__crm_apply_props(v_props, v_changes);
    UPDATE pdb_nodes SET properties = v_result, updated_at = now()
     WHERE node_id = p_node_id;
    RETURN v_result;
END;
$$ LANGUAGE plpgsql;
COMMENT ON FUNCTION pdb_node_patch(BIGINT, JSONB) IS 'Apply an RFC 6902 JSON Patch to a node''s properties as a property write: values checked, a top-level null removed, the engine''s own keys refused.';

-- ============================================================================

-- JSONB Insert Performance Optimization

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_fast_insert_nodes(
    p_node_type TEXT,
    p_properties_array JSONB
) RETURNS INTEGER 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_count INTEGER;
BEGIN
    PERFORM pdb_json_require(p_properties_array, 'array', 'p_properties_array');
    INSERT INTO pdb_nodes(node_id, node_type, properties, node_labels)
    SELECT pdb_next_node_id(), p_node_type, elem, ARRAY[p_node_type]
    FROM jsonb_array_elements(p_properties_array) elem;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    RETURN v_count;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_fast_insert_nodes(TEXT, JSONB) IS 'Fast set-based node insertion from JSONB array.';
