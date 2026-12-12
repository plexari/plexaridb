-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0
--
-- schema_info.sql -- Schema introspection: label and property summaries, label inheritance,
-- graph views and the schema-change preview.

-- ============================================================================

-- Vertex Label Inheritance

-- Type hierarchies for node labels (Animal→Mammal→Dog)
-- ============================================================================

CREATE TABLE IF NOT EXISTS pdb_label_hierarchy (
    id SERIAL PRIMARY KEY,
    child_label TEXT NOT NULL,
    parent_label TEXT NOT NULL,
    depth INT DEFAULT 1,
    created_at TIMESTAMPTZ DEFAULT now(),
    UNIQUE(child_label, parent_label)
);

-- ============================================================================

-- Auto-Refreshing Graph Views

-- Materialized views with tracking and refresh policies
-- ============================================================================

CREATE TABLE IF NOT EXISTS pdb_graph_views (
    id SERIAL PRIMARY KEY,
    view_name TEXT UNIQUE NOT NULL,
    query TEXT NOT NULL,
    refresh_interval INTERVAL DEFAULT '5 minutes',
    last_refreshed TIMESTAMPTZ,
    auto_refresh BOOLEAN DEFAULT FALSE,
    created_at TIMESTAMPTZ DEFAULT now()
);

CREATE OR REPLACE FUNCTION pdb_create_graph_view(
    p_name TEXT,
    p_query TEXT,
    p_refresh_interval INTERVAL DEFAULT '5 minutes',
    p_auto_refresh BOOLEAN DEFAULT FALSE
) RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_id INT;
BEGIN
    -- Create the materialized view
    EXECUTE format('CREATE MATERIALIZED VIEW IF NOT EXISTS %I AS %s', p_name, p_query);

    -- Register in tracking table
    INSERT INTO pdb_graph_views (view_name, query, refresh_interval, auto_refresh, last_refreshed)
    VALUES (p_name, p_query, p_refresh_interval, p_auto_refresh, now())
    ON CONFLICT (view_name) DO UPDATE SET
        query = EXCLUDED.query,
        refresh_interval = EXCLUDED.refresh_interval,
        auto_refresh = EXCLUDED.auto_refresh,
        last_refreshed = now()
    RETURNING id INTO v_id;

    RETURN jsonb_build_object('id', v_id, 'view', p_name, 'status', 'created');
END;
$$;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_create_graph_view(text, text, interval, boolean) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_list_graph_views()
RETURNS TABLE(view_name TEXT, auto_refresh BOOLEAN, refresh_interval INTERVAL, last_refreshed TIMESTAMPTZ, stale BOOLEAN)
LANGUAGE SQL STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT gv.view_name, gv.auto_refresh, gv.refresh_interval, gv.last_refreshed,
           (gv.last_refreshed IS NULL OR gv.last_refreshed + gv.refresh_interval < now()) AS stale
    FROM pdb_graph_views gv
    ORDER BY gv.view_name;
$$;

-- ============================================================================

-- Namespaced Properties

-- Access and manage nested/namespaced JSONB properties
-- ============================================================================

-- Comments
COMMENT ON FUNCTION pdb_create_graph_view(TEXT, TEXT, INTERVAL, BOOLEAN) IS
'Create a tracked materialized view with optional auto-refresh.

Examples:
  SELECT pdb_create_graph_view(''person_degrees'', ''SELECT node_id, count(*) FROM pdb_edges GROUP BY from_node'');
  SELECT pdb_create_graph_view(''active_users'', ''SELECT ...'', ''10 minutes'', true);

Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
COMMENT ON FUNCTION pdb_list_graph_views() IS 'List all tracked graph views with staleness info.';

-- ============================================================================

