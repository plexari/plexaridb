-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Named Graph Projections
--
-- Named graph projections as first-class objects, in the style of Neo4j's
-- Graph Data Science (GDS) library.
-- Write a subgraph to a CSR file the server maps (plexaridb.projection_dir)
-- and run several algorithms against it without SPI overhead.
--
-- Workflow:
--   1. pdb_mem_project('myGraph', config)       — build the projection file
--   2. pdb_mem_project_pagerank('myGraph')       — run algorithms (no SPI)
--   3. pdb_mem_project_dijkstra('myGraph', 1, 5) — reuse same projection
--   4. pdb_mem_project_drop('myGraph')           — delete the file
--
-- Functions:
--   pdb_mem_project(name, config)               — Create CSR projection
--   pdb_mem_project_drop(name)                  — Free projection
--   pdb_mem_project_list()                      — List active projections
--   pdb_mem_project_stats(name)                 — Detailed statistics
--   pdb_mem_project_pagerank(name, ...)         — PageRank
--   pdb_mem_project_dijkstra(name, src, tgt, dir) — Shortest path
--   pdb_mem_project_wcc(name)                   — Connected components
--   pdb_mem_project_degree(name, mode)          — Degree centrality
--
-- Schema reference:
--   pdb_nodes: node_id, node_type, properties, graph_id
--   pdb_edges: edge_id, from_node, to_node, edge_type, weight, graph_id
-- ============================================================================

