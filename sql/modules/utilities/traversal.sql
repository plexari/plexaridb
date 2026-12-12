-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0
--
-- traversal.sql -- Traversal and sampling helpers: directed and undirected neighbours,
-- paths, IDDFS, sampling, generators, union-find, reverse edges, sorting
-- and pagination of node sets.

-- ============================================================================

-- FullCount Pagination

-- Return total count alongside paginated results in a single pass
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_paginate(
    p_query TEXT,
    p_offset INT DEFAULT 0,
    p_limit INT DEFAULT 25
)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_total BIGINT;
    v_rows JSONB;
BEGIN
    -- Get total count
    EXECUTE format('SELECT count(*) FROM (%s) _count_sub', p_query) INTO v_total;

    -- Get paginated rows
    EXECUTE format(
        'SELECT COALESCE(jsonb_agg(_pdb_row_jsonb(sub)), ''[]''::jsonb)
         FROM (SELECT * FROM (%s) _page_sub OFFSET $1 LIMIT $2) sub',
        p_query
    ) USING p_offset, p_limit INTO v_rows;

    RETURN jsonb_build_object(
        'data', v_rows,
        'total', v_total,
        'offset', p_offset,
        'limit', p_limit,
        'has_more', (p_offset + p_limit) < v_total,
        'page', (p_offset / GREATEST(p_limit, 1)) + 1,
        'total_pages', CEIL(v_total::numeric / GREATEST(p_limit, 1))::int
    );
END;
$$;

COMMENT ON FUNCTION pdb_paginate(TEXT, INT, INT) IS
'Return paginated results with total count in a single call (fullCount pattern).

Parameters:
  p_query: SQL query to paginate
  p_offset: Number of rows to skip (default: 0)
  p_limit: Maximum rows per page (default: 25)

Returns JSONB with data array, total count, pagination metadata, has_more flag.

