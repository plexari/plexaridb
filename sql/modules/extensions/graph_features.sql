-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Label Index Utility
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_suggest_indexes()
RETURNS TABLE(label TEXT, node_count BIGINT, selectivity NUMERIC, has_index BOOLEAN) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    total_nodes BIGINT;
BEGIN
    SELECT count(*) INTO total_nodes FROM pdb_nodes;
    IF total_nodes = 0 THEN
        RETURN;
    END IF;

    RETURN QUERY
    SELECT
        unnested.lbl AS label,
        count(*)::BIGINT AS node_count,
        round(count(*)::NUMERIC / total_nodes, 4) AS selectivity,
        EXISTS(
            SELECT 1 FROM pg_indexes
            WHERE indexname = 'idx_pdb_nodes_label_' || lower(unnested.lbl)
        ) AS has_index
    FROM pdb_nodes, unnest(node_labels) AS unnested(lbl)
    GROUP BY unnested.lbl
    ORDER BY count(*) ASC;
END;
$$ LANGUAGE plpgsql;

-- ============================================================================
-- Materialized Graph Views
-- ============================================================================


-- ============================================================================
-- Dynamic Embedding Recomputation
-- Auto-recompute vector embeddings when nodes/edges change.
-- ============================================================================


-- ============================================================================
-- Property Graph Metadata (CREATE PROPERTY GRAPH emulation)
-- ============================================================================


-- Insert 'default' graph that represents the entire pdb_nodes/pdb_edges store
INSERT INTO pdb_property_graphs (graph_name, description)
VALUES ('default', 'Default property graph over all pdb_nodes and pdb_edges')
ON CONFLICT DO NOTHING;

-- ============================================================================
-- SQL/PGQ DDL: CREATE PROPERTY GRAPH (PostgreSQL 19 syntax acceptance)
--
-- PG19 ships SQL/PGQ's CREATE PROPERTY GRAPH as a real DDL statement that maps
-- existing tables into a graph (VERTEX TABLES / EDGE TABLES).  The function
-- here accepts that exact clause syntax as a string and routes it onto
-- PlexariDB's Mapped Graph engine (pdb_mapped_graph_create /
-- _add_relation), so a definition written for PG19 ports over and gets the
-- graph store's fast paths, the algorithm library, variable-length
-- traversal, and Bolt.
--
-- This is the function form: the DDL is passed inside a function call.  The
-- bare CREATE PROPERTY GRAPH statement is not intercepted.
--
-- Querying the result: SET plexaridb.current_graph = '<name>', then use
-- pdb_cypher(...) / pdb_graph_table(...) as normal.
-- ============================================================================

-- Internal: extract the parenthesised body of a "<keyword> (...)" clause from a
-- DDL string, honouring nested parens. Returns NULL when the keyword is absent.
CREATE OR REPLACE FUNCTION pdb__pgq_clause_body(p_ddl TEXT, p_keyword TEXT)
RETURNS TEXT
LANGUAGE plpgsql IMMUTABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $fn$
DECLARE
    kw_pos   INT;
    open_pos INT;
    depth    INT := 0;
    i        INT;
    ch       TEXT;
BEGIN
    kw_pos := POSITION(UPPER(p_keyword) IN UPPER(p_ddl));
    IF kw_pos = 0 THEN
        RETURN NULL;
    END IF;

    open_pos := POSITION('(' IN SUBSTRING(p_ddl FROM kw_pos)) + kw_pos - 1;
    IF open_pos < kw_pos THEN
        RETURN NULL;
    END IF;

    i := open_pos;
    WHILE i <= LENGTH(p_ddl) LOOP
        ch := SUBSTRING(p_ddl FROM i FOR 1);
        IF ch = '(' THEN
            depth := depth + 1;
        ELSIF ch = ')' THEN
            depth := depth - 1;
            IF depth = 0 THEN
                RETURN TRIM(SUBSTRING(p_ddl FROM open_pos + 1 FOR i - open_pos - 1));
            END IF;
        END IF;
        i := i + 1;
    END LOOP;

    RAISE EXCEPTION 'CREATE PROPERTY GRAPH: unbalanced parentheses after %', p_keyword;
END;
$fn$;

-- Internal: split a clause body on top-level commas (depth-0 only), so a comma
-- inside PROPERTIES (...) or KEY (...) does not split an item.
CREATE OR REPLACE FUNCTION pdb__pgq_split_items(p_body TEXT)
RETURNS SETOF TEXT
LANGUAGE plpgsql IMMUTABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $fn$
DECLARE
    depth INT := 0;
    i     INT := 1;
    start INT := 1;
    ch    TEXT;
BEGIN
    WHILE i <= LENGTH(p_body) LOOP
        ch := SUBSTRING(p_body FROM i FOR 1);
        IF ch = '(' THEN
            depth := depth + 1;
        ELSIF ch = ')' THEN
            depth := depth - 1;
        ELSIF ch = ',' AND depth = 0 THEN
            RETURN NEXT TRIM(SUBSTRING(p_body FROM start FOR i - start));
            start := i + 1;
        END IF;
        i := i + 1;
    END LOOP;
    IF TRIM(SUBSTRING(p_body FROM start)) <> '' THEN
        RETURN NEXT TRIM(SUBSTRING(p_body FROM start));
    END IF;
END;
$fn$;

-- Internal: pull the column list out of a "<keyword> ( a, b )" fragment as a
-- text[]. Returns NULL when the keyword is absent.
CREATE OR REPLACE FUNCTION pdb__pgq_cols(p_item TEXT, p_keyword TEXT)
RETURNS TEXT[]
LANGUAGE plpgsql IMMUTABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $fn$
DECLARE
    body TEXT;
