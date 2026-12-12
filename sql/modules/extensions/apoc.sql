-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- APOC Compatibility Procedures
-- ============================================================================
-- These functions implement Neo4j APOC procedures so that Cypher CALL/YIELD
-- works seamlessly: CALL apoc.x.y(...) maps to SELECT * FROM apoc_x_y(...)

-- ---------- apoc.convert ----------

/*
 * apoc.convert.toTree (apoc_convert_totree) is defined in
 * sql/extension/007_apoc.sql, which documents it.
 */
-- ============================================================================
-- APOC-style virtual graph elements that exist only in query results.
-- Virtual nodes/edges are not persisted — they are transient JSONB objects
-- useful for graph manipulation, projection, and visualization.
-- ============================================================================

-- Sequence for virtual node IDs (negative to avoid collision with real nodes)
CREATE SEQUENCE IF NOT EXISTS pdb_virtual_id_seq START WITH -1 INCREMENT BY -1;

-- Create a virtual node (not persisted)
CREATE OR REPLACE FUNCTION apoc_create_vnode(
    labels TEXT[],
    properties JSONB DEFAULT '{}'::jsonb
) RETURNS JSONB
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    vid BIGINT;
BEGIN
    vid := nextval('pdb_virtual_id_seq');
    RETURN jsonb_build_object(
        '_virtual', true,
        'id', vid,
        'labels', to_jsonb(labels),
        'properties', properties
    );
END;
$$;

COMMENT ON FUNCTION apoc_create_vnode(TEXT[], JSONB) IS
'Create a virtual node (APOC-style). Returns a JSONB object, not persisted.

Parameters:
  labels: Array of labels for the virtual node
  properties: JSONB properties (default empty)

Returns: JSONB with _virtual=true, id (negative), labels, properties

Examples:
  SELECT apoc_create_vnode(ARRAY[''Person''], ''{"name": "Alice"}''::jsonb);
  SELECT apoc_create_vnode(ARRAY[''City'', ''Location'']);
';

-- Create a virtual edge (not persisted)
CREATE OR REPLACE FUNCTION apoc_create_vedge(
    from_node JSONB,
    rel_type TEXT,
    to_node JSONB,
    properties JSONB DEFAULT '{}'::jsonb
) RETURNS JSONB
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    vid BIGINT;
    from_id BIGINT;
    to_id BIGINT;
BEGIN
    vid := nextval('pdb_virtual_id_seq');

    -- Accept virtual nodes (JSONB with 'id') or plain integer IDs
    IF from_node ? 'id' THEN
        from_id := (from_node->>'id')::BIGINT;
    ELSE
        from_id := from_node::TEXT::BIGINT;
    END IF;

    IF to_node ? 'id' THEN
        to_id := (to_node->>'id')::BIGINT;
    ELSE
        to_id := to_node::TEXT::BIGINT;
    END IF;

    RETURN jsonb_build_object(
        '_virtual', true,
        'id', vid,
        'type', rel_type,
        'from', from_id,
        'to', to_id,
        'properties', properties
    );
END;
$$;

COMMENT ON FUNCTION apoc_create_vedge(JSONB, TEXT, JSONB, JSONB) IS
'Create a virtual edge (APOC-style). Returns a JSONB object, not persisted.

Parameters:
  from_node: Source node (virtual JSONB or {"id": N})
  rel_type: Relationship type
  to_node: Target node (virtual JSONB or {"id": N})
  properties: JSONB properties (default empty)

Returns: JSONB with _virtual=true, id, type, from, to, properties

Examples:
  SELECT apoc_create_vedge(
    apoc_create_vnode(ARRAY[''Person''], ''{"name": "Alice"}''::jsonb),
    ''KNOWS'',
    apoc_create_vnode(ARRAY[''Person''], ''{"name": "Bob"}''::jsonb)
  );
';

-- Create virtual node from an existing real node
CREATE OR REPLACE FUNCTION apoc_create_vnode_from(
    real_node_id BIGINT,
    extra_labels TEXT[] DEFAULT NULL,
    extra_properties JSONB DEFAULT NULL
) RETURNS JSONB
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    result JSONB;
    n_labels TEXT[];
    n_props JSONB;
BEGIN
    SELECT node_labels, properties INTO n_labels, n_props
    FROM pdb_nodes WHERE node_id = real_node_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Node % not found', real_node_id;
    END IF;

    IF extra_labels IS NOT NULL THEN
        n_labels := n_labels || extra_labels;
    END IF;

    IF extra_properties IS NOT NULL THEN
        n_props := n_props || extra_properties;
    END IF;

    RETURN jsonb_build_object(
        '_virtual', true,
        'id', real_node_id,
        'labels', to_jsonb(n_labels),
        'properties', n_props,
        '_real_id', real_node_id
    );
END;
$$;

