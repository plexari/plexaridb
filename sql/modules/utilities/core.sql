-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================

-- C function pdb_estimate registered via CREATE EXTENSION

-- C function pdb_estimate_all registered via CREATE EXTENSION

-- C function pdb_version registered via CREATE EXTENSION

-- C function pdb_check_version registered via CREATE EXTENSION


-- C function pdb_prewarm registered via CREATE EXTENSION

-- C function pdb_neighbors registered via CREATE EXTENSION

-- ============================================================================
-- Cypher Query Language Functions
-- ============================================================================

-- C function pdb_cypher_lex registered via CREATE EXTENSION

-- C function pdb_cypher_parse registered via CREATE EXTENSION

-- C function pdb_cypher_parse_check registered via CREATE EXTENSION

-- C function pdb_cypher_lint registered via CREATE EXTENSION

-- C function pdb_cypher_explain registered via CREATE EXTENSION

-- C function pdb_cypher registered via CREATE EXTENSION

-- C function pdb_cypher_profile registered via CREATE EXTENSION

-- C function pdb_cypher_cache_stats registered via CREATE EXTENSION

-- C function pdb_cypher_cache_clear registered via CREATE EXTENSION

-- ============================================================================
-- STREAMING CURSOR API
-- ============================================================================
-- Cursor-based streaming for large Cypher result sets.
-- Allows incremental fetching without materializing all rows at once.
-- Usage:
--   SELECT pdb_cypher_cursor_open('c1', 'MATCH (n) RETURN n');
--   SELECT * FROM pdb_cypher_cursor_fetch('c1', 100);
--   SELECT * FROM pdb_cypher_cursor_fetch('c1', 100);  -- next batch
--   SELECT pdb_cypher_cursor_close('c1');

-- POSIX shell single-quote escape.  quote_literal() is for SQL strings —
-- in shell, embedded `'` ends the quoted argument rather than escaping.
-- The safe pattern is to close the quote, emit `\'`, and reopen: a literal
-- `'` becomes `'\''`.  Use this whenever splicing untrusted text into a
-- shell command (e.g. inside COPY ... FROM PROGRAM).
CREATE OR REPLACE FUNCTION pdb_shell_quote(s TEXT)
RETURNS TEXT
LANGUAGE sql IMMUTABLE STRICT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT '''' || replace($1, '''', '''\''''') || '''';
$$;

COMMENT ON FUNCTION pdb_shell_quote(TEXT) IS
'POSIX-safe shell single-quote escape. Use instead of quote_literal()
whenever splicing untrusted text into a COPY ... FROM PROGRAM command —
quote_literal() doubles single quotes (SQL semantics) which in shell
produces two adjacent strings rather than an escaped quote.';

CREATE OR REPLACE FUNCTION pdb_cypher_cursor_open(
    cursor_name TEXT,
    query TEXT,
    params JSONB DEFAULT NULL
) RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    safe_name TEXT;
BEGIN
    -- Validate cursor name (alphanumeric + underscore only)
    IF cursor_name !~ '^[a-zA-Z_][a-zA-Z0-9_]*$' THEN
        RAISE EXCEPTION 'invalid cursor name: %. Use alphanumeric characters and underscores only.', cursor_name;
    END IF;
    safe_name := quote_ident(cursor_name);

    -- Open a scrollable cursor over the Cypher query results
    -- The cursor runs the query at its first fetch; a text that does not
    -- parse is refused here, where the caller asked for it.
    PERFORM pdb_cypher_require(query, 'query');
    PERFORM pdb_json_require(params, 'object', 'params');
    IF params IS NULL THEN
        EXECUTE format('DECLARE %s CURSOR FOR SELECT * FROM pdb_cypher(%L)', safe_name, query);
    ELSE
        EXECUTE format('DECLARE %s CURSOR FOR SELECT * FROM pdb_cypher(%L, %L::jsonb)', safe_name, query, params::text);
    END IF;

    RETURN jsonb_build_object('cursor', cursor_name, 'status', 'open');
