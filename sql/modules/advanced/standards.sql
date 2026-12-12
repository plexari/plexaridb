-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- GQL Schema DDL
--
-- ISO GQL CREATE GRAPH TYPE / CREATE PROPERTY GRAPH support.
-- Defines reusable graph schemas (types) and creates graphs assigned to
-- them.  Nothing enforces a type on write: pdb_gql_validate_graph checks a
-- graph against its type on request.
--
-- Usage:
--   SELECT pdb_gql_create_graph_type('social_network',
--       '[{"label":"Person","properties":{"name":"string","age":"integer"}},
--         {"label":"Company","properties":{"name":"string"}}]'::jsonb,
--       '[{"type":"WORKS_AT","from":"Person","to":"Company","properties":{"since":"integer"}},
--         {"type":"KNOWS","from":"Person","to":"Person"}]'::jsonb);
--
--   SELECT pdb_gql_create_property_graph('my_social', 'social_network');
--   SELECT * FROM pdb_gql_show_graph_types();
--   SELECT pdb_gql_validate_graph('my_social', 'social_network');
--   SELECT pdb_gql_drop_graph_type('social_network');
-- ============================================================================

-- Graph type catalog
CREATE TABLE IF NOT EXISTS pdb_graph_types (
    type_name    TEXT PRIMARY KEY,
    node_types   JSONB NOT NULL DEFAULT '[]'::jsonb,
    edge_types   JSONB NOT NULL DEFAULT '[]'::jsonb,
    constraints  JSONB DEFAULT '{}'::jsonb,
    created_by   TEXT DEFAULT current_user,
    created_at   TIMESTAMPTZ DEFAULT now()
);

-- Track which graphs use which types
CREATE TABLE IF NOT EXISTS pdb_graph_type_assignments (
    graph_name   TEXT NOT NULL,
    type_name    TEXT NOT NULL,
    assigned_at  TIMESTAMPTZ DEFAULT now(),
    PRIMARY KEY (graph_name)
);

-- A graph type that a graph uses stays.  A trigger holds this and not a
-- foreign key: pg_dump writes both tables, a parallel pg_restore loads
-- them in no order, and a foreign key would refuse an assignment that
-- arrives before its type.  pdb_gql_create_property_graph() checks that
-- the type exists before it writes the assignment.
CREATE OR REPLACE FUNCTION _pdb_graph_type_in_use()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM pdb_graph_type_assignments a WHERE a.type_name = OLD.type_name) THEN
        RAISE EXCEPTION 'graph type "%" is still the type of a property graph', OLD.type_name
            USING ERRCODE = 'foreign_key_violation';
    END IF;
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END $$;

CREATE OR REPLACE TRIGGER pdb_graph_type_in_use
    BEFORE DELETE ON pdb_graph_types
    FOR EACH ROW EXECUTE FUNCTION _pdb_graph_type_in_use();
CREATE OR REPLACE TRIGGER pdb_graph_type_renamed_in_use
    BEFORE UPDATE OF type_name ON pdb_graph_types
    FOR EACH ROW WHEN (OLD.type_name IS DISTINCT FROM NEW.type_name)
    EXECUTE FUNCTION _pdb_graph_type_in_use();

-- ============================================================================
-- pdb_gql_create_graph_type — define a reusable graph schema
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_gql_create_graph_type(
    p_type_name   TEXT,
    p_node_types  JSONB DEFAULT '[]'::jsonb,
    p_edge_types  JSONB DEFAULT '[]'::jsonb,
    p_constraints JSONB DEFAULT '{}'::jsonb
) RETURNS TEXT
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM pdb_json_require(p_constraints, 'object', 'p_constraints');
    IF p_type_name IS NULL OR length(trim(p_type_name)) = 0 THEN
        RAISE EXCEPTION 'Graph type name cannot be empty';
    END IF;

    -- Validate node_types structure
    IF jsonb_typeof(p_node_types) != 'array' THEN
        RAISE EXCEPTION 'node_types must be a JSON array';
    END IF;

    -- Validate each node type has a label
    DECLARE
        v_nt JSONB;
    BEGIN
        FOR v_nt IN SELECT * FROM jsonb_array_elements(p_node_types) LOOP
            IF NOT v_nt ? 'label' THEN
                RAISE EXCEPTION 'Each node type must have a "label" field';
            END IF;
        END LOOP;
    END;

    -- Validate edge_types structure
    IF jsonb_typeof(p_edge_types) != 'array' THEN
        RAISE EXCEPTION 'edge_types must be a JSON array';
    END IF;

    DECLARE
        v_et JSONB;
    BEGIN
        FOR v_et IN SELECT * FROM jsonb_array_elements(p_edge_types) LOOP
            IF NOT v_et ? 'type' THEN
                RAISE EXCEPTION 'Each edge type must have a "type" field';
            END IF;
        END LOOP;
    END;

    INSERT INTO pdb_graph_types (type_name, node_types, edge_types, constraints)
    VALUES (p_type_name, p_node_types, p_edge_types, p_constraints)
    ON CONFLICT (type_name) DO UPDATE SET
        node_types = EXCLUDED.node_types,
        edge_types = EXCLUDED.edge_types,
        constraints = EXCLUDED.constraints,
        created_at = now();

    RETURN format('Graph type "%s" created with %s node types and %s edge types',
                  p_type_name,
                  jsonb_array_length(p_node_types),
                  jsonb_array_length(p_edge_types));
END;
$$;

-- ============================================================================
-- pdb_gql_create_property_graph — create a graph conforming to a type
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_gql_create_property_graph(
    p_graph_name TEXT,
    p_type_name  TEXT
) RETURNS TEXT
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_graph_id INTEGER;
BEGIN
    -- Verify type exists
    IF NOT EXISTS (SELECT 1 FROM pdb_graph_types WHERE type_name = p_type_name) THEN
        RAISE EXCEPTION 'Graph type "%" does not exist', p_type_name;
    END IF;

    -- Create the graph namespace
    SELECT graph_id INTO v_graph_id
    FROM pdb_graphs WHERE graph_name = p_graph_name;
    IF v_graph_id IS NULL THEN
        v_graph_id := pdb_create_graph(p_graph_name);
    END IF;

    -- Record the type assignment
    INSERT INTO pdb_graph_type_assignments (graph_name, type_name)
    VALUES (p_graph_name, p_type_name)
    ON CONFLICT (graph_name) DO UPDATE SET
        type_name = EXCLUDED.type_name,
        assigned_at = now();

    RETURN format('Property graph "%s" created with type "%s" (graph_id=%s)',
                  p_graph_name, p_type_name, v_graph_id);
