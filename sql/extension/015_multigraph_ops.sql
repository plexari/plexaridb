-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Multi-Graph Membership Operations
--
-- Explicit functions for node<->graph membership and property updates.
-- All maintain pdb_edge_scope correctness as a side effect.
--
-- Semantic summary:
--   pdb_create_node        - idempotent, adds node to current graph
--   pdb_update_node        - intentional type/property change (any graph)
--   pdb_add_node_to_graph  - add existing node to named graph
--   pdb_remove_node_from_graph - remove node from named graph
--   pdb_node_graphs_of     - list graphs a node belongs to
--   pdb_graph_members      - list node IDs in a graph
--   pdb_node_is_in_graph   - membership predicate
-- ============================================================================

-- ----------------------------------------------------------------------------
-- pdb_update_node(node_id, node_type, properties)
--
-- Intentional update of a node's type/properties. Does NOT touch membership.
-- Fails if the node does not exist.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_update_node(
    p_node_id    BIGINT,
    p_node_type  TEXT,
    p_properties JSONB DEFAULT NULL
) RETURNS VOID
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM pdb_assert_no_reserved_keys(p_properties);
    IF NOT EXISTS (SELECT 1 FROM pdb_nodes WHERE node_id = p_node_id) THEN
        RAISE EXCEPTION 'Node % does not exist', p_node_id;
    END IF;

    UPDATE pdb_nodes
    SET node_type   = COALESCE(p_node_type, node_type),
        properties  = COALESCE(pdb_props_drop_nulls(p_properties), properties),
        node_labels = ARRAY[COALESCE(p_node_type, node_type)]::text[],
        updated_at  = NOW()
    WHERE node_id = p_node_id;
END $$;

-- ----------------------------------------------------------------------------
-- pdb_assert_no_reserved_keys(jsonb)
--
-- SQL-surface arm of the reserved-namespace contract (the C paths use
-- pdb_reject_reserved_keys).  Interactive writers call this; bulk
-- loaders deliberately do not — restored/imported legacy keys are the
-- province of pdb_reserved_key_check()/pdb_reserved_key_rename().
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_assert_no_reserved_keys(p_props JSONB)
RETURNS VOID
LANGUAGE plpgsql IMMUTABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_key TEXT;
BEGIN
    IF p_props IS NULL OR jsonb_typeof(p_props) <> 'object' THEN
        RETURN;
    END IF;
    SELECT k INTO v_key FROM jsonb_object_keys(p_props) k
     WHERE k IN ('_id', '_labels', '_type', '_start', '_end')
     LIMIT 1;
    IF v_key IS NOT NULL THEN
        RAISE EXCEPTION 'property key "%" is reserved for system entity fields', v_key
              USING HINT = 'Entity ids are system-assigned; read them with id()/type()/labels().  '
                           'Rename the property; for stored data see pdb_reserved_key_check()/pdb_reserved_key_rename().';
    END IF;
END $$;

COMMENT ON FUNCTION pdb_assert_no_reserved_keys(JSONB) IS
'Raises when a top-level property key is reserved (_id, _labels, _type,
_start, _end).  Interactive write surfaces call this before storing.';

COMMENT ON FUNCTION pdb_update_node(BIGINT, TEXT, JSONB) IS
'Update a node''s type/properties. Does not change graph membership.
Use pdb_add_node_to_graph() to modify membership.';


-- ----------------------------------------------------------------------------
-- pdb_add_node_to_graph(node_id, graph_name) / pdb_add_node_to_graph_id(node_id, graph_id)
--
-- Add an existing node to a graph. Idempotent.
-- Maintains edge membership: for every edge where this node is an endpoint
-- AND the other endpoint also belongs to the target graph, the edge joins
-- the graph -- the default graph's bit for graph 1, a pdb_edge_scope row
-- for a named graph. Returns the count of edges that joined.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_add_node_to_graph_id(
    p_node_id  BIGINT,
    p_graph_id INTEGER
) RETURNS BIGINT
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_edge_count BIGINT;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pdb_nodes WHERE node_id = p_node_id) THEN
        RAISE EXCEPTION 'Node % does not exist', p_node_id;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pdb_graphs g WHERE g.graph_id = p_graph_id) THEN
        RAISE EXCEPTION 'Graph % does not exist', p_graph_id;
    END IF;

    IF p_graph_id = 1 THEN
        UPDATE pdb_nodes SET in_default = true
         WHERE node_id = p_node_id AND NOT in_default;

        WITH joined AS (
            UPDATE pdb_edges_topology e SET in_default = true
             WHERE (e.from_node = p_node_id OR e.to_node = p_node_id)
               AND NOT e.in_default
               AND EXISTS (
                   SELECT 1 FROM pdb_nodes o
                   WHERE o.in_default
                     AND o.node_id = CASE
                                        WHEN e.from_node = p_node_id THEN e.to_node
                                        ELSE e.from_node
                                      END)
            RETURNING 1
        )
        SELECT count(*) INTO v_edge_count FROM joined;
        RETURN v_edge_count;
    END IF;

    -- Add membership (idempotent)
    INSERT INTO pdb_node_graphs (node_id, graph_id)
    VALUES (p_node_id, p_graph_id)
    ON CONFLICT (node_id, graph_id) DO NOTHING;

    -- Sweep edges: add scope rows where the other endpoint is also in this graph.
    WITH inserted AS (
        INSERT INTO pdb_edge_scope (edge_id, graph_id)
        SELECT e.edge_id, p_graph_id
        FROM pdb_edges_topology e
        WHERE (e.from_node = p_node_id OR e.to_node = p_node_id)
          AND EXISTS (
              SELECT 1 FROM pdb_node_graphs ng
              WHERE ng.graph_id = p_graph_id
                AND ng.node_id = CASE
                                    WHEN e.from_node = p_node_id THEN e.to_node
                                    ELSE e.from_node
                                  END
          )
        ON CONFLICT (edge_id, graph_id) DO NOTHING
        RETURNING 1
    )
    SELECT count(*) INTO v_edge_count FROM inserted;

    RETURN v_edge_count;
END $$;

COMMENT ON FUNCTION pdb_add_node_to_graph_id(BIGINT, INTEGER) IS
'pdb_add_node_to_graph by graph_id: the membership primitive the C paths
call.  Returns the number of edges that joined the graph.';

CREATE OR REPLACE FUNCTION pdb_add_node_to_graph(
    p_node_id    BIGINT,
    p_graph_name TEXT
) RETURNS BIGINT
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_graph_id   INTEGER;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pdb_nodes WHERE node_id = p_node_id) THEN
        RAISE EXCEPTION 'Node % does not exist', p_node_id;
    END IF;

    SELECT g.graph_id INTO v_graph_id
    FROM pdb_graphs g WHERE g.graph_name = p_graph_name;

    IF v_graph_id IS NULL THEN
        RAISE EXCEPTION 'Graph "%" does not exist', p_graph_name;
    END IF;

    RETURN pdb_add_node_to_graph_id(p_node_id, v_graph_id);
END $$;

COMMENT ON FUNCTION pdb_add_node_to_graph(BIGINT, TEXT) IS
'Add an existing node to a graph. Edges whose other endpoint is also in the
target graph become visible in that graph. Returns the number of edges
that joined.';