END;
$$;

CREATE OR REPLACE FUNCTION pdb_cypher_cursor_fetch(
    cursor_name TEXT,
    batch_size INT DEFAULT 100
) RETURNS SETOF JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    safe_name TEXT;
    rec RECORD;
BEGIN
    IF cursor_name !~ '^[a-zA-Z_][a-zA-Z0-9_]*$' THEN
        RAISE EXCEPTION 'invalid cursor name: %', cursor_name;
    END IF;
    safe_name := quote_ident(cursor_name);

    IF batch_size < 1 THEN
        batch_size := 1;
    ELSIF batch_size > 10000 THEN
        batch_size := 10000;
    END IF;

    FOR rec IN EXECUTE format('FETCH %s FROM %s', batch_size, safe_name)
    LOOP
        RETURN NEXT rec.pdb_cypher;
    END LOOP;
    RETURN;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_cypher_cursor_close(
    cursor_name TEXT
) RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    safe_name TEXT;
BEGIN
    IF cursor_name !~ '^[a-zA-Z_][a-zA-Z0-9_]*$' THEN
        RAISE EXCEPTION 'invalid cursor name: %', cursor_name;
    END IF;
    safe_name := quote_ident(cursor_name);

    EXECUTE format('CLOSE %s', safe_name);
    RETURN jsonb_build_object('cursor', cursor_name, 'status', 'closed');
END;
$$;

-- ============================================================================
-- ALGORITHM OBJECT CAPACITY TRACKING
-- ============================================================================
-- Per-algorithm object-count limits for predictable memory usage.
-- Algorithms check capacity before allocating large data structures.
-- ============================================================================

-- A table that the install script fills with built-in rows, and that a
-- user may add to or change, marks its built-in rows is_default.  pg_dump
-- writes the rows that are not (sql/dump_manifest.toml), so an untouched
-- built-in row comes from the version that is installed and a row of the
-- user's comes from the dump.  This trigger keeps the mark true: a row
-- that is changed stops being a default, and a row that is inserted takes
-- the place of the default row with its key, which is how a restore puts
-- back a built-in row the user had changed.  Its argument is the key
-- column.
CREATE OR REPLACE FUNCTION _pdb_default_row_gives_way()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF TG_OP = 'UPDATE' THEN
        NEW.is_default := false;
        RETURN NEW;
    END IF;
    IF NOT NEW.is_default THEN
        EXECUTE format('DELETE FROM %I.%I WHERE is_default AND %I = $1',
                       TG_TABLE_SCHEMA, TG_TABLE_NAME, TG_ARGV[0])
          USING to_jsonb(NEW) ->> TG_ARGV[0];
    END IF;
    RETURN NEW;
END $$;

-- Configurable per-algorithm object limits
CREATE TABLE IF NOT EXISTS pdb_algorithm_limits (
    algorithm_name  TEXT PRIMARY KEY,
    max_objects     BIGINT NOT NULL,
    description     TEXT DEFAULT '',
    is_default      BOOLEAN NOT NULL DEFAULT false
);

CREATE OR REPLACE TRIGGER pdb_algorithm_limits_default_gives_way
    BEFORE INSERT ON pdb_algorithm_limits
    FOR EACH ROW EXECUTE FUNCTION _pdb_default_row_gives_way('algorithm_name');
CREATE OR REPLACE TRIGGER pdb_algorithm_limits_default_changed
    BEFORE UPDATE ON pdb_algorithm_limits
    FOR EACH ROW WHEN (OLD.* IS DISTINCT FROM NEW.*)
    EXECUTE FUNCTION _pdb_default_row_gives_way('algorithm_name');

