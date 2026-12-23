-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- PlexariDB extension: the graph schema.  This file creates the graph
-- catalog, the store's table and index access methods, the node and edge
-- tables, graph membership, the count store, the edge-type catalog, the
-- pdb_edges view and the registries the graph store reads at a build.

-- ============================================================================
-- The extension's schema is the installing role's or a superuser's.  A
-- schema of that name another role created beforehand would hold the
-- extension's tables and functions under a stranger's ownership, free to
-- add a relation there; the graph store takes the extension's tables by
-- their names in this schema.
-- ============================================================================
DO $$
DECLARE
    nsp_owner oid;
    nsp_name  name;
BEGIN
    SELECT n.nspowner, n.nspname INTO nsp_owner, nsp_name
      FROM pg_catalog.pg_extension e
      JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
     WHERE e.extname = 'plexaridb';
    IF nsp_owner IS NOT NULL
       AND nsp_owner <> (SELECT r.oid FROM pg_catalog.pg_roles r WHERE r.rolname = current_user)
       AND NOT (SELECT r.rolsuper FROM pg_catalog.pg_roles r WHERE r.oid = nsp_owner) THEN
        RAISE EXCEPTION 'plexaridb cannot install into schema "%": it belongs to role %, which is neither a superuser nor the installing role',
            nsp_name, nsp_owner::regrole
            USING HINT = 'Drop the schema, or have a superuser own it, and install the extension again.';
    END IF;
END $$;

-- ============================================================================
-- Multi-Graph Catalog
-- ============================================================================

CREATE TABLE IF NOT EXISTS pdb_graphs (
    graph_id SERIAL PRIMARY KEY,
    graph_name TEXT UNIQUE NOT NULL,
    created_at TIMESTAMP DEFAULT NOW()
);
INSERT INTO pdb_graphs (graph_id, graph_name) VALUES (1, 'default') ON CONFLICT DO NOTHING;
SELECT setval('pdb_graphs_graph_id_seq', GREATEST(1, (SELECT MAX(graph_id) FROM pdb_graphs)));

-- One row once any node or relationship has been written outside the
-- default graph (pdb_default_graph_departed, 002_core_crud.sql).  While it
-- is empty and pdb_graphs holds only the default graph, every row is in the
-- default graph and reads skip the membership filter; once it holds its
-- row, they filter on in_default.  No role but its owner may write it
-- directly; it is written by the departure triggers, which a confined
-- session reaches only by deleting a row or by a departure a named graph
-- holds, and cleared by pdb_default_graph_rederive().  A session that
-- neither row security nor a scope setting confines, and that may UPDATE
-- the graph tables, is trusted with them and can still record it.
CREATE TABLE IF NOT EXISTS pdb_default_graph_partial (
    marker INT PRIMARY KEY CHECK (marker = 1)
);
REVOKE ALL ON pdb_default_graph_partial FROM PUBLIC;

-- Graph schema tables: pdb_nodes and the edge tables live on the access
-- method below, and are created after it.

-- ============================================================================
-- Edges: the row split
--
-- pdb_edges_topology holds what the graph IS: the two endpoints, the type
-- id, the advisory home graph and the default-graph membership bit --
-- 26 bytes of facts in a 60-byte row.  pdb_edge_payload holds a row only
-- for an edge that carries a property or a non-default weight; an edge
-- with neither costs no payload row at all.
-- pdb_edges is the view over the two, updatable through INSTEAD OF
-- triggers (defined below the edge-type catalog it reads).  It gives a
-- reader one row per edge with the edge's columns; it has no created_at
-- column.
--
-- The CSR store's heap TIDs, the CSR-backed adjacency indexes, the
-- membership bit and the delete paths all live on the topology table.
-- Row-level triggers that need the composite row live on the topology
-- table too (they see the type id; the payload is one probe away), and
-- what needs the properties lives on the payload table.
--
-- This SQL builds the split shape only, and refuses a database that holds
-- pdb_edges as a table: there is no migration from that layout.
-- ============================================================================
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_class c
               JOIN pg_namespace n ON n.oid = c.relnamespace
               WHERE c.relname = 'pdb_edges' AND c.relkind = 'r'
                 AND n.nspname = current_schema()) THEN
        RAISE EXCEPTION 'pdb_edges is a table here: this release builds it as a view over pdb_edges_topology and pdb_edge_payload, and has no migration from the table layout';
    END IF;
END $$;

-- ==============================================================================
-- pdb_graph_am: the graph store's table access method.  The nodes, the
-- edge topology and the edge payload live in the CSR store; this access
-- method is how SQL reads and writes them, so it is created before the
-- tables that use it.
-- ==============================================================================
CREATE OR REPLACE FUNCTION pdb_graph_am_handler(internal)
RETURNS table_am_handler
AS 'MODULE_PATHNAME', 'pdb_graph_am_handler'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_graph_am_handler(internal) IS
'Handler for pdb_graph_am, the table access method of the graph tables:
pdb_edges_topology, pdb_nodes and pdb_edge_payload are stored in the graph
store, read under the scan snapshot with the delta applied, and written
through the delta.';

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_am WHERE amname = 'pdb_graph_am') THEN
        CREATE ACCESS METHOD pdb_graph_am
            TYPE TABLE HANDLER pdb_graph_am_handler;
    END IF;
END $$;

-- A topology still on the heap migrates first: the schema below assumes
-- the store is the table (no primary key, no foreign keys into it, no
-- delta triggers on it).
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_class c
               JOIN pg_namespace n ON n.oid = c.relnamespace
               JOIN pg_am am ON am.oid = c.relam
               WHERE c.relname = 'pdb_edges_topology' AND c.relkind = 'r'
                 AND n.nspname = current_schema() AND am.amname = 'heap') THEN
        RAISE EXCEPTION 'pdb_edges_topology is still a heap table: run scripts/migrate-topology-tam.sh before this extension SQL';
    END IF;
END $$;

-- A pdb_nodes still on the heap migrates first, as a heap topology does:
-- the table below is on the store's access method.
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_class c
               JOIN pg_namespace n ON n.oid = c.relnamespace
               JOIN pg_am am ON am.oid = c.relam
               WHERE c.relname = 'pdb_nodes' AND c.relkind = 'r'
                 AND n.nspname = current_schema() AND am.amname = 'heap') THEN
        RAISE EXCEPTION 'pdb_nodes is still a heap table: run scripts/migrate-nodes-tam.sh before this extension SQL';
    END IF;
END $$;

-- The nodes are the store's: one row per node, read under the scan's
-- snapshot with the delta applied, written through the delta and the
-- journal.  node_id is unique by the store's identity, which the access
-- method checks at insert; a duplicate names pdb_nodes_pkey, the
-- pdb_graph_idx index on node_id.  A B-tree cannot be built over this access
-- method, so there is no primary key and no foreign key can reference the
-- table: the tables that name a node follow it through the reference rule's
-- triggers (002_core_crud.sql).  The embedding lives in pdb_node_embeddings;
-- vector_embedding reads NULL, and a write to it is refused below.
CREATE TABLE IF NOT EXISTS pdb_nodes (
    node_id          BIGINT NOT NULL,
    node_type        TEXT NOT NULL,
    properties       JSONB DEFAULT '{}',
    vector_embedding REAL[],
    graph_id         INTEGER NOT NULL DEFAULT 1,
    created_at       TIMESTAMP DEFAULT NOW(),
    updated_at       TIMESTAMP DEFAULT NOW(),
    node_labels      TEXT[] NOT NULL DEFAULT '{}'::text[],
    in_default       BOOLEAN NOT NULL DEFAULT true
) USING pdb_graph_am;

-- The topology is the store: one row per edge, read under the scan's
-- snapshot with the delta applied, written through the delta and the
-- journal.  edge_id is unique by the store's identity (the edge-id
-- section, served by pdb_graph_idx on edge_id); a B-tree cannot be built
-- over this access method, so there is no primary key and nothing can
-- reference the table -- the scope's rows follow an edge through the
-- delete trigger below, and the payload goes with it inside the store.
CREATE TABLE IF NOT EXISTS pdb_edges_topology (
    edge_id      BIGINT NOT NULL,
    from_node    BIGINT NOT NULL,
    to_node      BIGINT NOT NULL,
    edge_type_id SMALLINT NOT NULL,
    graph_id     INTEGER NOT NULL DEFAULT 1,
    in_default   BOOLEAN NOT NULL DEFAULT true
) USING pdb_graph_am;

CREATE TABLE IF NOT EXISTS pdb_edge_payload (
    edge_id    BIGINT NOT NULL,
    properties JSONB NOT NULL DEFAULT '{}'::jsonb,
    weight     REAL
) USING pdb_graph_am;
-- The payload lives in the graph store too -- the base's payload section
-- and the delta's property versions -- served through the same access
-- method as the topology, addressed by edge id.  Its index
-- (pdb_edge_payload_pkey, pdb_graph_idx on edge_id) comes from the index
-- manifest; uniqueness by id is the access method's own rule (a second row
-- for an id is refused, as a primary key would refuse it).
-- A writer may insert the payload row BEFORE the topology row: the topology
-- table's AFTER INSERT triggers (schema validation, creator stamping,
-- embedding) then read the edge's properties through one probe.  Every
-- writer in the engine keeps that order; a writer that inserts topology
-- first is still correct, its triggers just see '{}'.  A payload row whose
-- edge is deleted goes with it (the access method tombstones it at the
-- edge's delete).  One written before its edge must name an edge this
-- transaction creates: the store refuses it at commit otherwise, and an
-- edge another transaction committed meanwhile under that id does not
-- count.

-- The store's own figures for the count store and the id sequences, read
-- from the sections that hold them: a full scan of a store-backed table
-- would assemble every row to compute them.  The tallies are the base's,
-- taken only when pdb_store_fresh_for_tallies() says the store stands for
-- the tables; the maxima add the delta's and this transaction's ids to the
-- base's.
CREATE OR REPLACE FUNCTION pdb_store_fresh_for_tallies()
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_store_fresh_for_tallies'
LANGUAGE C STABLE PARALLEL RESTRICTED;

CREATE OR REPLACE FUNCTION pdb_store_label_counts()
RETURNS TABLE(label TEXT, count BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_store_label_counts'
LANGUAGE C STABLE PARALLEL RESTRICTED;

CREATE OR REPLACE FUNCTION pdb_store_edge_type_counts()
RETURNS TABLE(edge_type TEXT, count BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_store_edge_type_counts'
LANGUAGE C STABLE PARALLEL RESTRICTED;

CREATE OR REPLACE FUNCTION pdb_store_triple_counts()
RETURNS TABLE(src_label TEXT, rel_type TEXT, dst_label TEXT, count BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_store_triple_counts'
LANGUAGE C STABLE PARALLEL RESTRICTED;

CREATE OR REPLACE FUNCTION pdb_store_max_node_id()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_store_max_node_id'
LANGUAGE C STABLE PARALLEL RESTRICTED;

CREATE OR REPLACE FUNCTION pdb_store_max_edge_id()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_store_max_edge_id'
LANGUAGE C STABLE PARALLEL RESTRICTED;

-- Whether a table is served by the graph store's access method: its
-- largest id is then the store's to answer, and a full scan of the table
-- for MAX() is the read the store exists to avoid.
CREATE OR REPLACE FUNCTION _pdb_rel_is_store_backed(rel regclass)
RETURNS BOOLEAN
LANGUAGE sql STABLE PARALLEL SAFE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT EXISTS (SELECT 1 FROM pg_class c JOIN pg_am a ON a.oid = c.relam
                    WHERE c.oid = rel AND a.amname = 'pdb_graph_am')
$$;

-- Sequences that hand out node and edge ids; concurrent sessions never draw
-- the same id.  The node id sequence hands each session a block of 64: a
-- bulk create's draws return from the session's block, without the
-- sequence's row.  Ids are not ordered across sessions, and a session's
-- unused block is a gap; every draw passes over an id a node holds
-- (pdb_next_node_id).
CREATE SEQUENCE IF NOT EXISTS pdb_node_id_seq CACHE 64;
ALTER SEQUENCE pdb_node_id_seq CACHE 64;
SELECT setval('pdb_node_id_seq',
              CASE WHEN _pdb_rel_is_store_backed('pdb_nodes')
                   THEN pdb_store_max_node_id()
                   ELSE COALESCE((SELECT MAX(node_id) FROM pdb_nodes), 0) END + 1,
              false);

CREATE SEQUENCE IF NOT EXISTS pdb_edge_id_seq;
SELECT setval('pdb_edge_id_seq',
              CASE WHEN _pdb_rel_is_store_backed('pdb_edges_topology')
                   THEN pdb_store_max_edge_id()
                   ELSE COALESCE((SELECT MAX(edge_id) FROM pdb_edges_topology), 0) END + 1,
              false);

-- Indexes for performance
-- ============================================================================
-- Core-table indexes
-- ============================================================================
--
-- GENERATED FROM sql/indexes.toml -- do not add a CREATE INDEX here.
--
-- The manifest is the only place that decides these tables' index sets.
-- Add or remove an index there, with its reason, then run
-- tools/build_index_sql.sh.
-- scripts/check-index-manifest.sh fails if this block and the manifest drift.
--
-- @@PDB_GENERATED_INDEXES@@

-- ============================================================================
-- Multi-Graph Membership
--
-- A node's identity is global (pdb_nodes.node_id is unique across every
-- graph), but a node can participate in multiple graphs.
-- pdb_nodes.graph_id remains advisory -- the "primary/home" graph for the
-- node -- while membership is answered by two facts:
--
--   * pdb_nodes.in_default / pdb_edges.in_default: the row is a member of
--     the default graph (graph_id 1).  A positive fact on the row itself,
--     under the row's own MVCC; it dies with the row.
--   * pdb_node_graphs / pdb_edge_scope: one row per NAMED-graph
--     membership.  The junctions never hold a graph-1 row (the CHECK
--     below refuses one), so "member of no graph" is
--     NOT in_default AND NOT EXISTS (junction row) -- never absence alone,
--     which cannot tell "member of the default graph" from "member of
--     no graph".
--
-- Edges follow the same split: pdb_edges.graph_id is advisory provenance
-- (the creating graph); an edge is a member of a graph iff both endpoints
-- are (the co-membership rule), materialized as the bit for the default
-- graph and as pdb_edge_scope rows for named graphs.
--
-- The column default is TRUE: a row written with the triggers disabled
-- (bulk COPY into a fresh database) lands in the default graph, so a
-- loader has nothing to backfill for it; the insert hooks below set
-- the bit from the advisory graph_id (nodes) and from the endpoints'
-- bits (edges) whenever the triggers run.  The column is in pdb_nodes'
-- CREATE TABLE above: a table on the access method takes no ADD COLUMN.
-- ============================================================================

-- ============================================================================
-- pdb_nodes_staging: the bulk loaders' node staging
--
-- A heap with pdb_nodes' nine columns, and no index and no grant; one
-- statement trigger refuses writes under a tenant (below).  A bulk load
-- COPYs its nodes here and then runs a build: the build reads the
-- staging as a second node source, a staged row replacing the node the store
-- holds for its id, and empties it in the transaction that publishes the new
-- base.  Once pdb_nodes is on the graph access method, a COPY into it would
-- stage one delta version per node; here the load is one build's input.
-- Nothing else reads it, so a staged node reaches queries only through the
-- build that takes it in.  Logged, so a crash between a load and its build
-- keeps the load.
-- ============================================================================
CREATE TABLE IF NOT EXISTS pdb_nodes_staging (
    node_id BIGINT NOT NULL,
    node_type TEXT NOT NULL,
    properties JSONB DEFAULT '{}',
    vector_embedding REAL[],
    graph_id INTEGER NOT NULL DEFAULT 1,
    created_at TIMESTAMP DEFAULT NOW(),
    updated_at TIMESTAMP DEFAULT NOW(),
    node_labels TEXT[] NOT NULL DEFAULT '{}'::text[],
    in_default BOOLEAN NOT NULL DEFAULT true
);

CREATE TABLE IF NOT EXISTS pdb_node_graphs (
    node_id   BIGINT  NOT NULL,     -- names a node: the reference rule (002)
    graph_id  INTEGER NOT NULL REFERENCES pdb_graphs(graph_id) ON DELETE CASCADE,
    added_at  TIMESTAMP DEFAULT NOW(),
    PRIMARY KEY (node_id, graph_id)
);

-- Scope index: generated from sql/indexes.toml, the one list of core-table
-- indexes.
-- @@PDB_GENERATED_INDEXES:pdb_node_graphs@@

-- Who sees a membership: whoever sees its node, as for the node's
-- embedding (pdb_node_embeddings below).  Every membership of a node shares
-- the node's visibility, so a caller that sees the node sees all of them,
-- and a collection that asks "is any membership left" is never answered by
-- one hidden from it.  Owners and superusers bypass the policy unless it is
-- forced; pdb_enable_rls and pdb_enable_user_isolation force it with the
-- graph tables and add their write rules.
ALTER TABLE pdb_node_graphs ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS pdb_node_graphs_follow_node ON pdb_node_graphs;
CREATE POLICY pdb_node_graphs_follow_node ON pdb_node_graphs
    USING (EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = pdb_node_graphs.node_id))
    WITH CHECK (EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = pdb_node_graphs.node_id));

-- Named-graph rows only: the default graph is the row's in_default bit.
-- Added NOT VALID so an upgrade does no data work; pdb_membership_migrate(),
-- an explicit operator step, validates it once the default graph's rows
-- are gone, and the DO block after the edge
-- junction validates it immediately when there is nothing to migrate.
-- Its validated state is the "this database is migrated" marker.
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint
                   WHERE conname = 'pdb_node_graphs_named_only'
                     AND conrelid = 'pdb_node_graphs'::regclass) THEN
        ALTER TABLE pdb_node_graphs
            ADD CONSTRAINT pdb_node_graphs_named_only CHECK (graph_id <> 1) NOT VALID;
    END IF;
END $$;

-- NO install-time backfill here, deliberately.  Membership repair is
-- pdb_scope_backfill() -- an explicit operator action, never a side effect
-- of install or upgrade.  A backfill is idempotent but not free: one that
-- inserts nothing is still a full pass over the graph on every bundle
-- re-run, and a guard cannot help (proving "nothing to do" is itself a
-- full pass).

-- ============================================================================
-- Edge Scope (a derived index of named-graph edge membership)
--
-- An edge is visible in graph X iff both endpoints belong to X.
-- pdb_edge_scope materializes that set for the named graphs so scope
-- filters stay index-only: a traversal joins pdb_edges against
-- pdb_edge_scope with graph_id = the current graph.
--
-- The insert trigger below writes a new edge's rows, and the functions
-- that add a node to a graph or remove it recompute the intersection of
-- the endpoints' graph memberships.
-- Storage cost: one row per edge per graph it appears in (vs. duplicating
-- the edge itself per graph, which is what scoped edges would require).
-- ============================================================================

CREATE TABLE IF NOT EXISTS pdb_edge_scope (
    edge_id   BIGINT  NOT NULL,
    graph_id  INTEGER NOT NULL REFERENCES pdb_graphs(graph_id) ON DELETE CASCADE,
    PRIMARY KEY (edge_id, graph_id)
);
-- edge_id cannot reference the topology (it has no key to reference):
-- the topology's delete trigger removes an edge's scope rows with it.

-- Scope index: generated from sql/indexes.toml, the one list of core-table
-- indexes.
-- @@PDB_GENERATED_INDEXES:pdb_edge_scope@@

-- Who sees an edge's scope rows: whoever sees the edge, as for a node's
-- memberships above.
ALTER TABLE pdb_edge_scope ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS pdb_edge_scope_follow_edge ON pdb_edge_scope;
CREATE POLICY pdb_edge_scope_follow_edge ON pdb_edge_scope
    USING (EXISTS (SELECT 1 FROM pdb_edges_topology e WHERE e.edge_id = pdb_edge_scope.edge_id))
    WITH CHECK (EXISTS (SELECT 1 FROM pdb_edges_topology e WHERE e.edge_id = pdb_edge_scope.edge_id));

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint
                   WHERE conname = 'pdb_edge_scope_named_only'
                     AND conrelid = 'pdb_edge_scope'::regclass) THEN
        ALTER TABLE pdb_edge_scope
            ADD CONSTRAINT pdb_edge_scope_named_only CHECK (graph_id <> 1) NOT VALID;
    END IF;
END $$;

-- A database with no default-graph junction rows (a fresh install, or one
-- already migrated) validates both constraints here: an index probe for
-- one graph-1 row, then VALIDATE over named-graph rows only.  A database
-- that still holds graph-1 rows is left NOT VALID for
-- pdb_membership_migrate() -- the explicit operator step -- and the
-- probe is the only work this block does there.
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_constraint
               WHERE conname = 'pdb_node_graphs_named_only' AND NOT convalidated)
       AND NOT EXISTS (SELECT 1 FROM pdb_node_graphs WHERE graph_id = 1)
       AND NOT EXISTS (SELECT 1 FROM pdb_edge_scope WHERE graph_id = 1) THEN
        ALTER TABLE pdb_node_graphs VALIDATE CONSTRAINT pdb_node_graphs_named_only;
        ALTER TABLE pdb_edge_scope  VALIDATE CONSTRAINT pdb_edge_scope_named_only;
    END IF;