Examples:
  SELECT pdb_paginate(''SELECT node_id, properties FROM pdb_nodes'');
  SELECT pdb_paginate(''SELECT node_id, properties FROM pdb_nodes WHERE ''''Person'''' = ANY(node_labels)'', 25, 25);

Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_paginate(text, integer, integer) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_paginate_cursor(
    p_query TEXT,
    p_cursor_col TEXT DEFAULT 'id',
    p_after TEXT DEFAULT NULL,
    p_limit INT DEFAULT 25,
    p_direction TEXT DEFAULT 'ASC'
)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_rows JSONB;
    v_count BIGINT;
    v_last_cursor TEXT;
    v_where TEXT := '';
BEGIN
    -- ASC or DESC in any letter case; NULL is ASC.  The keyword reaches the
    -- statement text only once checked against the list.
    p_direction := pdb_sql_keyword(coalesce(p_direction, 'ASC'), ARRAY['ASC', 'DESC']);
    IF p_after IS NOT NULL THEN
        IF p_direction = 'DESC' THEN
            v_where := format(' AND %I < %L', p_cursor_col, p_after);
        ELSE
            v_where := format(' AND %I > %L', p_cursor_col, p_after);
        END IF;
    END IF;

    EXECUTE format(
        'SELECT COALESCE(jsonb_agg(_pdb_row_jsonb(sub)), ''[]''::jsonb)
         FROM (SELECT * FROM (%s) _cur WHERE true %s ORDER BY %I %s LIMIT $1) sub',
        p_query, v_where, p_cursor_col, p_direction
    ) USING p_limit + 1 INTO v_rows;

    v_count := jsonb_array_length(v_rows);

    -- Detect has_more and trim extra row
    IF v_count > p_limit THEN
        -- Remove last element by rebuilding array without it
        v_rows := (SELECT COALESCE(jsonb_agg(elem), '[]'::jsonb)
                   FROM jsonb_array_elements(v_rows) WITH ORDINALITY AS t(elem, idx)
                   WHERE t.idx <= p_limit);
        v_count := p_limit;
        v_last_cursor := v_rows -> (v_count::int - 1) ->> p_cursor_col;
        RETURN jsonb_build_object(
            'data', v_rows,
            'count', v_count,
            'cursor', v_last_cursor,
            'has_more', true
        );
    END IF;

    -- Get last cursor value
    IF v_count > 0 THEN
        v_last_cursor := v_rows -> (v_count::int - 1) ->> p_cursor_col;
    END IF;

    RETURN jsonb_build_object(
        'data', v_rows,
        'count', v_count,
        'cursor', v_last_cursor,
        'has_more', false
    );
EXCEPTION
    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
    WHEN OTHERS THEN
    RETURN jsonb_build_object('success', false, 'error', SQLERRM);
END;
$$;

COMMENT ON FUNCTION pdb_paginate_cursor(TEXT, TEXT, TEXT, INT, TEXT) IS
'Cursor-based pagination for efficient deep paging.

Parameters:
  p_query: SQL query to paginate
  p_cursor_col: Column to use as cursor (default: id)
  p_after: Cursor value to start after (NULL for first page)
  p_limit: Maximum rows per page (default: 25)
  p_direction: Sort direction ASC or DESC, in any letter case (default: ASC; NULL is the default); any other value is an error, returned as {"success": false, "error": ...} like the function''s other errors

Examples:
  SELECT pdb_paginate_cursor(''SELECT * FROM customers'');
  SELECT pdb_paginate_cursor(''SELECT node_id, properties FROM pdb_nodes'', ''node_id'', ''100'', 25);

Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_paginate_cursor(text, text, text, integer, text) FROM PUBLIC;

-- ============================================================================

-- Multi-Source Graph Walking

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_multi_source_bfs(p_start_ids BIGINT[], p_max_depth INT DEFAULT 3, p_edge_type TEXT DEFAULT NULL)
RETURNS TABLE(source_id BIGINT, node_id BIGINT, depth INT, path BIGINT[])
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    WITH RECURSIVE bfs AS (
        SELECT s.id AS source_id, s.id AS node_id, 0 AS depth, ARRAY[s.id] AS path
        FROM unnest(p_start_ids) AS s(id)
        UNION ALL
        SELECT b.source_id,
            CASE WHEN e.from_node = b.node_id THEN e.to_node ELSE e.from_node END AS node_id,
            b.depth + 1,
            b.path || CASE WHEN e.from_node = b.node_id THEN e.to_node ELSE e.from_node END
        FROM bfs b
        JOIN plexaridb._pdb_scope_edges() e ON (e.from_node = b.node_id OR e.to_node = b.node_id)
            AND (p_edge_type IS NULL OR e.edge_type = p_edge_type)
        WHERE b.depth < p_max_depth
            AND NOT (CASE WHEN e.from_node = b.node_id THEN e.to_node ELSE e.from_node END) = ANY(b.path)
    )
    SELECT DISTINCT ON (bfs.source_id, bfs.node_id)
        bfs.source_id, bfs.node_id, bfs.depth, bfs.path
    FROM bfs
    ORDER BY bfs.source_id, bfs.node_id, bfs.depth;
END;
$$;

COMMENT ON FUNCTION pdb_multi_source_bfs(BIGINT[], INT, TEXT) IS
'BFS traversal from multiple seed nodes simultaneously.

Examples:
  SELECT * FROM pdb_multi_source_bfs(ARRAY[1, 2, 3], 3);
  SELECT * FROM pdb_multi_source_bfs(ARRAY[1, 2], 2, ''KNOWS'');
';

-- ============================================================================

-- All Simple Paths Between Two Nodes

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_all_simple_paths(p_start BIGINT, p_end BIGINT, p_max_depth INT DEFAULT 5, p_edge_type TEXT DEFAULT NULL)
RETURNS TABLE(path BIGINT[], depth INT, edge_types TEXT[])
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    WITH RECURSIVE paths AS (
        SELECT ARRAY[p_start] AS path, 0 AS depth, ARRAY[]::TEXT[] AS edge_types
        UNION ALL
        SELECT p.path || CASE WHEN e.from_node = p.path[array_length(p.path,1)] THEN e.to_node ELSE e.from_node END,
            p.depth + 1,
            p.edge_types || e.edge_type
        FROM paths p
        JOIN plexaridb._pdb_scope_edges() e ON (e.from_node = p.path[array_length(p.path,1)] OR e.to_node = p.path[array_length(p.path,1)])
            AND (p_edge_type IS NULL OR e.edge_type = p_edge_type)
        WHERE p.depth < p_max_depth
            AND NOT (CASE WHEN e.from_node = p.path[array_length(p.path,1)] THEN e.to_node ELSE e.from_node END) = ANY(p.path)
    )
    SELECT p.path, p.depth, p.edge_types
    FROM paths p
    WHERE p.path[array_length(p.path,1)] = p_end
      AND p.depth > 0
    ORDER BY p.depth, p.path;
END;
$$;

COMMENT ON FUNCTION pdb_all_simple_paths(BIGINT, BIGINT, INT, TEXT) IS
'Find all simple (non-repeating) paths between two nodes.

Examples:
  SELECT * FROM pdb_all_simple_paths(1, 10, 4);
  SELECT * FROM pdb_all_simple_paths(1, 10, 3, ''KNOWS'');
';

-- ============================================================================

-- Probability-Based Sampling

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_weighted_sample_neighbors(p_node_id BIGINT, p_count INT DEFAULT 5, p_weight_property TEXT DEFAULT 'weight', p_edge_type TEXT DEFAULT NULL)
RETURNS TABLE(neighbor_id BIGINT, neighbor_type TEXT, edge_weight FLOAT, etype TEXT)
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT
        CASE WHEN e.from_node = p_node_id THEN e.to_node ELSE e.from_node END,
        n.node_type,
        COALESCE(e.weight, (e.properties->>p_weight_property)::FLOAT, 1.0)::FLOAT,
        e.edge_type
    FROM plexaridb._pdb_scope_edges() e
    JOIN plexaridb._pdb_scope_nodes() n ON n.node_id = CASE WHEN e.from_node = p_node_id THEN e.to_node ELSE e.from_node END
    WHERE (e.from_node = p_node_id OR e.to_node = p_node_id)
        AND (p_edge_type IS NULL OR e.edge_type = p_edge_type)
    ORDER BY random() * (1.0 / GREATEST(COALESCE(e.weight, (e.properties->>p_weight_property)::FLOAT, 1.0), 0.001))
    LIMIT p_count;
END;
$$;

-- Named apart from pdb_sample_nodes(INTEGER, TEXT, INTEGER), defined in
-- this file: the two take opposite units (a fraction vs N rows) and return
-- different shapes.  Under one name, pdb_sample_nodes(5) would mean "5 rows"
-- and pdb_sample_nodes(0.1) "10% of the table", both resolving without
-- error.
CREATE OR REPLACE FUNCTION pdb_sample_nodes_fraction(p_fraction FLOAT DEFAULT 0.1, p_node_type TEXT DEFAULT NULL, p_method TEXT DEFAULT 'random')
RETURNS TABLE(node_id BIGINT, node_type TEXT, properties JSONB)
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_method = 'random' THEN
        RETURN QUERY
        SELECT n.node_id, n.node_type, n.properties
        FROM pdb_nodes n
        WHERE (p_node_type IS NULL OR n.node_type = p_node_type)
            AND random() < p_fraction
        ORDER BY random();
    ELSIF p_method = 'systematic' THEN
        RETURN QUERY
        SELECT n.node_id, n.node_type, n.properties
        FROM pdb_nodes n
        WHERE (p_node_type IS NULL OR n.node_type = p_node_type)
        ORDER BY n.node_id
        LIMIT (SELECT ceil(count(*) * p_fraction) FROM pdb_nodes qs WHERE (p_node_type IS NULL OR qs.node_type = p_node_type));
    ELSIF p_method = 'stratified' THEN
        RETURN QUERY
        SELECT n.node_id, n.node_type, n.properties
        FROM (
            SELECT *, row_number() OVER (PARTITION BY n2.node_type ORDER BY random()) AS rn,
                ceil(count(*) OVER (PARTITION BY n2.node_type) * p_fraction) AS keep
            FROM pdb_nodes n2
            WHERE (p_node_type IS NULL OR n2.node_type = p_node_type)
        ) n
        WHERE n.rn <= n.keep;
    END IF;
END;
$$;

COMMENT ON FUNCTION pdb_weighted_sample_neighbors(BIGINT, INT, TEXT, TEXT) IS
'Sample neighbors with probability proportional to edge weight.

Examples:
  SELECT * FROM pdb_weighted_sample_neighbors(1, 3);
  SELECT * FROM pdb_weighted_sample_neighbors(1, 5, ''importance'', ''KNOWS'');
';

COMMENT ON FUNCTION pdb_sample_nodes_fraction(FLOAT, TEXT, TEXT) IS
'Sample a FRACTION of nodes using random, systematic, or stratified methods.
Returns approximately p_fraction * |nodes| rows.  For a fixed N-rows
sample instead, use pdb_sample_nodes(p_n INTEGER, ...).

Examples:
  SELECT * FROM pdb_sample_nodes_fraction(0.1);
  SELECT * FROM pdb_sample_nodes_fraction(0.05, ''Person'', ''stratified'');
';

-- ============================================================================

-- Lowest Common Ancestor

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_lowest_common_ancestor(p_node_a BIGINT, p_node_b BIGINT, p_edge_type TEXT DEFAULT NULL, p_max_depth INT DEFAULT 10)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_ancestors_a BIGINT[];
    v_ancestors_b BIGINT[];
    v_lca BIGINT;
    v_depth_a INT;
    v_depth_b INT;
BEGIN
    -- Get ancestors of A (following incoming edges = going UP the tree)
    WITH RECURSIVE anc AS (
        SELECT p_node_a AS node_id, 0 AS depth, ARRAY[p_node_a] AS path
        UNION ALL
        SELECT e.from_node, a.depth + 1, a.path || e.from_node
        FROM anc a
        JOIN plexaridb._pdb_scope_edges() e ON e.to_node = a.node_id
            AND (p_edge_type IS NULL OR e.edge_type = p_edge_type)
        WHERE a.depth < p_max_depth
            AND NOT e.from_node = ANY(a.path)
    )
    SELECT array_agg(node_id ORDER BY depth) INTO v_ancestors_a FROM anc;

    -- Get ancestors of B
    WITH RECURSIVE anc AS (
        SELECT p_node_b AS node_id, 0 AS depth, ARRAY[p_node_b] AS path
        UNION ALL
        SELECT e.from_node, a.depth + 1, a.path || e.from_node
        FROM anc a
        JOIN plexaridb._pdb_scope_edges() e ON e.to_node = a.node_id
            AND (p_edge_type IS NULL OR e.edge_type = p_edge_type)
        WHERE a.depth < p_max_depth
            AND NOT e.from_node = ANY(a.path)
    )
    SELECT array_agg(node_id ORDER BY depth) INTO v_ancestors_b FROM anc;

    -- Find first common ancestor
    IF v_ancestors_a IS NULL OR v_ancestors_b IS NULL THEN
        RETURN jsonb_build_object('found', false, 'error', 'no ancestors found');
    END IF;

    FOR i IN 1..array_length(v_ancestors_a, 1) LOOP
        IF v_ancestors_a[i] = ANY(v_ancestors_b) THEN
            v_lca := v_ancestors_a[i];
            v_depth_a := i - 1;
            -- Find depth in B
            FOR j IN 1..array_length(v_ancestors_b, 1) LOOP
                IF v_ancestors_b[j] = v_lca THEN
                    v_depth_b := j - 1;
                    EXIT;
                END IF;
            END LOOP;
            EXIT;
        END IF;
    END LOOP;

    IF v_lca IS NULL THEN
        RETURN jsonb_build_object('found', false, 'node_a', p_node_a, 'node_b', p_node_b);
    END IF;

    RETURN jsonb_build_object('found', true, 'lca', v_lca,
        'depth_from_a', v_depth_a, 'depth_from_b', v_depth_b,
        'node_a', p_node_a, 'node_b', p_node_b);
END;
$$;

COMMENT ON FUNCTION pdb_lowest_common_ancestor(BIGINT, BIGINT, TEXT, INT) IS
'Find the lowest common ancestor of two nodes in a DAG/tree.

Examples:
  SELECT pdb_lowest_common_ancestor(5, 8);
  SELECT pdb_lowest_common_ancestor(5, 8, ''CHILD_OF'');
';

-- ============================================================================
-- Edge Direction Indicator

-- Add direction information to traversal results
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_neighbors_with_direction(
    p_node_id BIGINT,
    p_edge_type TEXT DEFAULT NULL
) RETURNS TABLE(
    neighbor_id BIGINT,
    edge_id BIGINT,
    edge_type TEXT,
    direction TEXT,
    properties JSONB
)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT
        e.to_node AS neighbor_id,
        e.edge_id,
        e.edge_type,
        'outgoing'::TEXT AS direction,
        e.properties
    FROM plexaridb._pdb_scope_edges() e
    WHERE e.from_node = p_node_id
      AND (p_edge_type IS NULL OR e.edge_type = p_edge_type)
    UNION ALL
    SELECT
        e.from_node AS neighbor_id,
        e.edge_id,
        e.edge_type,
        'incoming'::TEXT AS direction,
        e.properties
    FROM plexaridb._pdb_scope_edges() e
    WHERE e.to_node = p_node_id
      AND (p_edge_type IS NULL OR e.edge_type = p_edge_type);
END;
$$;

-- ============================================================================

-- Virtual Edges / Subgraph Projections

-- Ephemeral edges for algorithm computation without persistence
-- ============================================================================

CREATE TABLE IF NOT EXISTS pdb_virtual_edges (
    vedge_id BIGSERIAL PRIMARY KEY,
    projection_name TEXT NOT NULL,
    from_node BIGINT NOT NULL,
    to_node BIGINT NOT NULL,
    edge_type TEXT DEFAULT 'VIRTUAL',
    weight FLOAT8 DEFAULT 1.0,
    properties JSONB DEFAULT '{}'::JSONB,
    created_at TIMESTAMPTZ DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_virtual_edges_proj ON pdb_virtual_edges(projection_name);
CREATE INDEX IF NOT EXISTS idx_virtual_edges_from ON pdb_virtual_edges(from_node);
CREATE INDEX IF NOT EXISTS idx_virtual_edges_to ON pdb_virtual_edges(to_node);

CREATE OR REPLACE FUNCTION pdb_add_virtual_edge(
    p_projection TEXT,
    p_from BIGINT,
    p_to BIGINT,
    p_type TEXT DEFAULT 'VIRTUAL',
    p_weight FLOAT8 DEFAULT 1.0,
    p_properties JSONB DEFAULT '{}'::JSONB
) RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_id BIGINT;
BEGIN
    INSERT INTO pdb_virtual_edges (projection_name, from_node, to_node, edge_type, weight, properties)
    VALUES (p_projection, p_from, p_to, p_type, p_weight, p_properties)
    RETURNING vedge_id INTO v_id;

    RETURN jsonb_build_object('vedge_id', v_id);
END;
$$;

CREATE OR REPLACE FUNCTION pdb_list_projections()
RETURNS TABLE(projection_name TEXT, edge_count BIGINT, created TIMESTAMPTZ)
LANGUAGE SQL STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT projection_name, count(*) AS edge_count, min(created_at)
    FROM pdb_virtual_edges
    GROUP BY projection_name
    ORDER BY projection_name;
$$;

CREATE OR REPLACE FUNCTION pdb_label_propagation_seeded(
    p_edge_table TEXT DEFAULT 'pdb_edges',
    p_seed INT DEFAULT 42,
    p_max_iterations INT DEFAULT 30
) RETURNS TABLE(node_id BIGINT, community_id INT)
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_nodes BIGINT[];
    v_labels INT[];
    v_n INT;
    v_i INT;
    v_idx INT;
    v_order INT[];
    v_changed BOOLEAN;
    v_iteration INT := 0;
    v_node BIGINT;
    v_neighbor BIGINT;
    v_best_label INT;
    v_max_count INT;
    v_label_counts INT[];
    v_label_ids INT[];
    v_found BOOLEAN;
    v_rel TEXT;
BEGIN
    -- The graph's own relationship tables are read through the scope
    -- helper, so the answer covers the current graph and only relationships
    -- whose ends are both visible.  Any other table the caller names is read
    -- as named, with the caller's rights.
    IF p_edge_table IS NULL
       OR p_edge_table IN ('pdb_edges', 'pdb_edges_topology', 'pdb_edges_undirected') THEN
        v_rel := 'plexaridb._pdb_scope_topology()';
    ELSE
        v_rel := quote_ident(p_edge_table);
    END IF;

    PERFORM setseed(p_seed::FLOAT8 / 2147483647.0);

    EXECUTE format(
        'SELECT array_agg(DISTINCT n) FROM (
            SELECT from_node AS n FROM %s UNION SELECT to_node AS n FROM %s
        ) sub', v_rel, v_rel
    ) INTO v_nodes;

    IF v_nodes IS NULL THEN RETURN; END IF;

    v_n := array_length(v_nodes, 1);

    -- Each node starts with unique label
    v_labels := ARRAY[]::INT[];
    FOR v_i IN 1..v_n LOOP
        v_labels := v_labels || v_i;
    END LOOP;

    LOOP
        v_iteration := v_iteration + 1;
        v_changed := FALSE;

        FOR v_i IN 1..v_n LOOP
            v_node := v_nodes[v_i];
            v_best_label := v_labels[v_i];
            v_max_count := 0;
            v_label_counts := ARRAY[]::INT[];
            v_label_ids := ARRAY[]::INT[];

            FOR v_neighbor IN
                EXECUTE format(
                    'SELECT CASE WHEN from_node = $1 THEN to_node ELSE from_node END FROM %s WHERE from_node = $1 OR to_node = $1',
                    v_rel
                ) USING v_node
            LOOP
                FOR v_idx IN 1..v_n LOOP
                    IF v_nodes[v_idx] = v_neighbor THEN
                        v_found := FALSE;
                        IF v_label_ids IS NOT NULL THEN
                            FOR v_idx IN 1..COALESCE(array_length(v_label_ids, 1), 0) LOOP
                                IF v_label_ids[v_idx] = v_labels[v_idx] THEN
                                    v_label_counts[v_idx] := v_label_counts[v_idx] + 1;
                                    IF v_label_counts[v_idx] > v_max_count THEN
                                        v_max_count := v_label_counts[v_idx];
                                        v_best_label := v_label_ids[v_idx];
                                    END IF;
                                    v_found := TRUE;
                                    EXIT;
                                END IF;
                            END LOOP;
                        END IF;
                        IF NOT v_found THEN
                            -- Find neighbor's label
                            FOR v_idx IN 1..v_n LOOP
                                IF v_nodes[v_idx] = v_neighbor THEN
                                    v_label_ids := v_label_ids || v_labels[v_idx];
                                    v_label_counts := v_label_counts || 1;
                                    IF 1 > v_max_count THEN
                                        v_max_count := 1;
                                        v_best_label := v_labels[v_idx];
                                    END IF;
                                    EXIT;
                                END IF;
                            END LOOP;
                        END IF;
                        EXIT;
                    END IF;
                END LOOP;
            END LOOP;

            IF v_best_label != v_labels[v_i] THEN
                v_labels[v_i] := v_best_label;
                v_changed := TRUE;
            END IF;
        END LOOP;

        EXIT WHEN NOT v_changed OR v_iteration >= p_max_iterations;
    END LOOP;

    FOR v_i IN 1..v_n LOOP
        node_id := v_nodes[v_i];
        community_id := v_labels[v_i];
        RETURN NEXT;
    END LOOP;
END;
$$;

COMMENT ON FUNCTION pdb_neighbors_with_direction(BIGINT, TEXT) IS
'Get all neighbors with direction information.

Examples:
  SELECT * FROM pdb_neighbors_with_direction(1);
  SELECT * FROM pdb_neighbors_with_direction(1, ''KNOWS'');
';

COMMENT ON FUNCTION pdb_add_virtual_edge(TEXT, BIGINT, BIGINT, TEXT, FLOAT8, JSONB) IS 'Add a virtual edge to a projection.';
COMMENT ON FUNCTION pdb_list_projections() IS 'List all virtual edge projections.';

COMMENT ON FUNCTION pdb_label_propagation_seeded(TEXT, INT, INT) IS
'Label propagation community detection with deterministic random seed.';

-- ============================================================================

-- Per-Vertex Neighbor Sampling

-- Sample a limited number of neighbors per vertex for GNN mini-batching
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_sample_neighbors(
    p_node_id BIGINT,
    p_limit INT DEFAULT 5,
    p_edge_type TEXT DEFAULT NULL,
    p_direction TEXT DEFAULT 'both'
) RETURNS TABLE(neighbor_id BIGINT, edge_id BIGINT, edge_type TEXT, direction TEXT)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    p_direction := _pdb_direction_arg(p_direction, 'both');
    RETURN QUERY
    SELECT * FROM (
        SELECT e.to_node AS neighbor_id, e.edge_id, e.edge_type, 'outgoing'::TEXT AS direction
        FROM plexaridb._pdb_scope_edges() e
        WHERE e.from_node = p_node_id
          AND (p_edge_type IS NULL OR e.edge_type = p_edge_type)
          AND p_direction IN ('both', 'outgoing')
        UNION ALL
        SELECT e.from_node AS neighbor_id, e.edge_id, e.edge_type, 'incoming'::TEXT AS direction
        FROM plexaridb._pdb_scope_edges() e
        WHERE e.to_node = p_node_id
          AND (p_edge_type IS NULL OR e.edge_type = p_edge_type)
          AND p_direction IN ('both', 'incoming')
    ) sub
    ORDER BY random()
    LIMIT p_limit;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_sample_neighbors_batch(
    p_node_ids BIGINT[],
    p_limit_per_node INT DEFAULT 5,
    p_edge_type TEXT DEFAULT NULL
) RETURNS TABLE(source_id BIGINT, neighbor_id BIGINT, edge_id BIGINT, edge_type TEXT)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_nid BIGINT;
BEGIN
    FOREACH v_nid IN ARRAY p_node_ids LOOP
        RETURN QUERY
        SELECT v_nid AS source_id, sn.neighbor_id, sn.edge_id, sn.edge_type
        FROM pdb_sample_neighbors(v_nid, p_limit_per_node, p_edge_type) sn;
    END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_k_hop_sample(
    p_start_nodes BIGINT[],
    p_hops INT DEFAULT 2,
    p_neighbors_per_hop INT DEFAULT 5,
    p_edge_type TEXT DEFAULT NULL
) RETURNS TABLE(hop INT, source_id BIGINT, neighbor_id BIGINT, edge_id BIGINT)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_current BIGINT[];
    v_next BIGINT[];
    v_hop INT;
    v_row RECORD;
BEGIN
    v_current := p_start_nodes;

    FOR v_hop IN 1..p_hops LOOP
        v_next := ARRAY[]::BIGINT[];

        -- One draw per hop: the rows returned are the rows the next hop
        -- expands from.  A second draw would start the next hop from
        -- neighbours this hop never returned.
        FOR v_row IN
            SELECT sb.source_id AS src, sb.neighbor_id AS nbr, sb.edge_id AS eid
            FROM pdb_sample_neighbors_batch(v_current, p_neighbors_per_hop, p_edge_type) sb
        LOOP
            hop := v_hop;
            source_id := v_row.src;
            neighbor_id := v_row.nbr;
            edge_id := v_row.eid;
            RETURN NEXT;
            v_next := v_next || v_row.nbr;
        END LOOP;

        SELECT array_agg(DISTINCT x) INTO v_next FROM unnest(v_next) AS x;

        v_current := COALESCE(v_next, ARRAY[]::BIGINT[]);
        EXIT WHEN array_length(v_current, 1) IS NULL;
    END LOOP;
END;
$$;

-- Comments
COMMENT ON FUNCTION pdb_sample_neighbors(BIGINT, INT, TEXT, TEXT) IS
'Sample limited random neighbors for a node (GNN mini-batch pattern).

Parameters:
  p_direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL is the default); any other value is an error