-- ----------------------------------------------------------------------------
-- pdb_remove_node_from_graph(node_id, graph_name) / pdb_remove_node_from_graph_id
--
-- Remove node from a graph. Does NOT delete the node itself.
-- Every edge where this node is an endpoint leaves the graph with it (the
-- default graph's bit for graph 1, the pdb_edge_scope row otherwise).
-- Returns the count of edges that left: 0 for a node that was not a member,
-- whose edges are left as they are.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_remove_node_from_graph_id(
    p_node_id  BIGINT,
    p_graph_id INTEGER
) RETURNS BIGINT
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- The membership goes, and the row stays (no collection).  A restricted
    -- session's node left in no graph is refused (_pdb_membership_remove).
    RETURN COALESCE(_pdb_membership_remove('node', p_node_id, p_graph_id, false), 0);
END $$;

COMMENT ON FUNCTION pdb_remove_node_from_graph_id(BIGINT, INTEGER) IS
'pdb_remove_node_from_graph by graph_id.  Returns the number of edges that
left the graph.';

CREATE OR REPLACE FUNCTION pdb_remove_node_from_graph(
    p_node_id    BIGINT,
    p_graph_name TEXT
) RETURNS BIGINT
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_graph_id     INTEGER;
BEGIN
    SELECT g.graph_id INTO v_graph_id
    FROM pdb_graphs g WHERE g.graph_name = p_graph_name;

    IF v_graph_id IS NULL THEN
        RAISE EXCEPTION 'Graph "%" does not exist', p_graph_name;
    END IF;

    RETURN pdb_remove_node_from_graph_id(p_node_id, v_graph_id);
END $$;

COMMENT ON FUNCTION pdb_remove_node_from_graph(BIGINT, TEXT) IS
'Remove a node from a graph (node itself remains, other memberships kept).
Edges touching this node lose their visibility in this graph.
Returns the number of edges that left.';


-- ----------------------------------------------------------------------------
-- pdb_node_graphs_of(node_id) -> SETOF TEXT
--
-- List the names of all graphs a node belongs to.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_node_graphs_of(p_node_id BIGINT)
RETURNS SETOF TEXT
LANGUAGE sql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT g.graph_name
    FROM pdb_graphs g
    WHERE (g.graph_id = 1 AND EXISTS (SELECT 1 FROM pdb_nodes n
                                      WHERE n.node_id = p_node_id AND n.in_default))
       OR EXISTS (SELECT 1 FROM pdb_node_graphs ng
                  WHERE ng.node_id = p_node_id AND ng.graph_id = g.graph_id)
    ORDER BY g.graph_name
$$;

COMMENT ON FUNCTION pdb_node_graphs_of(BIGINT) IS
'List all graph names that a node belongs to.';

CREATE OR REPLACE FUNCTION pdb_edge_graphs_of(p_edge_id BIGINT)
RETURNS SETOF TEXT
LANGUAGE sql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT g.graph_name
    FROM pdb_graphs g
    WHERE (g.graph_id = 1 AND EXISTS (SELECT 1 FROM pdb_edges_topology e
                                      WHERE e.edge_id = p_edge_id AND e.in_default))
       OR EXISTS (SELECT 1 FROM pdb_edge_scope es
                  WHERE es.edge_id = p_edge_id AND es.graph_id = g.graph_id)
    ORDER BY g.graph_name
$$;

COMMENT ON FUNCTION pdb_edge_graphs_of(BIGINT) IS
'List all graph names that an edge is visible in.';


-- ----------------------------------------------------------------------------
-- pdb_graph_members(graph_name) -> SETOF BIGINT
--
-- List all node IDs in a named graph.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_graph_members(p_graph_name TEXT)
RETURNS SETOF BIGINT
LANGUAGE sql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT m.node_id FROM (
        SELECT n.node_id FROM pdb_nodes n
        WHERE n.in_default AND p_graph_name = 'default'
        UNION ALL
        SELECT ng.node_id
        FROM pdb_node_graphs ng
        JOIN pdb_graphs g ON g.graph_id = ng.graph_id
        WHERE g.graph_name = p_graph_name
    ) m
    ORDER BY m.node_id
$$;

COMMENT ON FUNCTION pdb_graph_members(TEXT) IS
'List all node IDs in a named graph.';


-- ----------------------------------------------------------------------------
-- pdb_node_is_in_graph(node_id, graph_name) -> BOOLEAN
--
-- Membership predicate.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_node_is_in_graph(
    p_node_id    BIGINT,
    p_graph_name TEXT
) RETURNS BOOLEAN
LANGUAGE sql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT pdb_node_in_graph_id(p_node_id,
               (SELECT g.graph_id FROM pdb_graphs g WHERE g.graph_name = p_graph_name))
$$;

COMMENT ON FUNCTION pdb_node_is_in_graph(BIGINT, TEXT) IS
'True iff the given node is a member of the named graph.';


-- ----------------------------------------------------------------------------
-- pdb_node_in_graph_id / pdb_edge_in_graph_id -> BOOLEAN
--
-- Membership predicates by graph_id.  The SQL-layer counterpart of the C
-- pdb_scope_clause builder: any SQL function that filters pdb_nodes /
-- pdb_edges_topology rows by graph must use these (or the C builder), never the
-- advisory graph_id columns.  Two encodings, one rendering point: the
-- row's in_default bit answers for graph 1, the junction row for a named
-- graph.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_node_in_graph_id(
    p_node_id  BIGINT,
    p_graph_id INTEGER
) RETURNS BOOLEAN
LANGUAGE sql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE WHEN p_graph_id = 1
                THEN EXISTS (SELECT 1 FROM pdb_nodes n
                             WHERE n.node_id = p_node_id AND n.in_default)
                ELSE EXISTS (SELECT 1 FROM pdb_node_graphs ng
                             WHERE ng.node_id = p_node_id AND ng.graph_id = p_graph_id)
           END
$$;

COMMENT ON FUNCTION pdb_node_in_graph_id(BIGINT, INTEGER) IS
'True iff the given node is a member of the graph with this graph_id.';

-- PARALLEL SAFE: a function of its arguments and of two tables, with no
-- session state, so a worker answers as the leader does.  Its reads of the
-- topology are store reads, which scripts/check-parallel-worker-base.sh
-- holds to plans that scan a store table (TABLE_READS gives why).
CREATE OR REPLACE FUNCTION pdb_edge_in_graph_id(
    p_edge_id  BIGINT,
    p_graph_id INTEGER
) RETURNS BOOLEAN
LANGUAGE sql STABLE PARALLEL SAFE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE WHEN p_graph_id = 1
                THEN EXISTS (SELECT 1 FROM pdb_edges_topology e
                             WHERE e.edge_id = p_edge_id AND e.in_default)
                ELSE EXISTS (SELECT 1 FROM pdb_edge_scope es
                             WHERE es.edge_id = p_edge_id AND es.graph_id = p_graph_id)
           END
$$;

COMMENT ON FUNCTION pdb_edge_in_graph_id(BIGINT, INTEGER) IS
'True iff the given edge is a member of the graph with this graph_id.';

-- ----------------------------------------------------------------------------
-- The SQL scope helpers: a graph's relationships and nodes, for SQL and
-- PL/pgSQL bodies, applying what the C scope emitters apply
-- (pdb_scope_clause, pdb_scope_join in plexaridb.c).
--
--   _pdb_visible_topology()            every graph's topology rows
--   _pdb_visible_edges()               every graph's pdb_edges rows
--   _pdb_scope_topology(graph)         one graph's topology rows
--   _pdb_scope_edges(graph)            one graph's pdb_edges rows
--   _pdb_scope_edges_undirected(graph) the same, each in both directions
--   _pdb_scope_nodes(graph)            one graph's nodes
--
-- A relationship is admitted only when both its ends are nodes the caller
-- can see: the graph store's rule, written as the C emitters write it
-- (scope_edge_ends_condition), with the guard asked once per execution so
-- a kept plan run after SET ROLE by a restricted role applies the probe.
-- This gives the store's answer, not confidentiality: a condition the
-- caller puts on the result may be evaluated before the probe.
--
-- graph is a graph id; NULL or a negative id means the statement's graph
-- (its USE, or plexaridb.current_graph), resolved by _pdb_scope_graph once
-- per execution.  Membership is the row's in_default bit for graph 1 and a
-- junction row for a named graph.  Given a literal or a PL/pgSQL variable,
-- the planner folds the choice and, for graph 1, removes the junction join.
-- Every helper refuses under a graph projection's restriction, which only
-- the C emitters can apply (_pdb_scope_graph).
--
-- Each set-returning helper is one SELECT that PostgreSQL inlines into the
-- calling query: LANGUAGE sql, STABLE, not STRICT, not SECURITY DEFINER,
-- and no SET clause, since any of those stops the inlining and would
-- materialise every row on each call.  With no SET clause every name
-- inside is schema-qualified, operators included, so the caller's
-- search_path resolves nothing here (docs/security/playbook.md, SEC-14).
-- They run with the caller's rights: every privilege and policy decides as
-- for a direct read.  They are PARALLEL RESTRICTED: inlined, the marking
-- has no effect, and the plan's own parts decide; a call PostgreSQL does
-- not inline runs in the leader, which holds the statement's graph (a
-- worker has no Cypher USE state and would read another graph).  scripts/check-sql-edge-scope.sh holds SQL readers of
-- the relationship tables to these helpers.
-- ----------------------------------------------------------------------------

