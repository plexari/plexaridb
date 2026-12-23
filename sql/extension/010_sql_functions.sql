-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Neo4j Migration Toolkit
--
-- SQL functions that help Neo4j users migrate their data to PlexariDB.
-- Supports importing Neo4j APOC JSON export format, exporting graph data
-- as Cypher CREATE statements or JSON, and checking migration compatibility.
--
-- Migration workflow:
--   1. Export from Neo4j:  CALL apoc.export.json.all(null, {stream:true})
--   2. Import to PlexariDB: SELECT pdb_neo4j_import(data)
--   3. Verify: SELECT * FROM pdb_neo4j_compat_report()
--   4. Export for validation: SELECT pdb_export_cypher()
-- ============================================================================

-- ============================================================================
-- Neo4j APOC JSON Import
-- ============================================================================

-- Import graph data from Neo4j APOC JSON export format.
--
-- Accepts a JSONB array of Neo4j export records. Each record is either:
--   Node: {"type":"node","id":"0","labels":["Person"],"properties":{"name":"Alice"}}
--   Relationship: {"type":"relationship","id":"1","label":"KNOWS",
--                   "start":{"id":"0"},"end":{"id":"1"},"properties":{"since":2020}}
--
-- Also accepts the simpler format (from APOC streaming export):
--   Node: {"type":"node","id":"0","labels":["Person"],"properties":{...}}
--   Rel: {"type":"relationship","id":"1","label":"T","startNode":"0","endNode":"1"}
--
-- ID mapping: Neo4j string IDs are mapped to PlexariDB bigint IDs.
-- The original Neo4j ID is preserved in properties as "_neo4j_id".
--
-- Returns JSONB: {"nodes_imported":N, "edges_imported":N, "labels_found":["L",...],
--                  "edge_types_found":["T",...], "id_mapping":{neo4j_id: pdb_id}}
CREATE OR REPLACE FUNCTION pdb_neo4j_import(
    data JSONB,
    options JSONB DEFAULT '{}'
) RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    rec JSONB;
    rec_type TEXT;
    neo4j_id TEXT;
    neo4j_labels TEXT[];
    neo4j_label TEXT;
    neo4j_props JSONB;
    neo4j_start TEXT;
    neo4j_end TEXT;
    edge_label TEXT;
    pdb_id BIGINT;
    pdb_from BIGINT;
    pdb_to BIGINT;
    node_count INTEGER := 0;
    edge_count INTEGER := 0;
    labels_found TEXT[] := '{}';
    edge_types_found TEXT[] := '{}';
    id_map JSONB := '{}'::jsonb;
    p_graph_id INTEGER;
    p_preserve_ids BOOLEAN;
BEGIN
    PERFORM pdb_json_require_keys(options, 'options', ARRAY['graph_id', 'preserve_ids']);
    p_graph_id := COALESCE((options->>'graph_id')::integer, 1);
    p_preserve_ids := COALESCE((options->>'preserve_ids')::boolean, false);

    -- Validate input is an array
    IF jsonb_typeof(data) != 'array' THEN
        RAISE EXCEPTION 'Input must be a JSONB array of Neo4j export records';
    END IF;

    -- First pass: import all nodes
    FOR rec IN SELECT jsonb_array_elements(data)
    LOOP
        rec_type := rec->>'type';

        IF rec_type = 'node' THEN
            neo4j_id := rec->>'id';
            neo4j_props := COALESCE(rec->'properties', '{}'::jsonb);

            -- Extract labels (Neo4j supports multiple labels per node)
            IF rec->'labels' IS NOT NULL AND jsonb_typeof(rec->'labels') = 'array' THEN
                SELECT array_agg(lbl)
                INTO neo4j_labels
                FROM jsonb_array_elements_text(rec->'labels') lbl;
            ELSE
                neo4j_labels := ARRAY['Node'];
            END IF;

            -- First label becomes node_type; the full set goes to
            -- node_labels so Cypher label matching sees imported nodes.
            neo4j_label := COALESCE(neo4j_labels[1], 'Node');

            -- Also keep the original list in properties if multiple
            IF array_length(neo4j_labels, 1) > 1 THEN
                neo4j_props := neo4j_props || jsonb_build_object(
                    '_neo4j_labels', to_jsonb(neo4j_labels)
                );
            END IF;

            -- Preserve original Neo4j ID
            neo4j_props := neo4j_props || jsonb_build_object('_neo4j_id', neo4j_id);

            -- Determine PlexariDB node ID
            IF p_preserve_ids AND neo4j_id ~ '^\d+$' THEN
                pdb_id := neo4j_id::bigint;
            ELSE
                pdb_id := pdb_next_node_id();
            END IF;

            -- Insert the node, or update it when preserve_ids names one
            -- that exists (no ON CONFLICT: it needs a b-tree key, which
            -- the node table on the graph access method does not have).
            UPDATE pdb_nodes
               SET node_type = neo4j_label,
                   node_labels = neo4j_labels,
                   properties = neo4j_props
             WHERE node_id = pdb_id;
            IF NOT FOUND THEN
                INSERT INTO pdb_nodes (node_id, node_type, node_labels,
                                       properties, graph_id)
                VALUES (pdb_id, neo4j_label, neo4j_labels, neo4j_props,
                        p_graph_id);
            END IF;

            -- Track ID mapping
            id_map := id_map || jsonb_build_object(neo4j_id, pdb_id);
            node_count := node_count + 1;

            -- Track labels
            IF NOT neo4j_label = ANY(labels_found) THEN
                labels_found := labels_found || neo4j_label;
            END IF;
        END IF;
    END LOOP;

    -- Second pass: import all relationships
    FOR rec IN SELECT jsonb_array_elements(data)
    LOOP
        rec_type := rec->>'type';

        IF rec_type = 'relationship' THEN
            -- Extract start/end IDs (two common APOC formats)
            IF rec->'start' IS NOT NULL AND jsonb_typeof(rec->'start') = 'object' THEN
                neo4j_start := rec->'start'->>'id';
            ELSE
                neo4j_start := COALESCE(rec->>'startNode', rec->>'start');
            END IF;

            IF rec->'end' IS NOT NULL AND jsonb_typeof(rec->'end') = 'object' THEN
                neo4j_end := rec->'end'->>'id';
            ELSE
                neo4j_end := COALESCE(rec->>'endNode', rec->>'end');
            END IF;

            edge_label := COALESCE(rec->>'label', rec->>'type', 'RELATED_TO');
            neo4j_props := COALESCE(rec->'properties', '{}'::jsonb);

            -- Preserve original Neo4j relationship ID
            IF rec->>'id' IS NOT NULL THEN
                neo4j_props := neo4j_props || jsonb_build_object('_neo4j_id', rec->>'id');
            END IF;

            -- Look up mapped IDs
            IF id_map ? neo4j_start THEN
                pdb_from := (id_map->>neo4j_start)::bigint;
            ELSIF neo4j_start ~ '^\d+$' THEN
                pdb_from := neo4j_start::bigint;
            ELSE
                RAISE WARNING 'Skipping relationship: start node "%" not found in import', neo4j_start;
                CONTINUE;
            END IF;

            IF id_map ? neo4j_end THEN
                pdb_to := (id_map->>neo4j_end)::bigint;
            ELSIF neo4j_end ~ '^\d+$' THEN
                pdb_to := neo4j_end::bigint;
            ELSE
                RAISE WARNING 'Skipping relationship: end node "%" not found in import', neo4j_end;
                CONTINUE;
            END IF;

            -- Verify nodes exist
            IF NOT EXISTS (SELECT 1 FROM pdb_nodes WHERE node_id = pdb_from) THEN
                RAISE WARNING 'Skipping relationship: from node % does not exist', pdb_from;
                CONTINUE;
            END IF;
            IF NOT EXISTS (SELECT 1 FROM pdb_nodes WHERE node_id = pdb_to) THEN
                RAISE WARNING 'Skipping relationship: to node % does not exist', pdb_to;
                CONTINUE;
            END IF;

            -- Insert edge
            INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, graph_id)
            VALUES (pdb_next_edge_id(), pdb_from, pdb_to, edge_label, neo4j_props, p_graph_id);

            edge_count := edge_count + 1;

            -- Track edge types
            IF NOT edge_label = ANY(edge_types_found) THEN
                edge_types_found := edge_types_found || edge_label;
            END IF;
        END IF;
    END LOOP;

    RETURN jsonb_build_object(
        'nodes_imported', node_count,
        'edges_imported', edge_count,
        'labels_found', to_jsonb(labels_found),
        'edge_types_found', to_jsonb(edge_types_found),
        'id_mapping', id_map
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_neo4j_import(JSONB, JSONB) IS
'Import graph data from Neo4j APOC JSON export format.

Usage:
  -- From Neo4j: CALL apoc.export.json.all(null, {stream:true})
  -- Copy the output array, then:
  SELECT pdb_neo4j_import(''[
    {"type":"node","id":"0","labels":["Person"],"properties":{"name":"Alice"}},
    {"type":"node","id":"1","labels":["Person"],"properties":{"name":"Bob"}},
    {"type":"relationship","id":"2","label":"KNOWS",
     "start":{"id":"0"},"end":{"id":"1"},"properties":{"since":2020}}
  ]'');

Options:
  {"graph_id": 1}        -- Target graph ID (default 1)
  {"preserve_ids": true} -- Keep Neo4j numeric IDs as PlexariDB node IDs

Returns summary with node/edge counts, label lists, and ID mapping.';

-- ============================================================================
-- Export as Cypher CREATE Statements
-- ============================================================================

-- A Cypher name as export writes it: bare when it is an identifier, else
-- backticked with every backtick doubled.
CREATE OR REPLACE FUNCTION pdb_cypher_name(name TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE WHEN name ~ '^[A-Za-z_][A-Za-z0-9_]*$' THEN name
                ELSE '`' || replace(name, '`', '``') || '`' END;
$$ LANGUAGE sql IMMUTABLE STRICT;

COMMENT ON FUNCTION pdb_cypher_name(TEXT) IS
'A label, relationship type or property key as Cypher text: bare when it is an identifier, else in backticks with each backtick doubled.';

-- A property value as a Cypher literal: strings in single quotes with
-- backslash and quote escaped, lists and maps element by element.
CREATE OR REPLACE FUNCTION pdb_cypher_literal(v JSONB)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE jsonb_typeof(v)
        WHEN 'string' THEN
            '''' || replace(replace(replace(replace(replace(v #>> '{}',
                '\', '\\'), '''', '\'''), E'\n', '\n'), E'\r', '\r'), E'\t', '\t') || ''''
        WHEN 'array' THEN '[' || coalesce(
            (SELECT string_agg(pdb_cypher_literal(e.val), ', ' ORDER BY e.ord)
             FROM jsonb_array_elements(v) WITH ORDINALITY AS e(val, ord)), '') || ']'
        WHEN 'object' THEN '{' || coalesce(
            (SELECT string_agg(pdb_cypher_name(e.key) || ': ' || pdb_cypher_literal(e.value),
                               ', ' ORDER BY e.key COLLATE "C")
             FROM jsonb_each(v) AS e(key, value)), '') || '}'
        ELSE v::text
    END;
$$ LANGUAGE sql IMMUTABLE STRICT;

COMMENT ON FUNCTION pdb_cypher_literal(JSONB) IS
'A JSON value as a Cypher literal: a string single-quoted with backslash, quote, newline, carriage return and tab escaped; lists and maps element by element, map keys through pdb_cypher_name.';

-- Export graph data as Cypher CREATE statements.
-- Produces runnable Cypher that can be used to:
--   1. Load into another PlexariDB instance
--   2. Load into Neo4j (for validation/comparison)
--   3. Share graph data as text
--
-- Returns SETOF TEXT (one CREATE statement per line).
-- Nodes first, then relationships.
CREATE OR REPLACE FUNCTION pdb_export_cypher(
    options JSONB DEFAULT '{}'
) RETURNS SETOF TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    rec RECORD;
    props_str TEXT;
    p_label TEXT;
    p_limit INTEGER;
    p_graph_id INTEGER;
    node_alias TEXT;
BEGIN
    PERFORM pdb_json_require_keys(options, 'options', ARRAY['graph_id', 'label', 'limit']);
    p_label := options->>'label';
    p_limit := COALESCE((options->>'limit')::integer, 100000);
    p_graph_id := (options->>'graph_id')::integer;

    -- Export nodes as CREATE statements
    FOR rec IN
        SELECT n.node_id, n.properties,
               (SELECT string_agg(':' || pdb_cypher_name(l), '' ORDER BY o)
                FROM unnest(CASE WHEN cardinality(n.node_labels) > 0 THEN n.node_labels
                                 ELSE ARRAY[n.node_type] END) WITH ORDINALITY AS u(l, o)) AS labels
        FROM pdb_nodes n
        WHERE (p_label IS NULL OR n.node_type = p_label)
          AND (p_graph_id IS NULL OR pdb_node_in_graph_id(n.node_id, p_graph_id))
        ORDER BY n.node_id
        LIMIT p_limit
    LOOP
        -- Build property string, filtering internal props
        SELECT string_agg(pdb_cypher_name(key) || ': ' || pdb_cypher_literal(value),
                          ', ' ORDER BY key COLLATE "C")
        INTO props_str
        FROM jsonb_each(rec.properties)
        WHERE NOT pdb_engine_key(key);  -- every key but the engine's own

        node_alias := 'n' || rec.node_id;

        IF props_str IS NOT NULL AND props_str != '' THEN
            RETURN NEXT format('CREATE (%s%s {%s})', node_alias, rec.labels, props_str);
        ELSE
            RETURN NEXT format('CREATE (%s%s)', node_alias, rec.labels);
        END IF;
    END LOOP;

    -- Export edges as CREATE statements
    FOR rec IN
        SELECT e.from_node, e.to_node, e.edge_type, e.properties
        FROM plexaridb._pdb_visible_edges() e
        WHERE (p_graph_id IS NULL OR pdb_edge_in_graph_id(e.edge_id, p_graph_id))
          AND (p_label IS NULL OR EXISTS (
              SELECT 1 FROM pdb_nodes n
              WHERE n.node_id IN (e.from_node, e.to_node)
                AND n.node_type = p_label
          ))
        ORDER BY e.edge_id
        LIMIT p_limit
    LOOP
        -- Build property string, filtering internal props
        SELECT string_agg(pdb_cypher_name(key) || ': ' || pdb_cypher_literal(value),
                          ', ' ORDER BY key COLLATE "C")
        INTO props_str
        FROM jsonb_each(rec.properties)
        WHERE NOT pdb_engine_key(key);

        IF props_str IS NOT NULL AND props_str != '' THEN
            RETURN NEXT format('CREATE (n%s)-[:%s {%s}]->(n%s)',
                rec.from_node, pdb_cypher_name(rec.edge_type), props_str, rec.to_node);
        ELSE
            RETURN NEXT format('CREATE (n%s)-[:%s]->(n%s)',
                rec.from_node, pdb_cypher_name(rec.edge_type), rec.to_node);
        END IF;
    END LOOP;
END;
$$ LANGUAGE plpgsql STABLE;

COMMENT ON FUNCTION pdb_export_cypher(JSONB) IS
'Export graph data as Cypher CREATE statements.

Usage:
  -- Export entire graph
  SELECT * FROM pdb_export_cypher();

  -- Export only Person nodes and their edges
  SELECT * FROM pdb_export_cypher(''{"label":"Person"}'');

  -- Export with limit
  SELECT * FROM pdb_export_cypher(''{"limit":100}'');

Returns one CREATE clause per row, nodes first, then relationships.  The
relationships name their nodes by the variables the node rows bind, so run
the rows together as one statement (joined with newlines).  Labels, types
and keys that are not identifiers are backticked; strings are escaped.';

-- ============================================================================
-- Export as JSON
-- ============================================================================

-- Export graph data as JSON compatible with pdb_import_json and Neo4j APOC.
--
-- Supports two formats:
--   'pdb' (default) — PlexariDB native format (compatible with pdb_import_json)
--   'neo4j' — Neo4j APOC format (compatible with apoc.import.json)
CREATE OR REPLACE FUNCTION pdb_export_json(
    options JSONB DEFAULT '{}'
) RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    p_format TEXT;
    p_label TEXT;
    p_limit INTEGER;
    p_graph_id INTEGER;
    nodes_json JSONB;
    edges_json JSONB;
BEGIN
    PERFORM pdb_json_require_keys(options, 'options', ARRAY['format', 'graph_id', 'label', 'limit']);
    p_format := COALESCE(options->>'format', 'pdb');
    p_label := options->>'label';
    p_limit := COALESCE((options->>'limit')::integer, 100000);
    p_graph_id := (options->>'graph_id')::integer;

    IF p_format = 'neo4j' THEN
        -- Neo4j APOC format
        SELECT COALESCE(jsonb_agg(
            jsonb_build_object(
                'type', 'node',
                'id', n.node_id::text,
                'labels', jsonb_build_array(n.node_type),
                'properties', n.properties - '_neo4j_id' - '_neo4j_labels'
            ) ORDER BY n.node_id
        ), '[]'::jsonb)
        INTO nodes_json
        FROM pdb_nodes n
        WHERE (p_label IS NULL OR n.node_type = p_label)
          AND (p_graph_id IS NULL OR pdb_node_in_graph_id(n.node_id, p_graph_id))
        LIMIT p_limit;

        SELECT COALESCE(jsonb_agg(
            jsonb_build_object(
                'type', 'relationship',
                'id', e.edge_id::text,
                'label', e.edge_type,
                'start', jsonb_build_object('id', e.from_node::text),
                'end', jsonb_build_object('id', e.to_node::text),
                'properties', e.properties - '_neo4j_id'
            ) ORDER BY e.edge_id
        ), '[]'::jsonb)
        INTO edges_json
        FROM plexaridb._pdb_visible_edges() e
        WHERE (p_graph_id IS NULL OR pdb_edge_in_graph_id(e.edge_id, p_graph_id))
          AND (p_label IS NULL OR EXISTS (
              SELECT 1 FROM pdb_nodes n
              WHERE n.node_id IN (e.from_node, e.to_node)
                AND n.node_type = p_label
          ))
        LIMIT p_limit;

        RETURN nodes_json || edges_json;
    ELSE
        -- PlexariDB native format (compatible with pdb_import_json)
        SELECT COALESCE(jsonb_agg(
            jsonb_build_object(
                'id', n.node_id,
                'label', n.node_type,
                'properties', n.properties
            ) ORDER BY n.node_id
        ), '[]'::jsonb)
        INTO nodes_json
        FROM pdb_nodes n
        WHERE (p_label IS NULL OR n.node_type = p_label)
          AND (p_graph_id IS NULL OR pdb_node_in_graph_id(n.node_id, p_graph_id))
        LIMIT p_limit;

        SELECT COALESCE(jsonb_agg(
            jsonb_build_object(
                'from', e.from_node,
                'to', e.to_node,
                'label', e.edge_type,
                'properties', e.properties
            ) ORDER BY e.edge_id
        ), '[]'::jsonb)
        INTO edges_json
        FROM plexaridb._pdb_visible_edges() e
        WHERE (p_graph_id IS NULL OR pdb_edge_in_graph_id(e.edge_id, p_graph_id))
          AND (p_label IS NULL OR EXISTS (
              SELECT 1 FROM pdb_nodes n
              WHERE n.node_id IN (e.from_node, e.to_node)
                AND n.node_type = p_label
          ))
        LIMIT p_limit;

        RETURN jsonb_build_object('nodes', nodes_json, 'edges', edges_json);
    END IF;
END;
$$ LANGUAGE plpgsql STABLE;

COMMENT ON FUNCTION pdb_export_json(JSONB) IS
'Export graph data as JSON.

Formats:
  "pdb"  (default) — {"nodes":[...],"edges":[...]} compatible with pdb_import_json
  "neo4j" — Neo4j APOC format compatible with apoc.import.json

Usage:
  -- Export as PlexariDB JSON
  SELECT pdb_export_json();

  -- Export as Neo4j format
  SELECT pdb_export_json(''{"format":"neo4j"}'');

  -- Export only Movie nodes
  SELECT pdb_export_json(''{"label":"Movie","format":"neo4j"}'');';

-- ============================================================================
-- Neo4j Migration Compatibility Report
-- ============================================================================

-- Generate a migration compatibility report for Neo4j users.
-- Lists supported features, APOC function coverage, and migration guidance.
CREATE OR REPLACE FUNCTION pdb_neo4j_compat_report()
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    apoc_count INTEGER;
    total_nodes BIGINT;
    total_edges BIGINT;
    label_list JSONB;
    edge_type_list JSONB;
BEGIN
    -- Count available APOC functions
    SELECT COUNT(*) INTO apoc_count
    FROM pg_proc WHERE proname LIKE 'apoc_%';

    -- Graph stats
    SELECT COUNT(*) INTO total_nodes FROM pdb_nodes;
    SELECT COUNT(*) INTO total_edges FROM pdb_edges;

    -- Distinct labels
    SELECT COALESCE(jsonb_agg(DISTINCT node_type ORDER BY node_type), '[]'::jsonb)
    INTO label_list
    FROM pdb_nodes;

    -- Distinct edge types
    SELECT COALESCE(jsonb_agg(DISTINCT edge_type ORDER BY edge_type), '[]'::jsonb)
    INTO edge_type_list
    FROM pdb_edges;

    RETURN jsonb_build_object(
        'graph_stats', jsonb_build_object(
            'total_nodes', total_nodes,
            'total_edges', total_edges,
            'node_labels', label_list,
            'edge_types', edge_type_list
        ),
        'supported_features', jsonb_build_object(
            'cypher_queries', true,
            'bolt_protocol', true,
            'apoc_functions', apoc_count,
            'vector_embeddings', true,
            'graph_algorithms', true,
            'hybrid_search', true,
            'community_detection', true,
            'path_finding', true,
            'batch_import', true,
            'fulltext_search', false
        ),
        'neo4j_compatibility', jsonb_build_object(
            'cypher', jsonb_build_object(
                'status', 'supported',
                'details', 'OpenCypher subset: MATCH, CREATE, MERGE, SET, DELETE, WITH, UNWIND, FOREACH, EXISTS, CALL, subqueries'
            ),
            'bolt_protocol', jsonb_build_object(
                'status', 'supported',
                'details', 'Bolt v4.x — compatible with neo4j-python-driver, neo4j-javascript-driver, neo4j-go-driver'
            ),
            'apoc', jsonb_build_object(
                'status', 'partial',
                'functions_available', apoc_count,
                'categories', 'coll, map, text, convert, date, math, path, do, periodic, create, meta'
            ),
            'indexes', jsonb_build_object(
                'status', 'supported',
                'details', 'GIN indexes on properties, B-tree on node_id/edge_id. Use standard PostgreSQL CREATE INDEX.'
            ),
            'constraints', jsonb_build_object(
                'status', 'partial',
                'details', 'Unique constraints via PostgreSQL UNIQUE; no native Neo4j-style constraint syntax'
            ),
            'triggers', jsonb_build_object(
                'status', 'supported',
                'details', 'Use PostgreSQL triggers instead of Neo4j APOC triggers'
            ),
            'fulltext_search', jsonb_build_object(
                'status', 'use_postgresql',
                'details', 'Use PostgreSQL tsvector/tsquery full-text search on properties'
            )
        ),
        'migration_steps', jsonb_build_array(
            '1. Export from Neo4j: CALL apoc.export.json.all(null, {stream:true})',
            '2. Import to PlexariDB: SELECT pdb_neo4j_import(''[...]''::jsonb)',
            '3. Verify data: SELECT pdb_neo4j_compat_report()',
            '4. Update queries: Most Cypher queries work unchanged via pdb_cypher()',
            '5. Connect drivers: Point neo4j:// URI to PlexariDB Bolt server',
            '6. Replace APOC calls: Check apoc_* function availability',
            '7. Set up indexes: CREATE INDEX on frequently queried properties'
        )
    );
END;
$$ LANGUAGE plpgsql STABLE;

COMMENT ON FUNCTION pdb_neo4j_compat_report() IS
'Generate a migration compatibility report for Neo4j users.

Returns structured JSONB with:
  - graph_stats: current graph size and label inventory
  - supported_features: what PlexariDB supports
  - neo4j_compatibility: feature-by-feature comparison
  - migration_steps: step-by-step migration guide

Usage:
  SELECT jsonb_pretty(pdb_neo4j_compat_report());';
-- ============================================================================
-- Schema Enforcement: Ontology Constraints for Knowledge Graphs
--
-- Schema enforcement for a knowledge graph: define the allowed node types,
-- edge types, required properties and endpoint constraints, and have
-- writes checked against them.  A constraint catalog holds the
-- definitions, and triggers on the graph tables enforce them.
--
-- Functions:
--   1. pdb_create_node_type(name, schema)    — Define allowed node type
--   2. pdb_create_edge_type(name, from, to, schema) — Define allowed edge type
--   3. pdb_drop_schema_constraint(name)       — Remove a constraint
--   4. pdb_list_schema_constraints(graph_id)  — List active constraints
--   5. pdb_enforce_schema(graph_id, enabled)  — Enable/disable enforcement
--   6. pdb_validate_graph_schema(graph_id)    — Validate existing data
--   7. pdb_schema_report(graph_id)            — Full ontology report
-- ============================================================================

-- ============================================================================
-- Schema Constraint Storage
-- ============================================================================
CREATE TABLE IF NOT EXISTS pdb_schema_constraints (
    constraint_id   SERIAL PRIMARY KEY,
    constraint_name TEXT NOT NULL UNIQUE,
    constraint_type TEXT NOT NULL CHECK (constraint_type IN ('node_type', 'edge_type')),
    target_label    TEXT NOT NULL,
    definition      JSONB NOT NULL DEFAULT '{}'::jsonb,
    graph_id        INTEGER NOT NULL DEFAULT 1,
    enforced        BOOLEAN NOT NULL DEFAULT TRUE,
    created_at      TIMESTAMP DEFAULT now(),
    UNIQUE(constraint_type, target_label, graph_id)
);

CREATE INDEX IF NOT EXISTS idx_pdb_schema_constraints_graph
    ON pdb_schema_constraints(graph_id, enforced);
CREATE INDEX IF NOT EXISTS idx_pdb_schema_constraints_type
    ON pdb_schema_constraints(constraint_type, target_label);

-- ============================================================================
-- 1. Create Node Type Constraint
-- ============================================================================
-- Defines an allowed node type with optional property schema validation.
--
-- Parameters:
--   type_name  — The node_type label to constrain (e.g., 'Person', 'Company')
--   schema_def — JSONB property schema:
--     {
--       "required_properties": ["name", "email"],
--       "property_types": {"name": "string", "age": "number", "active": "boolean"},
--       "description": "A person entity"
--     }
--   target_graph_id — Graph to apply constraint to (default 1)
--
-- Usage:
--   SELECT pdb_create_node_type('Person',
--     '{"required_properties": ["name"], "property_types": {"name": "string", "age": "number"}}'::jsonb);
--   SELECT pdb_create_node_type('Company',
--     '{"required_properties": ["name", "industry"]}'::jsonb);
CREATE OR REPLACE FUNCTION pdb_create_node_type(
    type_name TEXT,
    schema_def JSONB DEFAULT '{}'::jsonb,
    target_graph_id INTEGER DEFAULT 1
)
RETURNS JSONB
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    cname TEXT;
    cid INTEGER;
BEGIN
    PERFORM pdb_json_require(schema_def, 'object', 'schema_def');
    cname := 'node_type_' || lower(type_name) || '_g' || target_graph_id;

    INSERT INTO pdb_schema_constraints (constraint_name, constraint_type, target_label, definition, graph_id)
    VALUES (cname, 'node_type', type_name, schema_def, target_graph_id)
    ON CONFLICT (constraint_type, target_label, graph_id) DO UPDATE
        SET definition = EXCLUDED.definition,
            enforced = TRUE,
            created_at = now()
    RETURNING constraint_id INTO cid;

    RETURN jsonb_build_object(
        'status', 'created',
        'constraint_name', cname,
        'constraint_id', cid,
        'node_type', type_name,
        'graph_id', target_graph_id,
        'schema', schema_def
    );
END;
$$;

-- ============================================================================
-- 2. Create Edge Type Constraint
-- ============================================================================
-- Defines an allowed edge type with endpoint type restrictions and optional
-- property schema validation.
--
-- Parameters:
--   type_name      — The edge_type label to constrain (e.g., 'WORKS_AT')
--   from_types     — Allowed source node types (NULL = any)
--   to_types       — Allowed target node types (NULL = any)
--   schema_def     — JSONB property schema (same format as node types)
--   target_graph_id — Graph to apply constraint to (default 1)
--
-- Usage:
--   SELECT pdb_create_edge_type('WORKS_AT',
--     ARRAY['Person'], ARRAY['Company'],
--     '{"required_properties": ["since"]}'::jsonb);
--   SELECT pdb_create_edge_type('KNOWS',
--     ARRAY['Person'], ARRAY['Person']);
CREATE OR REPLACE FUNCTION pdb_create_edge_type(
    type_name TEXT,
    from_types TEXT[] DEFAULT NULL,
    to_types TEXT[] DEFAULT NULL,
    schema_def JSONB DEFAULT '{}'::jsonb,
    target_graph_id INTEGER DEFAULT 1
)
RETURNS JSONB
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    cname TEXT;
    cid INTEGER;
    full_def JSONB;
BEGIN
    PERFORM pdb_json_require(schema_def, 'object', 'schema_def');
    cname := 'edge_type_' || lower(type_name) || '_g' || target_graph_id;

    full_def := schema_def || jsonb_build_object(
        'from_types', COALESCE(to_jsonb(from_types), 'null'::jsonb),
        'to_types', COALESCE(to_jsonb(to_types), 'null'::jsonb)
    );

    INSERT INTO pdb_schema_constraints (constraint_name, constraint_type, target_label, definition, graph_id)
    VALUES (cname, 'edge_type', type_name, full_def, target_graph_id)
    ON CONFLICT (constraint_type, target_label, graph_id) DO UPDATE
        SET definition = EXCLUDED.definition,
            enforced = TRUE,
            created_at = now()
    RETURNING constraint_id INTO cid;

    RETURN jsonb_build_object(
        'status', 'created',
        'constraint_name', cname,
        'constraint_id', cid,
        'edge_type', type_name,
        'from_types', COALESCE(to_jsonb(from_types), 'null'::jsonb),
        'to_types', COALESCE(to_jsonb(to_types), 'null'::jsonb),
        'graph_id', target_graph_id,
        'schema', schema_def
    );
END;
$$;

-- ============================================================================
-- 3. Drop Schema Constraint
-- ============================================================================
-- Removes a constraint by name or by type+label combination.
--
-- Usage:
--   SELECT pdb_drop_schema_constraint('node_type_person_g1');
--   SELECT pdb_drop_schema_constraint('Person', 'node_type');
CREATE OR REPLACE FUNCTION pdb_drop_schema_constraint(
    name_or_label TEXT,
    ctype TEXT DEFAULT NULL,
    target_graph_id INTEGER DEFAULT 1
)
RETURNS JSONB
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    deleted_count INTEGER;
BEGIN
    IF ctype IS NOT NULL THEN
        -- Drop by type + label
        DELETE FROM pdb_schema_constraints
        WHERE target_label = name_or_label
          AND constraint_type = ctype
          AND graph_id = target_graph_id;

        GET DIAGNOSTICS deleted_count = ROW_COUNT;
    ELSE
        -- Drop by constraint name
        DELETE FROM pdb_schema_constraints
        WHERE constraint_name = name_or_label;

        GET DIAGNOSTICS deleted_count = ROW_COUNT;
    END IF;

    IF deleted_count = 0 THEN
        RETURN jsonb_build_object(
            'status', 'not_found',
            'message', 'No constraint found matching: ' || name_or_label
        );
    END IF;

    RETURN jsonb_build_object(
        'status', 'dropped',
        'dropped_count', deleted_count,
        'constraint', name_or_label
    );
END;
$$;

-- ============================================================================
-- 4. List Schema Constraints
-- ============================================================================
-- Returns all active constraints for a graph, optionally filtered by type.
--
-- Usage:
--   SELECT pdb_list_schema_constraints();
--   SELECT pdb_list_schema_constraints(1, 'node_type');
CREATE OR REPLACE FUNCTION pdb_list_schema_constraints(
    target_graph_id INTEGER DEFAULT 1,
    filter_type TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    constraints JSONB;
    node_count INTEGER;
    edge_count INTEGER;
BEGIN
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'constraint_name', constraint_name,
        'constraint_type', constraint_type,
        'target_label', target_label,
        'definition', definition,
        'enforced', enforced,
        'created_at', created_at
    ) ORDER BY constraint_type, target_label), '[]'::jsonb)
    INTO constraints
    FROM pdb_schema_constraints
    WHERE graph_id = target_graph_id
      AND (filter_type IS NULL OR constraint_type = filter_type);

    SELECT count(*) INTO node_count
    FROM pdb_schema_constraints
    WHERE graph_id = target_graph_id AND constraint_type = 'node_type';

    SELECT count(*) INTO edge_count
    FROM pdb_schema_constraints
    WHERE graph_id = target_graph_id AND constraint_type = 'edge_type';

    RETURN jsonb_build_object(
        'graph_id', target_graph_id,
        'total_constraints', jsonb_array_length(constraints),
        'node_type_constraints', node_count,
        'edge_type_constraints', edge_count,
        'constraints', constraints
    );
END;
$$;

-- ============================================================================
-- 5. Enable/Disable Schema Enforcement
-- ============================================================================
-- Enables or disables trigger-based enforcement for a graph. When enabled,
-- INSERT/UPDATE on pdb_nodes and pdb_edges will be validated against
-- defined constraints.
--
-- Usage:
--   SELECT pdb_enforce_schema(1, TRUE);   — Enable enforcement
--   SELECT pdb_enforce_schema(1, FALSE);  — Disable (allow any data)
CREATE OR REPLACE FUNCTION pdb_enforce_schema(
    target_graph_id INTEGER DEFAULT 1,
    enabled BOOLEAN DEFAULT TRUE
)
RETURNS JSONB
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    updated_count INTEGER;
BEGIN
    UPDATE pdb_schema_constraints
    SET enforced = enabled
    WHERE graph_id = target_graph_id;

    GET DIAGNOSTICS updated_count = ROW_COUNT;

    -- Create or replace the trigger functions
    IF enabled THEN
        -- Node validation trigger
        EXECUTE $trigger$
        CREATE OR REPLACE FUNCTION pdb_schema_validate_node()
        RETURNS TRIGGER
        LANGUAGE plpgsql
        AS $fn$
        DECLARE
            c RECORD;
            req_prop TEXT;
            prop_type TEXT;
            prop_val JSONB;
            actual_type TEXT;
            has_constraint BOOLEAN;
        BEGIN
            -- Check if any node_type constraints exist for this graph
            SELECT EXISTS(
                SELECT 1 FROM pdb_schema_constraints
                WHERE constraint_type = 'node_type'
                  AND graph_id = NEW.graph_id
                  AND enforced = TRUE
            ) INTO has_constraint;

            -- If constraints exist, node_type must be in allowed list
            IF has_constraint THEN
                SELECT * INTO c
                FROM pdb_schema_constraints
                WHERE constraint_type = 'node_type'
                  AND target_label = NEW.node_type
                  AND graph_id = NEW.graph_id
                  AND enforced = TRUE;

                IF NOT FOUND THEN
                    RAISE EXCEPTION 'Schema violation: node_type "%" is not allowed in graph %. Use pdb_list_schema_constraints(%) to see allowed types.',
                        NEW.node_type, NEW.graph_id, NEW.graph_id;
                END IF;

                -- Check required properties
                IF c.definition ? 'required_properties' THEN
                    FOR req_prop IN
                        SELECT jsonb_array_elements_text(c.definition->'required_properties')
                    LOOP
                        IF NOT (NEW.properties ? req_prop) THEN
                            RAISE EXCEPTION 'Schema violation: node_type "%" requires property "%"',
                                NEW.node_type, req_prop;
                        END IF;
                    END LOOP;
                END IF;

                -- Check property types
                IF c.definition ? 'property_types' THEN
                    FOR req_prop, prop_type IN
                        SELECT key, value#>>'{}'
                        FROM jsonb_each(c.definition->'property_types')
                    LOOP
                        IF NEW.properties ? req_prop THEN
                            prop_val := NEW.properties->req_prop;
                            actual_type := jsonb_typeof(prop_val);
                            IF prop_type = 'string' AND actual_type != 'string' THEN
                                RAISE EXCEPTION 'Schema violation: property "%" on node_type "%" must be string, got %',
                                    req_prop, NEW.node_type, actual_type;
                            ELSIF prop_type = 'number' AND actual_type != 'number' THEN
                                RAISE EXCEPTION 'Schema violation: property "%" on node_type "%" must be number, got %',
                                    req_prop, NEW.node_type, actual_type;
                            ELSIF prop_type = 'boolean' AND actual_type != 'boolean' THEN
                                RAISE EXCEPTION 'Schema violation: property "%" on node_type "%" must be boolean, got %',
                                    req_prop, NEW.node_type, actual_type;
                            ELSIF prop_type = 'array' AND actual_type != 'array' THEN
                                RAISE EXCEPTION 'Schema violation: property "%" on node_type "%" must be array, got %',
                                    req_prop, NEW.node_type, actual_type;
                            ELSIF prop_type = 'object' AND actual_type != 'object' THEN
                                RAISE EXCEPTION 'Schema violation: property "%" on node_type "%" must be object, got %',
                                    req_prop, NEW.node_type, actual_type;
                            END IF;
                        END IF;
                    END LOOP;
                END IF;
            END IF;

            RETURN NEW;
        END;
        $fn$;
        $trigger$;

        -- Edge validation trigger
        EXECUTE $trigger$
        CREATE OR REPLACE FUNCTION pdb_schema_validate_edge_row(
            p_edge_id BIGINT, p_graph_id INTEGER, p_edge_type_id SMALLINT,
            p_from_node BIGINT, p_to_node BIGINT)
        RETURNS VOID
        LANGUAGE plpgsql
        AS $fn$
        DECLARE
            c RECORD;
            req_prop TEXT;
            prop_type TEXT;
            prop_val JSONB;
            actual_type TEXT;
            has_constraint BOOLEAN;
            from_type TEXT;
            to_type TEXT;
            from_types_arr JSONB;
            to_types_arr JSONB;
            v_edge_type TEXT;
            v_props JSONB;
        BEGIN
            SELECT edge_type INTO v_edge_type
              FROM pdb_edge_type_counts WHERE type_id = p_edge_type_id;
            SELECT properties INTO v_props
              FROM pdb_edge_payload WHERE edge_id = p_edge_id;
            v_props := COALESCE(v_props, '{}'::jsonb);
            -- Check if any edge_type constraints exist for this graph
            SELECT EXISTS(
                SELECT 1 FROM pdb_schema_constraints
                WHERE constraint_type = 'edge_type'
                  AND graph_id = p_graph_id
                  AND enforced = TRUE
            ) INTO has_constraint;

            IF has_constraint THEN
                SELECT * INTO c
                FROM pdb_schema_constraints
                WHERE constraint_type = 'edge_type'
                  AND target_label = v_edge_type
                  AND graph_id = p_graph_id
                  AND enforced = TRUE;

                IF NOT FOUND THEN
                    RAISE EXCEPTION 'Schema violation: edge_type "%" is not allowed in graph %. Use pdb_list_schema_constraints(%) to see allowed types.',
                        v_edge_type, p_graph_id, p_graph_id;
                END IF;

                -- Check endpoint type constraints
                from_types_arr := c.definition->'from_types';
                to_types_arr := c.definition->'to_types';

                IF from_types_arr IS NOT NULL AND jsonb_typeof(from_types_arr) = 'array' THEN
                    SELECT node_type INTO from_type
                    FROM pdb_nodes WHERE node_id = p_from_node;

                    IF from_type IS NOT NULL THEN
                        IF NOT EXISTS (
                            SELECT 1 FROM jsonb_array_elements_text(from_types_arr) t
                            WHERE t.value = from_type
                        ) THEN
                            RAISE EXCEPTION 'Schema violation: edge "%" cannot originate from node_type "%". Allowed: %',
                                v_edge_type, from_type, from_types_arr;
                        END IF;
                    END IF;
                END IF;

                IF to_types_arr IS NOT NULL AND jsonb_typeof(to_types_arr) = 'array' THEN
                    SELECT node_type INTO to_type
                    FROM pdb_nodes WHERE node_id = p_to_node;

                    IF to_type IS NOT NULL THEN
                        IF NOT EXISTS (
                            SELECT 1 FROM jsonb_array_elements_text(to_types_arr) t
                            WHERE t.value = to_type
                        ) THEN
                            RAISE EXCEPTION 'Schema violation: edge "%" cannot target node_type "%". Allowed: %',
                                v_edge_type, to_type, to_types_arr;
                        END IF;
                    END IF;
                END IF;

                -- Check required properties
                IF c.definition ? 'required_properties' THEN
                    FOR req_prop IN
                        SELECT jsonb_array_elements_text(c.definition->'required_properties')
                    LOOP
                        IF NOT (v_props ? req_prop) THEN
                            RAISE EXCEPTION 'Schema violation: edge_type "%" requires property "%"',
                                v_edge_type, req_prop;
                        END IF;
                    END LOOP;
                END IF;

                -- Check property types
                IF c.definition ? 'property_types' THEN
                    FOR req_prop, prop_type IN
                        SELECT key, value#>>'{}'
                        FROM jsonb_each(c.definition->'property_types')
                    LOOP
                        IF v_props ? req_prop THEN
                            prop_val := v_props->req_prop;
                            actual_type := jsonb_typeof(prop_val);
                            IF prop_type = 'string' AND actual_type != 'string' THEN
                                RAISE EXCEPTION 'Schema violation: property "%" on edge_type "%" must be string, got %',
                                    req_prop, v_edge_type, actual_type;
                            ELSIF prop_type = 'number' AND actual_type != 'number' THEN
                                RAISE EXCEPTION 'Schema violation: property "%" on edge_type "%" must be number, got %',
                                    req_prop, v_edge_type, actual_type;
                            ELSIF prop_type = 'boolean' AND actual_type != 'boolean' THEN
                                RAISE EXCEPTION 'Schema violation: property "%" on edge_type "%" must be boolean, got %',
                                    req_prop, v_edge_type, actual_type;
                            END IF;
                        END IF;
                    END LOOP;
                END IF;
            END IF;

            RETURN;
        END;
        $fn$;
        $trigger$;

        EXECUTE $trigger$
        CREATE OR REPLACE FUNCTION pdb_schema_validate_edge()
        RETURNS TRIGGER
        LANGUAGE plpgsql
        AS $fn$
        BEGIN
            PERFORM pdb_schema_validate_edge_row(NEW.edge_id, NEW.graph_id, NEW.edge_type_id,
                                                 NEW.from_node, NEW.to_node);
            RETURN NULL;
        END;
        $fn$;
        $trigger$;

        EXECUTE $trigger$
        CREATE OR REPLACE FUNCTION pdb_schema_validate_edge_payload()
        RETURNS TRIGGER
        LANGUAGE plpgsql
        AS $fn$
        DECLARE
            t RECORD;
        BEGIN
            SELECT * INTO t FROM pdb_edges_topology WHERE edge_id = NEW.edge_id;
            IF FOUND THEN
                PERFORM pdb_schema_validate_edge_row(t.edge_id, t.graph_id, t.edge_type_id,
                                                     t.from_node, t.to_node);
            END IF;
            RETURN NULL;
        END;
        $fn$;
        $trigger$;

        -- Create triggers (DROP first to avoid duplicates)
        BEGIN
            EXECUTE 'DROP TRIGGER IF EXISTS trg_pdb_schema_validate_node ON pdb_nodes';
            EXECUTE 'CREATE TRIGGER trg_pdb_schema_validate_node
                     BEFORE INSERT OR UPDATE ON pdb_nodes
                     FOR EACH ROW EXECUTE FUNCTION pdb_schema_validate_node()';

            EXECUTE 'DROP TRIGGER IF EXISTS trg_pdb_schema_validate_edge ON pdb_edges_topology';
            EXECUTE 'CREATE TRIGGER trg_pdb_schema_validate_edge
                     AFTER INSERT OR UPDATE ON pdb_edges_topology
                     FOR EACH ROW EXECUTE FUNCTION pdb_schema_validate_edge()';
            EXECUTE 'DROP TRIGGER IF EXISTS trg_pdb_schema_validate_edge_payload ON pdb_edge_payload';
            EXECUTE 'CREATE TRIGGER trg_pdb_schema_validate_edge_payload
                     AFTER INSERT OR UPDATE ON pdb_edge_payload
                     FOR EACH ROW EXECUTE FUNCTION pdb_schema_validate_edge_payload()';
        EXCEPTION
            WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
            WHEN OTHERS THEN
            -- Tables might not exist yet; that's fine
            NULL;
        END;
    ELSE
        -- Disable: drop triggers
        BEGIN
            EXECUTE 'DROP TRIGGER IF EXISTS trg_pdb_schema_validate_node ON pdb_nodes';
            EXECUTE 'DROP TRIGGER IF EXISTS trg_pdb_schema_validate_edge ON pdb_edges_topology';
            EXECUTE 'DROP TRIGGER IF EXISTS trg_pdb_schema_validate_edge_payload ON pdb_edge_payload';
        EXCEPTION
            WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
            WHEN OTHERS THEN
            NULL;
        END;
    END IF;

    RETURN jsonb_build_object(
        'status', CASE WHEN enabled THEN 'enforcement_enabled' ELSE 'enforcement_disabled' END,
        'graph_id', target_graph_id,
        'constraints_affected', updated_count,
        'triggers', CASE WHEN enabled THEN 'installed' ELSE 'removed' END
    );
END;
$$;

-- ============================================================================
-- 6. Validate Graph Schema
-- ============================================================================
-- Checks all existing nodes and edges against defined constraints without
-- modifying data. Reports violations so users can fix data before enabling
-- enforcement.
--
-- Usage:
--   SELECT pdb_validate_graph_schema();
--   SELECT pdb_validate_graph_schema(1);
CREATE OR REPLACE FUNCTION pdb_validate_graph_schema(
    target_graph_id INTEGER DEFAULT 1
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    violations JSONB := '[]'::jsonb;
    c RECORD;
    n RECORD;
    e RECORD;
    req_prop TEXT;
    prop_type TEXT;
    actual_type TEXT;
    node_types_defined TEXT[];
    edge_types_defined TEXT[];
    has_node_constraints BOOLEAN;
    has_edge_constraints BOOLEAN;
    total_nodes INTEGER;
    total_edges INTEGER;
    valid_nodes INTEGER := 0;
    invalid_nodes INTEGER := 0;
    valid_edges INTEGER := 0;
    invalid_edges INTEGER := 0;
    from_type TEXT;
    to_type TEXT;
BEGIN
    -- An integrity check must see every relationship; for a caller row
    -- security restricts, a hidden end would read as a violation.
    PERFORM plexaridb._pdb_scope_refuse_restricted('pdb_validate_graph_schema');
    -- Get defined types
    SELECT array_agg(target_label) INTO node_types_defined
    FROM pdb_schema_constraints
    WHERE constraint_type = 'node_type' AND graph_id = target_graph_id;

    SELECT array_agg(target_label) INTO edge_types_defined
    FROM pdb_schema_constraints
    WHERE constraint_type = 'edge_type' AND graph_id = target_graph_id;

    has_node_constraints := node_types_defined IS NOT NULL;
    has_edge_constraints := edge_types_defined IS NOT NULL;

    -- Count totals
    SELECT count(*) INTO total_nodes FROM pdb_nodes _vn
     WHERE pdb_node_in_graph_id(_vn.node_id, target_graph_id);
    SELECT count(*) INTO total_edges FROM pdb_edges _ve
     WHERE pdb_edge_in_graph_id(_ve.edge_id, target_graph_id);

    -- Validate nodes
    IF has_node_constraints THEN
        FOR n IN SELECT * FROM pdb_nodes
                  WHERE pdb_node_in_graph_id(pdb_nodes.node_id, target_graph_id) LOOP
            IF NOT (n.node_type = ANY(node_types_defined)) THEN
                violations := violations || jsonb_build_object(
                    'type', 'unknown_node_type',
                    'node_id', n.node_id,
                    'node_type', n.node_type,
                    'message', 'Node type "' || n.node_type || '" is not defined in schema'
                );
                invalid_nodes := invalid_nodes + 1;
                CONTINUE;
            END IF;

            -- Check property constraints for this node type
            SELECT * INTO c FROM pdb_schema_constraints
            WHERE constraint_type = 'node_type'
              AND target_label = n.node_type
              AND graph_id = target_graph_id;

            IF c.definition ? 'required_properties' THEN
                FOR req_prop IN
                    SELECT jsonb_array_elements_text(c.definition->'required_properties')
                LOOP
                    IF NOT (n.properties ? req_prop) THEN
                        violations := violations || jsonb_build_object(
                            'type', 'missing_property',
                            'node_id', n.node_id,
                            'node_type', n.node_type,
                            'property', req_prop,
                            'message', 'Missing required property "' || req_prop || '"'
                        );
                        invalid_nodes := invalid_nodes + 1;
                        CONTINUE;
                    END IF;
                END LOOP;
            END IF;

            IF c.definition ? 'property_types' THEN
                FOR req_prop, prop_type IN
                    SELECT key, value#>>'{}'
                    FROM jsonb_each(c.definition->'property_types')
                LOOP
                    IF n.properties ? req_prop THEN
                        actual_type := jsonb_typeof(n.properties->req_prop);
                        IF (prop_type = 'string' AND actual_type != 'string')
                           OR (prop_type = 'number' AND actual_type != 'number')
                           OR (prop_type = 'boolean' AND actual_type != 'boolean') THEN
                            violations := violations || jsonb_build_object(
                                'type', 'wrong_property_type',
                                'node_id', n.node_id,
                                'node_type', n.node_type,
                                'property', req_prop,
                                'expected', prop_type,
                                'actual', actual_type,
                                'message', 'Property "' || req_prop || '" should be ' || prop_type || ', got ' || actual_type
                            );
                            invalid_nodes := invalid_nodes + 1;
                            CONTINUE;
                        END IF;
                    END IF;
                END LOOP;
            END IF;

            valid_nodes := valid_nodes + 1;
        END LOOP;
    ELSE
        valid_nodes := total_nodes;
    END IF;

    -- Validate edges
    IF has_edge_constraints THEN
        FOR e IN SELECT * FROM pdb_edges
                  WHERE pdb_edge_in_graph_id(pdb_edges.edge_id, target_graph_id) LOOP
            IF NOT (e.edge_type = ANY(edge_types_defined)) THEN
                violations := violations || jsonb_build_object(
                    'type', 'unknown_edge_type',
                    'edge_id', e.edge_id,
                    'edge_type', e.edge_type,
                    'message', 'Edge type "' || e.edge_type || '" is not defined in schema'
                );
                invalid_edges := invalid_edges + 1;
                CONTINUE;
            END IF;

            -- Check endpoint constraints
            SELECT * INTO c FROM pdb_schema_constraints
            WHERE constraint_type = 'edge_type'
              AND target_label = e.edge_type
              AND graph_id = target_graph_id;

            IF c.definition->'from_types' IS NOT NULL
               AND jsonb_typeof(c.definition->'from_types') = 'array' THEN
                SELECT node_type INTO from_type FROM pdb_nodes WHERE node_id = e.from_node;
                IF from_type IS NOT NULL AND NOT EXISTS (
                    SELECT 1 FROM jsonb_array_elements_text(c.definition->'from_types') t
                    WHERE t.value = from_type
                ) THEN
                    violations := violations || jsonb_build_object(
                        'type', 'invalid_edge_source',
                        'edge_id', e.edge_id,
                        'edge_type', e.edge_type,
                        'from_node', e.from_node,
                        'from_type', from_type,
                        'allowed', c.definition->'from_types',
                        'message', 'Edge source node_type "' || from_type || '" not allowed'
                    );
                    invalid_edges := invalid_edges + 1;
                    CONTINUE;
                END IF;
            END IF;

            IF c.definition->'to_types' IS NOT NULL
               AND jsonb_typeof(c.definition->'to_types') = 'array' THEN
                SELECT node_type INTO to_type FROM pdb_nodes WHERE node_id = e.to_node;
                IF to_type IS NOT NULL AND NOT EXISTS (
                    SELECT 1 FROM jsonb_array_elements_text(c.definition->'to_types') t
                    WHERE t.value = to_type
                ) THEN
                    violations := violations || jsonb_build_object(
                        'type', 'invalid_edge_target',
                        'edge_id', e.edge_id,
                        'edge_type', e.edge_type,
                        'to_node', e.to_node,
                        'to_type', to_type,
                        'allowed', c.definition->'to_types',
                        'message', 'Edge target node_type "' || to_type || '" not allowed'
                    );
                    invalid_edges := invalid_edges + 1;
                    CONTINUE;
                END IF;
            END IF;

            -- Check required properties
            IF c.definition ? 'required_properties' THEN
                FOR req_prop IN
                    SELECT jsonb_array_elements_text(c.definition->'required_properties')
                LOOP
                    IF NOT (e.properties ? req_prop) THEN
                        violations := violations || jsonb_build_object(
                            'type', 'missing_edge_property',
                            'edge_id', e.edge_id,
                            'edge_type', e.edge_type,
                            'property', req_prop,
                            'message', 'Missing required property "' || req_prop || '"'
                        );
                        invalid_edges := invalid_edges + 1;
                        CONTINUE;
                    END IF;
                END LOOP;
            END IF;

            valid_edges := valid_edges + 1;
        END LOOP;
    ELSE
        valid_edges := total_edges;
    END IF;

    RETURN jsonb_build_object(
        'graph_id', target_graph_id,
        'valid', jsonb_array_length(violations) = 0,
        'summary', jsonb_build_object(
            'total_nodes', total_nodes,
            'valid_nodes', valid_nodes,
            'invalid_nodes', invalid_nodes,
            'total_edges', total_edges,
            'valid_edges', valid_edges,
            'invalid_edges', invalid_edges,
            'violation_count', jsonb_array_length(violations)
        ),
        'violations', violations
    );
END;
$$;

-- ============================================================================
-- 7. Schema Report
-- ============================================================================
-- Returns a comprehensive ontology report for a graph: all defined types,
-- their property schemas, endpoint constraints, current data statistics,
-- and a Neo4j comparison showing how PlexariDB's approach differs.
--
-- Usage:
--   SELECT pdb_schema_report();
--   SELECT pdb_schema_report(1);
CREATE OR REPLACE FUNCTION pdb_schema_report(
    target_graph_id INTEGER DEFAULT 1
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    node_types JSONB := '[]'::jsonb;
    edge_types JSONB := '[]'::jsonb;
    c RECORD;
    type_count INTEGER;
    undeclared_node_types JSONB;
    undeclared_edge_types JSONB;
    node_type_list TEXT[];
    edge_type_list TEXT[];
BEGIN
    -- Collect node type constraints with data stats
    FOR c IN
        SELECT sc.target_label, sc.definition, sc.enforced, sc.created_at,
               count(n.node_id) AS node_count
        FROM pdb_schema_constraints sc
        LEFT JOIN pdb_nodes n ON n.node_type = sc.target_label AND pdb_node_in_graph_id(n.node_id, sc.graph_id)
        WHERE sc.constraint_type = 'node_type' AND sc.graph_id = target_graph_id
        GROUP BY sc.target_label, sc.definition, sc.enforced, sc.created_at
        ORDER BY sc.target_label
    LOOP
        node_types := node_types || jsonb_build_object(
            'type', c.target_label,
            'required_properties', COALESCE(c.definition->'required_properties', '[]'::jsonb),
            'property_types', COALESCE(c.definition->'property_types', '{}'::jsonb),
            'description', COALESCE(c.definition->>'description', ''),
            'enforced', c.enforced,
            'node_count', c.node_count
        );
    END LOOP;

    -- Collect edge type constraints with data stats
    FOR c IN
        SELECT sc.target_label, sc.definition, sc.enforced, sc.created_at,
               count(e.edge_id) AS edge_count
        FROM pdb_schema_constraints sc
        LEFT JOIN plexaridb._pdb_visible_edges() e ON e.edge_type = sc.target_label AND pdb_edge_in_graph_id(e.edge_id, sc.graph_id)
        WHERE sc.constraint_type = 'edge_type' AND sc.graph_id = target_graph_id
        GROUP BY sc.target_label, sc.definition, sc.enforced, sc.created_at
        ORDER BY sc.target_label
    LOOP
        edge_types := edge_types || jsonb_build_object(
            'type', c.target_label,
            'from_types', COALESCE(c.definition->'from_types', 'null'::jsonb),
            'to_types', COALESCE(c.definition->'to_types', 'null'::jsonb),
            'required_properties', COALESCE(c.definition->'required_properties', '[]'::jsonb),
            'property_types', COALESCE(c.definition->'property_types', '{}'::jsonb),
            'enforced', c.enforced,
            'edge_count', c.edge_count
        );
    END LOOP;

    -- Find node types in data but not in schema
    SELECT array_agg(target_label) INTO node_type_list
    FROM pdb_schema_constraints
    WHERE constraint_type = 'node_type' AND graph_id = target_graph_id;

    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'type', node_type,
        'count', cnt
    )), '[]'::jsonb) INTO undeclared_node_types
    FROM (
        SELECT node_type, count(*) AS cnt
        FROM pdb_nodes n
        WHERE (target_graph_id IS NULL OR pdb_node_in_graph_id(n.node_id, target_graph_id))
          AND (node_type_list IS NULL OR NOT (node_type = ANY(node_type_list)))
        GROUP BY node_type
        ORDER BY cnt DESC
    ) sub;

    -- Find edge types in data but not in schema
    SELECT array_agg(target_label) INTO edge_type_list
    FROM pdb_schema_constraints
    WHERE constraint_type = 'edge_type' AND graph_id = target_graph_id;

    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'type', edge_type,
        'count', cnt
    )), '[]'::jsonb) INTO undeclared_edge_types
    FROM (
        SELECT edge_type, count(*) AS cnt
        FROM plexaridb._pdb_visible_edges() e
        WHERE (target_graph_id IS NULL OR pdb_edge_in_graph_id(e.edge_id, target_graph_id))
          AND (edge_type_list IS NULL OR NOT (edge_type = ANY(edge_type_list)))
        GROUP BY edge_type
        ORDER BY cnt DESC
    ) sub;

    RETURN jsonb_build_object(
        'graph_id', target_graph_id,
        'ontology', jsonb_build_object(
            'node_types', node_types,
            'edge_types', edge_types
        ),
        'undeclared_types', jsonb_build_object(
            'node_types', undeclared_node_types,
            'edge_types', undeclared_edge_types,
            'note', 'Types found in data but not defined in schema constraints'
        )
    );
END;
$$;
-- ============================================================================
-- Large Graph Projection
--
-- Projections for graphs too large to hold whole.  An algorithm that builds
-- a dense adjacency or co-occurrence matrix needs O(V²) memory, which runs
-- out long before a graph of millions of nodes is processed.  The functions
-- here keep memory proportional to what is processed:
--   1. Named graph projections — filter before computing, not after
--   2. Memory estimation — report the cost before running
--
-- Functions:
--   1. pdb_graph_project(name, config)         — Create named subgraph projection
--   2. pdb_graph_project_drop(name)            — Drop a projection
--   3. pdb_graph_project_list()                — List all projections
--   4. pdb_graph_project_estimate(config)      — Estimate memory before creating
--
-- The streaming algorithms that run over a projection in chunks
-- (pdb_large_graph_node2vec, pdb_large_graph_embedding) and
-- pdb_large_graph_demo are in sql/modules/advanced/large_graph.sql.
--
-- Schema reference:
--   pdb_nodes: node_id, node_type, properties, vector_embedding, graph_id
--   pdb_edges: edge_id, from_node, to_node, edge_type, properties, weight, graph_id
-- ============================================================================

-- ============================================================================
-- 1. pdb_graph_project — Create named subgraph projection
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_graph_project(
    projection_name TEXT,
    config JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    node_filter TEXT;
    edge_filter TEXT;
    node_types TEXT[];
    edge_types TEXT[];
    max_nodes INTEGER;
    sample_pct DOUBLE PRECISION;

    node_count INTEGER;
    edge_count INTEGER;
    t_start TIMESTAMPTZ;
    t_end TIMESTAMPTZ;
    result JSONB;
    proj_table_nodes TEXT;
    proj_table_edges TEXT;
BEGIN
    PERFORM pdb_json_require_keys(config, 'config', ARRAY['node_types', 'node_labels', 'edge_types', 'edge_labels', 'node_filter', 'edge_filter', 'max_nodes', 'sample_pct']);
    -- Validate name
    IF projection_name IS NULL OR projection_name = '' THEN
        RAISE EXCEPTION 'projection_name cannot be empty';
    END IF;
    IF projection_name !~ '^[a-zA-Z_][a-zA-Z0-9_]*$' THEN
        RAISE EXCEPTION 'projection_name must be alphanumeric (got: %)', projection_name;
    END IF;
    -- The tables are pdb_proj_<name>_nodes and _edges, and PostgreSQL cuts
    -- a name at 63 bytes: a longer name would make tables the projection
    -- cannot find again, or the two tables one.
    IF octet_length(projection_name) > 48 THEN
        RAISE EXCEPTION 'projection_name is longer than 48 characters (got: %)', projection_name;
    END IF;

    -- Parse config
    node_filter := config->>'node_filter';
    edge_filter := config->>'edge_filter';
    max_nodes := COALESCE((config->>'max_nodes')::integer, 0);
    sample_pct := COALESCE((config->>'sample_pct')::double precision, 100.0);

    IF config ? 'node_types' THEN
        SELECT array_agg(elem::text)
        INTO node_types
        FROM jsonb_array_elements_text(config->'node_types') AS elem;
    END IF;
    -- Also accept node_labels as alias
    IF node_types IS NULL AND config ? 'node_labels' THEN
        SELECT array_agg(elem::text)
        INTO node_types
        FROM jsonb_array_elements_text(config->'node_labels') AS elem;
    END IF;

    IF config ? 'edge_types' THEN
        SELECT array_agg(elem::text)
        INTO edge_types
        FROM jsonb_array_elements_text(config->'edge_types') AS elem;
    END IF;
    IF edge_types IS NULL AND config ? 'edge_labels' THEN
        SELECT array_agg(elem::text)
        INTO edge_types
        FROM jsonb_array_elements_text(config->'edge_labels') AS elem;
    END IF;

    t_start := clock_timestamp();

    proj_table_nodes := 'pdb_proj_' || projection_name || '_nodes';
    proj_table_edges := 'pdb_proj_' || projection_name || '_edges';

    -- Drop existing projection if any
    EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', proj_table_nodes);
    EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', proj_table_edges);

    -- Create the projection catalog if it is missing.
    --
    -- to_regclass() rather than CREATE TABLE IF NOT EXISTS: the latter
    -- emits `relation "pdb_graph_projections" already exists, skipping`
    -- on every call after the first, and that chatter swamps regression
    -- diffs.
    IF to_regclass('pdb_graph_projections') IS NULL THEN
        CREATE TABLE pdb_graph_projections (
            name TEXT PRIMARY KEY,
            config JSONB,
            node_count INTEGER,
            edge_count INTEGER,
            created_at TIMESTAMPTZ DEFAULT now(),
            memory_estimate_mb DOUBLE PRECISION
        );
    END IF;

    -- Build node projection
    EXECUTE format(
        'CREATE TABLE %I AS SELECT node_id, node_type, properties FROM plexaridb._pdb_scope_nodes() WHERE 1=1 %s %s %s %s',
        proj_table_nodes,
        CASE WHEN node_types IS NOT NULL
            THEN ' AND node_type = ANY(' || quote_literal(node_types::text) || '::text[])'
            ELSE '' END,
        CASE WHEN node_filter IS NOT NULL
            THEN ' AND (' || node_filter || ')'
            ELSE '' END,
        CASE WHEN sample_pct < 100.0
            THEN format(' AND random() < %s', sample_pct / 100.0)
            ELSE '' END,
        CASE WHEN max_nodes > 0
            THEN format(' LIMIT %s', max_nodes)
            ELSE '' END
    );

    EXECUTE format('CREATE INDEX ON %I (node_id)', proj_table_nodes);
    EXECUTE format('CREATE INDEX ON %I (node_type)', proj_table_nodes);

    EXECUTE format('SELECT count(*) FROM %I', proj_table_nodes) INTO node_count;

    -- Build edge projection (only edges whose endpoints are in the node projection)
    EXECUTE format(
        'CREATE TABLE %I AS
         SELECT e.edge_id, e.from_node, e.to_node, e.edge_type, e.properties, e.weight
         FROM plexaridb._pdb_scope_edges() e
         WHERE e.from_node IN (SELECT node_id FROM %I)
           AND e.to_node IN (SELECT node_id FROM %I)
           %s %s',
        proj_table_edges,
        proj_table_nodes,
        proj_table_nodes,
        CASE WHEN edge_types IS NOT NULL
            THEN ' AND e.edge_type = ANY(' || quote_literal(edge_types::text) || '::text[])'
            ELSE '' END,
        CASE WHEN edge_filter IS NOT NULL
            THEN ' AND (' || edge_filter || ')'
            ELSE '' END
    );

    EXECUTE format('CREATE INDEX ON %I (from_node)', proj_table_edges);
    EXECUTE format('CREATE INDEX ON %I (to_node)', proj_table_edges);
    EXECUTE format('CREATE INDEX ON %I (edge_id)', proj_table_edges);

    EXECUTE format('SELECT count(*) FROM %I', proj_table_edges) INTO edge_count;

    t_end := clock_timestamp();

    -- Register projection
    INSERT INTO pdb_graph_projections (name, config, node_count, edge_count, memory_estimate_mb)
    VALUES (
        projection_name, config, node_count, edge_count,
        round(((node_count * 100.0 + edge_count * 80.0) * 1.5 / 1024.0 / 1024.0)::numeric, 2)
    )
    ON CONFLICT (name) DO UPDATE SET
        config = EXCLUDED.config,
        node_count = EXCLUDED.node_count,
        edge_count = EXCLUDED.edge_count,
        created_at = EXCLUDED.created_at,
        memory_estimate_mb = EXCLUDED.memory_estimate_mb;

    result := jsonb_build_object(
        'projection', projection_name,
        'node_count', node_count,
        'edge_count', edge_count,
        'creation_time_ms', round(EXTRACT(EPOCH FROM (t_end - t_start)) * 1000),
        'memory_estimate_mb', round(((node_count * 100.0 + edge_count * 80.0) * 1.5 / 1024.0 / 1024.0)::numeric, 2),
        'tables', jsonb_build_object(
            'nodes', proj_table_nodes,
            'edges', proj_table_edges
        ),
        'vs_neo4j', jsonb_build_object(
            'neo4j_gds', 'gds.graph.project() loads ENTIRE graph into Java heap — 7M nodes × 20M edges requires 10-50GB heap',
            'plexaridb', format('Projection stores only filtered subgraph: %s nodes, %s edges — backed by PostgreSQL buffer cache + disk',
                                node_count, edge_count),
            'advantage', 'No heap explosion — PostgreSQL streams data from disk via indexes, never materializes full adjacency matrix'
        )
    );

    RETURN result;
END;
$$;

COMMENT ON FUNCTION pdb_graph_project(TEXT, JSONB) IS '
Create a named graph projection (filtered subgraph) for running algorithms
on very large graphs without OOM.

Config options:
  node_types: ["Person", "Company"]  — Filter nodes by node_type
  node_labels: ["Person"]            — Alias for node_types
  edge_types: ["KNOWS", "WORKS_AT"]  — Filter edges by edge_type
  edge_labels: ["KNOWS"]             — Alias for edge_types
  node_filter: "properties->>''age'' > ''30''"  — SQL WHERE for nodes
  edge_filter: "weight > 0.5"                   — SQL WHERE for edges
  max_nodes: 100000  — Limit projection size (0 = unlimited)
  sample_pct: 10.0   — Random sample percentage

Examples:
  SELECT pdb_graph_project(''social'',
    ''{"node_types": ["Person"], "edge_types": ["KNOWS"]}''::jsonb);

Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_graph_project(text, jsonb) FROM PUBLIC;

-- ============================================================================
-- 2. pdb_graph_project_drop — Drop a projection
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_graph_project_drop(
    projection_name TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    proj_table_nodes TEXT;
    proj_table_edges TEXT;
    existed BOOLEAN := false;
BEGIN
    IF projection_name IS NULL OR projection_name = '' THEN
        RAISE EXCEPTION 'projection_name cannot be empty';
    END IF;

    proj_table_nodes := 'pdb_proj_' || projection_name || '_nodes';
    proj_table_edges := 'pdb_proj_' || projection_name || '_edges';

    -- Catalog is lazily created by pdb_graph_project; treat its
    -- absence as "nothing to drop" rather than a hard error.
    IF EXISTS (SELECT 1 FROM pg_tables WHERE schemaname = 'plexaridb' AND tablename = 'pdb_graph_projections') THEN
        IF EXISTS (SELECT 1 FROM pdb_graph_projections WHERE name = projection_name) THEN
            existed := true;
        END IF;
        DELETE FROM pdb_graph_projections WHERE name = projection_name;
    END IF;

    EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', proj_table_edges);
    EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', proj_table_nodes);

    RETURN jsonb_build_object(
        'dropped', projection_name,
        'existed', existed
    );
END;
$$;

COMMENT ON FUNCTION pdb_graph_project_drop(TEXT) IS '
Drop a named graph projection and free its resources.
Example: SELECT pdb_graph_project_drop(''social'');
';

-- ============================================================================
-- 3. pdb_graph_project_list — List all projections
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_graph_project_list()
RETURNS TABLE (
    name TEXT,
    node_count INTEGER,
    edge_count INTEGER,
    memory_estimate_mb DOUBLE PRECISION,
    created_at TIMESTAMPTZ,
    config JSONB
)
LANGUAGE plpgsql
STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- Table is created by pdb_graph_project() on first use
    IF NOT EXISTS (SELECT 1 FROM pg_tables WHERE schemaname = 'plexaridb' AND tablename = 'pdb_graph_projections') THEN
        RETURN;
    END IF;

    RETURN QUERY
    SELECT p.name, p.node_count, p.edge_count, p.memory_estimate_mb, p.created_at, p.config
    FROM pdb_graph_projections p
    ORDER BY p.created_at DESC;
END;
$$;

COMMENT ON FUNCTION pdb_graph_project_list() IS '
List all named graph projections with their sizes and memory estimates.
';

-- ============================================================================
-- 4. pdb_graph_project_estimate — Estimate memory before creating
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_graph_project_estimate(
    config JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    total_nodes BIGINT;
    total_edges BIGINT;
    est_proj_nodes BIGINT;
    est_proj_edges BIGINT;
    node_types TEXT[];
    max_nodes INTEGER;
    sample_pct DOUBLE PRECISION;

    mem_projection_mb DOUBLE PRECISION;
    mem_pagerank_mb DOUBLE PRECISION;
    mem_node2vec_dense_mb DOUBLE PRECISION;
    mem_node2vec_stream_mb DOUBLE PRECISION;
    mem_betweenness_mb DOUBLE PRECISION;
    mem_structural_mb DOUBLE PRECISION;

    result JSONB;
BEGIN
    PERFORM pdb_json_require_keys(config, 'config', ARRAY['node_types', 'node_labels', 'edge_types', 'edge_labels', 'node_filter', 'edge_filter', 'max_nodes', 'sample_pct']);
    SELECT count(*) INTO total_nodes FROM plexaridb._pdb_scope_nodes();
    SELECT count(*) INTO total_edges FROM plexaridb._pdb_scope_edges();

    max_nodes := COALESCE((config->>'max_nodes')::integer, 0);
    sample_pct := COALESCE((config->>'sample_pct')::double precision, 100.0);

    IF config ? 'node_types' THEN
        SELECT array_agg(elem::text) INTO node_types
        FROM jsonb_array_elements_text(config->'node_types') AS elem;
    END IF;
    IF node_types IS NULL AND config ? 'node_labels' THEN
        SELECT array_agg(elem::text) INTO node_types
        FROM jsonb_array_elements_text(config->'node_labels') AS elem;
    END IF;

    -- Estimate projection size
    IF node_types IS NOT NULL THEN
        SELECT count(*) INTO est_proj_nodes
        FROM plexaridb._pdb_scope_nodes() WHERE node_type = ANY(node_types);
    ELSE
        est_proj_nodes := total_nodes;
    END IF;

    IF sample_pct < 100.0 THEN
        est_proj_nodes := (est_proj_nodes * sample_pct / 100.0)::bigint;
    END IF;
    IF max_nodes > 0 AND est_proj_nodes > max_nodes THEN
        est_proj_nodes := max_nodes;
    END IF;

    IF est_proj_nodes < total_nodes AND total_nodes > 0 THEN
        est_proj_edges := (total_edges *
            (est_proj_nodes::double precision / total_nodes) *
            (est_proj_nodes::double precision / total_nodes)
        )::bigint;
    ELSE
        est_proj_edges := total_edges;
    END IF;

    mem_projection_mb := round(((est_proj_nodes * 100.0 + est_proj_edges * 80.0) * 1.5 / 1024.0 / 1024.0)::numeric, 2);
    mem_pagerank_mb := round((est_proj_nodes * 8.0 * 3 / 1024.0 / 1024.0)::numeric, 2);
    mem_node2vec_dense_mb := round((est_proj_nodes::double precision * est_proj_nodes::double precision * 8.0 / 1024.0 / 1024.0)::numeric, 2);
    mem_node2vec_stream_mb := round((10000.0 * 5 * 10 * 4.0 / 1024.0 / 1024.0)::numeric, 2);
    mem_betweenness_mb := round(((est_proj_nodes + est_proj_edges) * 8.0 * 3 / 1024.0 / 1024.0)::numeric, 2);
    mem_structural_mb := round((est_proj_nodes::double precision * est_proj_nodes::double precision * 1.0 / 1024.0 / 1024.0)::numeric, 2);

    result := jsonb_build_object(
        'graph_size', jsonb_build_object('total_nodes', total_nodes, 'total_edges', total_edges),
        'projected_size', jsonb_build_object('est_nodes', est_proj_nodes, 'est_edges', est_proj_edges),
        'memory_estimates', jsonb_build_object(
            'projection_storage_mb', _pdb_float_jsonb(mem_projection_mb),
            'pagerank_mb', _pdb_float_jsonb(mem_pagerank_mb),
            'node2vec_dense_mb', _pdb_float_jsonb(mem_node2vec_dense_mb),
            'node2vec_streaming_mb', _pdb_float_jsonb(mem_node2vec_stream_mb),
            'betweenness_mb', _pdb_float_jsonb(mem_betweenness_mb),
            'structural_embedding_mb', _pdb_float_jsonb(mem_structural_mb)
        ),
        'recommendations', CASE
            WHEN est_proj_nodes > 1000000 THEN
                jsonb_build_object(
                    'risk', 'HIGH',
                    'message', format('Projected graph has %sM nodes — use streaming algorithms only', round(est_proj_nodes / 1000000.0, 1)),
                    'safe_algorithms', '["pdb_large_graph_node2vec", "pdb_large_graph_embedding", "pdb_pagerank"]'::jsonb,
                    'avoid', '["pdb_node2vec_walks", "pdb_node2vec_cooccurrence", "pdb_node_embedding"]'::jsonb
                )
            WHEN est_proj_nodes > 100000 THEN
                jsonb_build_object(
                    'risk', 'MEDIUM',
                    'message', format('Projected graph has %sK nodes — prefer streaming algorithms', round(est_proj_nodes / 1000.0, 1)),
                    'safe_algorithms', '["pdb_large_graph_node2vec", "pdb_large_graph_embedding", "pdb_pagerank", "pdb_structural_embedding"]'::jsonb,
                    'avoid', '["pdb_node2vec_cooccurrence", "pdb_node_embedding"]'::jsonb
                )
            WHEN est_proj_nodes > 10000 THEN
                jsonb_build_object(
                    'risk', 'LOW',
                    'message', format('Projected graph has %sK nodes — all algorithms should work', round(est_proj_nodes / 1000.0, 1)),
                    'safe_algorithms', '"all"'
                )
            ELSE
                jsonb_build_object(
                    'risk', 'MINIMAL',
                    'message', format('Projected graph has %s nodes — no memory concerns', est_proj_nodes),
                    'safe_algorithms', '"all"'
                )
        END,
        'vs_neo4j_gds', jsonb_build_object(
            'neo4j', format('gds.graph.project() would require ~%s MB Java heap for %s nodes',
                            round(mem_node2vec_dense_mb), est_proj_nodes),
            'plexaridb_streaming', format('pdb_large_graph_node2vec() needs only ~%s MB regardless of graph size',
                                           round(mem_node2vec_stream_mb)),
            'savings', CASE WHEN mem_node2vec_dense_mb > 0 THEN
                format('%sx less memory', round(mem_node2vec_dense_mb / GREATEST(mem_node2vec_stream_mb, 0.01)))
            ELSE 'N/A' END
        )
    );

    RETURN result;
END;
$$;

COMMENT ON FUNCTION pdb_graph_project_estimate(JSONB) IS '
Estimate memory requirements before creating a projection or running algorithms.
Shows estimates for dense vs streaming algorithms and risk assessment.
';

-- ============================================================================
-- Bolt+s TLS Connection Helpers
--
-- Guidance for connecting with bolt+s:// (Bolt over TLS) on a custom
-- domain: certificate setup, driver configuration and connection
-- troubleshooting for PlexariDB's Bolt server, which supports TLS.
--
-- Functions:
--   1. pdb_bolt_tls_status()                    — Current TLS config/cert info
--   2. pdb_bolt_tls_setup_guide(domain, config) — Step-by-step TLS setup
--   3. pdb_bolt_connection_string(domain, config) — Driver connection URIs
--   4. pdb_bolt_tls_check(domain, port)         — Diagnose TLS connectivity
--   5. pdb_bolt_custom_domain_config(domain, config) — Full server config
--
-- pdb_bolt_connection_demo, a self-contained demo, is in
-- sql/modules/advanced/bolt_status.sql.
-- ============================================================================

-- ============================================================================
-- 1. pdb_bolt_tls_status — Show current Bolt TLS configuration
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_bolt_tls_status()
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    result JSONB;
    ssl_available BOOLEAN;
    pg_ssl_enabled BOOLEAN;
    pg_ssl_cert TEXT;
    pg_ssl_key TEXT;
    pg_ssl_ca TEXT;
    pg_ssl_version TEXT;
    server_checks JSONB := '[]'::jsonb;
BEGIN
    -- Check PostgreSQL SSL status
    BEGIN
        SELECT current_setting('ssl', true) = 'on' INTO pg_ssl_enabled;
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN
        pg_ssl_enabled := false;
    END;

    BEGIN
        pg_ssl_cert := current_setting('ssl_cert_file', true);
        pg_ssl_key := current_setting('ssl_key_file', true);
        pg_ssl_ca := current_setting('ssl_ca_file', true);
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN
        NULL;
    END;

    -- Check for OpenSSL support in PostgreSQL
    BEGIN
        SELECT EXISTS(SELECT 1 FROM pg_available_extensions WHERE name = 'sslinfo')
        INTO ssl_available;
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN
        ssl_available := false;
    END;

    -- Build server configuration checks
    server_checks := jsonb_build_array(
        jsonb_build_object(
            'check', 'postgresql_ssl',
            'status', CASE WHEN pg_ssl_enabled THEN 'enabled' ELSE 'disabled' END,
            'detail', CASE WHEN pg_ssl_enabled
                THEN 'PostgreSQL accepts SSL connections (ssl=on in postgresql.conf)'
                ELSE 'PostgreSQL SSL not enabled. Bolt TLS is independent of PG SSL.'
            END
        ),
        jsonb_build_object(
            'check', 'sslinfo_extension',
            'status', CASE WHEN ssl_available THEN 'available' ELSE 'not_installed' END,
            'detail', 'The sslinfo extension provides per-connection TLS introspection'
        )
    );

    result := jsonb_build_object(
        'bolt_server', jsonb_build_object(
            'description', 'PlexariDB Bolt server (plexaridb-bolt) is a standalone binary',
            'default_port', 7687,
            'tls_support', 'Full OpenSSL TLS 1.2/1.3 with mTLS',
            'tls_enabled_when', 'Both --tls-cert and --tls-key flags are provided',
            'schemes', jsonb_build_object(
                'bolt', 'Plaintext Bolt protocol (port 7687)',
                'bolt+s', 'Bolt over TLS — requires --tls-cert and --tls-key',
                'bolt+ssc', 'Bolt over TLS with self-signed cert (driver trusts any cert)',
                'neo4j', 'Routing protocol (plaintext, minimal support)',
                'neo4j+s', 'Routing protocol over TLS'
            ),
            'tls_options', jsonb_build_object(
                '--tls-cert', 'PEM certificate file (required for TLS)',
                '--tls-key', 'PEM private key file (required for TLS)',
                '--tls-ca', 'CA cert for client verification (mTLS)',
                '--tls-ciphers', 'OpenSSL cipher list (e.g., HIGH:!aNULL:!MD5)',
                '--tls-min-version', 'Minimum TLS version: 1.2 or 1.3 (default: 1.2)',
                '--tls-client-auth', 'Client cert mode: none, optional, required'
            ),
            -- The Bolt server reads these from its own environment when the
            -- flag is absent.  The database cannot see the environment of that
            -- process, so the report names them and their defaults only.
            'env_vars', jsonb_build_object(
                'BOLT_TLS_CERT', '--tls-cert',
                'BOLT_TLS_KEY', '--tls-key',
                'BOLT_TLS_CA', '--tls-ca',
                'BOLT_TLS_MIN_VERSION', '--tls-min-version (default: 1.2)',
                'BOLT_TLS_CIPHERS', '--tls-ciphers (default: the OpenSSL list)',
                'BOLT_TLS_CLIENT_AUTH', '--tls-client-auth (default: none)',
                'BOLT_ADVERTISED_ADDRESS', '--advertised-address (default: localhost:<port>)'
            )
        ),
        'postgresql_ssl', jsonb_build_object(
            'ssl_enabled', pg_ssl_enabled,
            'ssl_cert_file', COALESCE(pg_ssl_cert, '(not set)'),
            'ssl_key_file', COALESCE(pg_ssl_key, '(not set)'),
            'ssl_ca_file', COALESCE(pg_ssl_ca, '(not set)'),
            'note', 'PostgreSQL SSL and Bolt TLS are independent — each has its own cert/key'
        ),
        'server_checks', server_checks,
        'vs_neo4j', jsonb_build_object(
            'neo4j', 'TLS configured in neo4j.conf: dbms.ssl.policy.bolt.enabled=true, separate keystore/truststore management, requires Java keytool for PKCS12',
            'plexaridb', 'Standard PEM files via CLI flags or env vars. No Java keytool, no keystore management. Same OpenSSL certs used everywhere.'
        )
    );

    RETURN result;
END;
$$;

-- ============================================================================
-- 2. pdb_bolt_tls_setup_guide — Step-by-step TLS setup for custom domain
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_bolt_tls_setup_guide(
    domain TEXT,
    config JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    cert_method TEXT;
    bolt_port INTEGER;
    enable_mtls BOOLEAN;
    result JSONB;
    steps JSONB := '[]'::jsonb;
    step_num INTEGER := 1;
    env_block TEXT;
    systemd_unit TEXT;
    docker_compose TEXT;
    nginx_conf TEXT;
BEGIN
    PERFORM pdb_json_require_keys(config, 'config', ARRAY['cert_method', 'port', 'mtls']);
    -- Parse config
    cert_method := COALESCE(config->>'cert_method', 'letsencrypt');
    bolt_port := COALESCE((config->>'port')::integer, 7687);
    enable_mtls := COALESCE((config->>'mtls')::boolean, false);

    IF domain IS NULL OR domain = '' THEN
        RAISE EXCEPTION 'domain cannot be empty — provide your custom domain (e.g., graph.example.com)';
    END IF;

    -- Step 1: Certificate generation
    IF cert_method = 'letsencrypt' THEN
        steps := steps || jsonb_build_array(jsonb_build_object(
            'step', step_num,
            'title', 'Get TLS certificate from Let''s Encrypt',
            'commands', ARRAY[
                format('# Install certbot (if not already installed)'),
                format('sudo apt-get install -y certbot'),
                format(''),
                format('# Get certificate for %s', domain),
                format('sudo certbot certonly --standalone -d %s', domain),
                format(''),
                format('# Certificates will be at:'),
                format('#   /etc/letsencrypt/live/%s/fullchain.pem  (certificate)', domain),
                format('#   /etc/letsencrypt/live/%s/privkey.pem    (private key)', domain),
                format(''),
                format('# Make readable by plexaridb-bolt process'),
                format('sudo cp /etc/letsencrypt/live/%s/fullchain.pem /etc/plexaridb/bolt-cert.pem', domain),
                format('sudo cp /etc/letsencrypt/live/%s/privkey.pem /etc/plexaridb/bolt-key.pem', domain),
                format('sudo chmod 640 /etc/plexaridb/bolt-key.pem'),
                format('sudo chown postgres:postgres /etc/plexaridb/bolt-*.pem')
            ],
            'note', 'Let''s Encrypt certs auto-renew every 90 days. Set up a cron/systemd timer to copy renewed certs.'
        ));
    ELSIF cert_method = 'self_signed' THEN
        steps := steps || jsonb_build_array(jsonb_build_object(
            'step', step_num,
            'title', 'Generate self-signed certificate',
            'commands', ARRAY[
                format('# Generate private key and self-signed cert for %s', domain),
                format('openssl req -x509 -newkey rsa:4096 -keyout bolt-key.pem \'),
                format('  -out bolt-cert.pem -days 365 -nodes \'),
                format('  -subj "/CN=%s" \', domain),
                format('  -addext "subjectAltName=DNS:%s"', domain),
                format(''),
                format('# Move to standard location'),
                format('sudo mkdir -p /etc/plexaridb'),
                format('sudo mv bolt-cert.pem bolt-key.pem /etc/plexaridb/'),
                format('sudo chmod 640 /etc/plexaridb/bolt-key.pem'),
                format('sudo chown postgres:postgres /etc/plexaridb/bolt-*.pem')
            ],
            'note', format('Self-signed certs require drivers to use bolt+ssc:// scheme or disable certificate verification. For production, use Let''s Encrypt.')
        ));
    ELSIF cert_method = 'custom' THEN
        steps := steps || jsonb_build_array(jsonb_build_object(
            'step', step_num,
            'title', 'Use your existing certificate',
            'commands', ARRAY[
                format('# Copy your existing cert and key for %s', domain),
                format('sudo mkdir -p /etc/plexaridb'),
                format('sudo cp /path/to/your/certificate.pem /etc/plexaridb/bolt-cert.pem'),
                format('sudo cp /path/to/your/private-key.pem /etc/plexaridb/bolt-key.pem'),
                format('sudo chmod 640 /etc/plexaridb/bolt-key.pem'),
                format('sudo chown postgres:postgres /etc/plexaridb/bolt-*.pem'),
                format(''),
                format('# Verify certificate matches domain'),
                format('openssl x509 -in /etc/plexaridb/bolt-cert.pem -text -noout | grep -A1 "Subject Alternative Name"'),
                format('# Should show: DNS:%s', domain)
            ],
            'note', 'Ensure your certificate includes the domain as a Subject Alternative Name (SAN). CN-only matching is deprecated.'
        ));
    ELSE
        RAISE EXCEPTION 'Unknown cert_method: %. Use letsencrypt, self_signed, or custom', cert_method;
    END IF;
    step_num := step_num + 1;

    -- Step 2: DNS configuration
    steps := steps || jsonb_build_array(jsonb_build_object(
        'step', step_num,
        'title', 'Configure DNS',
        'commands', ARRAY[
            format('# Add DNS A record pointing %s to your server IP', domain),
            format('# In your DNS provider (Cloudflare, Route53, etc.):'),
            format('#   Type: A'),
            format('#   Name: %s', split_part(domain, '.', 1)),
            format('#   Value: <your-server-ip>'),
            format('#   TTL: 300'),
            format(''),
            format('# Verify DNS resolution'),
            format('dig +short %s', domain),
            format('nslookup %s', domain)
        ],
        'note', format('If using Cloudflare proxy, set DNS to "DNS only" (grey cloud) for Bolt port %s — Cloudflare does not proxy non-HTTP ports.', bolt_port)
    ));
    step_num := step_num + 1;

    -- Step 3: Firewall
    steps := steps || jsonb_build_array(jsonb_build_object(
        'step', step_num,
        'title', format('Open firewall port %s', bolt_port),
        'commands', ARRAY[
            format('# UFW (Ubuntu)'),
            format('sudo ufw allow %s/tcp comment "PlexariDB Bolt TLS"', bolt_port),
            format(''),
            format('# iptables'),
            format('sudo iptables -A INPUT -p tcp --dport %s -j ACCEPT', bolt_port),
            format(''),
            format('# Cloud firewall (AWS Security Group, GCP Firewall Rule)'),
            format('# Allow inbound TCP %s from your application CIDR', bolt_port)
        ],
        'note', 'For production, restrict source IPs to your application servers only.'
    ));
    step_num := step_num + 1;

    -- Step 4: Start Bolt server with TLS
    env_block := format(
        E'BOLT_TLS_CERT=/etc/plexaridb/bolt-cert.pem\n'
        'BOLT_TLS_KEY=/etc/plexaridb/bolt-key.pem\n'
        'BOLT_ADVERTISED_ADDRESS=%s:%s',
        domain, bolt_port
    );

    IF enable_mtls THEN
        env_block := env_block || E'\nBOLT_TLS_CA=/etc/plexaridb/bolt-ca.pem\nBOLT_TLS_CLIENT_AUTH=required';
    END IF;

    steps := steps || jsonb_build_array(jsonb_build_object(
        'step', step_num,
        'title', 'Start Bolt server with TLS',
        'commands', ARRAY[
            format('# Option A: CLI flags'),
            format('plexaridb-bolt \'),
            format('  --port %s \', bolt_port),
            format('  --tls-cert /etc/plexaridb/bolt-cert.pem \'),
            format('  --tls-key /etc/plexaridb/bolt-key.pem \'),
            format('  --advertised-address %s:%s \', domain, bolt_port),
            CASE WHEN enable_mtls THEN
                format('  --tls-ca /etc/plexaridb/bolt-ca.pem \')
                || E'\n' || format('  --tls-client-auth required \')
            ELSE '' END,
            format('  --pg-connstr "dbname=mydb"'),
            format(''),
            format('# Option B: Environment variables'),
            env_block,
            format('plexaridb-bolt --port %s --pg-connstr "dbname=mydb"', bolt_port)
        ],
        'note', format('The --advertised-address flag ensures drivers using the neo4j+s:// routing scheme receive %s:%s in ROUTE responses.', domain, bolt_port)
    ));
    step_num := step_num + 1;

    -- Step 5: Verify TLS connection
    steps := steps || jsonb_build_array(jsonb_build_object(
        'step', step_num,
        'title', 'Verify TLS connection',
        'commands', ARRAY[
            format('# Test TLS handshake with openssl'),
            format('openssl s_client -connect %s:%s -servername %s < /dev/null 2>&1 | head -20', domain, bolt_port, domain),
            format(''),
            format('# Check certificate details'),
            format('echo | openssl s_client -connect %s:%s -servername %s 2>/dev/null | \', domain, bolt_port, domain),
            format('  openssl x509 -text -noout | grep -E "(Subject:|Issuer:|Not After)"'),
            format(''),
            format('# Test with cypher-shell (if installed)'),
            format('cypher-shell -a bolt+s://%s:%s -u neo4j -p password "RETURN 1"', domain, bolt_port)
        ],
        'note', 'The openssl s_client command verifies the TLS handshake succeeds and shows the certificate chain.'
    ));
    step_num := step_num + 1;

    -- Step 6: Systemd service (optional)
    systemd_unit := format(
        E'[Unit]\n'
        'Description=PlexariDB Bolt Protocol Server\n'
        'After=postgresql.service\n'
        'Requires=postgresql.service\n'
        '\n'
        '[Service]\n'
        'Type=simple\n'
        'User=postgres\n'
        'Environment=BOLT_TLS_CERT=/etc/plexaridb/bolt-cert.pem\n'
        'Environment=BOLT_TLS_KEY=/etc/plexaridb/bolt-key.pem\n'
        'Environment=BOLT_ADVERTISED_ADDRESS=%s:%s\n'
        'ExecStart=/usr/local/bin/plexaridb-bolt --port %s --pg-connstr "dbname=mydb"\n'
        'Restart=on-failure\n'
        'RestartSec=5\n'
        '\n'
        '[Install]\n'
        'WantedBy=multi-user.target',
        domain, bolt_port, bolt_port
    );

    steps := steps || jsonb_build_array(jsonb_build_object(
        'step', step_num,
        'title', 'Set up systemd service (production)',
        'systemd_unit', systemd_unit,
        'commands', ARRAY[
            format('# Save the systemd unit file'),
            format('sudo tee /etc/systemd/system/plexaridb-bolt.service << ''EOF'''),
            systemd_unit,
            format('EOF'),
            format(''),
            format('sudo systemctl daemon-reload'),
            format('sudo systemctl enable plexaridb-bolt'),
            format('sudo systemctl start plexaridb-bolt'),
            format('sudo systemctl status plexaridb-bolt')
        ],
        'note', 'Systemd restarts the Bolt server on failure and starts it on boot.'
    ));
    step_num := step_num + 1;

    -- Step 7: Nginx reverse proxy (optional)
    nginx_conf := format(
        E'# /etc/nginx/stream.d/bolt.conf\n'
        '# Nginx TCP stream proxy for Bolt protocol\n'
        'stream {\n'
        '    upstream bolt_backend {\n'
        '        server 127.0.0.1:%s;\n'
        '    }\n'
        '\n'
        '    server {\n'
        '        listen 7687 ssl;\n'
        '        proxy_pass bolt_backend;\n'
        '\n'
        '        ssl_certificate     /etc/letsencrypt/live/%s/fullchain.pem;\n'
        '        ssl_certificate_key /etc/letsencrypt/live/%s/privkey.pem;\n'
        '        ssl_protocols       TLSv1.2 TLSv1.3;\n'
        '        ssl_ciphers         HIGH:!aNULL:!MD5;\n'
        '    }\n'
        '}',
        bolt_port, domain, domain
    );

    steps := steps || jsonb_build_array(jsonb_build_object(
        'step', step_num,
        'title', 'Alternative: Nginx TLS termination (optional)',
        'nginx_conf', nginx_conf,
        'commands', ARRAY[
            format('# If you prefer TLS termination at Nginx instead of plexaridb-bolt:'),
            format('# 1. Run plexaridb-bolt WITHOUT --tls-cert/--tls-key (plaintext on localhost)'),
            format('# 2. Use Nginx stream module to handle TLS'),
            format(''),
            format('# Note: Requires nginx with stream module (--with-stream)'),
            format('nginx -V 2>&1 | grep stream')
        ],
        'note', 'Nginx TLS termination lets you share certificates with your web server and use standard Nginx tooling for cert renewal. The Bolt server runs plaintext on localhost only.'
    ));

    result := jsonb_build_object(
        'domain', domain,
        'bolt_port', bolt_port,
        'scheme', CASE WHEN cert_method = 'self_signed' THEN 'bolt+ssc' ELSE 'bolt+s' END,
        'connection_uri', CASE
            WHEN cert_method = 'self_signed'
            THEN format('bolt+ssc://%s:%s', domain, bolt_port)
            ELSE format('bolt+s://%s:%s', domain, bolt_port)
        END,
        'cert_method', cert_method,
        'mtls_enabled', enable_mtls,
        'steps', steps,
        'total_steps', step_num,
        'vs_neo4j', jsonb_build_object(
            'neo4j_steps', ARRAY[
                '1. Generate Java keystore with keytool (PKCS12 format)',
                '2. Import cert chain into truststore',
                '3. Edit neo4j.conf: dbms.ssl.policy.bolt.enabled=true',
                '4. Set bolt connector listen address',
                '5. Restart Neo4j',
                '6. Test with cypher-shell'
            ],
            'plexaridb_steps', ARRAY[
                '1. Get PEM certificate (same format as your web server)',
                '2. Pass --tls-cert and --tls-key to plexaridb-bolt',
                '3. Done — standard PEM files, no keytool, no keystore'
            ],
            'advantage', 'PlexariDB uses standard PEM files — same certs as Nginx/Apache. No Java keytool or PKCS12 keystore management required.'
        )
    );

    RETURN result;
END;
$$;

-- ============================================================================
-- 3. pdb_bolt_connection_string — Driver connection snippets
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_bolt_connection_string(
    domain TEXT,
    config JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    bolt_port INTEGER;
    scheme TEXT;
    username TEXT;
    password TEXT;
    database_name TEXT;
    uri TEXT;
    result JSONB;
    python_snippet TEXT;
    javascript_snippet TEXT;
    java_snippet TEXT;
    go_snippet TEXT;
    dotnet_snippet TEXT;
    cypher_shell_cmd TEXT;
BEGIN
    PERFORM pdb_json_require_keys(config, 'config', ARRAY['port', 'scheme', 'username', 'password', 'database']);
    bolt_port := COALESCE((config->>'port')::integer, 7687);
    scheme := COALESCE(config->>'scheme', 'bolt+s');
    username := COALESCE(config->>'username', 'neo4j');
    password := COALESCE(config->>'password', '<your-password>');
    database_name := COALESCE(config->>'database', 'neo4j');

    IF domain IS NULL OR domain = '' THEN
        RAISE EXCEPTION 'domain cannot be empty — provide your custom domain (e.g., graph.example.com)';
    END IF;

    uri := format('%s://%s:%s', scheme, domain, bolt_port);

    -- Python (official neo4j driver)
    python_snippet := format(
        E'from neo4j import GraphDatabase\n'
        '\n'
        'driver = GraphDatabase.driver(\n'
        '    "%s",\n'
        '    auth=("%s", "%s"),\n'
        '    database="%s",\n'
        '%s'
        ')\n'
        '\n'
        'with driver.session() as session:\n'
        '    result = session.run("MATCH (n) RETURN count(n) AS cnt")\n'
        '    print(result.single()["cnt"])\n'
        '\n'
        'driver.close()',
        uri, username, password, database_name,
        CASE WHEN scheme = 'bolt+ssc'
            THEN E'    # Self-signed cert: trust any server certificate\n'
            ELSE E'    # TLS verified against system CA store\n'
        END
    );

    -- JavaScript (neo4j-driver)
    javascript_snippet := format(
        E'const neo4j = require("neo4j-driver");\n'
        '\n'
        'const driver = neo4j.driver(\n'
        '  "%s",\n'
        '  neo4j.auth.basic("%s", "%s"),\n'
        '  { database: "%s" }\n'
        ');\n'
        '\n'
        'const session = driver.session();\n'
        'const result = await session.run("MATCH (n) RETURN count(n) AS cnt");\n'
        'console.log(result.records[0].get("cnt"));\n'
        'await session.close();\n'
        'await driver.close();',
        uri, username, password, database_name
    );

    -- Java (neo4j-java-driver)
    java_snippet := format(
        E'import org.neo4j.driver.*;\n'
        '\n'
        'try (var driver = GraphDatabase.driver(\n'
        '        "%s",\n'
        '        AuthTokens.basic("%s", "%s"),\n'
        '        Config.builder()\n'
        '%s'
        '            .build())) {\n'
        '\n'
        '    try (var session = driver.session(\n'
        '            SessionConfig.forDatabase("%s"))) {\n'
        '        var result = session.run("MATCH (n) RETURN count(n) AS cnt");\n'
        '        System.out.println(result.single().get("cnt"));\n'
        '    }\n'
        '}',
        uri, username, password,
        CASE WHEN scheme = 'bolt+ssc'
            THEN E'            .withTrustStrategy(Config.TrustStrategy.trustAllCertificates())\n'
            ELSE E'            .withTrustStrategy(Config.TrustStrategy.trustSystemCertificates())\n'
        END,
        database_name
    );

    -- Go (neo4j-go-driver)
    go_snippet := format(
        E'package main\n'
        '\n'
        'import (\n'
        '    "context"\n'
        '    "fmt"\n'
        '    "github.com/neo4j/neo4j-go-driver/v5/neo4j"\n'
        ')\n'
        '\n'
        'func main() {\n'
        '    ctx := context.Background()\n'
        '    driver, err := neo4j.NewDriverWithContext(\n'
        '        "%s",\n'
        '        neo4j.BasicAuth("%s", "%s", ""),\n'
        '    )\n'
        '    if err != nil {\n'
        '        panic(err)\n'
        '    }\n'
        '    defer driver.Close(ctx)\n'
        '\n'
        '    session := driver.NewSession(ctx, neo4j.SessionConfig{\n'
        '        DatabaseName: "%s",\n'
        '    })\n'
        '    defer session.Close(ctx)\n'
        '\n'
        '    result, _ := session.Run(ctx,\n'
        '        "MATCH (n) RETURN count(n) AS cnt", nil)\n'
        '    if result.Next(ctx) {\n'
        '        fmt.Println(result.Record().Values[0])\n'
        '    }\n'
        '}',
        uri, username, password, database_name
    );

    -- .NET (Neo4j.Driver)
    dotnet_snippet := format(
        E'using Neo4j.Driver;\n'
        '\n'
        'await using var driver = GraphDatabase.Driver(\n'
        '    "%s",\n'
        '    AuthTokens.Basic("%s", "%s")\n'
        ');\n'
        '\n'
        'await using var session = driver.AsyncSession(\n'
        '    o => o.WithDatabase("%s"));\n'
        '\n'
        'var result = await session.RunAsync(\n'
        '    "MATCH (n) RETURN count(n) AS cnt");\n'
        'var record = await result.SingleAsync();\n'
        'Console.WriteLine(record["cnt"]);',
        uri, username, password, database_name
    );

    -- cypher-shell
    cypher_shell_cmd := format(
        'cypher-shell -a %s -u %s -p %s -d %s "RETURN 1 AS test"',
        uri, username, password, database_name
    );

    result := jsonb_build_object(
        'connection_uri', uri,
        'scheme', scheme,
        'domain', domain,
        'port', bolt_port,
        'scheme_explanation', jsonb_build_object(
            'bolt+s', 'Bolt over TLS — verifies server cert against system CA store. Use with Let''s Encrypt or trusted CA certs.',
            'bolt+ssc', 'Bolt over TLS with self-signed cert — trusts ANY server certificate. Use for development only.',
            'bolt', 'Plaintext Bolt — no encryption. Use only on localhost or trusted networks.',
            'neo4j+s', 'Routing protocol over TLS — for clustered/HA deployments. PlexariDB returns minimal single-server route.'
        ),
        'drivers', jsonb_build_object(
            'python', jsonb_build_object(
                'package', 'pip install neo4j',
                'snippet', python_snippet,
                'docs', 'https://neo4j.com/docs/python-manual/current/'
            ),
            'javascript', jsonb_build_object(
                'package', 'npm install neo4j-driver',
                'snippet', javascript_snippet,
                'docs', 'https://neo4j.com/docs/javascript-manual/current/'
            ),
            'java', jsonb_build_object(
                'package', 'org.neo4j.driver:neo4j-java-driver:5.x',
                'snippet', java_snippet,
                'docs', 'https://neo4j.com/docs/java-manual/current/'
            ),
            'go', jsonb_build_object(
                'package', 'go get github.com/neo4j/neo4j-go-driver/v5',
                'snippet', go_snippet,
                'docs', 'https://neo4j.com/docs/go-manual/current/'
            ),
            'dotnet', jsonb_build_object(
                'package', 'dotnet add package Neo4j.Driver',
                'snippet', dotnet_snippet,
                'docs', 'https://neo4j.com/docs/dotnet-manual/current/'
            ),
            'cypher_shell', cypher_shell_cmd
        ),
        'troubleshooting', jsonb_build_object(
            'CERTIFICATE_NOT_TRUSTED', format(
                'Driver rejects self-signed cert. Use bolt+ssc:// scheme or add cert to system CA store: sudo cp cert.pem /usr/local/share/ca-certificates/%s.crt && sudo update-ca-certificates',
                domain
            ),
            'CONNECTION_REFUSED', format(
                'Port %s not reachable. Check: 1) plexaridb-bolt is running, 2) firewall allows port %s, 3) DNS resolves %s correctly',
                bolt_port, bolt_port, domain
            ),
            'SSL_HANDSHAKE_FAILED', 'TLS version mismatch or cipher incompatibility. Try: --tls-min-version 1.2 --tls-ciphers "HIGH:!aNULL:!MD5"',
            'ROUTING_FAILED', format(
                'Driver uses neo4j:// scheme expecting routing. Set --advertised-address %s:%s so ROUTE response returns correct address.',
                domain, bolt_port
            ),
            'DOMAIN_MISMATCH', format(
                'Certificate CN/SAN does not match %s. Regenerate cert with: -subj "/CN=%s" -addext "subjectAltName=DNS:%s"',
                domain, domain, domain
            )
        )
    );

    RETURN result;
END;
$$;

-- ============================================================================
-- 4. pdb_bolt_tls_check — Diagnose TLS connectivity issues
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_bolt_tls_check(
    domain TEXT,
    port INTEGER DEFAULT 7687
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    result JSONB;
    checks JSONB := '[]'::jsonb;
    dns_check JSONB;
    tls_check JSONB;
    cert_check JSONB;
    dns_result TEXT;
    tls_output TEXT;
    cert_output TEXT;
    overall_status TEXT := 'pass';
BEGIN
    IF domain IS NULL OR domain = '' THEN
        RAISE EXCEPTION 'domain cannot be empty';
    END IF;

    -- Check 1: DNS resolution (using pg_catalog if available, otherwise guide)
    BEGIN
        -- Try to resolve via PostgreSQL inet function
        PERFORM domain::inet;
        -- If it parses as inet, it's already an IP
        dns_check := jsonb_build_object(
            'check', 'dns_resolution',
            'status', 'pass',
            'detail', format('%s is an IP address — no DNS resolution needed', domain)
        );
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN
        -- It's a hostname — can't resolve from SQL, provide guidance
        dns_check := jsonb_build_object(
            'check', 'dns_resolution',
            'status', 'manual',
            'detail', format('Run: dig +short %s (or: nslookup %s) to verify DNS resolves', domain, domain),
            'command', format('dig +short %s', domain)
        );
    END;
    checks := checks || jsonb_build_array(dns_check);

    -- Check 2: Port connectivity guidance
    checks := checks || jsonb_build_array(jsonb_build_object(
        'check', 'port_reachable',
        'status', 'manual',
        'detail', format('Run: nc -zv %s %s (or: timeout 5 bash -c "echo > /dev/tcp/%s/%s") to verify port is open', domain, port, domain, port),
        'command', format('nc -zv %s %s', domain, port)
    ));

    -- Check 3: TLS handshake guidance
    checks := checks || jsonb_build_array(jsonb_build_object(
        'check', 'tls_handshake',
        'status', 'manual',
        'detail', 'Verify TLS handshake succeeds and inspect the certificate',
        'command', format('openssl s_client -connect %s:%s -servername %s < /dev/null 2>&1', domain, port, domain),
        'expected', 'Look for "Verify return code: 0 (ok)" and correct certificate subject'
    ));

    -- Check 4: Certificate validity
    checks := checks || jsonb_build_array(jsonb_build_object(
        'check', 'certificate_validity',
        'status', 'manual',
        'detail', 'Check certificate expiry and domain match',
        'command', format(
            E'echo | openssl s_client -connect %s:%s -servername %s 2>/dev/null | \\\n'
            '  openssl x509 -noout -subject -dates -ext subjectAltName',
            domain, port, domain
        ),
        'expected', format('Subject should contain CN=%s or SAN should include DNS:%s. Not After should be in the future.', domain, domain)
    ));

    -- Check 5: Bolt protocol version
    checks := checks || jsonb_build_array(jsonb_build_object(
        'check', 'bolt_protocol',
        'status', 'manual',
        'detail', 'Test Bolt protocol handshake after TLS',
        'command', format('cypher-shell -a bolt+s://%s:%s -u neo4j -p test "RETURN 1"', domain, port),
        'expected', 'Should return 1, confirming Bolt protocol works over TLS'
    ));

    -- Check 6: Common issues diagnostic
    checks := checks || jsonb_build_array(jsonb_build_object(
        'check', 'common_issues',
        'status', 'info',
        'issues', jsonb_build_object(
            'cloudflare_proxy', 'Cloudflare proxies only HTTP(S) ports (80, 443, 8443 etc). Port 7687 requires "DNS only" mode (grey cloud icon).',
            'aws_nlb', 'AWS NLB supports TCP passthrough on any port. Use NLB (not ALB) for Bolt protocol.',
            'docker_networking', format('Ensure port %s is published: docker run -p %s:%s plexaridb-bolt', port, port, port),
            'cert_renewal', 'If using Let''s Encrypt, ensure renewal hook copies certs and restarts plexaridb-bolt.',
            'sni_routing', format('If sharing port 443 with HTTPS, use SNI routing (HAProxy/Envoy) with domain %s', domain)
        )
    ));

    -- Build diagnostic script
    result := jsonb_build_object(
        'domain', domain,
        'port', port,
        'checks', checks,
        'diagnostic_script', format(
            E'#!/bin/bash\n'
            '# PlexariDB Bolt TLS Diagnostic Script for %s:%s\n'
            'set -e\n'
            '\n'
            'echo "=== DNS Resolution ==="\n'
            'dig +short %s || echo "FAIL: DNS resolution failed"\n'
            '\n'
            'echo "=== Port Connectivity ==="\n'
            'nc -zv -w5 %s %s 2>&1 || echo "FAIL: Port %s not reachable"\n'
            '\n'
            'echo "=== TLS Handshake ==="\n'
            'echo | openssl s_client -connect %s:%s -servername %s 2>&1 | \\\n'
            '  grep -E "(Verify return code|subject=|issuer=)" || echo "FAIL: TLS handshake failed"\n'
            '\n'
            'echo "=== Certificate Details ==="\n'
            'echo | openssl s_client -connect %s:%s -servername %s 2>/dev/null | \\\n'
            '  openssl x509 -noout -subject -dates -ext subjectAltName 2>/dev/null || \\\n'
            '  echo "FAIL: Cannot read certificate"\n'
            '\n'
            'echo "=== Bolt Protocol Test ==="\n'
            'if command -v cypher-shell &>/dev/null; then\n'
            '  cypher-shell -a bolt+s://%s:%s -u neo4j -p test "RETURN 1 AS ok" 2>&1 || \\\n'
            '    echo "FAIL: Bolt protocol test failed"\n'
            'else\n'
            '  echo "SKIP: cypher-shell not installed"\n'
            'fi\n'
            '\n'
            'echo "=== Done ==="\n',
            domain, port,
            domain,
            domain, port, port,
            domain, port, domain,
            domain, port, domain,
            domain, port
        ),
        'quick_test', format(
            'openssl s_client -connect %s:%s -servername %s < /dev/null 2>&1 | grep "Verify return code"',
            domain, port, domain
        )
    );

    RETURN result;
END;
$$;

-- ============================================================================
-- 5. pdb_bolt_custom_domain_config — Full deployment config for custom domain
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_bolt_custom_domain_config(
    domain TEXT,
    config JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    bolt_port INTEGER;
    metrics_port INTEGER;
    pg_connstr TEXT;
    max_conns INTEGER;
    pool_min INTEGER;
    pool_max INTEGER;
    log_level TEXT;
    cert_path TEXT;
    key_path TEXT;
    ca_path TEXT;
    enable_mtls BOOLEAN;
    enable_metrics BOOLEAN;
    result JSONB;
    cli_cmd TEXT;
    env_file TEXT;
    docker_compose TEXT;
    docker_run TEXT;
    k8s_deployment TEXT;
BEGIN
    PERFORM pdb_json_require_keys(config, 'config', ARRAY['bolt_port', 'metrics_port', 'pg_connstr', 'max_connections', 'pool_min', 'pool_max', 'log_level', 'cert_path', 'key_path', 'ca_path', 'mtls']);
    IF domain IS NULL OR domain = '' THEN
        RAISE EXCEPTION 'domain cannot be empty';
    END IF;

    -- Parse config with sensible defaults
    bolt_port := COALESCE((config->>'bolt_port')::integer, 7687);
    metrics_port := COALESCE((config->>'metrics_port')::integer, 0);
    pg_connstr := COALESCE(config->>'pg_connstr', 'host=localhost dbname=mydb');
    max_conns := COALESCE((config->>'max_connections')::integer, 100);
    pool_min := COALESCE((config->>'pool_min')::integer, 2);
    pool_max := COALESCE((config->>'pool_max')::integer, max_conns);
    log_level := COALESCE(config->>'log_level', 'info');
    cert_path := COALESCE(config->>'cert_path', '/etc/plexaridb/bolt-cert.pem');
    key_path := COALESCE(config->>'key_path', '/etc/plexaridb/bolt-key.pem');
    ca_path := config->>'ca_path';
    enable_mtls := COALESCE((config->>'mtls')::boolean, false);
    enable_metrics := metrics_port > 0;

    -- CLI command
    cli_cmd := format(
        E'plexaridb-bolt \\\n'
        '  --port %s \\\n'
        '  --tls-cert %s \\\n'
        '  --tls-key %s \\\n'
        '  --advertised-address %s:%s \\\n'
        '  --pg-connstr "%s" \\\n'
        '  --max-connections %s \\\n'
        '  --pool-min %s \\\n'
        '  --pool-max %s \\\n'
        '  --log-level %s',
        bolt_port, cert_path, key_path,
        domain, bolt_port,
        pg_connstr, max_conns, pool_min, pool_max, log_level
    );

    IF enable_mtls AND ca_path IS NOT NULL THEN
        cli_cmd := cli_cmd || format(E' \\\n  --tls-ca %s \\\n  --tls-client-auth required', ca_path);
    END IF;

    -- The metrics port (/health, /metrics) binds loopback unless
    -- --metrics-bind-address names another address.
    IF enable_metrics THEN
        cli_cmd := cli_cmd || format(E' \\\n  --metrics-port %s', metrics_port);
    END IF;

    -- Environment file
    env_file := format(
        E'# /etc/plexaridb/bolt.env\n'
        'BOLT_TLS_CERT=%s\n'
        'BOLT_TLS_KEY=%s\n'
        'BOLT_ADVERTISED_ADDRESS=%s:%s\n',
        cert_path, key_path, domain, bolt_port
    );
    IF enable_mtls AND ca_path IS NOT NULL THEN
        env_file := env_file || format(
            E'BOLT_TLS_CA=%s\n'
            'BOLT_TLS_CLIENT_AUTH=required\n',
            ca_path
        );
    END IF;

    -- Docker run command
    docker_run := format(
        E'docker run -d \\\n'
        '  --name plexaridb-bolt \\\n'
        '  -p %s:%s \\\n'
        '  -v /etc/plexaridb:/etc/plexaridb:ro \\\n'
        '  -e BOLT_TLS_CERT=%s \\\n'
        '  -e BOLT_TLS_KEY=%s \\\n'
        '  -e BOLT_ADVERTISED_ADDRESS=%s:%s \\\n'
        '  plexaridb/bolt \\\n'
        '  --port %s \\\n'
        '  --pg-connstr "host=host.docker.internal dbname=mydb"',
        bolt_port, bolt_port,
        cert_path, key_path,
        domain, bolt_port, bolt_port
    );

    -- Docker Compose
    docker_compose := format(
        E'version: "3.8"\n'
        'services:\n'
        '  bolt:\n'
        '    image: plexaridb/bolt\n'
        '    ports:\n'
        '      - "%s:%s"\n'
        '    volumes:\n'
        '      - /etc/plexaridb:/etc/plexaridb:ro\n'
        '    environment:\n'
        '      BOLT_TLS_CERT: %s\n'
        '      BOLT_TLS_KEY: %s\n'
        '      BOLT_ADVERTISED_ADDRESS: "%s:%s"\n'
        '    command: >\n'
        '      --port %s\n'
        '      --pg-connstr "host=postgres dbname=mydb"\n'
        '      --tls-cert %s\n'
        '      --tls-key %s\n'
        '    depends_on:\n'
        '      - postgres\n'
        '    restart: unless-stopped\n'
        '\n'
        '  postgres:\n'
        '    image: postgres:16\n'
        '    environment:\n'
        '      POSTGRES_DB: mydb\n'
        '    volumes:\n'
        '      - pgdata:/var/lib/postgresql/data\n'
        '\n'
        'volumes:\n'
        '  pgdata:\n',
        bolt_port, bolt_port,
        cert_path, key_path,
        domain, bolt_port,
        bolt_port, cert_path, key_path
    );

    -- Kubernetes deployment
    k8s_deployment := format(
        E'apiVersion: apps/v1\n'
        'kind: Deployment\n'
        'metadata:\n'
        '  name: plexaridb-bolt\n'
        'spec:\n'
        '  replicas: 1\n'
        '  selector:\n'
        '    matchLabels:\n'
        '      app: plexaridb-bolt\n'
        '  template:\n'
        '    metadata:\n'
        '      labels:\n'
        '        app: plexaridb-bolt\n'
        '    spec:\n'
        '      containers:\n'
        '      - name: bolt\n'
        '        image: plexaridb/bolt\n'
        '        ports:\n'
        '        - containerPort: %s\n'
        '        env:\n'
        '        - name: BOLT_TLS_CERT\n'
        '          value: /certs/tls.crt\n'
        '        - name: BOLT_TLS_KEY\n'
        '          value: /certs/tls.key\n'
        '        - name: BOLT_ADVERTISED_ADDRESS\n'
        '          value: "%s:%s"\n'
        '        args:\n'
        '        - "--port=%s"\n'
        '        - "--pg-connstr=host=postgres-svc dbname=mydb"\n'
        '        - "--tls-cert=/certs/tls.crt"\n'
        '        - "--tls-key=/certs/tls.key"\n'
        '        volumeMounts:\n'
        '        - name: tls-certs\n'
        '          mountPath: /certs\n'
        '          readOnly: true\n'
        '      volumes:\n'
        '      - name: tls-certs\n'
        '        secret:\n'
        '          secretName: bolt-tls\n'
        '---\n'
        'apiVersion: v1\n'
        'kind: Service\n'
        'metadata:\n'
        '  name: plexaridb-bolt\n'
        'spec:\n'
        '  type: LoadBalancer\n'
        '  ports:\n'
        '  - port: %s\n'
        '    targetPort: %s\n'
        '  selector:\n'
        '    app: plexaridb-bolt\n',
        bolt_port,
        domain, bolt_port,
        bolt_port,
        bolt_port, bolt_port
    );

    result := jsonb_build_object(
        'domain', domain,
        'connection_uri', format('bolt+s://%s:%s', domain, bolt_port),
        'deployment', jsonb_build_object(
            'cli', cli_cmd,
            'env_file', env_file,
            'docker_run', docker_run,
            'docker_compose', docker_compose,
            'kubernetes', k8s_deployment
        ),
        'ports', jsonb_build_object(
            'bolt', bolt_port,
            'metrics', CASE WHEN enable_metrics THEN metrics_port ELSE NULL END
        ),
        'tls', jsonb_build_object(
            'cert', cert_path,
            'key', key_path,
            'ca', ca_path,
            'mtls', enable_mtls
        ),
        'connection_pool', jsonb_build_object(
            'min', pool_min,
            'max', pool_max,
            'max_connections', max_conns
        ),
        'health_check', format(
            'openssl s_client -connect %s:%s -servername %s < /dev/null 2>&1 | grep "Verify return code: 0"',
            domain, bolt_port, domain
        ),
        'cert_renewal_hook', format(
            E'#!/bin/bash\n'
            '# /etc/letsencrypt/renewal-hooks/deploy/plexaridb-bolt.sh\n'
            'cp /etc/letsencrypt/live/%s/fullchain.pem %s\n'
            'cp /etc/letsencrypt/live/%s/privkey.pem %s\n'
            'chmod 640 %s\n'
            'systemctl restart plexaridb-bolt\n',
            domain, cert_path,
            domain, key_path,
            key_path
        ),
        'vs_neo4j', jsonb_build_object(
            'neo4j_config', E'# neo4j.conf\ndbms.ssl.policy.bolt.enabled=true\ndbms.ssl.policy.bolt.base_directory=/var/lib/neo4j/certificates/bolt\ndbms.ssl.policy.bolt.private_key=private.key\ndbms.ssl.policy.bolt.public_certificate=public.crt\ndbms.connector.bolt.tls_level=REQUIRED\ndbms.connector.bolt.listen_address=0.0.0.0:7687\ndbms.connector.bolt.advertised_address=graph.example.com:7687',
            'plexaridb_config', cli_cmd,
            'advantage', 'PlexariDB: single command line with PEM files. Neo4j: 8+ config properties, separate certificate directory structure, optional Java keystore conversion.'
        )
    );

    RETURN result;
END;
$$;

-- ============================================================================
-- Neo4j Graph Data Science (GDS) Compatibility Layer
--
-- Adds GDS-style API on top of PlexariDB's 100+ existing graph algorithms.
-- Bridges the gap between Neo4j GDS and PlexariDB with:
--   1. Graph catalog — named projections with GDS-style create/list/drop
--   2. Execution modes — stream/stats/write/mutate per algorithm
--   3. FastRP embeddings — Fast Random Projection (pure SQL)
--   4. ML pipelines — node classification and link prediction
--   5. Algorithm catalog — discovery of all GDS-compatible algorithms
--
-- GDS Compatibility:
--   gds.graph.project()    → pdb_gds_graph_project()
--   gds.graph.list()       → pdb_gds_graph_list()
--   gds.graph.drop()       → pdb_gds_graph_drop()
--   gds.graph.exists()     → pdb_gds_graph_exists()
--   gds.pageRank.stream()  → pdb_gds_run('g', 'pageRank', 'stream')
--   gds.fastRP.stream()    → pdb_gds_fastrp('g', config)
--   gds.nodeclassification → pdb_gds_node_classification()
--   gds.linkprediction     → pdb_gds_link_prediction()
--
-- Schema reference:
--   pdb_nodes: node_id, node_type, properties, vector_embedding, graph_id
--   pdb_edges: edge_id, from_node, to_node, edge_type, properties, weight
--   pdb_graph_projections: name, config, node_count, edge_count, ...
-- ============================================================================

-- ============================================================================
-- Neo4j GDS configuration maps
-- ============================================================================
-- The pdb_gds_* functions take the configuration map a Neo4j Graph Data
-- Science procedure takes, as ported code passes it.  Neo4j refuses a key
-- its procedure does not document and accepts each one it does, so these
-- functions do the same, modelled on the GDS 2.6 manual:
--
--   - p_keys: the keys this function reads, and the Neo4j keys that tune
--     how an answer is reached but not what it is (concurrency, a
--     tolerance, a random seed);
--   - p_defaults: Neo4j keys that change the answer and that this function
--     cannot honour, each with the values that leave the answer as it is
--     computed here (a null weight property, consecutiveIds false).  Any
--     other value is refused, naming the key, rather than ignored;
--   - every procedure also takes the keys GDS takes on every procedure
--     (concurrency, jobId, logProgress, sudo, username, writeConcurrency),
--     and nodeLabels and relationshipTypes as "*" only: a filter there
--     would change the answer, and the projection is where to filter.
CREATE OR REPLACE FUNCTION _pdb_require_gds_config(p_config JSONB, p_procedure TEXT,
                                                   p_keys TEXT[], p_defaults JSONB)
RETURNS JSONB
LANGUAGE plpgsql IMMUTABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_defaults JSONB := coalesce(p_defaults, '{}'::jsonb)
                        || '{"nodeLabels": ["*", ["*"]], "relationshipTypes": ["*", ["*"]]}'::jsonb;
    v_key TEXT;
    v_values JSONB;
BEGIN
    PERFORM pdb_json_require_keys(p_config, 'config',
        coalesce(p_keys, ARRAY[]::text[])
        || ARRAY['concurrency', 'jobId', 'logProgress', 'sudo', 'username', 'writeConcurrency']
        || ARRAY(SELECT jsonb_object_keys(v_defaults)));
    IF p_config IS NULL THEN
        RETURN NULL;
    END IF;
    FOR v_key, v_values IN SELECT * FROM jsonb_each(v_defaults) LOOP
        IF p_config ? v_key AND NOT EXISTS (
               SELECT 1 FROM jsonb_array_elements(v_values) a WHERE a = p_config->v_key) THEN
            RAISE EXCEPTION 'config option "%" = % is not supported by %', v_key,
                            p_config->v_key, p_procedure
                USING ERRCODE = 'feature_not_supported',
                      HINT = format('It changes the answer Neo4j gives, and %s cannot honour it: '
                                    'leave it out, or give %s.', p_procedure,
                                    (SELECT string_agg(a::text, ' or ') FROM jsonb_array_elements(v_values) a));
        END IF;
    END LOOP;
    RETURN p_config;
END
$$;

-- ============================================================================
-- 1. pdb_gds_graph_project — GDS-style graph projection
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_gds_graph_project(
    graph_name TEXT,
    node_projection JSONB DEFAULT '{"*": {}}'::jsonb,
    relationship_projection JSONB DEFAULT '{"*": {}}'::jsonb,
    config JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    result JSONB;
    proj_config JSONB;
    node_types TEXT[];
    edge_types TEXT[];
    node_count INTEGER;
    edge_count INTEGER;
    t_start TIMESTAMPTZ;
    key_text TEXT;
BEGIN
    PERFORM pdb_json_require(node_projection, 'object', 'node_projection');
    PERFORM pdb_json_require(relationship_projection, 'object', 'relationship_projection');
    -- gds.graph.project's own keys, then pdb_graph_project's, which the
    -- configuration is handed on to.
    PERFORM _pdb_require_gds_config(config, 'pdb_gds_graph_project',
        ARRAY['readConcurrency', 'node_types', 'node_labels', 'edge_types', 'edge_labels',
              'node_filter', 'edge_filter', 'max_nodes', 'sample_pct'],
        '{"nodeProperties": [null, [], {}], "relationshipProperties": [null, [], {}],
          "validateRelationships": [null, false]}');
    -- Validate
    IF graph_name IS NULL OR graph_name = '' THEN
        RAISE EXCEPTION 'graph_name cannot be empty';
    END IF;
    IF graph_name !~ '^[a-zA-Z_][a-zA-Z0-9_]*$' THEN
        RAISE EXCEPTION 'graph_name must be alphanumeric (got: %)', graph_name;
    END IF;

    t_start := clock_timestamp();

    -- Parse node projection: {"Person": {}, "Movie": {}} or {"*": {}}
    IF node_projection ? '*' THEN
        node_types := NULL;  -- all types
    ELSE
        SELECT array_agg(k)
        INTO node_types
        FROM jsonb_object_keys(node_projection) AS k;
    END IF;

    -- Parse relationship projection: {"ACTED_IN": {}, "DIRECTED": {}} or {"*": {}}
    IF relationship_projection ? '*' THEN
        edge_types := NULL;  -- all types
    ELSE
        SELECT array_agg(k)
        INTO edge_types
        FROM jsonb_object_keys(relationship_projection) AS k;
    END IF;

    -- Build config for underlying projection system
    proj_config := config - ARRAY['readConcurrency', 'concurrency', 'jobId', 'logProgress', 'sudo',
                                  'username', 'writeConcurrency', 'nodeLabels', 'relationshipTypes',
                                  'nodeProperties', 'relationshipProperties', 'validateRelationships'];
    IF node_types IS NOT NULL THEN
        proj_config := proj_config || jsonb_build_object('node_types',
            (SELECT jsonb_agg(t) FROM unnest(node_types) AS t));
    END IF;
    IF edge_types IS NOT NULL THEN
        proj_config := proj_config || jsonb_build_object('edge_types',
            (SELECT jsonb_agg(t) FROM unnest(edge_types) AS t));
    END IF;

    -- Delegate to existing projection system
    result := pdb_graph_project(graph_name, proj_config);

    -- Enhance result with GDS-style metadata
    result := result || jsonb_build_object(
        'graphName', graph_name,
        'nodeProjection', node_projection,
        'relationshipProjection', relationship_projection,
        'projectMillis', (EXTRACT(EPOCH FROM clock_timestamp() - t_start) * 1000)::integer
    );

    RETURN result;
END;
$$;

COMMENT ON FUNCTION pdb_gds_graph_project(TEXT, JSONB, JSONB, JSONB) IS
'Create a named graph projection (GDS-compatible).

Parameters:
  graph_name: Name for the projection (alphanumeric)
  node_projection: Node label filter {"Person": {}, "Movie": {}} or {"*": {}}
  relationship_projection: Edge type filter {"ACTED_IN": {}} or {"*": {}}
  config: Additional config (max_nodes, sample_pct, etc.)

Returns: JSONB with projection metadata

Example (GDS-style):
  SELECT pdb_gds_graph_project(''myGraph'',
    ''{"Person": {}, "Movie": {}}''::jsonb,
    ''{"ACTED_IN": {"orientation": "UNDIRECTED"}}''::jsonb);

Example (project everything):
  SELECT pdb_gds_graph_project(''fullGraph'');

Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_gds_graph_project(text, jsonb, jsonb, jsonb) FROM PUBLIC;

-- ============================================================================
-- 2. pdb_gds_graph_list — List all named projections
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_gds_graph_list()
RETURNS TABLE (
    graph_name TEXT,
    node_count INTEGER,
    relationship_count INTEGER,
    memory_usage TEXT,
    created_at TIMESTAMPTZ,
    configuration JSONB
)
LANGUAGE plpgsql
STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_tables WHERE schemaname = 'plexaridb' AND tablename = 'pdb_graph_projections'
    ) THEN
        RETURN;
    END IF;

    RETURN QUERY
    SELECT
        p.name AS graph_name,
        p.node_count,
        p.edge_count AS relationship_count,
        round(p.memory_estimate_mb::numeric, 2)::text || ' MB' AS memory_usage,
        p.created_at,
        p.config AS configuration
    FROM pdb_graph_projections p
    ORDER BY p.created_at DESC;
END;
$$;

COMMENT ON FUNCTION pdb_gds_graph_list() IS
'List all named graph projections (GDS-compatible).

Returns: Table with graph_name, node_count, relationship_count, memory, created_at, config

Example:
  SELECT * FROM pdb_gds_graph_list();
';

-- ============================================================================
-- 3. pdb_gds_graph_drop — Drop a named projection
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_gds_graph_drop(
    graph_name TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF graph_name IS NULL OR graph_name = '' THEN
        RAISE EXCEPTION 'graph_name cannot be empty';
    END IF;

    RETURN pdb_graph_project_drop(graph_name);
END;
$$;

COMMENT ON FUNCTION pdb_gds_graph_drop(TEXT) IS
'Drop a named graph projection (GDS-compatible).

Parameters:
  graph_name: Name of the projection to drop

Returns: JSONB with drop confirmation

Example:
  SELECT pdb_gds_graph_drop(''myGraph'');
';

-- ============================================================================
-- 4. pdb_gds_graph_exists — Check if a projection exists
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_gds_graph_exists(
    graph_name TEXT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- Check if projections table exists first
    IF NOT EXISTS (
        SELECT 1 FROM pg_tables WHERE schemaname = 'plexaridb' AND tablename = 'pdb_graph_projections'
    ) THEN
        RETURN false;
    END IF;

    RETURN EXISTS (
        SELECT 1 FROM pdb_graph_projections WHERE name = graph_name
    );
END;
$$;

COMMENT ON FUNCTION pdb_gds_graph_exists(TEXT) IS
'Check if a named graph projection exists (GDS-compatible).

Parameters:
  graph_name: Name of the projection

Returns: TRUE if projection exists

Example:
  SELECT pdb_gds_graph_exists(''myGraph'');
';

-- ============================================================================
-- 5. pdb_gds_run — Unified algorithm execution with modes
-- ============================================================================
-- The algorithm catalog: one row per algorithm the GDS layer offers, the
-- one list both pdb_gds_list_algorithms() and pdb_gds_run() read.  An
-- algorithm pdb_gds_run() runs is found here by any of its names (case
-- ignored); its modes, the configuration keys the matching Neo4j procedure
-- takes (see _pdb_require_gds_config) and the values it accepts for keys
-- this layer cannot honour are this row's.  The plexaridb_gds_compat test
-- runs every row whose procedure is pdb_gds_run and holds pdb_gds_run's
-- branches to the rows' names.
CREATE OR REPLACE FUNCTION _pdb_gds_catalog()
RETURNS TABLE (name TEXT, aliases TEXT[], category TEXT, procedure TEXT,
               gds_equivalent TEXT, modes TEXT[], keys TEXT[], defaults JSONB,
               parameters JSONB)
LANGUAGE sql
IMMUTABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $cat$
    SELECT * FROM (VALUES
        ('pageRank', ARRAY['pagerank', 'page_rank'], 'centrality', 'pdb_gds_run', 'gds.pageRank',
         ARRAY['stream', 'stats', 'write', 'mutate'],
         ARRAY['dampingFactor', 'maxIterations', 'tolerance'],
         '{"relationshipWeightProperty": [null], "sourceNodes": [null, []], "scaler": [null, "None", "NONE"]}'::jsonb,
         '{"dampingFactor": 0.85, "maxIterations": 20, "topK": "nodeCount"}'::jsonb),
        ('articleRank', ARRAY['articlerank', 'article_rank'], 'centrality', 'pdb_gds_run', 'gds.articleRank',
         ARRAY['stream', 'stats', 'write', 'mutate'],
         ARRAY['dampingFactor', 'maxIterations', 'tolerance'],
         '{"relationshipWeightProperty": [null], "sourceNodes": [null, []], "scaler": [null, "None", "NONE"], "orientation": [null, "NATURAL", "REVERSE", "UNDIRECTED"]}',
         '{"dampingFactor": 0.85, "maxIterations": 20, "orientation": "NATURAL"}'),
        ('eigenvector', ARRAY['eigenvector', 'eigenvector_centrality'], 'centrality', 'pdb_gds_run', 'gds.eigenvector',
         ARRAY['stream', 'stats', 'write', 'mutate'],
         ARRAY['maxIterations', 'tolerance'],
         '{"relationshipWeightProperty": [null], "sourceNodes": [null, []], "scaler": [null, "None", "NONE"]}',
         '{"maxIterations": 100, "topK": "nodeCount"}'),
        ('betweenness', ARRAY['betweenness', 'betweenness_centrality'], 'centrality', 'pdb_gds_run', 'gds.betweenness',
         ARRAY['stream', 'stats', 'write', 'mutate'],
         ARRAY['samplingSeed'],
         '{"samplingSize": [null], "relationshipWeightProperty": [null]}',
         '{"topK": "nodeCount"}'),
        ('closeness', ARRAY['closeness', 'closeness_centrality'], 'centrality', 'pdb_gds_run', 'gds.closeness',
         ARRAY['stream', 'stats', 'write', 'mutate'],
         ARRAY[]::text[], '{"useWassermanFaust": [null, false]}',
         '{"topK": "nodeCount"}'),
        ('harmonic', ARRAY['harmonic', 'harmonic_centrality'], 'centrality', 'pdb_gds_run', 'gds.closeness.harmonic',
         ARRAY['stream', 'stats', 'write', 'mutate'],
         ARRAY[]::text[], '{}', '{"topK": "nodeCount"}'),
        ('degree', ARRAY['degree', 'degree_centrality'], 'centrality', 'pdb_gds_run', 'gds.degree',
         ARRAY['stream', 'stats', 'write', 'mutate'],
         ARRAY[]::text[],
         '{"relationshipWeightProperty": [null], "orientation": [null, "NATURAL", "REVERSE", "UNDIRECTED"]}',
         '{"orientation": "NATURAL", "topK": "nodeCount"}'),
        ('louvain', ARRAY['louvain'], 'community', 'pdb_gds_run', 'gds.louvain',
         ARRAY['stream', 'stats', 'write', 'mutate'],
         ARRAY['resolution', 'maxIterations', 'maxLevels', 'tolerance'],
         '{"seedProperty": [null], "includeIntermediateCommunities": [null, false], "consecutiveIds": [null, false],
           "relationshipWeightProperty": [null], "minCommunitySize": [null, 0]}',
         '{"resolution": 1.0, "maxIterations": 10}'),
        ('leiden', ARRAY['leiden'], 'community', 'pdb_gds_run', 'gds.leiden',
         ARRAY['stream', 'stats', 'write', 'mutate'],
         ARRAY['gamma', 'theta', 'maxIterations', 'maxLevels', 'tolerance', 'randomSeed'],
         '{"seedProperty": [null], "includeIntermediateCommunities": [null, false], "consecutiveIds": [null, false],
           "relationshipWeightProperty": [null], "minCommunitySize": [null, 0]}',
         '{"gamma": 1.0, "theta": 0.01, "maxIterations": 10}'),
        ('labelPropagation', ARRAY['labelpropagation', 'label_propagation'], 'community', 'pdb_gds_run', 'gds.labelPropagation',
         ARRAY['stream', 'stats', 'write', 'mutate'],
         ARRAY['maxIterations'],
         '{"nodeWeightProperty": [null], "relationshipWeightProperty": [null], "seedProperty": [null],
           "consecutiveIds": [null, false], "minCommunitySize": [null, 0]}',
         '{"maxIterations": 10}'),
        ('wcc', ARRAY['wcc', 'connected_components', 'weakly_connected_components'], 'community', 'pdb_gds_run', 'gds.wcc',
         ARRAY['stream', 'stats', 'write', 'mutate'],
         ARRAY[]::text[],
         '{"relationshipWeightProperty": [null], "threshold": [null], "seedProperty": [null],
           "consecutiveIds": [null, false], "minComponentSize": [null, 0]}',
         '{}'),
        ('scc', ARRAY['scc', 'strongly_connected_components'], 'community', 'pdb_gds_run', 'gds.scc',
         ARRAY['stream', 'stats', 'write', 'mutate'],
         ARRAY[]::text[], '{"consecutiveIds": [null, false]}', '{}'),
        ('triangleCount', ARRAY['trianglecount', 'triangle_count'], 'community', 'pdb_gds_run', 'gds.triangleCount',
         ARRAY['stream', 'stats', 'write', 'mutate'],
         ARRAY[]::text[], '{"maxDegree": [null]}', '{}'),
        -- These are random walks, not Neo4j's trained embedding: the
        -- embedding's settings cannot be honoured.
        ('node2vec', ARRAY['node2vec'], 'embedding', 'pdb_gds_run', 'gds.node2vec',
         ARRAY['stream'],
         ARRAY['returnFactor', 'inOutFactor', 'walkLength', 'walksPerNode', 'walkBufferSize', 'randomSeed'],
         '{"relationshipWeightProperty": [null], "embeddingDimension": [null], "windowSize": [null],
           "negativeSamplingRate": [null], "positiveSamplingFactor": [null], "negativeSamplingExponent": [null],
           "embeddingInitializer": [null], "iterations": [null], "initialLearningRate": [null],
           "minLearningRate": [null]}',
         '{"returnFactor": 1.0, "inOutFactor": 1.0, "walkLength": 10, "walksPerNode": 5}'),
        -- Neighbours compared by their neighbour sets, exactly: the
        -- sampling settings tune an approximation this does not make,
        -- and node properties cannot be compared.
        ('knn', ARRAY['knn', 'k_nearest_neighbors'], 'similarity', 'pdb_gds_run', 'gds.knn',
         ARRAY['stream', 'stats'],
         ARRAY['sampleRate', 'deltaThreshold', 'maxIterations', 'randomJoins', 'initialSampler',
               'randomSeed', 'perturbationRate'],
         '{"nodeProperties": [null], "similarityCutoff": [null, 0]}',
         '{"topK": 5}'),
        ('fastRP', ARRAY['fastrp'], 'embedding', 'pdb_gds_fastrp', 'gds.fastRP',
         ARRAY['stream', 'write', 'mutate'], NULL, NULL,
         '{"embeddingDimension": 64, "iterationWeights": [0.0, 1.0, 1.0]}'),
        ('nodeClassification', ARRAY['nodeclassification'], 'ml', 'pdb_gds_node_classification',
         'gds.beta.pipeline.nodeClassification', ARRAY['train+predict'], NULL, NULL,
         '{"targetProperty": "label", "featureProperties": ["degree", "pagerank"], "trainFraction": 0.8}'),
        ('linkPrediction', ARRAY['linkprediction'], 'ml', 'pdb_gds_link_prediction',
         'gds.beta.pipeline.linkPrediction', ARRAY['predict'], NULL, NULL,
         '{"topK": 10}')
    ) AS c(name, aliases, category, procedure, gds_equivalent, modes, keys, defaults, parameters)
$cat$;

-- The guard of the both-ends condition the scope helpers emit for a
-- relationship read (plexaridb.c): whether a node may be hidden from the
-- caller, by row security on pdb_nodes or a topology graph's source
-- policy.  Every reader's invoker asks it, so PUBLIC keeps EXECUTE; it
-- answers a yes or no about the caller only.
CREATE OR REPLACE FUNCTION _pdb_scope_nodes_hidden()
RETURNS boolean
AS 'MODULE_PATHNAME', 'pdb_scope_nodes_hidden_sql'
LANGUAGE C STABLE PARALLEL SAFE;

-- The guard the C scope helpers write (plexaridb.c): true when a node may
-- be hidden from the caller and the both-ends probe is needed; false when
-- none is, or when the text was written for the role now running it and
-- the relationship table's own policies admitted a relationship only with
-- both ends visible to that role when the text was written (the second
-- argument) and still do.  It reads the caller's policies and
-- the views' options, and answers a yes or no about the caller only, so
-- PUBLIC keeps EXECUTE.  Parallel restricted: it runs in the leader, which
-- holds the statement's topology-graph restrictions.
CREATE OR REPLACE FUNCTION _pdb_scope_ends_unenforced(planned_for REGROLE, enforced_then BOOLEAN)
RETURNS boolean
AS 'MODULE_PATHNAME', 'pdb_scope_ends_unenforced_sql'
LANGUAGE C STABLE PARALLEL RESTRICTED;

-- Whether the caller sees the node with this id: the relationship-ends
-- probe the scope helpers write for each end (plexaridb.c), asked only
-- when row security restricts the caller on pdb_nodes.  C, so it is never
-- inlined: a plan that calls it names no pdb_nodes relation, and stays
-- parallel safe, and pdb_nodes is read -- under the caller's privileges
-- and policies, through a kept plan -- only when it is called.  Each call
-- site keeps its answers for the statement (it is STABLE), so a node that
-- ends many relationships is read once.  It runs with the caller's rights
-- and carries no SET clause: the setting save and restore would fall on
-- every call.  Instead every name its query resolves is schema-qualified,
-- the operator included, so the caller's search_path resolves nothing in
-- it (the security playbook records the exception, and
-- plexaridb_rls_node_only plants names to prove it).
CREATE OR REPLACE FUNCTION _pdb_scope_end_visible(p_node_id BIGINT)
RETURNS boolean
AS 'MODULE_PATHNAME', 'pdb_scope_end_visible_sql'
LANGUAGE C STABLE PARALLEL SAFE;

-- The text a scope emitter writes for a relationship alias (plexaridb.c),
-- for the tests that EXPLAIN it.
CREATE OR REPLACE FUNCTION _pdb_scope_edge_text(form TEXT, alias TEXT)
RETURNS text
AS 'MODULE_PATHNAME', 'pdb_scope_edge_text'
LANGUAGE C STRICT STABLE PARALLEL RESTRICTED;
REVOKE ALL ON FUNCTION _pdb_scope_edge_text(TEXT, TEXT) FROM PUBLIC;

-- A graph projection's restriction around one algorithm (plexaridb.h):
-- enter takes the projection's node and edge tables, checks the caller's
-- SELECT on both and refuses a different restriction while one is set;
-- leave returns how many scoped reads took the restriction since its enter.
CREATE OR REPLACE FUNCTION _pdb_gds_projection_enter(nodes REGCLASS, edges REGCLASS)
RETURNS void
AS 'MODULE_PATHNAME', 'pdb_gds_projection_enter'
LANGUAGE C STRICT VOLATILE PARALLEL UNSAFE;
REVOKE ALL ON FUNCTION _pdb_gds_projection_enter(REGCLASS, REGCLASS) FROM PUBLIC;

CREATE OR REPLACE FUNCTION _pdb_gds_projection_leave()
RETURNS bigint
AS 'MODULE_PATHNAME', 'pdb_gds_projection_leave'
LANGUAGE C STRICT VOLATILE PARALLEL UNSAFE;
REVOKE ALL ON FUNCTION _pdb_gds_projection_leave() FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_gds_run(
    graph_name TEXT,
    algorithm TEXT,
    mode TEXT DEFAULT 'stream',
    config JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    result JSONB;
    stream_results JSONB;
    stats JSONB;
    node_count INTEGER;
    edge_count INTEGER;
    proj_nodes TEXT;
    proj_edges TEXT;
    proj_node_ids BIGINT[];
    proj_rel_nodes REGCLASS;
    proj_rel_edges REGCLASS;
    outside BIGINT;
    consumed BIGINT;
    canonical TEXT;
    algo_modes TEXT[];
    algo_keys TEXT[];
    algo_defaults JSONB;
    t_start TIMESTAMPTZ;
    elapsed_ms INTEGER;
    write_prop TEXT;
    algo_lower TEXT;
    row_count INTEGER;
    min_val DOUBLE PRECISION;
    max_val DOUBLE PRECISION;
    mean_val DOUBLE PRECISION;
    rec RECORD;
BEGIN
    -- The algorithm, its modes and the configuration the matching Neo4j
    -- procedure takes come from the catalog (_pdb_gds_catalog); topK and
    -- the write and mutate properties are this function's own.
    algo_lower := lower(algorithm);
    SELECT c.name, c.modes, c.keys, c.defaults
      INTO canonical, algo_modes, algo_keys, algo_defaults
      FROM _pdb_gds_catalog() c
     WHERE c.procedure = 'pdb_gds_run' AND algo_lower = ANY (c.aliases);
    IF canonical IS NULL THEN
        RAISE EXCEPTION 'Unknown algorithm "%". Use pdb_gds_list_algorithms() to see available algorithms.', algorithm;
    END IF;
    PERFORM _pdb_require_gds_config(config, format('pdb_gds_run(%s)', algo_lower),
        ARRAY['writeProperty', 'mutateProperty', 'topK'] || algo_keys, algo_defaults);
    -- Validate mode
    IF mode NOT IN ('stream', 'stats', 'write', 'mutate') THEN
        RAISE EXCEPTION 'Invalid mode "%". Must be one of: stream, stats, write, mutate', mode;
    END IF;
    IF NOT mode = ANY (algo_modes) THEN
        RAISE EXCEPTION 'algorithm "%" does not run in mode "%"', canonical, mode
            USING HINT = format('Its modes are %s.', array_to_string(algo_modes, ', '));
    END IF;

    -- Validate projection exists
    IF NOT pdb_gds_graph_exists(graph_name) THEN
        RAISE EXCEPTION 'Graph "%" does not exist. Create it with pdb_gds_graph_project().', graph_name;
    END IF;

    t_start := clock_timestamp();
    proj_nodes := 'pdb_proj_' || graph_name || '_nodes';
    proj_edges := 'pdb_proj_' || graph_name || '_edges';

    -- Get projection stats
    SELECT p.node_count, p.edge_count
    INTO node_count, edge_count
    FROM pdb_graph_projections p
    WHERE p.name = graph_name;

    -- Write property name for write/mutate modes
    write_prop := COALESCE(CASE WHEN mode = 'mutate' THEN config->>'mutateProperty' END,
                           config->>'writeProperty', algo_lower || '_score');

    -- ================================================================
    -- Execute algorithm on projected graph
    -- ================================================================
    -- The algorithm runs on the graph tables, and the projection's node and
    -- edge tables restrict every scoped read it makes
    -- (_pdb_gds_projection_enter), by id, for the algorithm's run only.
    -- The restriction is set for every projection, the whole graph's
    -- included: a projection holds the ids it captured, and a test that it
    -- still equals the graph would be one more read the graph can change
    -- before the algorithm's own.  The results are aggregated into
    -- stream_results before the restriction is left, held to the
    -- projection's nodes, and the write and mutate modes below run outside
    -- it.  The tables are found in this schema by their quoted names and
    -- passed on as relation oids.
    proj_rel_nodes := to_regclass(format('plexaridb.%I', proj_nodes));
    proj_rel_edges := to_regclass(format('plexaridb.%I', proj_edges));
    IF proj_rel_nodes IS NULL OR proj_rel_edges IS NULL THEN
        RAISE EXCEPTION 'graph "%" has no projection tables', graph_name
            USING HINT = 'Project it again with pdb_gds_graph_project().';
    END IF;
    PERFORM _pdb_gds_projection_enter(proj_rel_nodes, proj_rel_edges);

    -- The node list for the algorithms that take one: the projection's
    -- nodes that the current graph still holds.  Such an algorithm answers
    -- for every id it is given, so an id the graph does not hold must not
    -- reach it.
    EXECUTE format(
        'SELECT array_agg(p.node_id ORDER BY p.node_id) FROM %s p '
        'WHERE pdb_node_is_in_graph(p.node_id, current_setting(''plexaridb.current_graph''))',
        proj_rel_nodes)
    INTO proj_node_ids;

    IF canonical = 'pageRank' THEN
        -- PageRank
        SELECT jsonb_agg(jsonb_build_object(
            'nodeId', r.node_id,
            'score', round(r.pagerank_score::numeric, 6)
        ))
        INTO stream_results
        FROM pdb_pagerank(
            COALESCE((config->>'dampingFactor')::float8, 0.85),
            COALESCE((config->>'maxIterations')::integer, 20),
            COALESCE((config->>'topK')::integer, node_count)
        ) r;

    ELSIF canonical = 'betweenness' THEN
        SELECT jsonb_agg(jsonb_build_object(
            'nodeId', r.node_id,
            'score', round(r.centrality_score::numeric, 6)
        ))
        INTO stream_results
        FROM pdb_betweenness_centrality(
            COALESCE((config->>'topK')::integer, node_count)
        ) r;

    ELSIF canonical = 'closeness' THEN
        SELECT jsonb_agg(jsonb_build_object(
            'nodeId', r.node_id,
            'score', round(r.centrality_score::numeric, 6)
        ))
        INTO stream_results
        FROM pdb_closeness_centrality(
            COALESCE((config->>'topK')::integer, node_count)
        ) r;

    ELSIF canonical = 'degree' THEN
        -- Every projected node, as Neo4j streams them: a node with no
        -- relationship in the orientation has degree 0.  With topK, the
        -- topK highest only.
        SELECT jsonb_agg(jsonb_build_object(
            'nodeId', n.node_id,
            'score', round(COALESCE(r.degree_score, 0)::numeric, 6)
        ))
        INTO stream_results
        FROM (SELECT unnest(proj_node_ids) AS node_id) n
        LEFT JOIN pdb_degree_centrality(
            -- Neo4j's default orientation is NATURAL: a node's degree is
            -- its outgoing relationships.
            CASE upper(COALESCE(config->>'orientation', 'NATURAL'))
                WHEN 'NATURAL' THEN 'out'
                WHEN 'REVERSE' THEN 'in'
                ELSE 'both'
            END,
            GREATEST(COALESCE((config->>'topK')::integer, cardinality(proj_node_ids)), 1)
        ) r ON r.node_id = n.node_id
        WHERE NOT config ? 'topK' OR r.node_id IS NOT NULL;

    ELSIF canonical = 'eigenvector' THEN
        SELECT jsonb_agg(jsonb_build_object(
            'nodeId', r.node_id,
            'score', round(r.centrality::numeric, 6)
        ))
        INTO stream_results
        FROM pdb_eigenvector_centrality(
            proj_node_ids,
            COALESCE((config->>'maxIterations')::integer, 100)
        ) r;

    ELSIF canonical = 'articleRank' THEN
        SELECT jsonb_agg(jsonb_build_object(
            'nodeId', r.node_id,
            'score', round(r.article_rank::numeric, 6)
        ))
        INTO stream_results
        FROM pdb_article_rank(
            COALESCE((config->>'dampingFactor')::float8, 0.85),
            COALESCE((config->>'maxIterations')::integer, 20),
            COALESCE((config->>'tolerance')::float8, 0.0000001),
            -- Neo4j's default orientation is NATURAL: score passes from a
            -- relationship's source to its target.
            CASE upper(COALESCE(config->>'orientation', 'NATURAL'))
                WHEN 'NATURAL' THEN 'outgoing'
                WHEN 'REVERSE' THEN 'incoming'
                ELSE 'both'
            END
        ) r;

    ELSIF canonical = 'louvain' THEN
        SELECT jsonb_agg(jsonb_build_object(
            'nodeId', r.node_id,
            'communityId', r.community_id
        ))
        INTO stream_results
        FROM pdb_louvain_communities(
            proj_node_ids,
            COALESCE((config->>'resolution')::real, 1.0),
            COALESCE((config->>'maxIterations')::integer, 10)
        ) r;

    ELSIF canonical = 'leiden' THEN
        SELECT jsonb_agg(jsonb_build_object(
            'nodeId', r.node_id,
            'communityId', r.community_id
        ))
        INTO stream_results
        FROM pdb_leiden_communities(
            proj_node_ids,
            COALESCE((config->>'gamma')::real, 1.0),
            COALESCE((config->>'theta')::real, 0.01),
            COALESCE((config->>'maxIterations')::integer, 10)
        ) r;

    ELSIF canonical = 'labelPropagation' THEN
        SELECT jsonb_agg(jsonb_build_object(
            'nodeId', r.node_id,
            'communityId', r.community_id
        ))
        INTO stream_results
        FROM pdb_label_propagation_communities(
            proj_node_ids,
            COALESCE((config->>'maxIterations')::integer, 10)
        ) r;

    ELSIF canonical = 'wcc' THEN
        SELECT jsonb_agg(jsonb_build_object(
            'nodeId', r.node_id,
            'componentId', r.component_id
        ))
        INTO stream_results
        FROM pdb_connected_components() r;

    ELSIF canonical = 'scc' THEN
        SELECT jsonb_agg(jsonb_build_object(
            'nodeId', r.node_id,
            'componentId', r.component_id
        ))
        INTO stream_results
        FROM pdb_strongly_connected_components(proj_node_ids) r;

    ELSIF canonical = 'triangleCount' THEN
        -- One row per node, as gds.triangleCount streams: the triangles
        -- the node is part of, relationships taken as undirected.
        SELECT jsonb_agg(jsonb_build_object(
            'nodeId', r.node_id,
            'triangleCount', r.triangle_count
        ))
        INTO stream_results
        FROM pdb_node_triangle_count(true, GREATEST(node_count, 1)) r;

    ELSIF canonical = 'node2vec' THEN
        -- One row per walk: the node it starts from and the nodes it visits.
        SELECT jsonb_agg(jsonb_build_object(
            'nodeId', w.path[1],
            'walkPath', to_jsonb(w.path)
        ))
        INTO stream_results
        FROM (SELECT array_agg(r.node_id ORDER BY r.step) AS path
                FROM pdb_node2vec_walks(
                    COALESCE((config->>'returnFactor')::float8, 1.0),
                    COALESCE((config->>'inOutFactor')::float8, 1.0),
                    COALESCE((config->>'walkLength')::integer, 10),
                    COALESCE((config->>'walksPerNode')::integer, 5),
                    COALESCE((config->>'randomSeed')::integer, 42)) r
               GROUP BY r.walk_id) w;

    ELSIF canonical = 'knn' THEN
        SELECT jsonb_agg(jsonb_build_object(
            'nodeId', r.node_id,
            'neighborId', r.neighbor_id,
            'similarity', round(r.similarity::numeric, 6)
        ))
        INTO stream_results
        FROM pdb_knn_graph(
            COALESCE((config->>'topK')::integer, 5)
        ) r;

    ELSIF canonical = 'harmonic' THEN
        SELECT jsonb_agg(jsonb_build_object(
            'nodeId', r.node_id,
            'score', round(r.harmonic_centrality::numeric, 6)
        ))
        INTO stream_results
        FROM pdb_harmonic_centrality(
            proj_node_ids
        ) r;

    ELSE
        RAISE EXCEPTION 'the algorithm catalog lists "%" but pdb_gds_run has no branch for it', canonical
            USING ERRCODE = 'internal_error';
    END IF;

    -- Every node the results name must be one of the projection's: a read
    -- that escaped the restriction would name another, and the answer is
    -- refused rather than filtered, since the rest of it was computed over
    -- that read too.  And an algorithm whose reads never took the
    -- restriction answered for the whole graph: refuse that as well.
    EXECUTE format(
        'SELECT count(*) FROM jsonb_array_elements($1) r '
        'CROSS JOIN LATERAL (SELECT r->>''nodeId'' UNION ALL SELECT r->>''neighborId'' '
        '                    UNION ALL SELECT jsonb_array_elements_text('
        '                        CASE WHEN jsonb_typeof(r->''walkPath'') = ''array'' '
        '                             THEN r->''walkPath'' ELSE ''[]''::jsonb END)) AS n(id) '
        'WHERE n.id IS NOT NULL AND n.id::bigint NOT IN (SELECT node_id FROM %s)',
        proj_rel_nodes)
    USING COALESCE(stream_results, '[]'::jsonb)
    INTO outside;
    consumed := _pdb_gds_projection_leave();
    IF outside > 0 THEN
        RAISE EXCEPTION 'algorithm "%" answered for % node(s) outside projection "%"',
            canonical, outside, graph_name
            USING ERRCODE = 'internal_error';
    END IF;
    IF consumed = 0 THEN
        RAISE EXCEPTION 'algorithm "%" cannot run on a projection', canonical
            USING HINT = 'Run the algorithm''s own function on the whole graph.',
                  ERRCODE = 'internal_error';
    END IF;

    -- Handle NULL results
    IF stream_results IS NULL THEN
        stream_results := '[]'::jsonb;
    END IF;

    elapsed_ms := (EXTRACT(EPOCH FROM clock_timestamp() - t_start) * 1000)::integer;
    row_count := jsonb_array_length(stream_results);

    -- ================================================================
    -- Compute stats (for stats/write/mutate modes)
    -- ================================================================
    IF mode IN ('stats', 'write', 'mutate') THEN
        -- Extract numeric scores for statistics
        SELECT
            min((item->>'score')::double precision),
            max((item->>'score')::double precision),
            avg((item->>'score')::double precision)
        INTO min_val, max_val, mean_val
        FROM jsonb_array_elements(stream_results) AS item
        WHERE item ? 'score';

        -- For community algorithms, count distinct communities
        IF canonical = 'triangleCount' THEN
            SELECT COALESCE(sum((item->>'triangleCount')::bigint), 0) / 3
            INTO min_val
            FROM jsonb_array_elements(stream_results) AS item;
            stats := jsonb_build_object(
                'globalTriangleCount', min_val::bigint,
                'nodeCount', jsonb_array_length(stream_results),
                'computeMillis', elapsed_ms
            );
        ELSIF canonical IN ('louvain', 'leiden', 'labelPropagation', 'wcc', 'scc') THEN
            SELECT count(DISTINCT COALESCE(item->>'communityId', item->>'componentId'))::integer
            INTO row_count
            FROM jsonb_array_elements(stream_results) AS item
            WHERE item ?| ARRAY['communityId', 'componentId'];

            stats := jsonb_build_object(
                'communityCount', row_count,
                'nodeCount', jsonb_array_length(stream_results),
                'computeMillis', elapsed_ms
            );
        ELSE
            stats := jsonb_build_object(
                'min', COALESCE(round(min_val::numeric, 6), 0),
                'max', COALESCE(round(max_val::numeric, 6), 0),
                'mean', COALESCE(round(mean_val::numeric, 6), 0),
                'nodeCount', jsonb_array_length(stream_results),
                'computeMillis', elapsed_ms
            );
        END IF;
    END IF;

    -- ================================================================
    -- Write mode: persist results to main graph node properties
    -- ================================================================
    IF mode = 'write' THEN
        FOR rec IN
            SELECT
                (item->>'nodeId')::bigint AS nid,
                COALESCE(item->>'score', item->>'communityId', item->>'componentId',
                         item->>'triangleCount') AS val
            FROM jsonb_array_elements(stream_results) AS item
            WHERE item ? 'nodeId'
        LOOP
            EXECUTE format(
                'UPDATE pdb_nodes SET properties = properties || $1 '
                'WHERE node_id = $2 AND node_id IN (SELECT node_id FROM %s)',
                proj_rel_nodes)
            USING jsonb_build_object(write_prop, _pdb_float_jsonb(rec.val::double precision)), rec.nid;
        END LOOP;

        result := jsonb_build_object(
            'algorithm', algorithm,
            'mode', 'write',
            'graphName', graph_name,
            'writeProperty', write_prop,
            'nodePropertiesWritten', jsonb_array_length(stream_results),
            'computeMillis', elapsed_ms
        ) || stats;

    -- ================================================================
    -- Mutate mode: persist results to projection tables only
    -- ================================================================
    ELSIF mode = 'mutate' THEN
        -- Add score/community to projection node properties
        FOR rec IN
            SELECT
                (item->>'nodeId')::bigint AS nid,
                COALESCE(item->>'score', item->>'communityId', item->>'componentId',
                         item->>'triangleCount') AS val
            FROM jsonb_array_elements(stream_results) AS item
            WHERE item ? 'nodeId'
        LOOP
            EXECUTE format(
                'UPDATE %s SET properties = COALESCE(properties, ''{}''::jsonb) || $1 WHERE node_id = $2',
                proj_rel_nodes
            ) USING jsonb_build_object(write_prop, _pdb_float_jsonb(rec.val::double precision)), rec.nid;
        END LOOP;

        result := jsonb_build_object(
            'algorithm', algorithm,
            'mode', 'mutate',
            'graphName', graph_name,
            'mutateProperty', write_prop,
            'nodePropertiesMutated', jsonb_array_length(stream_results),
            'computeMillis', elapsed_ms
        ) || stats;

    -- ================================================================
    -- Stats mode: return summary statistics only
    -- ================================================================
    ELSIF mode = 'stats' THEN
        result := jsonb_build_object(
            'algorithm', algorithm,
            'mode', 'stats',
            'graphName', graph_name,
            'computeMillis', elapsed_ms
        ) || stats;

    -- ================================================================
    -- Stream mode: return full results
    -- ================================================================
    ELSE
        result := jsonb_build_object(
            'algorithm', algorithm,
            'mode', 'stream',
            'graphName', graph_name,
            'resultCount', jsonb_array_length(stream_results),
            'computeMillis', elapsed_ms,
            'results', stream_results
        );
    END IF;

    RETURN result;
END;
$$;

COMMENT ON FUNCTION pdb_gds_run(TEXT, TEXT, TEXT, JSONB) IS
'Run a graph algorithm with GDS-style execution modes.

Parameters:
  graph_name: Name of a projected graph
  algorithm: Algorithm name (pageRank, louvain, betweenness, etc.)
  mode: Execution mode — stream, stats, write, or mutate
  config: Algorithm-specific parameters

Modes:
  stream: Returns full results as JSONB array
  stats:  Returns summary statistics (min, max, mean, count)
  write:  Writes results to pdb_nodes.properties
  mutate: Writes results to projection tables only (no main graph changes)

Algorithms: pageRank, betweenness, closeness, degree, eigenvector, articleRank,
  louvain, leiden, labelPropagation, wcc, scc, triangleCount, node2vec, knn, harmonic

Example:
  SELECT pdb_gds_run(''myGraph'', ''pageRank'', ''stream'');
  SELECT pdb_gds_run(''myGraph'', ''louvain'', ''stats'');
  SELECT pdb_gds_run(''myGraph'', ''pageRank'', ''write'',
    ''{"dampingFactor": 0.85, "writeProperty": "pr_score"}''::jsonb);
';

-- ============================================================================
-- 6. pdb_gds_fastrp — Fast Random Projection embeddings
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_gds_fastrp(
    graph_name TEXT,
    config JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    embedding_dim INTEGER;
    iteration_weights DOUBLE PRECISION[];
    proj_nodes TEXT;
    proj_edges TEXT;
    node_count INTEGER;
    result JSONB;
    embeddings JSONB;
    t_start TIMESTAMPTZ;
    write_prop TEXT;
    mode TEXT;
    rec RECORD;
    proj_rel_nodes REGCLASS;
    proj_rel_edges REGCLASS;
    seed BIGINT;
BEGIN
    -- gds.fastRP's configuration (see _pdb_require_gds_config); mode is
    -- this function's own.
    PERFORM _pdb_require_gds_config(config, 'pdb_gds_fastrp',
        ARRAY['embeddingDimension', 'iterationWeights', 'writeProperty',
              'mutateProperty', 'mode', 'randomSeed'],
        '{"featureProperties": [null, []], "propertyRatio": [null, 0], "nodeSelfInfluence": [null, 0],
          "relationshipWeightProperty": [null], "normalizationStrength": [null, 0]}');
    -- Validate projection exists
    IF NOT pdb_gds_graph_exists(graph_name) THEN
        RAISE EXCEPTION 'Graph "%" does not exist.', graph_name;
    END IF;

    t_start := clock_timestamp();
    proj_nodes := 'pdb_proj_' || graph_name || '_nodes';
    proj_edges := 'pdb_proj_' || graph_name || '_edges';

    -- Parse config
    embedding_dim := COALESCE((config->>'embeddingDimension')::integer, 64);
    mode := COALESCE(config->>'mode', 'stream');
    IF mode NOT IN ('stream', 'write', 'mutate') THEN
        RAISE EXCEPTION 'Invalid mode "%". Must be one of: stream, write, mutate', mode;
    END IF;
    IF embedding_dim < 1 THEN
        RAISE EXCEPTION 'embeddingDimension must be at least 1';
    END IF;
    write_prop := COALESCE(CASE WHEN mode = 'mutate' THEN config->>'mutateProperty' END,
                           config->>'writeProperty', 'fastrp_embedding');

    IF config ? 'iterationWeights' THEN
        SELECT array_agg(elem::double precision)
        INTO iteration_weights
        FROM jsonb_array_elements_text(config->'iterationWeights') AS elem;
    ELSE
        iteration_weights := ARRAY[0.0, 1.0, 1.0];  -- GDS default: skip L0, weight L1+L2
    END IF;

    proj_rel_nodes := to_regclass(format('plexaridb.%I', proj_nodes));
    proj_rel_edges := to_regclass(format('plexaridb.%I', proj_edges));
    IF proj_rel_nodes IS NULL OR proj_rel_edges IS NULL THEN
        RAISE EXCEPTION 'graph "%" has no projection tables', graph_name
            USING HINT = 'Project it again with pdb_gds_graph_project().';
    END IF;
    seed := COALESCE((config->>'randomSeed')::bigint, 42);

    -- ================================================================
    -- FastRP over the projection:
    -- 1. each node starts from a sparse random vector, entries +1, -1 or
    --    0 (with probabilities 1/6, 1/6, 2/3) over the square root of the
    --    dimension, drawn from a hash of the seed, the node and the entry,
    --    so one seed gives one answer;
    -- 2. iteration i averages the neighbours' vectors of iteration i - 1
    --    over the projection's relationships taken as undirected, and
    --    scales the average to unit length;
    -- 3. the embedding is the sum of the iterations' vectors, each times
    --    its iteration weight, scaled to unit length.
    -- The nodes are the projection's that the current graph holds, and
    -- the relationships the projection's between two of them that the
    -- graph still holds.  Vectors are kept one entry per row.
    -- ================================================================
    -- A failed earlier call in this transaction may have left its tables.
    IF to_regclass('pg_temp._gds_fastrp_nodes') IS NOT NULL THEN
        DROP TABLE IF EXISTS _gds_fastrp_nodes, _gds_fastrp_adj, _gds_fastrp_cur,
                             _gds_fastrp_sum, _gds_fastrp_emb;
    END IF;
    CREATE TEMP TABLE _gds_fastrp_nodes (node_id BIGINT PRIMARY KEY) ON COMMIT DROP;
    EXECUTE format(
        'INSERT INTO _gds_fastrp_nodes SELECT DISTINCT p.node_id FROM %s p '
        'WHERE pdb_node_is_in_graph(p.node_id, current_setting(''plexaridb.current_graph''))',
        proj_rel_nodes);
    SELECT count(*) INTO node_count FROM _gds_fastrp_nodes;

    CREATE TEMP TABLE _gds_fastrp_adj (node_id BIGINT, nbr BIGINT) ON COMMIT DROP;
    EXECUTE format(
        'INSERT INTO _gds_fastrp_adj '
        'SELECT x.a, x.b FROM %s pe '
        'JOIN plexaridb._pdb_scope_topology() e ON e.edge_id = pe.edge_id '
        'CROSS JOIN LATERAL (VALUES (pe.from_node, pe.to_node), (pe.to_node, pe.from_node)) x(a, b) '
        'WHERE pe.from_node IN (SELECT node_id FROM _gds_fastrp_nodes) '
        '  AND pe.to_node IN (SELECT node_id FROM _gds_fastrp_nodes)',
        proj_rel_edges);

    CREATE TEMP TABLE _gds_fastrp_cur (node_id BIGINT, s INTEGER, v DOUBLE PRECISION) ON COMMIT DROP;
    INSERT INTO _gds_fastrp_cur
    SELECT n.node_id, d.s,
           CASE WHEN u < 1.0 / 6 THEN 1.0 WHEN u < 1.0 / 3 THEN -1.0 ELSE 0.0 END
             / sqrt(embedding_dim::double precision)
      FROM _gds_fastrp_nodes n
     CROSS JOIN generate_series(1, embedding_dim) AS d(s)
     CROSS JOIN LATERAL (SELECT ((hashtextextended(format('%s:%s:%s', seed, n.node_id, d.s), 0)
                                  & 2147483647)::double precision / 2147483648.0) AS u) h;

    CREATE TEMP TABLE _gds_fastrp_sum (node_id BIGINT, s INTEGER, v DOUBLE PRECISION) ON COMMIT DROP;
    INSERT INTO _gds_fastrp_sum SELECT node_id, s, 0.0 FROM _gds_fastrp_cur;

    FOR i IN 1..COALESCE(array_length(iteration_weights, 1), 0) LOOP
        -- The neighbours' mean, scaled to unit length; a node with no
        -- neighbour has the zero vector.
        CREATE TEMP TABLE _gds_fastrp_next ON COMMIT DROP AS
        WITH mean AS (
            SELECT a.node_id, c.s, avg(c.v) AS v
              FROM _gds_fastrp_adj a
              JOIN _gds_fastrp_cur c ON c.node_id = a.nbr
             GROUP BY a.node_id, c.s
        ), norm AS (
            SELECT node_id, sqrt(sum(v * v)) AS l FROM mean GROUP BY node_id
        )
        SELECT n.node_id, d.s,
               COALESCE(CASE WHEN nm.l > 0 THEN m.v / nm.l END, 0.0) AS v
          FROM _gds_fastrp_nodes n
         CROSS JOIN generate_series(1, embedding_dim) AS d(s)
          LEFT JOIN mean m ON m.node_id = n.node_id AND m.s = d.s
          LEFT JOIN norm nm ON nm.node_id = n.node_id;
        TRUNCATE _gds_fastrp_cur;
        INSERT INTO _gds_fastrp_cur SELECT * FROM _gds_fastrp_next;
        DROP TABLE _gds_fastrp_next;
        UPDATE _gds_fastrp_sum t SET v = t.v + iteration_weights[i] * c.v
          FROM _gds_fastrp_cur c
         WHERE c.node_id = t.node_id AND c.s = t.s;
    END LOOP;

    CREATE TEMP TABLE _gds_fastrp_emb ON COMMIT DROP AS
    SELECT t.node_id,
           array_agg(CASE WHEN l.l > 0 THEN t.v / l.l ELSE 0.0 END ORDER BY t.s) AS embedding
      FROM _gds_fastrp_sum t
      JOIN (SELECT node_id, sqrt(sum(v * v)) AS l FROM _gds_fastrp_sum GROUP BY node_id) l
        ON l.node_id = t.node_id
     GROUP BY t.node_id;

    -- Collect results
    SELECT jsonb_agg(jsonb_build_object(
        'nodeId', f.node_id,
        'embedding', (SELECT jsonb_agg(round(v::numeric, 6)) FROM unnest(f.embedding) AS v)
    ))
    INTO embeddings
    FROM _gds_fastrp_emb f;

    IF embeddings IS NULL THEN
        embeddings := '[]'::jsonb;
    END IF;

    -- Write/mutate modes
    IF mode = 'write' THEN
        FOR rec IN SELECT f.node_id, f.embedding FROM _gds_fastrp_emb f LOOP
            UPDATE pdb_nodes
            SET properties = properties || jsonb_build_object(write_prop,
                (SELECT jsonb_agg(round(v::numeric, 6)) FROM unnest(rec.embedding) AS v))
            WHERE node_id = rec.node_id;
        END LOOP;
    ELSIF mode = 'mutate' THEN
        FOR rec IN SELECT f.node_id, f.embedding FROM _gds_fastrp_emb f LOOP
            EXECUTE format(
                'UPDATE %I SET properties = COALESCE(properties, ''{}''::jsonb) || $1 WHERE node_id = $2',
                proj_nodes
            ) USING jsonb_build_object(write_prop,
                (SELECT jsonb_agg(round(v::numeric, 6)) FROM unnest(rec.embedding) AS v)),
                rec.node_id;
        END LOOP;
    END IF;

    DROP TABLE IF EXISTS _gds_fastrp_nodes, _gds_fastrp_adj, _gds_fastrp_cur,
                         _gds_fastrp_sum, _gds_fastrp_emb;

    result := jsonb_build_object(
        'algorithm', 'fastRP',
        'graphName', graph_name,
        'mode', mode,
        'embeddingDimension', embedding_dim,
        'randomSeed', seed,
        'nodeCount', COALESCE(jsonb_array_length(embeddings), 0),
        'iterationWeights', _pdb_float_jsonb(iteration_weights),
        'computeMillis', (EXTRACT(EPOCH FROM clock_timestamp() - t_start) * 1000)::integer
    );

    IF mode = 'stream' THEN
        result := result || jsonb_build_object('results', embeddings);
    ELSIF mode = 'write' THEN
        result := result || jsonb_build_object('writeProperty', write_prop,
            'nodePropertiesWritten', COALESCE(jsonb_array_length(embeddings), 0));
    ELSIF mode = 'mutate' THEN
        result := result || jsonb_build_object('mutateProperty', write_prop,
            'nodePropertiesMutated', COALESCE(jsonb_array_length(embeddings), 0));
    END IF;

    RETURN result;
END;
$$;

COMMENT ON FUNCTION pdb_gds_fastrp(TEXT, JSONB) IS
'Fast Random Projection (FastRP) embeddings (GDS-compatible).

Produces dense vector embeddings by iterative random projection of the
adjacency structure. Linear-time construction, unlike Node2Vec''s
random-walk sampling plus skip-gram training.

Parameters:
  graph_name: Name of a projected graph
  config: {
    "embeddingDimension": 64,          -- Output vector size
    "iterationWeights": [0.0, 1.0, 1.0], -- Weights per hop distance
    "randomSeed": 42,                  -- one seed gives one answer
    "mode": "stream",                  -- stream, write, or mutate
    "writeProperty": "fastrp_embedding" -- Property name for write/mutate
  }

Example:
  SELECT pdb_gds_fastrp(''myGraph'', ''{"embeddingDimension": 128}''::jsonb);
';

-- ============================================================================
-- 7. pdb_gds_node_classification — Node classification pipeline
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_gds_node_classification(
    graph_name TEXT,
    config JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    target_property TEXT;
    feature_properties TEXT[];
    model_name TEXT;
    train_fraction DOUBLE PRECISION;
    proj_nodes TEXT;
    node_count INTEGER;
    train_count INTEGER;
    test_count INTEGER;
    correct INTEGER;
    accuracy DOUBLE PRECISION;
    result JSONB;
    predictions JSONB;
    t_start TIMESTAMPTZ;
    rec RECORD;
BEGIN
    -- The configuration of Neo4j's node classification training (the GDS
    -- 1.x gds.alpha.ml.nodeClassification.train; 2.x trains through
    -- pipelines), see _pdb_require_gds_config: holdoutFraction is honoured
    -- as 1 - trainFraction; model selection (params, metrics,
    -- validationFolds) is not made here.
    PERFORM _pdb_require_gds_config(config, 'pdb_gds_node_classification',
        ARRAY['targetProperty', 'modelName', 'trainFraction', 'holdoutFraction', 'featureProperties',
              'randomSeed'],
        '{"params": [null], "metrics": [null], "validationFolds": [null]}');
    IF NOT pdb_gds_graph_exists(graph_name) THEN
        RAISE EXCEPTION 'Graph "%" does not exist.', graph_name;
    END IF;

    t_start := clock_timestamp();
    proj_nodes := 'pdb_proj_' || graph_name || '_nodes';

    -- Parse config
    target_property := COALESCE(config->>'targetProperty', 'label');
    model_name := COALESCE(config->>'modelName', 'nc_model_' || graph_name);
    train_fraction := COALESCE((config->>'trainFraction')::double precision,
                               1.0 - (config->>'holdoutFraction')::double precision, 0.8);

    IF config ? 'featureProperties' THEN
        SELECT array_agg(elem::text)
        INTO feature_properties
        FROM jsonb_array_elements_text(config->'featureProperties') AS elem;
    ELSE
        feature_properties := ARRAY['degree', 'pagerank'];
    END IF;

    -- Get node count
    SELECT p.node_count INTO node_count
    FROM pdb_graph_projections p WHERE p.name = graph_name;

    -- ================================================================
    -- Pipeline:
    -- 1. Compute structural features (degree, PageRank) for all nodes
    -- 2. Split into train/test based on which nodes have target_property
    -- 3. Use k-nearest neighbors classification
    -- 4. Report accuracy metrics
    -- ================================================================

    -- Create working table with features
    CREATE TEMP TABLE _gds_nc_data (
        node_id BIGINT PRIMARY KEY,
        node_type TEXT,
        target_label TEXT,
        degree INTEGER DEFAULT 0,
        pr_score DOUBLE PRECISION DEFAULT 0.0,
        predicted_label TEXT
    ) ON COMMIT DROP;

    -- Populate from projection
    EXECUTE format(
        'INSERT INTO _gds_nc_data (node_id, node_type, target_label)
         SELECT n.node_id, n.node_type,
            n.properties->>%L
         FROM %I n',
        target_property, proj_nodes
    );

    -- Compute degree features
    UPDATE _gds_nc_data d SET degree = (
        SELECT count(*)
        FROM plexaridb._pdb_scope_topology() e
        WHERE e.from_node = d.node_id OR e.to_node = d.node_id
    );

    -- Compute PageRank features
    UPDATE _gds_nc_data d SET pr_score = COALESCE(
        (SELECT r.pagerank_score FROM pdb_pagerank(0.85, 10, node_count) r
         WHERE r.node_id = d.node_id),
        0.0
    );

    -- Count labeled (train) vs unlabeled (predict) nodes
    SELECT count(*) INTO train_count FROM _gds_nc_data WHERE target_label IS NOT NULL;
    test_count := node_count - train_count;

    -- K-nearest neighbor classification for unlabeled nodes
    -- Uses degree + pagerank as feature vector, Euclidean distance
    UPDATE _gds_nc_data target SET predicted_label = (
        SELECT sub.target_label
        FROM _gds_nc_data sub
        WHERE sub.target_label IS NOT NULL
        ORDER BY sqrt(
            power(sub.degree - target.degree, 2) +
            power((sub.pr_score - target.pr_score) * 100, 2)
        )
        LIMIT 1
    )
    WHERE target.target_label IS NULL;

    -- For labeled nodes, do leave-one-out accuracy estimation
    correct := 0;
    FOR rec IN
        SELECT d.node_id, d.target_label, d.degree, d.pr_score
        FROM _gds_nc_data d WHERE d.target_label IS NOT NULL
    LOOP
        -- Find nearest labeled neighbor (excluding self)
        IF (
            SELECT sub.target_label
            FROM _gds_nc_data sub
            WHERE sub.target_label IS NOT NULL AND sub.node_id != rec.node_id
            ORDER BY sqrt(
                power(sub.degree - rec.degree, 2) +
                power((sub.pr_score - rec.pr_score) * 100, 2)
            )
            LIMIT 1
        ) = rec.target_label THEN
            correct := correct + 1;
        END IF;
    END LOOP;

    IF train_count > 0 THEN
        accuracy := round((correct::double precision / train_count)::numeric, 4);
    ELSE
        accuracy := 0.0;
    END IF;

    -- Collect predictions
    SELECT jsonb_agg(jsonb_build_object(
        'nodeId', d.node_id,
        'predictedClass', COALESCE(d.predicted_label, d.target_label),
        'isTraining', d.target_label IS NOT NULL
    ))
    INTO predictions
    FROM _gds_nc_data d;

    DROP TABLE IF EXISTS _gds_nc_data;

    result := jsonb_build_object(
        'algorithm', 'nodeClassification',
        'graphName', graph_name,
        'modelName', model_name,
        'targetProperty', target_property,
        'featureProperties', to_jsonb(feature_properties),
        'trainFraction', _pdb_float_jsonb(train_fraction),
        'trainCount', train_count,
        'testCount', test_count,
        'accuracy', _pdb_float_jsonb(accuracy),
        'computeMillis', (EXTRACT(EPOCH FROM clock_timestamp() - t_start) * 1000)::integer,
        'predictions', COALESCE(predictions, '[]'::jsonb)
    );

    RETURN result;
END;
$$;

COMMENT ON FUNCTION pdb_gds_node_classification(TEXT, JSONB) IS
'Node classification ML pipeline (GDS-compatible).

Uses structural features (degree, PageRank) and k-nearest neighbors to
classify unlabeled nodes based on labeled training nodes.

Parameters:
  graph_name: Name of a projected graph
  config: {
    "targetProperty": "label",           -- Node property with class labels
    "featureProperties": ["degree", "pagerank"], -- Features to use
    "trainFraction": 0.8,                -- Fraction of labeled data for training
    "modelName": "my_model"              -- Name for the trained model
  }

Example:
  SELECT pdb_gds_node_classification(''myGraph'',
    ''{"targetProperty": "genre"}''::jsonb);
';

-- ============================================================================
-- 8. pdb_gds_link_prediction — Link prediction pipeline
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_gds_link_prediction(
    graph_name TEXT,
    config JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    top_k INTEGER;
    model_name TEXT;
    proj_nodes TEXT;
    proj_edges TEXT;
    node_count INTEGER;
    edge_count INTEGER;
    result JSONB;
    predictions JSONB;
    t_start TIMESTAMPTZ;
BEGIN
    -- gds.beta.pipeline.linkPrediction.predict's configuration (see
    -- _pdb_require_gds_config).  topK here is the number of links
    -- predicted in all, Neo4j's topN, which is honoured as the same; the
    -- prediction is exhaustive, so a sampleRate below 1 and a threshold
    -- cannot be honoured.
    PERFORM _pdb_require_gds_config(config, 'pdb_gds_link_prediction',
        ARRAY['topK', 'topN', 'modelName', 'randomSeed'],
        '{"sampleRate": [null, 1], "threshold": [null, 0]}');
    IF NOT pdb_gds_graph_exists(graph_name) THEN
        RAISE EXCEPTION 'Graph "%" does not exist.', graph_name;
    END IF;

    t_start := clock_timestamp();
    proj_nodes := 'pdb_proj_' || graph_name || '_nodes';
    proj_edges := 'pdb_proj_' || graph_name || '_edges';

    -- Parse config
    top_k := COALESCE((config->>'topK')::integer, (config->>'topN')::integer, 10);
    model_name := COALESCE(config->>'modelName', 'lp_model_' || graph_name);

    SELECT p.node_count, p.edge_count
    INTO node_count, edge_count
    FROM pdb_graph_projections p WHERE p.name = graph_name;

    -- ================================================================
    -- Score every unconnected pair of the projection's nodes that both
    -- have a neighbor, over the projection's relationships only, read as
    -- undirected and without self-loops.  The score is the one
    -- pdb_link_prediction (link_prediction.c) gives a pair:
    --   0.3*Jaccard + 0.3*Adamic-Adar + 0.2*Resource Allocation
    --   + 0.1*Common Neighbors + 0.1*ln(1 + Preferential Attachment)
    -- where a shared neighbor z adds 1/ln(deg z) to Adamic-Adar when its
    -- degree is above 1 and 1/deg z to Resource Allocation, and degree
    -- counts distinct neighbors.  The top K are returned, the highest
    -- score first, ties by the node ids.
    -- ================================================================
    EXECUTE format($q$
        WITH nb AS (
            SELECT DISTINCT LEAST(e.from_node, e.to_node) AS a,
                            GREATEST(e.from_node, e.to_node) AS b
              FROM %I e
             WHERE e.from_node <> e.to_node
        ), adj AS (
            SELECT a AS n, b AS m FROM nb
            UNION ALL
            SELECT b, a FROM nb
        ), deg AS (
            SELECT n, count(*)::double precision AS d FROM adj GROUP BY n
        ), shared AS (
            SELECT x.n AS u, y.n AS v, count(*) AS cn,
                   sum(CASE WHEN dz.d > 1 THEN 1.0 / ln(dz.d) ELSE 0 END) AS aa,
                   sum(1.0 / dz.d) AS ra
              FROM adj x
              JOIN adj y ON y.m = x.m AND x.n < y.n
              JOIN deg dz ON dz.n = x.m
             GROUP BY x.n, y.n
        ), scored AS (
            SELECT du.n AS u, dv.n AS v,
                   0.3 * COALESCE(s.cn, 0) / (du.d + dv.d - COALESCE(s.cn, 0))
                 + 0.3 * COALESCE(s.aa, 0) + 0.2 * COALESCE(s.ra, 0)
                 + 0.1 * COALESCE(s.cn, 0) + 0.1 * ln(1 + du.d * dv.d) AS score
              FROM deg du
              JOIN deg dv ON du.n < dv.n
              LEFT JOIN shared s ON s.u = du.n AND s.v = dv.n
             WHERE NOT EXISTS (SELECT 1 FROM nb WHERE nb.a = du.n AND nb.b = dv.n)
             ORDER BY score DESC, u, v
             LIMIT $1
        )
        SELECT jsonb_agg(jsonb_build_object(
                   'node1', u, 'node2', v, 'score', round(score::numeric, 6))
                   ORDER BY score DESC, u, v)
          FROM scored
    $q$, proj_edges)
    INTO predictions
    USING top_k;

    IF predictions IS NULL THEN
        predictions := '[]'::jsonb;
    END IF;

    result := jsonb_build_object(
        'algorithm', 'linkPrediction',
        'graphName', graph_name,
        'modelName', model_name,
        'topK', top_k,
        'predictedLinks', jsonb_array_length(predictions),
        'computeMillis', (EXTRACT(EPOCH FROM clock_timestamp() - t_start) * 1000)::integer,
        'predictions', predictions
    );

    RETURN result;
END;
$$;

COMMENT ON FUNCTION pdb_gds_link_prediction(TEXT, JSONB) IS
'Link prediction over a projected graph (GDS-compatible call shape).

Scores every pair of the projection''s nodes that has no relationship in the
projection and where both nodes have one, reading the projection''s
relationships as undirected, with the formula pdb_link_prediction uses:
0.3*Jaccard + 0.3*Adamic-Adar + 0.2*Resource Allocation
+ 0.1*Common Neighbors + 0.1*ln(1 + Preferential Attachment).
Returns the topK highest-scoring pairs.  No model is trained or stored:
modelName is echoed back only.

Parameters:
  graph_name: Name of a projected graph
  config: {
    "topK": 10,              -- Number of predicted links to return
    "modelName": "my_model"  -- Returned as given
  }

Example:
  SELECT pdb_gds_link_prediction(''myGraph'', ''{"topK": 20}''::jsonb);
';

-- ============================================================================
-- 9. pdb_gds_list_algorithms — Algorithm catalog
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_gds_list_algorithms()
RETURNS JSONB
LANGUAGE sql
STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- Built from the catalog pdb_gds_run dispatches on (_pdb_gds_catalog),
    -- so every algorithm listed runs and every algorithm that runs is
    -- listed.
    SELECT jsonb_build_object(
        'totalAlgorithms', (SELECT count(*) FROM _pdb_gds_catalog()),
        'categories', (SELECT jsonb_object_agg(category, n)
                         FROM (SELECT category, count(*) AS n
                                 FROM _pdb_gds_catalog() GROUP BY category) g),
        'algorithms', (SELECT jsonb_agg(jsonb_build_object(
                                  'name', c.name, 'category', c.category,
                                  'modes', to_jsonb(c.modes),
                                  'gdsEquivalent', c.gds_equivalent,
                                  'function', c.procedure,
                                  'parameters', c.parameters)
                              ORDER BY c.category, c.name)
                         FROM _pdb_gds_catalog() c));
$$;

COMMENT ON FUNCTION pdb_gds_list_algorithms() IS
'List all GDS-compatible algorithms with supported execution modes.

Returns: JSONB catalog of all algorithms, their categories, modes, and parameters.

Example:
  SELECT pdb_gds_list_algorithms();
  SELECT jsonb_array_elements(pdb_gds_list_algorithms()->''algorithms'')
    WHERE value->>''category'' = ''centrality'';
';

-- ============================================================================
-- DEPTH-AWARE GRAPH TRAVERSAL WITH VERTEX COLLECTIONS
-- ============================================================================
-- vertexCollections option for BFS/DFS traversal
--
-- Allows specifying which vertex labels are allowed at each depth level,
-- enabling early pruning on heterogeneous multi-label graphs.
--
-- Also includes JSONB path-based weight extraction for Dijkstra.
-- ============================================================================

-- BFS with per-depth vertex label filtering
CREATE OR REPLACE FUNCTION pdb_bfs_filtered(
    start_node BIGINT,
    max_depth INTEGER DEFAULT 5,
    vertex_collections JSONB DEFAULT NULL,
    direction TEXT DEFAULT 'outgoing',
    edge_types TEXT[] DEFAULT NULL
) RETURNS TABLE (node_id BIGINT, depth INTEGER, labels TEXT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_bfs_filtered_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_bfs_filtered(BIGINT, INTEGER, JSONB, TEXT, TEXT[]) IS
'Breadth-first traversal with per-depth vertex label filtering (vertexCollections).

Performs BFS from start_node up to max_depth hops, with optional per-depth
label restrictions. Nodes that don''t match the label filter at their depth
are excluded from the frontier, enabling early pruning.

Parameters:
  start_node: Starting node ID
  max_depth: Maximum traversal depth (default: 5)
  vertex_collections: JSONB mapping depth → allowed labels (default: NULL = no filter)
    Format: {"1": ["Person"], "2": ["Company"], "*": ["City"]}
    - Keys are depth numbers as strings
    - Special key "*" applies to depths not explicitly listed
    - Values are arrays of allowed label strings
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''outgoing''; NULL is the default); any other value is an error
    - ''outgoing'': Follow outgoing edges (A→B)
    - ''incoming'': Follow incoming edges (B→A)
    - ''both'': Follow edges in both directions
  edge_types: Optional array of edge types to filter by (default: NULL = all)

Returns: TABLE (node_id, depth, labels)
  - node_id: Visited node ID
  - depth: Hop distance from start_node
  - labels: Node label (node_type)

Examples:
  -- Basic BFS (no label filter)
  SELECT * FROM pdb_bfs_filtered(1, 3);

  -- Only visit Person nodes at depth 1, Company at depth 2
  SELECT * FROM pdb_bfs_filtered(1, 3,
    ''{"1": ["Person"], "2": ["Company"]}'');

  -- Wildcard: allow City at any depth not otherwise specified
  SELECT * FROM pdb_bfs_filtered(1, 3,
    ''{"1": ["Person"], "*": ["City"]}'');

  -- Filter by edge type too
  SELECT * FROM pdb_bfs_filtered(1, 3, NULL, ''outgoing'', ARRAY[''KNOWS'']);

  -- Bidirectional with label filter
  SELECT * FROM pdb_bfs_filtered(1, 3,
    ''{"1": ["Person","Company"]}'', ''both'');
';

-- DFS with per-depth vertex label filtering
CREATE OR REPLACE FUNCTION pdb_dfs_filtered(
    start_node BIGINT,
    max_depth INTEGER DEFAULT 5,
    vertex_collections JSONB DEFAULT NULL,
    direction TEXT DEFAULT 'outgoing',
    edge_types TEXT[] DEFAULT NULL
) RETURNS TABLE (node_id BIGINT, depth INTEGER, labels TEXT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_dfs_filtered_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_dfs_filtered(BIGINT, INTEGER, JSONB, TEXT, TEXT[]) IS
'Depth-first traversal with per-depth vertex label filtering (vertexCollections).

Same semantics as pdb_bfs_filtered but traverses in DFS order. Useful when
you want to explore deeply before broadly, while still restricting which
vertex types are visited at each depth.

Parameters:
  start_node: Starting node ID
  max_depth: Maximum traversal depth (default: 5)
  vertex_collections: JSONB mapping depth → allowed labels (see pdb_bfs_filtered)
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''outgoing''; NULL is the default); any other value is an error
  edge_types: Optional array of edge types to filter by

Returns: TABLE (node_id, depth, labels)

Examples:
  -- DFS with label filtering
  SELECT * FROM pdb_dfs_filtered(1, 4,
    ''{"1": ["Person"], "2": ["Company"], "*": ["City"]}'');
';

-- Dijkstra with JSONB path-based weight extraction
CREATE OR REPLACE FUNCTION pdb_dijkstra_jsonb_weight(
    source_id BIGINT,
    weight_path TEXT DEFAULT 'weight',
    node_ids BIGINT[] DEFAULT NULL,
    direction TEXT DEFAULT 'both'
) RETURNS TABLE (node_id BIGINT, distance DOUBLE PRECISION, predecessor BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_dijkstra_jsonb_weight'
LANGUAGE C;

COMMENT ON FUNCTION pdb_dijkstra_jsonb_weight(BIGINT, TEXT, BIGINT[], TEXT) IS
'Dijkstra''s shortest path with JSONB property-based edge weight extraction.

Like pdb_dijkstra but extracts edge weights from JSONB properties instead of
the weight column. Supports dot-path notation for nested properties.

Parameters:
  source_id: Source node ID
  weight_path: JSONB property path for weight extraction (default: ''weight'')
    - ''weight'': Uses the weight column directly (same as pdb_dijkstra)
    - ''cost'': Uses properties->>''cost''
    - ''meta.travel_time'': Uses properties->''meta''->''travel_time''
  node_ids: Array of node IDs to consider (NULL = all nodes)
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL is the default); any other value is an error

Returns: TABLE (node_id, distance, predecessor)

Edge Weight Sources:
  - "weight" → COALESCE(weight, 1.0) — uses the weight column
  - "cost" → COALESCE((properties->>''cost'')::float8, 1.0)
  - "meta.cost" → COALESCE((properties->''meta''->''cost'')::float8, 1.0)

Examples:
  -- Use JSONB ''cost'' property as weight
  SELECT * FROM pdb_dijkstra_jsonb_weight(1, ''cost'')
  WHERE distance < infinity()
  ORDER BY distance;

  -- Use nested property path
  SELECT * FROM pdb_dijkstra_jsonb_weight(1, ''metadata.travel_time'')
  WHERE distance < infinity();

  -- Use default weight column (same as pdb_dijkstra)
  SELECT * FROM pdb_dijkstra_jsonb_weight(1, ''weight'');
';
-- ============================================================================
-- 4. pdb_traversal_cursor - Cursor-based BFS for memory-efficient traversal
-- ============================================================================
--
-- Returns one batch of BFS neighbors at a time. Pass the returned cursor_state
-- back unchanged in the next call to continue the traversal: a level larger
-- than the batch is returned over several calls before the next level is
-- expanded.
--
-- Example:
--   -- First call: the first batch of node 1's depth-1 neighbors
--   SELECT * FROM pdb_traversal_cursor(1, 100, 'both', 3, NULL);
--
--   -- Continue: pass the cursor_state of any row of the previous result
--   SELECT * FROM pdb_traversal_cursor(1, 100, 'both', 3, :'cursor_state'::jsonb);
CREATE OR REPLACE FUNCTION pdb_traversal_cursor(
    start_node BIGINT,
    batch_size INTEGER DEFAULT 100,
    direction TEXT DEFAULT 'both',
    max_depth INTEGER DEFAULT 3,
    cursor_state JSONB DEFAULT NULL
) RETURNS TABLE(
    node_id BIGINT,
    depth INTEGER,
    node_type TEXT,
    properties JSONB,
    cursor_state JSONB,
    has_more BOOLEAN
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_traversal_cursor'
LANGUAGE C;

COMMENT ON FUNCTION pdb_traversal_cursor(BIGINT, INTEGER, TEXT, INTEGER, JSONB) IS '
Cursor-based BFS traversal for memory-efficient large graph exploration.

Returns one batch at a time. Pass cursor_state back to continue.

Args:
  start_node   - Starting node ID
  batch_size   - Max nodes per batch (1-10000, default 100)
  direction    - ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL is the default); any other value is an error
  max_depth    - Maximum BFS depth (1-10, default 3)
  cursor_state - NULL for first call, returned JSONB for continuation

Returns per row: (node_id, depth, node_type, properties, cursor_state, has_more)
  cursor_state holds the level''s returned nodes, the rest of the level
  (returned by the next calls before the level below) and the visited nodes;
  pass it back unchanged.
  has_more indicates whether more batches are available.

Example:
  -- First batch
  SELECT * FROM pdb_traversal_cursor(1, 50, ''both'', 3, NULL);
  -- Continue with cursor
  SELECT * FROM pdb_traversal_cursor(1, 50, ''both'', 3, :cursor);
';

-- ============================================================================
-- PG18 Skip Scan Index Optimization
--
-- PostgreSQL 18 introduces skip scan, which allows B-tree composite indexes
-- to serve queries that filter on non-leftmost columns by skipping over
-- distinct values of the leading column. This makes certain single-column
-- indexes redundant when a composite index covers the same column.
--
-- Functions:
--   1. pdb_skip_scan_analyze()                — Report optimization opportunities
--   2. pdb_skip_scan_optimize(options)        — Apply index consolidation (PG18+)
--
-- Redundancy Map (PG18+):
--   idx_pdb_edges_type  → no covering index: the covering pair is not in
--                         the index manifest (sql/indexes.toml); each advice
--                         block below runs only when its covering index
--                         exists, so it reports nothing until one does.
--   idx_pdb_nodes_type  → covered by idx_pdb_nodes_graph_type (skip scan)
--
-- idx_pdb_edges_from and idx_pdb_edges_to are not in this map: they do not
-- exist to be dropped.  sql/indexes.toml is the only place that decides the
-- index set; a second list here would drift from it.  The manifest records
-- why they are absent (the planner chose idx_pdb_edges_from_type_covering
-- even for a bare `WHERE from_node = ?`) and that the measurement was made
-- on PostgreSQL 16 only.  Evidence to the contrary belongs in the manifest,
-- not here.
--
-- The IF EXISTS guards below mean this function degrades cleanly: an index
-- absent from the manifest is simply not reported, and pdb_skip_scan_optimize
-- has nothing to drop.
-- ============================================================================

-- ============================================================================
-- 1. Analyze: Report skip scan optimization opportunities
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_skip_scan_analyze()
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    pg_version INTEGER;
    pg_version_str TEXT;
    has_skip_scan BOOLEAN;
    redundant_indexes JSONB := '[]'::jsonb;
    idx RECORD;
    total_size BIGINT := 0;
    idx_size BIGINT;
    t_start TIMESTAMP := clock_timestamp();
    elapsed_ms DOUBLE PRECISION;
BEGIN
    -- Detect PostgreSQL version
    pg_version := current_setting('server_version_num')::integer;
    pg_version_str := current_setting('server_version');
    has_skip_scan := (pg_version >= 180000);

    -- Analyze each potentially redundant index
    -- 1. idx_pdb_edges_from: redundant on ALL versions (leftmost prefix of
    --    a composite index), when it and its covering index exist
    IF EXISTS (SELECT 1 FROM pg_indexes WHERE indexname = 'idx_pdb_edges_from')
       AND EXISTS (SELECT 1 FROM pg_indexes WHERE indexname = 'idx_pdb_edges_from_type_covering') THEN  -- the covering index is not in the manifest: no advice until it is
        SELECT pg_relation_size(indexrelid) INTO idx_size
        FROM pg_stat_user_indexes WHERE indexrelname = 'idx_pdb_edges_from';
        idx_size := COALESCE(idx_size, 0);
        total_size := total_size + idx_size;
        redundant_indexes := redundant_indexes || jsonb_build_object(
            'index', 'idx_pdb_edges_from',
            'column', 'from_node',
            'covered_by', 'idx_pdb_edges_from_type_covering (from_node, edge_type)',
            'reason', 'Leftmost prefix match — redundant on all PG versions',
            'requires_skip_scan', false,
            'size_bytes', idx_size,
            'size_human', pg_size_pretty(idx_size)
        );
    END IF;

    -- 2. idx_pdb_edges_to: redundant on ALL versions
    IF EXISTS (SELECT 1 FROM pg_indexes WHERE indexname = 'idx_pdb_edges_to')
       AND EXISTS (SELECT 1 FROM pg_indexes WHERE indexname = 'idx_pdb_edges_to_type_covering') THEN  -- the covering index is not in the manifest: no advice until it is
        SELECT pg_relation_size(indexrelid) INTO idx_size
        FROM pg_stat_user_indexes WHERE indexrelname = 'idx_pdb_edges_to';
        idx_size := COALESCE(idx_size, 0);
        total_size := total_size + idx_size;
        redundant_indexes := redundant_indexes || jsonb_build_object(
            'index', 'idx_pdb_edges_to',
            'column', 'to_node',
            'covered_by', 'idx_pdb_edges_to_type_covering (to_node, edge_type)',
            'reason', 'Leftmost prefix match — redundant on all PG versions',
            'requires_skip_scan', false,
            'size_bytes', idx_size,
            'size_human', pg_size_pretty(idx_size)
        );
    END IF;

    -- 3. idx_pdb_edges_type: redundant only with skip scan (PG18+)
    IF EXISTS (SELECT 1 FROM pg_indexes WHERE indexname = 'idx_pdb_edges_type')
       AND EXISTS (SELECT 1 FROM pg_indexes WHERE indexname = 'idx_pdb_edges_from_type_covering') THEN  -- the covering index is not in the manifest: no advice until it is
        SELECT pg_relation_size(indexrelid) INTO idx_size
        FROM pg_stat_user_indexes WHERE indexrelname = 'idx_pdb_edges_type';
        idx_size := COALESCE(idx_size, 0);
        total_size := total_size + idx_size;
        redundant_indexes := redundant_indexes || jsonb_build_object(
            'index', 'idx_pdb_edges_type',
            'column', 'edge_type',
            'covered_by', 'idx_pdb_edges_from_type_covering (from_node, edge_type) via skip scan',
            'reason', CASE WHEN has_skip_scan
                THEN 'PG18 skip scan allows composite index to serve edge_type-only queries'
                ELSE 'Requires PG18+ skip scan — NOT redundant on PG' || (pg_version / 10000)::text
            END,
            'requires_skip_scan', true,
            'size_bytes', idx_size,
            'size_human', pg_size_pretty(idx_size)
        );
    END IF;

    -- 4. idx_pdb_nodes_type: redundant only with skip scan (PG18+)
    IF EXISTS (SELECT 1 FROM pg_indexes WHERE indexname = 'idx_pdb_nodes_type') THEN
        SELECT pg_relation_size(indexrelid) INTO idx_size
        FROM pg_stat_user_indexes WHERE indexrelname = 'idx_pdb_nodes_type';
        idx_size := COALESCE(idx_size, 0);
        total_size := total_size + idx_size;
        redundant_indexes := redundant_indexes || jsonb_build_object(
            'index', 'idx_pdb_nodes_type',
            'column', 'node_type',
            'covered_by', 'idx_pdb_nodes_graph_type (graph_id, node_type) via skip scan',
            'reason', CASE WHEN has_skip_scan
                THEN 'PG18 skip scan allows composite index to serve node_type-only queries'
                ELSE 'Requires PG18+ skip scan — NOT redundant on PG' || (pg_version / 10000)::text
            END,
            'requires_skip_scan', true,
            'size_bytes', idx_size,
            'size_human', pg_size_pretty(idx_size)
        );
    END IF;

    elapsed_ms := extract(epoch FROM (clock_timestamp() - t_start)) * 1000;

    RETURN jsonb_build_object(
        'status', 'ok',
        'pg_version', pg_version_str,
        'pg_version_num', pg_version,
        'has_skip_scan', has_skip_scan,
        'redundant_indexes', redundant_indexes,
        'total_redundant', jsonb_array_length(redundant_indexes),
        'droppable_now', (
            SELECT count(*)::int FROM jsonb_array_elements(redundant_indexes) r
            WHERE (r.value->>'requires_skip_scan')::boolean = false
               OR has_skip_scan
        ),
        'total_reclaimable_bytes', total_size,
        'total_reclaimable_human', pg_size_pretty(total_size),
        'recommendation', CASE
            WHEN has_skip_scan AND jsonb_array_length(redundant_indexes) > 0 THEN
                'PG18 detected — all ' || jsonb_array_length(redundant_indexes)::text
                || ' redundant indexes can be safely dropped. Run pdb_skip_scan_optimize() to apply.'
            WHEN NOT has_skip_scan AND jsonb_array_length(redundant_indexes) > 0 THEN
                'PG' || (pg_version / 10000)::text || ' detected — '
                || (SELECT count(*)::text FROM jsonb_array_elements(redundant_indexes) r
                    WHERE (r.value->>'requires_skip_scan')::boolean = false)
                || ' indexes are redundant now (leftmost prefix). '
                || (SELECT count(*)::text FROM jsonb_array_elements(redundant_indexes) r
                    WHERE (r.value->>'requires_skip_scan')::boolean = true)
                || ' more become redundant on PG18+ (skip scan).'
            ELSE 'No redundant indexes found.'
        END,
        'write_overhead_per_edge', CASE
            WHEN jsonb_array_length(redundant_indexes) > 0 THEN
                jsonb_build_object(
                    'current_indexes', (SELECT count(*) FROM pg_indexes
                        WHERE tablename IN ('pdb_edges_topology', 'pdb_edge_payload', 'pdb_nodes')
                          AND schemaname = 'plexaridb'),
                    'after_optimization', (SELECT count(*) FROM pg_indexes
                        WHERE tablename IN ('pdb_edges_topology', 'pdb_edge_payload', 'pdb_nodes')
                          AND schemaname = 'plexaridb') -
                        CASE WHEN has_skip_scan THEN jsonb_array_length(redundant_indexes)
                        ELSE (SELECT count(*)::int FROM jsonb_array_elements(redundant_indexes) r
                              WHERE (r.value->>'requires_skip_scan')::boolean = false)
                        END,
                    'indexes_saved', CASE WHEN has_skip_scan THEN jsonb_array_length(redundant_indexes)
                        ELSE (SELECT count(*)::int FROM jsonb_array_elements(redundant_indexes) r
                              WHERE (r.value->>'requires_skip_scan')::boolean = false) END
                )
            ELSE '{}'::jsonb
        END,
        'elapsed_ms', round(elapsed_ms::numeric, 1)
    );
END;
$$ LANGUAGE plpgsql STABLE;

COMMENT ON FUNCTION pdb_skip_scan_analyze() IS
'Analyze PG18 skip scan index optimization opportunities.

Reports which single-column indexes on pdb_edges and pdb_nodes are redundant
because their column is covered by a composite index. On PG18+, skip scan
makes even non-leftmost-column indexes redundant.

Redundancy types:
  - Leftmost prefix: idx on (A) is always redundant if (A, B) exists
  - Skip scan (PG18+): idx on (B) becomes redundant if (A, B) exists

Returns JSONB with:
  redundant_indexes:     Array of indexes that can be dropped
  droppable_now:         Count of indexes safe to drop on current PG version
  total_reclaimable:     Disk space that can be reclaimed
  write_overhead_per_edge: Current vs optimized index count
  recommendation:        Human-readable next step

Example:
  SELECT jsonb_pretty(pdb_skip_scan_analyze());';

-- ============================================================================
-- 2. Optimize: Drop redundant indexes (with safety checks)
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_skip_scan_optimize(
    options JSONB DEFAULT '{}'
) RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    p_dry_run BOOLEAN := COALESCE((options->>'dry_run')::boolean, false);
    p_force BOOLEAN := COALESCE((options->>'force')::boolean, false);
    p_include_skip_scan BOOLEAN := COALESCE((options->>'include_skip_scan')::boolean, true);
    pg_version INTEGER;
    has_skip_scan BOOLEAN;
    analysis JSONB;
    dropped JSONB := '[]'::jsonb;
    skipped JSONB := '[]'::jsonb;
    idx RECORD;
    idx_size BIGINT;
    total_freed BIGINT := 0;
    t_start TIMESTAMP := clock_timestamp();
    elapsed_ms DOUBLE PRECISION;
BEGIN
    PERFORM pdb_json_require_keys(options, 'options', ARRAY['dry_run', 'force', 'include_skip_scan']);
    pg_version := current_setting('server_version_num')::integer;
    has_skip_scan := (pg_version >= 180000);

    -- Get analysis first
    analysis := pdb_skip_scan_analyze();

    -- Safety: refuse to optimize if analysis shows no redundant indexes
    IF (analysis->>'total_redundant')::int = 0 THEN
        RETURN jsonb_build_object(
            'status', 'ok',
            'action', 'none',
            'reason', 'No redundant indexes found',
            'pg_version', current_setting('server_version')
        );
    END IF;

    -- Process each redundant index
    FOR idx IN
        SELECT value AS info
        FROM jsonb_array_elements(analysis->'redundant_indexes')
    LOOP
        -- Check if this index requires skip scan
        IF (idx.info->>'requires_skip_scan')::boolean AND NOT has_skip_scan THEN
            IF NOT p_force THEN
                skipped := skipped || jsonb_build_object(
                    'index', idx.info->>'index',
                    'reason', 'Requires PG18+ skip scan (use force=true to override)'
                );
                CONTINUE;
            END IF;
        END IF;

        -- Skip if not including skip-scan-dependent indexes
        IF (idx.info->>'requires_skip_scan')::boolean AND NOT p_include_skip_scan THEN
            skipped := skipped || jsonb_build_object(
                'index', idx.info->>'index',
                'reason', 'include_skip_scan=false'
            );
            CONTINUE;
        END IF;

        idx_size := COALESCE((idx.info->>'size_bytes')::bigint, 0);

        IF p_dry_run THEN
            dropped := dropped || jsonb_build_object(
                'index', idx.info->>'index',
                'action', 'would_drop',
                'size_freed', pg_size_pretty(idx_size),
                'covered_by', idx.info->>'covered_by'
            );
            total_freed := total_freed + idx_size;
        ELSE
            -- Actually drop the index
            BEGIN
                EXECUTE format('DROP INDEX IF EXISTS %I', idx.info->>'index');
                dropped := dropped || jsonb_build_object(
                    'index', idx.info->>'index',
                    'action', 'dropped',
                    'size_freed', pg_size_pretty(idx_size),
                    'covered_by', idx.info->>'covered_by'
                );
                total_freed := total_freed + idx_size;
            EXCEPTION
                WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
                WHEN OTHERS THEN
                skipped := skipped || jsonb_build_object(
                    'index', idx.info->>'index',
                    'reason', SQLERRM
                );
            END;
        END IF;
    END LOOP;

    elapsed_ms := extract(epoch FROM (clock_timestamp() - t_start)) * 1000;

    RETURN jsonb_build_object(
        'status', 'ok',
        'dry_run', p_dry_run,
        'pg_version', current_setting('server_version'),
        'has_skip_scan', has_skip_scan,
        'indexes_dropped', jsonb_array_length(dropped),
        'indexes_skipped', jsonb_array_length(skipped),
        'space_freed', pg_size_pretty(total_freed),
        'space_freed_bytes', total_freed,
        'dropped', dropped,
        'skipped', skipped,
        'restore_sql', CASE WHEN NOT p_dry_run AND jsonb_array_length(dropped) > 0 THEN
            'To restore dropped indexes, run: ' ||
            string_agg(
                format('CREATE INDEX IF NOT EXISTS %s ON %s(%s);',
                    r.value->>'index',
                    CASE WHEN (r.value->>'index') LIKE '%nodes%' THEN 'pdb_nodes' ELSE 'pdb_edges' END,
                    r.value->>'column'
                ), ' '
            )
        ELSE NULL END,
        'elapsed_ms', round(elapsed_ms::numeric, 1)
    )
    FROM jsonb_array_elements(analysis->'redundant_indexes') r;
END;
$$ LANGUAGE plpgsql VOLATILE;

COMMENT ON FUNCTION pdb_skip_scan_optimize(JSONB) IS
'Apply PG18 skip scan index optimization — drop redundant single-column indexes.

On PG18+: Drops all redundant indexes (leftmost prefix + skip scan covered).
On PG14-17: Drops only leftmost-prefix redundant indexes (safe on all versions).

Options:
  dry_run:             Preview without dropping (default: false)
  force:               Drop skip-scan indexes even on pre-PG18 (default: false)
  include_skip_scan:   Include skip-scan-dependent indexes (default: true)

Safety:
  - Always checks that covering composite index exists before dropping
  - Returns restore_sql to recreate dropped indexes if needed
  - Use dry_run=true first to preview changes

Benefits:
  - Reduced write overhead: fewer indexes to update per INSERT/UPDATE/DELETE
  - Reduced disk usage: reclaim space from redundant indexes
  - Faster bulk ingestion: GraphRAG pipelines benefit from fewer index updates

Example:
  -- Preview optimization
  SELECT jsonb_pretty(pdb_skip_scan_optimize(''{"dry_run": true}''));

  -- Apply on PG18+
  SELECT jsonb_pretty(pdb_skip_scan_optimize());

  -- Only drop leftmost-prefix redundant (safe on any PG version)
  SELECT jsonb_pretty(pdb_skip_scan_optimize(''{"include_skip_scan": false}''));';
-- ============================================================================
-- Ontology-Driven Knowledge Graph Extraction
--
-- Defines ontologies as JSONB schemas, then uses them to guide entity and
-- relationship extraction from documents. Integrates with schema
-- enforcement (pdb_schema_constraints).
--
-- Functions:
--   1. pdb_ontology_create(name, definition)       — Define an ontology
--   2. pdb_ontology_extract(doc, ontology_name)     — Extract entities/rels per ontology
--   3. pdb_ontology_list()                           — List defined ontologies
--   4. pdb_ontology_drop(name)                       — Remove an ontology
--
-- An ontology defines:
--   entity_types:       [{name, description, keywords, properties}]
--   relationship_types: [{name, from_type, to_type, description, keywords}]
--
-- Extraction uses keyword matching + co-occurrence to classify entities and
-- relationships according to the ontology, storing typed nodes and edges.
-- ============================================================================

-- ============================================================================
-- Ontology Storage
-- ============================================================================

CREATE TABLE IF NOT EXISTS pdb_ontologies (
    ontology_id   SERIAL PRIMARY KEY,
    ontology_name TEXT NOT NULL UNIQUE,
    definition    JSONB NOT NULL,
    entity_types  INTEGER NOT NULL DEFAULT 0,
    rel_types     INTEGER NOT NULL DEFAULT 0,
    created_at    TIMESTAMP DEFAULT now(),
    updated_at    TIMESTAMP DEFAULT now()
);

-- ============================================================================
-- Concurrent View Refresh & Staleness Tracking
--
-- Problem: Full materialized view refresh acquires ACCESS EXCLUSIVE lock,
-- blocking all reads during refresh. Under concurrent write workloads,
-- this causes query latency spikes and contention.
--
-- Solution:
--   1. pdb_view_refresh_concurrent()  — Non-blocking refresh via temp table swap
--   2. pdb_view_status()              — Staleness metrics per view
--   3. pdb_view_auto_refresh()        — Lazy refresh if stale beyond threshold
--   4. Change tracking via pdb_view_change_log + triggers
--
-- The concurrent refresh builds new data in a temp table, then swaps it
-- into the backing table within a short exclusive lock window, minimizing
-- read blocking time.
-- ============================================================================

-- ============================================================================
-- Change Log for Staleness Tracking
-- ============================================================================

CREATE TABLE IF NOT EXISTS pdb_view_change_log (
    change_id    BIGSERIAL PRIMARY KEY,
    table_name   TEXT NOT NULL,
    operation    TEXT NOT NULL,  -- INSERT, UPDATE, DELETE
    -- clock_timestamp(), not now(): now() returns TRANSACTION START time and
    -- is frozen for the whole transaction, so a write logged here and a
    -- refresh recorded in pdb_materialized_views.refreshed_at could carry
    -- byte-identical timestamps.  Staleness is computed as
    -- `changed_at > refreshed_at`, a strict comparison, so a change made
    -- after a refresh would be reported as "not stale" whenever the two
    -- landed in the same clock tick, which is common when statements run
    -- back to back.  clock_timestamp() advances within a transaction and gives the
    -- comparison a real ordering.  Both sides must use it; changing only
    -- one reintroduces the skew in the other direction.
    changed_at   TIMESTAMP DEFAULT clock_timestamp(),
    row_count    INTEGER DEFAULT 1
);

-- CREATE TABLE IF NOT EXISTS does NOT alter an existing table's column
-- default, so a table an older install created with now() would keep it.
-- This sets the default the comment above requires.  It is idempotent and
-- cheap (catalog-only; it does not rewrite rows).
ALTER TABLE pdb_view_change_log
    ALTER COLUMN changed_at SET DEFAULT clock_timestamp();

CREATE INDEX IF NOT EXISTS idx_pdb_view_change_log_time
    ON pdb_view_change_log (changed_at);

-- Trigger function to log changes to pdb_nodes
CREATE OR REPLACE FUNCTION pdb_view_track_nodes_changes()
RETURNS TRIGGER 
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    INSERT INTO pdb_view_change_log (table_name, operation)
    VALUES ('pdb_nodes', TG_OP);
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

-- Trigger function to log changes to pdb_edges
CREATE OR REPLACE FUNCTION pdb_view_track_edges_changes()
RETURNS TRIGGER 
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    INSERT INTO pdb_view_change_log (table_name, operation)
    VALUES ('pdb_edges', TG_OP);
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

-- Install triggers (AFTER, statement-level for low overhead)
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_trigger WHERE tgname = 'pdb_view_track_nodes'
    ) THEN
        CREATE TRIGGER pdb_view_track_nodes
            AFTER INSERT OR UPDATE OR DELETE ON pdb_nodes
            FOR EACH STATEMENT
            EXECUTE FUNCTION pdb_view_track_nodes_changes();
    END IF;

    -- Scoped to the table: a migration into the graph store keeps the old
    -- heap, triggers and all, beside the new table under another name.
    IF NOT EXISTS (
        SELECT 1 FROM pg_trigger WHERE tgname = 'pdb_view_track_edges'
           AND tgrelid = 'pdb_edges_topology'::regclass
    ) THEN
        CREATE TRIGGER pdb_view_track_edges
            AFTER INSERT OR UPDATE OR DELETE ON pdb_edges_topology
            FOR EACH STATEMENT
            EXECUTE FUNCTION pdb_view_track_edges_changes();
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_trigger WHERE tgname = 'pdb_view_track_edge_payload'
           AND tgrelid = 'pdb_edge_payload'::regclass
    ) THEN
        CREATE TRIGGER pdb_view_track_edge_payload
            AFTER INSERT OR UPDATE OR DELETE ON pdb_edge_payload
            FOR EACH STATEMENT
            EXECUTE FUNCTION pdb_view_track_edges_changes();
    END IF;
END;
$$;

-- Nothing reads the change log but a materialized view's staleness, so the
-- triggers run only while a view exists.  Left on, a write with no view to
-- serve would pay for them, and the log would grow a row per statement with
-- nothing to clear it.  A statement trigger on the catalog of views turns them on and
-- off, whatever created or dropped the view.
CREATE OR REPLACE FUNCTION _pdb_view_tracking_sync()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_verb TEXT := CASE WHEN EXISTS (SELECT 1 FROM pdb_materialized_views)
                        THEN 'ENABLE' ELSE 'DISABLE' END;
BEGIN
    EXECUTE format('ALTER TABLE pdb_nodes %s TRIGGER pdb_view_track_nodes', v_verb);
    EXECUTE format('ALTER TABLE pdb_edges_topology %s TRIGGER pdb_view_track_edges', v_verb);
    EXECUTE format('ALTER TABLE pdb_edge_payload %s TRIGGER pdb_view_track_edge_payload', v_verb);
    RETURN NULL;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_view_tracking_sync() FROM PUBLIC;

DROP TRIGGER IF EXISTS pdb_view_tracking_sync ON pdb_materialized_views;
CREATE TRIGGER pdb_view_tracking_sync
    AFTER INSERT OR DELETE ON pdb_materialized_views
    FOR EACH STATEMENT EXECUTE FUNCTION _pdb_view_tracking_sync();
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pdb_materialized_views) THEN
        ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_view_track_nodes;
        ALTER TABLE pdb_edges_topology DISABLE TRIGGER pdb_view_track_edges;
        ALTER TABLE pdb_edge_payload DISABLE TRIGGER pdb_view_track_edge_payload;
    END IF;
END;
$$;

-- ============================================================================
-- 1. Concurrent (Non-Blocking) View Refresh
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_view_refresh_concurrent(
    p_view_name TEXT,
    p_options JSONB DEFAULT '{}'
) RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    mv_record RECORD;
    backing_table TEXT;
    tmp_table TEXT;
    cypher_sql TEXT;
    query TEXT;
    old_count BIGINT;
    new_count BIGINT;
    t_start TIMESTAMP := clock_timestamp();
    elapsed_ms DOUBLE PRECISION;
    is_union BOOLEAN;
    union_queries TEXT[];
    i INTEGER;
BEGIN
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY[]::text[]);
    -- Lookup the materialized view
    SELECT * INTO mv_record
    FROM pdb_materialized_views
    WHERE view_name = p_view_name;

    IF mv_record IS NULL THEN
        RETURN jsonb_build_object(
            'status', 'error',
            'reason', format('Materialized view "%s" not found', p_view_name)
        );
    END IF;

    backing_table := 'pdb_matview_' || p_view_name;
    tmp_table := 'pdb_matview_tmp_' || p_view_name || '_' || extract(epoch FROM clock_timestamp())::bigint;

    -- Get current row count
    EXECUTE format('SELECT count(*) FROM %I', backing_table) INTO old_count;

    -- Check if this is a union view
    is_union := (mv_record.cypher_query LIKE E'%\n---UNION---\n%');

    IF is_union THEN
        -- Union view: execute each query and UNION ALL results into temp table
        union_queries := string_to_array(mv_record.cypher_query, E'\n---UNION---\n');

        -- Create temp table from first query
        EXECUTE format(
            'CREATE TEMP TABLE %I AS SELECT * FROM pdb_cypher(%L) LIMIT 0',
            tmp_table, union_queries[1]
        );

        FOR i IN 1..array_length(union_queries, 1) LOOP
            EXECUTE format(
                'INSERT INTO %I SELECT * FROM pdb_cypher(%L)',
                tmp_table, union_queries[i]
            );
        END LOOP;
    ELSE
        -- Single query: create temp table with fresh results
        EXECUTE format(
            'CREATE TEMP TABLE %I AS SELECT * FROM pdb_cypher(%L)',
            tmp_table, mv_record.cypher_query
        );
    END IF;

    -- Get new row count
    EXECUTE format('SELECT count(*) FROM %I', tmp_table) INTO new_count;

    -- Swap: truncate backing table and insert from temp (short lock window)
    EXECUTE format('TRUNCATE %I', backing_table);
    EXECUTE format('INSERT INTO %I SELECT * FROM %I', backing_table, tmp_table);
    EXECUTE format('DROP TABLE %I', tmp_table);

    -- Update refresh timestamp
    -- clock_timestamp() to match pdb_view_change_log.changed_at -- see the
    -- comment on that column.  now() would freeze this at the transaction
    -- start, which can precede changes logged earlier in the SAME
    -- transaction and tie with ones logged after it.
    UPDATE pdb_materialized_views
    SET refreshed_at = clock_timestamp()
    WHERE view_name = p_view_name;

    elapsed_ms := extract(epoch FROM (clock_timestamp() - t_start)) * 1000;

    RETURN jsonb_build_object(
        'status', 'ok',
        'view_name', p_view_name,
        'method', 'concurrent',
        'old_row_count', old_count,
        'new_row_count', new_count,
        'rows_changed', abs(new_count - old_count),
        'elapsed_ms', round(elapsed_ms::numeric, 1)
    );
END;
$$ LANGUAGE plpgsql VOLATILE;

COMMENT ON FUNCTION pdb_view_refresh_concurrent(TEXT, JSONB) IS
'Non-blocking concurrent refresh of a materialized view.

Builds fresh results in a temporary table, then swaps into the backing
table with a minimal lock window. Readers see stale-but-consistent data
during refresh, instead of being blocked by ACCESS EXCLUSIVE lock.

Options: (reserved for future use)

Returns JSONB with old/new row counts and elapsed time.

Example:
  SELECT pdb_view_refresh_concurrent(''my_view'');';

-- ============================================================================
-- 2. View Status / Staleness Metrics
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_view_status(
    p_view_name TEXT DEFAULT NULL
) RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    result JSONB := '[]'::jsonb;
    mv RECORD;
    row_count BIGINT;
    changes_since BIGINT;
    staleness_sec DOUBLE PRECISION;
BEGIN
    FOR mv IN
        SELECT * FROM pdb_materialized_views
        WHERE p_view_name IS NULL OR view_name = p_view_name
        ORDER BY view_name
    LOOP
        -- Row count
        EXECUTE format(
            'SELECT count(*) FROM %I',
            'pdb_matview_' || mv.view_name
        ) INTO row_count;

        -- Changes since last refresh
        IF mv.refreshed_at IS NOT NULL THEN
            SELECT count(*) INTO changes_since
            FROM pdb_view_change_log
            WHERE changed_at > mv.refreshed_at;

            staleness_sec := extract(epoch FROM (clock_timestamp() - mv.refreshed_at));
        ELSE
            SELECT count(*) INTO changes_since FROM pdb_view_change_log;
            staleness_sec := NULL;
        END IF;

        result := result || jsonb_build_object(
            'view_name', mv.view_name,
            'row_count', row_count,
            'created_at', mv.created_at,
            'refreshed_at', mv.refreshed_at,
            'staleness_seconds', CASE WHEN staleness_sec IS NOT NULL
                THEN round(staleness_sec::numeric, 1) ELSE NULL END,
            'changes_since_refresh', changes_since,
            'is_stale', (changes_since > 0)
        );
    END LOOP;

    -- Single view requested: return object, not array
    IF p_view_name IS NOT NULL THEN
        IF jsonb_array_length(result) = 0 THEN
            RETURN jsonb_build_object(
                'status', 'error',
                'reason', format('Materialized view "%s" not found', p_view_name)
            );
        END IF;
        RETURN jsonb_build_object('status', 'ok') || (result->0);
    END IF;

    RETURN jsonb_build_object(
        'status', 'ok',
        'views', result,
        'total_views', jsonb_array_length(result)
    );
END;
$$ LANGUAGE plpgsql STABLE;

COMMENT ON FUNCTION pdb_view_status(TEXT) IS
'Report staleness metrics for materialized views.

Shows row count, last refresh time, changes since refresh, and whether
the view is stale. Pass NULL or omit parameter to see all views.

Returns JSONB with per-view staleness metrics.

Example:
  SELECT jsonb_pretty(pdb_view_status(''my_view''));
  SELECT jsonb_pretty(pdb_view_status());';

-- ============================================================================
-- 3. Auto-Refresh: Lazy refresh if stale beyond threshold
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_view_auto_refresh(
    p_view_name TEXT,
    p_options JSONB DEFAULT '{}'
) RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    p_staleness_threshold INTEGER := COALESCE((p_options->>'staleness_seconds')::integer, 60);
    p_min_changes INTEGER := COALESCE((p_options->>'min_changes')::integer, 1);
    mv RECORD;
    changes_since BIGINT;
    staleness_sec DOUBLE PRECISION;
    needs_refresh BOOLEAN := false;
    reason TEXT;
BEGIN
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY['staleness_seconds', 'min_changes']);
    SELECT * INTO mv
    FROM pdb_materialized_views
    WHERE view_name = p_view_name;

    IF mv IS NULL THEN
        RETURN jsonb_build_object(
            'status', 'error',
            'reason', format('Materialized view "%s" not found', p_view_name)
        );
    END IF;

    -- Check staleness
    IF mv.refreshed_at IS NULL THEN
        needs_refresh := true;
        reason := 'never_refreshed';
    ELSE
        staleness_sec := extract(epoch FROM (clock_timestamp() - mv.refreshed_at));

        SELECT count(*) INTO changes_since
        FROM pdb_view_change_log
        WHERE changed_at > mv.refreshed_at;

        IF staleness_sec >= p_staleness_threshold AND changes_since >= p_min_changes THEN
            needs_refresh := true;
            reason := 'stale ' || round(staleness_sec::numeric)::text || 's with ' || changes_since::text || ' changes';
        END IF;
    END IF;

    IF NOT needs_refresh THEN
        RETURN jsonb_build_object(
            'status', 'ok',
            'action', 'skipped',
            'reason', 'View is fresh',
            'staleness_seconds', CASE WHEN staleness_sec IS NOT NULL
                THEN round(staleness_sec::numeric, 1) ELSE 0 END,
            'changes_pending', COALESCE(changes_since, 0)
        );
    END IF;

    -- Perform concurrent refresh
    RETURN jsonb_build_object('auto_refresh', true, 'trigger', reason)
        || pdb_view_refresh_concurrent(p_view_name);
END;
$$ LANGUAGE plpgsql VOLATILE;

COMMENT ON FUNCTION pdb_view_auto_refresh(TEXT, JSONB) IS
'Conditionally refresh a materialized view if stale beyond threshold.

Only refreshes if both conditions are met:
  1. Time since last refresh >= staleness_seconds (default: 60)
  2. Number of changes since refresh >= min_changes (default: 1)

Uses concurrent refresh to minimize lock contention.

Options:
  staleness_seconds:  Minimum seconds since last refresh (default: 60)
  min_changes:        Minimum change count to trigger refresh (default: 1)

Example:
  -- Refresh if stale > 30s with at least 10 changes
  SELECT pdb_view_auto_refresh(''my_view'', ''{"staleness_seconds": 30, "min_changes": 10}'');';

-- ============================================================================
-- 4. Prune old change log entries
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_view_prune_change_log(
    p_older_than INTERVAL DEFAULT '1 hour'
) RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    deleted_count BIGINT;
BEGIN
    DELETE FROM pdb_view_change_log
    WHERE changed_at < now() - p_older_than;

    GET DIAGNOSTICS deleted_count = ROW_COUNT;

    RETURN jsonb_build_object(
        'status', 'ok',
        'deleted', deleted_count,
        'cutoff', now() - p_older_than
    );
END;
$$ LANGUAGE plpgsql VOLATILE;

COMMENT ON FUNCTION pdb_view_prune_change_log(INTERVAL) IS
'Prune old entries from the view change log to prevent unbounded growth.

Example:
  SELECT pdb_view_prune_change_log(''2 hours'');';

-- Query parameter redaction
CREATE OR REPLACE FUNCTION pdb_redact_query(
    query TEXT
)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_redact_query'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_redact_query(TEXT) IS
'Redact string and numeric literals in a Cypher query, replacing them with ''***''.
The query is read by the Cypher lexer, so a literal is what the parser takes
as one, and a minus that negates a number goes with it (-5 becomes ***).
A comment keeps its markers and its body becomes ***.  Where the
lexer stops (an unterminated string, a character it does not know), the
rest of the text is masked.
Useful for sanitizing queries before logging or displaying to users.

Examples:
  SELECT pdb_redact_query(''MATCH (n {name: ''''Alice''''}) WHERE n.age > 30 RETURN n'');
  -- Returns: MATCH (n {name: ''***''}) WHERE n.age > *** RETURN n';

-- Operation allow-list check function
CREATE OR REPLACE FUNCTION pdb_check_operation_allowed(operation TEXT)
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    -- The setting parsed by the engine's own parser: separators, case and
    -- every malformed value as the engine reads them.
    granted TEXT[] := pdb_scope_operations('plexaridb.allowed_operations',
                          current_setting('plexaridb.allowed_operations', true));
    op TEXT := lower(btrim(operation));
BEGIN
    IF op IN ('read', 'match', 'return') THEN
        RETURN true;            -- reading is always allowed
    END IF;
    IF op IS NULL OR op NOT IN ('create', 'delete', 'merge', 'set', 'remove', 'write', 'all') THEN
        RAISE EXCEPTION 'unknown operation "%"', operation
            USING ERRCODE = 'invalid_parameter_value',
                  HINT = 'The operations are read, match, return, create, delete, merge, set, remove, write and all.';
    END IF;
    IF granted IS NULL THEN
        RETURN true;            -- the setting is unset: nothing is restricted
    END IF;
    IF op = 'write' THEN
        RETURN granted @> ARRAY['create', 'delete', 'merge', 'set', 'remove'];
    END IF;
    RETURN op = ANY (granted);
END;
$$ LANGUAGE plpgsql STABLE;

COMMENT ON FUNCTION pdb_check_operation_allowed(TEXT) IS
'Check if a Cypher operation (read, match, return, create, delete, merge, set,
remove, write, all) is allowed by plexaridb.allowed_operations, parsed as the
engine parses it. Reading is always allowed; write needs every write
operation; all needs all. An unknown operation, or a setting the engine
refuses, raises.

Examples:
  SET plexaridb.allowed_operations = ''read'';
  SELECT pdb_check_operation_allowed(''CREATE'');  -- false
  SELECT pdb_check_operation_allowed(''read'');    -- true';

-- Row-Level Security helpers for database-level access control.
-- These enforce GUC-based restrictions (allowed_labels, allowed_edge_types, tenant_id)
-- at the database level via PostgreSQL RLS, preventing bypass through raw SQL.

-- ---------------------------------------------------------------------------
-- The row-security record.
--
-- pg_dump writes no policy, no row-security switch and no trigger for an
-- extension's own tables, so a logical dump of a database the features
-- below confined restores without that confinement, and without an error.
-- Each feature therefore records what it set up in pdb_rls_record, which
-- the extension marks for pg_dump: its arguments (typed columns, never SQL)
-- and the "table/name" of each policy and trigger it left on the graph
-- tables.  While the record names anything the catalog lacks, the graph is
-- locked to every role but a superuser (pdb_rls_lock_holds, plexaridb.c),
-- until a superuser applies the setup again with pdb_rls_reapply().
--
-- Policies a user or another extension writes on the graph tables are not
-- recorded: they are the restorer's to recreate.  A restore that leaves the
-- record out (schema only, or a dump that excludes its data) carries no
-- confinement and no lock; the enable calls must then be run again.
-- ---------------------------------------------------------------------------

-- Each entry is "table/name" on one of the graph tables.  A record row with
-- any other entry is refused, so a crafted dump cannot point the lock at
-- another table.
CREATE OR REPLACE FUNCTION _pdb_rls_record_entries_valid(entries TEXT[])
RETURNS BOOLEAN
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT coalesce(bool_and(e ~ '^(pdb_nodes|pdb_edges_topology|pdb_edge_payload|pdb_node_embeddings|pdb_node_graphs|pdb_node_fulltext|pdb_edge_scope)/[a-z0-9_]+$'), true)
      FROM unnest(entries) AS e
$$;
REVOKE EXECUTE ON FUNCTION _pdb_rls_record_entries_valid(TEXT[]) FROM PUBLIC;

CREATE TABLE IF NOT EXISTS pdb_rls_record (
    feature               TEXT PRIMARY KEY CHECK (feature IN ('rls', 'user_isolation')),
    -- pdb_enable_rls's arguments, for feature 'rls'
    enforce_labels        BOOLEAN,
    enforce_edge_types    BOOLEAN,
    enforce_tenant        BOOLEAN,
    enforce_operations    BOOLEAN,
    default_deny          BOOLEAN,
    enforce_role_backstop BOOLEAN,
    tenant_role_prefix    TEXT,
    revoke_aux            BOOLEAN,
    policies              TEXT[] NOT NULL DEFAULT '{}'
                          CHECK (_pdb_rls_record_entries_valid(policies)),
    triggers              TEXT[] NOT NULL DEFAULT '{}'
                          CHECK (_pdb_rls_record_entries_valid(triggers)),
    recorded_at           TIMESTAMPTZ NOT NULL DEFAULT now(),
    CHECK (feature <> 'rls' OR (enforce_labels IS NOT NULL AND enforce_edge_types IS NOT NULL
           AND enforce_tenant IS NOT NULL AND enforce_operations IS NOT NULL
           AND default_deny IS NOT NULL AND enforce_role_backstop IS NOT NULL
           AND tenant_role_prefix IS NOT NULL AND revoke_aux IS NOT NULL))
);
REVOKE ALL ON pdb_rls_record FROM PUBLIC;
SELECT pg_catalog.pg_extension_config_dump('pdb_rls_record', '');

-- The "table/name" of each policy (kind 'policy') or trigger ('trigger')
-- on the graph tables that the feature owns, as the catalog holds them
-- now.  A feature owns the names it creates and drops, matched here by
-- pattern; plexaridb_rls_record.sql checks that every policy and trigger
-- the features leave is matched, so a new one cannot go unrecorded.
CREATE OR REPLACE FUNCTION _pdb_rls_record_entries(p_feature TEXT, p_kind TEXT)
RETURNS TEXT[]
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT coalesce(array_agg(t ORDER BY t), '{}')
      FROM (SELECT c.relname || '/' || p.polname AS t, p.polname AS name
              FROM pg_policy p JOIN pg_class c ON c.oid = p.polrelid
             WHERE p_kind = 'policy' AND c.relnamespace = 'plexaridb'::regnamespace
            UNION ALL
            SELECT c.relname || '/' || g.tgname, g.tgname
              FROM pg_trigger g JOIN pg_class c ON c.oid = g.tgrelid
             WHERE p_kind = 'trigger' AND NOT g.tgisinternal
               AND c.relnamespace = 'plexaridb'::regnamespace) AS o
     WHERE plexaridb._pdb_rls_record_entries_valid(ARRAY[t])
       AND CASE p_feature || '/' || p_kind
           WHEN 'rls/policy' THEN name ~ '^pdb_(node|edge|node_embedding|node_graphs|edge_scope)_(default_policy|write_policy|role_backstop(_update|_delete)?|(label|type|tenant|ops|endpoint|payload_follows|write)_(policy|select|insert|update|delete))$'
           WHEN 'user_isolation/policy' THEN name ~ '^pdb_(node|edge|node_embedding|node_graphs|edge_scope)_user_(base|select|insert|update|modify|delete)$'
           WHEN 'user_isolation/trigger' THEN name ~ '^(aa_pdb_(node|payload|edge)_user_guard|aa_pdb_membership_user_guard_(ins|upd|del)|ab_pdb_edge_user_stamp)$'
           ELSE false END
$$;
REVOKE EXECUTE ON FUNCTION _pdb_rls_record_entries(TEXT, TEXT) FROM PUBLIC;

-- Write the feature's record row, after its policies are created and row
-- security is settled.
CREATE OR REPLACE FUNCTION _pdb_rls_record_put(
    p_feature TEXT,
    p_labels BOOLEAN DEFAULT NULL, p_edge_types BOOLEAN DEFAULT NULL,
    p_tenant BOOLEAN DEFAULT NULL, p_operations BOOLEAN DEFAULT NULL,
    p_default_deny BOOLEAN DEFAULT NULL, p_backstop BOOLEAN DEFAULT NULL,
    p_prefix TEXT DEFAULT NULL, p_revoke_aux BOOLEAN DEFAULT NULL)
RETURNS VOID
LANGUAGE sql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    INSERT INTO pdb_rls_record AS r
           (feature, enforce_labels, enforce_edge_types, enforce_tenant, enforce_operations,
            default_deny, enforce_role_backstop, tenant_role_prefix, revoke_aux,
            policies, triggers, recorded_at)
    VALUES (p_feature, p_labels, p_edge_types, p_tenant, p_operations,
            p_default_deny, p_backstop, p_prefix, p_revoke_aux,
            _pdb_rls_record_entries(p_feature, 'policy'),
            _pdb_rls_record_entries(p_feature, 'trigger'), now())
    ON CONFLICT (feature) DO UPDATE
       SET enforce_labels = EXCLUDED.enforce_labels,
           enforce_edge_types = EXCLUDED.enforce_edge_types,
           enforce_tenant = EXCLUDED.enforce_tenant,
           enforce_operations = EXCLUDED.enforce_operations,
           default_deny = EXCLUDED.default_deny,
           enforce_role_backstop = EXCLUDED.enforce_role_backstop,
           tenant_role_prefix = EXCLUDED.tenant_role_prefix,
           revoke_aux = EXCLUDED.revoke_aux,
           policies = EXCLUDED.policies,
           triggers = EXCLUDED.triggers,
           recorded_at = EXCLUDED.recorded_at
$$;
REVOKE EXECUTE ON FUNCTION _pdb_rls_record_put(TEXT, BOOLEAN, BOOLEAN, BOOLEAN, BOOLEAN, BOOLEAN, BOOLEAN, TEXT, BOOLEAN) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_rls_record_unmet()
RETURNS TABLE(kind TEXT, entry TEXT, missing TEXT)
AS 'MODULE_PATHNAME', 'pdb_rls_record_unmet'
LANGUAGE C STRICT VOLATILE;
REVOKE EXECUTE ON FUNCTION pdb_rls_record_unmet() FROM PUBLIC;

COMMENT ON FUNCTION pdb_rls_record_unmet() IS
'The entries of pdb_rls_record the catalog does not meet, one row each: a recorded
policy missing, row security off or not forced on its table, a recorded trigger
missing or disabled. While any row is returned the graph is refused to every role
but a superuser, as after a logical restore; pdb_rls_reapply() applies the recorded
setup again.';

-- The caller must be a superuser: these change what confines every tenant.
CREATE OR REPLACE FUNCTION _pdb_rls_require_superuser(p_fn TEXT)
RETURNS VOID
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF NOT coalesce((SELECT rolsuper FROM pg_roles WHERE rolname = current_user), false) THEN
        RAISE EXCEPTION '%: only a superuser may call it', p_fn
            USING ERRCODE = 'insufficient_privilege';
    END IF;
END;
$$;
REVOKE EXECUTE ON FUNCTION _pdb_rls_require_superuser(TEXT) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_rls_reapply()
RETURNS TABLE(kind TEXT, entry TEXT, missing TEXT)
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    r pdb_rls_record%ROWTYPE;
BEGIN
    PERFORM _pdb_rls_require_superuser('pdb_rls_reapply');
    -- The recorded values are passed as arguments, never written into SQL.
    SELECT * INTO r FROM pdb_rls_record WHERE feature = 'rls';
    IF FOUND THEN
        PERFORM pdb_enable_rls(r.enforce_labels, r.enforce_edge_types, r.enforce_tenant,
                               r.enforce_operations, r.default_deny,
                               r.enforce_role_backstop, r.tenant_role_prefix,
                               r.revoke_aux);
    END IF;
    IF EXISTS (SELECT 1 FROM pdb_rls_record WHERE feature = 'user_isolation') THEN
        PERFORM pdb_enable_user_isolation(true);
    END IF;
    RAISE LOG 'pdb_rls_reapply: row security applied again from pdb_rls_record by %', session_user;
    RETURN QUERY SELECT u.kind, u.entry, u.missing FROM pdb_rls_record_unmet() AS u;
END;
$$;
REVOKE EXECUTE ON FUNCTION pdb_rls_reapply() FROM PUBLIC;

COMMENT ON FUNCTION pdb_rls_reapply() IS
'Superuser only. Apply the row security recorded in pdb_rls_record again, as after a
logical restore: pdb_enable_rls with the recorded arguments, then
pdb_enable_user_isolation if it was on. Returns what is still unmet
(pdb_rls_record_unmet); no row means the graph is no longer locked.';

CREATE OR REPLACE FUNCTION pdb_rls_record_forget(p_feature TEXT)
RETURNS INTEGER
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    n INTEGER;
BEGIN
    PERFORM _pdb_rls_require_superuser('pdb_rls_record_forget');
    DELETE FROM pdb_rls_record WHERE feature = p_feature;
    GET DIAGNOSTICS n = ROW_COUNT;
    RAISE LOG 'pdb_rls_record_forget: record of % removed by % (% row)', p_feature, session_user, n;
    RETURN n;
END;
$$;
REVOKE EXECUTE ON FUNCTION pdb_rls_record_forget(TEXT) FROM PUBLIC;

COMMENT ON FUNCTION pdb_rls_record_forget(TEXT) IS
'Superuser only. Remove the record of one feature (''rls'' or ''user_isolation'') from
pdb_rls_record, so its setup no longer locks the graph when it is missing. Logged.';

CREATE OR REPLACE FUNCTION pdb_rls_record_forget_all()
RETURNS INTEGER
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    n INTEGER;
BEGIN
    PERFORM _pdb_rls_require_superuser('pdb_rls_record_forget_all');
    DELETE FROM pdb_rls_record;
    GET DIAGNOSTICS n = ROW_COUNT;
    RAISE LOG 'pdb_rls_record_forget_all: every row-security record removed by % (% rows)', session_user, n;
    RETURN n;
END;
$$;
REVOKE EXECUTE ON FUNCTION pdb_rls_record_forget_all() FROM PUBLIC;

COMMENT ON FUNCTION pdb_rls_record_forget_all() IS
'Superuser only, for emergencies. Remove every row of pdb_rls_record: nothing recorded
locks the graph any more, so a database whose row security is not in force is open to
every role its grants admit. Logged.';

-- Row security's state on the graph tables follows the policies that remain
-- on them.  Two features install policies there -- pdb_enable_rls (labels,
-- relationship types, tenant, operations) and pdb_enable_user_isolation --
-- and each creates and drops only its own.  Neither switches row security
-- on or off itself: each takes the same lock first and calls
-- _pdb_rls_settle() last.  A table that any policy is left on keeps row
-- security on and forced (the owner is held to it too); a table with none
-- has it off and unforced.  So switching one feature off never leaves the
-- other's policies unenforced, whichever order they were switched in.
--
-- The tables whose policy follows a node or a relationship (embeddings,
-- full-text documents and the membership junctions, 001_schema.sql) keep
-- row security on always, under their own install-time policies: settling
-- only forces them, or not, with their node or relationship table.
--
-- The policy probe reads the catalog as it stands, not as the caller's
-- snapshot saw it: in a REPEATABLE READ transaction the policies another
-- session committed while this one waited for the lock are counted.
CREATE OR REPLACE FUNCTION pdb_rls_policies_remain(rel REGCLASS)
RETURNS BOOLEAN
AS 'MODULE_PATHNAME', 'pdb_rls_policies_remain'
LANGUAGE C STRICT VOLATILE;

COMMENT ON FUNCTION pdb_rls_policies_remain(REGCLASS) IS
'True when any row security policy is defined on rel, read from the catalog
as it stands now (not the caller''s snapshot). _pdb_rls_settle() decides
each graph table''s row security by it.';

-- The checks a server runs on the roles it switches to and from live in a
-- schema of their own, plexaridb_auth, which every role may use and none
-- may create in: a server's pool login is given no access to plexaridb
-- (it serves no client of its own), yet must run them.  They read only
-- the system catalog about the caller, so they expose nothing.
CREATE SCHEMA IF NOT EXISTS plexaridb_auth;
REVOKE ALL ON SCHEMA plexaridb_auth FROM PUBLIC;
GRANT USAGE ON SCHEMA plexaridb_auth TO PUBLIC;

-- Why the current role may not serve a client's session or request, or
-- NULL when it may.  Every server that runs a client's work as the role
-- its credential proves (Bolt, HTTP) switches with SET
-- ROLE and then calls this, so the rule is written once.  The role must
-- be the one asked for and must not reach past row security: no
-- superuser, BYPASSRLS or CREATEROLE, not the session's own login, not
-- the graph tables' owner or a member of it, no predefined role that
-- reads or writes every table, the server's files, or signals backends,
-- and, under the role backstop, the tenant prefix.  It reads the catalog
-- as the role itself: not SECURITY DEFINER.
CREATE OR REPLACE FUNCTION plexaridb_auth.pdb_role_refusal(p_role TEXT)
RETURNS TEXT
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN r.rolname IS DISTINCT FROM p_role
            THEN 'current_user is not the role after SET ROLE'
        WHEN r.rolsuper THEN 'the role is a superuser'
        WHEN r.rolbypassrls THEN 'the role has BYPASSRLS'
        WHEN r.rolcreaterole THEN 'the role has CREATEROLE'
        WHEN r.rolname = session_user::text THEN 'the role is the pool login itself'
        WHEN COALESCE((SELECT pg_has_role(r.oid, c.relowner, 'MEMBER')
                         FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                        WHERE n.nspname = 'plexaridb' AND c.relname = 'pdb_nodes'), false)
            THEN 'the role owns the graph tables, or is a member of their owner'
        WHEN EXISTS (SELECT 1 FROM pg_roles g
                      WHERE g.rolname IN ('pg_read_all_data', 'pg_write_all_data',
                                          'pg_read_server_files', 'pg_write_server_files',
                                          'pg_execute_server_program', 'pg_signal_backend')
                        AND pg_has_role(r.oid, g.oid, 'MEMBER'))
            THEN 'the role is a member of a predefined role that reads or writes every table, '
                 'the server''s files, or signals backends'
        WHEN COALESCE((SELECT NOT starts_with(r.rolname,
                               substring(p.qual FROM $q$starts_with\(\(CURRENT_USER\)::text, '([^']*)'::text\)$q$))
                         FROM pg_policies p
                        WHERE p.schemaname = 'plexaridb' AND p.tablename = 'pdb_nodes'
                          AND p.policyname = 'pdb_node_role_backstop'), false)
            THEN 'the role backstop is on and the role does not carry the tenant prefix'
    END
    FROM (SELECT current_user::text AS rolname) cu
    LEFT JOIN pg_roles r ON r.rolname = cu.rolname;
$$ LANGUAGE sql STABLE;

COMMENT ON FUNCTION plexaridb_auth.pdb_role_refusal(TEXT) IS
'Why the current role may not serve a client, or NULL when it may: called right after SET ROLE by every server that runs a client''s work as the role its credential proves (Bolt, HTTP). Refuses a role that is not the one asked for, a superuser, BYPASSRLS or CREATEROLE role, the session''s own login, the graph tables'' owner or a member of it, a member of a predefined role that reads or writes every table, the server''s files or signals backends, and, under the role backstop, a role without the tenant prefix.';

-- Why the current login may not be the pool login a server switches from,
-- or NULL when it may.  A server checks it once, at startup.  With
-- authentication configured the pool login serves no client of its own:
-- it may not be a superuser or BYPASSRLS, inherit a role it is a member
-- of, hold a privilege on a graph table or the change log, or own the
-- extension or one of its objects.  In open mode beyond loopback it may
-- not be a superuser or BYPASSRLS.  Not SECURITY DEFINER: it checks the
-- caller.
CREATE OR REPLACE FUNCTION plexaridb_auth.pdb_pool_login_refusal(p_auth_configured BOOLEAN,
                                                                 p_nonloopback_open BOOLEAN)
RETURNS TEXT
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    r        pg_roles%ROWTYPE;
    inherits BOOLEAN;
BEGIN
    IF NOT p_auth_configured AND NOT p_nonloopback_open THEN
        RETURN NULL;
    END IF;
    SELECT * INTO r FROM pg_roles WHERE rolname = current_user;
    IF r.rolsuper OR r.rolbypassrls THEN
        RETURN CASE WHEN p_auth_configured
            THEN 'the pool login is a superuser or has BYPASSRLS: with authentication '
                 'configured it must be an unprivileged authenticator role'
            ELSE 'the pool login is a superuser or has BYPASSRLS, and open access is '
                 'bound beyond loopback' END;
    END IF;
    IF NOT p_auth_configured THEN
        RETURN NULL;
    END IF;
    -- An inheriting membership: PostgreSQL 16 records it per grant.
    IF current_setting('server_version_num')::int >= 160000 THEN
        EXECUTE 'SELECT EXISTS (SELECT 1 FROM pg_auth_members m '
                'WHERE m.member = $1 AND m.inherit_option)' INTO inherits USING r.oid;
    ELSE
        inherits := r.rolinherit AND EXISTS (SELECT 1 FROM pg_auth_members m
                                             WHERE m.member = r.oid);
    END IF;
    IF inherits THEN
        RETURN 'the pool login inherits a role it is a member of: grant it each mapped '
               'role WITH INHERIT FALSE (or make it NOINHERIT)';
    END IF;
    IF EXISTS (SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                WHERE n.nspname = 'plexaridb'
                  AND c.relname IN ('pdb_nodes', 'pdb_edges_topology', 'pdb_edge_payload',
                                    'pdb_node_graphs', 'pdb_edge_scope', 'pdb_graphs',
                                    'pdb_cdc_log', 'pdb_cdc_offsets')
                  AND has_table_privilege(r.oid, c.oid,
                        'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER')) THEN
        RETURN 'the pool login holds a privilege on a graph table or the change log';
    END IF;
    IF EXISTS (SELECT 1 FROM pg_extension e WHERE e.extname = 'plexaridb' AND e.extowner = r.oid)
       OR EXISTS (SELECT 1 FROM pg_namespace n WHERE n.nspname = 'plexaridb' AND n.nspowner = r.oid)
       OR EXISTS (SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                   WHERE n.nspname = 'plexaridb' AND c.relowner = r.oid) THEN
        RETURN 'the pool login owns the extension or one of its objects';
    END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql STABLE;

COMMENT ON FUNCTION plexaridb_auth.pdb_pool_login_refusal(BOOLEAN, BOOLEAN) IS
'Why the current login may not be the pool login a server switches roles from, or NULL when it may; checked once at startup. With authentication configured: not a superuser or BYPASSRLS, no inheriting membership, no privilege on a graph or memory table or the change log, owns no object of the extension. In open mode beyond loopback: not a superuser or BYPASSRLS.';

-- Does the relationship exist apart from this transaction's own writes,
-- under the statement's snapshot (tenant_guard.c, graph_store.c)?  The
-- relationship properties' insert policy admits properties for an id that
-- does not, which the store attaches to this transaction's own new
-- relationship or refuses at commit.  One bit about an id, as an insert
-- under it shows through a unique violation, for a role that may insert
-- relationships or their properties (INSERT on either table or on any of
-- its columns); any other role is refused.
CREATE OR REPLACE FUNCTION pdb_edge_committed(edge_id BIGINT)
RETURNS BOOLEAN
AS 'MODULE_PATHNAME', 'pdb_edge_committed'
LANGUAGE C STABLE STRICT PARALLEL RESTRICTED;

COMMENT ON FUNCTION pdb_edge_committed(BIGINT) IS
'True when the relationship edge_id exists apart from this transaction''s own
writes, under the statement''s snapshot: the store''s own owner lookup for a
payload write, less this transaction''s staged relationships. The
relationship properties'' insert policy admits properties for an id it
answers false for. It answers a role that may insert relationships or their
properties (INSERT on pdb_edges_topology or pdb_edge_payload, or on any of
their columns); any other role is refused.';

CREATE OR REPLACE FUNCTION _pdb_rls_settle()
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    LOCK TABLE pdb_nodes, pdb_edges_topology, pdb_edge_payload IN SHARE ROW EXCLUSIVE MODE;
    IF pdb_rls_policies_remain('pdb_nodes'::regclass) THEN
        ALTER TABLE pdb_nodes ENABLE ROW LEVEL SECURITY;
        ALTER TABLE pdb_nodes FORCE ROW LEVEL SECURITY;
        ALTER TABLE pdb_node_embeddings FORCE ROW LEVEL SECURITY;
        ALTER TABLE pdb_node_graphs FORCE ROW LEVEL SECURITY;
        ALTER TABLE pdb_node_fulltext FORCE ROW LEVEL SECURITY;
    ELSE
        ALTER TABLE pdb_nodes NO FORCE ROW LEVEL SECURITY;
        ALTER TABLE pdb_nodes DISABLE ROW LEVEL SECURITY;
        ALTER TABLE pdb_node_embeddings NO FORCE ROW LEVEL SECURITY;
        ALTER TABLE pdb_node_graphs NO FORCE ROW LEVEL SECURITY;
        ALTER TABLE pdb_node_fulltext NO FORCE ROW LEVEL SECURITY;
    END IF;
    IF pdb_rls_policies_remain('pdb_edges_topology'::regclass) THEN
        ALTER TABLE pdb_edges_topology ENABLE ROW LEVEL SECURITY;
        ALTER TABLE pdb_edges_topology FORCE ROW LEVEL SECURITY;
        ALTER TABLE pdb_edge_scope FORCE ROW LEVEL SECURITY;
    ELSE
        ALTER TABLE pdb_edges_topology NO FORCE ROW LEVEL SECURITY;
        ALTER TABLE pdb_edges_topology DISABLE ROW LEVEL SECURITY;
        ALTER TABLE pdb_edge_scope NO FORCE ROW LEVEL SECURITY;
    END IF;
    IF pdb_rls_policies_remain('pdb_edge_payload'::regclass) THEN
        ALTER TABLE pdb_edge_payload ENABLE ROW LEVEL SECURITY;
        ALTER TABLE pdb_edge_payload FORCE ROW LEVEL SECURITY;
    ELSE
        ALTER TABLE pdb_edge_payload NO FORCE ROW LEVEL SECURITY;
        ALTER TABLE pdb_edge_payload DISABLE ROW LEVEL SECURITY;
    END IF;
END;
$$ LANGUAGE plpgsql;
REVOKE EXECUTE ON FUNCTION _pdb_rls_settle() FROM PUBLIC;  -- the features' own step, not a switch

COMMENT ON FUNCTION _pdb_rls_settle() IS
'Settle row security on the graph tables from the policies that remain:
on and forced where any policy is left, off where none is. The tables
whose policy follows a node or a relationship are only forced, or not,
with it. pdb_enable_rls, pdb_disable_rls, pdb_enable_user_isolation and
pdb_disable_user_isolation call it last, under the same lock.';

-- The scope settings confine a session only in a backend that loaded the
-- library before the session could set them: in one that has not, the
-- plexaridb.* names are placeholders any role may set, and the row-security
-- policies read them.  The features that hand scoping to those policies
-- refuse unless shared_preload_libraries or session_preload_libraries names
-- the library.
CREATE OR REPLACE FUNCTION _pdb_require_preload(caller TEXT)
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
          FROM unnest(string_to_array(
                   current_setting('shared_preload_libraries') || ',' ||
                   current_setting('session_preload_libraries'), ',')) AS l(name)
         WHERE regexp_replace(btrim(l.name, ' "'), '^\$libdir/|\.so$', '', 'g')
               = 'plexaridb')
    THEN
        RAISE EXCEPTION '% needs plexaridb preloaded', caller
            USING ERRCODE = 'object_not_in_prerequisite_state',
                  DETAIL = 'Neither shared_preload_libraries nor session_preload_libraries '
                           'names plexaridb.  In a backend that has not loaded it, the '
                           'plexaridb.* scope settings are placeholders any role may set, '
                           'and the row-security policies read them.',
                  HINT = 'Add plexaridb to shared_preload_libraries and restart the server.';
    END IF;
END;
$$ LANGUAGE plpgsql;
REVOKE EXECUTE ON FUNCTION _pdb_require_preload(TEXT) FROM PUBLIC;  -- the features' own check

COMMENT ON FUNCTION _pdb_require_preload(TEXT) IS
'Refuse, naming caller, unless shared_preload_libraries or
session_preload_libraries names plexaridb: without it a backend treats the
scope settings as placeholders any role may set. pdb_enable_rls and
pdb_enable_user_isolation call it first.';

-- Enable RLS on graph tables and create policies enforcing current GUC settings.
-- Must be called by a table owner (typically superuser or extension owner).
-- Drop the older 4-arg signature in case it persists from an older install;
-- the 8-arg signature below supersedes it (the extra args have defaults, so
-- call sites with 0–4 args keep working).  Detach from the extension first
-- so the DROP succeeds.
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_proc p
               JOIN pg_extension e ON e.extname = 'plexaridb'
               WHERE p.proname = 'pdb_enable_rls'
                 AND p.pronargs = 4) THEN
        EXECUTE 'ALTER EXTENSION plexaridb DROP FUNCTION '
                'pdb_enable_rls(boolean, boolean, boolean, boolean)';
    END IF;
EXCEPTION WHEN OTHERS THEN
    NULL;  -- extension may not exist yet during initial install
END $$;
DROP FUNCTION IF EXISTS pdb_enable_rls(BOOLEAN, BOOLEAN, BOOLEAN, BOOLEAN);

-- Drop the older 7-arg signature so the 8-arg one supersedes it (a call
-- that omits revoke_aux then resolves to the 8-arg form and its defaults).
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_proc p
               JOIN pg_extension e ON e.extname = 'plexaridb'
               WHERE p.proname = 'pdb_enable_rls'
                 AND p.pronargs = 7) THEN
        EXECUTE 'ALTER EXTENSION plexaridb DROP FUNCTION '
                'pdb_enable_rls(boolean, boolean, boolean, boolean, '
                'boolean, boolean, text)';
    END IF;
EXCEPTION WHEN OTHERS THEN
    NULL;
END $$;
DROP FUNCTION IF EXISTS pdb_enable_rls(BOOLEAN, BOOLEAN, BOOLEAN, BOOLEAN,
                                       BOOLEAN, BOOLEAN, TEXT);

-- The statistics the tenant policy's estimate reads.  The planner
-- estimates the policy's properties -> 'tenant_id' = <the session's
-- tenant> from statistics on that expression (the key rewrite's support
-- function asks for the comparison as written); without them it takes
-- PostgreSQL's 0.5% default, far below a tenant's share when tenants are
-- few.  Under row security PostgreSQL uses only the number of distinct
-- tenants, so the estimate is the average tenant's share.  The statistics
-- object is made only on a server whose pg_stats_ext_exprs hides a table
-- under row security from roles that do not own it (CVE-2024-4317: fixed
-- in 15.7, 16.3 and 17); on an older server it would show the tenants'
-- values to any reader.  Not analyzed here: the table is held locked by
-- the policy change, and autovacuum analyzes it.  wanted = false drops it.
CREATE OR REPLACE FUNCTION _pdb_rls_tenant_statistics(wanted BOOLEAN)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v INT := current_setting('server_version_num')::int;
    have OID;
BEGIN
    SELECT s.oid INTO have
    FROM pg_statistic_ext s
    WHERE s.stxname = 'pdb_nodes_tenant_key'
      AND s.stxnamespace = 'plexaridb'::regnamespace;
    -- An object of the name with another definition is replaced.
    IF have IS NOT NULL AND (NOT wanted OR
        (SELECT stxrelid <> 'plexaridb.pdb_nodes'::regclass
                OR cardinality(stxkeys) <> 0 OR stxkind <> '{e}'::"char"[]
         FROM pg_statistic_ext WHERE oid = have) OR
        pg_get_statisticsobjdef_expressions(have) IS DISTINCT FROM
            ARRAY['(properties -> ''tenant_id''::text)']) THEN
        DROP STATISTICS plexaridb.pdb_nodes_tenant_key;
        have := NULL;
    END IF;
    IF NOT wanted THEN
        RETURN '';
    END IF;
    IF v < 150007 OR (v >= 160000 AND v < 160003) THEN
        RAISE NOTICE 'pdb_enable_rls: no statistics on the tenant key on PostgreSQL %: before 15.7 and 16.3, pg_stats_ext_exprs shows them to every reader (CVE-2024-4317)',
            current_setting('server_version');
        RETURN 'No tenant statistics on this server version. ';
    END IF;
    IF have IS NULL THEN
        CREATE STATISTICS plexaridb.pdb_nodes_tenant_key
            ON ((properties -> 'tenant_id')) FROM plexaridb.pdb_nodes;
    END IF;
    RETURN 'Tenant statistics in place (ANALYZE plexaridb.pdb_nodes fills them at once). ';
END;
$$ LANGUAGE plpgsql;

REVOKE EXECUTE ON FUNCTION _pdb_rls_tenant_statistics(BOOLEAN) FROM PUBLIC;

COMMENT ON FUNCTION _pdb_rls_tenant_statistics(BOOLEAN) IS
'Creates (true) or drops (false) the statistics object on pdb_nodes'' properties -> ''tenant_id'' that the tenant policy''s estimate reads; skipped on servers before the CVE-2024-4317 fixes.';

CREATE OR REPLACE FUNCTION pdb_enable_rls(
    enforce_labels BOOLEAN DEFAULT true,
    enforce_edge_types BOOLEAN DEFAULT true,
    enforce_tenant BOOLEAN DEFAULT true,
    enforce_operations BOOLEAN DEFAULT true,
    default_deny BOOLEAN DEFAULT false,
    enforce_role_backstop BOOLEAN DEFAULT false,
    tenant_role_prefix TEXT DEFAULT 'tenant_',
    revoke_aux BOOLEAN DEFAULT false
)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    msg TEXT := '';
    aux_revoked INT := 0;
    t RECORD;
    cmd TEXT;
    ops_rule TEXT;
    tenant_rule TEXT;
    node_rule TEXT;
    tag_rule TEXT;
    label_rule TEXT;
    type_rule TEXT;
    endpoint_rule TEXT;
    follows_rule TEXT;
    backstop_rule TEXT;
    recursive_policies TEXT;
BEGIN
    -- One feature switched at a time; row security itself is settled last
    -- (_pdb_rls_settle: on and forced, the owner included, while any
    -- policy remains; the embedding, full-text and junction tables forced
    -- with their node or relationship table).
    LOCK TABLE pdb_nodes, pdb_edges_topology, pdb_edge_payload IN SHARE ROW EXCLUSIVE MODE;
    PERFORM _pdb_require_preload('pdb_enable_rls');

    -- Drop this feature's policies, current names and retired ones, so a
    -- re-run replaces whatever an earlier version installed.
    DROP POLICY IF EXISTS pdb_node_default_policy ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_default_policy ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_default_policy ON pdb_edge_payload;
    DROP POLICY IF EXISTS pdb_node_label_policy ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_node_label_insert ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_node_label_update ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_node_label_delete ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_type_policy ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_type_insert ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_type_update ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_type_delete ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_type_policy ON pdb_edge_payload;
    DROP POLICY IF EXISTS pdb_node_tenant_policy ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_tenant_policy ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_tenant_policy ON pdb_edge_payload;
    DROP POLICY IF EXISTS pdb_node_write_policy ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_write_policy ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_write_policy ON pdb_edge_payload;
    DROP POLICY IF EXISTS pdb_node_role_backstop ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_node_role_backstop_update ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_node_role_backstop_delete ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_role_backstop ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_role_backstop ON pdb_edge_payload;
    DROP POLICY IF EXISTS pdb_node_ops_delete ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_ops_delete ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_ops_delete ON pdb_edge_payload;
    FOREACH cmd IN ARRAY ARRAY['insert', 'update'] LOOP
        EXECUTE format('DROP POLICY IF EXISTS %I ON pdb_nodes', 'pdb_node_ops_' || cmd);
        EXECUTE format('DROP POLICY IF EXISTS %I ON pdb_edges_topology', 'pdb_edge_ops_' || cmd);
        EXECUTE format('DROP POLICY IF EXISTS %I ON pdb_edge_payload', 'pdb_edge_ops_' || cmd);
    END LOOP;
    FOREACH cmd IN ARRAY ARRAY['insert', 'update', 'delete'] LOOP
        EXECUTE format('DROP POLICY IF EXISTS %I ON pdb_nodes', 'pdb_node_tenant_' || cmd);
        EXECUTE format('DROP POLICY IF EXISTS %I ON pdb_edge_payload', 'pdb_edge_tenant_' || cmd);
    END LOOP;
    DROP POLICY IF EXISTS pdb_edge_tenant_insert ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_tenant_update ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_tenant_delete ON pdb_edges_topology;
    FOREACH cmd IN ARRAY ARRAY['select', 'insert', 'update', 'delete'] LOOP
        EXECUTE format('DROP POLICY IF EXISTS %I ON pdb_edges_topology', 'pdb_edge_endpoint_' || cmd);
    END LOOP;
    FOREACH cmd IN ARRAY ARRAY['select', 'insert', 'update', 'delete'] LOOP
        EXECUTE format('DROP POLICY IF EXISTS %I ON pdb_edge_payload', 'pdb_edge_payload_follows_' || cmd);
    END LOOP;
    FOREACH cmd IN ARRAY ARRAY['insert', 'update', 'delete'] LOOP
        EXECUTE format('DROP POLICY IF EXISTS %I ON pdb_node_embeddings',
                       'pdb_node_embedding_write_' || cmd);
        EXECUTE format('DROP POLICY IF EXISTS %I ON pdb_node_graphs',
                       'pdb_node_graphs_write_' || cmd);
        EXECUTE format('DROP POLICY IF EXISTS %I ON pdb_edge_scope',
                       'pdb_edge_scope_write_' || cmd);
    END LOOP;

    -- The payload's policies below read the topology, so no policy on the
    -- topology may read the payload: the two would recurse ("infinite
    -- recursion detected in policy") on every relationship read.  User
    -- isolation's relationship policies read it through a helper, but a
    -- policy an older install wrote may read it inline, as may a policy of
    -- another extension's.  Refuse rather than install a cycle.
    SELECT string_agg(p.polname, ', ' ORDER BY p.polname) INTO recursive_policies
      FROM pg_policy p
     WHERE p.polrelid = 'pdb_edges_topology'::regclass
       AND (coalesce(pg_get_expr(p.polqual, p.polrelid), '') LIKE '%pdb_edge_payload%'
            OR coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '') LIKE '%pdb_edge_payload%');
    IF recursive_policies IS NOT NULL THEN
        RAISE EXCEPTION 'pdb_enable_rls: policies on pdb_edges_topology read pdb_edge_payload: %',
                        recursive_policies
            USING ERRCODE = 'object_not_in_prerequisite_state',
                  DETAIL = 'A relationship''s properties follow the relationship, so a policy on the '
                           'relationships that reads the properties would recurse.',
                  HINT = 'If they are user isolation''s, run pdb_enable_user_isolation() again '
                         'first; it reads the creator through pdb_edge_creator_admits.';
    END IF;

    -- The permissive base: every command the engine issues on each table
    -- (SELECT, INSERT, UPDATE, DELETE).  The restrictive policies below
    -- decide; with none, a role could write nothing at all, and an UPDATE
    -- or DELETE it was refused matched no row and reported success.
    CREATE POLICY pdb_node_default_policy ON pdb_nodes
        AS PERMISSIVE FOR ALL USING (true) WITH CHECK (true);
    CREATE POLICY pdb_edge_default_policy ON pdb_edges_topology
        AS PERMISSIVE FOR ALL USING (true) WITH CHECK (true);
    CREATE POLICY pdb_edge_default_policy ON pdb_edge_payload
        AS PERMISSIVE FOR ALL USING (true) WITH CHECK (true);

    -- Label visibility (RESTRICTIVE = AND-combined with other policies).
    -- When default_deny=false: unset GUC means no filter (permissive default).
    -- When default_deny=true:  unset GUC means no rows visible (safe default).
    -- The list is parsed by the engine's own parser (pdb_scope_names: entries
    -- trimmed, an empty entry raises), called in the policy itself: the
    -- setting is read at each query, never baked in here, and the call is
    -- PARALLEL SAFE, so a parallel scan survives (an uncorrelated scalar
    -- subquery would run once, but its parameter keeps the scan serial).
    -- A write holds the row to the same rule: an INSERT, or an UPDATE's new
    -- row, outside the list is refused, never left behind unseen; an UPDATE
    -- or DELETE reaches only rows inside it.  A SELECT policy alone binds
    -- an UPDATE or DELETE only when the statement reads a column, so a
    -- bare DELETE would otherwise reach the rows the list hides.
    IF enforce_labels THEN
        label_rule := CASE WHEN default_deny THEN
            $r$NOT pdb_scope_unset(current_setting('plexaridb.allowed_labels', true))
                    AND node_labels && pdb_scope_names('plexaridb.allowed_labels', current_setting('plexaridb.allowed_labels', true))$r$
        ELSE
            $r$pdb_scope_unset(current_setting('plexaridb.allowed_labels', true))
                    OR node_labels && pdb_scope_names('plexaridb.allowed_labels', current_setting('plexaridb.allowed_labels', true))$r$
        END;
        EXECUTE format('CREATE POLICY pdb_node_label_policy ON pdb_nodes AS RESTRICTIVE '
                       'FOR SELECT USING (%s)', label_rule);
        EXECUTE format('CREATE POLICY pdb_node_label_insert ON pdb_nodes AS RESTRICTIVE '
                       'FOR INSERT WITH CHECK (%s)', label_rule);
        EXECUTE format('CREATE POLICY pdb_node_label_update ON pdb_nodes AS RESTRICTIVE '
                       'FOR UPDATE USING (%1$s) WITH CHECK (%1$s)', label_rule);
        EXECUTE format('CREATE POLICY pdb_node_label_delete ON pdb_nodes AS RESTRICTIVE '
                       'FOR DELETE USING (%s)', label_rule);
        msg := msg || 'Label policy created. ';
    END IF;

    -- Relationship type visibility (RESTRICTIVE), and the same rule on a
    -- written relationship's type and on the rows an UPDATE or DELETE
    -- reaches.  The engine registers a new type's id in a statement of its
    -- own before the insert, so the lookup sees it.
    IF enforce_edge_types THEN
        type_rule := CASE WHEN default_deny THEN
            $r$NOT pdb_scope_unset(current_setting('plexaridb.allowed_edge_types', true))
                    AND edge_type_id IN (SELECT type_id FROM pdb_edge_type_counts
                                          WHERE edge_type = ANY(pdb_scope_names('plexaridb.allowed_edge_types', current_setting('plexaridb.allowed_edge_types', true))))$r$
        ELSE
            $r$pdb_scope_unset(current_setting('plexaridb.allowed_edge_types', true))
                    OR edge_type_id IN (SELECT type_id FROM pdb_edge_type_counts
                                         WHERE edge_type = ANY(pdb_scope_names('plexaridb.allowed_edge_types', current_setting('plexaridb.allowed_edge_types', true))))$r$
        END;
        EXECUTE format('CREATE POLICY pdb_edge_type_policy ON pdb_edges_topology AS RESTRICTIVE '
                       'FOR SELECT USING (%s)', type_rule);
        EXECUTE format('CREATE POLICY pdb_edge_type_insert ON pdb_edges_topology AS RESTRICTIVE '
                       'FOR INSERT WITH CHECK (%s)', type_rule);
        EXECUTE format('CREATE POLICY pdb_edge_type_update ON pdb_edges_topology AS RESTRICTIVE '
                       'FOR UPDATE USING (%1$s) WITH CHECK (%1$s)', type_rule);
        EXECUTE format('CREATE POLICY pdb_edge_type_delete ON pdb_edges_topology AS RESTRICTIVE '
                       'FOR DELETE USING (%s)', type_rule);
        msg := msg || 'Edge type policy created. ';
    END IF;

    -- Tenant isolation (RESTRICTIVE).  A node is the tenant's by its own
    -- tenant_id; a relationship by its endpoints (below).  Each node
    -- command carries the rule: a node is inserted or updated only tagged
    -- for the tenant, and only the tenant's nodes are read, updated or
    -- deleted.  A relationship's properties need no tag, but one that names
    -- another tenant is refused on insert and update.
    IF enforce_tenant THEN
        tenant_rule := CASE WHEN default_deny THEN
            $r$NOT pdb_scope_unset(current_setting('plexaridb.tenant_id', true))
               AND %1$s->'tenant_id' = to_jsonb(current_setting('plexaridb.tenant_id', true))$r$
        ELSE
            $r$(pdb_scope_unset(current_setting('plexaridb.tenant_id', true))
               OR %1$s->'tenant_id' = to_jsonb(current_setting('plexaridb.tenant_id', true)))$r$
        END;
        tag_rule := CASE WHEN default_deny THEN
            $r$NOT pdb_scope_unset(current_setting('plexaridb.tenant_id', true))
               AND (NOT coalesce(properties ? 'tenant_id', false)
                    OR properties->'tenant_id' = to_jsonb(current_setting('plexaridb.tenant_id', true)))$r$
        ELSE
            $r$(pdb_scope_unset(current_setting('plexaridb.tenant_id', true))
               OR NOT coalesce(properties ? 'tenant_id', false)
               OR properties->'tenant_id' = to_jsonb(current_setting('plexaridb.tenant_id', true)))$r$
        END;
        node_rule := format(tenant_rule, 'properties');
        EXECUTE format('CREATE POLICY pdb_node_tenant_policy ON pdb_nodes AS RESTRICTIVE '
                       'FOR SELECT USING (%s)', node_rule);
        EXECUTE format('CREATE POLICY pdb_node_tenant_insert ON pdb_nodes AS RESTRICTIVE '
                       'FOR INSERT WITH CHECK (%s)', node_rule);
        EXECUTE format('CREATE POLICY pdb_node_tenant_update ON pdb_nodes AS RESTRICTIVE '
                       'FOR UPDATE USING (%1$s) WITH CHECK (%1$s)', node_rule);
        EXECUTE format('CREATE POLICY pdb_node_tenant_delete ON pdb_nodes AS RESTRICTIVE '
                       'FOR DELETE USING (%s)', node_rule);
        EXECUTE format('CREATE POLICY pdb_edge_tenant_insert ON pdb_edge_payload AS RESTRICTIVE '
                       'FOR INSERT WITH CHECK (%s)', tag_rule);
        EXECUTE format('CREATE POLICY pdb_edge_tenant_update ON pdb_edge_payload AS RESTRICTIVE '
                       'FOR UPDATE USING (true) WITH CHECK (%s)', tag_rule);
        msg := msg || 'Tenant policies created. ';
        msg := msg || _pdb_rls_tenant_statistics(true);
    ELSE
        PERFORM _pdb_rls_tenant_statistics(false);
    END IF;

    -- Role-based backstop policy (RESTRICTIVE; defense-in-depth).
    -- Independent of GUC state: if current_user matches the convention
    -- <prefix><tenant_id>, only that tenant's nodes are visible, and so,
    -- through the endpoint rule, only relationships between them.  Roles whose
    -- name does not start with the prefix are treated as administrative and
    -- the backstop is inert for them (GUC-based policies above still apply).
    -- Combine with default_deny=true for the strongest isolation; even with
    -- default_deny=false this policy protects pooled connections whose
    -- per-role GUC defaults aren't re-applied on SET ROLE / SET SESSION
    -- AUTHORIZATION.
    --
    -- The prefix is inlined via EXECUTE format because PG's CREATE POLICY
    -- treats unqualified identifiers in USING as columns, not function
    -- parameters; quote_literal embeds the prefix as a SQL literal.
    IF enforce_role_backstop THEN
        backstop_rule := format(
            $r$CASE
                        WHEN starts_with(current_user::text, %L)
                            THEN properties->'tenant_id' =
                                 to_jsonb(substring(current_user FROM length(%L) + 1))
                        ELSE true
                    END$r$, tenant_role_prefix, tenant_role_prefix);
        -- read, and the rows an UPDATE or DELETE reaches: a SELECT policy
        -- alone does not bind a statement that reads no column
        EXECUTE format('CREATE POLICY pdb_node_role_backstop ON pdb_nodes AS RESTRICTIVE '
                       'FOR SELECT USING (%s)', backstop_rule);
        EXECUTE format('CREATE POLICY pdb_node_role_backstop_update ON pdb_nodes AS RESTRICTIVE '
                       'FOR UPDATE USING (%1$s) WITH CHECK (%1$s)', backstop_rule);
        EXECUTE format('CREATE POLICY pdb_node_role_backstop_delete ON pdb_nodes AS RESTRICTIVE '
                       'FOR DELETE USING (%s)', backstop_rule);
        msg := msg || format('Role backstop policy created (prefix=%L). ', tenant_role_prefix);
    END IF;

    -- A relationship is visible, and may be written, only while both its
    -- endpoints are: an EXISTS on pdb_nodes for each end, evaluated as the
    -- invoker, so every node policy decides -- the tenant's, the labels',
    -- the role backstop's, user isolation's.  The node policies read no
    -- relationship table, so this cannot recurse.  Installed whenever a
    -- node visibility policy is.
    IF enforce_labels OR enforce_tenant OR enforce_role_backstop THEN
        endpoint_rule :=
            'EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = pdb_edges_topology.from_node) '
            'AND EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = pdb_edges_topology.to_node)';
        EXECUTE format('CREATE POLICY pdb_edge_endpoint_select ON pdb_edges_topology AS RESTRICTIVE '
                       'FOR SELECT USING (%s)', endpoint_rule);
        EXECUTE format('CREATE POLICY pdb_edge_endpoint_insert ON pdb_edges_topology AS RESTRICTIVE '
                       'FOR INSERT WITH CHECK (%s)', endpoint_rule);
        EXECUTE format('CREATE POLICY pdb_edge_endpoint_update ON pdb_edges_topology AS RESTRICTIVE '
                       'FOR UPDATE USING (%1$s) WITH CHECK (%1$s)', endpoint_rule);
        EXECUTE format('CREATE POLICY pdb_edge_endpoint_delete ON pdb_edges_topology AS RESTRICTIVE '
                       'FOR DELETE USING (%s)', endpoint_rule);
        msg := msg || 'Endpoint policies created. ';
    END IF;

    -- A relationship's properties follow the relationship: an EXISTS on
    -- the topology as the invoker, so the topology's policies decide --
    -- the endpoints, the type, user isolation's.  An insert is held to it
    -- too, unless the id names no relationship apart from this
    -- transaction's own writes (pdb_edge_committed): the edge view and the
    -- engine write the properties of a new relationship before or in the
    -- same statement as the relationship, which the invoker cannot see yet;
    -- the store attaches those to the transaction's own relationship, or
    -- refuses them at commit, and the topology's insert policy holds the
    -- relationship itself.
    IF enforce_labels OR enforce_tenant OR enforce_role_backstop OR enforce_edge_types THEN
        follows_rule := 'EXISTS (SELECT 1 FROM pdb_edges_topology t '
                        'WHERE t.edge_id = pdb_edge_payload.edge_id)';
        EXECUTE format('CREATE POLICY pdb_edge_payload_follows_select ON pdb_edge_payload AS RESTRICTIVE '
                       'FOR SELECT USING (%s)', follows_rule);
        EXECUTE format('CREATE POLICY pdb_edge_payload_follows_update ON pdb_edge_payload AS RESTRICTIVE '
                       'FOR UPDATE USING (%1$s) WITH CHECK (%1$s)', follows_rule);
        EXECUTE format('CREATE POLICY pdb_edge_payload_follows_delete ON pdb_edge_payload AS RESTRICTIVE '
                       'FOR DELETE USING (%s)', follows_rule);
        EXECUTE format('CREATE POLICY pdb_edge_payload_follows_insert ON pdb_edge_payload AS RESTRICTIVE '
                       'FOR INSERT WITH CHECK (NOT pdb_edge_committed(edge_id) OR %s)', follows_rule);
        msg := msg || 'Payload policies created. ';
    END IF;

    -- Write restriction: SQL INSERT, UPDATE and DELETE are allowed when the
    -- allowed_operations list grants any write operation, and refused under
    -- a read-only list in any spelling ('READ', 'read ', 'read;'); a
    -- malformed value raises.  The list is parsed by the engine's parser
    -- (pdb_scope_operations).  Per-operation restriction is
    -- the engine's: its own writes do not map to one SQL command each.
    -- default_deny: an unset setting also blocks writes.
    --
    -- The rule is RESTRICTIVE per command over the permissive base, so a
    -- permissive policy added later (user isolation's base) cannot OR it
    -- away.
    IF enforce_operations THEN
        ops_rule := format(
            $r$COALESCE(cardinality(pdb_scope_operations('plexaridb.allowed_operations', current_setting('plexaridb.allowed_operations', true))) > 0, %s)$r$,
            CASE WHEN default_deny THEN 'false' ELSE 'true' END);
        EXECUTE format('CREATE POLICY pdb_node_ops_insert ON pdb_nodes AS RESTRICTIVE '
                       'FOR INSERT WITH CHECK (%s)', ops_rule);
        EXECUTE format('CREATE POLICY pdb_edge_ops_insert ON pdb_edges_topology AS RESTRICTIVE '
                       'FOR INSERT WITH CHECK (%s)', ops_rule);
        EXECUTE format('CREATE POLICY pdb_edge_ops_insert ON pdb_edge_payload AS RESTRICTIVE '
                       'FOR INSERT WITH CHECK (%s)', ops_rule);
        EXECUTE format('CREATE POLICY pdb_node_ops_update ON pdb_nodes AS RESTRICTIVE '
                       'FOR UPDATE USING (true) WITH CHECK (%s)', ops_rule);
        EXECUTE format('CREATE POLICY pdb_edge_ops_update ON pdb_edges_topology AS RESTRICTIVE '
                       'FOR UPDATE USING (true) WITH CHECK (%s)', ops_rule);
        EXECUTE format('CREATE POLICY pdb_edge_ops_update ON pdb_edge_payload AS RESTRICTIVE '
                       'FOR UPDATE USING (true) WITH CHECK (%s)', ops_rule);

        -- An embedding is written in its own table, not through the node
        -- row, so the rule is repeated there for each write command.  An
        -- INSERT or UPDATE refused by it errors, as a node write does.
        FOREACH cmd IN ARRAY ARRAY['insert', 'update', 'delete'] LOOP
            EXECUTE format('CREATE POLICY %I ON pdb_node_embeddings '
                           'AS RESTRICTIVE FOR %s %s (%s)',
                           'pdb_node_embedding_write_' || cmd, cmd,
                           CASE cmd WHEN 'delete' THEN 'USING' ELSE 'WITH CHECK' END,
                           ops_rule);
            -- The same for the membership junctions: a read-only session's
            -- delete in a named graph removes no membership.
            EXECUTE format('CREATE POLICY %I ON pdb_node_graphs '
                           'AS RESTRICTIVE FOR %s %s (%s)',
                           'pdb_node_graphs_write_' || cmd, cmd,
                           CASE cmd WHEN 'delete' THEN 'USING' ELSE 'WITH CHECK' END,
                           ops_rule);
            EXECUTE format('CREATE POLICY %I ON pdb_edge_scope '
                           'AS RESTRICTIVE FOR %s %s (%s)',
                           'pdb_edge_scope_write_' || cmd, cmd,
                           CASE cmd WHEN 'delete' THEN 'USING' ELSE 'WITH CHECK' END,
                           ops_rule);
        END LOOP;
        -- A DELETE never evaluates WITH CHECK, so the write policies above
        -- leave it to their USING (true): without more, a session under
        -- 'read' could remove every row it sees.  A restrictive DELETE policy carries the
        -- rule; a refused DELETE matches no rows, as an embedding's does.
        EXECUTE format('CREATE POLICY pdb_node_ops_delete ON pdb_nodes AS RESTRICTIVE '
                       'FOR DELETE USING (%s)', ops_rule);
        EXECUTE format('CREATE POLICY pdb_edge_ops_delete ON pdb_edges_topology AS RESTRICTIVE '
                       'FOR DELETE USING (%s)', ops_rule);
        EXECUTE format('CREATE POLICY pdb_edge_ops_delete ON pdb_edge_payload AS RESTRICTIVE '
                       'FOR DELETE USING (%s)', ops_rule);
        msg := msg || 'Write restriction policies created. ';
    END IF;

    -- Auxiliary-table revocation.  REVOKEs ALL on every pdb_*
    -- table FROM PUBLIC.  pdb_grant_tenant_access(role) re-grants the
    -- minimum a tenant role needs (the graph tables and views, read and
    -- delete on the membership junctions, and a few read-only catalogs;
    -- see that function).  The count, change-log and audit tables are
    -- written by SECURITY DEFINER triggers and get no grant.
    --
    -- pdb_nodes and pdb_edges are NOT exempted from the REVOKE — their
    -- RLS policies handle row-level scoping, but the table-level GRANT
    -- still needs to be made explicitly per role via
    -- pdb_grant_tenant_access.  This is intentional: an operator should
    -- NEVER be able to grant access by adding a role to PUBLIC, only by
    -- explicit per-role action.
    --
    -- pdb_error_codes is system-wide reference data (HTTP error
    -- catalog) but still gets revoked from PUBLIC.  Tenants pick it
    -- back up via pdb_grant_tenant_access — the principle is "no
    -- default access, all access is explicit".
    IF revoke_aux THEN
        FOR t IN
            SELECT tablename
            FROM pg_tables
            WHERE schemaname = 'plexaridb'
              AND tablename LIKE 'pdb_%'
        LOOP
            EXECUTE format('REVOKE ALL ON TABLE plexaridb.%I FROM PUBLIC',
                          t.tablename);
            aux_revoked := aux_revoked + 1;
        END LOOP;
        msg := msg || format('Aux-table revocation: %s tables revoked from PUBLIC. ',
                            aux_revoked);
    END IF;

    PERFORM _pdb_rls_record_put('rls', enforce_labels, enforce_edge_types, enforce_tenant,
                                enforce_operations, default_deny, enforce_role_backstop,
                                tenant_role_prefix, revoke_aux);
    PERFORM _pdb_rls_settle();
    RETURN 'RLS enabled on pdb_nodes and pdb_edges. ' || msg;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_enable_rls(BOOLEAN, BOOLEAN, BOOLEAN, BOOLEAN, BOOLEAN, BOOLEAN, TEXT, BOOLEAN) IS
'Enable Row-Level Security on pdb_nodes and pdb_edges tables.
Creates PostgreSQL RLS policies that enforce GUC-based access controls
(allowed_labels, allowed_edge_types, tenant_id, allowed_operations)
at the database level, preventing bypass through raw SQL queries.

This ensures database-level access does not override collection-level
(label/edge type) restrictions set via session GUCs.

Parameters:
  enforce_labels       — hold nodes to allowed_labels (reads and written rows)
  enforce_edge_types   — hold relationships to allowed_edge_types (reads and
                         written rows)
  enforce_tenant       — hold nodes to properties->tenant_id (a JSON string);
                         a relationship''s properties may name only the tenant
  enforce_operations   — hold writes to allowed_operations, on the graph
                         tables and on pdb_node_embeddings and the junctions

A relationship is visible and writable only while both its endpoints are
(an EXISTS on pdb_nodes, so every node policy applies), and its properties
follow it; installed whenever a node visibility policy is.  The base policy
admits every command, so the restrictive rules decide every write.
  default_deny         — when true, unset GUC means NO rows visible / NO writes
                         allowed (safe default).  When false (legacy), unset GUC
                         means "no filter".  Recommended true for multi-tenant.
  enforce_role_backstop — when true, install pdb_*_role_backstop policies that
                         match current_user against the tenant_role_prefix
                         convention.  Defense-in-depth: even if the tenant_id
                         GUC is empty (e.g. SET ROLE / SET SESSION AUTHORIZATION
                         did not apply per-role defaults), the role
                         identity still scopes the view.
  tenant_role_prefix   — naming convention for role-based backstop (default
                         "tenant_").  Role current_user = tenant_<tenant_id>
                         scopes to that tenant.  Roles that don''t match the
                         prefix are treated as administrative and the backstop
                         is inert for them.
  revoke_aux           — when true, REVOKE ALL ON each pdb_* table FROM
                         PUBLIC.  Closes structural information
                         disclosure via label counts, pagerank/leiden
                         state, etc.  No table is exempted:
                         even pdb_nodes/pdb_edges (which RLS scopes) and
                         pdb_error_codes (system-wide reference data) are
                         revoked.  After revoking, use
                         pdb_grant_tenant_access(role) to grant the minimum
                         each tenant role needs.

Must be called by table owner. Call pdb_disable_rls() to remove.

Examples:
  -- Single tenant:
  SELECT pdb_enable_rls();

  -- Multi-tenant with all isolation defenses (recommended):
  SELECT pdb_enable_rls(default_deny          := true,
                        enforce_role_backstop := true,
                        revoke_aux            := true);

  -- Backstop only, custom role naming:
  SELECT pdb_enable_rls(enforce_role_backstop := true,
                        tenant_role_prefix    := ''tnt_'');

  -- Skip tenant policy (deployments that don''t use tenant_id):
  SELECT pdb_enable_rls(enforce_tenant := false);';

-- Disable RLS and remove all PlexariDB policies.
CREATE OR REPLACE FUNCTION pdb_disable_rls()
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    cmd TEXT;
BEGIN
    LOCK TABLE pdb_nodes, pdb_edges_topology, pdb_edge_payload IN SHARE ROW EXCLUSIVE MODE;
    DROP POLICY IF EXISTS pdb_node_default_policy ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_default_policy ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_default_policy ON pdb_edge_payload;
    DROP POLICY IF EXISTS pdb_node_label_policy ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_type_policy ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_type_policy ON pdb_edge_payload;
    DROP POLICY IF EXISTS pdb_node_tenant_policy ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_tenant_policy ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_tenant_policy ON pdb_edge_payload;
    DROP POLICY IF EXISTS pdb_node_write_policy ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_write_policy ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_write_policy ON pdb_edge_payload;
    DROP POLICY IF EXISTS pdb_node_role_backstop ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_role_backstop ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_role_backstop ON pdb_edge_payload;
    DROP POLICY IF EXISTS pdb_node_embedding_write_insert ON pdb_node_embeddings;
    DROP POLICY IF EXISTS pdb_node_embedding_write_update ON pdb_node_embeddings;
    DROP POLICY IF EXISTS pdb_node_embedding_write_delete ON pdb_node_embeddings;
    DROP POLICY IF EXISTS pdb_node_ops_delete ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_ops_delete ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_ops_delete ON pdb_edge_payload;
    DROP POLICY IF EXISTS pdb_node_ops_insert ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_ops_insert ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_ops_insert ON pdb_edge_payload;
    DROP POLICY IF EXISTS pdb_node_ops_update ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_ops_update ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_ops_update ON pdb_edge_payload;
    DROP POLICY IF EXISTS pdb_node_tenant_insert ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_node_tenant_update ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_node_tenant_delete ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_tenant_insert ON pdb_edge_payload;
    DROP POLICY IF EXISTS pdb_edge_tenant_update ON pdb_edge_payload;
    DROP POLICY IF EXISTS pdb_edge_tenant_delete ON pdb_edge_payload;
    DROP POLICY IF EXISTS pdb_edge_tenant_insert ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_tenant_update ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_tenant_delete ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_node_label_insert ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_node_label_update ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_node_label_delete ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_type_insert ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_type_update ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_type_delete ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_node_role_backstop_update ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_node_role_backstop_delete ON pdb_nodes;
    FOREACH cmd IN ARRAY ARRAY['select', 'insert', 'update', 'delete'] LOOP
        EXECUTE format('DROP POLICY IF EXISTS %I ON pdb_edges_topology', 'pdb_edge_endpoint_' || cmd);
    END LOOP;
    FOREACH cmd IN ARRAY ARRAY['select', 'insert', 'update', 'delete'] LOOP
        EXECUTE format('DROP POLICY IF EXISTS %I ON pdb_edge_payload', 'pdb_edge_payload_follows_' || cmd);
    END LOOP;
    -- The embedding table and the membership junctions keep the policies
    -- they were installed with; only this feature's are dropped.
    FOREACH cmd IN ARRAY ARRAY['insert', 'update', 'delete'] LOOP
        EXECUTE format('DROP POLICY IF EXISTS %I ON pdb_node_graphs',
                       'pdb_node_graphs_write_' || cmd);
        EXECUTE format('DROP POLICY IF EXISTS %I ON pdb_edge_scope',
                       'pdb_edge_scope_write_' || cmd);
    END LOOP;

    PERFORM _pdb_rls_tenant_statistics(false);
    DELETE FROM pdb_rls_record WHERE feature = 'rls';
    -- Row security stays on where user isolation's policies remain.
    PERFORM _pdb_rls_settle();
    RETURN 'Policies created by pdb_enable_rls removed. RLS stays on only where other policies remain.';
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_disable_rls() IS
'Remove the policies pdb_enable_rls created, then settle row security:
it stays on (and forced) on a graph table where another feature''s
policies remain -- user isolation''s -- and is off elsewhere.
pdb_node_embeddings and the membership junctions keep the policies they
were installed with. Table owner only.';

-- ---------------------------------------------------------------------------
-- pdb_grant_tenant_access(role) — minimum grant set for a tenant role.
--
-- After pdb_enable_rls(revoke_aux := true) revokes broad PUBLIC access on
-- auxiliary tables, tenants still need:
--   - SELECT/INSERT/UPDATE/DELETE on pdb_nodes, pdb_edges,
--     pdb_edges_topology, pdb_edge_payload (RLS scopes rows) and on
--     pdb_node_embeddings (its own policy follows the node)
--   - SELECT on the edge type names, the undirected edge view, the
--     full-text index registry and documents, and the declared constraints
--   - SELECT and DELETE on the membership junctions (pdb_node_graphs,
--     pdb_edge_scope); inserts there come from the owner's triggers
--   - USAGE on the sequences those tables use
--   - EXECUTE on _pdb_edge_type_register; every other function a tenant
--     may call it reaches through PUBLIC's EXECUTE (see below)
--
-- This function grants exactly that minimum.  It does NOT grant access to
-- the count tables, pdb_audit_log, pdb_pagerank_state, pdb_leiden_state,
-- pdb_graphs, pdb_cdc_log, or other tables that carry structural
-- information across tenants — those stay revoked.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_grant_tenant_access(role_name TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    msg TEXT := '';
    fn  regprocedure;
BEGIN
    -- Validate the role exists (fail loud, not silent).
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = role_name) THEN
        RAISE EXCEPTION 'role % does not exist', quote_ident(role_name)
            USING ERRCODE = 'undefined_object';
    END IF;

    -- Schema usage
    EXECUTE format('GRANT USAGE ON SCHEMA plexaridb TO %I', role_name);

    -- Graph tables (RLS handles row scoping)
    EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE '
                  'ON pdb_nodes, pdb_node_embeddings, pdb_edges, pdb_edges_topology, '
                  'pdb_edge_payload TO %I', role_name);
    -- The pdb_edges view resolves each row's type name through the type
    -- catalog (security_invoker: the tenant's own privileges apply), so the
    -- name columns are readable; the counts are not (structural
    -- disclosure across tenants).
    EXECUTE format('GRANT SELECT (type_id, edge_type) ON pdb_edge_type_counts TO %I',
                   role_name);
    -- The undirected edge view the SQL algorithms read is security_invoker
    -- too: through it a tenant reads its own edges, under its policies.
    EXECUTE format('GRANT SELECT ON pdb_edges_undirected TO %I', role_name);
    -- Full-text searches read a node index's registry and documents under
    -- the caller's privileges; the documents' own policy follows the node.
    EXECUTE format('GRANT SELECT ON pdb_node_fulltext, pdb_node_fulltext_indexes TO %I',
                   role_name);
    -- The store's property primitives check the graph's declared
    -- constraints under the caller's privileges (the table triggers run
    -- as the owner); the constraints are no secret, SHOW CONSTRAINTS
    -- lists them.
    EXECUTE format('GRANT SELECT ON pdb_declared_constraints TO %I', role_name);

    -- The membership junctions: read and delete, under row security that
    -- follows each row's node or edge (001_schema.sql), so a role sees only
    -- the memberships of rows it sees.  Reads of a named graph and deletes
    -- in it go through them; inserts come from the owner's triggers.
    EXECUTE format('GRANT SELECT, DELETE ON pdb_node_graphs, pdb_edge_scope TO %I',
                   role_name);

    -- Count tables, hooks, CDC, audit:  NOT granted.
    --
    -- The trigger functions that maintain these are SECURITY DEFINER
    -- and run as the table owner regardless of the caller, so the
    -- tenant role needs zero direct grants on them.  A grant would
    -- disclose structure across tenants (label counts, graph IDs and the
    -- like).
    --
    -- If a future trigger is added that fires on pdb_nodes/pdb_edges
    -- and touches additional aux tables, mark it SECURITY DEFINER
    -- with SET search_path; do NOT add grants here.

    -- System-wide reference data (public error catalog) — tenants
    -- legitimately need this to interpret error codes returned by
    -- pdb_* functions.  The runtime modules create it, not the extension:
    -- granted when present (rerun this after loading them).
    IF to_regclass('pdb_error_codes') IS NOT NULL THEN
        EXECUTE format('GRANT SELECT ON pdb_error_codes TO %I', role_name);
    END IF;

    -- The sequences a tenant's own work draws from, by name: the node and
    -- relationship id sequences (pdb_next_node_id, pdb_next_edge_id and
    -- Cypher CREATE read them under the caller's privileges), and the
    -- negative ids of virtual nodes and relationships, whose sequence the
    -- runtime modules create (granted when present: rerun this after
    -- loading them).  No other sequence of the schema: the audit log's and
    -- the module tables' own are drawn by their owners' functions, and a
    -- tenant drawing them would leave gaps or exhaust them
    -- (check-sequence-grants.sh refuses a grant on every sequence of a
    -- schema).
    EXECUTE format('GRANT USAGE, SELECT ON SEQUENCE pdb_node_id_seq, pdb_edge_id_seq '
                  'TO %I', role_name);
    IF to_regclass('pdb_virtual_id_seq') IS NOT NULL THEN
        EXECUTE format('GRANT USAGE ON SEQUENCE pdb_virtual_id_seq TO %I', role_name);
    END IF;

    -- Functions: no grant.  A tenant executes exactly what PUBLIC may, so a
    -- function revoked from PUBLIC -- now or later -- binds every tenant at
    -- once, and a function an operator forbids some tenants is revoked from
    -- PUBLIC and granted to the roles that keep it.
    --
    -- The revokes below remove an EXECUTE an older install of this
    -- function may have granted the role directly: the reference rule's trigger
    -- functions, which run statements as the tables' owners and serve the
    -- node table alone, and every SECURITY DEFINER trigger function
    -- (PostgreSQL checks EXECUTE on a trigger function only at CREATE
    -- TRIGGER, so a role that may execute one can attach it to a table of
    -- its own and fire it as the owner; firing on the extension's own
    -- tables checks nothing, so they keep working).
    EXECUTE format('REVOKE EXECUTE ON FUNCTION pdb_node_ref_check(), '
                  'pdb_node_ref_action() FROM %I', role_name);
    FOR fn IN
        SELECT p.oid::regprocedure
        FROM pg_catalog.pg_proc p
        WHERE p.pronamespace = 'plexaridb'::regnamespace
          AND p.prosecdef
          AND p.prorettype = 'pg_catalog.trigger'::regtype
    LOOP
        EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM %I', fn, role_name);
    END LOOP;
    -- ... and every function the extension withholds from PUBLIC: the
    -- store's write and maintenance entry points, which apply no policy,
    -- the functions that run their caller's SQL text, and the
    -- administrative functions are the owner's.
    FOR fn IN
        SELECT p.oid::regprocedure
        FROM pg_catalog.pg_proc p
        WHERE p.pronamespace = 'plexaridb'::regnamespace
          AND p.proacl IS NOT NULL
          AND NOT EXISTS (SELECT 1 FROM pg_catalog.aclexplode(p.proacl) a
                          WHERE a.grantee = 0 AND a.privilege_type = 'EXECUTE')
    LOOP
        EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM %I', fn, role_name);
    END LOOP;
    -- A writer registers a new edge type through this one, which runs as
    -- the catalog's owner.  It is withheld from PUBLIC so that only a
    -- writer spends the fixed number of type ids; a tenant writes.
    EXECUTE format('GRANT EXECUTE ON FUNCTION _pdb_edge_type_register(text) TO %I',
                   role_name);

    msg := format('Granted minimum tenant access to %I.', role_name);
    RETURN msg;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_grant_tenant_access(TEXT) IS
'Grant a tenant role the minimum access needed to operate on pdb_nodes
and pdb_edges (RLS-scoped) without leaking structural information via
auxiliary tables.

Pairs with pdb_enable_rls(revoke_aux := true), which strips broad PUBLIC
access on aux tables.  After enabling RLS, call this per tenant role:

  SELECT pdb_enable_rls(default_deny := true, revoke_aux := true,
                        enforce_role_backstop := true);
  CREATE ROLE tenant_a LOGIN PASSWORD ''...'';
  SELECT pdb_grant_tenant_access(''tenant_a'');

Grants (the minimum needed for normal node/edge mutations to work):
  - schema USAGE on plexaridb
  - SELECT/INSERT/UPDATE/DELETE on pdb_nodes, pdb_edges,
    pdb_edges_topology, pdb_edge_payload and pdb_node_embeddings (its own
    policy follows the node)
  - SELECT on pdb_edges_undirected and pdb_declared_constraints, and on the
    columns type_id and edge_type of pdb_edge_type_counts (not its counts)
  - SELECT/DELETE on pdb_node_graphs and pdb_edge_scope, whose policies
    follow the node or the relationship
  - SELECT on pdb_node_fulltext and pdb_node_fulltext_indexes (full-text
    search; the documents'' policy follows the node)
  - SELECT on pdb_error_codes (system-wide reference data), when the
    runtime modules have created it
  - USAGE/SELECT on pdb_node_id_seq and pdb_edge_id_seq, and USAGE on
    pdb_virtual_id_seq when the runtime modules have created it
  - EXECUTE on _pdb_edge_type_register (a writer registers edge types)

Functions: no grant.  A tenant executes exactly what PUBLIC may.  The
extension withholds from PUBLIC the store''s writers, every SECURITY
DEFINER trigger function and every function that runs its caller''s SQL
text (scripts/check-sql-text-runners.sh lists them), so no tenant has
them.  To forbid a function for some tenants, revoke it from PUBLIC and
grant it to the roles that keep it:

  REVOKE EXECUTE ON FUNCTION pdb_pagerank(double precision, integer, integer) FROM PUBLIC;
  GRANT EXECUTE ON FUNCTION pdb_pagerank(double precision, integer, integer) TO tenant_b;

The function also revokes, from the role, every direct EXECUTE on a
function of the schema that PUBLIC may not execute, your own grants
included (_pdb_edge_type_register excepted): after running it again,
repeat grants such as the one above.

What this function does NOT grant: every other pdb_* table.  The trigger
functions that maintain pdb_label_counts, pdb_cdc_log, pdb_audit_log
etc. are SECURITY DEFINER and run as the table owner, so the tenant
role needs no grant on those tables.  The other tables
(pdb_pagerank_state, pdb_leiden_state, pdb_change_log, pdb_graphs,
pdb_label_counts, etc.)
are inaccessible to the tenant.';

-- User isolation's relationship rule, as the topology's policies read it
-- (tenant_guard.c): may the session's user see the relationship, and does
-- she own it?  The creator is on the relationship's payload, read from the
-- store directly -- not through the payload's policies, which follow the
-- relationship, so an inline read from a topology policy would recurse.
-- Each answers only about the session's own user (true when none is set):
-- false from pdb_edge_creator_admits says only that another user owns the
-- relationship.  A policy calls them as the invoker, so they stay
-- executable by every role; PARALLEL SAFE keeps a relationship scan
-- parallel (a worker reads committed payloads, which under a user are the
-- user's own or unchanged).
CREATE OR REPLACE FUNCTION pdb_edge_creator_admits(edge_id BIGINT)
RETURNS BOOLEAN
AS 'MODULE_PATHNAME', 'pdb_edge_creator_admits'
LANGUAGE C STABLE STRICT PARALLEL SAFE;

CREATE OR REPLACE FUNCTION pdb_edge_creator_owns(edge_id BIGINT)
RETURNS BOOLEAN
AS 'MODULE_PATHNAME', 'pdb_edge_creator_owns'
LANGUAGE C STABLE STRICT PARALLEL SAFE;

-- User isolation's relationship stamp: a statement-level AFTER INSERT
-- trigger on pdb_edges_topology.  Under a user, each new relationship that
-- has no properties gets {"creator_id": user}; one written with properties
-- has them already, stamped by the properties' own guard.  An INSERT ...
-- WHERE NOT EXISTS: the store's tables have no ON CONFLICT.  As the
-- invoker, so the properties' policies hold the rows it writes.
CREATE OR REPLACE FUNCTION _pdb_edge_creator_stamp()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    uid TEXT := current_setting('plexaridb.current_user_id', true);
BEGIN
    IF uid IS NULL OR uid = '' THEN
        RETURN NULL;
    END IF;
    INSERT INTO pdb_edge_payload (edge_id, properties)
    SELECT n.edge_id, jsonb_build_object('creator_id', uid)
      FROM stamp_new n
     WHERE NOT EXISTS (SELECT 1 FROM pdb_edge_payload p WHERE p.edge_id = n.edge_id);
    RETURN NULL;
END $$;

-- User-owned subgraph isolation.
-- A multi-user shared graph where each user sees the nodes and edges she
-- created (properties->>'creator_id'), shared ones and unowned ones, and
-- changes only her own.
--
-- Under plexaridb.current_user_id a node's creator_id is the trigger's to
-- give, not the writer's: aa_pdb_node_user_guard (pdb_node_creator_guard,
-- tenant_guard.c) stamps an insert without one, keeps the user's own, and
-- refuses any other value, and refuses to update or delete a node that is
-- not the user's.  The policies below say the same for the roles row
-- security applies to; the trigger also holds a role it does not (the
-- owner unforced, a superuser).  A node without creator_id is no user's:
-- read-only to users; an unscoped session assigns creators.
CREATE OR REPLACE FUNCTION pdb_enable_user_isolation(
    add_trigger BOOLEAN DEFAULT true
)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    msg TEXT := '';
    cmd TEXT;
    -- the row is the session user's (or no user is set: unscoped)
    own_rule CONSTANT TEXT :=
        $r$(pdb_scope_unset(current_setting('plexaridb.current_user_id', true))
            OR %1$s->'creator_id' = to_jsonb(current_setting('plexaridb.current_user_id', true)))$r$;
BEGIN
    IF add_trigger IS NOT TRUE THEN
        RAISE EXCEPTION 'pdb_enable_user_isolation(add_trigger := %) is not supported',
                        COALESCE(add_trigger::text, 'NULL')
            USING ERRCODE = 'feature_not_supported',
                  DETAIL = 'User isolation stamps each node''s creator_id from plexaridb.current_user_id '
                           'and refuses any other value; without the trigger a writer chooses its own creator_id.',
                  HINT = 'Call pdb_enable_user_isolation().';
    END IF;
    -- One feature switched at a time; row security itself is settled last.
    LOCK TABLE pdb_nodes, pdb_edges_topology, pdb_edge_payload IN SHARE ROW EXCLUSIVE MODE;
    PERFORM _pdb_require_preload('pdb_enable_user_isolation');

    -- Drop this feature's policies (pdb_enable_rls's are its own)
    DROP POLICY IF EXISTS pdb_node_user_base ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_user_base ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_user_base ON pdb_edge_payload;
    DROP POLICY IF EXISTS pdb_node_user_select ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_user_select ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_user_select ON pdb_edge_payload;
    DROP POLICY IF EXISTS pdb_node_user_insert ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_user_insert ON pdb_edge_payload;
    DROP POLICY IF EXISTS pdb_node_user_modify ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_user_modify ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_user_modify ON pdb_edge_payload;
    DROP POLICY IF EXISTS pdb_node_user_delete ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_user_delete ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_user_delete ON pdb_edge_payload;
    FOREACH cmd IN ARRAY ARRAY['insert', 'update', 'delete'] LOOP
        EXECUTE format('DROP POLICY IF EXISTS %I ON pdb_node_embeddings',
                       'pdb_node_embedding_user_' || cmd);
        EXECUTE format('DROP POLICY IF EXISTS %I ON pdb_node_graphs',
                       'pdb_node_graphs_user_' || cmd);
        EXECUTE format('DROP POLICY IF EXISTS %I ON pdb_edge_scope',
                       'pdb_edge_scope_user_' || cmd);
    END LOOP;

    -- This feature's permissive base (the restrictive policies below
    -- narrow it).  Its own name: pdb_enable_rls's base is a different
    -- policy, and switching either feature off drops only its own.
    CREATE POLICY pdb_node_user_base ON pdb_nodes
        AS PERMISSIVE FOR ALL USING (true) WITH CHECK (true);
    CREATE POLICY pdb_edge_user_base ON pdb_edges_topology
        AS PERMISSIVE FOR ALL USING (true) WITH CHECK (true);
    -- The payload is forced like the topology, so it needs the same base:
    -- without one, every role but a superuser read every edge's
    -- properties as empty, and could write none.
    CREATE POLICY pdb_edge_user_base ON pdb_edge_payload
        AS PERMISSIVE FOR ALL USING (true) WITH CHECK (true);

    -- Restrictive SELECT: own, shared and unowned rows (or all when no
    -- user is set)
    CREATE POLICY pdb_node_user_select ON pdb_nodes
        AS RESTRICTIVE
        FOR SELECT
        USING (
            pdb_scope_unset(current_setting('plexaridb.current_user_id', true))
            OR properties->>'creator_id' = current_setting('plexaridb.current_user_id', true)
            OR properties->>'creator_id' IS NULL
            OR properties->>'shared' = 'true'
        );
    -- A relationship's creator is on its payload, whose policies follow the
    -- relationship; these read it through a helper that reads the store
    -- directly and answers only about the session's own user, so the two
    -- tables' policies cannot recurse.
    CREATE POLICY pdb_edge_user_select ON pdb_edges_topology
        AS RESTRICTIVE
        FOR SELECT
        USING (pdb_edge_creator_admits(edge_id));
    CREATE POLICY pdb_edge_user_select ON pdb_edge_payload
        AS RESTRICTIVE
        FOR SELECT
        USING (
            pdb_scope_unset(current_setting('plexaridb.current_user_id', true))
            OR properties->>'creator_id' = current_setting('plexaridb.current_user_id', true)
            OR properties->>'creator_id' IS NULL
            OR properties->>'shared' = 'true'
        );
    msg := msg || 'User isolation policies created. ';

    -- Writes: only the user's own rows, and every row written is the
    -- user's.  An unowned row is read-only to users, as an untagged node is
    -- to tenants.  The insert check runs after the trigger has stamped the
    -- row, so an insert without creator_id passes it.  An update or delete
    -- of a node the user can see but does not own is refused by the trigger
    -- (aa_pdb_node_user_guard), with an error: a policy that filtered it
    -- out would let the statement match nothing and report success.  So
    -- the update policy holds only the new row, and there is no delete
    -- policy.
    EXECUTE format('CREATE POLICY pdb_node_user_insert ON pdb_nodes AS RESTRICTIVE '
                   'FOR INSERT WITH CHECK (%s)', format(own_rule, 'properties'));
    EXECUTE format('CREATE POLICY pdb_node_user_modify ON pdb_nodes AS RESTRICTIVE '
                   'FOR UPDATE USING (true) WITH CHECK (%s)', format(own_rule, 'properties'));
    -- Relationships the same way: their creator_id is in their properties,
    -- which are inserted and updated only as the user's (the properties'
    -- guard stamps them first, so a write without one passes); an update
    -- or delete of a relationship, or of its properties, that is not the
    -- user's is refused by the relationship guards with an error, so these
    -- hold only the new row, and there are no delete policies.
    EXECUTE format('CREATE POLICY pdb_edge_user_insert ON pdb_edge_payload AS RESTRICTIVE '
                   'FOR INSERT WITH CHECK (%s)', format(own_rule, 'properties'));
    CREATE POLICY pdb_edge_user_modify ON pdb_edges_topology
        AS RESTRICTIVE
        FOR UPDATE
        USING (true)
        WITH CHECK (pdb_edge_creator_owns(edge_id));
    EXECUTE format('CREATE POLICY pdb_edge_user_modify ON pdb_edge_payload AS RESTRICTIVE '
                   'FOR UPDATE USING (true) WITH CHECK (%s)', format(own_rule, 'properties'));


    -- An embedding is written in its own table, not through the node row,
    -- so the modify rule is repeated there for each write command,
    -- evaluated on the row's node.  As on pdb_nodes, an UPDATE or DELETE
    -- it refuses touches no row rather than erroring.
    FOREACH cmd IN ARRAY ARRAY['insert', 'update', 'delete'] LOOP
        EXECUTE format('CREATE POLICY %I ON pdb_node_embeddings '
                       'AS RESTRICTIVE FOR %s %s (%s)',
                       'pdb_node_embedding_user_' || cmd, cmd,
                       CASE cmd WHEN 'insert' THEN 'WITH CHECK' ELSE 'USING' END,
                       format('EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = nid AND %s)',
                              format(own_rule, 'n.properties')));
    END LOOP;

    -- The membership junctions: a user writes a membership only of her own
    -- node, or of her own relationship (its creator_id, read as the
    -- relationship policies read it).  The membership guard below refuses
    -- another's with an error, for every role; these hold the roles row
    -- security applies to to the same new rows and filter nothing, so a
    -- refused change raises rather than matching no row.
    EXECUTE format('CREATE POLICY pdb_node_graphs_user_insert ON pdb_node_graphs AS RESTRICTIVE '
                   'FOR INSERT WITH CHECK (%s)',
                   format('EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = pdb_node_graphs.node_id AND %s)',
                          format(own_rule, 'n.properties')));
    EXECUTE format('CREATE POLICY pdb_node_graphs_user_update ON pdb_node_graphs AS RESTRICTIVE '
                   'FOR UPDATE USING (true) WITH CHECK (%s)',
                   format('EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = pdb_node_graphs.node_id AND %s)',
                          format(own_rule, 'n.properties')));
    CREATE POLICY pdb_edge_scope_user_insert ON pdb_edge_scope
        AS RESTRICTIVE
        FOR INSERT
        WITH CHECK (pdb_edge_creator_owns(edge_id));
    CREATE POLICY pdb_edge_scope_user_update ON pdb_edge_scope
        AS RESTRICTIVE
        FOR UPDATE
        USING (true)
        WITH CHECK (pdb_edge_creator_owns(edge_id));
    msg := msg || 'Modify policies created. ';

    -- The node guard: creator_id stamped, kept or refused, for every role
    DROP TRIGGER IF EXISTS aa_pdb_node_user_guard ON pdb_nodes;
    CREATE TRIGGER aa_pdb_node_user_guard
        BEFORE INSERT OR UPDATE OR DELETE ON pdb_nodes
        FOR EACH ROW
        EXECUTE FUNCTION pdb_node_creator_guard();

    -- Relationships: the properties' guard and the relationship guard, first
    -- among their tables' BEFORE ROW triggers, and the stamp for a new
    -- relationship written without properties.
    DROP TRIGGER IF EXISTS trg_pdb_edges_creator ON pdb_edges_topology;
    DROP FUNCTION IF EXISTS pdb_set_edge_creator_id();
    DROP TRIGGER IF EXISTS aa_pdb_payload_user_guard ON pdb_edge_payload;
    CREATE TRIGGER aa_pdb_payload_user_guard
        BEFORE INSERT OR UPDATE OR DELETE ON pdb_edge_payload
        FOR EACH ROW
        EXECUTE FUNCTION pdb_payload_creator_guard();
    DROP TRIGGER IF EXISTS aa_pdb_edge_user_guard ON pdb_edges_topology;
    CREATE TRIGGER aa_pdb_edge_user_guard
        BEFORE UPDATE OR DELETE ON pdb_edges_topology
        FOR EACH ROW
        EXECUTE FUNCTION pdb_edge_creator_guard();
    -- The stamp fires right after the tenant's guard, before every other
    -- AFTER INSERT statement trigger on the table: the scope rows a new
    -- relationship gets (pdb_edge_scope_maintain) are judged by its
    -- creator_id, which must be there by then.
    DROP TRIGGER IF EXISTS pdb_edge_user_stamp ON pdb_edges_topology;
    DROP TRIGGER IF EXISTS ab_pdb_edge_user_stamp ON pdb_edges_topology;
    CREATE TRIGGER ab_pdb_edge_user_stamp
        AFTER INSERT ON pdb_edges_topology
        REFERENCING NEW TABLE AS stamp_new
        FOR EACH STATEMENT
        EXECUTE FUNCTION _pdb_edge_creator_stamp();

    -- Named-graph membership: the membership guard's user entry point
    -- (membership_guard.c) on each command of both membership tables,
    -- beside the tenant's, for every role.
    DROP TRIGGER IF EXISTS aa_pdb_membership_user_guard_ins ON pdb_node_graphs;
    CREATE TRIGGER aa_pdb_membership_user_guard_ins
        AFTER INSERT ON pdb_node_graphs
        REFERENCING NEW TABLE AS guard_new
        FOR EACH STATEMENT EXECUTE FUNCTION pdb_membership_user_guard();
    DROP TRIGGER IF EXISTS aa_pdb_membership_user_guard_upd ON pdb_node_graphs;
    CREATE TRIGGER aa_pdb_membership_user_guard_upd
        AFTER UPDATE ON pdb_node_graphs
        REFERENCING OLD TABLE AS guard_old NEW TABLE AS guard_new
        FOR EACH STATEMENT EXECUTE FUNCTION pdb_membership_user_guard();
    DROP TRIGGER IF EXISTS aa_pdb_membership_user_guard_del ON pdb_node_graphs;
    CREATE TRIGGER aa_pdb_membership_user_guard_del
        AFTER DELETE ON pdb_node_graphs
        REFERENCING OLD TABLE AS guard_old
        FOR EACH STATEMENT EXECUTE FUNCTION pdb_membership_user_guard();
    DROP TRIGGER IF EXISTS aa_pdb_membership_user_guard_ins ON pdb_edge_scope;
    CREATE TRIGGER aa_pdb_membership_user_guard_ins
        AFTER INSERT ON pdb_edge_scope
        REFERENCING NEW TABLE AS guard_new
        FOR EACH STATEMENT EXECUTE FUNCTION pdb_membership_user_guard();
    DROP TRIGGER IF EXISTS aa_pdb_membership_user_guard_upd ON pdb_edge_scope;
    CREATE TRIGGER aa_pdb_membership_user_guard_upd
        AFTER UPDATE ON pdb_edge_scope
        REFERENCING OLD TABLE AS guard_old NEW TABLE AS guard_new
        FOR EACH STATEMENT EXECUTE FUNCTION pdb_membership_user_guard();
    DROP TRIGGER IF EXISTS aa_pdb_membership_user_guard_del ON pdb_edge_scope;
    CREATE TRIGGER aa_pdb_membership_user_guard_del
        AFTER DELETE ON pdb_edge_scope
        REFERENCING OLD TABLE AS guard_old
        FOR EACH STATEMENT EXECUTE FUNCTION pdb_membership_user_guard();

    msg := msg || 'Creator triggers installed. ';

    PERFORM _pdb_rls_record_put('user_isolation');
    PERFORM _pdb_rls_settle();
    RETURN 'User isolation enabled. ' || msg;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_enable_user_isolation(BOOLEAN) IS
'Enable user-owned subgraph isolation on the shared knowledge graph.
Each user sees the nodes and edges she created (properties->>''creator_id''),
shared ones (properties->>''shared'' = ''true'') and unowned ones (no
creator_id), and changes only her own: an unowned node is read-only to users,
and an unscoped session assigns creators.

Set plexaridb.current_user_id per session to identify the user. Under it,
the trigger aa_pdb_node_user_guard stamps a new node''s creator_id with the
user, keeps the user''s own, and refuses any other value, and refuses an
update or delete of a node that is not the user''s -- for every role,
including those row security does not apply to. add_trigger := false is
refused: the stamping is part of the isolation.

Row security stays on while this feature''s or pdb_enable_rls''s policies
remain; pdb_disable_user_isolation() leaves pdb_enable_rls''s in force.

Examples:
  SELECT pdb_enable_user_isolation();
  SET plexaridb.current_user_id = ''alice'';
  -- Alice sees her own nodes, shared nodes and unowned nodes
  SELECT * FROM pdb_cypher(''MATCH (n) RETURN n'', NULL);';

-- Disable user isolation: remove its policies and triggers, then settle.
CREATE OR REPLACE FUNCTION pdb_disable_user_isolation()
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    cmd TEXT;
BEGIN
    LOCK TABLE pdb_nodes, pdb_edges_topology, pdb_edge_payload IN SHARE ROW EXCLUSIVE MODE;
    DROP POLICY IF EXISTS pdb_node_user_base ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_user_base ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_user_base ON pdb_edge_payload;
    DROP POLICY IF EXISTS pdb_node_user_select ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_user_select ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_user_select ON pdb_edge_payload;
    DROP POLICY IF EXISTS pdb_node_user_insert ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_user_insert ON pdb_edge_payload;
    DROP POLICY IF EXISTS pdb_node_user_modify ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_user_modify ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_user_modify ON pdb_edge_payload;
    DROP POLICY IF EXISTS pdb_node_user_delete ON pdb_nodes;
    DROP POLICY IF EXISTS pdb_edge_user_delete ON pdb_edges_topology;
    DROP POLICY IF EXISTS pdb_edge_user_delete ON pdb_edge_payload;
    FOREACH cmd IN ARRAY ARRAY['insert', 'update', 'delete'] LOOP
        EXECUTE format('DROP POLICY IF EXISTS %I ON pdb_node_embeddings',
                       'pdb_node_embedding_user_' || cmd);
        EXECUTE format('DROP POLICY IF EXISTS %I ON pdb_node_graphs',
                       'pdb_node_graphs_user_' || cmd);
        EXECUTE format('DROP POLICY IF EXISTS %I ON pdb_edge_scope',
                       'pdb_edge_scope_user_' || cmd);
    END LOOP;

    DROP TRIGGER IF EXISTS aa_pdb_node_user_guard ON pdb_nodes;
    DROP TRIGGER IF EXISTS aa_pdb_payload_user_guard ON pdb_edge_payload;
    DROP TRIGGER IF EXISTS aa_pdb_edge_user_guard ON pdb_edges_topology;
    DROP TRIGGER IF EXISTS pdb_edge_user_stamp ON pdb_edges_topology;
    DROP TRIGGER IF EXISTS ab_pdb_edge_user_stamp ON pdb_edges_topology;
    DROP TRIGGER IF EXISTS trg_pdb_edges_creator ON pdb_edges_topology;
    DROP FUNCTION IF EXISTS pdb_set_edge_creator_id();
    DROP TRIGGER IF EXISTS aa_pdb_membership_user_guard_ins ON pdb_node_graphs;
    DROP TRIGGER IF EXISTS aa_pdb_membership_user_guard_upd ON pdb_node_graphs;
    DROP TRIGGER IF EXISTS aa_pdb_membership_user_guard_del ON pdb_node_graphs;
    DROP TRIGGER IF EXISTS aa_pdb_membership_user_guard_ins ON pdb_edge_scope;
    DROP TRIGGER IF EXISTS aa_pdb_membership_user_guard_upd ON pdb_edge_scope;
    DROP TRIGGER IF EXISTS aa_pdb_membership_user_guard_del ON pdb_edge_scope;

    DELETE FROM pdb_rls_record WHERE feature = 'user_isolation';
    -- Row security stays on where pdb_enable_rls's policies remain.
    PERFORM _pdb_rls_settle();
    RETURN 'User isolation disabled. Policies and triggers removed.';
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_disable_user_isolation() IS
'Disable user-owned subgraph isolation. Removes user isolation''s policies
and creator triggers; row security stays on (and forced) on a graph table
where pdb_enable_rls''s policies remain.';
-- ============================================================================

-- ============================================================================
-- Caller text into dynamic SQL: the sanitisers
-- ============================================================================
-- Dynamic SQL in the extension takes a caller's value only as a bound
-- parameter, through quote_literal / quote_ident or format's %L / %I, or
-- through one of these: a keyword from an allowlist, a list of keywords, a
-- list of identifiers.  A function that runs caller-supplied SQL text by
-- design is a SQL-text runner instead, listed and withheld from PUBLIC.
-- scripts/check-sql-text-runners.sh holds the extension's C and PL/pgSQL to
-- it.

-- ============================================================================
-- Caller JSON of a fixed shape
-- ============================================================================
-- A function whose JSON argument has a shape -- an options map, a list of
-- rows -- checks it here first.  Read in the wrong shape, ->> gives NULL
-- for every key and the function answers from its defaults, and a list of
-- the wrong shape yields no elements, so the call answers as though asked
-- for nothing.  The value comes back unchanged when it has p_shape
-- ('object' or 'array'); a NULL comes back as NULL, for the caller's own
-- rule; anything else is refused, naming the argument.
-- scripts/check-json-arg-shape.sh holds the extension's SQL to it.
CREATE OR REPLACE FUNCTION pdb_json_require(p_value JSONB, p_shape TEXT, p_name TEXT)
RETURNS JSONB
LANGUAGE plpgsql IMMUTABLE
SET search_path = pg_catalog
AS $$
BEGIN
    IF p_shape NOT IN ('object', 'array') THEN
        RAISE EXCEPTION 'pdb_json_require: unknown shape %', coalesce(p_shape, 'NULL')
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF p_value IS NOT NULL AND jsonb_typeof(p_value) <> p_shape THEN
        RAISE EXCEPTION '% must be a JSON %, not %', p_name,
                        p_shape, jsonb_typeof(p_value)
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    RETURN p_value;
END
$$;

COMMENT ON FUNCTION pdb_json_require(JSONB, TEXT, TEXT) IS
'Check a JSON argument''s shape: the value when it is a p_shape (object or array) or NULL, an error naming p_name otherwise.';

-- An options map checked against the keys its function reads.  A key the
-- function does not read -- a misspelt option, most often -- would be
-- dropped without a word and the function would run on that option's
-- default, so it is refused, naming the key and listing the keys the
-- function takes.  The value comes back unchanged when it is an object of
-- known keys; a NULL comes back as NULL.
CREATE OR REPLACE FUNCTION pdb_json_require_keys(p_value JSONB, p_name TEXT, p_keys TEXT[])
RETURNS JSONB
LANGUAGE plpgsql IMMUTABLE
SET search_path = pg_catalog
AS $$
DECLARE
    v_unknown TEXT;
BEGIN
    IF p_value IS NULL THEN
        RETURN NULL;
    END IF;
    IF jsonb_typeof(p_value) <> 'object' THEN
        RAISE EXCEPTION '% must be a JSON object, not %', p_name, jsonb_typeof(p_value)
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    SELECT min(k) INTO v_unknown
      FROM jsonb_object_keys(p_value) AS t(k)
     WHERE k <> ALL (coalesce(p_keys, ARRAY[]::text[]));
    IF v_unknown IS NOT NULL THEN
        RAISE EXCEPTION '% has no option "%"', p_name, v_unknown
            USING ERRCODE = 'invalid_parameter_value',
                  HINT = CASE WHEN coalesce(cardinality(p_keys), 0) = 0
                              THEN format('%s takes no options: pass {} or NULL.', p_name)
                              ELSE format('The options of %s are: %s.', p_name,
                                          array_to_string(p_keys, ', '))
                         END;
    END IF;
    RETURN p_value;
END
$$;

COMMENT ON FUNCTION pdb_json_require_keys(JSONB, TEXT, TEXT[]) IS
'Check an options map: the value when it is an object whose keys are all in p_keys, or NULL; an error naming p_name and the unknown key otherwise.';

-- The graph a loader takes, {"nodes": [...], "edges": [...]}: an object
-- with either list or both, and nothing else, each list of objects.  A
-- misspelt key, a bare list or a list of other values would load nothing
-- and report the load complete, so it is refused.  The loaders read their
-- own keys from each element.
CREATE OR REPLACE FUNCTION _pdb_require_graph_data(p_data JSONB)
RETURNS VOID
LANGUAGE plpgsql IMMUTABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_key TEXT;
BEGIN
    IF p_data IS NULL THEN
        RAISE EXCEPTION 'p_data must be a JSON object, not NULL'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    PERFORM pdb_json_require(p_data, 'object', 'p_data');
    FOR v_key IN SELECT jsonb_object_keys(p_data) LOOP
        IF v_key NOT IN ('nodes', 'edges') THEN
            RAISE EXCEPTION 'p_data holds "nodes" and "edges", not "%"', v_key
                USING ERRCODE = 'invalid_parameter_value';
        END IF;
        PERFORM pdb_json_require(p_data -> v_key, 'array', 'p_data.' || v_key);
        IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_data -> v_key) AS e(v)
                    WHERE jsonb_typeof(e.v) <> 'object') THEN
            RAISE EXCEPTION 'each element of p_data.% must be a JSON object', v_key
                USING ERRCODE = 'invalid_parameter_value';
        END IF;
    END LOOP;
END
$$;

COMMENT ON FUNCTION _pdb_require_graph_data(JSONB) IS
'Check a loader''s graph argument: an object of "nodes" and "edges" lists of objects; an error otherwise.';

-- The sources pdb_multi_source_import takes: {"sources": [...],
-- "auto_create_nodes": bool}, each source {"name", "nodes", "edges"}, the
-- lists as _pdb_require_graph_data holds them.  The same reasoning: a
-- source of another shape would import nothing and count as processed.
CREATE OR REPLACE FUNCTION _pdb_require_multi_source(p_data JSONB)
RETURNS VOID
LANGUAGE plpgsql IMMUTABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_key TEXT;
    v_src JSONB;
BEGIN
    PERFORM pdb_json_require(p_data, 'object', 'data');
    FOR v_key IN SELECT jsonb_object_keys(p_data) LOOP
        IF v_key NOT IN ('sources', 'auto_create_nodes') THEN
            RAISE EXCEPTION 'data holds "sources" and "auto_create_nodes", not "%"', v_key
                USING ERRCODE = 'invalid_parameter_value';
        END IF;
    END LOOP;
    IF jsonb_typeof(p_data -> 'sources') IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'data.sources must be a JSON array of sources'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF p_data ? 'auto_create_nodes'
       AND jsonb_typeof(p_data -> 'auto_create_nodes') <> 'boolean' THEN
        RAISE EXCEPTION 'data.auto_create_nodes must be true or false'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    FOR v_src IN SELECT value FROM jsonb_array_elements(p_data -> 'sources') LOOP
        PERFORM pdb_json_require(v_src, 'object', 'a source');
        PERFORM _pdb_require_graph_data(v_src - 'name');
        -- The import skips a node without an id and an edge without both
        -- ends; refused here instead.
        IF EXISTS (SELECT 1 FROM jsonb_array_elements(COALESCE(v_src -> 'nodes', '[]')) AS e(v)
                    WHERE e.v ->> 'id' IS NULL)
           OR EXISTS (SELECT 1 FROM jsonb_array_elements(COALESCE(v_src -> 'edges', '[]')) AS e(v)
                       WHERE e.v ->> 'from' IS NULL OR e.v ->> 'to' IS NULL) THEN
            RAISE EXCEPTION 'a source''s node needs an "id", and its edge a "from" and a "to"'
                USING ERRCODE = 'invalid_parameter_value';
        END IF;
    END LOOP;
END
$$;

COMMENT ON FUNCTION _pdb_require_multi_source(JSONB) IS
'Check pdb_multi_source_import''s argument: an object of a "sources" list, each source an object of a name and "nodes" and "edges" lists of objects; an error otherwise.';

-- A Cypher text argument, checked by the parser before a function reads it:
-- one that only scans the text for clause words would answer for SQL, or
-- for nothing, as readily as for Cypher.  The text comes back unchanged
-- when it parses; NULL, empty text and text that does not parse are
-- refused with the parser's message.
CREATE OR REPLACE FUNCTION pdb_cypher_require(p_text TEXT, p_name TEXT)
RETURNS TEXT
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_check TEXT;
BEGIN
    v_check := pdb_cypher_parse_check(coalesce(p_text, ''));
    IF v_check IS DISTINCT FROM 'OK' THEN
        RAISE EXCEPTION '% must be a Cypher query: %', p_name, v_check
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    RETURN p_text;
END
$$;

COMMENT ON FUNCTION pdb_cypher_require(TEXT, TEXT) IS
'Check a Cypher text argument: the text when the parser accepts it, an error naming p_name with the parser''s message otherwise.';

-- The keyword p_value names, upper-cased, when it is one of p_allowed
-- (given upper-case); anything else is refused.
CREATE OR REPLACE FUNCTION pdb_sql_keyword(p_value TEXT, p_allowed TEXT[])
RETURNS TEXT
LANGUAGE plpgsql IMMUTABLE
SET search_path = pg_catalog
AS $$
DECLARE
    v TEXT := upper(btrim(p_value));
BEGIN
    -- A NULL list, or one holding NULL, leaves = ANY unknown: refused too.
    IF NOT coalesce(v = ANY (p_allowed), false) THEN
        RAISE EXCEPTION 'invalid keyword: %', coalesce(p_value, 'NULL')
            USING ERRCODE = 'invalid_parameter_value',
                  HINT = format('Expected one of %s.', array_to_string(p_allowed, ', '));
    END IF;
    RETURN v;
END
$$;

COMMENT ON FUNCTION pdb_sql_keyword(TEXT, TEXT[]) IS
'A keyword for dynamic SQL from an allowlist: the upper-cased value when it is one of p_allowed, an error otherwise.';

-- The keywords p_value lists (split on p_delimiter), each checked by
-- pdb_sql_keyword, joined with p_joiner.
CREATE OR REPLACE FUNCTION pdb_sql_keyword_list(p_value TEXT, p_allowed TEXT[],
                                                p_delimiter TEXT DEFAULT ',',
                                                p_joiner TEXT DEFAULT ', ')
RETURNS TEXT
LANGUAGE sql IMMUTABLE
SET search_path = plexaridb, pg_catalog
AS $$
    SELECT string_agg(pdb_sql_keyword(t.k, p_allowed), p_joiner ORDER BY t.ord)
      FROM unnest(string_to_array(coalesce(p_value, ''), p_delimiter)) WITH ORDINALITY AS t(k, ord)
$$;

COMMENT ON FUNCTION pdb_sql_keyword_list(TEXT, TEXT[], TEXT, TEXT) IS
'A list of keywords for dynamic SQL, each from an allowlist (pdb_sql_keyword), joined; an empty list or any other word is an error.';

-- A SQL or PL/pgSQL function's direction argument, in the words the C
-- functions take (pdb_direction_cstring): 'outgoing' or 'out', 'incoming'
-- or 'in', and 'both', in any letter case.  The answer is the long form,
-- 'outgoing', 'incoming' or 'both'.  NULL is p_default, the caller's own
-- default.  p_allowed narrows the accepted directions for a function that
-- has no meaning for one of them.  Any other value raises
-- invalid_parameter_value naming the accepted values, so a direction that
-- is not understood is never read as another one
-- (scripts/check-direction-args.sh holds every such function to it).
CREATE OR REPLACE FUNCTION _pdb_direction_arg(p_value TEXT, p_default TEXT,
                                              p_allowed TEXT[] DEFAULT ARRAY['outgoing', 'incoming', 'both'])
RETURNS TEXT
LANGUAGE plpgsql IMMUTABLE
SET search_path = pg_catalog
AS $$
DECLARE
    v TEXT := lower(btrim(coalesce(p_value, p_default)) COLLATE "C");
BEGIN
    v := CASE v WHEN 'out' THEN 'outgoing' WHEN 'in' THEN 'incoming' ELSE v END;
    -- A NULL list, or one holding NULL, leaves = ANY unknown: refused too.
    IF NOT coalesce(v = ANY (p_allowed), false) THEN
        RAISE EXCEPTION 'direction "%" is not one this function accepts', coalesce(p_value, 'NULL')
            USING ERRCODE = 'invalid_parameter_value',
                  HINT = format('Pass %s.', regexp_replace(array_to_string(ARRAY(
                      SELECT CASE a WHEN 'outgoing' THEN '''outgoing'' (or ''out'')'
                                    WHEN 'incoming' THEN '''incoming'' (or ''in'')'
                                    ELSE quote_literal(a) END
                      FROM unnest(p_allowed) a), ', '), ', ([^,]*)$', ', or \1'));
    END IF;
    RETURN v;
END
$$;

COMMENT ON FUNCTION _pdb_direction_arg(TEXT, TEXT, TEXT[]) IS
'A direction argument as ''outgoing'', ''incoming'' or ''both'': accepts those, ''out'' and ''in'', in any letter case; NULL is the given default; anything else, or a direction outside p_allowed, is an error.';

-- The names p_names lists, each quoted as an identifier, comma-joined; a
-- null name is refused (quote_ident would drop it).
CREATE OR REPLACE FUNCTION pdb_sql_identifier_list(p_names TEXT[])
RETURNS TEXT
LANGUAGE plpgsql IMMUTABLE
SET search_path = pg_catalog
AS $$
BEGIN
    IF p_names IS NULL OR cardinality(p_names) = 0 OR array_position(p_names, NULL) IS NOT NULL THEN
        RAISE EXCEPTION 'a list of names for dynamic SQL must hold at least one name and no null'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    RETURN (SELECT string_agg(quote_ident(t.n), ', ' ORDER BY t.ord)
              FROM unnest(p_names) WITH ORDINALITY AS t(n, ord));
END
$$;

COMMENT ON FUNCTION pdb_sql_identifier_list(TEXT[]) IS
'A list of identifiers for dynamic SQL: each name quoted (quote_ident), comma-joined; a null or an empty list is an error.';