-- Schema Evolution (Rename Labels/Types/Properties)

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_schema_changes_preview(
    p_operation TEXT,
    p_old_value TEXT,
    p_new_value TEXT,
    p_table TEXT DEFAULT 'pdb_nodes'
) RETURNS JSONB
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_count BIGINT;
BEGIN
    IF p_operation = 'rename_label' THEN
        SELECT count(*) INTO v_count FROM pdb_nodes WHERE node_type = p_old_value;
    ELSIF p_operation = 'rename_edge_type' THEN
        SELECT count(*) INTO v_count FROM pdb_edges WHERE edge_type = p_old_value;
    ELSIF p_operation = 'rename_property' THEN
        EXECUTE format('SELECT count(*) FROM %I WHERE properties ? %L', p_table, p_old_value) INTO v_count;
    ELSE
        RAISE EXCEPTION 'Unknown operation: %', p_operation;
    END IF;

    RETURN jsonb_build_object('operation', p_operation, 'from', p_old_value, 'to', p_new_value, 'affected_rows', v_count);
END;
$$;
COMMENT ON FUNCTION pdb_schema_changes_preview(TEXT, TEXT, TEXT, TEXT) IS 'Preview affected rows for a schema change.';

-- Schema overview: all node and edge types with counts
CREATE OR REPLACE FUNCTION pdb_schema_overview()
RETURNS TABLE(entity_kind TEXT, entity_type TEXT, entity_count BIGINT, property_keys TEXT[]) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT 'node'::text AS entity_kind,
           n.node_type::text AS entity_type,
           count(*)::bigint AS entity_count,
           array_agg(DISTINCT k.key COLLATE "C" ORDER BY k.key COLLATE "C")::text[] AS property_keys
    FROM plexaridb._pdb_scope_nodes() n,
         jsonb_each(n.properties) k
    GROUP BY n.node_type
    UNION ALL
    SELECT 'edge'::text,
           e.edge_type::text,
           count(*)::bigint,
           array_agg(DISTINCT k.key COLLATE "C" ORDER BY k.key COLLATE "C")::text[]
    FROM plexaridb._pdb_scope_edges() e,
         jsonb_each(e.properties) k
    GROUP BY e.edge_type
    ORDER BY entity_kind, entity_type;
END;
$$ LANGUAGE plpgsql;
COMMENT ON FUNCTION pdb_schema_overview() IS 'Schema overview of all node and edge types.';

-- ============================================================================

-- Label Inheritance / EXTENDS

-- ============================================================================

-- Uses existing pdb_label_hierarchy table (child_label, parent_label, depth)

-- Define a label inheritance relationship
CREATE OR REPLACE FUNCTION pdb_label_extends(
    p_child TEXT,
    p_parent TEXT
) RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    INSERT INTO pdb_label_hierarchy(child_label, parent_label)
    VALUES (p_child, p_parent)
    ON CONFLICT DO NOTHING;
    RETURN TRUE;
END;
$$ LANGUAGE plpgsql;

-- List label hierarchy
CREATE OR REPLACE FUNCTION pdb_label_hierarchy_view()
RETURNS TABLE(child_type TEXT, parent_type TEXT, depth INTEGER) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    WITH RECURSIVE tree AS (
        SELECT h.child_label AS child_type, h.parent_label AS parent_type, 1 AS depth
        FROM pdb_label_hierarchy h
        UNION ALL
        SELECT h.child_label, t.parent_type, t.depth + 1
        FROM pdb_label_hierarchy h
        JOIN tree t ON h.parent_label = t.child_type
    )
    SELECT DISTINCT t.child_type, t.parent_type, t.depth
    FROM tree t
    ORDER BY t.depth, t.parent_type, t.child_type;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_label_extends(TEXT, TEXT) IS 'Define label inheritance (child EXTENDS parent).';
COMMENT ON FUNCTION pdb_label_hierarchy_view() IS 'List complete label inheritance tree.';

-- ============================================================================