';
COMMENT ON FUNCTION pdb_sample_neighbors_batch(BIGINT[], INT, TEXT) IS
'Sample neighbors for multiple nodes in batch.';
COMMENT ON FUNCTION pdb_k_hop_sample(BIGINT[], INT, INT, TEXT) IS
'Multi-hop neighbor sampling from seed nodes.';

-- ============================================================================

-- Barabási–Albert Preferential Attachment Graph Generator

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_generate_ba_graph(
    n INTEGER,
    m INTEGER DEFAULT 2,
    seed INTEGER DEFAULT NULL
)
RETURNS TABLE(nodes_created INTEGER, edges_created INTEGER)
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_node_ids BIGINT[];
    v_degrees INTEGER[];
    v_total_degree INTEGER;
    v_new_id BIGINT;
    v_target_idx INTEGER;
    v_targets INTEGER[];
    v_rand DOUBLE PRECISION;
    v_cumulative DOUBLE PRECISION;
    v_edge_count INTEGER := 0;
    v_i INTEGER;
    v_j INTEGER;
    v_k INTEGER;
BEGIN
    -- Validate inputs
    IF n < m + 1 THEN
        RAISE EXCEPTION 'n must be >= m+1 (got n=%, m=%)', n, m;
    END IF;
    IF m < 1 THEN
        RAISE EXCEPTION 'm must be >= 1 (got %)', m;
    END IF;
    IF n > 100000 THEN
        RAISE EXCEPTION 'n must be <= 100000 for safety (got %)', n;
    END IF;

    -- Set seed if provided
    IF seed IS NOT NULL THEN
        PERFORM setseed(seed::DOUBLE PRECISION / 2147483647.0);
    END IF;

    -- Advance the id sequence past any existing nodes so nextval() can't
    -- collide with an explicitly-inserted id (the sequence is independent of
    -- direct INSERTs and may lag MAX(node_id)).
    PERFORM setval('pdb_node_id_seq', GREATEST(COALESCE((SELECT MAX(node_id) FROM pdb_nodes), 0), 1));

    -- Create initial complete graph of m+1 nodes
    v_node_ids := ARRAY[]::BIGINT[];
    v_degrees := ARRAY[]::INTEGER[];
    v_total_degree := 0;

    FOR v_i IN 1..m+1 LOOP
        v_new_id := pdb_next_node_id();
        INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
        VALUES (v_new_id, 'BANode', jsonb_build_object('ba_index', v_i - 1, 'label', 'Node'), ARRAY['BANode']);
        v_node_ids := v_node_ids || v_new_id;
        v_degrees := v_degrees || 0;
    END LOOP;

    -- Connect initial clique
    FOR v_i IN 1..m+1 LOOP
        FOR v_j IN v_i+1..m+1 LOOP
            INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
            VALUES (pdb_next_edge_id(), v_node_ids[v_i], v_node_ids[v_j], 'BA_EDGE', '{}'::jsonb);
            v_degrees[v_i] := v_degrees[v_i] + 1;
            v_degrees[v_j] := v_degrees[v_j] + 1;
            v_total_degree := v_total_degree + 2;
            v_edge_count := v_edge_count + 1;
        END LOOP;
    END LOOP;

    -- Add remaining nodes with preferential attachment
    FOR v_i IN m+2..n LOOP
        v_new_id := pdb_next_node_id();
        INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
        VALUES (v_new_id, 'BANode', jsonb_build_object('ba_index', v_i - 1, 'label', 'Node'), ARRAY['BANode']);

        -- Select m distinct targets by preferential attachment
        v_targets := ARRAY[]::INTEGER[];
        FOR v_j IN 1..m LOOP
            LOOP
                v_rand := random();
                v_cumulative := 0;
                v_target_idx := array_length(v_node_ids, 1); -- default to last
                FOR v_k IN 1..array_length(v_node_ids, 1) LOOP
                    v_cumulative := v_cumulative + v_degrees[v_k]::DOUBLE PRECISION / v_total_degree;
                    IF v_rand <= v_cumulative THEN
                        v_target_idx := v_k;
                        EXIT;
                    END IF;
                END LOOP;
                -- Check not already selected
                IF NOT (v_target_idx = ANY(v_targets)) THEN
                    v_targets := v_targets || v_target_idx;
                    EXIT;
                END IF;
            END LOOP;

            INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
            VALUES (pdb_next_edge_id(), v_new_id, v_node_ids[v_target_idx], 'BA_EDGE', '{}'::jsonb);
            v_degrees[v_target_idx] := v_degrees[v_target_idx] + 1;
            v_total_degree := v_total_degree + 2;
            v_edge_count := v_edge_count + 1;
        END LOOP;

        v_node_ids := v_node_ids || v_new_id;
        v_degrees := v_degrees || m;
    END LOOP;

    nodes_created := n;
    edges_created := v_edge_count;
    RETURN NEXT;