-- The graph a helper reads, and the projection gate (cypher_exec.c).
CREATE OR REPLACE FUNCTION _pdb_scope_graph(p_graph_id INTEGER)
RETURNS INTEGER
AS 'MODULE_PATHNAME', 'pdb_scope_graph_sql'
LANGUAGE C STABLE PARALLEL RESTRICTED;

CREATE OR REPLACE FUNCTION _pdb_visible_topology()
RETURNS SETOF pdb_edges_topology
LANGUAGE sql STABLE PARALLEL RESTRICTED
AS $$
    SELECT t.*
      FROM plexaridb.pdb_edges_topology t
     WHERE (SELECT plexaridb._pdb_scope_graph(1)) IS NOT NULL
       AND (NOT (SELECT plexaridb._pdb_scope_nodes_hidden())
            OR (plexaridb._pdb_scope_end_visible(t.from_node)
                AND plexaridb._pdb_scope_end_visible(t.to_node)))
$$;

CREATE OR REPLACE FUNCTION _pdb_visible_edges()
RETURNS SETOF pdb_edges
LANGUAGE sql STABLE PARALLEL RESTRICTED
AS $$
    SELECT e.*
      FROM plexaridb.pdb_edges e
     WHERE (SELECT plexaridb._pdb_scope_graph(1)) IS NOT NULL
       AND (NOT (SELECT plexaridb._pdb_scope_nodes_hidden())
            OR (plexaridb._pdb_scope_end_visible(e.from_node)
                AND plexaridb._pdb_scope_end_visible(e.to_node)))
$$;

CREATE OR REPLACE FUNCTION _pdb_scope_topology(p_graph_id INTEGER DEFAULT NULL)
RETURNS SETOF pdb_edges_topology
LANGUAGE sql STABLE PARALLEL RESTRICTED
AS $$
    SELECT t.*
      FROM plexaridb._pdb_visible_topology() t
      LEFT JOIN plexaridb.pdb_edge_scope es
             ON es.edge_id OPERATOR(pg_catalog.=) t.edge_id
            AND es.graph_id OPERATOR(pg_catalog.=)
                CASE WHEN p_graph_id OPERATOR(pg_catalog.>=) 0 THEN p_graph_id
                     ELSE (SELECT plexaridb._pdb_scope_graph(p_graph_id)) END
     WHERE CASE WHEN (CASE WHEN p_graph_id OPERATOR(pg_catalog.>=) 0 THEN p_graph_id
                           ELSE (SELECT plexaridb._pdb_scope_graph(p_graph_id)) END)
                     OPERATOR(pg_catalog.=) 1
                THEN t.in_default
                ELSE es.edge_id IS NOT NULL END
$$;

CREATE OR REPLACE FUNCTION _pdb_scope_edges(p_graph_id INTEGER DEFAULT NULL)
RETURNS SETOF pdb_edges
LANGUAGE sql STABLE PARALLEL RESTRICTED
AS $$
    SELECT e.*
      FROM plexaridb._pdb_visible_edges() e
      LEFT JOIN plexaridb.pdb_edge_scope es
             ON es.edge_id OPERATOR(pg_catalog.=) e.edge_id
            AND es.graph_id OPERATOR(pg_catalog.=)
                CASE WHEN p_graph_id OPERATOR(pg_catalog.>=) 0 THEN p_graph_id
                     ELSE (SELECT plexaridb._pdb_scope_graph(p_graph_id)) END
     WHERE CASE WHEN (CASE WHEN p_graph_id OPERATOR(pg_catalog.>=) 0 THEN p_graph_id
                           ELSE (SELECT plexaridb._pdb_scope_graph(p_graph_id)) END)
                     OPERATOR(pg_catalog.=) 1
                THEN e.in_default
                ELSE es.edge_id IS NOT NULL END
$$;

-- One scan, each row twice: the probe runs once per relationship, where
-- pdb_edges_undirected's two scans would run it twice.
CREATE OR REPLACE FUNCTION _pdb_scope_edges_undirected(p_graph_id INTEGER DEFAULT NULL)
RETURNS SETOF pdb_edges_undirected
LANGUAGE sql STABLE PARALLEL RESTRICTED
AS $$
    SELECT e.edge_id, d.from_node, d.to_node, e.edge_type, e.properties,
           e.weight, e.graph_id, e.in_default
      FROM plexaridb._pdb_scope_edges(p_graph_id) e
     CROSS JOIN LATERAL (VALUES (e.from_node, e.to_node),
                                (e.to_node, e.from_node)) AS d(from_node, to_node)
$$;

CREATE OR REPLACE FUNCTION _pdb_scope_nodes(p_graph_id INTEGER DEFAULT NULL)
RETURNS SETOF pdb_nodes
LANGUAGE sql STABLE PARALLEL RESTRICTED
AS $$
    SELECT n.*
      FROM plexaridb.pdb_nodes n
      LEFT JOIN plexaridb.pdb_node_graphs ng
             ON ng.node_id OPERATOR(pg_catalog.=) n.node_id
            AND ng.graph_id OPERATOR(pg_catalog.=)
                CASE WHEN p_graph_id OPERATOR(pg_catalog.>=) 0 THEN p_graph_id
                     ELSE (SELECT plexaridb._pdb_scope_graph(p_graph_id)) END
     WHERE (SELECT plexaridb._pdb_scope_graph(1)) IS NOT NULL
       AND CASE WHEN (CASE WHEN p_graph_id OPERATOR(pg_catalog.>=) 0 THEN p_graph_id
                           ELSE (SELECT plexaridb._pdb_scope_graph(p_graph_id)) END)
                     OPERATOR(pg_catalog.=) 1
                THEN n.in_default
                ELSE ng.node_id IS NOT NULL END