END $$;

-- ----------------------------------------------------------------------------
-- Referential integrity: edges reference live node rows, so no writer can
-- leave an edge naming a node that is gone.
-- A foreign key references a b-tree, and pdb_nodes on the access method has
-- none, so two rules stand in for the endpoint foreign keys.  Their insert
-- half is the constraint trigger pdb_edges_endpoints (002_core_crud.sql),
-- AFTER ROW and DEFERRABLE INITIALLY IMMEDIATE, as a foreign key would be:
-- bulk loaders may SET CONSTRAINTS DEFERRED within their transaction.
-- Their delete half is the node table's own: a node an edge names refuses
-- deletion, as ON DELETE RESTRICT would.  RESTRICT, not CASCADE: engine
-- delete paths remove incident edges before node rows; on raw SQL a node
-- delete with live edges must fail loudly instead of silently destroying
-- edges — global removal is pdb_purge_node(), on purpose.  The BEFORE
-- trigger exists for the error message only (it names the sanctioned
-- paths); the rules are the guarantee.
-- ----------------------------------------------------------------------------

-- One probe per end: an OR across the two columns plans as a scan of the
-- whole topology (the access method has no bitmap scan to combine the two
-- indexes), and the trigger runs once per deleted node.  enable_seqscan=off:
-- over a small or freshly built topology the planner priced each probe
-- above a scan, and chose two scans per deleted node.
CREATE OR REPLACE FUNCTION _pdb_nodes_delete_guard()
RETURNS trigger
SET search_path = plexaridb, pg_catalog, pg_temp
SET enable_seqscan = off
AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM pdb_edges_topology e WHERE e.from_node = OLD.node_id)
       OR EXISTS (SELECT 1 FROM pdb_edges_topology e WHERE e.to_node = OLD.node_id) THEN
        RAISE EXCEPTION 'node % still has relationships', OLD.node_id
              USING HINT = 'Use DETACH DELETE (removes this graph''s membership and '
                           'garbage-collects on last membership) or pdb_purge_node() '
                           'for deliberate global removal.';
    END IF;
    RETURN OLD;
END $$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS pdb_nodes_delete_guard ON pdb_nodes;
CREATE TRIGGER pdb_nodes_delete_guard
    BEFORE DELETE ON pdb_nodes
    FOR EACH ROW
    EXECUTE FUNCTION _pdb_nodes_delete_guard();

-- NO install-time backfill here either, by the same rule as pdb_node_graphs
-- above: pdb_scope_backfill() is the only repair path, an operator action.
-- scripts/check-install-no-data-work.sh fails on any top-level
-- INSERT..SELECT, UPDATE or DELETE in the install path.

-- ----------------------------------------------------------------------------
-- Trigger: default-graph bit on any INSERT into pdb_nodes.
--
-- The bit is the advisory graph_id's verdict at insert time: a node
-- created in the default graph is a member of it, a node created in a
-- named graph is not.  BEFORE ROW so the row is written once with the
-- right value; the WHEN clause keeps the function call off the common
-- path (graph_id 1 with the column default true, or a caller that
-- already wrote the matching value).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION _pdb_nodes_default_membership()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    NEW.in_default := (NEW.graph_id = 1);
    RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS pdb_nodes_default_membership ON pdb_nodes;
CREATE TRIGGER pdb_nodes_default_membership
    BEFORE INSERT ON pdb_nodes
    FOR EACH ROW
    WHEN (NEW.in_default IS DISTINCT FROM (NEW.graph_id = 1))
    EXECUTE FUNCTION _pdb_nodes_default_membership();

-- ----------------------------------------------------------------------------
-- Trigger: a node written under plexaridb.tenant_id is the tenant's.
--
-- Under a tenant T: an INSERT without tenant_id is stamped T, T is kept, any
-- other value is refused; only a node carrying T may be updated (its new
-- properties checked the same way) or deleted.  No tenant set: the row
-- passes unchanged, the function's first test (tenant_guard.c).
-- BEFORE ROW and named to sort before every other BEFORE trigger on the
-- table, so they see the stamped row; row security's WITH CHECK runs after
-- them.  No WHEN clause: the trigger must see every row, and its unset
-- test is cheaper than a WHEN expression.  The store's access method
-- refuses a node or payload row that reaches it under T without T's tag
-- (a disabled trigger, replica mode, table_multi_insert).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_node_tenant_guard()
RETURNS TRIGGER
AS 'MODULE_PATHNAME', 'pdb_node_tenant_guard'
LANGUAGE C;

DROP TRIGGER IF EXISTS aa_pdb_node_tenant_guard ON pdb_nodes;
CREATE TRIGGER aa_pdb_node_tenant_guard
    BEFORE INSERT OR UPDATE OR DELETE ON pdb_nodes
    FOR EACH ROW
    EXECUTE FUNCTION pdb_node_tenant_guard();

-- User isolation's node trigger (tenant_guard.c): the same rules for
-- creator_id under plexaridb.current_user_id -- stamped, kept, or refused;
-- only the user's own node may be updated or deleted, so a node without
-- creator_id is read-only to users.  pdb_enable_user_isolation attaches it
-- as aa_pdb_node_user_guard, which sorts after the tenant's trigger and
-- before every other BEFORE trigger on the table.
CREATE OR REPLACE FUNCTION pdb_node_creator_guard()
RETURNS TRIGGER
AS 'MODULE_PATHNAME', 'pdb_node_creator_guard'
LANGUAGE C;

-- And for relationships, whose creator_id is in their properties
-- (tenant_guard.c): pdb_payload_creator_guard holds pdb_edge_payload to the
-- same rules (and its properties are inserted only for the user's new
-- relationships, and replaced, not deleted); pdb_edge_creator_guard lets
-- only a relationship's creator update or delete it.  Attached by
-- pdb_enable_user_isolation as aa_pdb_payload_user_guard and
-- aa_pdb_edge_user_guard, first among their tables' BEFORE triggers.
CREATE OR REPLACE FUNCTION pdb_payload_creator_guard()
RETURNS TRIGGER
AS 'MODULE_PATHNAME', 'pdb_payload_creator_guard'
LANGUAGE C;

CREATE OR REPLACE FUNCTION pdb_edge_creator_guard()
RETURNS TRIGGER
AS 'MODULE_PATHNAME', 'pdb_edge_creator_guard'
LANGUAGE C;

-- The owner's tools that write graph rows outside those triggers refuse to
-- run under a tenant or a user (plexaridb.current_user_id): SQL tools call
-- pdb_tenant_refuse_tool first, and the staging table refuses a statement
-- (below).
CREATE OR REPLACE FUNCTION pdb_tenant_refuse_tool(tool TEXT)
RETURNS VOID
AS 'MODULE_PATHNAME', 'pdb_tenant_refuse_tool'
LANGUAGE C;

CREATE OR REPLACE FUNCTION pdb_tenant_refuse_statement()
RETURNS TRIGGER
AS 'MODULE_PATHNAME', 'pdb_tenant_refuse_statement'
LANGUAGE C;

DROP TRIGGER IF EXISTS pdb_nodes_staging_tenant_refuse ON pdb_nodes_staging;
CREATE TRIGGER pdb_nodes_staging_tenant_refuse
    BEFORE INSERT OR UPDATE OR DELETE ON pdb_nodes_staging
    FOR EACH STATEMENT
    EXECUTE FUNCTION pdb_tenant_refuse_statement('the bulk loaders'' node staging');

-- ----------------------------------------------------------------------------
-- Trigger: auto-populate pdb_node_graphs on any INSERT into pdb_nodes.
--
-- Symmetric to the edge-scope trigger below. Catches raw INSERTs that bypass
-- pdb_create_node (tests, bulk loaders, ad-hoc SQL). Without this,
-- nodes inserted directly into a named graph are missing from the
-- membership junction, which makes their edges invisible to all scoped
-- algorithms.  Default-graph membership is the row's bit (above), so
-- graph 1 never gets a junction row.
-- ----------------------------------------------------------------------------
-- STATEMENT-level trigger with REFERENCING NEW TABLE.  Fires once per
-- INSERT statement and processes all new rows in a single bulk INSERT
-- against pdb_node_graphs.  A FOR-EACH-ROW form dominates bulk-write
-- cost because it fires once per row instead of once per statement.
--
-- The INNER JOIN to pdb_graphs drops a row whose graph_id is not a
-- registered graph: it gets no junction row, and no error.
-- A trigger function that reads a statement's rows with its owner's rights
-- is never the function a trigger names.  The trigger names a C function,
-- which checks the trigger and only then hands it the call (the shared
-- front checks that the trigger is on the table the rows function
-- maintains and names the transition tables it reads);
-- the rows function asks here, first thing, whether that is how it was
-- reached.  Attached to another table, it would take that table's rows for
-- the extension's.  PUBLIC may run the question itself: it changes nothing
-- for a caller that was not handed a call, and a rows function owned by a
-- role other than the extension's owner must be able to ask it.
CREATE OR REPLACE FUNCTION _pdb_trigger_forwarded(p_function TEXT)
RETURNS VOID
AS 'MODULE_PATHNAME', '_pdb_trigger_forwarded' LANGUAGE C STRICT;

CREATE OR REPLACE FUNCTION _pdb_node_graphs_maintain_rows()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
SET jit = off
AS $$
BEGIN
    PERFORM _pdb_trigger_forwarded('_pdb_node_graphs_maintain_rows');
    INSERT INTO pdb_node_graphs (node_id, graph_id)
    SELECT n.node_id, n.graph_id
    FROM new_nodes n
    WHERE n.graph_id <> 1
      AND EXISTS (SELECT 1 FROM pdb_graphs g WHERE g.graph_id = n.graph_id)
    ON CONFLICT (node_id, graph_id) DO NOTHING;
    RETURN NULL;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_node_graphs_maintain_rows() FROM PUBLIC;

-- The trigger's function: it checks where the trigger is attached and what
-- transition tables it names, then hands the call to _pdb_node_graphs_maintain_rows.
CREATE OR REPLACE FUNCTION _pdb_node_graphs_maintain() RETURNS trigger
AS 'MODULE_PATHNAME', 'pdb_definer_trigger' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION _pdb_node_graphs_maintain() FROM PUBLIC;

DROP TRIGGER IF EXISTS pdb_node_graphs_maintain ON pdb_nodes;
CREATE TRIGGER pdb_node_graphs_maintain
    AFTER INSERT ON pdb_nodes
    REFERENCING NEW TABLE AS new_nodes
    FOR EACH STATEMENT
    EXECUTE FUNCTION _pdb_node_graphs_maintain();

-- ----------------------------------------------------------------------------
-- Trigger: auto-populate pdb_edge_scope on any INSERT into pdb_edges.
--
-- Keeps the derived index honest regardless of how the edge got inserted:
--   pdb_create_edge, pdb_mapped_graph_sync_edges, bulk INSERT, etc.
-- The scope for a new edge is the intersection of its endpoints' graph
-- memberships at insert time. Later changes to membership are handled by
-- pdb_add_node_to_graph / pdb_remove_node_from_graph.
-- ----------------------------------------------------------------------------
-- STATEMENT-level: fires once per INSERT statement and processes all new
-- rows in a single set-based query: a new edge's scope is the
-- intersection of its endpoints' graph memberships at insert time.
CREATE OR REPLACE FUNCTION _pdb_edge_scope_rows()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
SET jit = off
-- The transition table carries no statistics, so the planner priced each
-- endpoint probe at 1/200 of the node table and, at a million nodes, chose
-- a materialized scan of the whole table joined by filter to the new rows
-- -- every inserted edge walked every node.  Pinned away from sequential
-- scans, the joins below take two index probes per edge: every relation
-- they join has an index path, and the setting is a cost, not a
-- prohibition, so a relation without one would still be scanned.
SET enable_seqscan = off
AS $$
DECLARE
    v_registered BIGINT;