BEGIN
    body := pdb__pgq_clause_body(p_item, p_keyword);
    IF body IS NULL THEN
        RETURN NULL;
    END IF;
    RETURN (SELECT array_agg(TRIM(c)) FROM regexp_split_to_table(body, ',') AS c
            WHERE TRIM(c) <> '');
END;
$fn$;

-- Public: accept a PG19 CREATE PROPERTY GRAPH statement (as text) and build the
-- equivalent Mapped Graph. Returns the graph name.
CREATE OR REPLACE FUNCTION pdb_create_property_graph_ddl(p_ddl TEXT)
RETURNS TEXT
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $fn$
DECLARE
    ddl          TEXT := TRIM(regexp_replace(p_ddl, ';\s*$', ''));
    graph_name   TEXT;
    vbody        TEXT;
    ebody        TEXT;
    item         TEXT;
    -- vertex parse
    v_table      TEXT;
    v_label      TEXT;
    v_keys       TEXT[];
    v_props      TEXT[];
    -- edge parse
    e_table      TEXT;
    e_label      TEXT;
    e_src_ref    TEXT;   -- table named by SOURCE ... REFERENCES
    e_dst_ref    TEXT;   -- table named by DESTINATION ... REFERENCES
    e_dst_key    TEXT[]; -- the FK columns on the edge/source table -> destination
    m            TEXT[];
BEGIN
    -- Header: CREATE PROPERTY GRAPH <name> ...
    m := regexp_match(ddl, '^\s*CREATE\s+PROPERTY\s+GRAPH\s+("?[A-Za-z_][A-Za-z0-9_]*"?)',
                      'i');
    IF m IS NULL THEN
        RAISE EXCEPTION 'not a CREATE PROPERTY GRAPH statement'
            USING HINT = 'Expected: CREATE PROPERTY GRAPH <name> VERTEX TABLES (...) EDGE TABLES (...)';
    END IF;
    graph_name := TRIM(BOTH '"' FROM m[1]);

    vbody := pdb__pgq_clause_body(ddl, 'VERTEX TABLES');
    IF vbody IS NULL THEN
        RAISE EXCEPTION 'CREATE PROPERTY GRAPH %: missing VERTEX TABLES clause', graph_name;
    END IF;
    ebody := pdb__pgq_clause_body(ddl, 'EDGE TABLES');   -- optional

    -- ----- VERTEX TABLES -----
    -- item grammar: <table> [KEY (cols)] [LABEL <name>] [PROPERTIES (cols)]
    FOR item IN SELECT * FROM pdb__pgq_split_items(vbody) LOOP
        v_table := (regexp_match(item, '^\s*("?[A-Za-z_][A-Za-z0-9_."]*"?)'))[1];
        v_table := TRIM(BOTH '"' FROM v_table);

        v_label := (regexp_match(item, '\mLABEL\s+("?[A-Za-z_][A-Za-z0-9_]*"?)', 'i'))[1];
        IF v_label IS NOT NULL THEN
            v_label := TRIM(BOTH '"' FROM v_label);
        END IF;

        v_keys  := pdb__pgq_cols(item, 'KEY');
        v_props := pdb__pgq_cols(item, 'PROPERTIES');

        -- KEY is optional in the standard (defaults to the table PK). Resolve
        -- the PK via the table's regclass (handles schema-qualified or bare
        -- names, honouring search_path for the unqualified case).
        IF v_keys IS NULL THEN
            SELECT array_agg(a.attname ORDER BY k.ord)
              INTO v_keys
              FROM pg_constraint c
              CROSS JOIN LATERAL unnest(c.conkey) WITH ORDINALITY AS k(attnum, ord)
              JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = k.attnum
             WHERE c.contype = 'p'
               AND c.conrelid = to_regclass(v_table);
            IF v_keys IS NULL THEN
                RAISE EXCEPTION
                    'CREATE PROPERTY GRAPH %: vertex table "%" has no KEY clause and no primary key to default to',
                    graph_name, v_table;
            END IF;
        END IF;

        PERFORM pdb_mapped_graph_create(graph_name, v_table, v_keys,
                                          COALESCE(v_label, v_table), v_props);
    END LOOP;

    -- ----- EDGE TABLES -----
    -- item grammar:
    --   <table> SOURCE KEY (cols) REFERENCES <vt> (cols)
    --           DESTINATION KEY (cols) REFERENCES <vt> (cols)
    --           [LABEL <name>] [PROPERTIES (cols)]
    IF ebody IS NOT NULL THEN
        FOR item IN SELECT * FROM pdb__pgq_split_items(ebody) LOOP
            e_table := (regexp_match(item, '^\s*("?[A-Za-z_][A-Za-z0-9_."]*"?)'))[1];
            e_table := TRIM(BOTH '"' FROM e_table);

            e_label := (regexp_match(item, '\mLABEL\s+("?[A-Za-z_][A-Za-z0-9_]*"?)', 'i'))[1];
            IF e_label IS NOT NULL THEN
                e_label := TRIM(BOTH '"' FROM e_label);
            END IF;

            e_src_ref := (regexp_match(item,
                '\mSOURCE\s+KEY\s*\([^)]*\)\s+REFERENCES\s+("?[A-Za-z_][A-Za-z0-9_."]*"?)', 'i'))[1];
            e_dst_ref := (regexp_match(item,
                '\mDESTINATION\s+KEY\s*\([^)]*\)\s+REFERENCES\s+("?[A-Za-z_][A-Za-z0-9_."]*"?)', 'i'))[1];

            -- The FK columns the *edge/source* row holds pointing at the
            -- destination vertex. In the supported (FK-on-source) shape the
            -- edge table IS the source vertex, and DESTINATION KEY names that
            -- row's columns referencing the destination table.
            e_dst_key := (SELECT array_agg(TRIM(c))
                          FROM regexp_split_to_table(
                                 (regexp_match(item,
                                    '\mDESTINATION\s+KEY\s*\(([^)]*)\)', 'i'))[1],
                                 ',') AS c
                          WHERE TRIM(c) <> '');

            IF e_src_ref IS NULL OR e_dst_ref IS NULL OR e_dst_key IS NULL THEN
                RAISE EXCEPTION
                    'CREATE PROPERTY GRAPH %: edge table "%" must declare SOURCE KEY (...) REFERENCES ... and DESTINATION KEY (...) REFERENCES ...',
                    graph_name, e_table;
            END IF;

            e_src_ref := TRIM(BOTH '"' FROM e_src_ref);
            e_dst_ref := TRIM(BOTH '"' FROM e_dst_ref);

            -- Mapped Graph models an edge as "source-vertex row holds an FK to
            -- the target vertex". That covers the case where the edge table is
            -- the source vertex (e.g. orders.user_id -> users). A standalone
            -- junction table (edge table referenced by neither endpoint) is not
            -- expressible as a single add_relation; reject it explicitly rather
            -- than mistranslate.
            IF e_table <> e_src_ref THEN
                RAISE EXCEPTION
                    'CREATE PROPERTY GRAPH %: edge table "%" is a standalone junction table (SOURCE references "%"), which this translator does not yet map',
                    graph_name, e_table, e_src_ref
                    USING HINT =
                    'Register the junction table as a vertex and add two edges, or use pdb_mapped_graph_add_relation directly. Supported here: an edge table whose SOURCE KEY references its own table (FK-on-row).';
            END IF;

            PERFORM pdb_mapped_graph_add_relation(
                graph_name, e_table, e_dst_key, e_dst_ref,
                COALESCE(e_label, e_table));
        END LOOP;
    END IF;

    RETURN graph_name;