$$;

-- The refusal of a check that must see every relationship.  A node that
-- row security hides from the caller looks the same as a node that does
-- not exist, so a check over every relationship that reports ids, or acts
-- on them, would report a relationship as dangling, or name one, when only
-- its end is hidden.  Such a check calls this first and refuses for a
-- caller whose node reads row security may filter; it fails closed, as an
-- error, rather than answer wrongly.  It answers true otherwise, so a SQL
-- body can use it as a filter that runs once, before any row is read.
CREATE OR REPLACE FUNCTION _pdb_scope_refuse_restricted(p_what TEXT)
RETURNS boolean
LANGUAGE plpgsql STABLE PARALLEL RESTRICTED
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF plexaridb._pdb_scope_nodes_hidden() THEN
        RAISE EXCEPTION '% cannot run while row security may hide nodes from the caller', p_what
            USING ERRCODE = 'insufficient_privilege',
                  HINT = 'Run it as a role that row security does not restrict.';
    END IF;
    RETURN true;
END;
$$;

-- ----------------------------------------------------------------------------
-- The statement graph's rows, and its membership removals, for the APOC
-- procedures (files 023 through 026, and the module copy of 007_apoc.sql)
-- ----------------------------------------------------------------------------
-- The rows a Cypher MATCH reads in the running statement's graph (its USE,
-- or plexaridb.current_graph), through the SQL scope helpers above, so
-- membership and the relationship-ends rule have one definition.  The
-- APOC readers and refactors read these instead of the tables, so they
-- answer the graph the statement is in.  security_invoker: the caller's
-- privileges and row security apply, as through pdb_edges.  The APOC files
-- load first: CREATE EXTENSION does not check function bodies, and the
-- modules load after the extension.

CREATE OR REPLACE VIEW apoc__graph_nodes WITH (security_invoker = true) AS
SELECT n.* FROM plexaridb._pdb_scope_nodes(NULL) n;

CREATE OR REPLACE VIEW apoc__graph_edges WITH (security_invoker = true) AS
SELECT e.* FROM plexaridb._pdb_scope_edges(NULL) e;

GRANT SELECT ON apoc__graph_nodes, apoc__graph_edges TO PUBLIC;