BEGIN
    PERFORM _pdb_trigger_forwarded('_pdb_edge_scope_rows');
    -- UNCONDITIONAL: plexaridb.bulk_edge_insert does not skip this
    -- trigger, and this function must never return early on it.
    --
    -- That flag is USERSET: honoring it here would let any session insert
    -- edges that carry no scope row at all -- a whole bulk load of them --
    -- which is the state a scope sweep reads as scopeless residue.  Writing
    -- the row here closes that route at the source, rather than teaching
    -- every reader of pdb_edge_scope to distrust its absence.  The cost is
    -- a constant per edge, linear in the edges inserted.
    --
    -- The flag still has a use: it gates the CSR (compressed sparse row)
    -- delta trigger functions in 002_core_crud.sql, in cache mode, which
    -- serve only a heap topology on its way through the migration (on the
    -- store the access method stages the delta itself).
    --
    -- The mapped sync also populates pdb_edge_scope itself
    -- (012_mapped_graph.sql), and this trigger runs alongside it: ON
    -- CONFLICT DO NOTHING absorbs the overlap, so registration and refresh
    -- produce exactly one scope row per synced edge.
    --
    -- Default graph: the bit is the same co-membership rule.
    -- AFTER STATEMENT rather than BEFORE ROW because a data-modifying
    -- CTE can create an endpoint and the edge in one statement, and a
    -- row-level hook would not see the endpoint yet.  Rows whose bit
    -- already agrees with their endpoints (the default graph's common
    -- path, and every writer that supplies the value) cost two index
    -- probes and no write.
    --
    -- The named graphs' rows go first: a relationship the flip below takes
    -- out of the default graph is then held by them when the departure
    -- trigger judges it, as a restricted session's departure must be
    -- (pdb_default_graph_departed).
    INSERT INTO pdb_edge_scope (edge_id, graph_id)
    SELECT e.edge_id, ng_from.graph_id
    FROM new_edges e
    JOIN pdb_node_graphs ng_from ON ng_from.node_id = e.from_node
    JOIN pdb_node_graphs ng_to
        ON ng_to.node_id = e.to_node
       AND ng_to.graph_id = ng_from.graph_id
    WHERE ng_from.graph_id <> 1
    ON CONFLICT (edge_id, graph_id) DO NOTHING;

    -- Probe first, write second: a statement-level UPDATE fires this
    -- table's AFTER UPDATE triggers even when it touches no row, and a
    -- row-at-a-time writer (the pdb_edges view's INSTEAD OF INSERT) would
    -- pay that cascade on every edge.
    --
    -- A relationship whose bit the flip turns off is registered as a
    -- departure in the same statement, before the departure trigger fires:
    -- the trigger's frame (_pdb_edge_scope_maintain) then settles it as the
    -- writing session, never as this function's owner.
    IF EXISTS (SELECT 1
                 FROM new_edges ne
                 JOIN pdb_nodes nf ON nf.node_id = ne.from_node
                 JOIN pdb_nodes nt ON nt.node_id = ne.to_node
                WHERE ne.in_default IS DISTINCT FROM (nf.in_default AND nt.in_default)) THEN
        WITH flipped AS MATERIALIZED (
            UPDATE pdb_edges_topology e
               SET in_default = NOT e.in_default
             WHERE e.edge_id IN (
                   SELECT ne.edge_id
                     FROM new_edges ne
                     JOIN pdb_nodes nf ON nf.node_id = ne.from_node
                     JOIN pdb_nodes nt ON nt.node_id = ne.to_node
                    WHERE ne.in_default IS DISTINCT FROM (nf.in_default AND nt.in_default))
            RETURNING e.edge_id, e.in_default
        )
        SELECT _pdb_scope_flip_register(array_agg(edge_id) FILTER (WHERE NOT in_default))
          INTO v_registered
          FROM flipped;
    END IF;
    RETURN NULL;
END $$;

REVOKE EXECUTE ON FUNCTION _pdb_edge_scope_rows() FROM PUBLIC;

-- Registers the departure of relationships the flip above turns out of
-- the default graph, for the trigger's frame to settle (plexaridb.c).
-- Returns how many it registered; outside the frame it does nothing.
CREATE OR REPLACE FUNCTION _pdb_scope_flip_register(p_edge_ids BIGINT[]) RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_scope_flip_register' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION _pdb_scope_flip_register(BIGINT[]) FROM PUBLIC;

-- Called by the trigger's frame, as the owner (plexaridb.c).  A statement
-- that inserted one row -- a created relationship -- is asked the two
-- conditions above in one read, and reaches _pdb_edge_scope_rows only
-- where one holds; every other statement goes to it as it is.  The
-- function here writes nothing.
CREATE OR REPLACE FUNCTION _pdb_edge_scope_due() RETURNS trigger
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_edge_scope_maintain' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION _pdb_edge_scope_due() FROM PUBLIC;

-- The trigger's function, run as the writing session: it calls
-- _pdb_edge_scope_due, then settles the departures the flip registered,
-- so a session that row security or a scope confines is refused a
-- relationship left in no graph (plexaridb.c).
CREATE OR REPLACE FUNCTION _pdb_edge_scope_maintain() RETURNS trigger
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_edge_scope_settle' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION _pdb_edge_scope_maintain() FROM PUBLIC;

DROP TRIGGER IF EXISTS pdb_edge_scope_maintain ON pdb_edges_topology;
CREATE TRIGGER pdb_edge_scope_maintain
    AFTER INSERT ON pdb_edges_topology
    REFERENCING NEW TABLE AS new_edges
    FOR EACH STATEMENT
    EXECUTE FUNCTION _pdb_edge_scope_maintain();

-- The cascade a foreign key would do, had the topology a key to
-- reference: a deleted edge takes its scope and external-id rows with it,
-- once per statement.
CREATE OR REPLACE FUNCTION _pdb_edge_cascade_delete_rows()
RETURNS TRIGGER
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM _pdb_trigger_forwarded('_pdb_edge_cascade_delete_rows');
    -- The payload goes with the edge inside the store; the scope and
    -- external-id rows are heap rows of their own.
    DELETE FROM pdb_edge_scope s USING old_edges o WHERE s.edge_id = o.edge_id;
    -- Runtime-module tables that name an edge, present only once their
    -- module is loaded.
    IF to_regclass('pdb_external_edge_ids') IS NOT NULL THEN
        DELETE FROM pdb_external_edge_ids x USING old_edges o WHERE x.edge_id = o.edge_id;
    END IF;
    RETURN NULL;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_edge_cascade_delete_rows() FROM PUBLIC;

-- The trigger's function: it checks where the trigger is attached and what
-- transition tables it names, then hands the call to _pdb_edge_cascade_delete_rows.
CREATE OR REPLACE FUNCTION _pdb_edge_cascade_delete() RETURNS trigger
AS 'MODULE_PATHNAME', 'pdb_definer_trigger' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION _pdb_edge_cascade_delete() FROM PUBLIC;
DROP TRIGGER IF EXISTS pdb_edge_cascade_delete ON pdb_edges_topology;
CREATE TRIGGER pdb_edge_cascade_delete
    AFTER DELETE ON pdb_edges_topology
    REFERENCING OLD TABLE AS old_edges
    FOR EACH STATEMENT
    EXECUTE FUNCTION _pdb_edge_cascade_delete();

-- ----------------------------------------------------------------------------
-- UDF catalog: stores user-defined Cypher functions registered via
-- pdb_cypher_register_function().  The C-side dispatch in cypher_udf.c
-- queries this table on every unknown-function call, so it must exist
-- from CREATE EXTENSION onward — not just after the runtime modules
-- have been loaded.  (Bare CREATE EXTENSION in fresh DBs, e.g. the TCK
-- runner, would otherwise hit "relation pdb_cypher_udfs does not
-- exist" on every CALL.)  An empty table behaves correctly: the
-- lookup returns 0 rows → "not found" → caller raises the proper
-- "unknown function" error.
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS pdb_cypher_udfs (
    func_name   TEXT PRIMARY KEY,
    body        TEXT NOT NULL,
    param_count INTEGER DEFAULT 0,
    description TEXT DEFAULT '',
    created_at  TIMESTAMP DEFAULT NOW()
);

-- ----------------------------------------------------------------------------
-- User-defined Cypher procedures catalog
--
-- CREATE PROCEDURE name(args) :: (yields) [AS { body }] declares a procedure
-- callable via CALL.  Body is optional; when absent the procedure returns
-- the rows stored in body_rows (a procedure declared without a body).
--
-- arg_types and yield_types use Cypher type names: 'STRING', 'INTEGER',
-- 'FLOAT', 'NUMBER', 'BOOLEAN', 'ANY', 'NODE', 'RELATIONSHIP', 'LIST',
-- 'MAP', or 'NULL'.  Suffix '?' on a type in the syntax means nullable —
-- normalized to the base type plus arg_nullable=true.
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS pdb_user_procedures (
    proc_name      TEXT PRIMARY KEY,
    arg_names      TEXT[] NOT NULL DEFAULT '{}'::text[],
    arg_types      TEXT[] NOT NULL DEFAULT '{}'::text[],
    arg_nullable   BOOLEAN[] NOT NULL DEFAULT '{}'::boolean[],
    yield_names    TEXT[] NOT NULL DEFAULT '{}'::text[],
    yield_types    TEXT[] NOT NULL DEFAULT '{}'::text[],
    yield_nullable BOOLEAN[] NOT NULL DEFAULT '{}'::boolean[],
    body_rows      JSONB NOT NULL DEFAULT '[]'::jsonb,
    description    TEXT DEFAULT '',
    created_at     TIMESTAMP DEFAULT NOW()
);

-- ============================================================================
-- Count store: per-label node counts maintained by trigger.
--
-- Why this exists: db.schema.visualization() and the Cypher planner both
-- need "how many nodes have label X" answers, but the natural query
-- (SELECT label, count(*) FROM pdb_nodes GROUP BY unnest(node_labels)) is
-- O(rows), a full scan of the node table.  This table keeps those counts
-- incrementally so the read is O(distinct_labels).
--
-- Maintenance: STATEMENT-level triggers on pdb_nodes aggregate each
-- statement's per-label deltas from its transition tables and stage them;
-- the transaction writes the net deltas once, when it commits (see the
-- staging functions below).
--
-- Bypass: when plexaridb.skip_count_store = on the trigger short-circuits.
-- Used by bulk loaders that will run pdb_count_store_rebuild() afterwards.
-- ============================================================================
-- Insert-only on the write path: a committing transaction appends its net
-- delta per label to pdb_label_count_deltas, never updating a shared row,
-- so writers of the same label at REPEATABLE READ or SERIALIZABLE both
-- commit.  pdb_label_counts reads base plus deltas;
-- pdb_count_store_compact() folds the deltas into the base at READ
-- COMMITTED (the store build, the janitor, or a call).
CREATE TABLE IF NOT EXISTS pdb_label_count_base (
    label  TEXT PRIMARY KEY,
    count  BIGINT NOT NULL DEFAULT 0
);

-- Keyed (label, xid): a reader of one label's count reads its deltas by
-- the key's prefix.
CREATE TABLE IF NOT EXISTS pdb_label_count_deltas (
    xid    xid8 NOT NULL,
    label  TEXT NOT NULL,
    delta  BIGINT NOT NULL,
    PRIMARY KEY (label, xid)
);

CREATE OR REPLACE VIEW pdb_label_counts AS
SELECT u.label, sum(u.count)::bigint AS count
  FROM (SELECT b.label, b.count FROM pdb_label_count_base b
        UNION ALL
        SELECT d.label, d.delta FROM pdb_label_count_deltas d) u
 GROUP BY u.label
HAVING sum(u.count) > 0;

-- The planner's estimates: the base plus at most 4096 deltas, so their
-- cost stays flat however many rows wait for a compaction (an estimate
-- tolerates the difference).
CREATE OR REPLACE VIEW pdb_label_count_estimates AS
SELECT u.label, sum(u.count)::bigint AS count
  FROM (SELECT b.label, b.count FROM pdb_label_count_base b
        UNION ALL
        (SELECT d.label, d.delta FROM pdb_label_count_deltas d LIMIT 4096)) u
 GROUP BY u.label
HAVING sum(u.count) > 0;

COMMENT ON VIEW pdb_label_count_estimates IS
'Nodes per label for the planner''s estimates: the compacted base plus at
most 4096 of the committed deltas, so the read stays cheap however many
wait for a fold.  pdb_label_counts is the exact count.';

COMMENT ON VIEW pdb_label_counts IS
'Nodes per label: the compacted base plus the committed deltas the reader
sees (pdb_count_store_compact folds them).';

-- _pdb_count_fold_lock -- the lock one fold of the count deltas holds to
-- its transaction's end: an advisory lock in the extension's own field
-- (label_counts.c), so no user lock waits on it or holds it.  Withheld from
-- PUBLIC: pdb_count_store_compact, run as the owner, takes it.
CREATE OR REPLACE FUNCTION _pdb_count_fold_lock()
RETURNS void
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_count_fold_lock_sql'
LANGUAGE C VOLATILE;
REVOKE EXECUTE ON FUNCTION _pdb_count_fold_lock() FROM PUBLIC;

-- _pdb_count_deltas_note -- this transaction inserted n rows into the edge
-- count deltas: they count toward the commit-time fold (label_counts.c), so
-- a graph that writes only edges folds as one that writes nodes does.
-- Withheld from PUBLIC: the count triggers, run as the owner, call it.
CREATE OR REPLACE FUNCTION _pdb_count_deltas_note(n BIGINT)
RETURNS void
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_count_deltas_note'
LANGUAGE C VOLATILE STRICT;
REVOKE EXECUTE ON FUNCTION _pdb_count_deltas_note(BIGINT) FROM PUBLIC;

-- Fold the committed deltas into the base, in one statement, so the
-- deltas it removes are exactly the ones its snapshot added.  At READ
-- COMMITTED: a concurrent writer only inserts, and a second compaction
-- waits on the rows the first removes.  Under REPEATABLE READ or
-- SERIALIZABLE it does nothing (it could meet a row a later writer
-- moved), and answers -1.
CREATE OR REPLACE FUNCTION pdb_count_store_compact()
RETURNS BIGINT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    n BIGINT;
BEGIN
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RETURN -1;
    END IF;
    -- One fold at a time: a writer's fold at commit tries this lock and
    -- goes on without folding when another holds it.
    PERFORM _pdb_count_fold_lock();
    WITH d AS (DELETE FROM pdb_label_count_deltas RETURNING label, delta),
         s AS (SELECT label, sum(delta) AS delta FROM d GROUP BY label),
         u AS (INSERT INTO pdb_label_count_base AS b (label, count)
               SELECT label, delta FROM s
               ON CONFLICT (label) DO UPDATE SET count = b.count + EXCLUDED.count
               RETURNING 1)
    SELECT count(*) INTO n FROM d;
    DELETE FROM pdb_label_count_base WHERE count <= 0;
    -- The relationship counts' deltas, the same way.
    WITH d AS (DELETE FROM pdb_edge_type_count_deltas RETURNING type_id, delta),
         s AS (SELECT type_id, sum(delta) AS delta FROM d GROUP BY type_id),
         u AS (UPDATE pdb_edge_types t SET count = GREATEST(t.count + s.delta, 0)
                 FROM s WHERE t.type_id = s.type_id RETURNING 1)
    SELECT n + count(*) INTO n FROM d;
    WITH d AS (DELETE FROM pdb_triple_count_deltas
               RETURNING src_label, rel_type, dst_label, delta),
         s AS (SELECT src_label, rel_type, dst_label, sum(delta) AS delta
                 FROM d GROUP BY 1, 2, 3),
         up AS (UPDATE pdb_triple_count_base b
                   SET count = GREATEST(b.count + s.delta, 0)
                  FROM s
                 WHERE b.src_label = s.src_label AND b.rel_type = s.rel_type
                   AND b.dst_label = s.dst_label
             RETURNING b.src_label, b.rel_type, b.dst_label),
         ins AS (INSERT INTO pdb_triple_count_base AS b (src_label, rel_type, dst_label, count)
                 SELECT s.src_label, s.rel_type, s.dst_label, s.delta FROM s
                  WHERE s.delta > 0
                    AND NOT EXISTS (SELECT 1 FROM up
                                     WHERE up.src_label = s.src_label AND up.rel_type = s.rel_type
                                       AND up.dst_label = s.dst_label)
                 ON CONFLICT (src_label, rel_type, dst_label)
                 DO UPDATE SET count = b.count + EXCLUDED.count
                 RETURNING 1)
    SELECT n + count(*) INTO n FROM d;
    DELETE FROM pdb_triple_count_base WHERE count <= 0;
    -- The node epoch's writer rows below the last stamp's xmin: every
    -- one is visible to the stamp's snapshot, so no reader's answer
    -- depends on it.
    DELETE FROM pdb_store_node_writers w
     USING pdb_store_node_stamp s
     WHERE s.built_snapshot IS NOT NULL
       AND w.writer < pg_snapshot_xmin(s.built_snapshot);
    RETURN n;
END $$;

REVOKE ALL ON FUNCTION pdb_count_store_compact() FROM PUBLIC;

COMMENT ON FUNCTION pdb_count_store_compact() IS
'Fold the committed label-count deltas into the base, and drop the node
epoch''s writer rows the last build''s stamp no longer needs (READ COMMITTED
only; -1 otherwise).  Answers the number of delta rows folded.  The store
build and the janitor call it, and so does a READ COMMITTED node writer''s
commit that finds 4096 or more rows pending, when no other fold holds the
lock.';

-- Helper: the labels of a node row, as MATCH (n:Label) reads them: the
-- distinct entries of node_labels, and nothing else.  node_type is not a
-- label -- a node whose array is empty carries none and no label scan finds
-- it -- so the counts describe what a scan returns.  The DROP removes a
-- two-argument form that also counted node_type, so that a caller passing
-- the type fails instead of counting differently.
DROP FUNCTION IF EXISTS _pdb_extract_node_labels(text[], text);
CREATE OR REPLACE FUNCTION _pdb_extract_node_labels(
    p_node_labels text[]
) RETURNS SETOF text
LANGUAGE sql IMMUTABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT DISTINCT lbl
      FROM unnest(COALESCE(p_node_labels, ARRAY[]::text[])) AS lbl
     WHERE lbl IS NOT NULL
$$;

-- The staging the triggers below write into (label_counts.c): each
-- statement's per-label deltas, applied once when the transaction commits.
-- The staging functions refuse a role that cannot write pdb_label_count_deltas,
-- so they serve only the triggers, which run as the table's owner.
CREATE OR REPLACE FUNCTION _pdb_label_counts_stage(labels TEXT[], deltas BIGINT[])
RETURNS VOID
AS 'MODULE_PATHNAME', 'pdb_label_counts_stage'
LANGUAGE C VOLATILE PARALLEL UNSAFE;

COMMENT ON FUNCTION _pdb_label_counts_stage(TEXT[], BIGINT[]) IS
'Internal: stage one statement''s per-label deltas for pdb_label_counts.
The transaction writes the net deltas once, at commit; ROLLBACK TO drops a
subtransaction''s share.  Called by the count store''s triggers.';

CREATE OR REPLACE FUNCTION _pdb_label_counts_stage_reset()
RETURNS VOID
AS 'MODULE_PATHNAME', 'pdb_label_counts_stage_reset'
LANGUAGE C VOLATILE PARALLEL UNSAFE;

COMMENT ON FUNCTION _pdb_label_counts_stage_reset() IS
'Internal: pdb_label_counts now holds the truth (a truncate of pdb_nodes,
pdb_count_store_rebuild()), so the deltas staged before this point are not
applied.';

CREATE OR REPLACE FUNCTION pdb_label_counts_staged()
RETURNS TABLE(label TEXT, delta BIGINT)
AS 'MODULE_PATHNAME', 'pdb_label_counts_staged'
LANGUAGE C VOLATILE PARALLEL UNSAFE;

COMMENT ON FUNCTION pdb_label_counts_staged() IS
'This transaction''s label-count deltas, which pdb_label_counts shows only
once the transaction commits: the net delta per label since the last reset.';

-- STATEMENT-level triggers using transition tables (PG10+).  Split into
-- three (one per TG_OP) because the transition-table REFERENCING clause
-- requires a single trigger event per definition.  Each fires once per
-- statement, aggregates the statement's label increments and decrements,
-- and stages them.  They update nothing themselves: if every statement
-- updated the same label rows, the rows' versions would pile up inside a
-- long writing transaction and make it quadratic in its statements.
--
-- INSERT, in C (label_counts.c): it reads the new rows directly, and each
-- row counts once for each distinct non-null label of its array.  A NULL
-- array counts nothing.  The array alone: node_type is not a label (see
-- _pdb_extract_node_labels).
CREATE OR REPLACE FUNCTION _pdb_label_counts_maintain_ins()
RETURNS TRIGGER
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_label_counts_maintain_ins'
LANGUAGE C;

CREATE OR REPLACE FUNCTION _pdb_label_counts_maintain_del_rows()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
SET jit = off
AS $$
DECLARE
    lbls   TEXT[];
    deltas BIGINT[];
BEGIN
    PERFORM _pdb_trigger_forwarded('_pdb_label_counts_maintain_del_rows');
    IF current_setting('plexaridb.skip_count_store', true) = 'on' THEN
        RETURN NULL;
    END IF;

    -- The rows by their label arrays first (a statement's rows share a
    -- few), then each array's distinct non-null labels once, counted for
    -- every row that carries it.  A NULL array is a group of its own and
    -- unnests to nothing.
    SELECT array_agg(x.lbl), array_agg(-x.c) INTO lbls, deltas
    FROM (
        SELECT a.lbl, sum(g.n)::bigint AS c
          FROM (SELECT node_labels, COUNT(*) AS n FROM old_rows GROUP BY node_labels) g,
               LATERAL (SELECT DISTINCT u FROM pg_catalog.unnest(g.node_labels) u
                         WHERE u IS NOT NULL) a(lbl)
         GROUP BY a.lbl
    ) x;
    PERFORM _pdb_label_counts_stage(lbls, deltas);
    RETURN NULL;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_label_counts_maintain_del_rows() FROM PUBLIC;

-- The trigger's function: it checks where the trigger is attached and what
-- transition tables it names, then hands the call to _pdb_label_counts_maintain_del_rows.
CREATE OR REPLACE FUNCTION _pdb_label_counts_maintain_del() RETURNS trigger
AS 'MODULE_PATHNAME', 'pdb_definer_trigger' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION _pdb_label_counts_maintain_del() FROM PUBLIC;

-- UPDATE: the old labels count down and the new ones up, each row's array
-- taken as the insert trigger takes it, and a label whose sum is zero is
-- not staged.  In C (label_counts.c): it reads the two transition tables
-- in step and passes over a row whose label array did not change, so a
-- property write -- most updates -- stages nothing and plans no query.
CREATE OR REPLACE FUNCTION _pdb_label_counts_maintain_upd()
RETURNS TRIGGER
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_label_counts_maintain_upd'
LANGUAGE C;

DROP TRIGGER IF EXISTS pdb_label_counts_iud ON pdb_nodes;
DROP TRIGGER IF EXISTS pdb_label_counts_ins ON pdb_nodes;
DROP TRIGGER IF EXISTS pdb_label_counts_del ON pdb_nodes;
DROP TRIGGER IF EXISTS pdb_label_counts_upd ON pdb_nodes;
CREATE TRIGGER pdb_label_counts_ins
    AFTER INSERT ON pdb_nodes
    REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT
    EXECUTE FUNCTION _pdb_label_counts_maintain_ins();
CREATE TRIGGER pdb_label_counts_del
    AFTER DELETE ON pdb_nodes
    REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT
    EXECUTE FUNCTION _pdb_label_counts_maintain_del();
CREATE TRIGGER pdb_label_counts_upd
    AFTER UPDATE ON pdb_nodes
    REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows
    FOR EACH STATEMENT
    EXECUTE FUNCTION _pdb_label_counts_maintain_upd();

-- ============================================================================
-- pdb_node_embeddings: a node's embedding.
--
-- WHY THIS EXISTS
--
-- pdb_nodes is on pdb_graph_am, which serves no embedding (a read is
-- NULL, a write is refused) and cannot host a pgvector index build.  The
-- embedding lives here instead, on a heap in the same snapshot, where
-- pgvector's HNSW and IVFFlat indexes build as on any heap table.
--
-- WHAT IT HOLDS
--
-- The embedding itself, REAL[]: the one source of truth, written by the
-- embedding generators.  The pgvector column is NOT declared here, because
-- the vector type exists only where pgvector is installed; the vector
-- utilities add pgvector_embedding to THIS table at runtime and copy
-- embedding into it.
--
-- WHY THE KEY IS nid
--
-- Readers correlate it to an outer node, and an unqualified node_id would
-- bind to this table itself.
--
-- WHY THE REFERENCE RULE
--
-- A node's embedding has to go when the node does, including under
-- TRUNCATE (which fires no DELETE trigger) and when a node id is reused,
-- and no row may name a node that does not exist: this is primary storage
-- that nothing rebuilds, and an orphan would make the store over-report
-- embedding coverage.  No foreign key can reference pdb_nodes on
-- pdb_graph_am, so the reference rule's triggers (002_core_crud.sql) keep
-- it, for pdb_node_graphs too: a check that the node exists, a delete that
-- follows the node's, and a truncate.
--
-- WHO SEES A ROW
--
-- Whoever sees its node.  pdb_nodes' row-security policies never reach
-- another table, so without a policy of its own, a role granted this table
-- would read and write every node's embedding.  The policy below reads
-- pdb_nodes, and pdb_nodes' own policies apply inside it.  Owners and
-- superusers bypass it unless it is forced, as they bypass pdb_nodes';
-- pdb_enable_rls and pdb_enable_user_isolation force the two together and
-- add the write rules they define.
-- ============================================================================
CREATE TABLE IF NOT EXISTS pdb_node_embeddings (
    nid        BIGINT PRIMARY KEY,      -- names a node: the reference rule (002)
    embedding  REAL[] NOT NULL
);

ALTER TABLE pdb_node_embeddings ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS pdb_node_embeddings_follow_node ON pdb_node_embeddings;
CREATE POLICY pdb_node_embeddings_follow_node ON pdb_node_embeddings
    USING (EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = nid))
    WITH CHECK (EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = nid));

-- pdb_nodes.vector_embedding stays as one of the node kind's nine
-- attributes, always NULL.  A stray writer fails here, loudly and with an
-- error that names pdb_node_embeddings, instead of writing into a column
-- nothing reads.
-- The trigger fires on every INSERT and UPDATE, not only on UPDATE OF the
-- column, and its name sorts after every other BEFORE trigger on pdb_nodes:
-- those fire in name order, so it sees NEW after any of them has changed it.
CREATE OR REPLACE FUNCTION _pdb_nodes_embedding_guard()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RAISE EXCEPTION 'a node''s embedding is not stored in pdb_nodes'
        USING ERRCODE = 'feature_not_supported',
              HINT = 'Write it to pdb_node_embeddings (nid, embedding).';
END $$;

DROP TRIGGER IF EXISTS zz_pdb_nodes_embedding_guard ON pdb_nodes;
CREATE TRIGGER zz_pdb_nodes_embedding_guard
    BEFORE INSERT OR UPDATE ON pdb_nodes
    FOR EACH ROW
    WHEN (NEW.vector_embedding IS NOT NULL)
    EXECUTE FUNCTION _pdb_nodes_embedding_guard();

-- ============================================================================
-- pdb_node_fulltext: a node's full-text documents.
--
-- WHY THIS EXISTS
--
-- A node full-text index needs a GIN index over the node's documents, and
-- pdb_nodes is on pdb_graph_am, which cannot host an index build.  The
-- documents live here instead, on a heap in the same snapshot, where a
-- GIN index can be built.
--
-- WHAT IT HOLDS
--
-- One row per node per registered index.  An index is an ordered list of
-- property keys and a text search configuration
-- (pdb_node_fulltext_indexes), and its document is to_tsvector over the
-- keys' values joined by single spaces, so matches and ranks are those of
-- an expression GIN index over the same text on the node row.  Rows are per
-- index, not per key, because one document spans several keys and tsvectors
-- concatenated per key shift positions.
--
-- HOW IT STAYS CURRENT
--
-- Derived: statement triggers write it on node INSERT
-- and UPDATE, skip under the count store's bypass, and
-- pdb_count_store_rebuild rebuilds it.  Deletes follow the node through the
-- reference rule's triggers (002_core_crud.sql), as pdb_node_embeddings' do,
-- which also empty it when pdb_nodes is truncated: a reused node id never
-- inherits a document.  No EXCEPTION block swallows a maintenance error: a
-- node whose document cannot be written fails its write, as an index on
-- the node table would fail it, and a swallowed error would leave the
-- document missing behind a warning.
--
-- WHO SEES A ROW
--
-- Whoever sees its node, by the same policy as pdb_node_embeddings.  Only the
-- SECURITY DEFINER triggers and the index functions write it.
-- ============================================================================
-- config is the text search configuration's qualified name, cast to
-- regconfig where it is used: pg_upgrade refuses a cluster with a regconfig
-- column, whose OIDs it does not keep (check-upgradable-columns.sh).
CREATE TABLE IF NOT EXISTS pdb_node_fulltext_indexes (
    index_name      TEXT      PRIMARY KEY,
    config          TEXT      NOT NULL,
    property_names  TEXT[]    NOT NULL
                    CHECK (cardinality(property_names) > 0)
);