END;
$fn$;

COMMENT ON FUNCTION pdb_create_property_graph_ddl(TEXT) IS
'Accept a PostgreSQL 19 SQL/PGQ "CREATE PROPERTY GRAPH" statement (as text) and
build the equivalent Mapped Graph via pdb_mapped_graph_create/_add_relation.

Supported clause syntax:
  CREATE PROPERTY GRAPH <name>
    VERTEX TABLES ( <table> [KEY (cols)] [LABEL <name>] [PROPERTIES (cols)] , ... )
    EDGE TABLES   ( <table> SOURCE KEY (cols) REFERENCES <vt> (cols)
                            DESTINATION KEY (cols) REFERENCES <vt> (cols)
                            [LABEL <name>] [PROPERTIES (cols)] , ... )

KEY defaults to the vertex table''s primary key when omitted. Edge tables must
be the FK-on-source-vertex shape (SOURCE references the edge table''s own table);
standalone junction tables are rejected with a hint.

Query the result by selecting the graph first:
  SET plexaridb.current_graph = ''<name>'';
  SELECT * FROM pdb_cypher(''MATCH ... RETURN ...'');

Example:
  SELECT pdb_create_property_graph_ddl($$
    CREATE PROPERTY GRAPH shop
      VERTEX TABLES (
        users  KEY (id) LABEL Users  PROPERTIES (name),
        orders KEY (id) LABEL Orders PROPERTIES (total)
      )
      EDGE TABLES (
        orders SOURCE KEY (id) REFERENCES orders (id)
               DESTINATION KEY (user_id) REFERENCES users (id)
               LABEL PLACED_BY
      )
  $$);';

-- ============================================================================
-- Semantic SQL Layer for large language model (LLM) and retrieval-augmented
-- generation (RAG) integration
--
-- Provides a knowledge-graph-backed semantic layer that helps LLMs generate
-- accurate Cypher and SQL queries. Builds on pdb_schema_*.
--
-- Components:
--   1. Semantic annotations (human descriptions for graph elements)
--   2. Relationship pattern discovery (label→edge→label with cardinalities)
--   3. Query template registry (example queries per domain/pattern)
--   4. Master LLM context builder (optimized JSONB for system prompts)
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. Annotations table — persist human-readable descriptions for graph schema
-- ---------------------------------------------------------------------------

CREATE UNIQUE INDEX IF NOT EXISTS pdb_semantic_annotations_unique_idx
    ON pdb_semantic_annotations (entity_type, entity_name, COALESCE(property_name, ''));

COMMENT ON TABLE pdb_semantic_annotations IS
'Human-readable semantic annotations for graph schema elements.
Used by LLMs to understand what node labels, edge types, and properties mean.';
-- ---------------------------------------------------------------------------
-- 3. Query template registry — store example queries for LLM reference
-- ---------------------------------------------------------------------------

COMMENT ON TABLE pdb_semantic_examples IS
'Registry of example queries that LLMs can reference when generating graph queries.
Categories group queries by domain or use case.';

-- ============================================================================
-- DFS Performance Optimizations
--
-- Depth-first search (DFS) helpers for deep or unbounded traversals:
--   - Early termination: stop when target node/label found (ancestor queries)
--   - Iterative deepening: IDDFS for memory-efficient deep search
--   - Configurable memory limits and traversal caps
--   - Supernode avoidance: skip hub nodes exceeding degree threshold
--
-- The C-level DFS they call (graph_traversal.c) keeps its memory bounded:
--   - Dynamic stack growth (starts 256, doubles on demand)
--   - Memory context isolation (freed in bulk after traversal)
--   - Supernode degree cap (plexaridb.cypher_supernode_degree_cap)
-- ============================================================================

