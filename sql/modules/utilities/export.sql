-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0
--
-- export.sql -- Moving graph data in and out: imports from SQL, CSV, JSONB and GraphML,
-- exports to Cypher, JSONB and explorer formats, and graph snapshots.

-- ============================================================================

-- Graph Snapshots (Point-in-Time)
-- ============================================================================

CREATE TABLE IF NOT EXISTS pdb_graph_snapshots (
    id SERIAL PRIMARY KEY,
    snapshot_name TEXT NOT NULL UNIQUE,
    created_at TIMESTAMPTZ DEFAULT now(),
    node_count BIGINT,
    edge_count BIGINT,
    metadata JSONB DEFAULT '{}'::JSONB
);

CREATE TABLE IF NOT EXISTS pdb_snapshot_nodes (
    id SERIAL PRIMARY KEY,
    snapshot_id INT NOT NULL,
    node_id BIGINT NOT NULL,
    node_type TEXT,
    properties JSONB,
    node_labels TEXT[]
);

CREATE TABLE IF NOT EXISTS pdb_snapshot_edges (
    id SERIAL PRIMARY KEY,
    snapshot_id INT NOT NULL,
    edge_id BIGINT NOT NULL,
    from_node BIGINT NOT NULL,
    to_node BIGINT NOT NULL,
    edge_type TEXT,
    properties JSONB
);

CREATE INDEX IF NOT EXISTS idx_snap_nodes_sid ON pdb_snapshot_nodes(snapshot_id);
CREATE INDEX IF NOT EXISTS idx_snap_edges_sid ON pdb_snapshot_edges(snapshot_id);

-- A snapshot's rows go with it.  A trigger does this and not a foreign
-- key: pg_dump writes all three tables, a parallel pg_restore loads them
-- in no order, and a foreign key would refuse a snapshot's rows that
-- arrive before the snapshot.  pdb_create_snapshot() writes the snapshot
-- first, so its rows always have one.
CREATE OR REPLACE FUNCTION _pdb_snapshot_rows_follow()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    DELETE FROM pdb_snapshot_nodes WHERE snapshot_id = OLD.id;
    DELETE FROM pdb_snapshot_edges WHERE snapshot_id = OLD.id;
    RETURN NULL;
END $$;

CREATE OR REPLACE TRIGGER pdb_snapshot_rows_follow
    AFTER DELETE ON pdb_graph_snapshots
    FOR EACH ROW EXECUTE FUNCTION _pdb_snapshot_rows_follow();

CREATE OR REPLACE FUNCTION pdb_create_snapshot(
    p_name TEXT,
    p_metadata JSONB DEFAULT '{}'::JSONB
) RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_snap_id INT;
    v_node_count BIGINT;
    v_edge_count BIGINT;
BEGIN
    PERFORM pdb_json_require(p_metadata, 'object', 'p_metadata');
    INSERT INTO pdb_graph_snapshots (snapshot_name, metadata)
    VALUES (p_name, p_metadata)
    RETURNING id INTO v_snap_id;

    INSERT INTO pdb_snapshot_nodes (snapshot_id, node_id, node_type, properties, node_labels)
    SELECT v_snap_id, node_id, node_type, properties, node_labels FROM pdb_nodes;
    GET DIAGNOSTICS v_node_count = ROW_COUNT;

    INSERT INTO pdb_snapshot_edges (snapshot_id, edge_id, from_node, to_node, edge_type, properties)
    SELECT v_snap_id, edge_id, from_node, to_node, edge_type, properties FROM pdb_edges;
    GET DIAGNOSTICS v_edge_count = ROW_COUNT;

    UPDATE pdb_graph_snapshots SET node_count = v_node_count, edge_count = v_edge_count WHERE id = v_snap_id;

    RETURN jsonb_build_object('snapshot_id', v_snap_id, 'name', p_name, 'nodes', v_node_count, 'edges', v_edge_count);
END;
$$;

CREATE OR REPLACE FUNCTION pdb_restore_snapshot(p_name TEXT) RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_snap_id INT;
    v_node_count BIGINT;
    v_edge_count BIGINT;