CREATE TABLE IF NOT EXISTS pdb_node_fulltext (
    nid         BIGINT    NOT NULL,     -- names a node: the reference rule (002)
    index_name  TEXT      NOT NULL
                REFERENCES pdb_node_fulltext_indexes(index_name)
                ON DELETE CASCADE,
    document    TSVECTOR  NOT NULL,
    PRIMARY KEY (nid, index_name)
);

ALTER TABLE pdb_node_fulltext ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS pdb_node_fulltext_follow_node ON pdb_node_fulltext;
CREATE POLICY pdb_node_fulltext_follow_node ON pdb_node_fulltext
    USING (EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = nid))
    WITH CHECK (EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = nid));

-- The document of one node under one index.
CREATE OR REPLACE FUNCTION _pdb_fulltext_document(
    p_properties JSONB, p_property_names TEXT[], p_config REGCONFIG)
RETURNS TSVECTOR
LANGUAGE sql
IMMUTABLE PARALLEL SAFE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT to_tsvector(p_config, array_to_string(ARRAY(
               SELECT coalesce(p_properties ->> k, '')
                 FROM unnest(p_property_names) WITH ORDINALITY AS u(k, ord)
                ORDER BY ord), ' '))
$$;

-- The trigger functions are a C front (label_counts.c): whether any index is
-- registered is kept by the backend, so a write to a graph with none pays
-- for neither a PL/pgSQL call nor a read of the registry.  With one, the
-- front hands its statement, transition tables and all, to the _rows_
-- function below.  A write of the registry drops what every backend keeps
-- (_pdb_registry_changed): a row trigger enabled always, so a replication
-- apply fires it, and a BEFORE one, so a statement that registers and writes
-- nodes at once has said so before its node triggers ask.
-- Creating or dropping an index waits for the node writes in flight, and the
-- writes that follow wait for it: none answers from before the change, and
-- the backfill of a READ COMMITTED transaction reads every node written
-- before it.
CREATE OR REPLACE FUNCTION _pdb_registry_changed() RETURNS trigger
AS 'MODULE_PATHNAME', 'pdb_registry_changed' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION _pdb_registry_changed() FROM PUBLIC;
DROP TRIGGER IF EXISTS zz_pdb_registry_changed ON pdb_node_fulltext_indexes;
CREATE TRIGGER zz_pdb_registry_changed
    BEFORE INSERT OR UPDATE OR DELETE ON pdb_node_fulltext_indexes
    FOR EACH ROW EXECUTE FUNCTION _pdb_registry_changed();
ALTER TABLE pdb_node_fulltext_indexes ENABLE ALWAYS TRIGGER zz_pdb_registry_changed;

CREATE OR REPLACE FUNCTION _pdb_node_fulltext_maintain_ins() RETURNS trigger
AS 'MODULE_PATHNAME', 'pdb_node_fulltext_maintain' LANGUAGE C;
CREATE OR REPLACE FUNCTION _pdb_node_fulltext_maintain_upd() RETURNS trigger
AS 'MODULE_PATHNAME', 'pdb_node_fulltext_maintain' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION _pdb_node_fulltext_maintain_ins() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION _pdb_node_fulltext_maintain_upd() FROM PUBLIC;

CREATE OR REPLACE FUNCTION _pdb_node_fulltext_rows_ins()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
SET jit = off
AS $$
BEGIN
    PERFORM _pdb_trigger_forwarded('_pdb_node_fulltext_rows_ins');
    IF current_setting('plexaridb.skip_count_store', true) = 'on'
       OR NOT EXISTS (SELECT 1 FROM pdb_node_fulltext_indexes) THEN
        RETURN NULL;
    END IF;

    WITH src AS MATERIALIZED (
        SELECT node_id, properties FROM new_rows
    )
    INSERT INTO pdb_node_fulltext (nid, index_name, document)
    SELECT s.node_id, i.index_name,
           _pdb_fulltext_document(s.properties, i.property_names, i.config::regconfig)
      FROM src s CROSS JOIN pdb_node_fulltext_indexes i
    ON CONFLICT (nid, index_name) DO UPDATE SET document = EXCLUDED.document;
    RETURN NULL;
END $$;

-- UPDATE: only the rows whose properties changed.  A write that leaves them
-- alone (a label change, a membership move) touches nothing.
-- enable_nestloop = off: the CTE joins new_rows to old_rows in a plan the
-- session keeps from the first statement that fired the trigger, sized by
-- that statement; after a one-row UPDATE it is a nested loop for every
-- later one -- N^2 comparisons.  The INSERT's CROSS JOIN has no join clause
-- and stays a nested loop, the only plan there is
-- (scripts/check-transition-table-ctes.sh).
CREATE OR REPLACE FUNCTION _pdb_node_fulltext_rows_upd()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
SET jit = off
SET enable_nestloop = off
AS $$
BEGIN
    PERFORM _pdb_trigger_forwarded('_pdb_node_fulltext_rows_upd');
    IF current_setting('plexaridb.skip_count_store', true) = 'on'
       OR NOT EXISTS (SELECT 1 FROM pdb_node_fulltext_indexes) THEN
        RETURN NULL;
    END IF;

    WITH changed AS MATERIALIZED (
        SELECT n.node_id, n.properties
          FROM new_rows n
          JOIN old_rows o ON o.node_id = n.node_id
         WHERE o.properties IS DISTINCT FROM n.properties
    )
    INSERT INTO pdb_node_fulltext (nid, index_name, document)
    SELECT c.node_id, i.index_name,
           _pdb_fulltext_document(c.properties, i.property_names, i.config::regconfig)
      FROM changed c CROSS JOIN pdb_node_fulltext_indexes i
    ON CONFLICT (nid, index_name) DO UPDATE SET document = EXCLUDED.document;
    RETURN NULL;
END $$;

REVOKE EXECUTE ON FUNCTION _pdb_node_fulltext_rows_ins() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION _pdb_node_fulltext_rows_upd() FROM PUBLIC;

DROP TRIGGER IF EXISTS pdb_node_fulltext_ins ON pdb_nodes;
DROP TRIGGER IF EXISTS pdb_node_fulltext_upd ON pdb_nodes;
CREATE TRIGGER pdb_node_fulltext_ins
    AFTER INSERT ON pdb_nodes
    REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT
    EXECUTE FUNCTION _pdb_node_fulltext_maintain_ins();
CREATE TRIGGER pdb_node_fulltext_upd
    AFTER UPDATE ON pdb_nodes
    REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows
    FOR EACH STATEMENT
    EXECUTE FUNCTION _pdb_node_fulltext_maintain_upd();

-- Rebuild from pdb_nodes.  Used after a bulk load that ran with
-- skip_count_store, through pdb_count_store_rebuild.
CREATE OR REPLACE FUNCTION pdb_node_fulltext_rebuild()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
LANGUAGE plpgsql AS $$
DECLARE
    n BIGINT;
BEGIN
    DELETE FROM pdb_node_fulltext;
    -- Without an index there is no document to build, and the node table
    -- is not read for it.
    IF NOT EXISTS (SELECT 1 FROM pdb_node_fulltext_indexes) THEN
        RETURN 0;
    END IF;
    INSERT INTO pdb_node_fulltext (nid, index_name, document)
    SELECT p.node_id, i.index_name,
           _pdb_fulltext_document(p.properties, i.property_names, i.config::regconfig)
      FROM pdb_nodes p CROSS JOIN pdb_node_fulltext_indexes i;
    GET DIAGNOSTICS n = ROW_COUNT;
    RETURN n;
END $$;

COMMENT ON FUNCTION pdb_node_fulltext_rebuild() IS
'Rebuild pdb_node_fulltext, the documents of every registered node full-text
index, from pdb_nodes. pdb_count_store_rebuild calls it.';

-- ----------------------------------------------------------------------------
-- Edge type counts: per-relationship-type edge counts.
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS pdb_edge_types (
    edge_type  TEXT PRIMARY KEY,
    count      BIGINT NOT NULL DEFAULT 0
        CHECK (count >= 0)
);

-- Stable numeric identity for each edge type.
--
-- This table carries two things that are NOT the same job:
--
--   count    maintained by the statement-level triggers below.  Skippable
--            (plexaridb.skip_count_store), and those triggers swallow their
--            own errors into a WARNING.  Both are correct for a count.
--   type_id  assigned by pdb_edge_type_id() on the write path.  NOT
--            skippable, raises rather than warning.  An id that goes missing
--            makes an edge untyped in the CSR; an id assigned twice collapses
--            two relationships into one.
--
-- They share a table because a second table listing the same type names
-- would be a second list of one fact, free to drift from the first.  They
-- do not share a failure mode.
ALTER TABLE pdb_edge_types
    ADD COLUMN IF NOT EXISTS type_id SMALLINT;

-- The registrant a type was charged to: the tenant (registered_tenant, the
-- plexaridb.tenant_id it registered under) or the role (registered_role,
-- by identifier, so a rename keeps the charge and a role created under an
-- old name starts uncharged), never both.  Neither is set for a type that
-- predates the columns, or whose role was dropped: the type stays (ids are
-- never reused), and _pdb_edge_type_rows_sweep releases its charge.  Not in
-- pdb_edge_type_counts: they name tenants and roles, and that view is read
-- by every tenant.
ALTER TABLE pdb_edge_types
    ADD COLUMN IF NOT EXISTS registered_tenant TEXT;
ALTER TABLE pdb_edge_types
    ADD COLUMN IF NOT EXISTS registered_role REGROLE
        CHECK (registered_role::oid <> 0)
        CHECK (num_nonnulls(registered_tenant, registered_role) <= 1);

-- @@PDB_GENERATED_LIMITS@@

DO $$
BEGIN
    -- Schema-qualified: an unqualified conname lookup matches a constraint of
    -- the same name on ANY table in ANY schema, so a collision elsewhere would
    -- silently skip creating this one.
    IF NOT EXISTS (SELECT 1 FROM pg_constraint c
                   JOIN pg_class t ON t.oid = c.conrelid
                   JOIN pg_namespace n ON n.oid = t.relnamespace
                   WHERE c.conname = 'pdb_edge_type_counts_type_id_range'
                     AND n.nspname = 'plexaridb') THEN
        ALTER TABLE pdb_edge_types
            ADD CONSTRAINT pdb_edge_type_counts_type_id_range
            CHECK (type_id IS NULL OR
                   (type_id >= 0 AND type_id < pdb_max_edge_types()));
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint c
                   JOIN pg_class t ON t.oid = c.conrelid
                   JOIN pg_namespace n ON n.oid = t.relnamespace
                   WHERE c.conname = 'pdb_edge_type_counts_type_id_key'
                     AND n.nspname = 'plexaridb') THEN
        ALTER TABLE pdb_edge_types
            ADD CONSTRAINT pdb_edge_type_counts_type_id_key UNIQUE (type_id);
    END IF;
END $$;

-- No writer updates a type's count in place.  Under REPEATABLE READ or
-- SERIALIZABLE a second writer of the type would meet a row version newer
-- than its snapshot and fail with 40001; under READ COMMITTED it would wait
-- for the first to commit, so every writer of one type ran one at a time.
-- Each writer appends delta rows of its own instead, by the type's id (a
-- snapshot that sees a delta sees the type's row, which committed no
-- later).  pdb_count_store_compact() folds the deltas into the count.
--
-- Every write statement appends its own rows; none updates the rows its
-- transaction wrote before.  An update of the transaction's own row leaves
-- a version that nothing prunes while the transaction runs, so the N-th
-- statement's update walked the N-1 before it.  So no key: a reader sums a
-- type's rows by the index, the fold all of them.
CREATE TABLE IF NOT EXISTS pdb_edge_type_count_deltas (
    type_id  SMALLINT NOT NULL,
    xid      xid8 NOT NULL,
    delta    BIGINT NOT NULL
);
ALTER TABLE pdb_edge_type_count_deltas
    DROP CONSTRAINT IF EXISTS pdb_edge_type_count_deltas_pkey;
-- @@PDB_GENERATED_INDEXES:pdb_edge_type_count_deltas@@

-- The type catalog with each type's exact count: the folded count plus the
-- deltas the reader sees.  A read of the names and ids alone never
-- evaluates the count.
CREATE OR REPLACE VIEW pdb_edge_type_counts AS
SELECT t.edge_type,
       GREATEST(t.count + COALESCE((SELECT sum(d.delta) FROM pdb_edge_type_count_deltas d
                                     WHERE d.type_id = t.type_id), 0), 0)::bigint AS count,
       t.type_id
  FROM pdb_edge_types t;

COMMENT ON VIEW pdb_edge_type_counts IS
'Relationship types: each name, its stable id, and the number of edges of
the type (pdb_edge_types holds the folded count, pdb_edge_type_count_deltas
the writers'' deltas not folded yet).';

-- pdb_edge_type_id — resolve a type name to its stable id, assigning one on
-- first sight.
--
-- Deliberately not a trigger: the write path calls it, so an edge cannot be
-- written with a type that has no id.  Deliberately not skippable and
-- deliberately error-raising -- see the note on the columns above.
--
-- Ids are assigned densely from 0 and are NEVER reused or renumbered.  A
-- renumbered id is worse than a missing one: the CSR and any persisted
-- edge_type_id would keep pointing at the old number and silently name a
-- different relationship.
CREATE OR REPLACE FUNCTION pdb_edge_type_id(p_edge_type TEXT)
RETURNS SMALLINT
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_id   SMALLINT;
BEGIN
    IF p_edge_type IS NULL THEN
        RETURN NULL;
    END IF;

    SELECT type_id INTO v_id
    FROM pdb_edge_type_counts WHERE edge_type = p_edge_type;
    IF v_id IS NOT NULL THEN
        RETURN v_id;
    END IF;

    -- A new type is written as the catalog's owner: a writer may read the
    -- names and ids, not write the catalog.
    RETURN _pdb_edge_type_register(p_edge_type);
END $$;

-- _pdb_edge_type_lock -- the registrant's lock (edge_type_lock.c): one
-- registrant's registrations take turns, so its quota count is exact; two
-- registrants never wait on each other here.  An advisory lock in the
-- extension's own field, so no user lock waits on it or holds it.  Withheld
-- from PUBLIC: only the registration below, run as the catalog's owner,
-- takes it.
CREATE OR REPLACE FUNCTION _pdb_edge_type_lock()
RETURNS void
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_edge_type_lock'
LANGUAGE C VOLATILE;
REVOKE EXECUTE ON FUNCTION _pdb_edge_type_lock() FROM PUBLIC;

-- _pdb_edge_type_latest(name) -- {the name's id or NULL, the next free id,
-- the registrant's registered types, the quota that applies to it (0:
-- none)}, read under the latest snapshot rather than the transaction's.
-- Called under _pdb_edge_type_lock, so no registration runs between the
-- read and the caller's insert.  Withheld from PUBLIC with the lock.
CREATE OR REPLACE FUNCTION _pdb_edge_type_latest(p_edge_type TEXT)
RETURNS INTEGER[]
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_edge_type_latest'
LANGUAGE C VOLATILE STRICT;
REVOKE EXECUTE ON FUNCTION _pdb_edge_type_latest(TEXT) FROM PUBLIC;

-- _pdb_edge_type_registrant() -- the registrant a new type is charged to,
-- as messages name it: tenant:<id> under plexaridb.tenant_id, else
-- role:<the outer role's name> (edge_type_lock.c).  The two functions after
-- it give the same registrant as the columns hold it: the tenant, or the
-- role by identifier.  Computed in C, never passed in, so a caller cannot
-- charge another.
CREATE OR REPLACE FUNCTION _pdb_edge_type_registrant()
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_edge_type_registrant'
LANGUAGE C VOLATILE;
REVOKE EXECUTE ON FUNCTION _pdb_edge_type_registrant() FROM PUBLIC;

CREATE OR REPLACE FUNCTION _pdb_edge_type_registrant_tenant()
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_edge_type_registrant_tenant'
LANGUAGE C VOLATILE;
REVOKE EXECUTE ON FUNCTION _pdb_edge_type_registrant_tenant() FROM PUBLIC;

CREATE OR REPLACE FUNCTION _pdb_edge_type_registrant_role()
RETURNS REGROLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_edge_type_registrant_role'
LANGUAGE C VOLATILE;
REVOKE EXECUTE ON FUNCTION _pdb_edge_type_registrant_role() FROM PUBLIC;

-- _pdb_edge_type_rows_sweep() -- release the charge of every type whose
-- role no longer exists: the type keeps its row and its id, and is charged
-- to no one.  Whether a charge goes depends on its role's existence alone.
-- Released, a charge cannot be written by a logical copy of the table as a
-- bare number that another cluster gives to another role.  It costs no
-- one anything: the quota counts by identifier, so no role is charged for
-- a dropped role's types either way.  _pdb_edge_type_register runs it as
-- the catalog's owner; the owner may run it at any time.
CREATE OR REPLACE FUNCTION _pdb_edge_type_rows_sweep()
RETURNS BIGINT
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_released BIGINT;
BEGIN
    UPDATE pdb_edge_types g SET registered_role = NULL
     WHERE g.registered_role::oid <> 0
       AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles r WHERE r.oid = g.registered_role::oid);
    GET DIAGNOSTICS v_released = ROW_COUNT;
    RETURN v_released;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_edge_type_rows_sweep() FROM PUBLIC;

-- _pdb_edge_type_reserve(limit) -- the lowest id no committed type holds and
-- no registration in flight has reserved, reserved to transaction end
-- without waiting on another's (edge_type_lock.c); limit when none is free
-- below it.  Withheld from PUBLIC with the lock.
CREATE OR REPLACE FUNCTION _pdb_edge_type_reserve(p_limit INTEGER)
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_edge_type_reserve'
LANGUAGE C VOLATILE STRICT;
REVOKE EXECUTE ON FUNCTION _pdb_edge_type_reserve(INTEGER) FROM PUBLIC;

-- _pdb_edge_type_register -- the write half of pdb_edge_type_id, run as the
-- catalog's owner.  Only a role that may write edges runs it: it is revoked
-- from PUBLIC, and the tenant and RBAC writer grants give it back, so no
-- other role can spend the fixed number of type ids.  Each new type is
-- charged to its registrant, and plexaridb.edge_type_quota caps one
-- registrant's types, so one tenant cannot spend them all.
CREATE OR REPLACE FUNCTION _pdb_edge_type_register(p_edge_type TEXT)
RETURNS SMALLINT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_id      SMALLINT;
    v_next    INTEGER;
    v_latest  INTEGER[];
    v_allowed TEXT[];
BEGIN
    -- A session confined to some relationship types registers no other: the
    -- type policy refuses its relationship, and the name would still be
    -- registered, charged and shown to every tenant.
    v_allowed := pdb_scope_names('plexaridb.allowed_edge_types',
                                 current_setting('plexaridb.allowed_edge_types', true));
    IF v_allowed IS NOT NULL AND NOT (p_edge_type = ANY (v_allowed)) THEN
        RAISE EXCEPTION 'relationship type % is not in plexaridb.allowed_edge_types', p_edge_type
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    -- New type, or an existing row that predates type_id.  The registrant's
    -- lock keeps its quota count exact; the id is reserved below without
    -- waiting on another registration.  Two registrations of one name wait
    -- on its unique index, and ON CONFLICT resolves them.
    PERFORM _pdb_edge_type_lock();
    PERFORM _pdb_edge_type_rows_sweep();

    SELECT type_id INTO v_id
    FROM pdb_edge_types WHERE edge_type = p_edge_type;
    IF v_id IS NOT NULL THEN
        RETURN v_id;
    END IF;

    -- Whether the name has an id, and the registrant's count and quota, as
    -- of the latest commit: under REPEATABLE READ or SERIALIZABLE this
    -- transaction's snapshot can predate a type another session registered.
    -- The same name cannot then be registered again, since this transaction
    -- could not see the row that names its own edges, so it fails to
    -- serialize.
    v_latest := _pdb_edge_type_latest(p_edge_type);
    IF v_latest[1] IS NOT NULL THEN
        RAISE EXCEPTION 'could not serialize access: relationship type % was registered by a concurrent transaction',
            p_edge_type
            USING ERRCODE = 'serialization_failure';
    END IF;
    IF v_latest[4] > 0 AND v_latest[3] >= v_latest[4] THEN
        RAISE EXCEPTION
            'pdb_edge_type_id: cannot register relationship type %, % has registered its quota of % types',
            p_edge_type, _pdb_edge_type_registrant(), v_latest[4]
            USING ERRCODE = 'program_limit_exceeded',
                  DETAIL  = 'Relationship types come from one registry shared by every tenant and graph, and are never released.',
                  HINT    = 'Reuse an existing relationship type, or have an administrator raise plexaridb.edge_type_quota for this role.';
    END IF;

    v_next := _pdb_edge_type_reserve(pdb_max_edge_types());

    IF v_next >= pdb_max_edge_types() THEN
        RAISE EXCEPTION
            'pdb_edge_type_id: cannot assign an id to edge type %, the limit of % distinct types is reached',
            p_edge_type, pdb_max_edge_types()
            USING ERRCODE = 'program_limit_exceeded',
                  DETAIL  = 'The graph store addresses edge types by a fixed-size table.',
                  HINT    = 'Reduce the number of distinct edge_type values, or raise MAX_EDGE_TYPES in src/engine/csr/graph_store.c and rebuild.';
    END IF;

    -- An existing row keeps the registrant it was charged to; one charged to
    -- no one takes this registrant.
    INSERT INTO pdb_edge_types (edge_type, count, type_id, registered_tenant, registered_role)
    VALUES (p_edge_type, 0, v_next::smallint,
            _pdb_edge_type_registrant_tenant(), _pdb_edge_type_registrant_role())
    ON CONFLICT (edge_type) DO UPDATE
        SET type_id = COALESCE(pdb_edge_types.type_id, EXCLUDED.type_id),
            registered_tenant = CASE WHEN num_nonnulls(pdb_edge_types.registered_tenant,
                                                       pdb_edge_types.registered_role) = 0
                                     THEN EXCLUDED.registered_tenant
                                     ELSE pdb_edge_types.registered_tenant END,
            registered_role = CASE WHEN num_nonnulls(pdb_edge_types.registered_tenant,
                                                     pdb_edge_types.registered_role) = 0
                                   THEN EXCLUDED.registered_role
                                   ELSE pdb_edge_types.registered_role END
    RETURNING type_id INTO v_id;

    RETURN v_id;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_edge_type_register(TEXT) FROM PUBLIC;