END;
$$;

COMMENT ON FUNCTION pdb_generate_ba_graph(INTEGER, INTEGER, INTEGER) IS
'Generate a Barabási-Albert preferential attachment graph.
Creates a scale-free network where new nodes connect preferentially to high-degree nodes.

Parameters:
  n    - total number of nodes (>= m+1, max 100000)
  m    - edges per new node (default 2)
  seed - optional random seed for reproducibility

Returns: (nodes_created, edges_created)
Nodes labeled BANode with ba_index property, edges typed BA_EDGE.';

-- ============================================================================

-- SAMPLE n & TAIL n

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_sample_nodes(
    p_n INTEGER,
    p_label TEXT DEFAULT NULL,
    p_seed INTEGER DEFAULT NULL
)
RETURNS SETOF pdb_nodes
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_seed IS NOT NULL THEN
        PERFORM setseed(p_seed::DOUBLE PRECISION / 2147483647.0);
    END IF;

    IF p_label IS NOT NULL THEN
        RETURN QUERY
        SELECT * FROM pdb_nodes
        WHERE p_label = ANY(node_labels)
        ORDER BY random()
        LIMIT p_n;
    ELSE
        RETURN QUERY
        SELECT * FROM pdb_nodes
        ORDER BY random()
        LIMIT p_n;
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_sample_edges(
    p_n INTEGER,
    p_type TEXT DEFAULT NULL,
    p_seed INTEGER DEFAULT NULL
)
RETURNS SETOF pdb_edges
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_seed IS NOT NULL THEN
        PERFORM setseed(p_seed::DOUBLE PRECISION / 2147483647.0);
    END IF;

    IF p_type IS NOT NULL THEN
        RETURN QUERY
        SELECT * FROM plexaridb._pdb_scope_edges()
        WHERE edge_type = p_type
        ORDER BY random()
        LIMIT p_n;
    ELSE
        RETURN QUERY
        SELECT * FROM plexaridb._pdb_scope_edges()
        ORDER BY random()
        LIMIT p_n;
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_tail_nodes(
    p_n INTEGER,
    p_label TEXT DEFAULT NULL
)
RETURNS SETOF pdb_nodes
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_label IS NOT NULL THEN
        RETURN QUERY
        SELECT * FROM pdb_nodes
        WHERE p_label = ANY(node_labels)
        ORDER BY node_id DESC
        LIMIT p_n;
    ELSE
        RETURN QUERY
        SELECT * FROM pdb_nodes
        ORDER BY node_id DESC
        LIMIT p_n;
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_tail_edges(
    p_n INTEGER,
    p_type TEXT DEFAULT NULL
)
RETURNS SETOF pdb_edges
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_type IS NOT NULL THEN
        RETURN QUERY
        SELECT * FROM plexaridb._pdb_scope_edges()
        WHERE edge_type = p_type
        ORDER BY edge_id DESC
        LIMIT p_n;
    ELSE
        RETURN QUERY
        SELECT * FROM plexaridb._pdb_scope_edges()
        ORDER BY edge_id DESC
        LIMIT p_n;
    END IF;
END;
$$;

COMMENT ON FUNCTION pdb_sample_nodes(INTEGER, TEXT, INTEGER) IS 'Random sample of n nodes, optionally filtered by label. Supports seeded randomness.';
COMMENT ON FUNCTION pdb_sample_edges(INTEGER, TEXT, INTEGER) IS 'Random sample of n edges, optionally filtered by type. Supports seeded randomness.';
COMMENT ON FUNCTION pdb_tail_nodes(INTEGER, TEXT) IS 'Last n nodes by node_id (most recently created), optionally filtered by label.';
COMMENT ON FUNCTION pdb_tail_edges(INTEGER, TEXT) IS 'Last n edges by edge_id (most recently created), optionally filtered by type.';