END;
$$;

-- ============================================================================
-- pdb_gql_show_graph_types — list all defined graph types
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_gql_show_graph_types()
RETURNS TABLE(
    type_name     TEXT,
    node_type_count INTEGER,
    edge_type_count INTEGER,
    node_labels   TEXT[],
    edge_labels   TEXT[],
    graphs_using  BIGINT,
    created_at    TIMESTAMPTZ
)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT
        gt.type_name,
        jsonb_array_length(gt.node_types)::integer,
        jsonb_array_length(gt.edge_types)::integer,
        ARRAY(SELECT e->>'label' FROM jsonb_array_elements(gt.node_types) e),
        ARRAY(SELECT e->>'type' FROM jsonb_array_elements(gt.edge_types) e),
        (SELECT count(*) FROM pdb_graph_type_assignments a WHERE a.type_name = gt.type_name),
        gt.created_at
    FROM pdb_graph_types gt
    ORDER BY gt.type_name;
END;
$$;

-- ============================================================================
-- pdb_gql_drop_graph_type — remove a graph type definition
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_gql_drop_graph_type(p_type_name TEXT)
RETURNS TEXT
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_usage BIGINT;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pdb_graph_types WHERE type_name = p_type_name) THEN
        RAISE EXCEPTION 'Graph type "%" does not exist', p_type_name;
    END IF;

    -- Check if any graphs still use this type
    SELECT count(*) INTO v_usage
    FROM pdb_graph_type_assignments WHERE type_name = p_type_name;
    IF v_usage > 0 THEN
        RAISE EXCEPTION 'Cannot drop graph type "%": % graph(s) still using it',
                        p_type_name, v_usage;
    END IF;

    DELETE FROM pdb_graph_types WHERE type_name = p_type_name;
    RETURN format('Graph type "%s" dropped', p_type_name);
END;
$$;

-- ============================================================================
-- pdb_gql_validate_graph — check if a graph conforms to its assigned type
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_gql_validate_graph(
    p_graph_name TEXT,
    p_type_name  TEXT DEFAULT NULL
) RETURNS JSONB
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_graph_id    INTEGER;
    v_type_name   TEXT;
    v_type        RECORD;
    v_violations  JSONB := '[]'::jsonb;
    v_nt          JSONB;
    v_et          JSONB;
    v_label       TEXT;
    v_etype       TEXT;
    v_prop_key    TEXT;
    v_count       BIGINT;
    v_missing     BIGINT;
BEGIN
    -- An integrity check must see every relationship; for a caller row
    -- security restricts, a hidden end would read as a violation.
    PERFORM plexaridb._pdb_scope_refuse_restricted('pdb_gql_validate_graph');
    -- Resolve graph
    SELECT graph_id INTO v_graph_id
    FROM pdb_graphs WHERE graph_name = p_graph_name;
    IF v_graph_id IS NULL THEN
        RAISE EXCEPTION 'Graph "%" does not exist', p_graph_name;
    END IF;

    -- Resolve type
    v_type_name := p_type_name;
    IF v_type_name IS NULL THEN
        SELECT type_name INTO v_type_name
        FROM pdb_graph_type_assignments WHERE graph_name = p_graph_name;
        IF v_type_name IS NULL THEN
            RETURN jsonb_build_object(
                'valid', true,
                'message', 'No graph type assigned — no schema to validate against'
            );
        END IF;
    END IF;

    SELECT * INTO v_type FROM pdb_graph_types WHERE type_name = v_type_name;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Graph type "%" does not exist', v_type_name;
    END IF;

    -- Check node types: verify expected labels exist
    FOR v_nt IN SELECT * FROM jsonb_array_elements(v_type.node_types) LOOP
        v_label := v_nt->>'label';

        SELECT count(*) INTO v_count
        FROM pdb_nodes n
        WHERE pdb_node_in_graph_id(n.node_id, v_graph_id) AND n.node_type = v_label;

        IF v_count = 0 THEN
            v_violations := v_violations || jsonb_build_object(
                'type', 'missing_label',
                'severity', 'warning',
                'label', v_label,
                'message', format('No nodes with label "%s" found', v_label)
            );
        END IF;

        -- Check required properties
        IF v_nt ? 'properties' THEN
            FOR v_prop_key IN SELECT jsonb_object_keys(v_nt->'properties') LOOP
                SELECT count(*) INTO v_missing
                FROM pdb_nodes n
                WHERE pdb_node_in_graph_id(n.node_id, v_graph_id)
                  AND n.node_type = v_label
                  AND NOT n.properties ? v_prop_key;

                IF v_missing > 0 THEN
                    v_violations := v_violations || jsonb_build_object(
                        'type', 'missing_property',
                        'severity', 'error',
                        'label', v_label,
                        'property', v_prop_key,
                        'count', v_missing,
                        'message', format('%s "%s" nodes missing property "%s"',
                                         v_missing, v_label, v_prop_key)
                    );
                END IF;
            END LOOP;
        END IF;
    END LOOP;

    -- Check edge types: verify expected relationship types exist
    FOR v_et IN SELECT * FROM jsonb_array_elements(v_type.edge_types) LOOP
        v_etype := v_et->>'type';

        SELECT count(*) INTO v_count
        FROM pdb_edges e
        WHERE pdb_edge_in_graph_id(e.edge_id, v_graph_id) AND e.edge_type = v_etype;

        IF v_count = 0 THEN
            v_violations := v_violations || jsonb_build_object(
                'type', 'missing_edge_type',
                'severity', 'warning',
                'edge_type', v_etype,
                'message', format('No edges with type "%s" found', v_etype)
            );
        END IF;

        -- Check from/to label constraints if specified
        IF v_et ? 'from' AND v_et ? 'to' THEN
            SELECT count(*) INTO v_count
            FROM pdb_edges e
            JOIN pdb_nodes src ON src.node_id = e.from_node
            JOIN pdb_nodes tgt ON tgt.node_id = e.to_node
            WHERE pdb_edge_in_graph_id(e.edge_id, v_graph_id) AND e.edge_type = v_etype
              AND (src.node_type != (v_et->>'from') OR tgt.node_type != (v_et->>'to'));

            IF v_count > 0 THEN
                v_violations := v_violations || jsonb_build_object(
                    'type', 'wrong_endpoint_labels',
                    'severity', 'error',
                    'edge_type', v_etype,
                    'expected_from', v_et->>'from',
                    'expected_to', v_et->>'to',
                    'count', v_count,
                    'message', format('%s "%s" edges have wrong endpoint labels', v_count, v_etype)
                );
            END IF;
        END IF;
    END LOOP;

    RETURN jsonb_build_object(
        'graph', p_graph_name,
        'type', v_type_name,
        'valid', jsonb_array_length(v_violations) = 0,
        'violation_count', jsonb_array_length(v_violations),
        'violations', v_violations
    );