COMMENT ON FUNCTION _pdb_edge_type_register(TEXT) IS
'The write half of pdb_edge_type_id: assign a new edge type its id, as the
type catalog''s owner.  Not for PUBLIC; the tenant and RBAC writer grants
give it to roles that may write edges.';

COMMENT ON FUNCTION pdb_edge_type_id(TEXT) IS
'Resolve an edge type name to its stable smallint id, assigning one on first
sight. Ids are dense from 0, never reused, never renumbered. Raises when the
MAX_EDGE_TYPES ceiling is reached rather than returning NULL -- a missing id
makes an edge untyped in the graph store.';

-- ---------------------------------------------------------------------------
-- edge_type_id is the topology row's type; the text name lives in this
-- catalog only.  Resolution from a name happens in the pdb_edges view's
-- INSTEAD OF INSERT/UPDATE below, so an edge cannot be written with a type
-- that has no id; the topology column is NOT NULL.
-- ---------------------------------------------------------------------------

-- pdb_edge_type_backfill — kept for callers; the topology row carries its
-- type id from birth (NOT NULL), so there is never a row to fill.
CREATE OR REPLACE FUNCTION pdb_edge_type_backfill()
RETURNS BIGINT
LANGUAGE sql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT 0::bigint $$;

COMMENT ON FUNCTION pdb_edge_type_backfill() IS
'Returns 0: every topology row carries its type id (edge_type_id is NOT
NULL on pdb_edges_topology). Kept for operator scripts that call
the repair path after a bulk load.';

-- ============================================================================
-- The pdb_edges view: the relational face of the split.
--
-- security_invoker: row-level security on the two tables applies as the
-- querying role, not as the view's owner (this needs PostgreSQL 15 or
-- later).  properties reads as '{}' where there is no payload row and weight
-- as 1.0, the values an edge without a payload has.  The LEFT JOINs are
-- removable by the planner when a query does not touch their columns, so a
-- topology-only read scans the topology table alone: the type catalog's key
-- is a primary key, and the payload holds at most one visible row for an
-- edge_id, which the planner learns from graph_tam.c's
-- relation-info hook (pdb_tam_uniqueness_proof), since pdb_graph_idx
-- cannot declare a unique index.
-- ============================================================================
CREATE OR REPLACE VIEW pdb_edges WITH (security_invoker = true) AS
SELECT t.edge_id,
       t.from_node,
       t.to_node,
       c.edge_type,
       COALESCE(p.properties, '{}'::jsonb) AS properties,
       COALESCE(p.weight, 1.0::real)       AS weight,
       t.graph_id,
       t.edge_type_id,
       t.in_default
FROM pdb_edges_topology t
LEFT JOIN pdb_edge_type_counts c ON c.type_id = t.edge_type_id
LEFT JOIN pdb_edge_payload p ON p.edge_id = t.edge_id;

COMMENT ON VIEW pdb_edges IS
'The graph''s edges: topology (pdb_edges_topology) joined to the sparse
payload (pdb_edge_payload) and the type catalog. Updatable: INSERT, UPDATE
and DELETE route through INSTEAD OF triggers to the two tables. ON CONFLICT,
FOR UPDATE and TRUNCATE are not available on a view; engine paths that need
them address pdb_edges_topology directly.';

-- ----------------------------------------------------------------------------
-- Writes through the view are queued per row and applied once per statement.
--
-- An INSTEAD OF trigger is row-level by rule, and the topology table's
-- maintenance (membership, delta journal, type and triple counts, change
-- tracking) is statement-level by design: applied row by row, every edge
-- would pay every statement trigger, and a bulk INSERT through the view
-- would cost a statement's trigger work per row.  So the three INSTEAD OF
-- triggers only resolve the row (id, type id, effective properties and
-- weight) and append it to a session buffer, and one AFTER STATEMENT
-- trigger on the view applies the buffer with set-based statements: the
-- topology table's triggers fire once per statement on the view, as for a
-- statement on the table itself.  RETURNING sees the resolved row.
--
-- A payload row exists iff the edge carries a property or a non-default
-- weight: the sparsity is the storage saving, and the flush is the only
-- writer that decides it.  Payload rows are written before topology rows
-- so the topology table's AFTER triggers can read them; the store accepts
-- a payload row whose edge this transaction creates later.
-- ----------------------------------------------------------------------------
-- The rows of a statement on the view, from its row triggers to its flush, in
-- this backend's memory (edge_view_buffer.c).  No SET search_path: a per-row
-- function, and they name no object.
CREATE OR REPLACE FUNCTION _pdb_edge_buf_add(
    op "char", old_edge_id BIGINT, edge_id BIGINT, from_node BIGINT, to_node BIGINT,
    edge_type_id SMALLINT, graph_id INTEGER, in_default BOOLEAN,
    properties JSONB, weight REAL)
RETURNS void
AS 'MODULE_PATHNAME', 'pdb_edge_buf_add'
LANGUAGE C VOLATILE;
CREATE OR REPLACE FUNCTION _pdb_edge_buf_kinds()
RETURNS INTEGER
AS 'MODULE_PATHNAME', 'pdb_edge_buf_kinds'
LANGUAGE C VOLATILE;
CREATE OR REPLACE FUNCTION _pdb_edge_buf_rows(
    OUT seq BIGINT, OUT op "char", OUT old_edge_id BIGINT, OUT edge_id BIGINT,
    OUT from_node BIGINT, OUT to_node BIGINT, OUT edge_type_id SMALLINT,
    OUT graph_id INTEGER, OUT in_default BOOLEAN, OUT properties JSONB, OUT weight REAL)
RETURNS SETOF record
AS 'MODULE_PATHNAME', 'pdb_edge_buf_rows'
LANGUAGE C VOLATILE ROWS 1;
CREATE OR REPLACE FUNCTION _pdb_edge_buf_clear()
RETURNS void
AS 'MODULE_PATHNAME', 'pdb_edge_buf_clear'
LANGUAGE C VOLATILE;

CREATE OR REPLACE FUNCTION _pdb_edges_view_insert()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_tid    SMALLINT;
    v_props  JSONB;
    v_weight REAL;
BEGIN
    IF NEW.edge_id IS NULL THEN
        -- The topology refuses a duplicate id at INSERT, and a writer that
        -- names no id expects a fresh one, not that refusal.
        NEW.edge_id := pdb_next_edge_id();
    END IF;
    v_tid := NEW.edge_type_id;
    IF v_tid IS NULL THEN
        IF NEW.edge_type IS NULL THEN
            RAISE EXCEPTION 'null value in column "edge_type" of relation "pdb_edges" violates not-null constraint'
                USING ERRCODE = 'not_null_violation';
        END IF;
        v_tid := pdb_edge_type_id(NEW.edge_type);
    ELSIF NEW.edge_type IS NULL THEN
        NEW.edge_type := _pdb_edge_type_name(v_tid);
    END IF;
    v_props  := COALESCE(NEW.properties, '{}'::jsonb);
    v_weight := CASE WHEN NEW.weight IS NULL OR NEW.weight = 1.0 THEN NULL ELSE NEW.weight END;
    PERFORM _pdb_edge_buf_add('I', NULL, NEW.edge_id, NEW.from_node, NEW.to_node, v_tid,
                              COALESCE(NEW.graph_id, 1), COALESCE(NEW.in_default, true),
                              v_props, v_weight);
    NEW.edge_type_id := v_tid;
    NEW.properties   := v_props;
    NEW.weight       := COALESCE(v_weight, 1.0::real);
    NEW.graph_id     := COALESCE(NEW.graph_id, 1);
    NEW.in_default   := COALESCE(NEW.in_default, true);
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION _pdb_edges_view_update()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_tid    SMALLINT;
    v_props  JSONB;
    v_weight REAL;
BEGIN
    IF NEW.edge_id IS DISTINCT FROM OLD.edge_id THEN
        RAISE EXCEPTION 'edge_id is immutable through pdb_edges (edge %)', OLD.edge_id
            USING ERRCODE = 'feature_not_supported',
                  HINT = 'Delete the edge and create it under the new id.';
    END IF;
    v_tid := COALESCE(NEW.edge_type_id, OLD.edge_type_id);
    IF NEW.edge_type IS DISTINCT FROM OLD.edge_type THEN
        IF NEW.edge_type IS NULL THEN
            RAISE EXCEPTION 'null value in column "edge_type" of relation "pdb_edges" violates not-null constraint'
                USING ERRCODE = 'not_null_violation';
        END IF;
        v_tid := pdb_edge_type_id(NEW.edge_type);
    END IF;
    v_props  := COALESCE(NEW.properties, '{}'::jsonb);
    v_weight := CASE WHEN NEW.weight IS NULL OR NEW.weight = 1.0 THEN NULL ELSE NEW.weight END;
    PERFORM _pdb_edge_buf_add('U', OLD.edge_id, NEW.edge_id, NEW.from_node, NEW.to_node, v_tid,
                              NEW.graph_id, NEW.in_default, v_props, v_weight);
    NEW.edge_type_id := v_tid;
    NEW.properties   := v_props;
    NEW.weight       := COALESCE(v_weight, 1.0::real);
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION _pdb_edges_view_delete()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM _pdb_edge_buf_add('D', OLD.edge_id, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL);
    RETURN OLD;
END $$;

-- The flush: one pass per operation, in the order the rows were queued
-- within each kind (INSERTs, then UPDATEs, then DELETEs; a single
-- statement is one kind).  Only the kinds the buffer holds run, as every
-- statement here fires the tables' statement triggers, whether or not it
-- touches a row: one INSERT cost nine statements.  The buffer is emptied
-- whatever a statement queued, so a nested view statement at this level can
-- never leave rows behind for its caller.
CREATE OR REPLACE FUNCTION _pdb_edges_view_flush()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_kinds INTEGER := _pdb_edge_buf_kinds();
BEGIN
    IF v_kinds = 0 THEN
        RETURN NULL;                    -- nothing queued
    END IF;

    -- INSERT: payload first, then topology (see above).
    IF v_kinds & 2 <> 0 THEN            -- an insert with a payload
        INSERT INTO pdb_edge_payload (edge_id, properties, weight)
        SELECT b.edge_id, b.properties, b.weight
          FROM _pdb_edge_buf_rows() b
         WHERE b.op = 'I' AND (b.properties <> '{}'::jsonb OR b.weight IS NOT NULL)
         ORDER BY b.seq;
    END IF;
    IF v_kinds & 1 <> 0 THEN            -- an insert
        INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id, graph_id, in_default)
        SELECT b.edge_id, b.from_node, b.to_node, b.edge_type_id, b.graph_id, b.in_default
          FROM _pdb_edge_buf_rows() b
         WHERE b.op = 'I'
         ORDER BY b.seq;
    END IF;

    IF v_kinds & 4 <> 0 THEN            -- an update
    -- UPDATE: lock the topology rows first, in id order.  The topology
    -- row is the lock object for the whole edge (Cypher MERGE locks it
    -- with FOR UPDATE before matching on properties), so a payload-only
    -- write must queue behind it or a MERGE could match against
    -- properties another transaction is replacing.  Then the topology
    -- row only when a topology column changed (no needless tuple
    -- version); the payload row created, replaced or removed as the
    -- effective properties and weight dictate.
    PERFORM 1 FROM pdb_edges_topology t
     WHERE t.edge_id IN (SELECT b.old_edge_id FROM _pdb_edge_buf_rows() b WHERE b.op = 'U')
     ORDER BY t.edge_id
       FOR UPDATE;
    UPDATE pdb_edges_topology t
       SET edge_id = b.edge_id, from_node = b.from_node, to_node = b.to_node,
           edge_type_id = b.edge_type_id, graph_id = b.graph_id, in_default = b.in_default
      FROM _pdb_edge_buf_rows() b
     WHERE b.op = 'U' AND t.edge_id = b.old_edge_id
       AND (t.edge_id <> b.edge_id OR t.from_node <> b.from_node OR t.to_node <> b.to_node
            OR t.edge_type_id <> b.edge_type_id OR t.graph_id <> b.graph_id
            OR t.in_default <> b.in_default);
    -- Under user isolation's user the payload row carries the creator_id,
    -- so emptied properties update the row (the guard keeps the creator)
    -- rather than deleting it.
    DELETE FROM pdb_edge_payload p
     USING _pdb_edge_buf_rows() b
     WHERE b.op = 'U' AND p.edge_id = b.edge_id
       AND b.properties = '{}'::jsonb AND b.weight IS NULL
       AND coalesce(current_setting('plexaridb.current_user_id', true), '') = '';
    -- UPDATE then INSERT, under the topology row lock above: the payload's
    -- access method has no speculative insertion for ON CONFLICT.
    UPDATE pdb_edge_payload p
       SET properties = b.properties, weight = b.weight
      FROM _pdb_edge_buf_rows() b
     WHERE b.op = 'U' AND p.edge_id = b.edge_id
       AND (b.properties <> '{}'::jsonb OR b.weight IS NOT NULL
            OR coalesce(current_setting('plexaridb.current_user_id', true), '') <> '')
       AND (p.properties IS DISTINCT FROM b.properties OR p.weight IS DISTINCT FROM b.weight);
    INSERT INTO pdb_edge_payload (edge_id, properties, weight)
    SELECT b.edge_id, b.properties, b.weight
      FROM _pdb_edge_buf_rows() b
     WHERE b.op = 'U' AND (b.properties <> '{}'::jsonb OR b.weight IS NOT NULL)
       AND NOT EXISTS (SELECT 1 FROM pdb_edge_payload p WHERE p.edge_id = b.edge_id);
    END IF;

    -- DELETE: the access method removes the payload row with its edge.
    IF v_kinds & 8 <> 0 THEN            -- a delete
        DELETE FROM pdb_edges_topology t
         WHERE t.edge_id IN (SELECT b.old_edge_id FROM _pdb_edge_buf_rows() b WHERE b.op = 'D');
    END IF;

    PERFORM _pdb_edge_buf_clear();
    RETURN NULL;
END $$;

DROP TRIGGER IF EXISTS pdb_edges_view_insert ON pdb_edges;
CREATE TRIGGER pdb_edges_view_insert
    INSTEAD OF INSERT ON pdb_edges
    FOR EACH ROW EXECUTE FUNCTION _pdb_edges_view_insert();
DROP TRIGGER IF EXISTS pdb_edges_view_update ON pdb_edges;
CREATE TRIGGER pdb_edges_view_update
    INSTEAD OF UPDATE ON pdb_edges
    FOR EACH ROW EXECUTE FUNCTION _pdb_edges_view_update();
DROP TRIGGER IF EXISTS pdb_edges_view_delete ON pdb_edges;
CREATE TRIGGER pdb_edges_view_delete
    INSTEAD OF DELETE ON pdb_edges
    FOR EACH ROW EXECUTE FUNCTION _pdb_edges_view_delete();
DROP TRIGGER IF EXISTS pdb_edges_view_flush ON pdb_edges;
CREATE TRIGGER pdb_edges_view_flush
    AFTER INSERT OR UPDATE OR DELETE ON pdb_edges
    FOR EACH STATEMENT EXECUTE FUNCTION _pdb_edges_view_flush();

-- Row helpers for the split edge tables' triggers, which see one table's
-- row and not the composite edge: the type name by id or by edge, and the
-- properties by edge ('{}' where there is no payload row).  STABLE, one
-- probe each.
CREATE OR REPLACE FUNCTION _pdb_edge_type_name(p_type_id SMALLINT)
RETURNS TEXT LANGUAGE sql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT edge_type FROM pdb_edge_type_counts WHERE type_id = p_type_id $$;

CREATE OR REPLACE FUNCTION _pdb_edge_type_name_of(p_edge_id BIGINT)
RETURNS TEXT LANGUAGE sql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT c.edge_type FROM pdb_edges_topology t
      JOIN pdb_edge_type_counts c ON c.type_id = t.edge_type_id
      WHERE t.edge_id = p_edge_id $$;

CREATE OR REPLACE FUNCTION _pdb_edge_props(p_edge_id BIGINT)
RETURNS JSONB LANGUAGE sql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT COALESCE((SELECT properties FROM pdb_edge_payload WHERE edge_id = p_edge_id), '{}'::jsonb) $$;

-- Undirected edge view: presents each edge in both directions for algorithms
-- that treat the graph as undirected (community detection, centrality, etc.)
-- Carries in_default so the membership builder can scope the view's
-- rows like the table's.
CREATE OR REPLACE VIEW pdb_edges_undirected WITH (security_invoker = true) AS
SELECT edge_id, from_node, to_node, edge_type, properties, weight, graph_id, in_default FROM pdb_edges
UNION ALL
SELECT edge_id, to_node AS from_node, from_node AS to_node, edge_type, properties, weight, graph_id, in_default FROM pdb_edges;