-- ============================================================================

-- Watts-Strogatz Small-World Graph Generator

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_generate_watts_strogatz(
    p_n INTEGER,
    p_k INTEGER,
    p_beta FLOAT DEFAULT 0.3,
    p_label TEXT DEFAULT 'WS',
    p_edge_type TEXT DEFAULT 'WS_EDGE',
    p_seed INTEGER DEFAULT NULL
)
RETURNS TABLE(nodes_created INTEGER, edges_created INTEGER)
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_node_ids BIGINT[];
    v_i INTEGER;
    v_j BIGINT;             /* must be BIGINT — node_ids from
                              pdb_node_id_seq can exceed INT_MAX */
    v_target INTEGER;
    v_new_target INTEGER;
    v_rand FLOAT;
    v_half_k INTEGER := p_k / 2;
    v_nodes_created INTEGER := 0;
    v_edges_created INTEGER := 0;
    v_edge_set TEXT[] := ARRAY[]::TEXT[];
    v_edge_key TEXT;
BEGIN
    IF p_n < 3 THEN
        RAISE EXCEPTION 'Watts-Strogatz requires n >= 3, got %', p_n;
    END IF;
    IF p_k < 2 OR p_k >= p_n THEN
        RAISE EXCEPTION 'Watts-Strogatz requires 2 <= k < n, got k=%, n=%', p_k, p_n;
    END IF;
    IF p_k % 2 != 0 THEN
        RAISE EXCEPTION 'Watts-Strogatz requires even k, got %', p_k;
    END IF;
    IF p_beta < 0 OR p_beta > 1 THEN
        RAISE EXCEPTION 'Beta must be in [0,1], got %', p_beta;
    END IF;

    -- Set seed for reproducibility
    IF p_seed IS NOT NULL THEN
        PERFORM setseed(p_seed::FLOAT / 2147483647);
    END IF;

    -- Advance the id sequence past any existing nodes so nextval() can't
    -- collide with an explicitly-inserted id (the sequence is independent of
    -- direct INSERTs and may lag MAX(node_id)).
    PERFORM setval('pdb_node_id_seq', GREATEST(COALESCE((SELECT MAX(node_id) FROM pdb_nodes), 0), 1));

    -- Create nodes
    v_node_ids := ARRAY[]::BIGINT[];
    FOR v_i IN 0..p_n-1 LOOP
        INSERT INTO pdb_nodes(node_id, node_type, properties, node_labels)
        VALUES (pdb_next_node_id(), p_label,
                jsonb_build_object('ws_index', v_i), ARRAY[p_label])
        RETURNING node_id INTO v_j;
        v_node_ids := array_append(v_node_ids, v_j::BIGINT);
        v_nodes_created := v_nodes_created + 1;
    END LOOP;

    -- Create ring lattice edges: each node connects to k/2 neighbors on each side
    FOR v_i IN 0..p_n-1 LOOP
        FOR v_j IN 1..v_half_k LOOP
            v_target := (v_i + v_j) % p_n;
            -- Rewiring: with probability beta, rewire to random node
            v_rand := random();
            IF v_rand < p_beta THEN
                -- Pick random target (avoid self-loop and duplicate)
                FOR v_new_target IN
                    SELECT * FROM (
                        SELECT (random() * (p_n - 1))::INTEGER AS rt
                        FROM generate_series(1, p_n)
                    ) sub
                    WHERE sub.rt != v_i
                      AND NOT (LEAST(v_i, sub.rt)::TEXT || '-' || GREATEST(v_i, sub.rt)::TEXT) = ANY(v_edge_set)
                    LIMIT 1
                LOOP
                    v_target := v_new_target;
                END LOOP;
            END IF;

            -- Add edge (undirected: store as min->max)
            v_edge_key := LEAST(v_i, v_target)::TEXT || '-' || GREATEST(v_i, v_target)::TEXT;
            IF NOT v_edge_key = ANY(v_edge_set) THEN
                v_edge_set := array_append(v_edge_set, v_edge_key);
                INSERT INTO pdb_edges(edge_id, edge_type, from_node, to_node, properties)
                VALUES (pdb_next_edge_id(), p_edge_type,
                        v_node_ids[LEAST(v_i, v_target) + 1],
                        v_node_ids[GREATEST(v_i, v_target) + 1],
                        jsonb_build_object('rewired', v_rand < p_beta));
                v_edges_created := v_edges_created + 1;
            END IF;
        END LOOP;
    END LOOP;

    nodes_created := v_nodes_created;
    edges_created := v_edges_created;
    RETURN NEXT;
END;
$$;

COMMENT ON FUNCTION pdb_generate_watts_strogatz(INTEGER, INTEGER, FLOAT, TEXT, TEXT, INTEGER) IS
'Generate Watts-Strogatz small-world graph. Parameters: n nodes, k neighbors (even), beta rewiring probability [0,1].';

-- ============================================================================

-- Iterative Deepening Depth-First Search (IDDFS)

-- ============================================================================

-- IDDFS: Depth-limited DFS iterated from depth 1..max_depth
-- Returns nodes found at the shallowest depth they appear
CREATE OR REPLACE FUNCTION pdb_iddfs(
    p_start_node BIGINT,
    p_max_depth INTEGER DEFAULT 10,
    p_edge_type TEXT DEFAULT NULL,
    p_direction TEXT DEFAULT 'outgoing'
) RETURNS TABLE(node_id BIGINT, depth INTEGER, path BIGINT[]) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_depth INTEGER;
    v_found BIGINT[] := ARRAY[]::BIGINT[];
BEGIN
    p_direction := _pdb_direction_arg(p_direction, 'outgoing');
    -- Return start node at depth 0
    node_id := p_start_node;
    depth := 0;
    path := ARRAY[p_start_node];
    RETURN NEXT;
    v_found := array_append(v_found, p_start_node);

    FOR v_depth IN 1..p_max_depth LOOP
        -- Run depth-limited search at this depth.  The node a step reaches
        -- is the relationship's other end: its target when the step follows
        -- it from its source, its source otherwise (with 'both', either).
        RETURN QUERY
        WITH RECURSIVE dls AS (
            SELECT p_start_node AS nid, 0 AS d, ARRAY[p_start_node] AS p
            UNION ALL
            SELECT
                CASE
                    WHEN p_direction <> 'incoming' AND e.from_node = dls.nid THEN e.to_node
                    ELSE e.from_node
                END,
                dls.d + 1,
                dls.p || CASE
                    WHEN p_direction <> 'incoming' AND e.from_node = dls.nid THEN e.to_node
                    ELSE e.from_node
                END
            FROM dls
            JOIN plexaridb._pdb_scope_edges() e ON (
                (p_direction IN ('outgoing', 'both') AND e.from_node = dls.nid)
                OR (p_direction IN ('incoming', 'both') AND e.to_node = dls.nid)
            )
            WHERE dls.d < v_depth
              AND (p_edge_type IS NULL OR e.edge_type = p_edge_type)
              AND NOT (CASE
                    WHEN p_direction <> 'incoming' AND e.from_node = dls.nid THEN e.to_node
                    ELSE e.from_node
                END = ANY(dls.p))  -- cycle prevention
        )
        SELECT dls.nid, dls.d, dls.p
        FROM dls
        WHERE dls.d = v_depth
          AND NOT (dls.nid = ANY(v_found));

        -- Track found nodes to avoid returning duplicates at deeper levels
        v_found := v_found || ARRAY(
            WITH RECURSIVE dls AS (
                SELECT p_start_node AS nid, 0 AS d, ARRAY[p_start_node] AS p
                UNION ALL
                SELECT
                    CASE
                        WHEN p_direction <> 'incoming' AND e.from_node = dls.nid THEN e.to_node
                        ELSE e.from_node
                    END,
                    dls.d + 1,
                    dls.p || CASE
                        WHEN p_direction <> 'incoming' AND e.from_node = dls.nid THEN e.to_node
                        ELSE e.from_node
                    END
                FROM dls
                JOIN plexaridb._pdb_scope_edges() e ON (
                    (p_direction IN ('outgoing', 'both') AND e.from_node = dls.nid)
                    OR (p_direction IN ('incoming', 'both') AND e.to_node = dls.nid)
                )
                WHERE dls.d < v_depth
                  AND (p_edge_type IS NULL OR e.edge_type = p_edge_type)
                  AND NOT (CASE
                        WHEN p_direction <> 'incoming' AND e.from_node = dls.nid THEN e.to_node
                        ELSE e.from_node
                    END = ANY(dls.p))
            )
            SELECT dls.nid FROM dls WHERE dls.d = v_depth
        );
    END LOOP;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_iddfs(BIGINT, INTEGER, TEXT, TEXT) IS
'Iterative Deepening DFS. Finds nodes at shallowest depth. O(bd) memory vs O(V+E) for BFS.

Parameters:
  p_direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''outgoing''; NULL is the default); any other value is an error
';