-- Schema Introspection for Text-to-SQL/Cypher

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_schema_summary()
RETURNS TABLE(entity TEXT, entity_type TEXT, count BIGINT, sample_properties TEXT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT
        n.node_type::text AS entity,
        'node'::text AS entity_type,
        count(*)::bigint AS count,
        left(string_agg(DISTINCT k, ', ' ORDER BY k), 200) AS sample_properties
    FROM plexaridb._pdb_scope_nodes() n, jsonb_object_keys(n.properties) k
    GROUP BY n.node_type
    UNION ALL
    SELECT
        e.edge_type::text AS entity,
        'edge'::text AS entity_type,
        count(*)::bigint AS count,
        left(string_agg(DISTINCT k, ', ' ORDER BY k), 200) AS sample_properties
    FROM plexaridb._pdb_scope_edges() e, jsonb_object_keys(e.properties) k
    GROUP BY e.edge_type
    ORDER BY entity_type, count DESC;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_schema_json()
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_nodes JSONB;
    v_edges JSONB;
BEGIN
    SELECT jsonb_agg(jsonb_build_object('type', node_type, 'count', cnt, 'properties', props))
    INTO v_nodes
    FROM (
        SELECT node_type, count(*) AS cnt, jsonb_agg(DISTINCT k) AS props
        FROM plexaridb._pdb_scope_nodes(), jsonb_object_keys(properties) k
        GROUP BY node_type
    ) t;
    SELECT jsonb_agg(jsonb_build_object('type', edge_type, 'count', cnt))
    INTO v_edges
    FROM (SELECT edge_type, count(*) AS cnt FROM plexaridb._pdb_scope_edges() GROUP BY edge_type) t;
    RETURN jsonb_build_object('nodes', COALESCE(v_nodes, '[]'::jsonb), 'edges', COALESCE(v_edges, '[]'::jsonb));
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_schema_summary() IS 'Summarize graph schema with node/edge types and properties.';
COMMENT ON FUNCTION pdb_schema_json() IS 'Get graph schema as JSON for API consumption.';

-- =============================================================================
-- Schema introspection functions
-- =============================================================================

-- Detect property types across all nodes and edges
CREATE OR REPLACE FUNCTION pdb_schema_property_types()
RETURNS TABLE(
    entity_kind TEXT,
    entity_label TEXT,
    property_key TEXT,
    property_type TEXT,
    distinct_count BIGINT,
    null_count BIGINT,
    sample_values JSONB
) LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    -- Node properties
    SELECT
        'node'::TEXT AS entity_kind,
        n.node_type::TEXT AS entity_label,
        k.key::TEXT AS property_key,
        CASE
            WHEN jsonb_typeof(n.properties->k.key) = 'number' THEN
                CASE WHEN (n.properties->>k.key) ~ '^\d+$' THEN 'integer' ELSE 'float' END
            WHEN jsonb_typeof(n.properties->k.key) = 'string' THEN 'string'
            WHEN jsonb_typeof(n.properties->k.key) = 'boolean' THEN 'boolean'
            WHEN jsonb_typeof(n.properties->k.key) = 'array' THEN 'array'
            WHEN jsonb_typeof(n.properties->k.key) = 'object' THEN 'object'
            ELSE 'null'
        END::TEXT AS property_type,
        COUNT(DISTINCT n.properties->>k.key)::BIGINT AS distinct_count,
        COUNT(*) FILTER (WHERE n.properties->k.key IS NULL)::BIGINT AS null_count,
        jsonb_agg(DISTINCT n.properties->k.key) FILTER (WHERE n.properties->k.key IS NOT NULL)::JSONB AS sample_values
    FROM plexaridb._pdb_scope_nodes() n,
         LATERAL jsonb_object_keys(n.properties) k(key)
    GROUP BY n.node_type, k.key,
        CASE
            WHEN jsonb_typeof(n.properties->k.key) = 'number' THEN
                CASE WHEN (n.properties->>k.key) ~ '^\d+$' THEN 'integer' ELSE 'float' END
            WHEN jsonb_typeof(n.properties->k.key) = 'string' THEN 'string'
            WHEN jsonb_typeof(n.properties->k.key) = 'boolean' THEN 'boolean'
            WHEN jsonb_typeof(n.properties->k.key) = 'array' THEN 'array'
            WHEN jsonb_typeof(n.properties->k.key) = 'object' THEN 'object'
            ELSE 'null'
        END

    UNION ALL

    -- Edge properties
    SELECT
        'edge'::TEXT,
        e.edge_type::TEXT,
        k.key::TEXT,
        CASE
            WHEN jsonb_typeof(e.properties->k.key) = 'number' THEN
                CASE WHEN (e.properties->>k.key) ~ '^\d+$' THEN 'integer' ELSE 'float' END
            WHEN jsonb_typeof(e.properties->k.key) = 'string' THEN 'string'
            WHEN jsonb_typeof(e.properties->k.key) = 'boolean' THEN 'boolean'
            WHEN jsonb_typeof(e.properties->k.key) = 'array' THEN 'array'
            ELSE 'null'
        END::TEXT,
        COUNT(DISTINCT e.properties->>k.key)::BIGINT,
        COUNT(*) FILTER (WHERE e.properties->k.key IS NULL)::BIGINT,
        jsonb_agg(DISTINCT e.properties->k.key) FILTER (WHERE e.properties->k.key IS NOT NULL)::JSONB
    FROM plexaridb._pdb_scope_edges() e,
         LATERAL jsonb_object_keys(e.properties) k(key)
    WHERE e.properties != '{}'::jsonb
    GROUP BY e.edge_type, k.key,
        CASE
            WHEN jsonb_typeof(e.properties->k.key) = 'number' THEN
                CASE WHEN (e.properties->>k.key) ~ '^\d+$' THEN 'integer' ELSE 'float' END
            WHEN jsonb_typeof(e.properties->k.key) = 'string' THEN 'string'
            WHEN jsonb_typeof(e.properties->k.key) = 'boolean' THEN 'boolean'
            WHEN jsonb_typeof(e.properties->k.key) = 'array' THEN 'array'
            ELSE 'null'
        END

    ORDER BY entity_kind, entity_label, property_key;
END;
$$;

-- Full graph schema as JSON
CREATE OR REPLACE FUNCTION pdb_graph_schema()
RETURNS JSONB LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result JSONB;
BEGIN
    SELECT jsonb_build_object(
        'node_labels', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'label', nl.node_type,
                'count', nl.cnt,
                'properties', COALESCE(nl.props, '[]'::jsonb)
            ))
            FROM (
                SELECT n.node_type, COUNT(*) AS cnt,
                    jsonb_agg(DISTINCT jsonb_build_object(
                        'key', spt.property_key,
                        'type', spt.property_type
                    )) AS props
                FROM plexaridb._pdb_scope_nodes() n
                LEFT JOIN pdb_schema_property_types() spt
                    ON spt.entity_label = n.node_type AND spt.entity_kind = 'node'
                GROUP BY n.node_type
            ) nl
        ), '[]'::jsonb),
        'edge_types', COALESCE((
            SELECT jsonb_agg(DISTINCT e.edge_type)
            FROM plexaridb._pdb_scope_edges() e
        ), '[]'::jsonb),
        'relationships', COALESCE((
            SELECT jsonb_agg(DISTINCT jsonb_build_object(
                'edge', e.edge_type,
                'source', fn.node_type,
                'target', tn.node_type
            ))
            FROM plexaridb._pdb_scope_edges() e
            JOIN plexaridb._pdb_scope_nodes() fn ON fn.node_id = e.from_node
            JOIN plexaridb._pdb_scope_nodes() tn ON tn.node_id = e.to_node
        ), '[]'::jsonb)
    ) INTO v_result;
    RETURN v_result;
END;
$$;