-- STATEMENT-level: split into ins/del/upd (transition tables require a
-- single-event trigger).  Each variant fires once per statement, nets its
-- change per type, and applies it with _pdb_edge_type_counts_apply.
--
-- A type's row survives at count zero: the id is the type's identity, not
-- a property of how many edges currently use it, and it is never freed
-- (the type catalog's "never reused, never renumbered" invariant).

-- Apply one statement's net change per type, as this transaction's own
-- delta rows (see pdb_edge_type_count_deltas).  Run by the definer
-- triggers, as the catalog's owner; withheld from PUBLIC.
CREATE OR REPLACE FUNCTION _pdb_edge_type_counts_apply(p_type_ids SMALLINT[], p_n BIGINT[])
RETURNS void
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_type_ids IS NULL THEN
        RETURN;
    END IF;
    INSERT INTO pdb_edge_type_count_deltas (type_id, xid, delta)
    SELECT u.type_id, pg_current_xact_id(), u.n
      FROM unnest(p_type_ids, p_n) AS u(type_id, n);
    PERFORM _pdb_count_deltas_note(cardinality(p_type_ids));
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_edge_type_counts_apply(SMALLINT[], BIGINT[]) FROM PUBLIC;

CREATE OR REPLACE FUNCTION _pdb_edge_type_counts_rows_ins()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
SET jit = off
AS $$
DECLARE
    v_ids SMALLINT[];
    v_n   BIGINT[];
BEGIN
    PERFORM _pdb_trigger_forwarded('_pdb_edge_type_counts_rows_ins');
    IF current_setting('plexaridb.skip_count_store', true) = 'on' THEN
        RETURN NULL;
    END IF;
    SELECT array_agg(d.type_id), array_agg(d.n) INTO v_ids, v_n
      FROM (SELECT edge_type_id AS type_id, count(*) AS n FROM new_rows GROUP BY 1) d
     WHERE d.n <> 0;
    PERFORM _pdb_edge_type_counts_apply(v_ids, v_n);
    RETURN NULL;
EXCEPTION
    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
    WHEN OTHERS THEN
        RAISE WARNING 'pdb_edge_type_counts_maintain_ins: %', SQLERRM;
        RETURN NULL;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_edge_type_counts_rows_ins() FROM PUBLIC;

-- The INSERT trigger's function (label_counts.c): a statement that
-- inserted one row writes its one delta row there, and an error doing so
-- fails the statement; every other statement goes to
-- _pdb_edge_type_counts_rows_ins.
CREATE OR REPLACE FUNCTION _pdb_edge_type_counts_maintain_ins() RETURNS trigger
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_edge_type_counts_maintain_ins' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION _pdb_edge_type_counts_maintain_ins() FROM PUBLIC;

CREATE OR REPLACE FUNCTION _pdb_edge_type_counts_maintain_del_rows()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
SET jit = off
AS $$
DECLARE
    v_ids SMALLINT[];
    v_n   BIGINT[];
BEGIN
    PERFORM _pdb_trigger_forwarded('_pdb_edge_type_counts_maintain_del_rows');
    IF current_setting('plexaridb.skip_count_store', true) = 'on' THEN
        RETURN NULL;
    END IF;
    SELECT array_agg(d.type_id), array_agg(d.n) INTO v_ids, v_n
      FROM (SELECT edge_type_id AS type_id, -count(*) AS n FROM old_rows GROUP BY 1) d
     WHERE d.n <> 0;
    PERFORM _pdb_edge_type_counts_apply(v_ids, v_n);
    RETURN NULL;
EXCEPTION
    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
    WHEN OTHERS THEN
        RAISE WARNING 'pdb_edge_type_counts_maintain_del: %', SQLERRM;
        RETURN NULL;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_edge_type_counts_maintain_del_rows() FROM PUBLIC;

-- The trigger's function: it checks where the trigger is attached and what
-- transition tables it names, then hands the call to _pdb_edge_type_counts_maintain_del_rows.
CREATE OR REPLACE FUNCTION _pdb_edge_type_counts_maintain_del() RETURNS trigger
AS 'MODULE_PATHNAME', 'pdb_definer_trigger' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION _pdb_edge_type_counts_maintain_del() FROM PUBLIC;

CREATE OR REPLACE FUNCTION _pdb_edge_type_counts_maintain_upd_rows()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
SET jit = off
AS $$
DECLARE
    v_ids SMALLINT[];
    v_n   BIGINT[];
BEGIN
    PERFORM _pdb_trigger_forwarded('_pdb_edge_type_counts_maintain_upd_rows');
    IF current_setting('plexaridb.skip_count_store', true) = 'on' THEN
        RETURN NULL;
    END IF;
    SELECT array_agg(d.type_id), array_agg(d.n) INTO v_ids, v_n
      FROM (SELECT type_id, sum(n) AS n FROM (SELECT edge_type_id AS type_id, -1 AS n FROM old_rows
                    UNION ALL SELECT edge_type_id, 1 FROM new_rows) u GROUP BY 1) d
     WHERE d.n <> 0;
    PERFORM _pdb_edge_type_counts_apply(v_ids, v_n);
    RETURN NULL;
EXCEPTION
    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
    WHEN OTHERS THEN
        RAISE WARNING 'pdb_edge_type_counts_maintain_upd: %', SQLERRM;
        RETURN NULL;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_edge_type_counts_maintain_upd_rows() FROM PUBLIC;

-- The trigger's function: it checks where the trigger is attached and what
-- transition tables it names, then hands the call to _pdb_edge_type_counts_maintain_upd_rows.
CREATE OR REPLACE FUNCTION _pdb_edge_type_counts_maintain_upd() RETURNS trigger
AS 'MODULE_PATHNAME', 'pdb_definer_trigger' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION _pdb_edge_type_counts_maintain_upd() FROM PUBLIC;

DROP TRIGGER IF EXISTS pdb_edge_type_counts_ins ON pdb_edges_topology;
DROP TRIGGER IF EXISTS pdb_edge_type_counts_del ON pdb_edges_topology;
DROP TRIGGER IF EXISTS pdb_edge_type_counts_upd ON pdb_edges_topology;
CREATE TRIGGER pdb_edge_type_counts_ins
    AFTER INSERT ON pdb_edges_topology
    REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT
    EXECUTE FUNCTION _pdb_edge_type_counts_maintain_ins();
CREATE TRIGGER pdb_edge_type_counts_del
    AFTER DELETE ON pdb_edges_topology
    REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT
    EXECUTE FUNCTION _pdb_edge_type_counts_maintain_del();
CREATE TRIGGER pdb_edge_type_counts_upd
    AFTER UPDATE ON pdb_edges_topology
    REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows
    FOR EACH STATEMENT
    EXECUTE FUNCTION _pdb_edge_type_counts_maintain_upd();

-- ----------------------------------------------------------------------------
-- Triple counts: per (src_label, rel_type, dst_label) edge counts.
--
-- Maintained by statement triggers on pdb_edges_topology.  For each
-- written edge the trigger looks up the labels of both endpoints and counts
-- one change per (src_label × dst_label) pair; each statement appends its
-- net change per triple as delta rows (pdb_triple_count_deltas).
--
-- Known limitation: a label change on a high-degree node (SET n:X REMOVE
-- n:Y) does NOT cascade-update triple counts for the node's edges.  This
-- is by design — cascading would require iterating all incident edges
-- inside the node trigger, which can be O(degree) and unbounded.  Drift
-- on label-changing workloads is recovered via pdb_count_store_rebuild().
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS pdb_triple_count_base (
    src_label  TEXT NOT NULL,
    rel_type   TEXT NOT NULL,
    dst_label  TEXT NOT NULL,
    count      BIGINT NOT NULL DEFAULT 0
        CHECK (count >= 0),
    PRIMARY KEY (src_label, rel_type, dst_label)
);

-- Every writer's deltas, as for the edge-type counts
-- (pdb_edge_type_count_deltas): rows of its own, never an update of a row
-- another writer shares, appended by each statement.  The view and
-- pdb_count_store_compact(), which folds them, read every row, so no key or
-- index.
CREATE TABLE IF NOT EXISTS pdb_triple_count_deltas (
    src_label  TEXT NOT NULL,
    rel_type   TEXT NOT NULL,
    dst_label  TEXT NOT NULL,
    xid        xid8 NOT NULL,
    delta      BIGINT NOT NULL
);
ALTER TABLE pdb_triple_count_deltas
    DROP CONSTRAINT IF EXISTS pdb_triple_count_deltas_pkey;

CREATE OR REPLACE VIEW pdb_triple_counts AS
SELECT u.src_label, u.rel_type, u.dst_label, sum(u.count)::bigint AS count
  FROM (SELECT b.src_label, b.rel_type, b.dst_label, b.count FROM pdb_triple_count_base b
        UNION ALL
        SELECT d.src_label, d.rel_type, d.dst_label, d.delta FROM pdb_triple_count_deltas d) u
 GROUP BY u.src_label, u.rel_type, u.dst_label
HAVING sum(u.count) > 0;

COMMENT ON VIEW pdb_triple_counts IS
'Edges per (source label, relationship type, target label): the base plus
the writers'' deltas the reader sees.';

-- Apply one statement's net change per triple, as this transaction's own
-- delta rows.  Run by the definer triggers, as the owner; withheld from
-- PUBLIC.
CREATE OR REPLACE FUNCTION _pdb_triple_counts_apply(
    p_src TEXT[], p_rel TEXT[], p_dst TEXT[], p_n BIGINT[])
RETURNS void
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_src IS NULL THEN
        RETURN;
    END IF;
    INSERT INTO pdb_triple_count_deltas (src_label, rel_type, dst_label, xid, delta)
    SELECT u.src_label, u.rel_type, u.dst_label, pg_current_xact_id(), u.n
      FROM unnest(p_src, p_rel, p_dst, p_n) AS u(src_label, rel_type, dst_label, n);
    PERFORM _pdb_count_deltas_note(cardinality(p_src));
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_triple_counts_apply(TEXT[], TEXT[], TEXT[], BIGINT[]) FROM PUBLIC;

-- STATEMENT-level: split into ins/del/upd.  Each variant reads both
-- endpoints of every row of the transition table (an index probe each),
-- groups the rows by their type and their endpoints' label arrays -- a
-- statement's rows fall into a handful of label pairs -- and only then
-- expands each group's labels, distinct and non-null, into its triples: a
-- row counts once for each (source label, type, target label) its
-- endpoints' labels make, and a row whose endpoint is gone or has no
-- label counts for none.  The net change per triple goes to
-- _pdb_triple_counts_apply.  Grouping first leaves one join of the rows
-- and no per-node set of labels to build, sort and join back.
--
-- jit=off: the inflated rowcount estimate (PG can't see new_rows is
-- usually small) triggers JIT compilation whose fixed setup cost
-- dominates a query that otherwise runs in microseconds.  Disabling JIT
-- removes that overhead for the small bulk-INSERT statements typical of
-- Cypher CREATE/MERGE.
--
-- enable_seqscan=off: the same estimate (a key probe on a table of the
-- access method is priced at 1/200 of it) can turn the endpoint joins
-- into a scan of the whole node table once per statement, the plan the
-- edge-scope trigger guards against the same way; every join here has an
-- index path, so the pin only forbids that choice.  The labels are
-- unnested in place, as _pdb_extract_node_labels reads them (distinct,
-- non-null): the helper's SET clause keeps it from inlining, and a call
-- per endpoint would dominate the trigger's cost.
CREATE OR REPLACE FUNCTION _pdb_triple_counts_rows_ins()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
SET jit = off
SET enable_seqscan = off
AS $$
DECLARE
    v_src TEXT[];
    v_rel TEXT[];
    v_dst TEXT[];
    v_n   BIGINT[];
BEGIN
    PERFORM _pdb_trigger_forwarded('_pdb_triple_counts_rows_ins');
    IF current_setting('plexaridb.skip_count_store', true) = 'on' THEN
        RETURN NULL;
    END IF;
    -- The rows by their endpoints' labels, then the triples (above).
    WITH g AS MATERIALIZED (
        SELECT e.edge_type_id, s.node_labels AS sl, d.node_labels AS dl, COUNT(*) AS n
          FROM new_rows e
          JOIN pdb_nodes s ON s.node_id = e.from_node
          JOIN pdb_nodes d ON d.node_id = e.to_node
         GROUP BY e.edge_type_id, s.node_labels, d.node_labels
    )
    SELECT array_agg(x.src_label), array_agg(x.rel_type),
           array_agg(x.dst_label), array_agg(x.n)
      INTO v_src, v_rel, v_dst, v_n
      FROM (SELECT a.src_label, tc.edge_type AS rel_type, b.dst_label, sum(g.n)::bigint AS n
              FROM g
              JOIN pdb_edge_types tc ON tc.type_id = g.edge_type_id,
                   LATERAL (SELECT DISTINCT l FROM pg_catalog.unnest(g.sl) l
                             WHERE l IS NOT NULL) a(src_label),
                   LATERAL (SELECT DISTINCT l FROM pg_catalog.unnest(g.dl) l
                             WHERE l IS NOT NULL) b(dst_label)
             GROUP BY a.src_label, tc.edge_type, b.dst_label) x;
    PERFORM _pdb_triple_counts_apply(v_src, v_rel, v_dst, v_n);
    RETURN NULL;
EXCEPTION
    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
    WHEN OTHERS THEN
        RAISE WARNING 'pdb_triple_counts_maintain_ins: %', SQLERRM;
        RETURN NULL;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_triple_counts_rows_ins() FROM PUBLIC;

-- The INSERT trigger's function (label_counts.c): a statement that
-- inserted one row writes that row's triples there, by the rule above, and
-- an error doing so fails the statement; every other statement goes to
-- _pdb_triple_counts_rows_ins.
CREATE OR REPLACE FUNCTION _pdb_triple_counts_maintain_ins() RETURNS trigger
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_triple_counts_maintain_ins' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION _pdb_triple_counts_maintain_ins() FROM PUBLIC;

CREATE OR REPLACE FUNCTION _pdb_triple_counts_maintain_del_rows()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
SET jit = off
SET enable_seqscan = off
AS $$
DECLARE
    v_src TEXT[];
    v_rel TEXT[];
    v_dst TEXT[];
    v_n   BIGINT[];
BEGIN
    PERFORM _pdb_trigger_forwarded('_pdb_triple_counts_maintain_del_rows');
    IF current_setting('plexaridb.skip_count_store', true) = 'on' THEN
        RETURN NULL;
    END IF;
    -- As the INS path, over old_rows, subtracted.
    WITH g AS MATERIALIZED (
        SELECT e.edge_type_id, s.node_labels AS sl, d.node_labels AS dl, COUNT(*) AS n
          FROM old_rows e
          JOIN pdb_nodes s ON s.node_id = e.from_node
          JOIN pdb_nodes d ON d.node_id = e.to_node
         GROUP BY e.edge_type_id, s.node_labels, d.node_labels
    )
    SELECT array_agg(x.src_label), array_agg(x.rel_type),
           array_agg(x.dst_label), array_agg(-x.n)
      INTO v_src, v_rel, v_dst, v_n
      FROM (SELECT a.src_label, tc.edge_type AS rel_type, b.dst_label, sum(g.n)::bigint AS n
              FROM g
              JOIN pdb_edge_types tc ON tc.type_id = g.edge_type_id,
                   LATERAL (SELECT DISTINCT l FROM pg_catalog.unnest(g.sl) l
                             WHERE l IS NOT NULL) a(src_label),
                   LATERAL (SELECT DISTINCT l FROM pg_catalog.unnest(g.dl) l
                             WHERE l IS NOT NULL) b(dst_label)
             GROUP BY a.src_label, tc.edge_type, b.dst_label) x;
    PERFORM _pdb_triple_counts_apply(v_src, v_rel, v_dst, v_n);
    RETURN NULL;
EXCEPTION
    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
    WHEN OTHERS THEN
        RAISE WARNING 'pdb_triple_counts_maintain_del: %', SQLERRM;
        RETURN NULL;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_triple_counts_maintain_del_rows() FROM PUBLIC;

-- The trigger's function: it checks where the trigger is attached and what
-- transition tables it names, then hands the call to _pdb_triple_counts_maintain_del_rows.
CREATE OR REPLACE FUNCTION _pdb_triple_counts_maintain_del() RETURNS trigger
AS 'MODULE_PATHNAME', 'pdb_definer_trigger' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION _pdb_triple_counts_maintain_del() FROM PUBLIC;

CREATE OR REPLACE FUNCTION _pdb_triple_counts_maintain_upd_rows()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
SET jit = off
SET enable_seqscan = off
AS $$
DECLARE
    v_src TEXT[];
    v_rel TEXT[];
    v_dst TEXT[];
    v_n   BIGINT[];
BEGIN
    PERFORM _pdb_trigger_forwarded('_pdb_triple_counts_maintain_upd_rows');
    IF current_setting('plexaridb.skip_count_store', true) = 'on' THEN
        RETURN NULL;
    END IF;
    -- Subtract OLD triples
    -- As the INS path, over old_rows, subtracted.
    WITH g AS MATERIALIZED (
        SELECT e.edge_type_id, s.node_labels AS sl, d.node_labels AS dl, COUNT(*) AS n
          FROM old_rows e
          JOIN pdb_nodes s ON s.node_id = e.from_node
          JOIN pdb_nodes d ON d.node_id = e.to_node
         GROUP BY e.edge_type_id, s.node_labels, d.node_labels
    )
    SELECT array_agg(x.src_label), array_agg(x.rel_type),
           array_agg(x.dst_label), array_agg(-x.n)
      INTO v_src, v_rel, v_dst, v_n
      FROM (SELECT a.src_label, tc.edge_type AS rel_type, b.dst_label, sum(g.n)::bigint AS n
              FROM g
              JOIN pdb_edge_types tc ON tc.type_id = g.edge_type_id,
                   LATERAL (SELECT DISTINCT l FROM pg_catalog.unnest(g.sl) l
                             WHERE l IS NOT NULL) a(src_label),
                   LATERAL (SELECT DISTINCT l FROM pg_catalog.unnest(g.dl) l
                             WHERE l IS NOT NULL) b(dst_label)
             GROUP BY a.src_label, tc.edge_type, b.dst_label) x;
    PERFORM _pdb_triple_counts_apply(v_src, v_rel, v_dst, v_n);
    -- Add NEW triples
    -- The rows by their endpoints' labels, then the triples (above).
    WITH g AS MATERIALIZED (
        SELECT e.edge_type_id, s.node_labels AS sl, d.node_labels AS dl, COUNT(*) AS n
          FROM new_rows e
          JOIN pdb_nodes s ON s.node_id = e.from_node
          JOIN pdb_nodes d ON d.node_id = e.to_node
         GROUP BY e.edge_type_id, s.node_labels, d.node_labels
    )
    SELECT array_agg(x.src_label), array_agg(x.rel_type),
           array_agg(x.dst_label), array_agg(x.n)
      INTO v_src, v_rel, v_dst, v_n
      FROM (SELECT a.src_label, tc.edge_type AS rel_type, b.dst_label, sum(g.n)::bigint AS n
              FROM g
              JOIN pdb_edge_types tc ON tc.type_id = g.edge_type_id,
                   LATERAL (SELECT DISTINCT l FROM pg_catalog.unnest(g.sl) l
                             WHERE l IS NOT NULL) a(src_label),
                   LATERAL (SELECT DISTINCT l FROM pg_catalog.unnest(g.dl) l
                             WHERE l IS NOT NULL) b(dst_label)
             GROUP BY a.src_label, tc.edge_type, b.dst_label) x;
    PERFORM _pdb_triple_counts_apply(v_src, v_rel, v_dst, v_n);
    RETURN NULL;
EXCEPTION
    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
    WHEN OTHERS THEN
        RAISE WARNING 'pdb_triple_counts_maintain_upd: %', SQLERRM;
        RETURN NULL;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_triple_counts_maintain_upd_rows() FROM PUBLIC;

-- The trigger's function: it checks where the trigger is attached and what
-- transition tables it names, then hands the call to _pdb_triple_counts_maintain_upd_rows.
CREATE OR REPLACE FUNCTION _pdb_triple_counts_maintain_upd() RETURNS trigger
AS 'MODULE_PATHNAME', 'pdb_definer_trigger' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION _pdb_triple_counts_maintain_upd() FROM PUBLIC;

DROP TRIGGER IF EXISTS pdb_triple_counts_ins ON pdb_edges_topology;
DROP TRIGGER IF EXISTS pdb_triple_counts_del ON pdb_edges_topology;
DROP TRIGGER IF EXISTS pdb_triple_counts_upd ON pdb_edges_topology;
CREATE TRIGGER pdb_triple_counts_ins
    AFTER INSERT ON pdb_edges_topology
    REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT
    EXECUTE FUNCTION _pdb_triple_counts_maintain_ins();
CREATE TRIGGER pdb_triple_counts_del
    AFTER DELETE ON pdb_edges_topology
    REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT
    EXECUTE FUNCTION _pdb_triple_counts_maintain_del();
CREATE TRIGGER pdb_triple_counts_upd
    AFTER UPDATE ON pdb_edges_topology
    REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows
    FOR EACH STATEMENT
    EXECUTE FUNCTION _pdb_triple_counts_maintain_upd();

-- Reset on TRUNCATE.  The label junction and the count tables are kept
-- current by INSERT, UPDATE and DELETE triggers, which TRUNCATE does not
-- fire, and no foreign key reaches them for a CASCADE to follow.  Without
-- this they would keep describing rows that are gone: a node inserted
-- later under an old id would inherit the old node's labels in MATCH, and
-- the schema procedure would list labels and triples that no longer exist.
-- A truncate of pdb_nodes empties the junction and the label counts.  It
-- empties the store, edges included (the topology's truncate is refused
-- without it; graph_store_truncate_trigger), so after either trigger there
-- is no edge left to count: the triple counts empty and the edge-type counts
-- go to zero, keeping their rows, which are the type catalog the pdb_edges
-- view resolves names through.  It ignores the count store's bypass, because
-- clearing is always correct.
CREATE OR REPLACE FUNCTION _pdb_derived_truncate_reset()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF TG_TABLE_NAME = 'pdb_nodes' THEN
        PERFORM _pdb_label_counts_stage_reset();
        -- The truncate holds pdb_nodes exclusively: no writer is between
        -- its node write and its commit, and every delta describes rows
        -- that are gone.
        DELETE FROM pdb_label_count_deltas;
        DELETE FROM pdb_label_count_base;
    END IF;
    DELETE FROM pdb_triple_count_deltas;
    DELETE FROM pdb_triple_count_base;
    DELETE FROM pdb_edge_type_count_deltas;
    UPDATE pdb_edge_types SET count = 0 WHERE count <> 0;
    RETURN NULL;
END $$;

DROP TRIGGER IF EXISTS pdb_node_derived_truncate ON pdb_nodes;
CREATE TRIGGER pdb_node_derived_truncate
    AFTER TRUNCATE ON pdb_nodes
    FOR EACH STATEMENT EXECUTE FUNCTION _pdb_derived_truncate_reset();
CREATE OR REPLACE FUNCTION _pdb_node_unique_keys_truncate() RETURNS trigger
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM pdb_node_unique_keys;
    RETURN NULL;
END $$;
DROP TRIGGER IF EXISTS pdb_node_unique_keys_truncate ON pdb_nodes;
CREATE TRIGGER pdb_node_unique_keys_truncate
    AFTER TRUNCATE ON pdb_nodes
    FOR EACH STATEMENT EXECUTE FUNCTION _pdb_node_unique_keys_truncate();
DROP TRIGGER IF EXISTS pdb_edge_derived_truncate ON pdb_edges_topology;
CREATE TRIGGER pdb_edge_derived_truncate
    AFTER TRUNCATE ON pdb_edges_topology
    FOR EACH STATEMENT EXECUTE FUNCTION _pdb_derived_truncate_reset();

-- Bootstrap / rebuild: recomputes the three count tables and the node
-- full-text documents from scratch, from the store's sections when the
-- store is fresh and from full scans of the tables otherwise.  Idempotent —
-- safe to run any time to fix drift (e.g. after a bulk load done with
-- skip_count_store=on, or after label-change workloads where triple counts
-- can drift).
CREATE OR REPLACE FUNCTION pdb_count_store_rebuild()
RETURNS TABLE(scope TEXT, rows BIGINT)
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    n_labels  BIGINT;
    n_fts     BIGINT;
    n_etypes  BIGINT;
    n_triples BIGINT;
    et        TEXT;
    et_id     SMALLINT;
BEGIN
    -- Node full-text documents share the bypass and its consequence: a
    -- bulk load skips them, so they are rebuilt here too.
    n_fts := pdb_node_fulltext_rebuild();

    -- Store-backed tables with a fresh store: the store's sections already
    -- hold every figure the scans below compute -- the label-keyed
    -- section's entry counts, the edge-type tally, and the triples from one
    -- walk of the forward entries -- so they are read from there.  Fresh
    -- means no delta entry, no fold segment pending and no staged write of
    -- this transaction, so the base is the tables' whole content and the
    -- figures are exact.  The
    -- edge-type catalog joins the store's tally by name (the store's type
    -- ids are its own); a registered type the store carries no edge for
    -- keeps its row at count 0.
    IF _pdb_rel_is_store_backed('pdb_nodes')
       AND _pdb_rel_is_store_backed('pdb_edges_topology')
       AND pdb_store_fresh_for_tallies() THEN
        PERFORM _pdb_label_counts_stage_reset();
        -- The truth and the deltas it replaces in one statement, under one
        -- snapshot: a delta committed after it stays.
        DELETE FROM pdb_label_count_base;
        WITH dd AS (DELETE FROM pdb_label_count_deltas RETURNING 1)
        INSERT INTO pdb_label_count_base AS b (label, count)
        SELECT s.label, s.count FROM pdb_store_label_counts() s
         WHERE s.count > 0
        ON CONFLICT (label) DO UPDATE SET count = EXCLUDED.count;
        GET DIAGNOSTICS n_labels = ROW_COUNT;

        WITH dd AS (DELETE FROM pdb_edge_type_count_deltas RETURNING 1)
        UPDATE pdb_edge_types c
           SET count = COALESCE(s.n, 0)
          FROM (SELECT c2.type_id, t.count AS n
                  FROM pdb_edge_types c2
                  LEFT JOIN pdb_store_edge_type_counts() t
                         ON t.edge_type = c2.edge_type) s
         WHERE s.type_id = c.type_id
           AND c.count IS DISTINCT FROM COALESCE(s.n, 0);
        SELECT count(*) INTO n_etypes FROM pdb_edge_type_counts WHERE count > 0;

        DELETE FROM pdb_triple_count_base;
        WITH dd AS (DELETE FROM pdb_triple_count_deltas RETURNING 1)
        INSERT INTO pdb_triple_count_base (src_label, rel_type, dst_label, count)
        SELECT t.src_label, t.rel_type, t.dst_label, t.count
          FROM pdb_store_triple_counts() t
          JOIN pdb_edge_types c ON c.edge_type = t.rel_type
         WHERE t.count > 0;
        SELECT count(*) INTO n_triples FROM pdb_triple_counts;

        RETURN QUERY VALUES
            ('labels',        n_labels),
            ('node_fulltext', n_fts),
            ('edge_types',    n_etypes),
            ('triples',       n_triples);
        RETURN;
    END IF;

    -- Labels.  The recount includes this transaction's own rows, so the
    -- deltas its triggers staged so far are not applied on top.
    PERFORM _pdb_label_counts_stage_reset();
    -- The recount and the deltas it replaces in one statement, under one
    -- snapshot: a delta committed after it stays.
    DELETE FROM pdb_label_count_base;
    WITH dd AS (DELETE FROM pdb_label_count_deltas RETURNING 1)
    INSERT INTO pdb_label_count_base AS b (label, count)
    SELECT lbl, count(*)
      FROM pdb_nodes,
           LATERAL _pdb_extract_node_labels(pdb_nodes.node_labels) lbl
      GROUP BY lbl
    ON CONFLICT (label) DO UPDATE SET count = EXCLUDED.count;
    GET DIAGNOSTICS n_labels = ROW_COUNT;

    -- Edge types.  pdb_edge_type_counts is the type catalog (its ids are
    -- what pdb_edges_topology.edge_type_id points at), so a rebuild never
    -- deletes a row: it recounts every registered type in place.  Types
    -- with no edges keep their id at count 0.
    WITH dd AS (DELETE FROM pdb_edge_type_count_deltas RETURNING 1)
    UPDATE pdb_edge_types c
       SET count = COALESCE(s.n, 0)
      FROM (SELECT c2.type_id,
                   (SELECT count(*) FROM pdb_edges_topology t
                     WHERE t.edge_type_id = c2.type_id) AS n
              FROM pdb_edge_types c2) s
     WHERE s.type_id = c.type_id
       AND c.count IS DISTINCT FROM COALESCE(s.n, 0);
    SELECT count(*) INTO n_etypes FROM pdb_edge_type_counts WHERE count > 0;

    -- Triples: src_label × rel_type × dst_label.  This is the expensive
    -- one — joins pdb_edges to both endpoints, expands by label set, and
    -- groups.  On very large graphs this can take minutes; that cost is left
    -- as the rebuild cost rather than something the trigger does
    -- per-statement.
    -- Triples: rebuild per edge_type to keep memory bounded.  Each pass
    -- scans one type's edges and joins each to two pdb_nodes lookups, so
    -- the aggregate holds one type's triples at a time; one pass over all
    -- types would materialize the full set before aggregating it.
    --
    -- Uses each endpoint's first label rather than LATERAL-expanding
    -- node_labels: for the dominant single-label case it is exactly what
    -- the trigger counts, and a node with no label is in no triple, as no
    -- label scan finds it.  Multi-label nodes are tracked under their first
    -- label only at rebuild time; the live trigger uses
    -- _pdb_extract_node_labels for full fidelity.  The recount runs per
    -- type, one statement each, so a writer committing during it can be
    -- counted twice or not at all; a rebuild beside writers is drift
    -- repair, as the first-label rule is.
    DELETE FROM pdb_triple_count_deltas;
    DELETE FROM pdb_triple_count_base;
    FOR et, et_id IN SELECT edge_type, type_id FROM pdb_edge_types
                     WHERE count > 0 ORDER BY edge_type
    LOOP
        INSERT INTO pdb_triple_count_base (src_label, rel_type,
                                        dst_label, count)
        SELECT src.node_labels[1], et, dst.node_labels[1], count(*)
          FROM pdb_edges_topology e
          JOIN pdb_nodes src ON src.node_id = e.from_node
          JOIN pdb_nodes dst ON dst.node_id = e.to_node
          WHERE e.edge_type_id = et_id
            AND src.node_labels[1] IS NOT NULL
            AND dst.node_labels[1] IS NOT NULL
          GROUP BY src.node_labels[1], dst.node_labels[1];
    END LOOP;
    SELECT count(*) INTO n_triples FROM pdb_triple_counts;

    RETURN QUERY VALUES
        ('labels',      n_labels),
        ('node_fulltext', n_fts),
        ('edge_types',  n_etypes),
        ('triples',     n_triples);