END;
$$;

COMMENT ON TABLE pdb_graph_types IS 'GQL graph type definitions (ISO/IEC 39075:2024 CREATE GRAPH TYPE).';
COMMENT ON FUNCTION pdb_gql_create_graph_type(TEXT, JSONB, JSONB, JSONB) IS 'Define a reusable graph schema type with node labels, edge types, and property schemas.';
COMMENT ON FUNCTION pdb_gql_create_property_graph(TEXT, TEXT) IS 'Create a graph namespace conforming to a graph type (ISO GQL CREATE PROPERTY GRAPH).';
COMMENT ON FUNCTION pdb_gql_show_graph_types() IS 'List all defined graph types with usage counts.';
COMMENT ON FUNCTION pdb_gql_drop_graph_type(TEXT) IS 'Remove a graph type definition (fails if graphs still use it).';
COMMENT ON FUNCTION pdb_gql_validate_graph(TEXT, TEXT) IS 'Validate a graph against its type schema — returns violations.';
-- ============================================================================
-- GQL Functions & Expressions
--
-- ISO GQL standard functions: ELEMENT_ID, value_type, IS TYPED support,
-- and LABEL() convenience function.
--
-- These are SQL-level functions callable from Cypher via CALL or directly.
-- ============================================================================

-- ============================================================================
-- pdb_gql_element_id — returns the internal ID of a node or edge (GQL ELEMENT_ID)
-- ============================================================================
-- A node or relationship value: a map holding its id (_id, or node_id /
-- edge_id as a table row has it) or one of the keys the calling accessor
-- reads (p_keys).  Asked of any other value, the GQL accessors below would
-- answer NULL or no labels as though the entity had none, so they refuse
-- it, naming the argument.  A NULL passes, for the accessor's NULL result.
CREATE OR REPLACE FUNCTION _pdb_require_gql_entity(p_value JSONB, p_name TEXT,
                                                   p_keys TEXT[])
RETURNS VOID
LANGUAGE plpgsql IMMUTABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_value IS NOT NULL
       AND (jsonb_typeof(p_value) <> 'object'
            OR NOT (p_value ?| (ARRAY['_id', 'node_id', 'edge_id'] || p_keys))) THEN
        RAISE EXCEPTION '% must be a node or relationship, not %', p_name, p_value
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
END
$$;

CREATE OR REPLACE FUNCTION pdb_gql_element_id(p_entity JSONB)
RETURNS BIGINT
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM _pdb_require_gql_entity(p_entity, 'p_entity', ARRAY[]::text[]);
    -- Nodes have _id, edges have _id
    IF p_entity ? '_id' THEN
        RETURN (p_entity->>'_id')::bigint;
    END IF;
    -- Fallback: check for node_id or edge_id
    IF p_entity ? 'node_id' THEN
        RETURN (p_entity->>'node_id')::bigint;
    END IF;
    IF p_entity ? 'edge_id' THEN
        RETURN (p_entity->>'edge_id')::bigint;
    END IF;
    RETURN NULL;
END;
$$;

-- ============================================================================
-- pdb_gql_value_type — returns the GQL type name of a JSONB value
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_gql_value_type(p_value JSONB)
RETURNS TEXT
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_value IS NULL THEN RETURN 'NULL'; END IF;

    -- Check for graph entity types (nodes and edges have _id)
    IF p_value ? '_id' THEN
        IF p_value ? '_labels' OR p_value ? '_label' THEN
            RETURN 'NODE';
        END IF;
        IF p_value ? '_type' AND (p_value ? '_start' OR p_value ? '_end') THEN
            RETURN 'EDGE';
        END IF;
    END IF;

    -- Check for path type (array of nodes/edges)
    IF jsonb_typeof(p_value) = 'array' AND jsonb_array_length(p_value) > 0 THEN
        DECLARE
            v_first JSONB := p_value->0;
        BEGIN
            IF v_first ? '_id' AND (v_first ? '_labels' OR v_first ? '_type') THEN
                RETURN 'PATH';
            END IF;
        END;
    END IF;

    -- Standard JSON types → GQL types
    CASE jsonb_typeof(p_value)
        WHEN 'string' THEN RETURN 'STRING';
        WHEN 'number' THEN
            IF p_value::text ~ '^\-?[0-9]+$' THEN RETURN 'INTEGER';
            ELSE RETURN 'FLOAT';
            END IF;
        WHEN 'boolean' THEN RETURN 'BOOLEAN';
        WHEN 'array' THEN RETURN 'LIST';
        WHEN 'object' THEN RETURN 'MAP';
        WHEN 'null' THEN RETURN 'NULL';
        ELSE RETURN 'ANY';
    END CASE;
END;
$$;