-- Convenience: IDDFS to find a specific target node
CREATE OR REPLACE FUNCTION pdb_iddfs_find(
    p_start_node BIGINT,
    p_target_node BIGINT,
    p_max_depth INTEGER DEFAULT 10,
    p_edge_type TEXT DEFAULT NULL,
    p_direction TEXT DEFAULT 'outgoing'
) RETURNS TABLE(target_found BOOLEAN, depth INTEGER, path BIGINT[]) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_rows INTEGER;
BEGIN
    p_direction := _pdb_direction_arg(p_direction, 'outgoing');
    RETURN QUERY
    SELECT TRUE, i.depth, i.path
    FROM pdb_iddfs(p_start_node, p_max_depth, p_edge_type, p_direction) i
    WHERE i.node_id = p_target_node
    LIMIT 1;

    GET DIAGNOSTICS v_rows = ROW_COUNT;
    IF v_rows = 0 THEN
        target_found := FALSE;
        depth := -1;
        path := ARRAY[]::BIGINT[];
        RETURN NEXT;
    END IF;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_iddfs_find(BIGINT, BIGINT, INTEGER, TEXT, TEXT) IS
'Find target node using IDDFS. Returns shortest path found within max_depth.

Parameters:
  p_direction: as for pdb_iddfs: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''outgoing''; NULL is the default); any other value is an error
';

-- ============================================================================

-- Graph Matching/Similarity

-- ============================================================================

-- Node structural similarity (based on degree and neighbor overlap)
CREATE OR REPLACE FUNCTION pdb_structural_similarity(
    p_node_a BIGINT,
    p_node_b BIGINT
) RETURNS FLOAT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_neighbors_a BIGINT[];
    v_neighbors_b BIGINT[];
    v_common BIGINT;
    v_union BIGINT;
BEGIN
    SELECT array_agg(DISTINCT to_node) INTO v_neighbors_a
    FROM plexaridb._pdb_scope_edges() WHERE from_node = p_node_a;
    SELECT array_agg(DISTINCT to_node) INTO v_neighbors_b
    FROM plexaridb._pdb_scope_edges() WHERE from_node = p_node_b;

    IF v_neighbors_a IS NULL AND v_neighbors_b IS NULL THEN RETURN 1.0; END IF;
    IF v_neighbors_a IS NULL OR v_neighbors_b IS NULL THEN RETURN 0.0; END IF;

    SELECT count(*) INTO v_common
    FROM unnest(v_neighbors_a) a INNER JOIN unnest(v_neighbors_b) b ON a = b;

    v_union := (SELECT count(DISTINCT x) FROM unnest(v_neighbors_a || v_neighbors_b) x);
    RETURN CASE WHEN v_union > 0 THEN v_common::FLOAT / v_union ELSE 0 END;
END;
$$ LANGUAGE plpgsql STABLE;
COMMENT ON FUNCTION pdb_structural_similarity(BIGINT, BIGINT) IS
'Jaccard similarity of two nodes neighbor sets (structural equivalence).';

-- ============================================================================

-- Undirected (Symmetric) Edges

-- ============================================================================

-- Table to track which edge types are undirected
CREATE TABLE IF NOT EXISTS pdb_undirected_edge_types (
    edge_type TEXT PRIMARY KEY,
    created_at TIMESTAMPTZ DEFAULT now()
);

-- Mark an edge type as undirected
CREATE OR REPLACE FUNCTION pdb_set_undirected(p_edge_type TEXT) RETURNS VOID 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    INSERT INTO pdb_undirected_edge_types(edge_type)
    VALUES (p_edge_type)
    ON CONFLICT (edge_type) DO NOTHING;
END;
$$ LANGUAGE plpgsql;

-- Check if an edge type is undirected
CREATE OR REPLACE FUNCTION pdb_is_undirected(p_edge_type TEXT) RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT EXISTS(SELECT 1 FROM pdb_undirected_edge_types WHERE edge_type = p_edge_type);
$$ LANGUAGE sql STABLE;

-- List all undirected edge types
CREATE OR REPLACE FUNCTION pdb_list_undirected_types()
RETURNS TABLE(edge_type TEXT, created_at TIMESTAMPTZ) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT edge_type, created_at FROM pdb_undirected_edge_types ORDER BY edge_type;
$$ LANGUAGE sql STABLE;