END $$;

-- ==============================================================================
-- Property promotion
-- ==============================================================================
-- A read that needs one small scalar from each of many wide rows (a
-- message's creationDate, beside the message body in properties)
-- pays for REACHING THE ROW, not for parsing the JSONB.  Promotion answers
-- that on a heap node table: the scalar as a generated column of pdb_nodes,
-- with a covering index, so the read is an index-only scan that never
-- reaches the row.
--
-- pdb_nodes is on the graph access method, which holds exactly the node
-- table's columns and cannot build an index, so pdb_promote_property
-- refuses and names the store's form of the same answer: a typed column of
-- the node type (pdb_store_register_node_column), read without the JSONB.
-- The registry stays empty and pdb_demote_property finds nothing to undo;
-- the safe casts below stay.
--
-- WHICH properties get that treatment is workload-specific and therefore
-- the operator's call, not the schema's.  A fixed set would bake one
-- benchmark's access pattern into the shipped product.
-- ==============================================================================

-- pdb_safe_cast_* -- cast that yields NULL instead of raising.
--
-- This is the load-bearing part of the design, not a convenience.  The
-- obvious form, GENERATED ALWAYS AS ((properties->>'k')::bigint), REJECTS
-- VALID WRITES:
--
--     INSERT ... '{"creationDate":"not-a-number"}'
--     ERROR:  invalid input syntax for type bigint
--
-- properties is schemaless jsonb.  Nothing constrains creationDate to be
-- numeric, so a direct cast would retroactively constrain every future write
-- of every node carrying that key -- including unrelated node types that
-- reuse the key name for something else.  An operator promoting a property
-- to make READS faster would silently change which WRITES succeed.
--
-- A generated column's expression must be IMMUTABLE, so the exception
-- handler cannot be inline; it has to live in a function.
--
-- PARALLEL UNSAFE.  An EXCEPTION block starts a subtransaction, and parallel
-- mode refuses one:
--
--     ERROR:  cannot start subtransactions during a parallel operation
--     CONTEXT: PL/pgSQL function pdb_safe_cast_bigint(text) ... parallel worker
--
-- Marked SAFE, the planner can hand it to a worker, which fails at runtime.
-- This only appears on a table large enough for the planner to choose a
-- parallel plan: a small regression test table never goes parallel on its
-- own, and needs that plan forced.
-- RESTRICTED keeps it out of workers but not out of parallel mode: the leader
-- runs in it whenever the plan has a Gather, and refuses the subtransaction
-- there (plexaridb_promoted_properties forces that plan).  PostgreSQL
-- documents a function with an EXCEPTION block as PARALLEL UNSAFE.  A
-- generated column's expression is safe either way (evaluation on write is
-- not parallel); a parallel scan that calls the cast is what fails.
--
-- The accepted trade: a present-but-unparseable value casts to NULL, so it
-- is invisible to a column or index built on the cast, while the JSONB path
-- still returns its raw text.  The alternative is worse: a read
-- optimisation that changes which writes succeed is not a read
-- optimisation.
CREATE OR REPLACE FUNCTION pdb_safe_cast_bigint(v TEXT)
RETURNS BIGINT
LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL UNSAFE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN v::bigint;
EXCEPTION
    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
    WHEN others THEN
    RETURN NULL;
END $$;

-- Registry of promoted properties.  One row per promotion, so
-- pdb_promoted_properties() can report the storage cost that
-- pdb_promote_property incurred rather than leaving it to be inferred.
CREATE TABLE IF NOT EXISTS pdb_promoted_properties (
    label        TEXT NOT NULL,
    property_key TEXT NOT NULL,
    column_name  TEXT NOT NULL UNIQUE,
    index_name   TEXT NOT NULL,
    value_type   TEXT NOT NULL,
    promoted_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (label, property_key)
);

-- pdb_promote_property -- always refuses.  Promotion would add a generated
-- column to pdb_nodes for a hot scalar property, with a covering index for
-- an index-only scan, but pdb_nodes is on the graph access method, which
-- holds exactly the node table's columns and cannot build an index.  A hot
-- property is registered as a typed column of its type instead
-- (pdb_store_register_node_column), which the store holds per type and
-- reads without the JSONB.
CREATE OR REPLACE FUNCTION pdb_promote_property(
    p_label TEXT,
    p_key   TEXT,
    p_type  TEXT DEFAULT 'bigint'
) RETURNS TABLE(column_name TEXT, index_name TEXT, rows_not_castable BIGINT)
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RAISE EXCEPTION 'pdb_promote_property: pdb_nodes cannot take a promoted column'
        USING ERRCODE = 'feature_not_supported',
              DETAIL = 'pdb_nodes is on the graph access method, which holds exactly the node table''s columns and cannot build an index.',
              HINT = 'Register the property as a typed column of its type with pdb_store_register_node_column().';
END $$;

-- pdb_demote_property -- drop a promoted property's column and index and
-- its registry row; false when the registry holds no such promotion, which
-- is always the case while pdb_promote_property refuses.  The JSONB path
-- keeps working, so undoing a promotion touches no data.
CREATE OR REPLACE FUNCTION pdb_demote_property(p_label TEXT, p_key TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v RECORD;
BEGIN
    SELECT * INTO v FROM pdb_promoted_properties
     WHERE label = p_label AND property_key = p_key;
    IF NOT FOUND THEN
        RETURN false;
    END IF;

    EXECUTE format('DROP INDEX IF EXISTS %I', v.index_name);
    EXECUTE format('ALTER TABLE pdb_nodes DROP COLUMN IF EXISTS %I', v.column_name);
    DELETE FROM pdb_promoted_properties
     WHERE label = p_label AND property_key = p_key;
    RETURN true;
END $$;

-- pdb_promoted_properties_info -- what is promoted and what it costs.
-- The storage trade (an index per promoted property, sized by the table,
-- before write amplification) should be visible rather than inferred.
CREATE OR REPLACE FUNCTION pdb_promoted_properties_info()
RETURNS TABLE(label TEXT, property_key TEXT, column_name TEXT,
              value_type TEXT, index_size TEXT, promoted_at TIMESTAMPTZ)
LANGUAGE sql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT p.label, p.property_key, p.column_name, p.value_type,
           pg_size_pretty(COALESCE(pg_relation_size(c.oid), 0)),
           p.promoted_at
    FROM pdb_promoted_properties p
    LEFT JOIN pg_class c ON c.relname = p.index_name
    ORDER BY p.label, p.property_key
$$;

-- ==============================================================================
-- pdb_graph_am — the CSR-native table access method
-- ==============================================================================
-- pdb_graph_idx — CSR-backed index access method
-- ==============================================================================
-- WHY THIS EXISTS.  A TABLE access method cannot make adjacency indexes
-- redundant: scan_begin receives nkeys = 0 because PostgreSQL evaluates
-- quals above the access method.  An index access method IS told what is
-- being asked -- amrescan receives the ScanKeys scan_begin never sees.
-- Most edge indexes are adjacency-shaped, and the CSR already answers that
-- question in O(log n) + O(degree) with no B-tree copy of the data.
--
-- The index stores nothing: every probe resolves through the store at scan
-- time.  On a pdb_graph_am table a key names an adjacency run (from_node,
-- to_node), a row by id (edge_id, node_id) or a label containment
-- (node_labels); on a heap table it emits the heap TIDs the store records,
-- and only while the store is fresh for that heap.  The core tables'
-- pdb_graph_idx indexes come from sql/indexes.toml, spliced below the
-- operator classes.
-- ==============================================================================
CREATE OR REPLACE FUNCTION pdb_graph_idx_handler(internal)
RETURNS index_am_handler
AS 'MODULE_PATHNAME', 'pdb_graph_idx_handler'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_graph_idx_handler(internal) IS
'Handler for pdb_graph_idx, a CSR-backed index access method.  amrescan
resolves the ScanKey to a CSR adjacency run.  On pdb_graph_am tables
amgettuple emits two-tier TIDs the table AM resolves.  On heap tables it
emits the real heap TIDs the store carries, and availability is
costing: while the store is unmapped, built for another file, or has
pending changes, amcostestimate returns disable_cost, so the planner
routes around it.';

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_am WHERE amname = 'pdb_graph_idx') THEN
        CREATE ACCESS METHOD pdb_graph_idx
            TYPE INDEX HANDLER pdb_graph_idx_handler;
    END IF;
END $$;

-- An operator class is REQUIRED before any index can be created, and this is
-- not obvious from amapi.h: CREATE INDEX fails with "data type bigint has no
-- default operator class" before it ever reaches ambuild.
--
-- Strategy 1 is equality.  The adjacency question -- "edges from node N" --
-- is an equality probe on the leading column; a CSR cannot answer range or
-- ordering queries, which is why amcanorder is false.  Strategy 2 is array
-- containment, the label class below; amstrategies = 2 in the handler.
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_opclass c JOIN pg_am a ON a.oid = c.opcmethod
                   WHERE a.amname = 'pdb_graph_idx' AND c.opcname = 'pdb_graph_bigint_ops') THEN
        -- CROSS-TYPE MEMBERS ARE NOT OPTIONAL.  With only OPERATOR 1 =
        -- (which resolves to =(bigint,bigint), oid 410), the qual
        -- `from_node = 42` does not match: 42 is an INTEGER literal, so the
        -- clause carries operator 416 =(bigint,integer).  op_in_opfamily
        -- fails, no IndexClause is built, and build_index_paths in
        -- indxpath.c returns no path -- which presents as "the planner
        -- ignores the index" with no diagnostic anywhere.
        -- `WHERE from_node = 42::bigint` matches either way, so the failure
        -- shows only on an integer or smallint operand.
        --
        -- Every equality operator whose LEFT type is bigint must be a member,
        -- because the index column is bigint and PostgreSQL does not coerce
        -- the indexed side.
        CREATE OPERATOR CLASS pdb_graph_bigint_ops
            DEFAULT FOR TYPE bigint USING pdb_graph_idx AS
                OPERATOR 1 = (bigint, bigint),
                OPERATOR 1 = (bigint, integer),
                OPERATOR 1 = (bigint, smallint);
    END IF;
END $$;

-- The label class: strategy 2 is array containment, node_labels @>
-- ARRAY['L'].  The store's label-keyed section lists, per
-- label, the base nodes whose node_labels carry it; the index scan emits
-- that list less the touched nodes of the statement's view, then those
-- touched nodes, always rechecked on the fetched row -- the index yields a
-- superset and the row's own array decides, so a label written since the
-- build is found and one removed is not.  The operator is anyarray's, as
-- GIN's array_ops declares it, so a text[] column takes this class by
-- default.
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_opclass c JOIN pg_am a ON a.oid = c.opcmethod
                   WHERE a.amname = 'pdb_graph_idx' AND c.opcname = 'pdb_graph_label_ops') THEN
        CREATE OPERATOR CLASS pdb_graph_label_ops
            DEFAULT FOR TYPE anyarray USING pdb_graph_idx AS
                OPERATOR 2 @> (anyarray, anyarray);
    END IF;
END $$;

-- The CSR-backed pdb_graph_idx indexes (adjacency, by id, by label):
-- spliced HERE, after the access method and its operator classes exist --
-- the main index block near the top of the bundle comes before them, and
-- a pdb_graph_idx CREATE there fails.
-- @@PDB_GENERATED_INDEXES:graph_am@@

-- The hot-property registry and the property epoch.  The registry names
-- (key, node type) pairs whose values the next pdb_graph_store_build
-- captures as store-resident int64 columns.  The epoch exists because the
-- delta's check of whether the base is current covers topology only and is
-- BLIND to property updates: store-side property evaluation requires the
-- live epoch to equal the build-time capture, so after a committed change
-- to a registered property the read takes the value from the row until
-- the next build, and never answers from a stale column.
-- The triggers that bump it are in 002_core_crud.sql.
CREATE TABLE IF NOT EXISTS pdb_store_hot_properties (
    prop_key   TEXT NOT NULL,
    node_type  TEXT NOT NULL,
    PRIMARY KEY (prop_key, node_type)
);

-- The typed per-type node columns.  A registered (node type, property
-- key, kind) is captured at the next build as a dense column over that
-- type's range of the sorted node index, and a node whose every property
-- is such a column carries no payload record: its container is assembled
-- from the columns on read.  Kinds: 'int64' (exact integers --
-- dates, ids, lengths), 'str' (a per-column string block), 'interned' (a
-- per-column dictionary, for keys drawing on a handful of values).  'auto' is
-- what CREATE INDEX declares, whose statement names no kind: the next build
-- settles it from the values and captures nothing until it can.
CREATE TABLE IF NOT EXISTS pdb_store_node_columns (
    node_type  TEXT NOT NULL,
    prop_key   TEXT NOT NULL,
    kind       TEXT NOT NULL DEFAULT 'int64'
        CHECK (kind IN ('int64', 'str', 'interned', 'auto')),
    PRIMARY KEY (node_type, prop_key)
);