-- ============================================================================
-- pdb_gql_is_typed — check if a value matches a GQL type name
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_gql_is_typed(p_value JSONB, p_type_name TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_actual TEXT;
BEGIN
    v_actual := pdb_gql_value_type(p_value);
    RETURN upper(v_actual) = upper(p_type_name);
END;
$$;

-- ============================================================================
-- pdb_gql_label — return the primary label of a node (single string)
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_gql_label(p_node JSONB)
RETURNS TEXT
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM _pdb_require_gql_entity(p_node, 'p_node', ARRAY['_labels', '_label']);
    -- Try _labels array first
    IF p_node ? '_labels' AND jsonb_typeof(p_node->'_labels') = 'array'
       AND jsonb_array_length(p_node->'_labels') > 0 THEN
        RETURN p_node->'_labels'->>0;
    END IF;
    -- Try _label string
    IF p_node ? '_label' THEN
        RETURN p_node->>'_label';
    END IF;
    -- Fallback: try node_type from direct table query
    RETURN NULL;
END;
$$;

-- ============================================================================
-- pdb_gql_labels — return all labels of a node as text array
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_gql_labels(p_node JSONB)
RETURNS TEXT[]
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM _pdb_require_gql_entity(p_node, 'p_node', ARRAY['_labels', '_label']);
    IF p_node ? '_labels' AND jsonb_typeof(p_node->'_labels') = 'array' THEN
        RETURN ARRAY(SELECT jsonb_array_elements_text(p_node->'_labels'));
    END IF;
    IF p_node ? '_label' THEN
        RETURN ARRAY[p_node->>'_label'];
    END IF;
    RETURN '{}'::text[];
END;
$$;

-- ============================================================================
-- pdb_gql_type — return the type of an edge (string)
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_gql_type(p_edge JSONB)
RETURNS TEXT
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM _pdb_require_gql_entity(p_edge, 'p_edge', ARRAY['_type', 'edge_type']);
    IF p_edge ? '_type' THEN
        RETURN p_edge->>'_type';
    END IF;
    IF p_edge ? 'edge_type' THEN
        RETURN p_edge->>'edge_type';
    END IF;
    RETURN NULL;
END;
$$;

-- ============================================================================
-- pdb_gql_start_node / pdb_gql_end_node — edge endpoint IDs
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_gql_start_node(p_edge JSONB)
RETURNS BIGINT
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM _pdb_require_gql_entity(p_edge, 'p_edge', ARRAY['_start', 'from_node']);
    IF p_edge ? '_start' THEN RETURN (p_edge->>'_start')::bigint; END IF;
    IF p_edge ? 'from_node' THEN RETURN (p_edge->>'from_node')::bigint; END IF;
    RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_gql_end_node(p_edge JSONB)
RETURNS BIGINT
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM _pdb_require_gql_entity(p_edge, 'p_edge', ARRAY['_end', 'to_node']);
    IF p_edge ? '_end' THEN RETURN (p_edge->>'_end')::bigint; END IF;
    IF p_edge ? 'to_node' THEN RETURN (p_edge->>'to_node')::bigint; END IF;
    RETURN NULL;
END;
$$;

-- Comments
COMMENT ON FUNCTION pdb_gql_element_id(JSONB) IS 'GQL ELEMENT_ID() — returns internal ID of a node or edge.';
COMMENT ON FUNCTION pdb_gql_value_type(JSONB) IS 'GQL value_type() — returns type name: STRING, INTEGER, FLOAT, BOOLEAN, LIST, MAP, NULL, NODE, EDGE, PATH.';
COMMENT ON FUNCTION pdb_gql_is_typed(JSONB, TEXT) IS 'GQL IS TYPED — returns true if value matches the given GQL type name.';
COMMENT ON FUNCTION pdb_gql_label(JSONB) IS 'GQL LABEL() — returns the primary label of a node.';
COMMENT ON FUNCTION pdb_gql_labels(JSONB) IS 'GQL LABELS() — returns all labels of a node as text array.';
COMMENT ON FUNCTION pdb_gql_type(JSONB) IS 'GQL TYPE() — returns the type of an edge.';
COMMENT ON FUNCTION pdb_gql_start_node(JSONB) IS 'GQL START_NODE() — returns the source node ID of an edge.';
COMMENT ON FUNCTION pdb_gql_end_node(JSONB) IS 'GQL END_NODE() — returns the target node ID of an edge.';
-- ============================================================================
-- Graph Federated Queries
--
-- Query remote graph databases from within PlexariDB. Supports Neo4j HTTP API
-- and extensible driver model. Sends requests through the http extension,
-- and refuses when it is not installed.
--
-- A source is a foreign server, pdb_fed_<name>, on the foreign-data wrapper
-- plexaridb_federated, which has no handler: it holds catalog entries only
-- and no foreign table can read through it.  The server's options are the
-- URL and the driver.  A credential is a user mapping (options user and
-- password), PostgreSQL's own store, as postgres_fdw uses it: each role
-- registers and presents its own, pg_user_mappings shows a mapping's options
-- only to the mapped role, the server's owner (for a PUBLIC mapping) and a
-- superuser, and the extension keeps no copy.  The password is plain text
-- in pg_user_mapping and in a dump.
--
-- Usage:
--   SELECT pdb_federated_connect('neo4j_prod', 'https://neo4j:7473', 'http', 'neo4j', 'secret');
--   SELECT pdb_federated_query('neo4j_prod', 'MATCH (n) RETURN n LIMIT 10');
--   SELECT pdb_federated_import('neo4j_prod', 'MATCH (n)-[r]->(m) RETURN n,r,m');
--   SELECT * FROM pdb_federated_list();
--   SELECT pdb_federated_disconnect('neo4j_prod');
-- ============================================================================

-- What is wrong with a source's URL, or NULL when nothing is: it must be
-- http or https, name a host, and carry no user name or password (every
-- role reads a server's options in pg_foreign_server) and no space or
-- control character (a header line or a log line could be split on one).
CREATE OR REPLACE FUNCTION _pdb_federated_url_problem(p_url TEXT)
RETURNS TEXT
LANGUAGE plpgsql IMMUTABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_url IS NULL THEN
        RETURN 'a URL is required';
    END IF;
    IF p_url ~ '[[:space:][:cntrl:]]' THEN
        RETURN 'it holds a space or a control character';
    END IF;
    IF p_url !~ '^https?://[^/?#]+' THEN
        RETURN 'it must start with http:// or https:// and name a host';
    END IF;
    IF position('@' IN substring(p_url FROM '^https?://([^/?#]*)')) > 0 THEN
        RETURN 'it carries a user name or password; register those as a user mapping';
    END IF;
    RETURN NULL;
END;
$$;

-- One option's value from a catalog option list ('key=value' entries).
CREATE OR REPLACE FUNCTION _pdb_federated_option(p_options TEXT[], p_key TEXT)
RETURNS TEXT
LANGUAGE sql IMMUTABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT substr(o, length(p_key) + 2)
      FROM unnest(p_options) AS o
     WHERE o LIKE p_key || '=%'
     LIMIT 1
$$;

-- The wrapper's validator: PostgreSQL calls it with the whole option list
-- of every CREATE or ALTER of the wrapper, a server or a user mapping on
-- it, so a source made or changed by hand is held to the same rules as one
-- pdb_federated_connect makes.
CREATE OR REPLACE FUNCTION _pdb_federated_validator(p_options TEXT[], p_catalog OID)
RETURNS VOID
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_opt     TEXT;
    v_key     TEXT;
    v_allowed TEXT[];
    v_problem TEXT;
BEGIN
    IF p_catalog = 'pg_catalog.pg_foreign_server'::regclass THEN
        v_allowed := ARRAY['url', 'driver'];
    ELSIF p_catalog = 'pg_catalog.pg_user_mapping'::regclass THEN
        v_allowed := ARRAY['user', 'password'];
    ELSE
        v_allowed := ARRAY[]::TEXT[];
    END IF;
    FOREACH v_opt IN ARRAY coalesce(p_options, ARRAY[]::TEXT[]) LOOP
        v_key := split_part(v_opt, '=', 1);
        IF NOT v_key = ANY (v_allowed) THEN
            RAISE EXCEPTION 'plexaridb_federated: option "%" is not accepted here', v_key
                USING ERRCODE = 'fdw_invalid_option_name';
        END IF;
    END LOOP;
    IF p_catalog = 'pg_catalog.pg_foreign_server'::regclass THEN
        v_problem := _pdb_federated_url_problem(_pdb_federated_option(p_options, 'url'));
        IF v_problem IS NOT NULL THEN
            RAISE EXCEPTION 'plexaridb_federated: invalid url: %', v_problem
                USING ERRCODE = 'fdw_invalid_attribute_value';
        END IF;
        IF coalesce(_pdb_federated_option(p_options, 'driver'), 'http')
               NOT IN ('http', 'bolt', 'postgres_fdw') THEN
            RAISE EXCEPTION 'plexaridb_federated: unsupported driver "%"',
                _pdb_federated_option(p_options, 'driver')
                USING ERRCODE = 'fdw_invalid_attribute_value';
        END IF;
    ELSIF p_catalog = 'pg_catalog.pg_user_mapping'::regclass
          AND _pdb_federated_option(p_options, 'password') IS NOT NULL
          AND _pdb_federated_option(p_options, 'user') IS NULL THEN
        RAISE EXCEPTION 'plexaridb_federated: a password needs a user'
            USING ERRCODE = 'fdw_option_name_not_found';
    END IF;
END;
$$;

-- The wrapper.  Creating one needs a superuser; the module loader runs as
-- one.  Loaded by a role that is not, the wrapper is left out with a
-- notice, and pdb_federated_connect refuses until a superuser creates it.
-- USAGE on it is not granted to PUBLIC: registering a source is the
-- administrator's grant.
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_foreign_data_wrapper WHERE fdwname = 'plexaridb_federated') THEN
        RETURN;
    END IF;
    IF (SELECT rolsuper FROM pg_roles WHERE rolname = current_user) THEN
        CREATE FOREIGN DATA WRAPPER plexaridb_federated
            VALIDATOR plexaridb._pdb_federated_validator;
    ELSE
        RAISE NOTICE 'plexaridb_federated: creating the foreign-data wrapper needs a superuser; federated sources are unavailable until one loads this module';
    END IF;
END;
$$;

-- The server of a source, by the source's name, when it is on this
-- wrapper; NULL when there is none.  A server of that name on another
-- wrapper is refused, never used or changed.
CREATE OR REPLACE FUNCTION _pdb_federated_server(p_name TEXT)
RETURNS OID
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_srv RECORD;
BEGIN
    SELECT s.oid, w.fdwname INTO v_srv
      FROM pg_foreign_server s
      JOIN pg_foreign_data_wrapper w ON w.oid = s.srvfdw
     WHERE s.srvname = 'pdb_fed_' || p_name;
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    IF v_srv.fdwname <> 'plexaridb_federated' THEN
        RAISE EXCEPTION 'server "pdb_fed_%" belongs to the foreign-data wrapper "%", not plexaridb_federated',
            p_name, v_srv.fdwname
            USING ERRCODE = 'wrong_object_type';
    END IF;
    RETURN v_srv.oid;
END;
$$;

-- ============================================================================
-- pdb_federated_connect — register or update a remote graph source
-- ============================================================================
-- With a user name (and a password), the calling role's user mapping on the
-- source is replaced; without one, mappings are left as they are.  It never
-- makes a PUBLIC mapping.
CREATE OR REPLACE FUNCTION pdb_federated_connect(
    p_name     TEXT,
    p_url      TEXT,
    p_driver   TEXT DEFAULT 'http',
    p_username TEXT DEFAULT NULL,
    p_password TEXT DEFAULT NULL
) RETURNS TEXT
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_server  TEXT := 'pdb_fed_' || p_name;
    v_srv     OID;
    v_opts    TEXT[];
    v_problem TEXT;
    v_change  TEXT;
BEGIN
    -- Validate name: alphanumeric and underscores only
    IF p_name IS NULL OR p_name !~ '^[a-zA-Z0-9_]+$' THEN
        RAISE EXCEPTION 'Invalid source name "%". Use only alphanumeric characters and underscores.', p_name;
    END IF;

    v_problem := _pdb_federated_url_problem(p_url);
    IF v_problem IS NOT NULL THEN
        RAISE EXCEPTION 'Invalid URL: %.', v_problem;
    END IF;

    IF p_driver IS NULL OR p_driver NOT IN ('http', 'bolt', 'postgres_fdw') THEN
        RAISE EXCEPTION 'Unsupported driver "%". Supported: http, bolt, postgres_fdw.', p_driver;
    END IF;

    IF p_password IS NOT NULL AND p_username IS NULL THEN
        RAISE EXCEPTION 'A password needs a user name.';
    END IF;

    IF NOT EXISTS (SELECT 1 FROM pg_foreign_data_wrapper WHERE fdwname = 'plexaridb_federated') THEN
        RAISE EXCEPTION 'The foreign-data wrapper plexaridb_federated does not exist.'
            USING ERRCODE = 'undefined_object',
                  HINT = 'A superuser loads the federated module, which creates it.';
    END IF;

    v_srv := _pdb_federated_server(p_name);
    IF v_srv IS NULL THEN
        EXECUTE format('CREATE SERVER %I FOREIGN DATA WRAPPER plexaridb_federated OPTIONS (url %L, driver %L)',
                       v_server, p_url, p_driver);
    ELSE
        SELECT srvoptions INTO v_opts FROM pg_foreign_server WHERE oid = v_srv;
        v_change := format('%s url %L, %s driver %L',
            CASE WHEN _pdb_federated_option(v_opts, 'url') IS NULL THEN 'ADD' ELSE 'SET' END, p_url,
            CASE WHEN _pdb_federated_option(v_opts, 'driver') IS NULL THEN 'ADD' ELSE 'SET' END, p_driver);
        EXECUTE format('ALTER SERVER %I OPTIONS (%s)', v_server, v_change);
    END IF;

    IF p_username IS NOT NULL THEN
        IF EXISTS (SELECT 1 FROM pg_user_mappings
                    WHERE srvname = v_server
                      AND umuser = (SELECT oid FROM pg_roles WHERE rolname = current_user)) THEN
            EXECUTE format('DROP USER MAPPING FOR CURRENT_USER SERVER %I', v_server);
        END IF;
        EXECUTE format('CREATE USER MAPPING FOR CURRENT_USER SERVER %I OPTIONS (user %L%s)',
                       v_server, p_username,
                       CASE WHEN p_password IS NULL THEN '' ELSE format(', password %L', p_password) END);
    END IF;

    RETURN format('Connected source "%s" (%s @ %s).', p_name, p_driver, p_url);
END;
$$;

-- The URL of a source and the Authorization header the calling role
-- presents to it, read together so the URL checked is the URL used; the
-- header is NULL when the caller has no credential there.  The credential is the role's own user
-- mapping, or the PUBLIC one when it has none (pg_user_mappings shows a
-- PUBLIC mapping's options only to members of the server owner's role and
-- to a superuser, so for any other role it sends none); a superuser, who
-- sees every mapping, is held to the same choice.  The caller needs USAGE
-- on the server.  A credential is refused over plain http to a host other than
-- this machine.  It stays executable by PUBLIC: it answers only with the
-- caller's own credential, which pg_user_mappings already shows the caller.
CREATE OR REPLACE FUNCTION _pdb_federated_auth(p_source TEXT, OUT o_url TEXT, OUT o_header TEXT)
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_srv     OID;
    v_url     TEXT;
    v_problem TEXT;
    v_um      TEXT[];
    v_found   BOOLEAN;
    v_opt     TEXT;
    v_user    TEXT;
    v_host    TEXT;
BEGIN
    v_srv := _pdb_federated_server(p_source);
    IF v_srv IS NULL THEN
        RAISE EXCEPTION 'Source "%" not found. Use pdb_federated_connect() to register it.', p_source;
    END IF;
    IF NOT has_server_privilege(v_srv, 'USAGE') THEN
        RAISE EXCEPTION 'permission denied for source "%"', p_source
            USING ERRCODE = 'insufficient_privilege';
    END IF;
    SELECT _pdb_federated_option(srvoptions, 'url') INTO v_url FROM pg_foreign_server WHERE oid = v_srv;
    v_problem := _pdb_federated_url_problem(v_url);
    IF v_problem IS NOT NULL THEN
        RAISE EXCEPTION 'Source "%" has an invalid URL: %.', p_source, v_problem;
    END IF;

    SELECT umoptions INTO v_um FROM pg_user_mappings
     WHERE srvid = v_srv AND umuser = (SELECT oid FROM pg_roles WHERE rolname = current_user);
    v_found := FOUND;
    IF NOT v_found THEN
        SELECT umoptions INTO v_um FROM pg_user_mappings WHERE srvid = v_srv AND umuser = 0;
        v_found := FOUND;
    END IF;
    o_url := v_url;
    IF NOT v_found OR v_um IS NULL THEN
        RETURN;
    END IF;
    FOREACH v_opt IN ARRAY v_um LOOP
        IF split_part(v_opt, '=', 1) NOT IN ('user', 'password') THEN
            RAISE EXCEPTION 'Source "%": the user mapping holds an option other than user and password.', p_source;
        END IF;
    END LOOP;
    v_user := _pdb_federated_option(v_um, 'user');
    IF v_user IS NULL THEN
        RETURN;
    END IF;

    v_host := lower(substring(v_url FROM '^http://(\[[^]]*\]|[^/:?#\[]*)(?:[:/?#]|$)'));
    IF v_url ~ '^http://'
       AND (v_host IS NULL
            OR (v_host NOT IN ('localhost', '[::1]') AND v_host !~ '^127\.[0-9]+\.[0-9]+\.[0-9]+$')) THEN
        RAISE EXCEPTION 'Source "%": a credential is not sent over plain http to another host; use https.', p_source
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    o_header := 'Basic ' || replace(encode(
        convert_to(v_user || ':' || coalesce(_pdb_federated_option(v_um, 'password'), ''), 'UTF8'),
        'base64'), E'\n', '');
END;
$$;

-- The header alone, from the same reading.
CREATE OR REPLACE FUNCTION _pdb_federated_auth_header(p_source TEXT)
RETURNS TEXT
LANGUAGE sql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT o_header FROM _pdb_federated_auth(p_source)
$$;

-- ============================================================================
-- pdb_federated_query — execute a Cypher query against a remote source
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_federated_query(
    p_source TEXT,
    p_cypher TEXT
) RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_srv          OID;
    v_request_body JSONB;
    v_has_http     BOOLEAN;
    v_response     JSONB;
    v_url          TEXT;
    v_auth_header  TEXT;
    v_status       TEXT := 'prepared';
BEGIN
    -- Look up source
    v_srv := _pdb_federated_server(p_source);
    IF v_srv IS NULL THEN
        RAISE EXCEPTION 'Source "%" not found. Use pdb_federated_connect() to register it.', p_source;
    END IF;

    -- The request goes out through the http extension, called in this
    -- backend under the calling role's privileges.  Without it the function
    -- refuses: it starts no program and opens no second connection.
    SELECT EXISTS(
        SELECT 1 FROM pg_extension WHERE extname = 'http'
    ) INTO v_has_http;

    IF NOT v_has_http THEN
        RAISE EXCEPTION 'pdb_federated_query: no HTTP client is installed'
            USING ERRCODE = 'feature_not_supported',
                  HINT = 'Install the http extension (CREATE EXTENSION http) to query a remote source.';
    END IF;

    -- The caller's credential and the URL it was checked against, in one
    -- reading (_pdb_federated_auth); the header is NULL when the caller has
    -- none.
    SELECT a.o_url, a.o_header INTO v_url, v_auth_header FROM _pdb_federated_auth(p_source) a;

    -- Build Neo4j HTTP API request body
    v_request_body := jsonb_build_object(
        'statements', jsonb_build_array(
            jsonb_build_object('statement', p_cypher)
        )
    );

    -- Build endpoint URL (Neo4j HTTP transaction endpoint)
    v_url := rtrim(v_url, '/') || '/db/neo4j/tx/commit';

    BEGIN
        IF v_auth_header IS NOT NULL THEN
            SELECT content::jsonb INTO v_response
            FROM http((
                'POST',
                v_url,
                ARRAY[http_header('Authorization', v_auth_header),
                      http_header('Content-Type', 'application/json')],
                'application/json',
                v_request_body::text
            )::http_request);
        ELSE
            SELECT content::jsonb INTO v_response
            FROM http((
                'POST',
                v_url,
                ARRAY[http_header('Content-Type', 'application/json')],
                'application/json',
                v_request_body::text
            )::http_request);
        END IF;
        v_status := 'success';
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN
        v_status := 'error_http';
        v_response := jsonb_build_object('error', SQLERRM);
    END;

    RETURN jsonb_build_object(
        'source', p_source,
        'cypher', p_cypher,
        'results', v_response,
        'request_body', v_request_body,
        'status', v_status
    );
END;
$$;
-- Sends its caller's text to another server: withheld from PUBLIC; the owner grants it.
REVOKE EXECUTE ON FUNCTION pdb_federated_query(text, text) FROM PUBLIC;

-- ============================================================================
-- pdb_federated_import — query a remote source and import results locally
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_federated_import(
    p_source       TEXT,
    p_cypher       TEXT,
    p_target_graph TEXT DEFAULT NULL
) RETURNS TEXT
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result       JSONB;
    v_status       TEXT;
    v_results      JSONB;
    v_row          JSONB;
    v_col          JSONB;
    v_node_count   INTEGER := 0;
    v_edge_count   INTEGER := 0;
    v_labels       TEXT;
    v_props        JSONB;
    v_cypher_stmt  TEXT;
    v_graph_clause TEXT := '';
BEGIN
    -- Execute remote query
    v_result := pdb_federated_query(p_source, p_cypher);
    v_status := v_result->>'status';

    -- If no results available, return instructions
    IF v_status = 'error_http' THEN
        RETURN format(
            'Could not fetch results from "%s" (status: %s). '
            'To import manually: 1) Execute the query externally using the request_body from pdb_federated_query(). '
            '2) For each node: SELECT pdb_cypher(''CREATE (n:Label {props})''); '
            '3) For each edge: SELECT pdb_cypher(''MATCH (a), (b) WHERE ... CREATE (a)-[:TYPE]->(b)''); '
            'Request body: %s',
            p_source, v_status, v_result->'request_body'
        );
    END IF;

    v_results := v_result->'results';

    -- Neo4j HTTP API returns {results: [{columns:[], data:[{row:[], meta:[]}]}], errors:[]}
    IF v_results IS NULL OR v_results->'results' IS NULL THEN
        RETURN format('No results returned from "%s". Response: %s', p_source, v_results);
    END IF;

    -- Set graph context if specified
    IF p_target_graph IS NOT NULL THEN
        v_graph_clause := format(' /* graph: %s */', p_target_graph);
    END IF;

    -- Iterate over result rows and import nodes/edges
    FOR v_row IN SELECT * FROM jsonb_array_elements(v_results->'results')
    LOOP
        -- Process each data row
        FOR v_col IN SELECT * FROM jsonb_array_elements(v_row->'data')
        LOOP
            -- Process row values alongside meta for type info
            IF v_col->'meta' IS NOT NULL THEN
                DECLARE
                    v_meta   JSONB;
                    v_val    JSONB;
                    v_idx    INTEGER := 0;
                    v_arr    JSONB;
                BEGIN
                    v_arr := v_col->'row';
                    FOR v_meta IN SELECT * FROM jsonb_array_elements(v_col->'meta')
                    LOOP
                        v_val := v_arr->v_idx;

                        IF v_meta->>'type' = 'node' THEN
                            -- Extract labels and properties from node
                            -- A remote label is one quoted Cypher name (a
                            -- backtick in it doubled); the properties are a
                            -- parameter, never Cypher text.
                            v_labels := '';
                            IF v_val->'labels' IS NOT NULL THEN
                                SELECT string_agg(':`' || replace(lbl, '`', '``') || '`', '')
                                INTO v_labels
                                FROM jsonb_array_elements_text(v_val->'labels') AS lbl;
                            END IF;

                            v_props := COALESCE(v_val->'properties', v_val - 'labels' - 'id' - 'elementId');

                            v_cypher_stmt := format('CREATE (n%s) SET n = $props',
                                                    coalesce(v_labels, ''));

                            BEGIN
                                PERFORM pdb_cypher(v_cypher_stmt, jsonb_build_object('props', v_props));
                                v_node_count := v_node_count + 1;
                            EXCEPTION
                                WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
                                WHEN OTHERS THEN
                                RAISE WARNING 'Failed to import node: % — %', v_cypher_stmt, SQLERRM;
                            END;

                        ELSIF v_meta->>'type' = 'relationship' THEN
                            v_edge_count := v_edge_count + 1;
                            -- Relationships require matching endpoints; create edge with properties
                            v_props := COALESCE(v_val->'properties', v_val - 'type' - 'id' - 'elementId' - 'startNodeElementId' - 'endNodeElementId' - 'start' - 'end');

                            -- The type is one quoted Cypher name; the
                            -- endpoints and the properties are parameters.
                            v_cypher_stmt := format(
                                'MATCH (a), (b) WHERE id(a) = $a AND id(b) = $b CREATE (a)-[r:`%s`]->(b) SET r = $props',
                                replace(COALESCE(v_val->>'type', 'RELATED_TO'), '`', '``')
                            );

                            BEGIN
                                PERFORM pdb_cypher(v_cypher_stmt, jsonb_build_object(
                                    'a', (COALESCE(v_val->>'start', v_val->>'startNodeElementId', '0'))::bigint,
                                    'b', (COALESCE(v_val->>'end', v_val->>'endNodeElementId', '0'))::bigint,
                                    'props', v_props));
                            EXCEPTION
                                WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
                                WHEN OTHERS THEN
                                RAISE WARNING 'Failed to import edge: % — %', v_cypher_stmt, SQLERRM;
                            END;
                        END IF;

                        v_idx := v_idx + 1;
                    END LOOP;
                END;
            END IF;
        END LOOP;
    END LOOP;

    RETURN format('Imported %s nodes, %s edges from "%s".', v_node_count, v_edge_count, p_source);
END;
$$;
-- Sends its caller's text to another server: withheld from PUBLIC; the owner grants it.
REVOKE EXECUTE ON FUNCTION pdb_federated_import(text, text, text) FROM PUBLIC;

-- ============================================================================
-- pdb_federated_list — the remote graph sources the caller may use
-- ============================================================================
-- Only servers the caller holds USAGE on, and never their options.
CREATE OR REPLACE FUNCTION pdb_federated_list()
RETURNS TABLE(
    source_name TEXT,
    server_name TEXT,
    owner       NAME
)
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT substr(s.srvname::text, 9), s.srvname::text, pg_get_userbyid(s.srvowner)
      FROM pg_foreign_server s
      JOIN pg_foreign_data_wrapper w ON w.oid = s.srvfdw
     WHERE w.fdwname = 'plexaridb_federated'
       AND s.srvname LIKE 'pdb\_fed\_%'
       AND has_server_privilege(s.oid, 'USAGE')
     ORDER BY 1;
END;
$$;

-- ============================================================================
-- pdb_federated_disconnect — remove a registered remote graph source
-- ============================================================================
-- Drops the source's user mappings one by one, then its server, without
-- CASCADE: an object something else made on the server stops the drop.
CREATE OR REPLACE FUNCTION pdb_federated_disconnect(
    p_name TEXT
) RETURNS TEXT
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_srv OID;
    v_um  RECORD;
BEGIN
    v_srv := _pdb_federated_server(p_name);
    IF v_srv IS NULL THEN
        RAISE EXCEPTION 'Source "%" not found.', p_name;
    END IF;
    FOR v_um IN SELECT umuser, usename FROM pg_user_mappings WHERE srvid = v_srv LOOP
        EXECUTE format('DROP USER MAPPING FOR %s SERVER %I',
                       CASE WHEN v_um.umuser = 0 THEN 'PUBLIC' ELSE quote_ident(v_um.usename) END,
                       'pdb_fed_' || p_name);
    END LOOP;
    EXECUTE format('DROP SERVER %I', 'pdb_fed_' || p_name);
    RETURN format('Disconnected source "%s".', p_name);
END;
$$;

COMMENT ON FUNCTION pdb_federated_connect(TEXT, TEXT, TEXT, TEXT, TEXT) IS 'Register or update a remote graph source: a foreign server named pdb_fed_ and the source name, on the plexaridb_federated wrapper. A user name and password become the calling role''s user mapping on it (plain text in pg_user_mapping and in a dump, readable by that role and superusers); the call''s text reaches statement logs, so a credential may instead be registered with CREATE USER MAPPING. Needs USAGE on the wrapper.';
COMMENT ON FUNCTION pdb_federated_query(TEXT, TEXT) IS 'Execute a Cypher query against a remote graph source via Neo4j HTTP API, through the http extension; refuses when that extension is not installed. Presents the calling role''s own user mapping (or the PUBLIC one), never over plain http to another host. Withheld from PUBLIC: it sends its caller''s text to another server, so the owner grants it to a role on purpose.';
COMMENT ON FUNCTION pdb_federated_import(TEXT, TEXT, TEXT) IS 'Query a remote graph source and import the resulting nodes and edges into the local graph. Withheld from PUBLIC: it sends its caller''s text to another server, so the owner grants it to a role on purpose.';
COMMENT ON FUNCTION pdb_federated_list() IS 'List the remote graph sources the caller holds USAGE on: source, server and owner, never the URL or a credential.';
COMMENT ON FUNCTION pdb_federated_disconnect(TEXT) IS 'Remove a remote graph source: its user mappings, then its server, without CASCADE. Needs ownership of the server.';