-- ============================================================================
-- 1. pdb_mem_project — Create a CSR projection
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_mem_project(
    projection_name TEXT,
    config JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_mem_project'
LANGUAGE C VOLATILE;

COMMENT ON FUNCTION pdb_mem_project(TEXT, JSONB) IS
'Load a subgraph into a CSR (Compressed Sparse Row) projection.

The projection is a file the server maps (plexaridb.projection_dir), shared
by every session of the database and kept until it is dropped -- a restart
included -- and reused across algorithm calls without SPI overhead.  It
belongs to the role that built it: only that role, a role with its
privileges, or a superuser sees it; to any other role the name does not
exist, and its own projection of the same name is a different one.

Config options:
  node_types: "Person"          — Filter nodes by node_type (single type)
  node_labels: "Person"         — Alias for node_types
  edge_types: "KNOWS"           — Filter edges by edge_type (single type)
  edge_labels: "KNOWS"          — Alias for edge_types
  max_nodes: 100000             — Limit projection size

Examples:
  -- Project entire graph
  SELECT pdb_mem_project(''myGraph'');

  -- Project with filters
  SELECT pdb_mem_project(''social'',
    ''{"node_types": "Person", "edge_types": "KNOWS"}''::jsonb);

  -- Then run algorithms (no disk I/O!)
  SELECT * FROM pdb_mem_project_pagerank(''social'');
  SELECT * FROM pdb_mem_project_dijkstra(''social'', 1, 5);
';

-- ============================================================================
-- 2. pdb_mem_project_drop — Drop a projection
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_mem_project_drop(
    projection_name TEXT
)
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_mem_project_drop'
LANGUAGE C STRICT VOLATILE;

COMMENT ON FUNCTION pdb_mem_project_drop(TEXT) IS
'Drop a graph projection and delete its file.

Example:
  SELECT pdb_mem_project_drop(''myGraph'');
';

-- ============================================================================
-- 3. pdb_mem_project_list — List projections
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_mem_project_list()
RETURNS TABLE (
    projection_name TEXT,
    node_count INTEGER,
    edge_count INTEGER,
    memory_mb DOUBLE PRECISION,
    created_at TIMESTAMPTZ
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_mem_project_list'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_mem_project_list() IS
'List the graph projections the calling role can see.

Example:
  SELECT * FROM pdb_mem_project_list();
';

-- ============================================================================
-- 4. pdb_mem_project_stats — Detailed projection statistics
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_mem_project_stats(
    projection_name TEXT
)
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_mem_project_stats'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_mem_project_stats(TEXT) IS
'Return detailed statistics for a projection including
degree distribution, memory usage, and CSR format details.

Example:
  SELECT pdb_mem_project_stats(''myGraph'');
';

-- ============================================================================
-- 5. pdb_mem_project_pagerank — PageRank on projection
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_mem_project_pagerank(
    projection_name TEXT,
    damping_factor DOUBLE PRECISION DEFAULT 0.85,
    max_iterations INTEGER DEFAULT 20,
    tolerance DOUBLE PRECISION DEFAULT 0.000001
)
RETURNS TABLE (
    node_id BIGINT,
    score DOUBLE PRECISION
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_mem_project_pagerank'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_mem_project_pagerank(TEXT, DOUBLE PRECISION, INTEGER, DOUBLE PRECISION) IS
'Run PageRank on a graph projection.

Reads the projection''s CSR arrays — no SPI queries during iteration.
Uses power iteration with configurable damping, max iterations, and tolerance.

Parameters:
  projection_name: Name of the projection
  damping_factor:  PageRank damping (default 0.85)
  max_iterations:  Maximum iterations (default 20)
  tolerance:       Convergence threshold (default 1e-6)

Example:
  SELECT * FROM pdb_mem_project_pagerank(''myGraph'')
  ORDER BY score DESC LIMIT 10;
';

-- ============================================================================
-- 6. pdb_mem_project_dijkstra — Shortest path on projection
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_mem_project_dijkstra(
    projection_name TEXT,
    source_id BIGINT,
    target_id BIGINT DEFAULT NULL,
    direction TEXT DEFAULT 'out'
)
RETURNS TABLE (
    node_id BIGINT,
    distance DOUBLE PRECISION,
    predecessor BIGINT
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_mem_project_dijkstra'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_mem_project_dijkstra(TEXT, BIGINT, BIGINT, TEXT) IS
'Run Dijkstra shortest path on a graph projection.

Reads the projection''s CSR adjacency — no SPI queries.

Parameters:
  projection_name: Name of the projection
  source_id:       Source node (original node_id)
  target_id:       Target node (NULL = all reachable nodes)
  direction:       ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''out''; NULL is the default); any other value is an error

Example:
  -- Shortest path from node 1 to node 5
  SELECT * FROM pdb_mem_project_dijkstra(''myGraph'', 1, 5);

  -- All shortest paths from node 1
  SELECT * FROM pdb_mem_project_dijkstra(''myGraph'', 1);
';

-- ============================================================================
-- 7. pdb_mem_project_wcc — Weakly connected components
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_mem_project_wcc(
    projection_name TEXT
)
RETURNS TABLE (
    node_id BIGINT,
    component_id BIGINT
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_mem_project_wcc'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_mem_project_wcc(TEXT) IS
'Compute weakly connected components on a graph projection.

Uses union-find with path compression for O(E × α(V)) performance.

Parameters:
  projection_name: Name of the projection

Example:
  SELECT component_id, count(*) AS size
  FROM pdb_mem_project_wcc(''myGraph'')
  GROUP BY component_id
  ORDER BY size DESC;
';

-- ============================================================================
-- 8. pdb_mem_project_degree — Degree centrality
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_mem_project_degree(
    projection_name TEXT,
    mode TEXT DEFAULT 'both'
)
RETURNS TABLE (
    node_id BIGINT,
    degree INTEGER,
    centrality DOUBLE PRECISION
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_mem_project_degree'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_mem_project_degree(TEXT, TEXT) IS
'Compute degree centrality on a graph projection.

Parameters:
  projection_name: Name of the projection
  mode:           ''out'' (out-degree), ''in'' (in-degree), ''both'' (total, default)

Example:
  SELECT * FROM pdb_mem_project_degree(''myGraph'', ''out'')
  ORDER BY degree DESC LIMIT 10;
';

-- ============================================================================
-- 9. pdb_mem_project_triangle_count — Global undirected triangle count
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_mem_project_triangle_count(
    projection_name TEXT
)
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_mem_project_triangle_count'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_mem_project_triangle_count(TEXT) IS
'Count undirected triangles on a graph projection.

Equivalent in semantics to gds.triangleCount.stats(''graph'') YIELD globalTriangleCount.

Walks the already-filtered projection CSR (no per-edge type tag check),
sorted-merge intersection per node, OpenMP-parallel across nodes.  Much
faster than pdb_triangle_count_typed on a small filtered subgraph.

Parameters:
  projection_name: Name of the projection

Example:
  SELECT pdb_mem_project_triangle_count(''ldbc_persons_knows'');
';
-- ============================================================================
-- ACL helpers: the engine's scope, asked from SQL
--
-- Each helper answers what a Cypher statement run now would see: the
-- current graph's membership, plexaridb.tenant_id, allowed_labels,
-- allowed_edge_types, acl_node_predicate and acl_edge_predicate, read and
-- rendered by the engine (a relationship is visible only with both its
-- endpoints).  Called from Cypher, the statement's scope applies, its USE
-- graph included.  None of them takes a predicate as an argument.
--
-- Traversal modes (SET plexaridb.acl_traversal_mode = '...') decide what a
-- Cypher expansion does at a hidden row:
--   'filter' — Silently exclude blocked entities (default)
--   'block'  — Exclude and emit NOTICE with count of filtered entities
--   'error'  — Raise ERROR if any traversal hop encounters blocked entities
-- The helpers answer the same under every mode.
--
-- Functions:
--   pdb_acl_check(entity_id, entity_type)       — The row exists and is visible
--   pdb_acl_validate_path(path_json)              — Each element of a path
--   pdb_acl_accessible_nodes(source, max_depth)   — Visible nodes reachable over visible relationships
--   pdb_acl_traversal_info()                      — What the scope filters
-- ============================================================================

-- ============================================================================
-- 1. pdb_acl_check — Is the node or edge visible to the session's scope
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_acl_check(
    entity_id BIGINT,
    entity_type TEXT DEFAULT 'node'
)
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_acl_check'
LANGUAGE C STABLE STRICT;

COMMENT ON FUNCTION pdb_acl_check(BIGINT, TEXT) IS
    'True when the node or edge (entity_type ''node'' or ''edge'') exists in the '
    'current graph and the session''s scope shows it, as a Cypher statement would: '
    'tenant, label and relationship-type lists, node and edge predicates, and a '
    'relationship''s two endpoints. False when it is hidden or missing.';

-- ============================================================================
-- 2. pdb_acl_validate_path — Check every element of a path
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_acl_validate_path(
    path_json JSONB
)
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_acl_validate_path'
LANGUAGE C STABLE STRICT;

COMMENT ON FUNCTION pdb_acl_validate_path(JSONB) IS
    'Check each element of a path as pdb_acl_check does. '
    'Input: JSONB array of {"id": <integer>, "type": "node" or "edge"} objects; '
    'any other element raises. A hidden or missing row is blocked. '
    'Returns: {valid, blocked_count, total_count, blocked_entities}.';

-- ============================================================================
-- 3. pdb_acl_accessible_nodes — Reachability within the session's scope
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_acl_accessible_nodes(
    source_id BIGINT,
    max_depth INT DEFAULT 3
)
RETURNS SETOF BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_acl_accessible_nodes'
LANGUAGE C STABLE STRICT ROWS 100;

COMMENT ON FUNCTION pdb_acl_accessible_nodes(BIGINT, INT) IS
    'The source, when the session''s scope shows it, and every visible node reachable '
    'from it within max_depth (1 to 10) hops over visible relationships, either '
    'direction. Hidden nodes are not traversed through. A reachable set over '
    'plexaridb.cypher_max_visited_nodes raises rather than being cut short.';

-- ============================================================================
-- 4. pdb_acl_traversal_info — What the session's scope filters
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_acl_traversal_info()
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_acl_traversal_info'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_acl_traversal_info() IS
    'What the session''s scope filters, as JSONB: mode (acl_traversal_mode, parsed: '
    'filter excludes hidden rows silently; block also counts, in a NOTICE, the '
    'relationships a variable-length walk would step onto that a predicate hides; error '
    'refuses such a walk), has_acl (a row can be hidden), tenant, node_predicate, '
    'edge_predicate, allowed_labels, allowed_edge_types.';

-- ============================================================================
-- Temporary Session-Scoped Graphs
-- ============================================================================

CREATE TABLE IF NOT EXISTS pdb_temp_graphs (
    graph_id      INTEGER PRIMARY KEY REFERENCES pdb_graphs(graph_id) ON DELETE CASCADE,
    graph_name    TEXT NOT NULL,
    session_id    TEXT NOT NULL,
    created_at    TIMESTAMPTZ DEFAULT now(),
    disconnect_query_id INTEGER,
    -- The backend that created it: a Bolt connection holds one backend
    -- for its life, so the graph is in use while that backend runs.
    backend_pid   INTEGER,
    backend_start TIMESTAMPTZ
);

COMMENT ON TABLE pdb_temp_graphs IS
'Registry of temporary session-scoped graphs. These graphs are automatically
dropped when the owning Bolt session disconnects (via disconnect hooks).
Use pdb_create_temp_graph() to create and pdb_drop_temp_graph() to remove early.';

CREATE INDEX IF NOT EXISTS idx_pdb_temp_graphs_session
    ON pdb_temp_graphs (session_id);

CREATE OR REPLACE FUNCTION pdb_create_temp_graph(p_name TEXT)
RETURNS TABLE(graph_id INTEGER, graph_name TEXT, session_id TEXT)
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_session TEXT;
    v_graph_id INTEGER;
    v_full_name TEXT;
    v_hook_id INTEGER;
BEGIN
    v_session := current_setting('pdb.session_id', true);
    IF v_session IS NULL OR v_session = '' THEN
        RAISE EXCEPTION 'No active session (pdb.session_id not set). '
                        'Temporary graphs require a Bolt session for automatic cleanup.';
    END IF;
    v_full_name := '_temp_' || v_session || '_' || p_name;
    IF EXISTS(SELECT 1 FROM pdb_temp_graphs tg WHERE tg.session_id = v_session AND tg.graph_name = v_full_name) THEN
        RETURN QUERY
        SELECT tg.graph_id, tg.graph_name, tg.session_id
        FROM pdb_temp_graphs tg
        WHERE tg.session_id = v_session AND tg.graph_name = v_full_name;
        RETURN;
    END IF;
    v_graph_id := pdb_create_graph(v_full_name);
    v_hook_id := pdb_on_session_disconnect(
        format('SELECT pdb_drop_graph(%L)', v_full_name),
        format('Auto-drop temp graph %s', p_name),
        10
    );
    INSERT INTO pdb_temp_graphs (graph_id, graph_name, session_id, disconnect_query_id,
                                 backend_pid, backend_start)
    SELECT v_graph_id, v_full_name, v_session, v_hook_id, a.pid, a.backend_start
    FROM pg_stat_activity a WHERE a.pid = pg_backend_pid();
    RETURN QUERY SELECT v_graph_id, v_full_name, v_session;
END;
$$;

COMMENT ON FUNCTION pdb_create_temp_graph(TEXT) IS
'Create a temporary graph that is automatically dropped when the Bolt session ends.

Requires an active Bolt session. The graph is isolated by session_id to prevent
name collisions between concurrent users.

Parameters:
  p_name: Short name for the temp graph (prefixed with _temp_<session_id>_)

Returns: graph_id, full graph_name, session_id

Examples:
  SELECT * FROM pdb_create_temp_graph(''scratch'');
  SELECT * FROM pdb_create_temp_graph(''test_data'');
';

CREATE OR REPLACE FUNCTION pdb_drop_temp_graph(p_name TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_session TEXT;
    v_full_name TEXT;
    v_rec RECORD;
BEGIN
    v_session := current_setting('pdb.session_id', true);
    IF v_session IS NULL OR v_session = '' THEN
        RAISE EXCEPTION 'No active session';
    END IF;
    v_full_name := '_temp_' || v_session || '_' || p_name;
    SELECT tg.graph_id, tg.disconnect_query_id INTO v_rec
    FROM pdb_temp_graphs tg
    WHERE tg.graph_name = v_full_name AND tg.session_id = v_session;
    IF v_rec IS NULL THEN
        RETURN false;
    END IF;
    PERFORM pdb_drop_graph(v_full_name);
    IF v_rec.disconnect_query_id IS NOT NULL THEN
        PERFORM pdb_remove_disconnect_query(v_rec.disconnect_query_id);
    END IF;
    DELETE FROM pdb_temp_graphs WHERE graph_name = v_full_name;
    RETURN true;
END;
$$;

COMMENT ON FUNCTION pdb_drop_temp_graph(TEXT) IS
'Drop a temporary graph before the session ends.

This also removes the associated disconnect hook.

Examples:
  SELECT pdb_drop_temp_graph(''scratch'');
';

CREATE OR REPLACE FUNCTION pdb_list_temp_graphs()
RETURNS TABLE(
    graph_id INTEGER,
    graph_name TEXT,
    display_name TEXT,
    session_id TEXT,
    created_at TIMESTAMPTZ,
    node_count BIGINT,
    edge_count BIGINT
)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_session TEXT;
BEGIN
    v_session := current_setting('pdb.session_id', true);
    RETURN QUERY
    SELECT
        tg.graph_id,
        tg.graph_name,
        regexp_replace(tg.graph_name, '^_temp_[^_]+_', '') AS display_name,
        tg.session_id,
        tg.created_at,
        (SELECT count(*) FROM pdb_nodes n WHERE pdb_node_in_graph_id(n.node_id, tg.graph_id)) AS node_count,
        (SELECT count(*) FROM pdb_edges e WHERE pdb_edge_in_graph_id(e.edge_id, tg.graph_id)) AS edge_count
    FROM pdb_temp_graphs tg
    WHERE v_session IS NULL OR tg.session_id = v_session
    ORDER BY tg.created_at;
END;
$$;

COMMENT ON FUNCTION pdb_list_temp_graphs() IS
'List temporary graphs for the current session.

Shows graph_id, name, display name (without prefix), node/edge counts.
When called outside a session context, shows all temp graphs.

Examples:
  SELECT * FROM pdb_list_temp_graphs();
';

CREATE OR REPLACE FUNCTION pdb_cleanup_temp_graphs()
RETURNS INT
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_rec RECORD;
    v_count INT := 0;
BEGIN
    FOR v_rec IN
        SELECT tg.graph_name, tg.disconnect_query_id
        FROM pdb_temp_graphs tg
        LEFT JOIN pdb_sessions s ON s.session_id = tg.session_id
        WHERE s.session_id IS NULL
          AND NOT EXISTS (SELECT 1 FROM pg_stat_activity a
                          WHERE a.pid = tg.backend_pid
                            AND a.backend_start = tg.backend_start)
    LOOP
        BEGIN
            PERFORM pdb_drop_graph(v_rec.graph_name);
        EXCEPTION
            WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
            WHEN OTHERS THEN
            RAISE WARNING 'Failed to drop orphaned temp graph %: %', v_rec.graph_name, SQLERRM;
        END;
        IF v_rec.disconnect_query_id IS NOT NULL THEN
            DELETE FROM pdb_disconnect_queries WHERE query_id = v_rec.disconnect_query_id;
        END IF;
        DELETE FROM pdb_temp_graphs WHERE graph_name = v_rec.graph_name;
        v_count := v_count + 1;
    END LOOP;
    RETURN v_count;
END;
$$;

COMMENT ON FUNCTION pdb_cleanup_temp_graphs() IS
'Clean up orphaned temporary graphs: those whose session is gone from
pdb_sessions and whose creating backend has exited.  A graph whose backend
still runs is kept, even when its session row was removed.

Useful after server crashes where normal disconnect handling was skipped.
Should be run periodically or after recovery.

Examples:
  SELECT pdb_cleanup_temp_graphs();
';

-- =============================================================================
-- GraphView projection-view test helpers
--
-- Exercise GraphView (graphview.h, the C interface the graph algorithms
-- read a graph through) over a per-backend projection, so pg_regress can
-- check that the projection-backed view's operations are wired correctly.
-- Returns -1 when the projection doesn't exist.
-- =============================================================================

CREATE OR REPLACE FUNCTION pdb_graphview_projection_node_count(projection_name TEXT)
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graphview_projection_node_count_pg'
LANGUAGE C STRICT;

CREATE OR REPLACE FUNCTION pdb_graphview_projection_neighbor_count(projection_name TEXT, node_id BIGINT)
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graphview_projection_neighbor_count_pg'
LANGUAGE C STRICT;

-- =============================================================================
-- Persistent disk-backed projections
--
-- Built on the projection store (projection_store.c): each projection
-- becomes a CSR file that any backend can mmap.  The file is written to a
-- temporary name and moved into place with rename(2), so a reader never
-- sees a partial file.  The layout parallels graph_store.c.
-- =============================================================================

CREATE OR REPLACE FUNCTION pdb_projection_create(projection_name TEXT, config JSONB DEFAULT NULL)
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_projection_create_pg'
LANGUAGE C;

CREATE OR REPLACE FUNCTION pdb_projection_drop(projection_name TEXT)
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_projection_drop_pg'
LANGUAGE C STRICT;

CREATE OR REPLACE FUNCTION pdb_projection_list()
RETURNS TABLE(name TEXT, node_count INTEGER, edge_count BIGINT, file_size_bytes BIGINT, created_at TIMESTAMPTZ)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_projection_list_pg'
LANGUAGE C STRICT;

CREATE OR REPLACE FUNCTION pdb_projection_node_count_persistent(projection_name TEXT)
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_projection_node_count_pg'
LANGUAGE C STRICT;

CREATE OR REPLACE FUNCTION pdb_projection_edge_count_persistent(projection_name TEXT)
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_projection_edge_count_pg'
LANGUAGE C STRICT;

CREATE OR REPLACE FUNCTION pdb_projection_runs_sorted(projection_name TEXT)
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_projection_runs_sorted_pg'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_projection_runs_sorted(TEXT) IS
'True when the projection''s file declares sorted neighbor runs and every
node''s forward and reverse run ascends by neighbor index; NULL when the
projection does not exist.  The build sorts each run, so consumers merge
runs instead of sorting them again.  Reads every run: an instrument, not a
hot path.';

-- Reclaim shared-memory registry slots whose backing files are gone
-- (e.g., after manual file deletion or DROP DATABASE for another DB).
CREATE OR REPLACE FUNCTION pdb_projection_reclaim_orphaned_slots()
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_projection_reclaim_orphaned_slots_pg'
LANGUAGE C;
-- An operator's maintenance call: it frees the registry slots of every
-- role's projections whose files are gone.
REVOKE EXECUTE ON FUNCTION pdb_projection_reclaim_orphaned_slots() FROM PUBLIC;

-- =============================================================================
-- GraphView property-filter view
--
-- Filter another GraphView by a JSONB predicate over node/edge properties.
-- Predicate language:
--   leaf:     {"property": "<name>", "op": "=|!=|<|<=|>|>=|in", "value": <v>}
--             {"label": "<label>"}
--             {"edge_type": "<type>"}
--   compound: {"and": [...]}, {"or": [...]}, {"not": <pred>}
-- Configuration:
--   {"node": <node-pred>, "edge": <edge-pred>}    (either is optional)
--
-- Test helpers operate against graphview_default(); production callers
-- pass a base view via the C API.
-- =============================================================================

CREATE OR REPLACE FUNCTION pdb_graphview_filter_node_count(config JSONB)
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graphview_filter_node_count_pg'
LANGUAGE C STRICT;

CREATE OR REPLACE FUNCTION pdb_graphview_filter_neighbor_count(config JSONB, node_id BIGINT)
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graphview_filter_neighbor_count_pg'
LANGUAGE C STRICT;


-- =============================================================================
-- GDS write-mode wrappers
--
-- These compute an algorithm on a projection AND persist the
-- per-node result onto pdb_nodes.properties->>'<prop>' in a single bulk
-- UPDATE, following the .write convention of Neo4j's Graph Data Science
-- library.  Each returns one summary tuple per call.
--
-- Cypher binding: CALL pdb.pagerank.write('graph', 'pr', ...) — the
-- dot-to-underscore translator maps pdb.pagerank.write → pdb_pagerank_write.
-- =============================================================================

CREATE OR REPLACE FUNCTION pdb_pagerank_write(
    projection_name TEXT,
    property_name TEXT,
    damping_factor DOUBLE PRECISION DEFAULT 0.85,
    max_iterations INTEGER DEFAULT 20,
    tolerance DOUBLE PRECISION DEFAULT 0.000001
)
RETURNS TABLE (
    node_properties_written BIGINT,
    ran_iterations INTEGER,
    did_converge BOOLEAN,
    compute_millis BIGINT,
    write_millis BIGINT
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_pagerank_write'
LANGUAGE C;

CREATE OR REPLACE FUNCTION pdb_wcc_write(
    projection_name TEXT,
    property_name TEXT
)
RETURNS TABLE (
    node_properties_written BIGINT,
    component_count INTEGER,
    compute_millis BIGINT,
    write_millis BIGINT
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_wcc_write'
LANGUAGE C;

CREATE OR REPLACE FUNCTION pdb_degree_write(
    projection_name TEXT,
    property_name TEXT,
    mode TEXT DEFAULT 'both'
)
RETURNS TABLE (
    node_properties_written BIGINT,
    compute_millis BIGINT,
    write_millis BIGINT
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_degree_write'
LANGUAGE C;

CREATE OR REPLACE FUNCTION pdb_triangle_count_write(
    projection_name TEXT,
    property_name TEXT
)
RETURNS TABLE (
    node_properties_written BIGINT,
    global_triangle_count BIGINT,
    compute_millis BIGINT,
    write_millis BIGINT
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_triangle_count_write'
LANGUAGE C;

CREATE OR REPLACE FUNCTION pdb_leiden_write(
    projection_name TEXT,
    property_name TEXT,
    gamma REAL DEFAULT 1.0,
    theta REAL DEFAULT 0.01,
    max_iterations INTEGER DEFAULT 10
)
RETURNS TABLE (
    node_properties_written BIGINT,
    community_count INTEGER,
    modularity REAL,
    compute_millis BIGINT,
    write_millis BIGINT
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_leiden_write'
LANGUAGE C;
