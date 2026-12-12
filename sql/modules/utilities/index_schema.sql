-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- PROFILE MEMORY — Per-clause memory profiling for Cypher
-- ============================================================================

-- Helper: Show current backend memory contexts.
-- PG18 dropped the `parent` text column from pg_backend_memory_contexts and
-- replaced it with `path int[]` (the chain of context IDs from the root).
-- Detects at runtime which form to use so the function works on PG14-18.
CREATE OR REPLACE FUNCTION pdb_memory_contexts()
RETURNS TABLE(context_name TEXT, parent TEXT, total_bytes BIGINT, used_bytes BIGINT, free_bytes BIGINT)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM information_schema.columns
               WHERE table_schema = 'pg_catalog'
                 AND table_name = 'pg_backend_memory_contexts'
                 AND column_name = 'parent') THEN
        -- PG14-17: parent column exists
        RETURN QUERY EXECUTE $sql$
            SELECT mc.name::TEXT, mc.parent::TEXT,
                   mc.total_bytes::BIGINT,
                   mc.total_bytes::BIGINT - mc.free_bytes::BIGINT,
                   mc.free_bytes::BIGINT
            FROM pg_backend_memory_contexts mc
            ORDER BY mc.total_bytes DESC
        $sql$;
    ELSE
        -- PG18+: parent removed; report NULL parent (the path[] is more
        -- precise but doesn't fit the TEXT return shape).
        RETURN QUERY EXECUTE $sql$
            SELECT mc.name::TEXT, NULL::TEXT,
                   mc.total_bytes::BIGINT,
                   mc.total_bytes::BIGINT - mc.free_bytes::BIGINT,
                   mc.free_bytes::BIGINT
            FROM pg_backend_memory_contexts mc
            ORDER BY mc.total_bytes DESC
        $sql$;
    END IF;
END;
$$;

COMMENT ON FUNCTION pdb_memory_contexts() IS
'Show all backend memory contexts with usage details.

Returns one row per memory context with total, used, and free bytes.
Useful for understanding memory allocation patterns.

Examples:
  SELECT * FROM pdb_memory_contexts() LIMIT 20;
  SELECT * FROM pdb_memory_contexts() WHERE context_name LIKE ''%cypher%'';
';

-- Helper: Quick memory summary as JSONB
CREATE OR REPLACE FUNCTION pdb_memory_summary()
RETURNS JSONB
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    total_mem BIGINT;
    used_mem BIGINT;
    free_mem BIGINT;
    context_count INT;
    top_contexts JSONB;
BEGIN
    SELECT
        COALESCE(SUM(mc.total_bytes), 0),
        COALESCE(SUM(mc.total_bytes - mc.free_bytes), 0),
        COALESCE(SUM(mc.free_bytes), 0),
        COUNT(*)
    INTO total_mem, used_mem, free_mem, context_count
    FROM pg_backend_memory_contexts mc;

    SELECT COALESCE(jsonb_agg(ctx), '[]'::jsonb) INTO top_contexts
    FROM (
        SELECT jsonb_build_object(
            'name', mc.name,
            'total_bytes', mc.total_bytes,
            'used_bytes', mc.total_bytes - mc.free_bytes
        ) AS ctx
        FROM pg_backend_memory_contexts mc
        ORDER BY mc.total_bytes DESC
        LIMIT 10
    ) sub;

    RETURN jsonb_build_object(
        'total_bytes', total_mem,
        'used_bytes', used_mem,
        'free_bytes', free_mem,
        'context_count', context_count,
        'top_contexts', top_contexts
    );
END;
$$;

COMMENT ON FUNCTION pdb_memory_summary() IS
'Quick JSONB summary of current backend memory usage.

Returns total/used/free bytes and top 10 contexts by size.

Examples:
  SELECT jsonb_pretty(pdb_memory_summary());
';

-- Main: Profile memory for a Cypher query
CREATE OR REPLACE FUNCTION pdb_profile_memory(p_cypher TEXT)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    mem_before BIGINT;
    mem_after BIGINT;
    used_before BIGINT;
    used_after BIGINT;
    contexts_before INT;
    contexts_after INT;
    top_before JSONB;
    top_after JSONB;
    row_count BIGINT;
    elapsed_start TIMESTAMPTZ;
    elapsed_ms FLOAT;
    clauses JSONB;
    clause_list TEXT[];
    clause_name TEXT;
    cypher_upper TEXT;
BEGIN
    PERFORM pdb_cypher_require(p_cypher, 'p_cypher');
    -- Snapshot memory before
    SELECT
        COALESCE(SUM(mc.total_bytes), 0),
        COALESCE(SUM(mc.total_bytes - mc.free_bytes), 0),
        COUNT(*)
    INTO mem_before, used_before, contexts_before
    FROM pg_backend_memory_contexts mc;

    SELECT COALESCE(jsonb_agg(ctx), '[]'::jsonb) INTO top_before
    FROM (
        SELECT jsonb_build_object(
            'name', mc.name,
            'total_bytes', mc.total_bytes,
            'used_bytes', mc.total_bytes - mc.free_bytes
        ) AS ctx
        FROM pg_backend_memory_contexts mc
        ORDER BY mc.total_bytes DESC
        LIMIT 10
    ) sub;

    -- Parse Cypher clauses
    cypher_upper := upper(p_cypher);
    clause_list := ARRAY[]::TEXT[];

    FOREACH clause_name IN ARRAY ARRAY[
        'MATCH', 'OPTIONAL MATCH', 'WHERE', 'WITH', 'RETURN',
        'CREATE', 'MERGE', 'SET', 'DELETE', 'DETACH DELETE',
        'REMOVE', 'UNWIND', 'ORDER BY', 'SKIP', 'LIMIT',
        'UNION', 'CALL', 'FOREACH', 'LOAD CSV', 'EXPLAIN', 'PROFILE'
    ] LOOP
        IF cypher_upper LIKE '%' || clause_name || '%' THEN
            clause_list := array_append(clause_list, clause_name);
        END IF;
    END LOOP;

    clauses := to_jsonb(clause_list);

    -- Run the query and count the rows it returns.  pdb_cypher returns a
    -- set, one row each; a query that fails raises its own error here, as
    -- it would run alone, rather than profiling as zero rows.
    elapsed_start := clock_timestamp();
    SELECT count(*) INTO row_count FROM pdb_cypher(p_cypher);
    elapsed_ms := extract(epoch FROM (clock_timestamp() - elapsed_start)) * 1000;

    -- Snapshot memory after
    SELECT
        COALESCE(SUM(mc.total_bytes), 0),
        COALESCE(SUM(mc.total_bytes - mc.free_bytes), 0),
        COUNT(*)
    INTO mem_after, used_after, contexts_after
    FROM pg_backend_memory_contexts mc;

    SELECT COALESCE(jsonb_agg(ctx), '[]'::jsonb) INTO top_after
    FROM (
        SELECT jsonb_build_object(
            'name', mc.name,
            'total_bytes', mc.total_bytes,
            'used_bytes', mc.total_bytes - mc.free_bytes
        ) AS ctx
        FROM pg_backend_memory_contexts mc
        ORDER BY mc.total_bytes DESC
        LIMIT 10
    ) sub;

    RETURN jsonb_build_object(
        'query', p_cypher,
        'clauses', clauses,
        'elapsed_ms', round(elapsed_ms::numeric, 3),
        'rows', row_count,
        'memory', jsonb_build_object(
            'before', jsonb_build_object(
                'total_bytes', mem_before,
                'used_bytes', used_before,
                'contexts', contexts_before
            ),
            'after', jsonb_build_object(
                'total_bytes', mem_after,
                'used_bytes', used_after,
                'contexts', contexts_after
            ),
            'delta', jsonb_build_object(
                'total_bytes', mem_after - mem_before,
                'used_bytes', used_after - used_before,
                'contexts', contexts_after - contexts_before
            )
        ),
        'top_contexts_before', top_before,
        'top_contexts_after', top_after
    );
END;
$$;

COMMENT ON FUNCTION pdb_profile_memory(TEXT) IS
'Profile memory usage of a Cypher query execution.

Captures backend memory context snapshots before and after query execution,
reports memory deltas, identifies Cypher clauses, and shows top memory contexts.

Parameters:
  p_cypher: Cypher query string to profile

Returns JSONB with:
  query          - The profiled query
  clauses        - Array of detected Cypher clauses
  elapsed_ms     - Execution time in milliseconds
  rows           - Number of result rows
  memory.before  - Memory snapshot before execution
  memory.after   - Memory snapshot after execution
  memory.delta   - Change in memory (positive = growth)
  top_contexts_before/after - Top 10 memory contexts by size

Examples:
  SELECT jsonb_pretty(pdb_profile_memory(''MATCH (n) RETURN count(n)''));
  SELECT jsonb_pretty(pdb_profile_memory(''CREATE (n:Test {name: "x"})''));
  SELECT (pdb_profile_memory(''MATCH (n) RETURN n LIMIT 10'')->''memory''->''delta''->''used_bytes'')::int;
';

-- ============================================================================

-- Index Hint Messages — Proactive index suggestions for Cypher

-- ============================================================================

-- Check if a specific label+property has index coverage
CREATE OR REPLACE FUNCTION pdb_check_index_coverage(p_label TEXT DEFAULT NULL, p_property TEXT DEFAULT NULL)
RETURNS TABLE(label TEXT, property TEXT, has_gin_index BOOLEAN, has_btree_index BOOLEAN, suggestion TEXT)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    gin_exists BOOLEAN;
    btree_exists BOOLEAN;
    hint TEXT;
BEGIN
    -- Check GIN indexes on properties column
    SELECT EXISTS(
        SELECT 1 FROM pg_indexes
        WHERE schemaname = 'plexaridb'
          AND tablename = 'pdb_nodes'
          AND indexdef ILIKE '%properties%'
          AND indexdef ILIKE '%gin%'
    ) INTO gin_exists;

    -- Check for expression indexes on specific property
    IF p_property IS NOT NULL THEN
        SELECT EXISTS(
            SELECT 1 FROM pg_indexes
            WHERE schemaname = 'plexaridb'
              AND tablename = 'pdb_nodes'
              AND indexdef ILIKE '%properties%' || p_property || '%'
              AND indexdef ILIKE '%btree%'
        ) INTO btree_exists;
    ELSE
        btree_exists := false;
    END IF;

    hint := '';
    IF NOT gin_exists AND NOT btree_exists THEN
        hint := format('CREATE INDEX ON pdb_nodes USING gin (properties)');
        IF p_property IS NOT NULL THEN
            hint := hint || format('; or CREATE INDEX ON pdb_nodes ((properties->>''%s''))', p_property);
        END IF;
    ELSIF NOT btree_exists AND p_property IS NOT NULL THEN
        hint := format('For faster equality lookups: CREATE INDEX ON pdb_nodes ((properties->>''%s''))', p_property);
    END IF;

    label := COALESCE(p_label, '*');
    property := COALESCE(p_property, '*');
    has_gin_index := gin_exists;
    has_btree_index := btree_exists;
    suggestion := CASE WHEN hint = '' THEN 'indexes adequate' ELSE hint END;
    RETURN NEXT;
END;
$$;

COMMENT ON FUNCTION pdb_check_index_coverage(TEXT, TEXT) IS
'Check if a label+property combination has adequate index coverage.

Returns whether GIN and B-tree indexes exist and suggests missing indexes.

Examples:
  SELECT * FROM pdb_check_index_coverage(''Person'', ''name'');
  SELECT * FROM pdb_check_index_coverage();
';

-- Analyze Cypher query and suggest indexes
CREATE OR REPLACE FUNCTION pdb_suggest_index(p_cypher TEXT)
RETURNS JSONB
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    suggestions JSONB := '[]'::jsonb;
    labels TEXT[];
    properties TEXT[];
    lbl TEXT;
    prop TEXT;
    gin_exists BOOLEAN;
    cypher_upper TEXT;
    has_where BOOLEAN;
    has_order BOOLEAN;
    has_match BOOLEAN;
    hint_parts TEXT[] := ARRAY[]::TEXT[];
    r RECORD;
BEGIN
    PERFORM pdb_cypher_require(p_cypher, 'p_cypher');
    cypher_upper := upper(p_cypher);
    has_where := cypher_upper LIKE '%WHERE%';
    has_order := cypher_upper LIKE '%ORDER BY%';
    has_match := cypher_upper LIKE '%MATCH%';

    -- Extract labels from patterns like (n:Label) or (:Label)
    labels := ARRAY(
        SELECT DISTINCT m[1]
        FROM regexp_matches(p_cypher, '[\(:]([A-Z][A-Za-z0-9_]+)', 'g') AS m
    );

    -- Extract property names from WHERE-like clauses: n.prop, n.prop =, {prop:
    properties := ARRAY(
        SELECT DISTINCT m[1]
        FROM regexp_matches(p_cypher, '\.([a-z_][a-z0-9_]*)\s*[=<>!]', 'gi') AS m
    );

    -- Also extract from curly brace patterns: {prop: value}
    properties := properties || ARRAY(
        SELECT DISTINCT m[1]
        FROM regexp_matches(p_cypher, '\{[^}]*?([a-z_][a-z0-9_]*)\s*:', 'gi') AS m
    );

    -- Deduplicate properties
    properties := ARRAY(SELECT DISTINCT unnest(properties));

    -- Check GIN index on pdb_nodes
    SELECT EXISTS(
        SELECT 1 FROM pg_indexes
        WHERE schemaname = 'plexaridb'
          AND tablename = 'pdb_nodes'
          AND indexdef ILIKE '%properties%'
          AND indexdef ILIKE '%gin%'
    ) INTO gin_exists;

    -- Generate suggestions
    IF has_where AND NOT gin_exists THEN
        suggestions := suggestions || jsonb_build_object(
            'severity', 'high',
            'type', 'missing_gin',
            'message', 'No GIN index on pdb_nodes.properties — WHERE clauses will require sequential scan',
            'suggestion', 'CREATE INDEX idx_nodes_props_gin ON pdb_nodes USING gin (properties)',
            'affected_clauses', jsonb_build_array('WHERE')
        );
        hint_parts := array_append(hint_parts,
            'HINT: No GIN index on properties column. Add: CREATE INDEX idx_nodes_props_gin ON pdb_nodes USING gin (properties)');
    END IF;

    -- Per-property suggestions
    FOREACH prop IN ARRAY properties LOOP
        IF has_where OR has_order THEN
            suggestions := suggestions || jsonb_build_object(
                'severity', 'medium',
                'type', 'property_index',
                'property', prop,
                'message', format('Property "%s" used in filter/sort — consider expression index', prop),
                'suggestion', format('CREATE INDEX ON pdb_nodes ((properties->>''%s''))', prop),
                'affected_clauses', CASE
                    WHEN has_where AND has_order THEN jsonb_build_array('WHERE', 'ORDER BY')
                    WHEN has_where THEN jsonb_build_array('WHERE')
                    ELSE jsonb_build_array('ORDER BY')
                END
            );
        END IF;
    END LOOP;

    -- Edge index suggestions
    IF has_match AND cypher_upper LIKE '%->%' OR cypher_upper LIKE '%<-%' OR cypher_upper LIKE '%-%[%' THEN
        FOR r IN
            SELECT 'edge_type' AS col
            WHERE NOT EXISTS(
                SELECT 1 FROM pg_indexes
                WHERE schemaname = 'plexaridb'
                  AND tablename = 'pdb_edges_topology'
                  AND indexdef ILIKE '%edge_type%'
            )
        LOOP
            suggestions := suggestions || jsonb_build_object(
                'severity', 'medium',
                'type', 'missing_edge_index',
                'message', 'No index on pdb_edges.edge_type — relationship traversal may be slow',
                'suggestion', 'edge_type_id filters are served by the graph store; rebuild it with pdb_graph_store_build()',
                'affected_clauses', jsonb_build_array('MATCH')
            );
        END LOOP;
    END IF;

    -- Emit RAISE NOTICE hints
    IF array_length(hint_parts, 1) > 0 THEN
        RAISE NOTICE '%', array_to_string(hint_parts, E'\n');
    END IF;

    RETURN jsonb_build_object(
        'query', p_cypher,
        'labels', to_jsonb(labels),
        'properties', to_jsonb(properties),
        'suggestion_count', jsonb_array_length(suggestions),
        'suggestions', suggestions,
        'has_where', has_where,
        'has_order_by', has_order,
        'has_match', has_match
    );
END;
$$;

COMMENT ON FUNCTION pdb_suggest_index(TEXT) IS
'Analyze a Cypher query and suggest missing indexes.

Parses the query to identify labels, properties, and clause types,
then checks existing PostgreSQL indexes and recommends additions.
Also emits RAISE NOTICE hints for missing critical indexes.

Parameters:
  p_cypher: Cypher query string to analyze

Returns JSONB with:
  query            - The analyzed query
  labels           - Detected node labels
  properties       - Detected property names
  suggestion_count - Number of suggestions
  suggestions      - Array of index suggestions with severity/type/message
  has_where/has_order_by/has_match - Clause detection flags

Examples:
  SELECT jsonb_pretty(pdb_suggest_index(''MATCH (n:Person) WHERE n.age > 30 RETURN n''));
  SELECT * FROM jsonb_array_elements(pdb_suggest_index(''MATCH (n) WHERE n.name = "x" RETURN n'')->''suggestions'');
';

-- Scan for commonly filtered properties lacking indexes
CREATE OR REPLACE FUNCTION pdb_missing_indexes()
RETURNS JSONB
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    node_props JSONB;
    edge_props JSONB;
    gin_nodes BOOLEAN;
    gin_edges BOOLEAN;
    suggestions JSONB := '[]'::jsonb;
BEGIN
    -- Check GIN indexes
    SELECT EXISTS(
        SELECT 1 FROM pg_indexes
        WHERE schemaname = 'plexaridb' AND tablename = 'pdb_nodes' AND indexdef ILIKE '%properties%gin%'
    ) INTO gin_nodes;

    SELECT EXISTS(
        SELECT 1 FROM pg_indexes
        WHERE schemaname = 'plexaridb' AND tablename = 'pdb_edge_payload' AND indexdef ILIKE '%properties%gin%'
    ) INTO gin_edges;

    -- Find most common node property keys
    SELECT COALESCE(jsonb_agg(prop_info), '[]'::jsonb) INTO node_props
    FROM (
        SELECT jsonb_build_object('key', key, 'count', cnt) AS prop_info
        FROM (
            SELECT key, COUNT(*) AS cnt
            FROM pdb_nodes, jsonb_object_keys(properties) AS key
            GROUP BY key
            ORDER BY cnt DESC
            LIMIT 10
        ) sub
    ) outer_sub;

    -- Find most common edge property keys
    SELECT COALESCE(jsonb_agg(prop_info), '[]'::jsonb) INTO edge_props
    FROM (
        SELECT jsonb_build_object('key', key, 'count', cnt) AS prop_info
        FROM (
            SELECT key, COUNT(*) AS cnt
            FROM pdb_edge_payload, jsonb_object_keys(properties) AS key
            GROUP BY key
            ORDER BY cnt DESC
            LIMIT 10
        ) sub
    ) outer_sub;

    IF NOT gin_nodes THEN
        suggestions := suggestions || jsonb_build_object(
            'severity', 'high',
            'table', 'pdb_nodes',
            'suggestion', 'CREATE INDEX idx_nodes_props_gin ON pdb_nodes USING gin (properties)'
        );
    END IF;

    -- Edge properties: the payload is served by the graph store and takes
    -- no GIN; a hot property is the store's answer.
    IF NOT gin_edges AND jsonb_array_length(edge_props) > 0 THEN
        suggestions := suggestions || jsonb_build_object(
            'severity', 'medium',
            'table', 'pdb_edges',
            'suggestion', 'SELECT pdb_store_register_hot_edge_property(prop_key, edge_type) for the edge properties read most'
        );
    END IF;

    RETURN jsonb_build_object(
        'node_property_keys', node_props,
        'edge_property_keys', edge_props,
        'has_gin_on_nodes', gin_nodes,
        'has_gin_on_edges', gin_edges,
        'suggestions', suggestions,
        'suggestion_count', jsonb_array_length(suggestions)
    );
END;
$$;

COMMENT ON FUNCTION pdb_missing_indexes() IS
'Scan the graph for commonly used properties and suggest missing indexes.

Identifies the most frequently used property keys in nodes and edges,
checks for GIN index coverage, and suggests missing indexes.

Examples:
  SELECT jsonb_pretty(pdb_missing_indexes());
';

-- ============================================================================

-- SETTINGS parameter for index keys — Custom index management

-- ============================================================================

-- Metadata table for custom property indexes
CREATE TABLE IF NOT EXISTS pdb_property_indexes (
    index_name TEXT PRIMARY KEY,
    table_name TEXT NOT NULL,
    property_key TEXT NOT NULL,
    index_type TEXT NOT NULL DEFAULT 'btree',
    sort_order TEXT DEFAULT 'ASC',
    is_partial BOOLEAN DEFAULT false,
    partial_filter TEXT,
    is_unique BOOLEAN DEFAULT false,
    settings JSONB DEFAULT '{}'::jsonb,
    pg_index_name TEXT NOT NULL,
    created_at TIMESTAMPTZ DEFAULT now()
);

-- Drop a property index by name: a named store node index, through Cypher
-- DROP INDEX (_pdb_drop_store_node_index).
CREATE OR REPLACE FUNCTION pdb_remove_property_index(p_name TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN _pdb_drop_store_node_index(p_name);
END;
$$;

COMMENT ON FUNCTION pdb_remove_property_index(TEXT) IS
'Drop a store node index by its name (one Cypher CREATE INDEX made), as Cypher
DROP INDEX does: an index a constraint owns is refused.

Returns true if dropped, false if the store has no index of that name.

Examples:
  SELECT pdb_remove_property_index(''idx_name'');
';

-- List custom property indexes
-- pdb_property_indexes is no longer written (pdb_create_property_index
-- refuses: no index is built over the store-backed tables), so the listing
-- reads what serves a property instead: the store's node indexes and the
-- hot edge properties.
CREATE OR REPLACE FUNCTION pdb_list_property_indexes()
RETURNS TABLE(
    index_name TEXT,
    table_name TEXT,
    property_key TEXT,
    index_type TEXT,
    sort_order TEXT,
    is_partial BOOLEAN,
    is_unique BOOLEAN,
    pg_index_name TEXT,
    settings JSONB,
    created_at TIMESTAMPTZ
)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT u.index_name, u.table_name, u.property_key, u.index_type,
           u.sort_order, u.is_partial, u.is_unique, u.pg_index_name,
           u.settings, u.created_at
    FROM (
        SELECT i.index_name, 'pdb_nodes'::TEXT AS table_name, i.prop_key AS property_key,
               i.index_type, 'ASC'::TEXT AS sort_order, true AS is_partial,
               (i.owning_constraint IS NOT NULL) AS is_unique, NULL::TEXT AS pg_index_name,
               jsonb_build_object('node_type', i.node_type, 'kind', c.kind,
                                  'owning_constraint', i.owning_constraint) AS settings,
               NULL::TIMESTAMPTZ AS created_at
        FROM pdb_store_node_indexes i
        LEFT JOIN pdb_store_node_columns c
          ON c.node_type = i.node_type AND c.prop_key = i.prop_key
        UNION ALL
        SELECT NULL::TEXT, 'pdb_edges'::TEXT, h.prop_key, 'HOT'::TEXT, NULL::TEXT, true,
               false, NULL::TEXT, jsonb_build_object('edge_type', h.edge_type),
               NULL::TIMESTAMPTZ
        FROM pdb_store_hot_edge_properties h
    ) u
    ORDER BY u.table_name, u.settings->>'node_type', u.settings->>'edge_type', u.property_key;
END;
$$;

COMMENT ON FUNCTION pdb_list_property_indexes() IS
'List what serves a property read: each node index registered in the graph
store (pdb_store_register_node_index, Cypher CREATE INDEX, a uniqueness
constraint), table_name pdb_nodes, index_type RANGE or TEXT, and each hot edge
property (pdb_store_register_hot_edge_property), table_name pdb_edges,
index_type HOT.  Each is scoped to one node or relationship type (is_partial),
named in settings with the column kind and any owning constraint (is_unique).
No PostgreSQL index stands behind them: pg_index_name and created_at are NULL.

Examples:
  SELECT * FROM pdb_list_property_indexes();
  SELECT index_name, property_key, index_type FROM pdb_list_property_indexes();
';

-- ============================================================================

-- Batch upsert nodes: each item is a MERGE (n:<label> {<key>: <value>})
-- followed by SET n += <item>, in the statement's graph.
--
-- Both upserts run here.  An item matches the label's nodes whose key holds
-- the item's value by jsonb equality, as MERGE matches (1 and "1" are two
-- values; 1 and 1.0 one), among the statement graph's members, and every
-- match is updated.  Before the first item, every item's MERGE lock is
-- taken with the keys in one sorted order (pdb_merge_lock_node: the lock a
-- Cypher MERGE of the pattern takes, so an upsert and a MERGE of one key
-- wait for each other); an item that creates takes the lock's creating
-- check and inserts through apoc__crm_insert_node (an id from
-- pdb_node_id_seq, in the statement's graph).  With p_skip_unchanged, a
-- node the item would not change is not written.
CREATE OR REPLACE FUNCTION _pdb_merge_upsert(
    p_label TEXT,
    p_key_prop TEXT,
    p_data JSONB,
    p_skip_unchanged BOOLEAN
)
RETURNS JSONB
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    item JSONB;
    key_val JSONB;
    total INT := 0;
    created INT := 0;
    updated INT := 0;
    skipped INT := 0;
    mids BIGINT[];
    n_written INT;
    result JSONB;
    elapsed_start TIMESTAMPTZ := clock_timestamp();
BEGIN
    IF p_label IS NULL OR p_key_prop IS NULL THEN
        RAISE EXCEPTION 'the label and the key property must not be null';
    END IF;
    IF p_data IS NULL OR jsonb_typeof(p_data) <> 'array' THEN
        RAISE EXCEPTION 'p_data must be a JSON array of objects';
    END IF;

    -- Every item is checked before any lock or write.
    FOR item IN SELECT value FROM jsonb_array_elements(p_data)
    LOOP
        total := total + 1;
        IF jsonb_typeof(item) <> 'object' THEN
            RAISE EXCEPTION 'Item % is not a JSON object', total;
        END IF;
        key_val := item -> p_key_prop;
        IF key_val IS NULL OR jsonb_typeof(key_val) = 'null' THEN
            RAISE EXCEPTION 'Item % missing key property "%"', total, p_key_prop;
        END IF;
        PERFORM pdb_assert_no_reserved_keys(item);
    END LOOP;

    -- Every item's MERGE lock, in one order: two batches over the same keys
    -- do not deadlock each other.
    FOR key_val IN
        SELECT DISTINCT e.value -> p_key_prop
          FROM jsonb_array_elements(p_data) AS e
         ORDER BY 1
    LOOP
        PERFORM pdb_merge_lock_node(ARRAY[p_label],
                                    jsonb_build_object(p_key_prop, key_val));
    END LOOP;

    FOR item IN SELECT value FROM jsonb_array_elements(p_data)
    LOOP
        key_val := item -> p_key_prop;
        -- Containment finds the candidates through the properties index;
        -- equality keeps only an equal value (containment would also take
        -- a list holding it).
        SELECT array_agg(n.node_id ORDER BY n.node_id) INTO mids
          FROM apoc__graph_nodes n
         WHERE n.node_labels @> ARRAY[p_label]
           AND n.properties @> jsonb_build_object(p_key_prop, key_val)
           AND n.properties -> p_key_prop = key_val;

        IF mids IS NULL THEN
            PERFORM pdb_merge_lock_node(ARRAY[p_label],
                                        jsonb_build_object(p_key_prop, key_val),
                                        true);
            PERFORM apoc__crm_insert_node(ARRAY[p_label], item);
            created := created + 1;
        ELSE
            UPDATE pdb_nodes
               SET properties = properties || item,
                   updated_at = now()
             WHERE node_id = ANY (mids)
               AND (NOT p_skip_unchanged
                    OR properties IS DISTINCT FROM properties || item);
            GET DIAGNOSTICS n_written = ROW_COUNT;
            IF n_written > 0 THEN
                updated := updated + 1;
            ELSE
                skipped := skipped + 1;
            END IF;
        END IF;
    END LOOP;

    result := jsonb_build_object(
        'total', total,
        'created', created,
        'updated', updated,
        'label', p_label,
        'key_property', p_key_prop,
        'elapsed_ms', round((extract(epoch FROM (clock_timestamp() - elapsed_start))
                             * 1000)::numeric, 3));
    IF p_skip_unchanged THEN
        result := result || jsonb_build_object('skipped', skipped);
    END IF;
    RETURN result;
END;
$$;

COMMENT ON FUNCTION _pdb_merge_upsert(TEXT, TEXT, JSONB, BOOLEAN) IS
'The body of pdb_merge_upsert and pdb_merge_upsert_changed: each item a MERGE on the label and the key value (jsonb equality) in the statement''s graph, under MERGE''s lock, then SET += item.';

CREATE OR REPLACE FUNCTION pdb_merge_upsert(
    p_label TEXT,
    p_key_prop TEXT,
    p_data JSONB
)
RETURNS JSONB
LANGUAGE sql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT _pdb_merge_upsert(p_label, p_key_prop, p_data, false);
$$;

COMMENT ON FUNCTION pdb_merge_upsert(TEXT, TEXT, JSONB) IS
'Batch upsert nodes — insert or update based on key property.

Each item is a MERGE on the label and the key property''s value followed
by SET += item, in the statement''s graph: an item updates every node of
the label whose key holds an equal value (jsonb equality, as MERGE
compares: 1 and "1" differ, 1 and 1.0 do not), or creates one with an id
from pdb_node_id_seq.  It takes the lock a Cypher MERGE of the pattern
takes, every item''s in one sorted order before the first, so concurrent
upserts and MERGEs of one key create one node.  Uses a single transaction
for the entire batch.

Parameters:
  p_label:    Node label for matching
  p_key_prop: Property key used for matching (e.g., "email", "id")
  p_data:     JSON array of property objects

Returns JSONB with: total, created, updated, elapsed_ms

Examples:
  SELECT pdb_merge_upsert(''User'', ''email'', ''[{"email":"a@b.com","name":"Alice"},{"email":"c@d.com","name":"Bob"}]'');
';

-- Batch execute multiple Cypher MERGE queries with plan reuse
CREATE OR REPLACE FUNCTION pdb_merge_batch(p_queries JSONB)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    query_text TEXT;
    item JSONB;
    total INT := 0;
    succeeded INT := 0;
    failed INT := 0;
    errors JSONB := '[]'::jsonb;
    result JSONB;
    elapsed_start TIMESTAMPTZ;
    elapsed_ms FLOAT;
BEGIN
    elapsed_start := clock_timestamp();

    IF jsonb_typeof(p_queries) != 'array' THEN
        RAISE EXCEPTION 'p_queries must be a JSON array of Cypher query strings';
    END IF;

    FOR item IN SELECT * FROM jsonb_array_elements(p_queries)
    LOOP
        total := total + 1;

        IF jsonb_typeof(item) = 'string' THEN
            query_text := item #>> '{}';
        ELSE
            query_text := item ->> 'query';
        END IF;

        IF query_text IS NULL THEN
            failed := failed + 1;
            errors := errors || jsonb_build_object('index', total - 1, 'error', 'null query');
            CONTINUE;
        END IF;

        BEGIN
            PERFORM pdb_cypher(query_text);
            succeeded := succeeded + 1;
        EXCEPTION
            WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
            WHEN OTHERS THEN
            failed := failed + 1;
            errors := errors || jsonb_build_object(
                'index', total - 1,
                'query', query_text,
                'error', SQLERRM
            );
        END;
    END LOOP;

    elapsed_ms := extract(epoch FROM (clock_timestamp() - elapsed_start)) * 1000;

    RETURN jsonb_build_object(
        'total', total,
        'succeeded', succeeded,
        'failed', failed,
        'errors', errors,
        'elapsed_ms', round(elapsed_ms::numeric, 3)
    );
END;
$$;

COMMENT ON FUNCTION pdb_merge_batch(JSONB) IS
'Execute multiple Cypher MERGE queries in a single batch transaction.

Processes an array of Cypher query strings or objects with a "query" field.
All queries run within a single transaction for atomicity and plan reuse.
Errors in individual queries are captured without aborting the batch,
except a privilege refusal (42501), a cancel or statement timeout (57014)
and a serialization failure or deadlock (class 40): those raise.

Parameters:
  p_queries: JSON array of query strings or {"query": "..."} objects

Returns JSONB with: total, succeeded, failed, errors array, elapsed_ms

Examples:
  SELECT pdb_merge_batch(''["MERGE (n:User {name: \\\"Alice\\\"})", "MERGE (n:User {name: \\\"Bob\\\"})"]'');
';

-- ============================================================================
-- IF CHANGED — Skip unnecessary writes in MERGE/UPSERT
-- ============================================================================

-- Diff two JSONB property objects
CREATE OR REPLACE FUNCTION pdb_diff_properties(p_old JSONB, p_new JSONB)
RETURNS JSONB
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    changed JSONB := '{}'::jsonb;
    added JSONB := '{}'::jsonb;
    removed JSONB := '{}'::jsonb;
    key TEXT;
BEGIN
    -- Find changed and added keys
    FOR key IN SELECT * FROM jsonb_object_keys(p_new)
    LOOP
        IF NOT p_old ? key THEN
            added := added || jsonb_build_object(key, p_new -> key);
        ELSIF (p_old -> key)::text IS DISTINCT FROM (p_new -> key)::text THEN
            changed := changed || jsonb_build_object(key,
                jsonb_build_object('old', p_old -> key, 'new', p_new -> key));
        END IF;
    END LOOP;

    -- Find removed keys
    FOR key IN SELECT * FROM jsonb_object_keys(p_old)
    LOOP
        IF NOT p_new ? key THEN
            removed := removed || jsonb_build_object(key, p_old -> key);
        END IF;
    END LOOP;

    RETURN jsonb_build_object(
        'has_changes', (changed != '{}'::jsonb OR added != '{}'::jsonb OR removed != '{}'::jsonb),
        'changed', changed,
        'added', added,
        'removed', removed
    );
END;
$$;

COMMENT ON FUNCTION pdb_diff_properties(JSONB, JSONB) IS
'Compare two JSONB property objects and return the differences.

Returns a JSONB object with:
  has_changes - boolean indicating if any differences exist
  changed     - keys with different values (old/new pairs)
  added       - keys only in new
  removed     - keys only in old

Examples:
  SELECT pdb_diff_properties(''{"a":1,"b":2}'', ''{"a":1,"b":3,"c":4}'');
';

-- Merge upsert with change detection (IF CHANGED)
CREATE OR REPLACE FUNCTION pdb_merge_upsert_changed(
    p_label TEXT,
    p_key_prop TEXT,
    p_data JSONB
)
RETURNS JSONB
LANGUAGE sql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT _pdb_merge_upsert(p_label, p_key_prop, p_data, true);
$$;

COMMENT ON FUNCTION pdb_merge_upsert_changed(TEXT, TEXT, JSONB) IS
'Batch upsert with IF CHANGED optimization — skip writes when values unchanged.

Like pdb_merge_upsert (the same match, graph, ids and lock) but writes a
matched node only when the item changes at least one of its values.
Reduces WAL writes and trigger cascades for idempotent data loads.

Parameters:
  p_label:    Node label for matching
  p_key_prop: Property key used for matching
  p_data:     JSON array of property objects

Returns JSONB with: total, created, updated, skipped, elapsed_ms

Examples:
  SELECT pdb_merge_upsert_changed(''User'', ''email'', ''[{"email":"a@b.com","name":"Alice"}]'');
';

-- ============================================================================
-- Full-Text Index Management
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_create_text_index(
    p_table_name text,
    p_column_name text,
    p_index_type text DEFAULT 'gin'
)
RETURNS text
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_idx_name text;
BEGIN
    -- Validate inputs
    IF p_table_name !~ '^[a-zA-Z_][a-zA-Z0-9_]*$' THEN
        RAISE EXCEPTION 'Invalid table name: %', p_table_name;
    END IF;
    IF p_column_name !~ '^[a-zA-Z_][a-zA-Z0-9_]*$' THEN
        RAISE EXCEPTION 'Invalid column name: %', p_column_name;
    END IF;
    IF p_index_type NOT IN ('gin', 'gist') THEN
        RAISE EXCEPTION 'index_type must be ''gin'' or ''gist'', got: %', p_index_type;
    END IF;

    v_idx_name := 'idx_' || p_table_name || '_' || p_column_name || '_text_' || p_index_type;

    EXECUTE format(
        'CREATE INDEX IF NOT EXISTS %I ON %I USING %s (to_tsvector(''english'', COALESCE(%I, '''')))',
        v_idx_name, p_table_name, p_index_type, p_column_name
    );

    RETURN v_idx_name;
END;
$$;

-- The rows of pdb_fulltext_list_indexes: every full-text index of the
-- database, the registered node indexes read from their registry.
CREATE OR REPLACE FUNCTION pdb_list_fulltext_indexes()
RETURNS TABLE(index_name text, table_name text, index_definition text)
LANGUAGE SQL STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT f.index_name, f.table_name, f.index_definition
    FROM pdb_fulltext_list_indexes() f;
$$;