-- Remove a node from the statement's graph, as the engine's DETACH DELETE
-- does: its membership and its relationships' there go, and a row left in
-- no graph is collected (pdb_delete_node_in_graph's rule, by graph id).
-- False when the node was not a member of that graph, and nothing changed.
CREATE OR REPLACE FUNCTION apoc__graph_delete_node(p_id bigint)
RETURNS boolean
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- The removal locks the node, then its relationships, as the engine's
    -- delete path does; its own removal of the membership, under the lock,
    -- answers whether the node was a member, and only then does anything
    -- else change or the row get collected.
    RETURN _pdb_membership_remove('node', p_id, pdb_statement_graph_id(), true)
           IS NOT NULL;
END;
$$ LANGUAGE plpgsql VOLATILE;

-- Remove a relationship from the statement's graph, as the engine's DELETE
-- does; a row left in no graph is collected.  False when it was not a
-- member of that graph, and nothing changed.
CREATE OR REPLACE FUNCTION apoc__graph_delete_edge(p_id bigint)
RETURNS boolean
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN _pdb_membership_remove('edge', p_id, pdb_statement_graph_id(), true)
           IS NOT NULL;
END;
$$ LANGUAGE plpgsql VOLATILE;



-- ----------------------------------------------------------------------------
-- pdb_scope_check() / pdb_scope_backfill()
--
-- The default-graph bit and the named-graph junction rows are the single
-- source of truth for every read path, so a row with neither is invisible
-- everywhere.  Databases written through paths that skipped the insert
-- hooks can hold such orphans.
--
-- pdb_scope_check reports them; pdb_scope_backfill repairs them: a node
-- joins its advisory-column graph, an edge joins every graph both its
-- endpoints share.  Backfill is an explicit operator action, never a side
-- effect of an extension upgrade.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_scope_check()
RETURNS TABLE (kind TEXT, id BIGINT, advisory_graph_id INTEGER)
LANGUAGE sql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- Reports ids from every graph: a restricted caller is refused first
    -- (a hidden node's relationships would otherwise be listed).
    SELECT * FROM (
    SELECT 'node'::text, n.node_id, n.graph_id
    FROM pdb_nodes n
    WHERE NOT n.in_default
      AND NOT EXISTS (SELECT 1 FROM pdb_node_graphs ng
                      WHERE ng.node_id = n.node_id)
    UNION ALL
    SELECT 'edge'::text, e.edge_id, e.graph_id
    FROM pdb_edges_topology e
    WHERE NOT e.in_default
      AND NOT EXISTS (SELECT 1 FROM pdb_edge_scope es
                      WHERE es.edge_id = e.edge_id)
    ) r
    WHERE (SELECT plexaridb._pdb_scope_refuse_restricted('pdb_scope_check'))
$$;

COMMENT ON FUNCTION pdb_scope_check() IS
'Lists nodes/edges that belong to no graph (missing junction rows).
Such rows are invisible to every read path; repair with
pdb_scope_backfill().';

CREATE OR REPLACE FUNCTION pdb_scope_backfill()
RETURNS TABLE (nodes_backfilled BIGINT, edges_backfilled BIGINT)
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_nodes BIGINT;
    v_edges BIGINT;
    v_nodes_edges_named BIGINT;
BEGIN
    -- An owner's tool: it writes every tenant's memberships at once.
    PERFORM pdb_tenant_refuse_tool('pdb_scope_backfill');
    UPDATE pdb_nodes SET in_default = true
     WHERE graph_id = 1 AND NOT in_default;
    GET DIAGNOSTICS v_nodes = ROW_COUNT;

    INSERT INTO pdb_node_graphs (node_id, graph_id)
    SELECT n.node_id, n.graph_id
    FROM pdb_nodes n
    WHERE n.graph_id <> 1
      AND EXISTS (SELECT 1 FROM pdb_graphs g WHERE g.graph_id = n.graph_id)
    ON CONFLICT (node_id, graph_id) DO NOTHING;
    GET DIAGNOSTICS v_edges = ROW_COUNT;
    v_nodes := v_nodes + v_edges;

    UPDATE pdb_edges_topology e SET in_default = true
     WHERE NOT e.in_default
       AND EXISTS (SELECT 1 FROM pdb_nodes nf WHERE nf.node_id = e.from_node AND nf.in_default)
       AND EXISTS (SELECT 1 FROM pdb_nodes nt WHERE nt.node_id = e.to_node AND nt.in_default);
    GET DIAGNOSTICS v_edges = ROW_COUNT;

    INSERT INTO pdb_edge_scope (edge_id, graph_id)
    SELECT e.edge_id, ng_from.graph_id
    FROM pdb_edges_topology e
    JOIN pdb_node_graphs ng_from ON ng_from.node_id = e.from_node
    JOIN pdb_node_graphs ng_to   ON ng_to.node_id = e.to_node
                                AND ng_to.graph_id = ng_from.graph_id
    WHERE ng_from.graph_id <> 1
    ON CONFLICT (edge_id, graph_id) DO NOTHING;
    GET DIAGNOSTICS v_nodes_edges_named = ROW_COUNT;
    v_edges := v_edges + v_nodes_edges_named;

    nodes_backfilled := v_nodes;
    edges_backfilled := v_edges;
    RETURN NEXT;
END $$;

COMMENT ON FUNCTION pdb_scope_backfill() IS
'Idempotently rebuilds missing memberships: nodes join their advisory
graph (the default-graph bit for graph 1, a junction row otherwise),
edges join every graph both endpoints share.  Counts are memberships
written.';

-- ----------------------------------------------------------------------------
-- pdb_scope_gc()
--
-- Operator sweep for scopeless residue.  It REPORTS what it would collect
-- and deletes nothing.
--
-- WHY IT DOES NOT DELETE.  The sweep infers "this row is garbage" from the
-- ABSENCE of a pdb_edge_scope row.  That table records the intersection of
-- the two endpoints' graph memberships -- it answers "which graphs can SEE
-- this edge", not "who owns it".  An edge can be perfectly owned and
-- legitimately invisible, and a deleting sweep would destroy it.  Two
-- routes reach that state: an ordinary
-- pdb_remove_node_from_graph() call, needing no GUC and no privilege, and
-- the plexaridb.bulk_edge_insert fast path.  Neither is exotic and neither
-- is the user asking for a deletion.
--
-- Nor is it limited to user rows: from the same state the predicate also
-- matches SYNC-OWNED edges, and only the Mapped Graph write guard would
-- stop a deleting sweep there.  A guard can hide a defect in a path it was
-- never meant to protect: any change that relaxed the guard would unmask a
-- destructive sweep nobody is watching.
--
-- WHAT STILL COLLECTS, and must.  The last-membership GC (deleting a row's
-- last membership garbage-collects the row) is a DIFFERENT mechanism that
-- happens to share this name: DETACH DELETE reaches pdb_scope_gc_node/_edge
-- below, and that caller has already established the row is leaving its
-- last graph.  It has the ownership fact this sweep lacks, so it collects.
-- Do not "fix" the primitives to match the sweep -- see their comment
-- blocks.
--
-- nodes_collected / edges_collected count what a deleting sweep WOULD
-- collect, so a caller reading a count still reads a meaningful one rather
-- than a zero.
--
-- Remedy for a row this reports: pdb_scope_backfill() re-derives
-- membership from the advisory column / endpoint co-membership and is the
-- repair.  Deliberate removal is pdb_purge_node() / pdb_purge_edge(),
-- which say what they do.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_scope_gc()
RETURNS TABLE (nodes_collected BIGINT, edges_collected BIGINT)
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_nodes BIGINT;
    v_edges BIGINT;
BEGIN
    -- Counted, not deleted.  The predicates are the ones a deleting sweep
    -- would use, so the reported numbers are exactly what it would destroy,
    -- which is what makes this diagnosable rather than merely safe.
    SELECT count(*) INTO v_edges
      FROM pdb_edges_topology e
     WHERE NOT e.in_default
       AND NOT EXISTS (SELECT 1 FROM pdb_edge_scope es
                       WHERE es.edge_id = e.edge_id);

    SELECT count(*) INTO v_nodes
      FROM pdb_nodes n
     WHERE NOT n.in_default
       AND NOT EXISTS (SELECT 1 FROM pdb_node_graphs ng
                       WHERE ng.node_id = n.node_id);

    nodes_collected := v_nodes;
    edges_collected := v_edges;
    RETURN NEXT;
END $$;

COMMENT ON FUNCTION pdb_scope_gc() IS
'REPORTS rows that belong to no graph, and deletes nothing.
nodes_collected / edges_collected count what would be collected.

It stopped deleting because a missing pdb_edge_scope row means "no graph
can currently see this edge", not "nobody owns it" -- an ordinary
pdb_remove_node_from_graph() produces that state on a live user edge, and
the sweep destroyed it.  Repair with pdb_scope_backfill(); remove
deliberately with pdb_purge_node() / pdb_purge_edge().

Last-membership GC on DELETE is unaffected: that path knows the row is
leaving its last graph and still collects.';

-- ----------------------------------------------------------------------------
-- pdb_scope_gc_node(id) / pdb_scope_gc_edge(id)
--
-- Last-membership GC primitives: collect the row iff it belongs to no
-- graph -- NOT in_default AND no junction row.  Both halves: default-graph
-- membership is the bit, not a junction row, so a missing junction row
-- alone does not mean "member of nothing".  A collected node takes its
-- scopeless incident edge rows.
--
-- THESE DELETE, DELIBERATELY, NOT BY OVERSIGHT.
-- pdb_scope_gc() above reports instead of deleting, and the obvious next
-- thought -- "make these match" -- is wrong.
--
-- The difference is the caller's knowledge, not the predicate's text.
-- The sweep runs over the whole database and infers ownership from a
-- scope row's absence, which is not evidence of ownership.  These collect
-- only a row the transaction's own delete has just taken out of a graph:
-- the delete registered the row (pdb_departure_register in plexaridb.c),
-- removed its membership under the row lock, and, because that removal
-- changed a row, marked it proven (pdb_departure_prove).  Any other id is
-- refused with an error, whoever calls: a row that was already in no
-- graph is not the delete's to collect, and calling a primitive directly
-- cannot hand it the delete path's authority.  The delete paths that
-- prove rows are pdb_delete_node_in_graph / pdb_delete_edge_in_graph and
-- the APOC delete helpers (through _pdb_membership_remove) and the Cypher
-- DELETE.  The deliberate global removals, pdb_purge_node() and
-- pdb_purge_edge(), do not use these primitives.
--
-- The scoping contract promises exactly this behaviour -- "deleting the
-- last membership garbage-collects the row" -- and matrix case 9
-- (test/sql/plexaridb_membership_matrix.sql) is its proving test.
--
-- Both return BOOLEAN: whether the row was collected.  The Cypher DELETE
-- counts what its own membership removal changed, not this answer.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_scope_gc_edge(p_edge_id BIGINT)
RETURNS BOOLEAN
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
SET enable_seqscan = off
AS $$
BEGIN
    IF NOT _pdb_departure_collectable('pdb_edges_topology'::regclass, p_edge_id) THEN
        RAISE EXCEPTION 'edge % is not one this transaction''s delete took out of a graph', p_edge_id
            USING ERRCODE = 'object_not_in_prerequisite_state',
                  HINT = 'Delete it with Cypher DELETE or pdb_delete_edge_in_graph(), '
                         'or remove it everywhere with pdb_purge_edge().';
    END IF;
    DELETE FROM pdb_edges_topology e
     WHERE e.edge_id = p_edge_id
       AND NOT e.in_default
       AND NOT EXISTS (SELECT 1 FROM pdb_edge_scope es
                       WHERE es.edge_id = e.edge_id);
    RETURN FOUND;
END $$;

COMMENT ON FUNCTION pdb_scope_gc_edge(BIGINT) IS
'Collects the edge row iff it belongs to no graph, for the delete that has
just taken it out of its graph in this transaction; refuses any other id.
Caller holds the edge row lock.  Returns true when the row was collected.';

-- Both run per collected entity, so every read in them is a probe by key:
-- the incident edges are found from each end separately (an OR across the
-- two endpoint columns plans as a scan of the whole topology on the
-- access method), and enable_seqscan=off keeps a small or freshly built
-- table's estimates from choosing a scan anyway.
CREATE OR REPLACE FUNCTION pdb_scope_gc_node(p_node_id BIGINT)
RETURNS BOOLEAN
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
SET enable_seqscan = off
AS $$
BEGIN
    IF NOT _pdb_departure_collectable('pdb_nodes'::regclass, p_node_id) THEN
        RAISE EXCEPTION 'node % is not one this transaction''s delete took out of a graph', p_node_id
            USING ERRCODE = 'object_not_in_prerequisite_state',
                  HINT = 'Delete it with Cypher DELETE or pdb_delete_node_in_graph(), '
                         'or remove it everywhere with pdb_purge_node().';
    END IF;
    -- THE INCIDENT-EDGE DELETE IS FORCED, NOT DISCRETIONARY.  Do not
    -- narrow it -- it looks narrowable, and it cannot work:
    --
    --   _pdb_nodes_delete_guard (001_schema.sql) refuses to delete a node
    --   that still has ANY edge.  Preserve one incident edge here and the
    --   node DELETE below fails with "node % still has relationships",
    --   breaking DETACH DELETE on the ordinary case, not just the edge
    --   case.
    --
    -- The case that looks like a defect: an edge whose OTHER endpoint is
    -- still a member of some other graph goes too, leaving that endpoint
    -- alive and disconnected.  That is correct.  The scoping contract
    -- specifies it -- "a GC'd node takes its now-scopeless incident edge
    -- rows with it" -- and the edge is ALREADY unreachable from every
    -- graph before this runs: the other endpoint left this graph, and the
    -- node being deleted was never in theirs.  Cypher returns zero rows for
    -- it in both graphs beforehand.  Nothing observable is destroyed.
    --
    -- Making this conditional breaks the delete path wherever it is put:
    -- refusing in pdb_remove_node_from_graph refuses the membership
    -- removal pdb_delete_node_in_graph makes through it, and keeping the
    -- edge here fails the node DELETE as above.
    DELETE FROM pdb_edges_topology e
     WHERE e.from_node = p_node_id
       AND NOT e.in_default
       AND NOT EXISTS (SELECT 1 FROM pdb_edge_scope es
                       WHERE es.edge_id = e.edge_id);
    DELETE FROM pdb_edges_topology e
     WHERE e.to_node = p_node_id
       AND NOT e.in_default
       AND NOT EXISTS (SELECT 1 FROM pdb_edge_scope es
                       WHERE es.edge_id = e.edge_id);
    DELETE FROM pdb_nodes n
     WHERE n.node_id = p_node_id
       AND NOT n.in_default
       AND NOT EXISTS (SELECT 1 FROM pdb_node_graphs ng
                       WHERE ng.node_id = n.node_id);
    RETURN FOUND;
END $$;

COMMENT ON FUNCTION pdb_scope_gc_node(BIGINT) IS
'Collects the node row iff it belongs to no graph, taking its scopeless
incident edge rows with it, for the delete that has just taken it out of
its graph in this transaction; refuses any other id.  Caller holds the
node + incident edge row locks.  Returns true when the node row was
collected.';

-- ----------------------------------------------------------------------------
-- pdb_membership_migrate()
--
-- Moves a database that records default-graph membership as junction rows
-- for graph 1 to the bit encoding, once, as an explicit operator step: the
-- installer does no data work.
--
-- What it does, in order:
--   1. clears in_default on every row that has NO graph-1 junction row
--      (the column defaults to true, and in the junction encoding,
--      membership in the default graph is exactly the presence of that
--      row);
--   2. drops the graph-1 junction rows -- TRUNCATE when the junctions hold
--      nothing else (the single-graph case: instant, space returned),
--      DELETE otherwise (then VACUUM the two tables);
--   3. validates the named-only CHECK constraints.  Their validated state
--      is the "migrated" marker: a second call is a no-op, and a fresh
--      install (validated at install) never runs step 1, which would
--      otherwise clear every row's bit.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_membership_migrate()
RETURNS TABLE (nodes_cleared BIGINT, edges_cleared BIGINT,
               node_rows_dropped BIGINT, edge_rows_dropped BIGINT,
               method TEXT)
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_validated BOOLEAN;
    v_rows  BIGINT;
    v_total BIGINT;
BEGIN
    -- An owner's tool: it truncates the membership tables.
    PERFORM pdb_tenant_refuse_tool('pdb_membership_migrate');
    SELECT bool_and(c.convalidated) INTO v_validated
      FROM pg_constraint c
     WHERE c.conname IN ('pdb_node_graphs_named_only', 'pdb_edge_scope_named_only');
    IF v_validated IS NULL THEN
        RAISE EXCEPTION 'named-only junction constraints are missing; re-apply the extension SQL';
    END IF;
    IF v_validated THEN
        nodes_cleared := 0; edges_cleared := 0;
        node_rows_dropped := 0; edge_rows_dropped := 0;
        method := 'already-migrated';
        RETURN NEXT;
        RETURN;
    END IF;

    -- Step 1, with the single-graph shortcut: when every row has its
    -- graph-1 junction row (the counts agree, and the junction PK makes
    -- a row per entity at most), the anti-join would update nothing
    -- and is skipped: on a large single-graph database that is two
    -- index-only counts instead of two anti-joins over every row.
    SELECT count(*) INTO v_rows FROM pdb_node_graphs WHERE graph_id = 1;
    SELECT count(*) INTO v_total FROM pdb_nodes;
    IF v_rows = v_total THEN
        nodes_cleared := 0;
    ELSE
        UPDATE pdb_nodes n SET in_default = false
         WHERE n.in_default
           AND NOT EXISTS (SELECT 1 FROM pdb_node_graphs ng
                           WHERE ng.node_id = n.node_id AND ng.graph_id = 1);
        GET DIAGNOSTICS nodes_cleared = ROW_COUNT;
    END IF;
    RAISE NOTICE 'pdb_membership_migrate: nodes % of % had a default-graph row; cleared %',
        v_rows, v_total, nodes_cleared;

    SELECT count(*) INTO v_rows FROM pdb_edge_scope WHERE graph_id = 1;
    SELECT count(*) INTO v_total FROM pdb_edges_topology;
    IF v_rows = v_total THEN
        edges_cleared := 0;
    ELSE
        UPDATE pdb_edges_topology e SET in_default = false
         WHERE e.in_default
           AND NOT EXISTS (SELECT 1 FROM pdb_edge_scope es
                           WHERE es.edge_id = e.edge_id AND es.graph_id = 1);
        GET DIAGNOSTICS edges_cleared = ROW_COUNT;
    END IF;
    RAISE NOTICE 'pdb_membership_migrate: edges % of % had a default-graph row; cleared %',
        v_rows, v_total, edges_cleared;

    IF NOT EXISTS (SELECT 1 FROM pdb_node_graphs WHERE graph_id <> 1)
       AND NOT EXISTS (SELECT 1 FROM pdb_edge_scope WHERE graph_id <> 1) THEN
        SELECT count(*) INTO node_rows_dropped FROM pdb_node_graphs;
        SELECT count(*) INTO edge_rows_dropped FROM pdb_edge_scope;
        TRUNCATE pdb_node_graphs, pdb_edge_scope;
        method := 'truncate';
    ELSE
        DELETE FROM pdb_node_graphs WHERE graph_id = 1;
        GET DIAGNOSTICS node_rows_dropped = ROW_COUNT;
        DELETE FROM pdb_edge_scope WHERE graph_id = 1;
        GET DIAGNOSTICS edge_rows_dropped = ROW_COUNT;
        method := 'delete';
    END IF;

    ALTER TABLE pdb_node_graphs VALIDATE CONSTRAINT pdb_node_graphs_named_only;
    ALTER TABLE pdb_edge_scope  VALIDATE CONSTRAINT pdb_edge_scope_named_only;
    RETURN NEXT;
END $$;

COMMENT ON FUNCTION pdb_membership_migrate() IS
'One-time move of default-graph membership from graph-1 junction rows to
the in_default bit.  Clears the bit on rows that had no graph-1
row, drops the graph-1 rows (TRUNCATE when nothing else is there,
otherwise a DELETE, so VACUUM the junctions afterwards), validates the
named-only constraints.  A second call reports already-migrated and changes nothing.';

-- ----------------------------------------------------------------------------
-- pdb_reserved_key_check() / pdb_reserved_key_rename(from, to)
--
-- Legacy-data tooling for the reserved property namespace.  Interactive
-- writes reject reserved keys, but COPY/pg_restore and bulk loaders
-- bypass the API layer, so legacy dumps restore silently; run the check
-- as the standard post-restore step.  Stored reserved keys are
-- always user-written (the engine never stores system fields), so
-- renaming them is always safe.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_reserved_key_check()
RETURNS TABLE (kind TEXT, id BIGINT, offending_keys TEXT[])
LANGUAGE sql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- Reports ids from every graph: a restricted caller is refused first
    -- (a hidden node's relationships would otherwise be listed).
    SELECT * FROM (
    SELECT 'node'::text, n.node_id,
           ARRAY(SELECT k FROM jsonb_object_keys(n.properties) k
                  WHERE k IN ('_id', '_labels', '_type', '_start', '_end'))
    FROM pdb_nodes n
    WHERE n.properties ?| ARRAY['_id', '_labels', '_type', '_start', '_end']
    UNION ALL
    SELECT 'edge'::text, e.edge_id,
           ARRAY(SELECT k FROM jsonb_object_keys(e.properties) k
                  WHERE k IN ('_id', '_labels', '_type', '_start', '_end'))
    FROM pdb_edge_payload e
    WHERE e.properties ?| ARRAY['_id', '_labels', '_type', '_start', '_end']
    ) r
    WHERE (SELECT plexaridb._pdb_scope_refuse_restricted('pdb_reserved_key_check'))
$$;

COMMENT ON FUNCTION pdb_reserved_key_check() IS
'Reports stored properties that use reserved system keys.  Standard
post-restore step: such keys are unreadable through Cypher property
access (system values win) until renamed with
pdb_reserved_key_rename().';

-- No SET clause: a GUC-setting procedure runs atomically and cannot
-- COMMIT its batches.  Table references stay schema-resolvable via the
-- caller's search_path (the extension schema precedes public).
CREATE OR REPLACE PROCEDURE pdb_reserved_key_rename(
    p_from TEXT,
    p_to   TEXT,
    INOUT nodes_changed BIGINT DEFAULT 0,
    INOUT edges_changed BIGINT DEFAULT 0
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_batch  CONSTANT INT := 10000;
    v_n      BIGINT;
BEGIN
    IF p_from NOT IN ('_id', '_labels', '_type', '_start', '_end') THEN
        RAISE EXCEPTION 'pdb_reserved_key_rename: "%" is not a reserved key', p_from;
    END IF;
    IF p_to IN ('_id', '_labels', '_type', '_start', '_end') THEN
        RAISE EXCEPTION 'pdb_reserved_key_rename: target "%" is itself reserved', p_to;
    END IF;

    nodes_changed := 0;
    edges_changed := 0;

    LOOP
        UPDATE pdb_nodes n
           SET properties = (n.properties - p_from)
                            || jsonb_build_object(p_to, n.properties -> p_from)
         WHERE n.node_id IN (SELECT n2.node_id FROM pdb_nodes n2
                              WHERE n2.properties ? p_from
                              LIMIT v_batch);
        GET DIAGNOSTICS v_n = ROW_COUNT;
        nodes_changed := nodes_changed + v_n;
        EXIT WHEN v_n = 0;
        COMMIT;
    END LOOP;

    LOOP
        UPDATE pdb_edge_payload e
           SET properties = (e.properties - p_from)
                            || jsonb_build_object(p_to, e.properties -> p_from)
         WHERE e.edge_id IN (SELECT e2.edge_id FROM pdb_edge_payload e2
                              WHERE e2.properties ? p_from
                              LIMIT v_batch);
        GET DIAGNOSTICS v_n = ROW_COUNT;
        edges_changed := edges_changed + v_n;
        EXIT WHEN v_n = 0;
        COMMIT;
    END LOOP;
END $$;

COMMENT ON PROCEDURE pdb_reserved_key_rename(TEXT, TEXT, BIGINT, BIGINT) IS
'Renames a stored reserved property key on every node/edge, batched
with per-batch commits for large tables.  Refuses reserved targets;
reports rows changed via the INOUT parameters.';

-- ----------------------------------------------------------------------------
-- pdb_purge_node(id) / pdb_purge_edge(id)
--
-- Deliberate global removal: delete the entity from EVERY graph and
-- drop the row, regardless of remaining memberships.  DELETE removes
-- membership in the current graph only (GC when last); purge is the
-- explicit "everywhere" escape hatch, available on purpose, never by
-- accident.  A purged
-- node takes all its incident edge rows with it.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_purge_node(p_node_id BIGINT)
RETURNS BOOLEAN
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- Same lock order as the delete paths (node, then incident edges)
    -- so purge serializes with concurrent membership removers.
    PERFORM 1 FROM pdb_nodes WHERE node_id = p_node_id FOR UPDATE;
    IF NOT FOUND THEN
        RETURN FALSE;
    END IF;
    PERFORM 1 FROM pdb_edges_topology
     WHERE from_node = p_node_id OR to_node = p_node_id FOR UPDATE;

    DELETE FROM pdb_edge_scope es
     USING pdb_edges_topology e
     WHERE es.edge_id = e.edge_id
       AND (e.from_node = p_node_id OR e.to_node = p_node_id);
    DELETE FROM pdb_edges_topology
     WHERE from_node = p_node_id OR to_node = p_node_id;
    DELETE FROM pdb_node_graphs WHERE node_id = p_node_id;
    DELETE FROM pdb_nodes WHERE node_id = p_node_id;
    RETURN TRUE;
END $$;

COMMENT ON FUNCTION pdb_purge_node(BIGINT) IS
'Global removal: deletes the node from every graph and drops the row,
taking all incident edge rows with it.  Use pdb_delete_node_in_graph /
Cypher DELETE for per-graph removal.';

CREATE OR REPLACE FUNCTION pdb_purge_edge(p_edge_id BIGINT)
RETURNS BOOLEAN
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM 1 FROM pdb_edges_topology WHERE edge_id = p_edge_id FOR UPDATE;
    IF NOT FOUND THEN
        RETURN FALSE;
    END IF;

    DELETE FROM pdb_edge_scope WHERE edge_id = p_edge_id;
    DELETE FROM pdb_edges_topology WHERE edge_id = p_edge_id;
    RETURN TRUE;
END $$;

COMMENT ON FUNCTION pdb_purge_edge(BIGINT) IS
'Global removal: deletes the edge from every graph and drops the row.
Use pdb_delete_edge_in_graph / Cypher DELETE for per-graph removal.';


-- ============================================================================
-- Single-call write helpers for graph-targeted writes.
--
-- These wrap pdb_create_node / pdb_create_edge with the membership
-- changes a non-default graph needs, for a caller that names the graph in
-- the call rather than with USE.
--
-- Semantics (for the create functions, NAME = NULL or 'default' is
-- identical to calling pdb_create_node or pdb_create_edge):
--   pdb_create_node_in_graph: create then move membership from default to NAME
--   pdb_delete_node_in_graph: remove from NAME; last membership anywhere
--                             garbage-collects the row (+ scopeless edges)
--   pdb_create_edge_in_graph: create then ensure both endpoints are in NAME
--   pdb_delete_edge_in_graph: remove from NAME; last membership anywhere
--                             garbage-collects the row
--
-- All run as one statement so the transaction boundary is the libpq exec.
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_create_node_in_graph(
    p_node_id    BIGINT,
    p_label      TEXT,
    p_properties JSONB DEFAULT '{}'::jsonb,
    p_graph_name TEXT DEFAULT NULL
) RETURNS BIGINT
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM pdb_create_node(p_node_id, p_label, p_properties);

    -- Default-graph case: trigger already added the node to graph 1, done.
    IF p_graph_name IS NULL OR p_graph_name = 'default' THEN
        RETURN p_node_id;
    END IF;

    -- Non-default: add to target graph, then remove from default.
    -- The remove also strips the auto-added pdb_edge_scope rows for graph 1.
    PERFORM pdb_add_node_to_graph(p_node_id, p_graph_name);
    PERFORM pdb_remove_node_from_graph(p_node_id, 'default');

    RETURN p_node_id;
END $$;

COMMENT ON FUNCTION pdb_create_node_in_graph(BIGINT, TEXT, JSONB, TEXT) IS
'Create a node and place it in the named graph (default if NULL or "default"):
the node is visible only in the target graph, not in the default graph.';


CREATE OR REPLACE FUNCTION pdb_delete_node_in_graph(
    p_node_id    BIGINT,
    p_graph_name TEXT DEFAULT NULL
) RETURNS BOOLEAN
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_graph_id INTEGER;
BEGIN
    -- One rule for every graph, default included: remove this graph's
    -- membership; when that was the node's last membership anywhere,
    -- garbage-collect the row, and the row takes its now-scopeless
    -- incident edge rows with it.  For global removal regardless of
    -- remaining memberships, use pdb_purge_node.
    --
    -- The row locks (node first, then its incident edges — the same
    -- order the Cypher mutate path takes) serialize concurrent removers
    -- of different memberships of the same entity: the second remover
    -- sees the first one's committed scope deletion, so exactly one of
    -- them garbage-collects and no scopeless row is stranded.
    -- _pdb_membership_remove takes them, removes the membership and
    -- collects, and a collected row records no departure marker.
    IF p_graph_name IS NULL OR p_graph_name = 'default' THEN
        v_graph_id := 1;
    ELSE
        SELECT g.graph_id INTO v_graph_id FROM pdb_graphs g
         WHERE g.graph_name = p_graph_name;
        IF v_graph_id IS NULL THEN
            RAISE EXCEPTION 'Graph "%" does not exist', p_graph_name;
        END IF;
    END IF;
    -- False when the node was not a member of the graph (or does not
    -- exist, or the caller cannot see it): nothing changed.
    RETURN _pdb_membership_remove('node', p_node_id, v_graph_id, true) IS NOT NULL;
END $$;

COMMENT ON FUNCTION pdb_delete_node_in_graph(BIGINT, TEXT) IS
'Delete a node from a graph: its membership there goes, and the row is
deleted when no other graph holds it. Other graphs unaffected. False, with
nothing changed, when the node is not a member of the graph.';


CREATE OR REPLACE FUNCTION pdb_create_edge_in_graph(
    p_from_node  BIGINT,
    p_to_node    BIGINT,
    p_edge_type  TEXT,
    p_properties JSONB DEFAULT '{}'::jsonb,
    p_graph_name TEXT DEFAULT NULL
) RETURNS BIGINT
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_edge_id   BIGINT;
    v_graph_id  INTEGER;
BEGIN
    -- Default-graph case: pdb_create_edge's own behavior; the scope
    -- trigger handles membership.
    -- pdb_create_edge returns VOID and bumps pdb_edge_id_seq; recover
    -- the new edge_id via currval() in the same session.
    IF p_graph_name IS NULL OR p_graph_name = 'default' THEN
        PERFORM pdb_create_edge(p_from_node, p_to_node, p_edge_type, p_properties);
        RETURN currval('pdb_edge_id_seq');
    END IF;

    -- Non-default: ensure both endpoints are members of the target graph
    -- BEFORE creating the edge, so the auto-scope trigger's intersection-of-
    -- memberships logic produces the right pdb_edge_scope row.
    SELECT g.graph_id INTO v_graph_id FROM pdb_graphs g
        WHERE g.graph_name = p_graph_name;
    IF v_graph_id IS NULL THEN
        RAISE EXCEPTION 'Graph "%" does not exist', p_graph_name;
    END IF;

    PERFORM pdb_add_node_to_graph(p_from_node, p_graph_name);
    IF p_from_node <> p_to_node THEN
        PERFORM pdb_add_node_to_graph(p_to_node, p_graph_name);
    END IF;

    PERFORM pdb_create_edge(p_from_node, p_to_node, p_edge_type, p_properties);
    v_edge_id := currval('pdb_edge_id_seq');

    -- The pdb_edges_topology row has graph_id=1 (advisory). The insert hooks made
    -- the edge a member of every graph both endpoints share, the default
    -- graph included when both endpoints are in it. Clear the default
    -- bit so the edge is visible only in the target graph.
    UPDATE pdb_edges_topology SET in_default = false
     WHERE edge_id = v_edge_id AND in_default;

    RETURN v_edge_id;
END $$;

COMMENT ON FUNCTION pdb_create_edge_in_graph(BIGINT, BIGINT, TEXT, JSONB, TEXT) IS
'Create an edge visible only in the named graph. Auto-adds both endpoints to
the target graph if they are not already members.';


CREATE OR REPLACE FUNCTION pdb_delete_edge_in_graph(
    p_edge_id    BIGINT,
    p_graph_name TEXT DEFAULT NULL
) RETURNS BOOLEAN
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_graph_id INTEGER;
BEGIN
    IF p_graph_name IS NULL OR p_graph_name = 'default' THEN
        v_graph_id := 1;
    ELSE
        SELECT g.graph_id INTO v_graph_id FROM pdb_graphs g
            WHERE g.graph_name = p_graph_name;
        IF v_graph_id IS NULL THEN
            RAISE EXCEPTION 'Graph "%" does not exist', p_graph_name;
        END IF;
    END IF;

    -- One rule for every graph, default included: remove this graph's
    -- membership; garbage-collect the row when that was its last
    -- membership anywhere.  The row lock serializes concurrent removers
    -- (see pdb_delete_node_in_graph).  For global removal, use
    -- pdb_purge_edge.  _pdb_membership_remove takes the lock, removes the
    -- membership and collects; a collected row records no departure
    -- marker.
    -- False when the edge was not a member of the graph (or does not
    -- exist, or the caller cannot see it): nothing changed.
    RETURN _pdb_membership_remove('edge', p_edge_id, v_graph_id, true) IS NOT NULL;
END $$;

COMMENT ON FUNCTION pdb_delete_edge_in_graph(BIGINT, TEXT) IS
'Delete an edge from a graph: its membership there goes, and the row is
deleted when no other graph holds it. False, with nothing changed, when the
edge is not a member of the graph.';