-- The property-epoch trigger asks both registries for every statement that
-- changes a node's properties, and answers from the backend's copy: a write
-- of either that changes which keys are registered drops every backend's,
-- and node writers wait for the registering transaction to end.
DROP TRIGGER IF EXISTS zz_pdb_registry_changed ON pdb_store_hot_properties;
CREATE TRIGGER zz_pdb_registry_changed
    BEFORE INSERT OR UPDATE OR DELETE ON pdb_store_hot_properties
    FOR EACH ROW EXECUTE FUNCTION _pdb_registry_changed('node_type', 'prop_key');
ALTER TABLE pdb_store_hot_properties ENABLE ALWAYS TRIGGER zz_pdb_registry_changed;
DROP TRIGGER IF EXISTS zz_pdb_registry_changed ON pdb_store_node_columns;
CREATE TRIGGER zz_pdb_registry_changed
    BEFORE INSERT OR UPDATE OR DELETE ON pdb_store_node_columns
    FOR EACH ROW EXECUTE FUNCTION _pdb_registry_changed('node_type', 'prop_key');
ALTER TABLE pdb_store_node_columns ENABLE ALWAYS TRIGGER zz_pdb_registry_changed;

-- The value-sorted pairs.  A (node type, property key) named here, whose
-- typed column is registered above, has its pairs captured at the next
-- build: an int64 column's (value, index) sorted by value, a str or
-- interned column's indexes sorted by the column's bytes.
-- Opt-in per column, because a column's pairs are its size again.
-- pdb_store_node_lookup
-- answers an int64 range or a string equality from them, under the
-- statement's snapshot.  Dropping the column drops its pairs.  index_name is
-- the Cypher name, null for one registered by function; owning_constraint is
-- the uniqueness constraint that declared it.
--
-- A trigger on the column registry drops the pairs, and no foreign key
-- ties the two tables: pg_dump writes both, a parallel pg_restore loads
-- them in no order, and a foreign key would refuse pairs that arrive
-- before their column.  The functions that register pairs register the
-- column first.
CREATE TABLE IF NOT EXISTS pdb_store_node_indexes (
    node_type         TEXT NOT NULL,
    prop_key          TEXT NOT NULL,
    index_name        TEXT UNIQUE,
    index_type        TEXT NOT NULL DEFAULT 'RANGE' CHECK (index_type IN ('RANGE', 'TEXT')),
    owning_constraint TEXT,
    PRIMARY KEY (node_type, prop_key)
);

CREATE OR REPLACE FUNCTION _pdb_store_node_column_dropped()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    DELETE FROM pdb_store_node_indexes
     WHERE node_type = OLD.node_type AND prop_key = OLD.prop_key;
    RETURN NULL;
END $$;

CREATE OR REPLACE TRIGGER pdb_store_node_column_dropped
    AFTER DELETE ON pdb_store_node_columns
    FOR EACH ROW EXECUTE FUNCTION _pdb_store_node_column_dropped();

CREATE TABLE IF NOT EXISTS pdb_store_prop_epoch (
    lock  CHAR(1) PRIMARY KEY DEFAULT 'x' CHECK (lock = 'x'),
    epoch BIGINT NOT NULL
);
-- Constant seed: INSERT..VALUES is a seed; INSERT..SELECT is data work,
-- which scripts/check-install-no-data-work.sh rejects in the install path.
INSERT INTO pdb_store_prop_epoch (lock, epoch) VALUES ('x', 0)
ON CONFLICT DO NOTHING;

-- The node-DML epoch: is the base's node set current for a snapshot?  Its
-- own record, NOT pdb_store_prop_epoch: that one licences store-side
-- PROPERTY evaluation, whose soundness does not depend on node inserts.
--
-- Insert-only on the write path, so concurrent node writers never update
-- one row (two REPEATABLE READ writers would fail at COMMIT with 40001):
--   - every transaction that commits a node write inserts its own xid into
--     pdb_store_node_writers, at PRE_COMMIT (or PRE_PREPARE), after its
--     delta entries are published.  The row is visible exactly where the
--     writer is;
--   - each store build stamps pdb_store_node_stamp with the snapshot whose
--     writers its base holds (NULL when it held a node change back: stale
--     until the next build), and deletes the writer rows below that
--     snapshot's xmin;
--   - pdb_store_node_epoch reads the pair: live = built when no writer the
--     reader sees is one the stamp's snapshot did not see.
-- The fast paths on a primary read a shared-memory mirror of it
-- (graph_store.c, graph_store_node_epoch_fresh); a standby, and the first
-- load of a database's shared-memory slot, evaluate the view.
CREATE TABLE IF NOT EXISTS pdb_store_node_stamp (
    lock           CHAR(1) PRIMARY KEY DEFAULT 'x' CHECK (lock = 'x'),
    built          BIGINT NOT NULL,
    built_snapshot pg_snapshot
);
INSERT INTO pdb_store_node_stamp (lock, built, built_snapshot) VALUES ('x', 0, NULL)
ON CONFLICT DO NOTHING;

CREATE TABLE IF NOT EXISTS pdb_store_node_writers (
    writer xid8 PRIMARY KEY
);

CREATE OR REPLACE VIEW pdb_store_node_epoch AS
SELECT s.built
       + CASE WHEN s.built_snapshot IS NULL THEN 1 ELSE 0 END
       + (SELECT count(*) FROM pdb_store_node_writers w
           WHERE s.built_snapshot IS NULL
              OR (w.writer >= pg_snapshot_xmin(s.built_snapshot)
                  AND NOT pg_visible_in_snapshot(w.writer, s.built_snapshot)))
         AS live,
       s.built AS built
  FROM pdb_store_node_stamp s;

COMMENT ON VIEW pdb_store_node_epoch IS
'The node-DML epoch for the reader''s snapshot: live - built is the number
of committed node-writing transactions the last store build''s base does
not hold (plus one when the build held a node change back); live = built
licences node-set answers from the store.';

-- The EDGE hot-property registry: (key, edge type) pairs whose values the
-- next build captures into the store, as pdb_store_hot_properties does for
-- nodes.
CREATE TABLE IF NOT EXISTS pdb_store_hot_edge_properties (
    prop_key   TEXT NOT NULL,
    edge_type  TEXT NOT NULL,
    PRIMARY KEY (prop_key, edge_type)
);

-- ----------------------------------------------------------------------------
-- Graph constraints: one row per Cypher CREATE CONSTRAINT, kept by its name,
-- and enforced on the tables every writer goes through (graph_constraints.c).
-- IS NOT NULL and IS :: <type>, on a node label or a relationship type, in a
-- graph.  IS UNIQUE and NODE KEY are refused on the store-backed tables,
-- which carry no unique index for them to stand on; pdb_schema_constraints
-- stays with the SQL schema feature (pdb_create_node_type,
-- pdb_enforce_schema).
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS pdb_declared_constraints (
    graph_id        INTEGER NOT NULL DEFAULT 1,
    constraint_name TEXT NOT NULL,
    entity          TEXT NOT NULL CHECK (entity IN ('node', 'edge')),
    label           TEXT NOT NULL,
    kind            TEXT NOT NULL CHECK (kind IN ('NOT_NULL', 'TYPE', 'UNIQUE', 'NODE_KEY')),
    properties      TEXT[] NOT NULL CHECK (cardinality(properties) > 0),
    type_name       TEXT,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    keys_complete   BOOLEAN NOT NULL DEFAULT false,
    keys_triggers   TEXT,
    keys_in_store   BOOLEAN NOT NULL DEFAULT false,
    PRIMARY KEY (graph_id, constraint_name),
    CHECK ((kind = 'TYPE') = (type_name IS NOT NULL))
);
-- A uniqueness constraint's keys serve a lookup only while they are known
-- whole: keys_complete is set by _pdb_graph_constraints_build_keys, which
-- rebuilds them from every node with writers locked out, with keys_triggers,
-- the state then of the triggers that keep them; a write those triggers did
-- not see clears it (a session at session_replication_role = replica,
-- through pdb_node_unique_keys_unkept), or changes the triggers' state (a
-- DISABLE TRIGGER, whatever re-enables it).  Until the next build the
-- lookup reads every node of the label instead.
ALTER TABLE pdb_declared_constraints ADD COLUMN IF NOT EXISTS keys_complete BOOLEAN NOT NULL DEFAULT false;
ALTER TABLE pdb_declared_constraints ADD COLUMN IF NOT EXISTS keys_triggers TEXT;
-- Where a uniqueness constraint's keys live: false, in pdb_node_unique_keys
-- as above; true, in the graph store, where they are the node values it
-- holds and a write claims each key it gives a node (graph_constraints.c),
-- the table holding none of the constraint's rows.  Every writer reads it
-- with the constraint, so two sessions never keep one constraint's keys in
-- two places.  pdb_graph_constraint_keys_home() moves a constraint with
-- writers locked out; CREATE CONSTRAINT chooses by
-- plexaridb.constraint_keys_in_store.
ALTER TABLE pdb_declared_constraints ADD COLUMN IF NOT EXISTS keys_in_store BOOLEAN NOT NULL DEFAULT false;

-- A new constraint row never says its keys are whole.  CREATE CONSTRAINT
-- inserts the row without that state and the build sets it afterwards.  A
-- row that pg_dump carried arrives with the state of the database it came
-- from, where the keys were whole; here pdb_node_unique_keys may hold none
-- of them yet, and a lookup that trusted the row would find no duplicate.
-- With the state cleared the lookup reads every node of the label until
-- pdb_graph_constraints_validate() builds the keys and records them whole.
CREATE OR REPLACE FUNCTION _pdb_declared_constraint_arrives()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    NEW.keys_complete := false;
    NEW.keys_triggers := NULL;
    RETURN NEW;
END $$;

CREATE OR REPLACE TRIGGER pdb_declared_constraint_arrives
    BEFORE INSERT ON pdb_declared_constraints
    FOR EACH ROW EXECUTE FUNCTION _pdb_declared_constraint_arrives();
ALTER TABLE pdb_declared_constraints ENABLE ALWAYS TRIGGER pdb_declared_constraint_arrives;

-- The four trigger functions are SECURITY DEFINER, as the other triggers
-- that read internal tables on a node or edge write: a role that may write
-- nodes need not read the catalog, the payload or the topology by id.
COMMENT ON TABLE pdb_declared_constraints IS
'The graph''s declared constraints, one row per Cypher CREATE CONSTRAINT:
IS NOT NULL or IS :: <type> on a node label or a relationship type.  Every
write to pdb_nodes, pdb_edges_topology and pdb_edge_payload is checked
against them by statement triggers, whatever the writer.';

-- The keys of the node uniqueness constraints, one row per constraint and key.
--
-- pdb_nodes is served by the graph store and carries no unique index, so the keys
-- live here, beside it, and this table's primary key is what makes them unique:
-- of two transactions writing one key the second waits for the first, and fails
-- only if it commits.  A key is the SHA-256 of the canonical values, so any value
-- fits the index; the hash comes before the constraint's name in the key, so an
-- insert or probe compares the hash and almost never the name (a text compare
-- under the database's collation).  Tenants have no grant on this table: the
-- node triggers are SECURITY DEFINER, and a role meets a key only as the refusal.
CREATE TABLE IF NOT EXISTS pdb_node_unique_keys (
    graph_id        INTEGER NOT NULL,
    constraint_name TEXT NOT NULL,
    key_hash        BYTEA NOT NULL,
    node_id         BIGINT NOT NULL,
    PRIMARY KEY (graph_id, key_hash, constraint_name),
    UNIQUE (node_id, graph_id, constraint_name)
);

COMMENT ON TABLE pdb_node_unique_keys IS
'The keys of the node uniqueness constraints: one row per constraint and key, kept
by the triggers on pdb_nodes and by the store''s property primitives.  Its primary
key is the uniqueness itself.';

CREATE OR REPLACE FUNCTION _pdb_graph_constraints_nodes() RETURNS trigger
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_constraints_nodes' LANGUAGE C;
CREATE OR REPLACE FUNCTION _pdb_graph_constraints_topology() RETURNS trigger
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_constraints_topology' LANGUAGE C;
CREATE OR REPLACE FUNCTION _pdb_graph_constraints_payload() RETURNS trigger
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_constraints_payload' LANGUAGE C;
CREATE OR REPLACE FUNCTION _pdb_graph_constraints_changed() RETURNS trigger
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_constraints_changed' LANGUAGE C;

-- Row security off, so that a policy raises here rather than hide a node from the
-- keys.
CREATE OR REPLACE FUNCTION _pdb_graph_constraints_build_keys(p_graph_id INTEGER, p_name TEXT)
RETURNS BIGINT
STRICT
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
SET row_security = off
AS 'MODULE_PATHNAME', 'pdb_graph_constraints_build_keys' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION _pdb_graph_constraints_build_keys(INTEGER, TEXT) FROM PUBLIC;

COMMENT ON FUNCTION _pdb_graph_constraints_build_keys(INTEGER, TEXT) IS
'The keys of one node uniqueness constraint, rebuilt from the nodes with writers
locked out, and recorded as whole with the state of the triggers that keep them;
for a constraint whose keys live in the store, the nodes checked for a duplicate
and nothing written.  Raises on the first duplicate.  Returns how many keys
there are.';

-- CREATE CONSTRAINT's: where the new constraint's keys live
-- (plexaridb.constraint_keys_in_store), then build_keys' work for that home.
CREATE OR REPLACE FUNCTION _pdb_graph_constraints_create_keys(p_graph_id INTEGER, p_name TEXT)
RETURNS BIGINT
STRICT
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
SET row_security = off
AS 'MODULE_PATHNAME', 'pdb_graph_constraints_create_keys' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION _pdb_graph_constraints_create_keys(INTEGER, TEXT) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_graph_constraint_keys_home(
    p_name TEXT, p_in_store BOOLEAN, p_graph_id INTEGER DEFAULT 1)
RETURNS BIGINT
STRICT
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
SET row_security = off
AS 'MODULE_PATHNAME', 'pdb_graph_constraints_keys_home' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION pdb_graph_constraint_keys_home(TEXT, BOOLEAN, INTEGER) FROM PUBLIC;

COMMENT ON FUNCTION pdb_graph_constraint_keys_home(TEXT, BOOLEAN, INTEGER) IS
'Move a uniqueness constraint''s keys between pdb_node_unique_keys (false) and
the graph store (true), with writers locked out.  Into the store: a constraint
of one property, on a label the store answers for (one its last build holds no
node of, or whose keys the build holds).  Out of it: the table rebuilt from the
nodes.  A duplicate raises either way.  Returns how many keys there are.
Withheld from PUBLIC: the extension''s owner or a superuser runs it, or grants it.';

-- The key triggers above are statement triggers that fire for an ordinary
-- session.  Under session_replication_role = replica none of them fires, and
-- logical replication's apply fires row triggers only: this one, a row trigger
-- enabled for replica sessions alone, records that the node keys are no
-- longer whole.  build_keys enables it so again if anything reset it.
CREATE OR REPLACE FUNCTION _pdb_graph_constraints_keys_unkept() RETURNS trigger
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_constraints_keys_unkept' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION _pdb_graph_constraints_keys_unkept() FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_constraint_key_lookups()
RETURNS BIGINT
LANGUAGE C VOLATILE
AS 'MODULE_PATHNAME', 'pdb_constraint_key_lookups';

COMMENT ON FUNCTION pdb_constraint_key_lookups() IS
'Key reads this session answered from a uniqueness constraint''s keys
(plexaridb.constraint_key_lookup): a scan''s or a MERGE''s map or WHERE on the
constraint''s one property, when the store could not answer it.';

CREATE OR REPLACE FUNCTION pdb_graph_constraints_check_row(
    entity TEXT, labels TEXT[], props JSONB,
    graph_id INTEGER DEFAULT 1, in_default BOOLEAN DEFAULT true)
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_constraints_check_row' LANGUAGE C;

COMMENT ON FUNCTION pdb_graph_constraints_check_row(TEXT, TEXT[], JSONB, INTEGER, BOOLEAN) IS
'Check one node (entity ''node'', its labels) or edge (entity ''edge'', its
type name in labels) against the declared constraints and, for a node, the
contract hook: the check the table triggers make, for a writer that runs with
triggers off (the bulk loaders).  Raises on a violation.';

DROP TRIGGER IF EXISTS pdb_graph_constraints_nodes_ins ON pdb_nodes;
CREATE TRIGGER pdb_graph_constraints_nodes_ins
    AFTER INSERT ON pdb_nodes REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION _pdb_graph_constraints_nodes();
DROP TRIGGER IF EXISTS pdb_graph_constraints_nodes_upd ON pdb_nodes;
CREATE TRIGGER pdb_graph_constraints_nodes_upd
    AFTER UPDATE ON pdb_nodes REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION _pdb_graph_constraints_nodes();
DROP TRIGGER IF EXISTS pdb_graph_constraints_nodes_del ON pdb_nodes;
CREATE TRIGGER pdb_graph_constraints_nodes_del
    AFTER DELETE ON pdb_nodes REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT EXECUTE FUNCTION _pdb_graph_constraints_nodes();
DROP TRIGGER IF EXISTS pdb_node_unique_keys_unkept ON pdb_nodes;
CREATE TRIGGER pdb_node_unique_keys_unkept
    BEFORE INSERT OR UPDATE OR DELETE ON pdb_nodes
    FOR EACH ROW EXECUTE FUNCTION _pdb_graph_constraints_keys_unkept();
ALTER TABLE pdb_nodes ENABLE REPLICA TRIGGER pdb_node_unique_keys_unkept;
DROP TRIGGER IF EXISTS pdb_graph_constraints_topology_ins ON pdb_edges_topology;
CREATE TRIGGER pdb_graph_constraints_topology_ins
    AFTER INSERT ON pdb_edges_topology REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION _pdb_graph_constraints_topology();
DROP TRIGGER IF EXISTS pdb_graph_constraints_topology_upd ON pdb_edges_topology;
CREATE TRIGGER pdb_graph_constraints_topology_upd
    AFTER UPDATE ON pdb_edges_topology REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION _pdb_graph_constraints_topology();
DROP TRIGGER IF EXISTS pdb_graph_constraints_payload_ins ON pdb_edge_payload;
CREATE TRIGGER pdb_graph_constraints_payload_ins
    AFTER INSERT ON pdb_edge_payload REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION _pdb_graph_constraints_payload();
DROP TRIGGER IF EXISTS pdb_graph_constraints_payload_upd ON pdb_edge_payload;
CREATE TRIGGER pdb_graph_constraints_payload_upd
    AFTER UPDATE ON pdb_edge_payload REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION _pdb_graph_constraints_payload();
DROP TRIGGER IF EXISTS pdb_graph_constraints_payload_del ON pdb_edge_payload;
CREATE TRIGGER pdb_graph_constraints_payload_del
    AFTER DELETE ON pdb_edge_payload REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT EXECUTE FUNCTION _pdb_graph_constraints_payload();
DROP TRIGGER IF EXISTS pdb_graph_constraints_changed ON pdb_declared_constraints;
CREATE TRIGGER pdb_graph_constraints_changed
    AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE ON pdb_declared_constraints
    FOR EACH STATEMENT EXECUTE FUNCTION _pdb_graph_constraints_changed();

-- For a load that ran with the triggers off (pdb_import_plan's billion-scale
-- procedure): every constrained label's nodes and type's edges, checked as
-- the triggers would have.  Raises on the first violation; returns how many
-- (graph, entity, label) groups it checked.
CREATE OR REPLACE FUNCTION pdb_graph_constraints_validate(p_graph_id INTEGER DEFAULT NULL)
RETURNS INTEGER
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    c   RECORD;
    n   INTEGER := 0;
BEGIN
    FOR c IN
        SELECT DISTINCT graph_id, entity, label FROM pdb_declared_constraints
         WHERE p_graph_id IS NULL OR graph_id = p_graph_id
         ORDER BY graph_id, entity, label
    LOOP
        IF c.entity = 'node' THEN
            PERFORM pdb_graph_constraints_check_row('node', node_labels, properties,
                                                    graph_id, in_default)
               FROM pdb_nodes WHERE node_labels @> ARRAY[c.label]::text[];
            PERFORM _pdb_graph_constraints_build_keys(k.graph_id, k.constraint_name)
               FROM pdb_declared_constraints k
              WHERE k.graph_id = c.graph_id AND k.label = c.label AND k.entity = 'node'
                AND k.kind IN ('UNIQUE', 'NODE_KEY');
        ELSE
            PERFORM pdb_graph_constraints_check_row('edge', ARRAY[edge_type], properties,
                                                    graph_id, in_default)
               FROM pdb_edges WHERE edge_type = c.label;
        END IF;
        n := n + 1;
    END LOOP;
    RETURN n;
END $$;

COMMENT ON FUNCTION pdb_graph_constraints_validate(INTEGER) IS
'Check every node of a constrained label and every edge of a constrained
type against the declared constraints, as the table triggers would: for a load
that ran with triggers off.  Raises on the first violation; returns the number
of (graph, entity, label) groups checked.';