-- Query neighbors treating undirected edges as bidirectional automatically
CREATE OR REPLACE FUNCTION pdb_neighbors_undirected(
    p_node_id BIGINT,
    p_edge_type TEXT DEFAULT NULL
) RETURNS TABLE(neighbor_id BIGINT, edge_id BIGINT, edge_type TEXT, direction TEXT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- Outgoing edges
    RETURN QUERY
    SELECT e.to_node, e.edge_id, e.edge_type, 'outgoing'::TEXT
    FROM plexaridb._pdb_scope_edges() e
    WHERE e.from_node = p_node_id
      AND (p_edge_type IS NULL OR e.edge_type = p_edge_type);

    -- Incoming edges (only for undirected types, or if no type filter and edge is undirected)
    RETURN QUERY
    SELECT e.from_node, e.edge_id, e.edge_type, 'incoming'::TEXT
    FROM plexaridb._pdb_scope_edges() e
    WHERE e.to_node = p_node_id
      AND (p_edge_type IS NULL OR e.edge_type = p_edge_type)
      AND EXISTS(SELECT 1 FROM pdb_undirected_edge_types u WHERE u.edge_type = e.edge_type);
END;
$$ LANGUAGE plpgsql STABLE;

-- Create an undirected edge (stores once, queryable in both directions)
CREATE OR REPLACE FUNCTION pdb_create_undirected_edge(
    p_edge_type TEXT,
    p_node_a BIGINT,
    p_node_b BIGINT,
    p_properties JSONB DEFAULT '{}'
) RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_edge_id BIGINT;
BEGIN
    -- Ensure the type is registered as undirected
    PERFORM pdb_set_undirected(p_edge_type);

    -- Always store with smaller node_id first for canonical form
    INSERT INTO pdb_edges(edge_id, edge_type, from_node, to_node, properties)
    VALUES (pdb_next_edge_id(), p_edge_type,
            LEAST(p_node_a, p_node_b), GREATEST(p_node_a, p_node_b),
            p_properties)
    RETURNING edge_id INTO v_edge_id;

    RETURN v_edge_id;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_set_undirected(TEXT) IS 'Mark an edge type as undirected (bidirectional).';
COMMENT ON FUNCTION pdb_is_undirected(TEXT) IS 'Check if an edge type is undirected.';
COMMENT ON FUNCTION pdb_neighbors_undirected(BIGINT, TEXT) IS 'Get neighbors, automatically treating undirected edges as bidirectional.';
COMMENT ON FUNCTION pdb_create_undirected_edge(TEXT, BIGINT, BIGINT, JSONB) IS 'Create an undirected edge (canonical form: smaller node_id first).';

-- ============================================================================

-- Mandatory Match

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_mandatory_match(p_query TEXT)
RETURNS SETOF RECORD 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_count INTEGER;
BEGIN
    EXECUTE 'SELECT count(*) FROM (' || p_query || ') _mm' INTO v_count;
    IF v_count = 0 THEN
        RAISE EXCEPTION 'MANDATORY MATCH returned 0 rows for query: %', left(p_query, 200);
    END IF;
    RETURN QUERY EXECUTE p_query;
END;
$$ LANGUAGE plpgsql;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_mandatory_match(text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_mandatory_match_nodes(p_node_type TEXT, p_filter JSONB DEFAULT NULL)
RETURNS SETOF pdb_nodes 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result pdb_nodes%ROWTYPE;
    v_found BOOLEAN := FALSE;
BEGIN
    PERFORM pdb_json_require(p_filter, 'object', 'p_filter');
    FOR v_result IN
        SELECT * FROM pdb_nodes
        WHERE node_type = p_node_type
        AND (p_filter IS NULL OR properties @> p_filter)
    LOOP
        v_found := TRUE;
        RETURN NEXT v_result;
    END LOOP;
    IF NOT v_found THEN
        RAISE EXCEPTION 'MANDATORY MATCH: No nodes found with type=% filter=%',
            p_node_type, COALESCE(p_filter::text, 'none');
    END IF;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_mandatory_match_count(p_node_type TEXT, p_filter JSONB DEFAULT NULL)
RETURNS INTEGER 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_count INTEGER;
BEGIN
    PERFORM pdb_json_require(p_filter, 'object', 'p_filter');
    SELECT count(*) INTO v_count FROM pdb_nodes
    WHERE node_type = p_node_type
    AND (p_filter IS NULL OR properties @> p_filter);
    IF v_count = 0 THEN
        RAISE EXCEPTION 'MANDATORY MATCH: No nodes found with type=% filter=%',
            p_node_type, COALESCE(p_filter::text, 'none');
    END IF;
    RETURN v_count;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_mandatory_match(TEXT) IS 'Execute query and raise error if 0 rows returned. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
COMMENT ON FUNCTION pdb_mandatory_match_nodes(TEXT, JSONB) IS 'Match nodes by type/filter, error if none found.';
COMMENT ON FUNCTION pdb_mandatory_match_count(TEXT, JSONB) IS 'Count matching nodes, error if zero.';

-- ============================================================================

-- Adjacency Lists

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_adjacency_list(p_node_id BIGINT, p_direction TEXT DEFAULT 'out')
RETURNS TABLE(neighbor_id BIGINT, edge_type TEXT, edge_id BIGINT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    p_direction := _pdb_direction_arg(p_direction, 'outgoing');
    IF p_direction IN ('outgoing', 'both') THEN
        RETURN QUERY SELECT e.to_node, e.edge_type, e.edge_id FROM plexaridb._pdb_scope_edges() e WHERE e.from_node = p_node_id;
    END IF;
    IF p_direction IN ('incoming', 'both') THEN
        RETURN QUERY SELECT e.from_node, e.edge_type, e.edge_id FROM plexaridb._pdb_scope_edges() e WHERE e.to_node = p_node_id;
    END IF;
END;
$$ LANGUAGE plpgsql;
COMMENT ON FUNCTION pdb_adjacency_list(BIGINT, TEXT) IS
'The relationships at a node, one row each: the node at the other end, the relationship type and id.  p_direction is ''out'' or ''outgoing'' (the default; NULL means it), ''in'' or ''incoming'', or ''both'' (a self-loop then appears twice); any other value is an error.';

-- ============================================================================

-- TopN / Pagination Utilities

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_topn_nodes(p_property TEXT, p_n INTEGER DEFAULT 10, p_order TEXT DEFAULT 'desc')
RETURNS SETOF pdb_nodes 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    p_order := pdb_sql_keyword(coalesce(p_order, 'desc'), ARRAY['ASC', 'DESC']);
    IF p_order = 'ASC' THEN
        RETURN QUERY
        SELECT * FROM pdb_nodes
        WHERE properties ? p_property
        ORDER BY (properties->>p_property)
        LIMIT p_n;
    ELSE
        RETURN QUERY
        SELECT * FROM pdb_nodes
        WHERE properties ? p_property
        ORDER BY (properties->>p_property) DESC
        LIMIT p_n;
    END IF;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_topn_nodes(TEXT, INTEGER, TEXT) IS
'Get top N nodes ordered by a property.

Parameters:
  p_order: ''asc'' or ''desc'', in any letter case (default ''desc''; NULL is the default); any other value is an error
';

-- ============================================================================

-- Mixed Sort Direction Utilities

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_multi_sort_nodes(
    p_node_type TEXT,
    p_sort_keys JSONB,
    p_limit INTEGER DEFAULT 100
) RETURNS SETOF pdb_nodes 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_order TEXT := '';
    v_key RECORD;
    v_sep TEXT := '';
BEGIN
    PERFORM pdb_json_require(p_sort_keys, 'array', 'p_sort_keys');
    FOR v_key IN SELECT * FROM jsonb_array_elements(p_sort_keys) LOOP
        v_order := v_order || v_sep || format('properties->>%L ', v_key.value->>'key') ||
            CASE WHEN (v_key.value->>'dir') = 'asc' THEN 'ASC' ELSE 'DESC' END ||
            ' NULLS LAST';
        v_sep := ', ';
    END LOOP;

    IF v_order = '' THEN v_order := 'node_id'; END IF;

    RETURN QUERY EXECUTE
        'SELECT * FROM pdb_nodes WHERE node_type = $1 ORDER BY ' || v_order || ' LIMIT $2'
        USING p_node_type, p_limit;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_multi_sort_nodes(TEXT, JSONB, INTEGER) IS 'Sort nodes with mixed ASC/DESC directions.';

-- ============================================================================

-- Reservoir Sampling

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_reservoir_sample_nodes(
    p_k INTEGER,
    p_node_type TEXT DEFAULT NULL
) RETURNS SETOF pdb_nodes 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_node_type IS NOT NULL THEN
        RETURN QUERY SELECT * FROM pdb_nodes WHERE node_type = p_node_type ORDER BY random() LIMIT p_k;
    ELSE
        RETURN QUERY SELECT * FROM pdb_nodes ORDER BY random() LIMIT p_k;
    END IF;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_reservoir_sample_nodes(INTEGER, TEXT) IS 'Random sample of nodes.';

-- ============================================================================

-- Efficient Random Sampling (TABLESAMPLE)

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_sample_nodes_fast(p_pct NUMERIC DEFAULT 10)
RETURNS SETOF pdb_nodes 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY EXECUTE 'SELECT * FROM pdb_nodes TABLESAMPLE BERNOULLI(' || p_pct || ')';
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_sample_edges_fast(p_pct NUMERIC DEFAULT 10)
RETURNS SETOF pdb_edges 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- The sample draws candidate ids from the table itself (a function
    -- takes no TABLESAMPLE); only those the current graph's scope admits
    -- are returned.
    RETURN QUERY EXECUTE 'SELECT e.* FROM plexaridb._pdb_scope_edges() e WHERE e.edge_id IN (SELECT edge_id FROM plexaridb.pdb_edges_topology TABLESAMPLE BERNOULLI(' || p_pct || '))';
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_pick_random_nodes(p_count INTEGER, p_node_type TEXT DEFAULT NULL)
RETURNS SETOF pdb_nodes 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_total BIGINT;
    v_pct NUMERIC;
    v_ids BIGINT[];
BEGIN
    IF p_node_type IS NOT NULL THEN
        SELECT count(*) INTO v_total FROM pdb_nodes WHERE node_type = p_node_type;
    ELSE
        SELECT count(*) INTO v_total FROM pdb_nodes;
    END IF;

    IF v_total = 0 THEN RETURN; END IF;
    v_pct := LEAST(100, GREATEST(0.01, (p_count::numeric / v_total) * 200));

    IF p_node_type IS NOT NULL THEN
        RETURN QUERY
        SELECT * FROM pdb_nodes WHERE node_type = p_node_type ORDER BY random() LIMIT p_count;
    ELSE
        -- A Bernoulli sample keeps each row by chance, so it can come back
        -- short of the count asked for, or empty; when it does, the nodes
        -- are picked by sorting on random() instead.
        EXECUTE 'SELECT array_agg(node_id) FROM (SELECT node_id FROM pdb_nodes '
                'TABLESAMPLE BERNOULLI(' || v_pct || ') LIMIT ' || p_count || ') s'
           INTO v_ids;
        IF coalesce(cardinality(v_ids), 0) < LEAST(p_count, v_total) THEN
            SELECT array_agg(node_id) INTO v_ids
              FROM (SELECT node_id FROM pdb_nodes ORDER BY random() LIMIT p_count) s;
        END IF;
        RETURN QUERY SELECT * FROM pdb_nodes WHERE node_id = ANY (v_ids);
    END IF;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_sample_nodes_fast(NUMERIC) IS 'Fast Bernoulli sampling of nodes.';
COMMENT ON FUNCTION pdb_sample_edges_fast(NUMERIC) IS 'Fast Bernoulli sampling of edges.';
COMMENT ON FUNCTION pdb_pick_random_nodes(INTEGER, TEXT) IS 'Pick N random nodes efficiently.';

-- ============================================================================

-- NULLS FIRST/LAST Support in ORDER BY

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_sort_nodes(p_node_type TEXT, p_sort_key TEXT, p_direction TEXT DEFAULT 'ASC',
    p_nulls TEXT DEFAULT NULL, p_limit INTEGER DEFAULT 100)
RETURNS TABLE(node_id BIGINT, node_type TEXT, sort_value TEXT, properties JSONB) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_order TEXT;
BEGIN
    -- The key is bound ($3): only ever a property name, whatever it holds.
    -- Each keyword is checked against its list: ASC or DESC (NULL is ASC),
    -- FIRST or LAST; any other value is an error.
    v_order := 'ORDER BY (n.properties->>$3) ' ||
               pdb_sql_keyword(coalesce(p_direction, 'ASC'), ARRAY['ASC', 'DESC']);
    IF p_nulls IS NOT NULL THEN
        v_order := v_order || ' NULLS ' || pdb_sql_keyword(p_nulls, ARRAY['FIRST', 'LAST']);
    END IF;

    RETURN QUERY EXECUTE
        'SELECT n.node_id, n.node_type, n.properties->>$3, n.properties
         FROM pdb_nodes n
         WHERE ($1 IS NULL OR n.node_type = $1)
         ' || v_order || ' LIMIT $2'
    USING p_node_type, p_limit, p_sort_key;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_sort_with_nulls(p_query TEXT, p_sort_col TEXT, p_direction TEXT DEFAULT 'ASC',
    p_nulls TEXT DEFAULT 'LAST')
RETURNS SETOF RECORD 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_sql TEXT;
BEGIN
    -- ASC or DESC (NULL is ASC), FIRST or LAST (NULL is LAST); any other
    -- value is an error.
    v_sql := 'SELECT * FROM (' || p_query || ') _sq ORDER BY ' || quote_ident(p_sort_col) || ' ' ||
             pdb_sql_keyword(coalesce(p_direction, 'ASC'), ARRAY['ASC', 'DESC']) || ' NULLS ' ||
             pdb_sql_keyword(coalesce(p_nulls, 'LAST'), ARRAY['FIRST', 'LAST']);
    RETURN QUERY EXECUTE v_sql;
END;
$$ LANGUAGE plpgsql;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_sort_with_nulls(text, text, text, text) FROM PUBLIC;

COMMENT ON FUNCTION pdb_sort_nodes(TEXT, TEXT, TEXT, TEXT, INTEGER) IS
'Sort nodes by property with NULLS FIRST/LAST support.

Parameters:
  p_direction: ''ASC'' or ''DESC'', in any letter case (default ''ASC''; NULL is the default); any other value is an error
  p_nulls: ''FIRST'' or ''LAST'', in any letter case (NULL leaves PostgreSQL''s default); any other value is an error
';
COMMENT ON FUNCTION pdb_sort_with_nulls(TEXT, TEXT, TEXT, TEXT) IS
'Execute query with NULLS FIRST/LAST ordering. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.

Parameters:
  p_direction: ''ASC'' or ''DESC'', in any letter case (default ''ASC''; NULL is the default); any other value is an error
  p_nulls: ''FIRST'' or ''LAST'', in any letter case (default ''LAST''; NULL is the default); any other value is an error
';

-- =============================================================================

-- Union-Find with Path Compression

-- =============================================================================

CREATE OR REPLACE FUNCTION pdb_union_find(p_edges JSONB)
RETURNS TABLE(node_id TEXT, component_id TEXT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_parent JSONB := '{}';
    v_rank JSONB := '{}';
    v_edge JSONB;
    v_a TEXT; v_b TEXT;
    v_root_a TEXT; v_root_b TEXT;
    v_key TEXT;
    v_curr TEXT; v_next TEXT;
BEGIN
    PERFORM pdb_json_require(p_edges, 'array', 'p_edges');
    -- Process edges: each element is [node_a, node_b], two non-null
    -- scalars; an element of any other shape would read as two NULLs and
    -- drop out, so it is refused.
    FOR v_edge IN SELECT * FROM jsonb_array_elements(p_edges) LOOP
        IF jsonb_typeof(v_edge) IS DISTINCT FROM 'array'
           OR jsonb_array_length(v_edge) <> 2
           OR jsonb_typeof(v_edge->0) IN ('object', 'array', 'null')
           OR jsonb_typeof(v_edge->1) IN ('object', 'array', 'null') THEN
            RAISE EXCEPTION 'an edge of p_edges must be a pair of node ids, [a, b], not %', v_edge
                USING ERRCODE = 'invalid_parameter_value';
        END IF;
        v_a := v_edge->>0;
        v_b := v_edge->>1;
        -- Initialize if needed
        IF NOT v_parent ? v_a THEN v_parent := v_parent || jsonb_build_object(v_a, v_a); v_rank := v_rank || jsonb_build_object(v_a, 0); END IF;
        IF NOT v_parent ? v_b THEN v_parent := v_parent || jsonb_build_object(v_b, v_b); v_rank := v_rank || jsonb_build_object(v_b, 0); END IF;
        -- Find root with path compression for a
        v_curr := v_a;
        WHILE (v_parent->>v_curr) != v_curr LOOP v_curr := v_parent->>v_curr; END LOOP;
        v_root_a := v_curr;
        -- Compress path for a
        v_curr := v_a;
        WHILE v_curr != v_root_a LOOP
            v_next := v_parent->>v_curr;
            v_parent := v_parent || jsonb_build_object(v_curr, v_root_a);
            v_curr := v_next;
        END LOOP;
        -- Find root with path compression for b
        v_curr := v_b;
        WHILE (v_parent->>v_curr) != v_curr LOOP v_curr := v_parent->>v_curr; END LOOP;
        v_root_b := v_curr;
        -- Compress path for b
        v_curr := v_b;
        WHILE v_curr != v_root_b LOOP
            v_next := v_parent->>v_curr;
            v_parent := v_parent || jsonb_build_object(v_curr, v_root_b);
            v_curr := v_next;
        END LOOP;
        -- Union by rank
        IF v_root_a != v_root_b THEN
            IF (v_rank->>v_root_a)::int > (v_rank->>v_root_b)::int THEN
                v_parent := v_parent || jsonb_build_object(v_root_b, v_root_a);
            ELSIF (v_rank->>v_root_a)::int < (v_rank->>v_root_b)::int THEN
                v_parent := v_parent || jsonb_build_object(v_root_a, v_root_b);
            ELSE
                v_parent := v_parent || jsonb_build_object(v_root_b, v_root_a);
                v_rank := v_rank || jsonb_build_object(v_root_a, (v_rank->>v_root_a)::int + 1);
            END IF;
        END IF;
    END LOOP;
    -- Return results with final root compression
    FOR v_key IN SELECT * FROM jsonb_object_keys(v_parent) LOOP
        v_curr := v_key;
        WHILE (v_parent->>v_curr) != v_curr LOOP v_curr := v_parent->>v_curr; END LOOP;
        node_id := v_key;
        component_id := v_curr;
        RETURN NEXT;
    END LOOP;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION pdb_count_components(p_edges JSONB)
RETURNS INTEGER 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_count INTEGER;
BEGIN
    PERFORM pdb_json_require(p_edges, 'array', 'p_edges');
    SELECT count(DISTINCT component_id) INTO v_count FROM pdb_union_find(p_edges);
    RETURN v_count;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

COMMENT ON FUNCTION pdb_union_find(JSONB) IS 'Union-Find with path compression and union by rank. Input: [[a,b],[c,d],...].';
COMMENT ON FUNCTION pdb_count_components(JSONB) IS 'Count connected components using union-find.';

-- =============================================================================

-- Cursor-Based (Keyset) Pagination

-- =============================================================================

CREATE OR REPLACE FUNCTION pdb_keyset_paginate(
    p_table TEXT,
    p_order_column TEXT,
    p_direction TEXT DEFAULT 'ASC',
    p_after TEXT DEFAULT NULL,
    p_limit INTEGER DEFAULT 20
)
RETURNS TABLE(data JSONB, next_cursor TEXT, has_more BOOLEAN)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_where TEXT := 'TRUE';
    v_op TEXT;
    v_sql TEXT;
    v_rows JSONB;
    v_count INTEGER;
    v_last_val TEXT;
    v_dir TEXT := pdb_sql_keyword(coalesce(p_direction, 'ASC'), ARRAY['ASC', 'DESC']);
BEGIN
    -- Direction determines comparison operator (the direction is a keyword
    -- from an allowlist: anything but ASC or DESC is refused)
    IF v_dir = 'DESC' THEN
        v_op := '<';
    ELSE
        v_op := '>';
    END IF;

    -- Build WHERE clause.  p_order_column quoted as identifier; p_after
    -- quoted as literal.  Both via format()'s safe %I/%L specifiers, NOT
    -- raw concatenation.
    IF p_after IS NOT NULL THEN
        v_where := format('%I %s %L', p_order_column, v_op, p_after);
    END IF;

    -- NOTE: no raw-SQL filter parameter.  Concatenating caller text into
    -- this WHERE clause is a classic injection vector; callers needing
    -- additional filtering should wrap the function's output or build a
    -- view on top.

    -- Fetch limit+1 rows to check has_more
    v_sql := format(
        'SELECT jsonb_agg(_pdb_row_jsonb(t)) FROM (SELECT * FROM %I WHERE %s ORDER BY %I %s LIMIT %s) t',
        p_table, v_where, p_order_column, v_dir, p_limit + 1
    );
    EXECUTE v_sql INTO v_rows;

    v_rows := COALESCE(v_rows, '[]'::jsonb);
    v_count := jsonb_array_length(v_rows);

    -- Check if there are more rows
    IF v_count > p_limit THEN
        -- Remove the extra row
        v_rows := v_rows - p_limit;
        has_more := TRUE;
        v_last_val := (v_rows->(p_limit - 1))->>p_order_column;
    ELSE
        has_more := FALSE;
        IF v_count > 0 THEN
            v_last_val := (v_rows->(v_count - 1))->>p_order_column;
        END IF;
    END IF;

    data := v_rows;
    next_cursor := v_last_val;
    RETURN NEXT;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_keyset_paginate(TEXT, TEXT, TEXT, TEXT, INTEGER) IS 'Cursor-based keyset pagination for stable, efficient paging through large result sets.  Order column is quoted as identifier; cursor value as literal.

Parameters:
  p_direction: ''ASC'' or ''DESC'', in any letter case (default ''ASC''; NULL is the default); any other value is an error
';

-- Hungarian algorithm functions
CREATE OR REPLACE FUNCTION pdb_hungarian_matching()
RETURNS TABLE(from_node BIGINT, to_node BIGINT, cost DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_hungarian_matching' LANGUAGE C STABLE;

CREATE OR REPLACE FUNCTION pdb_hungarian_cost()
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_hungarian_cost' LANGUAGE C STABLE;

-- pdb_leiden_state — Leiden community detection state
-- Table: (node_id bigint, community_id integer, modularity real)
-- Dropped first: CREATE OR REPLACE cannot change the RETURNS TABLE column
-- types of a definition an older install left (node_id int).

CREATE OR REPLACE FUNCTION pdb_leiden_state()
RETURNS TABLE(node_id bigint, community_id integer, modularity real)
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY SELECT s.node_id, s.community_id, s.modularity
    FROM pdb_leiden_state s ORDER BY s.community_id, s.node_id;
END;
$$;

-- pdb_pagerank_state — PageRank algorithm state
-- Table (core/algorithms.sql): (node_id bigint, score float8)

CREATE OR REPLACE FUNCTION pdb_pagerank_state()
RETURNS TABLE(node_id BIGINT, score float8)
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY SELECT s.node_id, s.score
    FROM pdb_pagerank_state s ORDER BY s.score DESC;
END;
$$;