COMMENT ON FUNCTION apoc_create_vnode_from(BIGINT, TEXT[], JSONB) IS
'Create a virtual node from an existing real node, optionally adding labels/properties.

Examples:
  SELECT apoc_create_vnode_from(42);
  SELECT apoc_create_vnode_from(42, ARRAY[''VIP''], ''{"tier": "gold"}''::jsonb);
';

-- Collapse multiple nodes into a single virtual node.  VOLATILE: it
-- advances pdb_virtual_id_seq (a virtual id, not a graph write).
CREATE OR REPLACE FUNCTION apoc_collapse_nodes(
    p_node_ids BIGINT[],
    p_label TEXT DEFAULT 'Collapsed',
    p_properties JSONB DEFAULT '{}'::jsonb
) RETURNS JSONB
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    vid BIGINT;
    n_count INTEGER;
    all_labels TEXT[];
    merged_props JSONB := '{}';
    rec RECORD;
BEGIN
    n_count := array_length(p_node_ids, 1);
    IF n_count IS NULL OR n_count = 0 THEN
        RAISE EXCEPTION 'node_ids must not be empty';
    END IF;

    vid := nextval('pdb_virtual_id_seq');

    -- Collect all labels from collapsed nodes
    SELECT array_agg(DISTINCT lbl) INTO all_labels
    FROM (
        SELECT unnest(n.node_labels) AS lbl
        FROM pdb_nodes n
        WHERE n.node_id = ANY(p_node_ids)
    ) sub;

    -- Merge properties from all nodes (last wins on conflicts)
    FOR rec IN
        SELECT n.properties AS p FROM pdb_nodes n WHERE n.node_id = ANY(p_node_ids)
    LOOP
        merged_props := merged_props || rec.p;
    END LOOP;

    -- Override with explicit properties
    merged_props := merged_props || p_properties;

    RETURN jsonb_build_object(
        '_virtual', true,
        'id', vid,
        'labels', to_jsonb(ARRAY[p_label] || COALESCE(all_labels, ARRAY[]::TEXT[])),
        'properties', merged_props || jsonb_build_object(
            '_collapsed_count', n_count,
            '_collapsed_ids', to_jsonb(p_node_ids)
        )
    );
END;
$$;

COMMENT ON FUNCTION apoc_collapse_nodes(BIGINT[], TEXT, JSONB) IS
'Collapse multiple real nodes into a single virtual node.

Merges labels and properties from all source nodes. The resulting virtual
node contains _collapsed_count and _collapsed_ids in its properties.

Parameters:
  node_ids: Array of node IDs to collapse
  label: Label for the collapsed node (default ''Collapsed'')
  properties: Additional properties to set

Examples:
  SELECT apoc_collapse_nodes(ARRAY[1, 2, 3]::BIGINT[], ''SuperNode'');
';

-- Create a virtual subgraph projection
CREATE OR REPLACE FUNCTION apoc_virtual_subgraph(
    node_ids BIGINT[],
    rel_types TEXT[] DEFAULT NULL
) RETURNS TABLE (element_type TEXT, element JSONB)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- Return virtual nodes
    RETURN QUERY
    SELECT 'node'::TEXT,
           jsonb_build_object(
               '_virtual', true,
               'id', n.node_id,
               'labels', to_jsonb(n.node_labels),
               'properties', n.properties,
               '_real_id', n.node_id
           )
    FROM pdb_nodes n
    WHERE n.node_id = ANY(node_ids);

    -- Return virtual edges between selected nodes
    RETURN QUERY
    SELECT 'edge'::TEXT,
           jsonb_build_object(
               '_virtual', true,
               'id', e.edge_id,
               'type', e.edge_type,
               'from', e.from_node,
               'to', e.to_node,
               'properties', e.properties,
               'weight', _pdb_float_jsonb(e.weight),
               '_real_id', e.edge_id
           )
    FROM apoc__graph_edges e
    WHERE e.from_node = ANY(node_ids)
      AND e.to_node = ANY(node_ids)
      AND (rel_types IS NULL OR e.edge_type = ANY(rel_types));
END;
$$;

COMMENT ON FUNCTION apoc_virtual_subgraph(BIGINT[], TEXT[]) IS
'Create a virtual subgraph projection from existing nodes.

Returns virtual copies of specified nodes and all edges between them.
Optionally filter edges by relationship type.

Parameters:
  node_ids: Array of node IDs to include
  rel_types: Optional filter for edge types (NULL = all types)

Returns: Table (element_type, element JSONB)

Examples:
  SELECT * FROM apoc_virtual_subgraph(ARRAY[1, 2, 3]::BIGINT[]);
  SELECT * FROM apoc_virtual_subgraph(ARRAY[1, 2, 3]::BIGINT[], ARRAY[''KNOWS'']);
';