-- Optimized DFS with early termination support.
-- For "find root ancestor" queries, stops as soon as a node with no parent
-- (or matching a target label/predicate) is found.
CREATE OR REPLACE FUNCTION pdb_dfs_find_root(
    p_start_node BIGINT,
    p_edge_type TEXT DEFAULT NULL,
    p_direction TEXT DEFAULT 'incoming',
    p_max_depth INT DEFAULT 100,
    p_options JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_current BIGINT;
    v_parent BIGINT;
    v_depth INT := 0;
    v_path BIGINT[] := ARRAY[p_start_node];
    v_visited BIGINT[] := ARRAY[p_start_node];
    v_target_label TEXT;
    v_query TEXT;
    v_schema TEXT;
    v_start TIMESTAMPTZ := clock_timestamp();
BEGIN
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY['target_label']);
    -- The walk follows one relationship a step, so 'both' has no meaning.
    p_direction := _pdb_direction_arg(p_direction, 'incoming', ARRAY['outgoing', 'incoming']);
    v_schema := 'plexaridb';
    v_target_label := p_options->>'target_label';
    v_current := p_start_node;

    -- Walk up the tree following edges in the specified direction
    LOOP
        v_depth := v_depth + 1;
        IF v_depth > p_max_depth THEN
            RETURN jsonb_build_object(
                'status', 'depth_limit',
                'root', v_current,
                'depth', v_depth - 1,
                'path', to_jsonb(v_path),
                'duration_ms', round(extract(epoch from (clock_timestamp() - v_start)) * 1000, 1)
            );
        END IF;

        -- Find parent: follow edge in given direction
        IF p_direction = 'incoming' THEN
            v_query := format(
                'SELECT e.from_node FROM %I._pdb_scope_edges() e WHERE e.to_node = $1 %s LIMIT 1',
                v_schema,
                CASE WHEN p_edge_type IS NOT NULL
                    THEN format('AND e.edge_type = %L', p_edge_type)
                    ELSE ''
                END
            );
        ELSE
            v_query := format(
                'SELECT e.to_node FROM %I._pdb_scope_edges() e WHERE e.from_node = $1 %s LIMIT 1',
                v_schema,
                CASE WHEN p_edge_type IS NOT NULL
                    THEN format('AND e.edge_type = %L', p_edge_type)
                    ELSE ''
                END
            );
        END IF;

        EXECUTE v_query INTO v_parent USING v_current;

        -- No parent found = this is the root
        IF v_parent IS NULL THEN
            RETURN jsonb_build_object(
                'status', 'found',
                'root', v_current,
                'depth', v_depth - 1,
                'path', to_jsonb(v_path),
                'duration_ms', round(extract(epoch from (clock_timestamp() - v_start)) * 1000, 1)
            );
        END IF;

        -- Cycle detection
        IF v_parent = ANY(v_visited) THEN
            RETURN jsonb_build_object(
                'status', 'cycle',
                'cycle_at', v_parent,
                'depth', v_depth,
                'path', to_jsonb(v_path),
                'duration_ms', round(extract(epoch from (clock_timestamp() - v_start)) * 1000, 1)
            );
        END IF;

        v_visited := array_append(v_visited, v_parent);
        v_path := array_append(v_path, v_parent);
        v_current := v_parent;

        -- Early termination: target label match
        IF v_target_label IS NOT NULL THEN
            PERFORM 1 FROM plexaridb._pdb_scope_nodes()
            WHERE node_id = v_current AND node_type = v_target_label;
            IF FOUND THEN
                RETURN jsonb_build_object(
                    'status', 'found',
                    'root', v_current,
                    'depth', v_depth,
                    'path', to_jsonb(v_path),
                    'match', 'target_label',
                    'duration_ms', round(extract(epoch from (clock_timestamp() - v_start)) * 1000, 1)
                );
            END IF;
        END IF;
    END LOOP;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_dfs_find_root(BIGINT, TEXT, TEXT, INT, JSONB) IS
'Find the root ancestor of a node via DFS with early termination.

Walks up the tree following edges until no parent is found (root) or a
target label is matched. Detects cycles. O(depth) memory — no explosion.

Parameters:
  p_direction: ''incoming'' (or ''in''; the parent is a relationship''s source) or ''outgoing'' (or ''out''), in any letter case (default ''incoming''; NULL is the default); ''both'' or any other value is an error

Options: {"target_label": "RootType"}

Example:
  -- Find the root of node 42 following PARENT edges
  SELECT pdb_dfs_find_root(42, ''PARENT'', ''incoming'', 100);

  -- Find nearest ancestor with label "Department"
  SELECT pdb_dfs_find_root(42, ''REPORTS_TO'', ''incoming'', 50,
    ''{"target_label": "Department"}'');
';