BEGIN
    SELECT id INTO v_snap_id FROM pdb_graph_snapshots WHERE snapshot_name = p_name;
    IF v_snap_id IS NULL THEN
        RAISE EXCEPTION 'Snapshot not found: %', p_name;
    END IF;

    DELETE FROM pdb_edges;
    DELETE FROM pdb_nodes;

    -- A snapshot taken before labels were kept restores its type as the label.
    INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
    SELECT node_id, node_type, properties, COALESCE(node_labels, ARRAY[node_type])
    FROM pdb_snapshot_nodes WHERE snapshot_id = v_snap_id;
    GET DIAGNOSTICS v_node_count = ROW_COUNT;

    -- Reset sequence to max node_id
    PERFORM setval('pdb_node_id_seq', COALESCE((SELECT MAX(node_id) FROM pdb_nodes), 1));

    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
    SELECT edge_id, from_node, to_node, edge_type, properties FROM pdb_snapshot_edges WHERE snapshot_id = v_snap_id;
    GET DIAGNOSTICS v_edge_count = ROW_COUNT;

    PERFORM setval('pdb_edge_id_seq', COALESCE((SELECT MAX(edge_id) FROM pdb_edges), 1));

    RETURN jsonb_build_object('restored', p_name, 'nodes', v_node_count, 'edges', v_edge_count);
END;
$$;

-- ============================================================================

-- SQL-to-Graph Import

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_import_nodes_from_query(
    p_query TEXT,
    p_node_type TEXT,
    p_id_column TEXT DEFAULT NULL
) RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_count BIGINT := 0;
    v_rec RECORD;
    v_props JSONB;
    v_node_id BIGINT;
BEGIN
    FOR v_rec IN EXECUTE p_query
    LOOP
        v_props := _pdb_row_jsonb(v_rec);
        IF p_id_column IS NOT NULL THEN
            v_props := v_props - p_id_column;
        END IF;
        INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
        VALUES (pdb_next_node_id(), p_node_type, v_props, ARRAY[p_node_type]);
        v_count := v_count + 1;
    END LOOP;
    RETURN jsonb_build_object('imported_nodes', v_count, 'node_type', p_node_type);