-- Default limits (can be overridden per-algorithm)
INSERT INTO pdb_algorithm_limits (algorithm_name, max_objects, description, is_default)
SELECT v.algorithm_name, v.max_objects, v.description, true FROM (VALUES
    ('pagerank',              500000, 'Max nodes for PageRank computation'),
    ('pagerank_weighted',     500000, 'Max nodes for weighted PageRank'),
    ('pagerank_personalized', 500000, 'Max nodes for personalized PageRank'),
    ('betweenness_centrality', 50000, 'Max nodes for betweenness (O(V*E) complexity)'),
    ('closeness_centrality',   50000, 'Max nodes for closeness (O(V*(V+E)) complexity)'),
    ('eigenvector_centrality', 200000, 'Max nodes for eigenvector centrality'),
    ('harmonic_centrality',    50000, 'Max nodes for harmonic centrality'),
    ('leiden_communities',    500000, 'Max nodes for Leiden community detection'),
    ('louvain_communities',   500000, 'Max nodes for Louvain community detection'),
    ('triangle_count',        200000, 'Max nodes for triangle counting'),
    ('connected_components',  1000000, 'Max nodes for connected components'),
    ('bfs',                   500000, 'Max frontier objects for BFS traversal'),
    ('dfs',                   500000, 'Max frontier objects for DFS traversal'),
    ('dijkstra',              500000, 'Max nodes for Dijkstra shortest path'),
    ('floyd_warshall',         10000, 'Max nodes for Floyd-Warshall (O(V^3) complexity)'),
    ('node2vec',              200000, 'Max nodes for Node2Vec embeddings'),
    ('jaccard_similarity_pairs', 50000, 'Max nodes for pairwise Jaccard (O(N^2) pairs)')
) AS v(algorithm_name, max_objects, description)
ON CONFLICT (algorithm_name) DO NOTHING;

-- Check if an algorithm can run on the current graph
CREATE OR REPLACE FUNCTION pdb_check_algorithm_capacity(
    p_algorithm TEXT,
    p_object_count BIGINT DEFAULT NULL
) RETURNS BOOLEAN
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_max BIGINT;
    v_count BIGINT;
    v_algo TEXT;
BEGIN
    -- Normalize algorithm name
    v_algo := lower(regexp_replace(p_algorithm, '^pdb_', ''));

    -- Look up limit
    SELECT max_objects INTO v_max
    FROM pdb_algorithm_limits
    WHERE algorithm_name = v_algo;

    -- No limit configured = allowed
    IF v_max IS NULL THEN
        RETURN true;
    END IF;

    -- Use provided count or query actual graph size
    IF p_object_count IS NOT NULL THEN
        v_count := p_object_count;
    ELSE
        SELECT COUNT(*) INTO v_count FROM pdb_nodes;
    END IF;

    IF v_count > v_max THEN
        RAISE EXCEPTION 'Algorithm "%" capacity exceeded: % objects > limit of %. '
            'Increase limit with: UPDATE pdb_algorithm_limits SET max_objects = <new_limit> WHERE algorithm_name = ''%''',
            v_algo, v_count, v_max, v_algo
        USING ERRCODE = 'program_limit_exceeded';
    END IF;

    RETURN true;
END;
$$;

COMMENT ON FUNCTION pdb_check_algorithm_capacity(TEXT, BIGINT) IS
'Check if an algorithm can run within its configured object-count limit.

Raises an error if the current graph size exceeds the algorithm''s limit.
Returns true if within capacity.

Parameters:
  p_algorithm: Algorithm name (e.g., ''pagerank'', ''betweenness_centrality'')
  p_object_count: Optional explicit count (default: uses node count from pdb_nodes)

Examples:
  SELECT pdb_check_algorithm_capacity(''pagerank'');
  SELECT pdb_check_algorithm_capacity(''floyd_warshall'', 50000);
';