-- Iterative Deepening DFS (IDDFS) — memory-efficient deep search.
-- Combines DFS space efficiency with BFS completeness guarantee.
-- Each iteration searches to depth d, then d+1, etc.
CREATE OR REPLACE FUNCTION pdb_dfs_iterative_deepening(
    p_start_node BIGINT,
    p_target_node BIGINT DEFAULT NULL,
    p_max_depth INT DEFAULT 20,
    p_options JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_depth_limit INT;
    v_step INT;
    v_result BIGINT[];
    v_found BOOLEAN := false;
    v_total_visited INT := 0;
    v_start TIMESTAMPTZ := clock_timestamp();
    v_target_label TEXT;
    v_schema TEXT;
    v_query TEXT;
    v_iter_count INT := 0;
BEGIN
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY['target_label', 'step']);
    v_schema := 'plexaridb';
    v_target_label := p_options->>'target_label';
    v_step := COALESCE((p_options->>'step')::int, 1);

    -- IDDFS: run DFS with increasing depth limits
    FOR v_depth_limit IN 1..p_max_depth BY v_step LOOP
        v_iter_count := v_iter_count + 1;

        -- Use C-level DFS for each iteration
        SELECT array_agg(unnest) INTO v_result
        FROM unnest(pdb_dfs_traversal(p_start_node, v_depth_limit));

        v_total_visited := v_total_visited + COALESCE(array_length(v_result, 1), 0);

        -- Check if target found
        IF p_target_node IS NOT NULL AND v_result IS NOT NULL THEN
            IF p_target_node = ANY(v_result) THEN
                v_found := true;
                EXIT;
            END IF;
        END IF;

        -- Check target label
        IF v_target_label IS NOT NULL AND v_result IS NOT NULL THEN
            PERFORM 1 FROM pdb_nodes
            WHERE node_id = ANY(v_result) AND node_type = v_target_label
            LIMIT 1;
            IF FOUND THEN
                v_found := true;
                EXIT;
            END IF;
        END IF;

        -- If no target specified, just return the deepest iteration
        IF p_target_node IS NULL AND v_target_label IS NULL THEN
            v_found := true;
            -- Continue to max depth
        END IF;
    END LOOP;

    RETURN jsonb_build_object(
        'status', CASE WHEN v_found THEN 'found' ELSE 'not_found' END,
        'iterations', v_iter_count,
        'final_depth', v_depth_limit,
        'nodes_visited', v_total_visited,
        'result_count', COALESCE(array_length(v_result, 1), 0),
        'duration_ms', round(extract(epoch from (clock_timestamp() - v_start)) * 1000, 1)
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_dfs_iterative_deepening(BIGINT, BIGINT, INT, JSONB) IS
'Iterative Deepening DFS (IDDFS) — memory-efficient deep search.

Runs DFS with increasing depth limits (1, 2, 3...) until target is found
or max_depth reached. Uses O(bd) memory (d=depth, b=branching factor)
instead of O(b^d), making it safe for deep/wide graphs.

Options: {"target_label": "Type", "step": 1}

Example:
  -- Find node 99 starting from node 1, searching up to depth 20
  SELECT pdb_dfs_iterative_deepening(1, 99, 20);

  -- Search for any "Root" labeled node
  SELECT pdb_dfs_iterative_deepening(1, NULL, 50, ''{"target_label": "Root"}'');
';

-- DFS traversal statistics — profile a traversal without storing results.
-- Useful for diagnosing performance issues.
CREATE OR REPLACE FUNCTION pdb_dfs_profile(
    p_start_node BIGINT,
    p_max_depth INT DEFAULT 10,
    p_options JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result BIGINT[];
    v_count INT;
    v_start TIMESTAMPTZ := clock_timestamp();
    v_duration NUMERIC;
    v_schema TEXT;
    v_max_degree INT;
    v_avg_degree NUMERIC;
    v_depth_distribution JSONB;
BEGIN
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY[]::text[]);
    v_schema := 'plexaridb';

    -- Run the DFS
    SELECT array_agg(unnest) INTO v_result
    FROM unnest(pdb_dfs_traversal(p_start_node, p_max_depth));

    v_count := COALESCE(array_length(v_result, 1), 0);
    v_duration := extract(epoch from (clock_timestamp() - v_start)) * 1000;

    -- Analyze the reached nodes: degree distribution
    IF v_count > 0 THEN
        EXECUTE format(
            'SELECT max(cnt), round(avg(cnt), 1)
             FROM (SELECT count(*) cnt FROM %I._pdb_scope_edges()
                   WHERE from_node = ANY($1) GROUP BY from_node) sub',
            v_schema
        ) INTO v_max_degree, v_avg_degree USING v_result;
    END IF;

    RETURN jsonb_build_object(
        'start_node', p_start_node,
        'max_depth', p_max_depth,
        'nodes_reached', v_count,
        'duration_ms', round(v_duration, 1),
        'throughput_nodes_per_sec', CASE WHEN v_duration > 0
            THEN round(v_count / (v_duration / 1000), 0)
            ELSE 0
        END,
        'max_out_degree', COALESCE(v_max_degree, 0),
        'avg_out_degree', COALESCE(v_avg_degree, 0),
        'memory_estimate_kb', round(v_count * 0.04, 1),
        'recommendations', CASE
            WHEN COALESCE(v_max_degree, 0) > 1000 THEN
                'Supernode detected — consider setting plexaridb.cypher_supernode_degree_cap'
            WHEN v_count >= 10000 THEN
                'Large traversal — consider reducing max_depth or using pdb_dfs_find_root for targeted search'
            ELSE 'Traversal within normal parameters'
        END
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_dfs_profile(BIGINT, INT, JSONB) IS
'Profile a DFS traversal: timing, node count, degree analysis, recommendations.

Use this to diagnose DFS performance issues before optimizing.

Example:
  SELECT pdb_dfs_profile(1, 10);
';

-- ============================================================================
-- DFS Global Vertex Uniqueness
--
-- PlexariDB's C-level DFS implementations enforce global vertex uniqueness
-- through a hash table of visited vertices.
--
-- This module adds:
--   pdb_dfs_unique()    — DFS with explicit uniqueness mode selection
--   pdb_traversal_uniqueness_check() — verify no duplicates in results
--
-- Uniqueness modes (matching Neo4j/ArangoDB semantics):
--   'global'  — each vertex visited at most once (default, always enforced)
--   'path'    — vertex unique within current path only (allows revisits
--               across different branches — useful for counting paths)
--   'none'    — no uniqueness enforcement (dangerous, capped by max_visits)
-- ============================================================================

-- DFS traversal with explicit uniqueness mode.
-- Uses procedural stack-based DFS for correct global uniqueness
-- (recursive CTEs cannot share visited state across branches).
CREATE OR REPLACE FUNCTION pdb_dfs_unique(
    p_start_node BIGINT,
    p_max_depth INT DEFAULT 5,
    p_uniqueness TEXT DEFAULT 'global',
    p_direction TEXT DEFAULT 'outgoing',
    p_edge_type TEXT DEFAULT NULL,
    p_options JSONB DEFAULT '{}'::jsonb
)
RETURNS TABLE(node_id BIGINT, depth INT, visit_order INT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_schema TEXT;
    v_max_visits INT;
    v_visited BIGINT[] := ARRAY[]::bigint[];
    v_stack_nodes BIGINT[];
    v_stack_depths INT[];
    v_stack_top INT := 0;
    v_current BIGINT;
    v_current_depth INT;
    v_visit_count INT := 0;
    v_neighbor BIGINT;
    v_neighbor_query TEXT;
BEGIN
    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY['max_visits']);
    p_direction := _pdb_direction_arg(p_direction, 'outgoing');
    -- Validate uniqueness mode
    IF p_uniqueness NOT IN ('global', 'path', 'none') THEN
        RAISE EXCEPTION 'Invalid uniqueness mode: %. Must be: global, path, none', p_uniqueness;
    END IF;

    v_schema := 'plexaridb';
    v_max_visits := COALESCE((p_options->>'max_visits')::int, 10000);

    -- For path and none modes, use recursive CTE (simpler, correct for those modes)
    -- The node a step reaches is the relationship's other end: its target
    -- when the step follows it from its source, its source otherwise.
    IF p_uniqueness = 'path' THEN
        RETURN QUERY
        WITH RECURSIVE dfs(nid, d, path) AS (
            SELECT p_start_node, 0, ARRAY[p_start_node]
          UNION ALL
            SELECT sub.neighbor, dfs.d + 1, dfs.path || sub.neighbor
            FROM dfs,
            LATERAL (
                SELECT CASE WHEN p_direction <> 'incoming' AND e.from_node = dfs.nid THEN e.to_node ELSE e.from_node END AS neighbor
                FROM plexaridb._pdb_scope_edges() e
                WHERE CASE WHEN p_direction = 'outgoing' THEN e.from_node = dfs.nid
                           WHEN p_direction = 'incoming' THEN e.to_node = dfs.nid
                           ELSE e.from_node = dfs.nid OR e.to_node = dfs.nid END
                  AND (p_edge_type IS NULL OR e.edge_type = p_edge_type)
                  AND CASE WHEN p_direction = 'both'
                      THEN CASE WHEN e.from_node = dfs.nid THEN e.to_node ELSE e.from_node END
                      ELSE CASE WHEN p_direction = 'outgoing' THEN e.to_node ELSE e.from_node END
                      END != ALL(dfs.path)
            ) sub
            WHERE dfs.d < p_max_depth
        )
        SELECT dfs.nid, dfs.d, row_number() OVER ()::int
        FROM dfs
        LIMIT v_max_visits;
        RETURN;
    END IF;

    IF p_uniqueness = 'none' THEN
        RETURN QUERY
        WITH RECURSIVE dfs(nid, d) AS (
            SELECT p_start_node, 0
          UNION ALL
            SELECT sub.neighbor, dfs.d + 1
            FROM dfs,
            LATERAL (
                SELECT CASE WHEN p_direction <> 'incoming' AND e.from_node = dfs.nid THEN e.to_node ELSE e.from_node END AS neighbor
                FROM plexaridb._pdb_scope_edges() e
                WHERE CASE WHEN p_direction = 'outgoing' THEN e.from_node = dfs.nid
                           WHEN p_direction = 'incoming' THEN e.to_node = dfs.nid
                           ELSE e.from_node = dfs.nid OR e.to_node = dfs.nid END
                  AND (p_edge_type IS NULL OR e.edge_type = p_edge_type)
            ) sub
            WHERE dfs.d < p_max_depth
        )
        SELECT dfs.nid, dfs.d, row_number() OVER ()::int
        FROM dfs
        LIMIT v_max_visits;
        RETURN;
    END IF;

    -- Global uniqueness: procedural stack-based DFS
    -- This is the only way to correctly enforce global uniqueness,
    -- since recursive CTEs can't share state across branches.
    v_stack_nodes := ARRAY[p_start_node];
    v_stack_depths := ARRAY[0];
    v_stack_top := 1;
    v_visited := ARRAY[p_start_node];

    -- Emit start node
    node_id := p_start_node;
    depth := 0;
    v_visit_count := v_visit_count + 1;
    visit_order := v_visit_count;
    RETURN NEXT;

    -- Build neighbor query based on direction
    IF p_direction = 'outgoing' THEN
        v_neighbor_query := format(
            'SELECT e.to_node FROM %I._pdb_scope_edges() e WHERE e.from_node = $1 %s',
            v_schema,
            CASE WHEN p_edge_type IS NOT NULL THEN format('AND e.edge_type = %L', p_edge_type) ELSE '' END
        );
    ELSIF p_direction = 'incoming' THEN
        v_neighbor_query := format(
            'SELECT e.from_node FROM %I._pdb_scope_edges() e WHERE e.to_node = $1 %s',
            v_schema,
            CASE WHEN p_edge_type IS NOT NULL THEN format('AND e.edge_type = %L', p_edge_type) ELSE '' END
        );
    ELSE
        v_neighbor_query := format(
            'SELECT e.to_node FROM %I._pdb_scope_edges() e WHERE e.from_node = $1 %s '
            'UNION SELECT e.from_node FROM %I._pdb_scope_edges() e WHERE e.to_node = $1 %s',
            v_schema,
            CASE WHEN p_edge_type IS NOT NULL THEN format('AND e.edge_type = %L', p_edge_type) ELSE '' END,
            v_schema,
            CASE WHEN p_edge_type IS NOT NULL THEN format('AND e.edge_type = %L', p_edge_type) ELSE '' END
        );
    END IF;

    WHILE v_stack_top > 0 AND v_visit_count < v_max_visits LOOP
        -- Pop
        v_current := v_stack_nodes[v_stack_top];
        v_current_depth := v_stack_depths[v_stack_top];
        v_stack_top := v_stack_top - 1;

        -- Don't expand beyond max depth
        IF v_current_depth >= p_max_depth THEN
            CONTINUE;
        END IF;

        -- Get neighbors
        FOR v_neighbor IN EXECUTE v_neighbor_query USING v_current
        LOOP

            -- Global uniqueness check
            IF v_neighbor = ANY(v_visited) THEN
                CONTINUE;
            END IF;

            v_visited := array_append(v_visited, v_neighbor);
            v_visit_count := v_visit_count + 1;

            -- Emit
            node_id := v_neighbor;
            depth := v_current_depth + 1;
            visit_order := v_visit_count;
            RETURN NEXT;

            -- Push to stack for further expansion
            v_stack_top := v_stack_top + 1;
            IF v_stack_top > array_length(v_stack_nodes, 1) THEN
                v_stack_nodes := array_append(v_stack_nodes, v_neighbor);
                v_stack_depths := array_append(v_stack_depths, v_current_depth + 1);
            ELSE
                v_stack_nodes[v_stack_top] := v_neighbor;
                v_stack_depths[v_stack_top] := v_current_depth + 1;
            END IF;

            IF v_visit_count >= v_max_visits THEN
                EXIT;
            END IF;
        END LOOP;
    END LOOP;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_dfs_unique(BIGINT, INT, TEXT, TEXT, TEXT, JSONB) IS
'DFS traversal with explicit uniqueness mode selection.

Modes:
  ''global'' — each vertex visited at most once across all branches (default)
  ''path''   — vertex unique within current path only (allows revisits)
  ''none''   — no uniqueness (capped by max_visits for safety)

Parameters:
  p_direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''outgoing''; NULL is the default); any other value is an error

Options: {"max_visits": 10000}

Example:
  -- Global uniqueness (default, same as standard DFS)
  SELECT * FROM pdb_dfs_unique(1, 5, ''global'');

  -- Path uniqueness (allows same node via different paths)
  SELECT * FROM pdb_dfs_unique(1, 5, ''path'', ''both'', ''KNOWS'');
';

-- Verify that a traversal result has no duplicate vertices.
-- Use this to audit any DFS/BFS result for uniqueness violations.
CREATE OR REPLACE FUNCTION pdb_traversal_uniqueness_check(
    p_node_ids BIGINT[]
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_total INT;
    v_unique INT;
    v_duplicates JSONB;
BEGIN
    v_total := array_length(p_node_ids, 1);
    IF v_total IS NULL THEN
        RETURN jsonb_build_object('status', 'empty', 'total', 0, 'unique', 0, 'duplicates', 0);
    END IF;

    SELECT count(DISTINCT x) INTO v_unique FROM unnest(p_node_ids) x;

    IF v_unique = v_total THEN
        RETURN jsonb_build_object(
            'status', 'unique',
            'total', v_total,
            'unique', v_unique,
            'duplicates', 0
        );
    END IF;

    -- Find which nodes are duplicated
    SELECT COALESCE(jsonb_agg(jsonb_build_object('node_id', x, 'count', cnt)), '[]'::jsonb)
    INTO v_duplicates
    FROM (
        SELECT x, count(*) cnt
        FROM unnest(p_node_ids) x
        GROUP BY x
        HAVING count(*) > 1
        ORDER BY count(*) DESC
        LIMIT 10
    ) sub;

    RETURN jsonb_build_object(
        'status', 'duplicates_found',
        'total', v_total,
        'unique', v_unique,
        'duplicates', v_total - v_unique,
        'duplicate_nodes', v_duplicates
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_traversal_uniqueness_check(BIGINT[]) IS
'Check if a traversal result contains duplicate vertices.

Use this to audit DFS/BFS results for uniqueness violations.

Example:
  SELECT pdb_traversal_uniqueness_check(pdb_dfs_traversal(1, 5)::bigint[]);
';

-- ============================================================================
-- pdb_gds_demo — End-to-end demo of the Graph Data Science (GDS)-style
-- workflow
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_gds_demo(
    options JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    result JSONB;
    step_results JSONB[];
    step JSONB;
    cleanup BOOLEAN;
BEGIN
    PERFORM pdb_json_require_keys(options, 'options', ARRAY['cleanup']);
    cleanup := COALESCE((options->>'cleanup')::boolean, true);

    -- ================================================================
    -- Step 1: Create sample graph
    -- ================================================================
    DELETE FROM pdb_edges WHERE edge_type IN ('KNOWS', 'WORKS_AT');
    DELETE FROM pdb_nodes WHERE node_type IN ('GDS_Person', 'GDS_Company');

    -- Create persons
    PERFORM pdb_create_node(pdb_next_node_id(), 'GDS_Person',
        '{"name": "Alice", "role": "engineer", "dept": "eng"}'::jsonb);
    PERFORM pdb_create_node(pdb_next_node_id(), 'GDS_Person',
        '{"name": "Bob", "role": "manager", "dept": "eng"}'::jsonb);
    PERFORM pdb_create_node(pdb_next_node_id(), 'GDS_Person',
        '{"name": "Carol", "role": "engineer", "dept": "sales"}'::jsonb);
    PERFORM pdb_create_node(pdb_next_node_id(), 'GDS_Person',
        '{"name": "Dave", "role": "analyst", "dept": "sales"}'::jsonb);
    PERFORM pdb_create_node(pdb_next_node_id(), 'GDS_Person',
        '{"name": "Eve", "role": "engineer", "dept": "ops"}'::jsonb);
    PERFORM pdb_create_node(pdb_next_node_id(), 'GDS_Company',
        '{"name": "Acme Corp", "industry": "tech"}'::jsonb);

    -- Create relationships
    PERFORM pdb_create_edge(
        (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Alice' AND node_type = 'GDS_Person'),
        (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Bob' AND node_type = 'GDS_Person'),
        'KNOWS', '{}'::jsonb
    );
    PERFORM pdb_create_edge(
        (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Alice' AND node_type = 'GDS_Person'),
        (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Carol' AND node_type = 'GDS_Person'),
        'KNOWS', '{}'::jsonb
    );
    PERFORM pdb_create_edge(
        (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Bob' AND node_type = 'GDS_Person'),
        (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Dave' AND node_type = 'GDS_Person'),
        'KNOWS', '{}'::jsonb
    );
    PERFORM pdb_create_edge(
        (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Carol' AND node_type = 'GDS_Person'),
        (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Eve' AND node_type = 'GDS_Person'),
        'KNOWS', '{}'::jsonb
    );
    PERFORM pdb_create_edge(
        (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Dave' AND node_type = 'GDS_Person'),
        (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Eve' AND node_type = 'GDS_Person'),
        'KNOWS', '{}'::jsonb
    );
    -- Company relationship
    PERFORM pdb_create_edge(
        (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Alice' AND node_type = 'GDS_Person'),
        (SELECT node_id FROM pdb_nodes WHERE node_type = 'GDS_Company'),
        'WORKS_AT', '{}'::jsonb
    );

    step := jsonb_build_object(
        'step', 1,
        'description', 'Create sample social network (5 people, 1 company, 6 relationships)',
        'status', 'success'
    );
    step_results := array_append(step_results, step);

    -- ================================================================
    -- Step 2: Create graph projection (GDS-style)
    -- ================================================================
    -- Drop if exists from previous run
    IF pdb_gds_graph_exists('gds_demo') THEN
        PERFORM pdb_gds_graph_drop('gds_demo');
    END IF;

    step := jsonb_build_object(
        'step', 2,
        'description', 'Create named graph projection',
        'result', pdb_gds_graph_project('gds_demo',
            '{"GDS_Person": {}}'::jsonb,
            '{"KNOWS": {}}'::jsonb)
    );
    step_results := array_append(step_results, step);

    -- ================================================================
    -- Step 3: Run PageRank (stream mode)
    -- ================================================================
    step := jsonb_build_object(
        'step', 3,
        'description', 'PageRank — stream mode (returns all scores)',
        'result', pdb_gds_run('gds_demo', 'pageRank', 'stream')
    );
    step_results := array_append(step_results, step);

    -- ================================================================
    -- Step 4: Run Louvain (stats mode)
    -- ================================================================
    step := jsonb_build_object(
        'step', 4,
        'description', 'Louvain community detection — stats mode',
        'result', pdb_gds_run('gds_demo', 'louvain', 'stats')
    );
    step_results := array_append(step_results, step);

    -- ================================================================
    -- Step 5: Run PageRank (write mode)
    -- ================================================================
    step := jsonb_build_object(
        'step', 5,
        'description', 'PageRank — write mode (persists to node properties)',
        'result', pdb_gds_run('gds_demo', 'pageRank', 'write',
            '{"writeProperty": "gds_pagerank"}'::jsonb)
    );
    step_results := array_append(step_results, step);

    -- ================================================================
    -- Step 6: Link prediction
    -- ================================================================
    step := jsonb_build_object(
        'step', 6,
        'description', 'Link prediction — find missing relationships',
        'result', pdb_gds_link_prediction('gds_demo', '{"topK": 5}'::jsonb)
    );
    step_results := array_append(step_results, step);

    -- ================================================================
    -- Step 7: List algorithms
    -- ================================================================
    step := jsonb_build_object(
        'step', 7,
        'description', 'Algorithm catalog — available GDS algorithms',
        'algorithmCount', (pdb_gds_list_algorithms()->>'totalAlgorithms')::integer,
        'categories', pdb_gds_list_algorithms()->'categories'
    );
    step_results := array_append(step_results, step);

    -- ================================================================
    -- Cleanup
    -- ================================================================
    IF cleanup THEN
        PERFORM pdb_gds_graph_drop('gds_demo');
        DELETE FROM pdb_edges WHERE edge_type IN ('KNOWS', 'WORKS_AT');
        DELETE FROM pdb_nodes WHERE node_type IN ('GDS_Person', 'GDS_Company');
    END IF;

    result := jsonb_build_object(
        'demo', 'Neo4j GDS Compatibility Layer',
        'steps', to_jsonb(step_results),
        'summary', jsonb_build_object(
            'graph_catalog', 'pdb_gds_graph_project/list/drop/exists',
            'execution_modes', 'stream, stats, write, mutate',
            'algorithms', '17 algorithms across 5 categories',
            'ml_pipelines', 'nodeClassification, linkPrediction',
            'embeddings', 'FastRP, Node2Vec',
            'advantage', 'All inside PostgreSQL — no separate GDS server needed'
        )
    );

    RETURN result;
END;
$$;

COMMENT ON FUNCTION pdb_gds_demo(JSONB) IS
'End-to-end Neo4j GDS compatibility demo.

Demonstrates:
  1. Graph projection (GDS-style)
  2. PageRank with stream/write modes
  3. Louvain community detection with stats mode
  4. Link prediction pipeline
  5. Algorithm catalog

Example:
  SELECT jsonb_pretty(pdb_gds_demo());
  SELECT jsonb_pretty(pdb_gds_demo(''{"cleanup": false}''::jsonb));

Withheld from PUBLIC: it calls a function that is, so the owner grants it to a role on purpose.';
-- Calls a function withheld from PUBLIC: withheld too; the owner grants it.
REVOKE EXECUTE ON FUNCTION pdb_gds_demo(jsonb) FROM PUBLIC;

-- ============================================================================
-- pdb_mapped_graph_mappings — Add label filter columns for mapped graphs
-- ============================================================================
ALTER TABLE pdb_mapped_graph_mappings ADD COLUMN IF NOT EXISTS source_label TEXT;
ALTER TABLE pdb_mapped_graph_mappings ADD COLUMN IF NOT EXISTS target_label TEXT;
ALTER TABLE pdb_mapped_graph_mappings ADD COLUMN IF NOT EXISTS filter_expr TEXT;