END;
$$;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_import_nodes_from_query(text, text, text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_import_edges_from_query(
    p_query TEXT,
    p_edge_type TEXT,
    p_from_column TEXT DEFAULT 'from_node',
    p_to_column TEXT DEFAULT 'to_node'
) RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_count BIGINT := 0;
    v_rec RECORD;
    v_props JSONB;
    v_from BIGINT;
    v_to BIGINT;
BEGIN
    FOR v_rec IN EXECUTE p_query
    LOOP
        v_props := _pdb_row_jsonb(v_rec);
        v_from := (v_props->>p_from_column)::BIGINT;
        v_to := (v_props->>p_to_column)::BIGINT;
        v_props := v_props - p_from_column - p_to_column;
        INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
        VALUES (pdb_next_edge_id(), v_from, v_to, p_edge_type, v_props);
        v_count := v_count + 1;
    END LOOP;
    RETURN jsonb_build_object('imported_edges', v_count, 'edge_type', p_edge_type);
END;
$$;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_import_edges_from_query(text, text, text, text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_table_to_nodes(
    p_table TEXT,
    p_node_type TEXT,
    p_id_column TEXT DEFAULT NULL,
    p_columns TEXT[] DEFAULT NULL
) RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_count BIGINT := 0;
    v_rec RECORD;
    v_props JSONB;
    v_col_list TEXT;
BEGIN
    IF p_columns IS NOT NULL THEN
        v_col_list := pdb_sql_identifier_list(p_columns);
    ELSE
        v_col_list := '*';
    END IF;

    FOR v_rec IN EXECUTE format('SELECT %s FROM %I', v_col_list, p_table)
    LOOP
        v_props := _pdb_row_jsonb(v_rec);
        IF p_id_column IS NOT NULL THEN
            v_props := v_props - p_id_column;
        END IF;
        INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
        VALUES (pdb_next_node_id(), p_node_type, v_props, ARRAY[p_node_type]);
        v_count := v_count + 1;
    END LOOP;
    RETURN jsonb_build_object('imported_nodes', v_count, 'node_type', p_node_type);
END;
$$;

-- Comments
COMMENT ON FUNCTION pdb_create_snapshot(TEXT, JSONB) IS 'Create a point-in-time snapshot of the entire graph.';
COMMENT ON FUNCTION pdb_restore_snapshot(TEXT) IS 'Restore graph state from a named snapshot.';

-- Comments
COMMENT ON FUNCTION pdb_import_nodes_from_query(TEXT, TEXT, TEXT) IS 'Import nodes from an arbitrary SQL query. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
COMMENT ON FUNCTION pdb_import_edges_from_query(TEXT, TEXT, TEXT, TEXT) IS 'Import edges from an arbitrary SQL query. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
COMMENT ON FUNCTION pdb_table_to_nodes(TEXT, TEXT, TEXT, TEXT[]) IS 'Convert a SQL table to graph nodes.';

-- ============================================================================

-- GraphML Import/Export

-- ============================================================================

-- Helper: escape XML special characters

-- Import nodes from GraphML XML string
CREATE OR REPLACE FUNCTION pdb_import_graphml_nodes(
    p_xml TEXT,
    p_default_type TEXT DEFAULT 'Imported'
) RETURNS TABLE(imported_count BIGINT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_count BIGINT := 0;
    v_node_id BIGINT;
    v_node_type TEXT;
    v_props JSONB;
    v_node_text TEXT;
    v_nodes XML[];
    v_xml_doc XML;
    v_id_str TEXT;
    v_data_matches TEXT[];
    v_key TEXT;
    v_val TEXT;
BEGIN
    v_xml_doc := p_xml::xml;
    v_nodes := xpath('//node', v_xml_doc);

    FOR i IN 1..coalesce(array_length(v_nodes, 1), 0) LOOP
        v_node_text := v_nodes[i]::text;

        -- Extract node id from text using regex
        v_id_str := (regexp_match(v_node_text, 'id="([^"]*)"'))[1];
        v_node_id := regexp_replace(v_id_str, '^n', '')::bigint;

        v_node_type := p_default_type;
        v_props := '{}'::jsonb;

        -- Extract data elements using regex
        FOR v_key, v_val IN
            SELECT (regexp_match(m[1], 'key="([^"]*)"'))[1],
                   (regexp_match(m[1], '>([^<]*)</data>'))[1]
            FROM regexp_matches(v_node_text, '<data[^>]*key="[^"]*">[^<]*</data>', 'g') AS t(m)
            WHERE (regexp_match(m[1], '>([^<]*)</data>'))[1] IS NOT NULL
        LOOP
            IF v_key = 'node_type' THEN
                v_node_type := v_val;
            ELSE
                v_props := v_props || jsonb_build_object(v_key, v_val);
            END IF;
        END LOOP;

        -- The id that exists is updated, otherwise inserted (no ON CONFLICT:
        -- it needs a b-tree key, which the node table on the graph access
        -- method does not have).
        UPDATE pdb_nodes SET properties = v_props, node_type = v_node_type
         WHERE node_id = v_node_id;
        IF NOT FOUND THEN
            INSERT INTO pdb_nodes(node_id, node_type, properties, node_labels)
            VALUES (v_node_id, v_node_type, v_props, ARRAY[v_node_type]);
        END IF;

        v_count := v_count + 1;
    END LOOP;

    imported_count := v_count;
    RETURN NEXT;
END;
$$ LANGUAGE plpgsql;
COMMENT ON FUNCTION pdb_import_graphml_nodes(TEXT, TEXT) IS 'Import nodes from GraphML XML string.';

-- ============================================================================

-- Database Dump to Cypher

-- ============================================================================

-- Escape a string for Cypher output (handle special chars including null bytes)
CREATE OR REPLACE FUNCTION pdb_cypher_escape(p_text TEXT)
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- Note: PG text cannot contain null bytes, so no chr(0) handling needed
    RETURN replace(
        replace(
            replace(p_text, E'\\', E'\\\\'),
                '''', E'\\'''),
            E'\n', E'\\n');
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Dump nodes as Cypher CREATE statements
CREATE OR REPLACE FUNCTION pdb_dump_nodes_cypher(
    p_node_type TEXT DEFAULT NULL
) RETURNS TABLE(cypher_statement TEXT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_rec RECORD;
    v_stmt TEXT;
    v_prop RECORD;
    v_props_str TEXT;
BEGIN
    FOR v_rec IN
        SELECT node_id, node_type, properties
        FROM pdb_nodes
        WHERE (p_node_type IS NULL OR node_type = p_node_type)
        ORDER BY node_id
    LOOP
        v_props_str := '';
        FOR v_prop IN
            SELECT key, value FROM jsonb_each(v_rec.properties)
        LOOP
            IF v_props_str != '' THEN
                v_props_str := v_props_str || ', ';
            END IF;
            IF jsonb_typeof(v_prop.value) = 'string' THEN
                v_props_str := v_props_str || v_prop.key || ': ''' || pdb_cypher_escape(v_prop.value #>> '{}') || '''';
            ELSE
                v_props_str := v_props_str || v_prop.key || ': ' || v_prop.value::text;
            END IF;
        END LOOP;

        cypher_statement := 'CREATE (n' || v_rec.node_id || ':' || v_rec.node_type;
        IF v_props_str != '' THEN
            cypher_statement := cypher_statement || ' {' || v_props_str || '}';
        END IF;
        cypher_statement := cypher_statement || ');';
        RETURN NEXT;
    END LOOP;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_cypher_escape(TEXT) IS 'Escape string for Cypher output, stripping null bytes.';
COMMENT ON FUNCTION pdb_dump_nodes_cypher(TEXT) IS 'Dump nodes as Cypher CREATE statements.';

-- ============================================================================

-- Import Progress Tracking

-- ============================================================================

-- Bulk import nodes with progress tracking via task system
CREATE OR REPLACE FUNCTION pdb_import_nodes_batch(
    p_data JSONB,
    p_node_type TEXT DEFAULT 'Imported',
    p_task_id UUID DEFAULT NULL
) RETURNS TABLE(imported BIGINT, skipped BIGINT, errors BIGINT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_imported BIGINT := 0;
    v_skipped BIGINT := 0;
    v_errors BIGINT := 0;
    v_total BIGINT;
    v_item JSONB;
    v_node_id BIGINT;
    v_props JSONB;
    v_rows INTEGER;
    v_constraint TEXT;
BEGIN
    PERFORM pdb_json_require(p_data, 'array', 'p_data');
    v_total := jsonb_array_length(p_data);

    FOR i IN 0..v_total - 1 LOOP
        BEGIN
            v_item := p_data->i;
            v_node_id := (v_item->>'node_id')::bigint;
            v_props := COALESCE(v_item->'properties', v_item - 'node_id' - 'node_type');

            -- A node that exists is skipped (no ON CONFLICT: it needs a
            -- b-tree key, which the node table on the graph access method
            -- does not have).
            INSERT INTO pdb_nodes(node_id, node_type, properties, node_labels)
            SELECT v_node_id, COALESCE(v_item->>'node_type', p_node_type), v_props, ARRAY[COALESCE(v_item->>'node_type', p_node_type)]
            WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes WHERE node_id = v_node_id);
            GET DIAGNOSTICS v_rows = ROW_COUNT;

            IF v_rows > 0 THEN
                v_imported := v_imported + 1;
            ELSE
                v_skipped := v_skipped + 1;
            END IF;

            -- Update progress if task tracking
            IF p_task_id IS NOT NULL AND (i % 100 = 0 OR i = v_total - 1) THEN
                PERFORM pdb_task_progress(p_task_id, (i + 1)::double precision / v_total,
                    format('%s/%s imported', v_imported, v_total));
            END IF;
        EXCEPTION
            WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
            WHEN unique_violation THEN
                -- A concurrent transaction inserted the id first: skipped,
                -- as a node that exists is.  Another key's violation is an
                -- error.
                GET STACKED DIAGNOSTICS v_constraint = CONSTRAINT_NAME;
                IF v_constraint = 'pdb_nodes_pkey' THEN
                    v_skipped := v_skipped + 1;
                ELSE
                    v_errors := v_errors + 1;
                END IF;
            WHEN OTHERS THEN
                v_errors := v_errors + 1;
        END;
    END LOOP;

    imported := v_imported;
    skipped := v_skipped;
    errors := v_errors;
    RETURN NEXT;
END;
$$ LANGUAGE plpgsql;

-- Bulk import edges with progress tracking
CREATE OR REPLACE FUNCTION pdb_import_edges_batch(
    p_data JSONB,
    p_edge_type TEXT DEFAULT 'IMPORTED',
    p_task_id UUID DEFAULT NULL
) RETURNS TABLE(imported BIGINT, skipped BIGINT, errors BIGINT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_imported BIGINT := 0;
    v_skipped BIGINT := 0;
    v_errors BIGINT := 0;
    v_total BIGINT;
    v_item JSONB;
    v_from BIGINT;
    v_to BIGINT;
BEGIN
    PERFORM pdb_json_require(p_data, 'array', 'p_data');
    v_total := jsonb_array_length(p_data);

    FOR i IN 0..v_total - 1 LOOP
        BEGIN
            v_item := p_data->i;
            v_from := (v_item->>'from_node')::bigint;
            v_to := (v_item->>'to_node')::bigint;

            INSERT INTO pdb_edges(edge_id, edge_type, from_node, to_node, properties)
            VALUES (pdb_next_edge_id(),
                    COALESCE(v_item->>'edge_type', p_edge_type),
                    v_from, v_to,
                    COALESCE(v_item->'properties', '{}'::jsonb));
            v_imported := v_imported + 1;

            IF p_task_id IS NOT NULL AND (i % 100 = 0 OR i = v_total - 1) THEN
                PERFORM pdb_task_progress(p_task_id, (i + 1)::double precision / v_total,
                    format('%s/%s imported', v_imported, v_total));
            END IF;
        EXCEPTION
            WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
            WHEN OTHERS THEN
            v_errors := v_errors + 1;
        END;
    END LOOP;

    imported := v_imported;
    skipped := v_skipped;
    errors := v_errors;
    RETURN NEXT;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_import_nodes_batch(JSONB, TEXT, UUID) IS 'Bulk import nodes with progress tracking.';
COMMENT ON FUNCTION pdb_import_edges_batch(JSONB, TEXT, UUID) IS 'Bulk import edges with progress tracking.';

-- ============================================================================

-- Bulk CSV Loading Utility

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_bulk_load_nodes(
    p_data JSONB,
    p_node_type TEXT DEFAULT 'Default'
) RETURNS INTEGER 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_elem JSONB;
    v_count INTEGER := 0;
BEGIN
    PERFORM pdb_json_require(p_data, 'array', 'p_data');
    FOR v_elem IN SELECT jsonb_array_elements(p_data) LOOP
        INSERT INTO pdb_nodes(node_id, node_type, properties, node_labels) VALUES (pdb_next_node_id(), p_node_type, v_elem, ARRAY[p_node_type]);
        v_count := v_count + 1;
    END LOOP;
    RETURN v_count;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_bulk_load_edges(
    p_data JSONB
) RETURNS INTEGER 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_elem JSONB;
    v_count INTEGER := 0;
    v_src BIGINT;
    v_tgt BIGINT;
    v_type TEXT;
    v_props JSONB;
BEGIN
    PERFORM pdb_json_require(p_data, 'array', 'p_data');
    FOR v_elem IN SELECT jsonb_array_elements(p_data) LOOP
        v_src := (v_elem->>'source')::bigint;
        v_tgt := (v_elem->>'target')::bigint;
        v_type := COALESCE(v_elem->>'type', 'RELATED_TO');
        v_props := COALESCE(v_elem->'properties', '{}'::jsonb);
        INSERT INTO pdb_edges(edge_id, from_node, to_node, edge_type, properties)
        VALUES (pdb_next_edge_id(), v_src, v_tgt, v_type, v_props);
        v_count := v_count + 1;
    END LOOP;
    RETURN v_count;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_bulk_load_nodes(JSONB, TEXT) IS 'Bulk load nodes from a JSONB array.';
COMMENT ON FUNCTION pdb_bulk_load_edges(JSONB) IS 'Bulk load edges from a JSONB array.';

-- ============================================================================

-- Graph Explorer Data Export

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_neighborhood_json(p_node_id BIGINT, p_depth INTEGER DEFAULT 1)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_nodes JSONB;
    v_links JSONB;
    v_node_ids BIGINT[];
BEGIN
    WITH RECURSIVE neighbors AS (
        SELECT p_node_id AS nid, 0 AS depth
        UNION
        SELECT CASE WHEN e.from_node = n.nid THEN e.to_node ELSE e.from_node END, n.depth + 1
        FROM neighbors n
        JOIN plexaridb._pdb_scope_edges() e ON (e.from_node = n.nid OR e.to_node = n.nid)
        WHERE n.depth < p_depth
    )
    SELECT array_agg(DISTINCT nid) INTO v_node_ids FROM neighbors;

    SELECT jsonb_agg(jsonb_build_object('id', node_id, 'label', node_type, 'properties', properties))
    INTO v_nodes FROM plexaridb._pdb_scope_nodes() WHERE node_id = ANY(v_node_ids);

    SELECT jsonb_agg(jsonb_build_object('source', from_node, 'target', to_node, 'type', edge_type))
    INTO v_links FROM plexaridb._pdb_scope_edges()
    WHERE from_node = ANY(v_node_ids) AND to_node = ANY(v_node_ids);

    RETURN jsonb_build_object('nodes', COALESCE(v_nodes, '[]'::jsonb), 'links', COALESCE(v_links, '[]'::jsonb));
END;
$$ LANGUAGE plpgsql;
COMMENT ON FUNCTION pdb_neighborhood_json(BIGINT, INTEGER) IS 'Export neighborhood subgraph as JSON.';

-- =============================================================================

-- Bulk CSV Import Functions

-- =============================================================================

CREATE OR REPLACE FUNCTION pdb_import_nodes_csv(
    p_file_path TEXT,
    p_node_type TEXT,
    p_graph_id INTEGER DEFAULT 1,
    p_delimiter TEXT DEFAULT ',',
    p_header BOOLEAN DEFAULT TRUE
)
RETURNS TABLE(imported_count BIGINT, node_type TEXT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_temp TEXT := 'pdb_import_tmp_' || md5(random()::text);
    v_count BIGINT;
BEGIN
    -- Create temp table and load CSV as text lines
    EXECUTE format('CREATE TEMP TABLE %I (line TEXT)', v_temp);
    BEGIN
        EXECUTE format('COPY %I FROM %L WITH (FORMAT text)', v_temp, p_file_path);
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN
        EXECUTE format('DROP TABLE IF EXISTS %I', v_temp);
        RAISE EXCEPTION 'Failed to read file %: %', p_file_path, SQLERRM;
    END;

    -- Parse CSV lines into nodes
    IF p_header THEN
        EXECUTE format(
            'WITH headers AS (
                SELECT string_to_array((SELECT line FROM %I LIMIT 1), %L) AS cols
            ),
            data_rows AS (
                SELECT line, row_number() OVER () AS rn FROM %I
            )
            INSERT INTO pdb_nodes (node_id, node_type, node_labels, graph_id, properties)
            SELECT pdb_next_node_id(), %L, ARRAY[%L], %s,
                (SELECT jsonb_object_agg(
                    trim(h.cols[idx]),
                    trim(vals[idx])
                ) FROM generate_subscripts(h.cols, 1) idx,
                     headers h,
                     LATERAL (SELECT string_to_array(d.line, %L) AS vals) v
                WHERE vals[idx] IS NOT NULL)
            FROM data_rows d, headers h
            WHERE d.rn > 1',
            v_temp, p_delimiter, v_temp, p_node_type, p_node_type, p_graph_id, p_delimiter
        );
    END IF;

    GET DIAGNOSTICS v_count = ROW_COUNT;
    EXECUTE format('DROP TABLE IF EXISTS %I', v_temp);

    imported_count := v_count;
    node_type := p_node_type;
    RETURN NEXT;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_export_nodes_jsonb(
    p_node_type TEXT DEFAULT NULL,
    p_graph_id INTEGER DEFAULT 1
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result JSONB;
BEGIN
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object('node_id', n.node_id, 'node_type', n.node_type, 'properties', n.properties)
    ), '[]'::jsonb)
    INTO v_result
    FROM pdb_nodes n
    WHERE pdb_node_in_graph_id(n.node_id, p_graph_id)
      AND (p_node_type IS NULL OR n.node_type = p_node_type);
    RETURN v_result;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_import_nodes_csv(TEXT, TEXT, INTEGER, TEXT, BOOLEAN) IS 'Import nodes from a CSV file into the graph.';
COMMENT ON FUNCTION pdb_export_nodes_jsonb(TEXT, INTEGER) IS 'Export graph nodes as a JSONB array.';