-- Set algorithm capacity limit
CREATE OR REPLACE FUNCTION pdb_set_algorithm_limit(
    p_algorithm TEXT,
    p_max_objects BIGINT,
    p_description TEXT DEFAULT NULL
) RETURNS VOID
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_algo TEXT;
BEGIN
    v_algo := lower(regexp_replace(p_algorithm, '^pdb_', ''));

    -- The update comes first: an insert would take the place of a built-in
    -- row and lose its description.
    UPDATE pdb_algorithm_limits
       SET max_objects = p_max_objects,
           description = COALESCE(p_description, description)
     WHERE algorithm_name = v_algo;
    IF NOT FOUND THEN
        INSERT INTO pdb_algorithm_limits (algorithm_name, max_objects, description)
        VALUES (v_algo, p_max_objects, COALESCE(p_description, ''))
        ON CONFLICT (algorithm_name)
        DO UPDATE SET max_objects = p_max_objects,
                      description = COALESCE(p_description, pdb_algorithm_limits.description);
    END IF;
END;
$$;

COMMENT ON FUNCTION pdb_set_algorithm_limit(TEXT, BIGINT, TEXT) IS
'Set or update the object-count limit for an algorithm.

Examples:
  SELECT pdb_set_algorithm_limit(''pagerank'', 1000000);
  SELECT pdb_set_algorithm_limit(''floyd_warshall'', 5000, ''Keep low — O(V^3) memory'');
';

-- Report current capacity status for all algorithms
CREATE OR REPLACE FUNCTION pdb_algorithm_capacity_report()
RETURNS TABLE (
    algorithm TEXT,
    max_objects BIGINT,
    current_nodes BIGINT,
    current_edges BIGINT,
    within_capacity BOOLEAN,
    headroom_pct NUMERIC,
    description TEXT
)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_nodes BIGINT;
    v_edges BIGINT;
BEGIN
    SELECT COUNT(*) INTO v_nodes FROM pdb_nodes;
    SELECT COUNT(*) INTO v_edges FROM pdb_edges;

    RETURN QUERY
    SELECT
        al.algorithm_name,
        al.max_objects,
        v_nodes,
        v_edges,
        v_nodes <= al.max_objects,
        CASE WHEN al.max_objects > 0
             THEN ROUND(((al.max_objects - v_nodes)::NUMERIC / al.max_objects) * 100, 1)
             ELSE 0.0 END,
        al.description
    FROM pdb_algorithm_limits al
    ORDER BY
        (v_nodes <= al.max_objects) ASC,  -- over-capacity first
        al.algorithm_name;
END;
$$;

COMMENT ON FUNCTION pdb_algorithm_capacity_report() IS
'Report capacity status for all configured algorithms.

Shows current graph size vs configured limits, headroom percentage,
and whether each algorithm is within capacity.

Examples:
  SELECT * FROM pdb_algorithm_capacity_report();
  SELECT * FROM pdb_algorithm_capacity_report() WHERE NOT within_capacity;
';

-- Remove an algorithm limit
CREATE OR REPLACE FUNCTION pdb_remove_algorithm_limit(p_algorithm TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_algo TEXT;
    v_deleted BOOLEAN;
BEGIN
    v_algo := lower(regexp_replace(p_algorithm, '^pdb_', ''));

    DELETE FROM pdb_algorithm_limits WHERE algorithm_name = v_algo;
    v_deleted := FOUND;

    RETURN v_deleted;
END;
$$;

COMMENT ON FUNCTION pdb_remove_algorithm_limit(TEXT) IS
'Remove the object-count limit for an algorithm (allows unlimited).

Examples:
  SELECT pdb_remove_algorithm_limit(''pagerank'');
';

-- ============================================================================
-- Fuzzy String Matching
-- ============================================================================
-- Graph-aware fuzzy search functions using pg_trgm similarity.
-- Provides SQL-level fuzzy search on node/edge properties, index helpers,
-- and neighborhood-scoped fuzzy search.
-- ============================================================================

-- The schema a companion extension (pg_trgm, pgcrypto) is installed in.
-- The functions here pin their search_path to this extension's schema, so
-- they cannot see a companion that lives in another one, and PostgreSQL
-- installs these wherever the administrator chose.  A function that needs
-- one asks for its schema here and names the companion's functions with
-- it.  When the companion is absent, the error says which extension to
-- create and which function asked.
CREATE OR REPLACE FUNCTION _pdb_companion_schema(p_extension TEXT, p_caller TEXT)
RETURNS TEXT
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_schema TEXT;
BEGIN
    SELECT n.nspname INTO v_schema
      FROM pg_catalog.pg_extension e
      JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
     WHERE e.extname = p_extension;
    IF v_schema IS NULL THEN
        RAISE EXCEPTION '% requires the % extension', p_caller, p_extension
            USING ERRCODE = 'undefined_function',
                  HINT = format('Run: CREATE EXTENSION %I', p_extension);
    END IF;
    RETURN v_schema;
END;
$$;

COMMENT ON FUNCTION _pdb_companion_schema(TEXT, TEXT) IS
'Schema of a companion extension (pg_trgm, pgcrypto); raises an error naming the extension when it is not installed.';

-- Search nodes by fuzzy property match
CREATE OR REPLACE FUNCTION pdb_fuzzy_search_nodes(
    p_query TEXT,
    p_property TEXT DEFAULT 'name',
    p_threshold REAL DEFAULT 0.3,
    p_limit INTEGER DEFAULT 20,
    p_label_filter TEXT DEFAULT NULL
)
RETURNS TABLE(node_id BIGINT, node_type TEXT, property_value TEXT, similarity REAL)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY EXECUTE format(
        'SELECT
             n.node_id,
             n.node_type,
             (n.properties->>$2)::TEXT AS property_value,
             %1$I.similarity(n.properties->>$2, $1)::REAL AS sim
         FROM pdb_nodes n
         WHERE n.properties ? $2
           AND %1$I.similarity(n.properties->>$2, $1) >= $3
           AND ($5 IS NULL OR $5 = ANY(n.node_labels))
         ORDER BY sim DESC
         LIMIT $4',
        _pdb_companion_schema('pg_trgm', 'pdb_fuzzy_search_nodes'))
    USING p_query, p_property, p_threshold, p_limit, p_label_filter;
END;
$$;

COMMENT ON FUNCTION pdb_fuzzy_search_nodes(TEXT, TEXT, REAL, INTEGER, TEXT) IS
'Fuzzy search nodes by property value using trigram similarity.

Parameters:
  p_query        — search text
  p_property     — JSONB property key to match against (default ''name'')
  p_threshold    — minimum similarity (0.0-1.0, default 0.3)
  p_limit        — max results (default 20)
  p_label_filter — optional node label filter

Examples:
  SELECT * FROM pdb_fuzzy_search_nodes(''Alic'');
  SELECT * FROM pdb_fuzzy_search_nodes(''database'', ''description'', 0.2, 10);
  SELECT * FROM pdb_fuzzy_search_nodes(''Jon'', ''name'', 0.4, 5, ''Person'');
';

-- Search edges by fuzzy property match
CREATE OR REPLACE FUNCTION pdb_fuzzy_search_edges(
    p_query TEXT,
    p_property TEXT DEFAULT 'name',
    p_threshold REAL DEFAULT 0.3,
    p_limit INTEGER DEFAULT 20,
    p_edge_type_filter TEXT DEFAULT NULL
)
RETURNS TABLE(edge_id BIGINT, from_node BIGINT, to_node BIGINT, edge_type TEXT,
              property_value TEXT, similarity REAL)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY EXECUTE format(
        'SELECT
             e.edge_id,
             e.from_node,
             e.to_node,
             e.edge_type,
             (e.properties->>$2)::TEXT AS property_value,
             %1$I.similarity(e.properties->>$2, $1)::REAL AS sim
         FROM plexaridb._pdb_scope_edges() e
         WHERE e.properties ? $2
           AND %1$I.similarity(e.properties->>$2, $1) >= $3
           AND ($5 IS NULL OR e.edge_type = $5)
         ORDER BY sim DESC
         LIMIT $4',
        _pdb_companion_schema('pg_trgm', 'pdb_fuzzy_search_edges'))
    USING p_query, p_property, p_threshold, p_limit, p_edge_type_filter;
END;
$$;

COMMENT ON FUNCTION pdb_fuzzy_search_edges(TEXT, TEXT, REAL, INTEGER, TEXT) IS
'Fuzzy search edges by property value using trigram similarity.

Parameters:
  p_query             — search text
  p_property          — JSONB property key to match against (default ''name'')
  p_threshold         — minimum similarity (0.0-1.0, default 0.3)
  p_limit             — max results (default 20)
  p_edge_type_filter  — optional edge type filter

Examples:
  SELECT * FROM pdb_fuzzy_search_edges(''friend'', ''label'');
';

-- Create a trigram index on a property for faster fuzzy search
CREATE OR REPLACE FUNCTION pdb_create_fuzzy_index(
    p_property TEXT,
    p_target TEXT DEFAULT 'nodes'
)
RETURNS TEXT
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    tbl TEXT;
    idx_name TEXT;
BEGIN
    -- Validate property name (prevent injection)
    IF p_property !~ '^[a-zA-Z_][a-zA-Z0-9_]*$' THEN
        RAISE EXCEPTION 'Invalid property name: %', p_property;
    END IF;

    -- Validate target.  Neither takes the index: pdb_nodes and the edge
    -- payload are served by the graph store, which cannot build one.  Fuzzy
    -- search reads the property without it.
    IF p_target = 'nodes' THEN
        RAISE EXCEPTION 'node property indexes are not supported: pdb_nodes is served by the graph store'
            USING ERRCODE = 'feature_not_supported',
                  HINT = 'Fuzzy search reads the property without an index; a property read often can be registered as a typed column with pdb_store_register_node_column().';
    ELSIF p_target = 'edges' THEN
        RAISE EXCEPTION 'edge property indexes are not supported: the edge payload is served by the graph store'
            USING ERRCODE = 'feature_not_supported',
                  HINT = 'Register the property with pdb_store_register_hot_edge_property(prop_key, edge_type) to read it from the store''s hot columns.';
    ELSE
        RAISE EXCEPTION 'Target must be ''nodes'' or ''edges'', got: %', p_target;
    END IF;

    idx_name := 'idx_' || tbl || '_' || p_property || '_fuzzy';

    -- Create GIN index with trigram ops
    EXECUTE format(
        'CREATE INDEX IF NOT EXISTS %I ON %I USING GIN ((properties->>%L) gin_trgm_ops)',
        idx_name, tbl, p_property
    );

    RETURN idx_name;
END;
$$;

COMMENT ON FUNCTION pdb_create_fuzzy_index(TEXT, TEXT) IS
'Create a trigram (GIN) index on a JSONB property for faster fuzzy search.

Requires pg_trgm extension. Creates index on (properties->>property) with gin_trgm_ops.

Parameters:
  p_property — JSONB property key to index
  p_target   — ''nodes'' or ''edges'' (default ''nodes'')

Returns: the index name created.

Examples:
  SELECT pdb_create_fuzzy_index(''name'');
  SELECT pdb_create_fuzzy_index(''description'', ''edges'');
';

-- Drop a fuzzy index
CREATE OR REPLACE FUNCTION pdb_drop_fuzzy_index(
    p_property TEXT,
    p_target TEXT DEFAULT 'nodes'
)
RETURNS BOOLEAN
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    tbl TEXT;
    idx_name TEXT;
BEGIN
    IF p_target = 'nodes' THEN tbl := 'pdb_nodes';
    ELSIF p_target = 'edges' THEN tbl := 'pdb_edges';
    ELSE RAISE EXCEPTION 'Target must be ''nodes'' or ''edges''';
    END IF;

    idx_name := 'idx_' || tbl || '_' || p_property || '_fuzzy';
    EXECUTE format('DROP INDEX IF EXISTS %I', idx_name);
    RETURN true;
END;
$$;

COMMENT ON FUNCTION pdb_drop_fuzzy_index(TEXT, TEXT) IS
'Drop a trigram fuzzy index created by pdb_create_fuzzy_index.

Examples:
  SELECT pdb_drop_fuzzy_index(''name'');
';

-- List existing fuzzy (trigram) indexes
CREATE OR REPLACE FUNCTION pdb_list_fuzzy_indexes()
RETURNS TABLE(index_name TEXT, table_name TEXT, index_definition TEXT)
LANGUAGE SQL STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT
        indexname::TEXT AS index_name,
        tablename::TEXT AS table_name,
        indexdef::TEXT AS index_definition
    FROM pg_indexes
    WHERE schemaname = 'plexaridb'
      AND tablename IN ('pdb_nodes', 'pdb_edge_payload')
      AND indexdef LIKE '%gin_trgm_ops%'
    ORDER BY tablename, indexname;
$$;

COMMENT ON FUNCTION pdb_list_fuzzy_indexes() IS
'List all trigram (fuzzy) indexes on graph node and edge tables.

Examples:
  SELECT * FROM pdb_list_fuzzy_indexes();
';

-- ============================================================================
-- Estimate Counts
-- ============================================================================

-- The count of nodes, of one label (node_type) when a label is given.  A
-- NULL label, or none, filters nothing.
CREATE OR REPLACE FUNCTION pdb_estimate_node_count(label text DEFAULT NULL)
RETURNS bigint
LANGUAGE SQL STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT count(*) FROM pdb_nodes WHERE label IS NULL OR node_type = label;
$$;

-- The count of relationships, of one type when a type is given; a NULL
-- type, or none, filters nothing.
CREATE OR REPLACE FUNCTION pdb_estimate_edge_count(etype text DEFAULT NULL)
RETURNS bigint
LANGUAGE SQL STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT count(*) FROM pdb_edges WHERE etype IS NULL OR edge_type = etype;
$$;

CREATE OR REPLACE FUNCTION pdb_nodes_total()
RETURNS bigint
LANGUAGE SQL STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT pdb_estimate_node_count();
$$;

CREATE OR REPLACE FUNCTION pdb_edges_total()
RETURNS bigint
LANGUAGE SQL STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT pdb_estimate_edge_count();
$$;

-- ============================================================================
-- Cypher UDF Management
-- ============================================================================

-- Registers a Cypher function, or replaces one of the same name.  The C
-- function behind it refuses a name that is not two or more identifiers
-- joined by dots (as Neo4j does, a user function may not sit in the root
-- namespace, where Cypher's own functions are), a negative parameter
-- count, and a body that does not parse as one Cypher expression.  The
-- search path is pinned because the C function names pdb_cypher_udfs
-- without a schema.
CREATE OR REPLACE FUNCTION pdb_register_cypher_function(
    p_name text,
    p_body text,
    p_param_count integer DEFAULT 0,
    p_description text DEFAULT ''
)
RETURNS void
LANGUAGE C VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_register_cypher_function';

COMMENT ON FUNCTION pdb_register_cypher_function(text, text, integer, text) IS
    'Registers a user Cypher function, or replaces one of the same name.  The name has a namespace, as in Neo4j: two or more identifiers joined by dots, such as my.greeting; an undotted name is refused, since Cypher''s own functions own the root namespace.  The body is one Cypher expression that names its arguments $1, $2 and so on, and must parse.  Call it from Cypher by name: RETURN my.greeting().';

CREATE OR REPLACE FUNCTION pdb_drop_cypher_function(p_name text)
RETURNS void
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    DELETE FROM pdb_cypher_udfs WHERE func_name = p_name;
    IF NOT FOUND THEN
        RAISE NOTICE 'Cypher function "%" not found', p_name;
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_list_cypher_functions()
RETURNS TABLE(func_name text, body text, param_count integer, description text, created_at timestamp)
LANGUAGE SQL STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT u.func_name, u.body, u.param_count, u.description, u.created_at
    FROM pdb_cypher_udfs u
    ORDER BY u.func_name;
$$;
