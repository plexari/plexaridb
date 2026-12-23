-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ----------------------------------------------------------------------------
-- pdb_engine_key(key)
--
-- The engine's own keys, defined once in C (pdb_is_engine_key, plexaridb.h):
-- the reserved entity fields, the executor's markers and the names the SQL
-- modules manage.  The SQL listers (export, fingerprint, ontology and
-- cluster analysis, the APOC map functions) hide exactly these, and the
-- APOC writers refuse them; every other key, `_`-prefixed or not, is a
-- user key.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_engine_key(key TEXT)
RETURNS BOOLEAN
AS 'MODULE_PATHNAME', 'pdb_engine_key'
LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;

COMMENT ON FUNCTION pdb_engine_key(TEXT) IS
'True when key is one of the engine''s own keys: the reserved entity fields, the executor markers and the names the SQL modules manage, as pdb_is_engine_key (plexaridb.h) defines them.  Listers hide these and user writes refuse them; every other key, _-prefixed or not, is listed.';

-- ----------------------------------------------------------------------------
-- _pdb_float_jsonb(value), _pdb_row_jsonb(row)
--
-- A float as the JSONB a Cypher float is held as.  PostgreSQL's JSON
-- builders write a double precision or real value with float8out's text, so
-- a whole value loses its fraction digit (to_jsonb(3::float8) is 3) and
-- reaches Cypher, Bolt and the drivers as an integer.  This writes the text
-- the Cypher engine writes: 3.0, 0.5, 100000000000000000000.0.  An array of
-- floats becomes a list of them, nested as to_jsonb nests a
-- multidimensional array.  _pdb_row_jsonb writes a row with its float and
-- float-array columns written this way and every other column as
-- row_to_json writes it.  Every float the SQL modules put into JSONB goes
-- through one of them (scripts/check-float-jsonb.sh).  A real keeps its own
-- shortest digits (0.1, not the double nearest it).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION _pdb_float_jsonb(value DOUBLE PRECISION)
RETURNS JSONB
AS 'MODULE_PATHNAME', 'pdb_float_jsonb'
LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;

CREATE OR REPLACE FUNCTION _pdb_float_jsonb(value REAL)
RETURNS JSONB
AS 'MODULE_PATHNAME', 'pdb_float4_jsonb'
LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;

CREATE OR REPLACE FUNCTION _pdb_float_jsonb(value DOUBLE PRECISION[])
RETURNS JSONB
AS 'MODULE_PATHNAME', 'pdb_float_array_jsonb'
LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;

CREATE OR REPLACE FUNCTION _pdb_float_jsonb(value REAL[])
RETURNS JSONB
AS 'MODULE_PATHNAME', 'pdb_float_array_jsonb'
LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;

-- Stable, not immutable: the other columns are written by their output
-- functions, some of which read settings (a timestamptz reads TimeZone).
CREATE OR REPLACE FUNCTION _pdb_row_jsonb(value RECORD)
RETURNS JSONB
AS 'MODULE_PATHNAME', 'pdb_row_jsonb'
LANGUAGE C STABLE STRICT PARALLEL SAFE;

COMMENT ON FUNCTION _pdb_float_jsonb(DOUBLE PRECISION) IS
'A double precision value as the JSONB a Cypher float is held as: always with a fraction digit (3.0, not 3), so a whole value stays a float in Cypher and Bolt.';
COMMENT ON FUNCTION _pdb_float_jsonb(REAL) IS
'A real as the JSONB a Cypher float is held as: its own shortest digits, always with a fraction digit.';
COMMENT ON FUNCTION _pdb_float_jsonb(DOUBLE PRECISION[]) IS
'An array of double precision values as a JSONB list of Cypher floats, nested as to_jsonb nests a multidimensional array.';
COMMENT ON FUNCTION _pdb_float_jsonb(REAL[]) IS
'An array of reals as a JSONB list of Cypher floats, nested as to_jsonb nests a multidimensional array.';
COMMENT ON FUNCTION _pdb_row_jsonb(RECORD) IS
'A row as a JSONB object: float and float-array columns written as Cypher floats, every other column as row_to_json writes it.';

-- ----------------------------------------------------------------------------
-- pdb_entity_user_props(obj)
--
-- A node or a relationship (an object with _id and _labels, or _id with
-- _type, _start and _end) as the properties a user wrote: every key but
-- the engine's own (pdb_engine_key).  Any other value comes back as it is:
-- a plain map keeps every key.  The APOC map functions read entities
-- through it.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_entity_user_props(obj JSONB)
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN jsonb_typeof(obj) = 'object' AND obj ? '_id'
             AND (obj ? '_labels' OR obj ?& ARRAY['_type', '_start', '_end'])
        THEN (SELECT coalesce(jsonb_object_agg(key, value), '{}'::jsonb)
                FROM jsonb_each(obj) WHERE NOT pdb_engine_key(key))
        ELSE obj
    END;
$$ LANGUAGE sql IMMUTABLE STRICT;

COMMENT ON FUNCTION pdb_entity_user_props(JSONB) IS
'A node or relationship value without the engine''s own keys (pdb_engine_key); any other value unchanged.';

-- The next edge id no live edge holds: the sequence's next value, drawn
-- again past any id an explicit-id insert left ahead of it.  Every writer
-- that draws an id calls this, never nextval on the sequence
-- (check-edge-id-draw.sh).  C, because it runs per row: see
-- pdb_tam_next_edge_id for why the probe is not a planned statement.  No SET
-- clause: it runs no SPI and finds its two relations by OID in the
-- extension's own schema (pdb_relid), so no search_path reaches it.
CREATE OR REPLACE FUNCTION pdb_next_edge_id()
RETURNS BIGINT
AS 'MODULE_PATHNAME', 'pdb_next_edge_id'
LANGUAGE C VOLATILE;

COMMENT ON FUNCTION pdb_next_edge_id() IS
'The next relationship id no live relationship holds: the sequence''s next value, drawn again past any id an explicit-id insert left ahead of it.';

-- The next node id no node holds, by the same rule: an id given explicitly
-- (pdb_create_node(1, ...)) does not move the sequence, and every SQL
-- writer that draws a node id calls this, never nextval on the sequence
-- (check-node-id-allocation.sh).
CREATE OR REPLACE FUNCTION pdb_next_node_id()
RETURNS BIGINT
AS 'MODULE_PATHNAME', 'pdb_next_node_id'
LANGUAGE C VOLATILE;

COMMENT ON FUNCTION pdb_next_node_id() IS
'The next node id no node holds: the sequence''s next value, drawn again past any id an explicit-id insert left ahead of it.';

-- A property map without its top-level nulls: a property set to null is a
-- property not set, as Cypher stores it.  Every SQL write of a map uses it.
CREATE OR REPLACE FUNCTION pdb_props_drop_nulls(props JSONB)
RETURNS JSONB
AS 'MODULE_PATHNAME', 'pdb_props_drop_nulls_sql'
LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;

COMMENT ON FUNCTION pdb_props_drop_nulls(JSONB) IS
'A property map without its top-level null values (a property set to null is not set, as in Cypher).  A null inside a list or map value is kept; a non-object comes back unchanged.';

CREATE OR REPLACE FUNCTION pdb_create_node(
    node_id BIGINT,
    label TEXT,
    properties JSONB DEFAULT '{}'::jsonb
) RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_create_node'
LANGUAGE C STRICT;

CREATE OR REPLACE FUNCTION pdb_create_edge(
    from_node BIGINT,
    to_node BIGINT,
    label TEXT,
    properties JSONB DEFAULT '{}'::jsonb
) RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_create_edge'
LANGUAGE C STRICT;

-- Breadth-first traversal (BFS), in the batched C implementation.
CREATE OR REPLACE FUNCTION pdb_bfs_traversal(
    start_node BIGINT,
    max_depth INTEGER DEFAULT 5,
    direction TEXT DEFAULT 'both'
) RETURNS BIGINT[]
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'bfs_traversal_batched_pg'
LANGUAGE C;

-- pdb_bfs_traversal in both directions under a second name: the same C
-- traversal, called with direction 'both'.
CREATE OR REPLACE FUNCTION pdb_bfs_traversal_original(
    start_node BIGINT,
    max_depth INTEGER DEFAULT 5
) RETURNS BIGINT[]
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'bfs_traversal_pg'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_bfs_traversal(BIGINT, INTEGER, TEXT) IS
'Breadth-first traversal using one batched query per depth level rather
than one query per node, so SQL round-trips grow with depth, not frontier size.

Parameters:
  start_node: Starting node ID
  max_depth: Maximum traversal depth (default: 5)
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL is the default); any other value is an error
    - ''outgoing'': Follow outgoing edges only (A→B)
    - ''incoming'': Follow incoming edges only (B→A)
    - ''both'': Follow edges in both directions (undirected)

Returns: Array of visited node IDs

Examples:
  SELECT pdb_bfs_traversal(1, 3);                    -- Undirected (default)
  SELECT pdb_bfs_traversal(1, 3, ''outgoing'');      -- Directed
  SELECT pdb_bfs_traversal(1, 3, ''incoming'');      -- Reverse direction
';

COMMENT ON FUNCTION pdb_bfs_traversal_original(BIGINT, INTEGER) IS
'Breadth-first traversal in both directions: the same traversal and answer as
pdb_bfs_traversal(start_node, max_depth, ''both'').';

-- ============================================================================
-- Graph Store — memory-mapped adjacency, so a traversal reads neighbors
-- without running SQL
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_graph_store_build()
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_build_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_graph_store_build() IS
'Build the memory-mapped graph store from pdb_edges. Call after bulk loading data.
The store enables zero-SQL BFS traversal at Neo4j-scale performance.';

CREATE OR REPLACE FUNCTION pdb_graph_store_bfs(
    start_node BIGINT,
    max_depth INTEGER DEFAULT 7
) RETURNS BIGINT[]
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_bfs_pg'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_graph_store_bfs(BIGINT, INTEGER) IS
'Breadth-first traversal from start_node over relationships in either
direction, up to max_depth: the nodes reached, start_node first.  It reads
the memory-mapped graph store when the store''s base answers for the
caller''s snapshot (nothing written since the build, and the base published
before the snapshot), with no SQL; otherwise it answers as
pdb_bfs_traversal(start_node, max_depth, ''both'') does, under the
snapshot.  Requires pdb_graph_store_build() to be called first.  Refuses
while row security restricts the caller on a graph table: the store applies
no policy.';

CREATE OR REPLACE FUNCTION pdb_graph_store_info()
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_info_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_graph_store_info() IS
'Show graph store status: node count, edge count, file size.';

-- Structured health snapshot for monitoring / alerting.  The C
-- function's comment (graph_store.c) suggests alert thresholds.
CREATE OR REPLACE FUNCTION pdb_graph_store_health(
    OUT loaded            BOOLEAN,
    OUT stale             BOOLEAN,
    OUT current_graph_id  INTEGER,
    OUT node_count        BIGINT,
    OUT edge_count        BIGINT,
    OUT delta_pending     INTEGER,
    OUT delta_capacity    INTEGER,
    OUT delta_full_pct    INTEGER,
    OUT dropped_count     BIGINT,
    OUT last_build_time   TIMESTAMPTZ,
    OUT csr_file_size_mb  DOUBLE PRECISION,
    OUT orphan_store_dbs  OID[],
    OUT default_graph_partial BOOLEAN
)
RETURNS RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_health_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_graph_store_health() IS
'Structured health snapshot for the graph store.
Suitable for monitoring dashboards / alerting. One row.

Suggested alerts:
  WHERE stale = true                  → warning (the delta buffer overflowed:
                                          pdb_graph_idx and the graph-reader path
                                          stand down, the CSR tiers decline to the
                                          row path or refuse -- "graph adjacency is
                                          incomplete", plexaridb_delta_overflow --
                                          until the janitor rebuilds the store)
  WHERE delta_full_pct > 80           → warning (rebuild imminent)
  WHERE dropped_count > 0             → warning (data dropped since last rebuild)
  WHERE loaded = false                → info (no CSR yet for current graph)
  WHERE cardinality(orphan_store_dbs) > 0
                                      → info (the store directory holds files of
                                          a database that no longer exists: a
                                          dropped database''s store that a crash
                                          or a standby left behind.  They are
                                          never removed automatically; NULL
                                          without pg_monitor)
  WHERE default_graph_partial         → info when no named graph is in use (a
                                          row was written outside the default
                                          graph, so every read filters on
                                          membership and the store''s
                                          single-graph tiers decline;
                                          pdb_default_graph_rederive() clears it
                                          once no such row is left)';

-- The fold-segment format's proving function.  Writes a synthetic segment
-- through the real writer to a per-backend scratch file, reopens it through
-- the real reader, and verifies runs, journal order, zero bloom false
-- negatives, and fingerprint round-trip.  The scratch file is removed
-- afterwards; the live store's segments are not touched.
CREATE OR REPLACE FUNCTION pdb_graph_store_segment_selftest(n INTEGER DEFAULT 10000)
RETURNS TEXT
AS 'MODULE_PATHNAME', 'pdb_graph_store_segment_selftest'
LANGUAGE C STRICT;
COMMENT ON FUNCTION pdb_graph_store_segment_selftest(INTEGER) IS
'Round-trip self-test of the on-disk fold-segment format. Verifies runs, journal order, bloom (zero false negatives), and base fingerprint.';

-- What an all-zero record is to its reader: a block of the store's files
-- damaged at rest reads as zeros, and each kind of record must refuse that
-- shape (a journal entry, a durable record, a blob record's length).
CREATE OR REPLACE FUNCTION pdb_graph_store_record_selftest()
RETURNS TEXT
AS 'MODULE_PATHNAME', 'pdb_graph_store_record_selftest'
LANGUAGE C STRICT;
COMMENT ON FUNCTION pdb_graph_store_record_selftest() IS
'Self-test of the store''s record readers: a zeroed journal entry, durable record and blob record header are each refused, and a journal scan takes only the declared kinds of a property version (-1, -2, -3).';

-- Walk the build's edge-staging growth policy from `start` slots until it
-- covers `target`, allocating nothing.  Capacity is int64 and is refused
-- only by the memory budget (insufficient_resources, same as a real build),
-- never by a 32-bit slot count.
CREATE OR REPLACE FUNCTION pdb_graph_store_stage_capacity_selftest(start BIGINT, target BIGINT)
RETURNS TEXT
AS 'MODULE_PATHNAME', 'pdb_graph_store_stage_capacity_selftest'
LANGUAGE C STRICT;
COMMENT ON FUNCTION pdb_graph_store_stage_capacity_selftest(BIGINT, BIGINT) IS
'Self-test of the graph store build''s edge-staging capacity policy: doubles in int64 from start until target is covered, refusing only when the footprint (40 B/slot) exceeds the effective memory budget. Allocates nothing.';

-- The minor fold: it writes the committed delta as one segment beside the
-- base, in O(delta) time.  It consumes the journal's prefix exactly as a
-- build does, and advances last_build_time so every backend picks the
-- segment up.  Once four segments exist it refuses, with a hint to run
-- pdb_graph_store_build(), which is the major compaction.
CREATE OR REPLACE FUNCTION pdb_graph_store_minor_fold()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_minor_fold_pg'
LANGUAGE C;
COMMENT ON FUNCTION pdb_graph_store_minor_fold() IS
'Fold the committed delta into one segment, O(delta). Requires plexaridb.segmented_store=on. Returns entries folded; at 4 segments run pdb_graph_store_build().';

-- Test and ops surface for fold segments: plant one edge as a segment
-- (fingerprinted against the mapped base) and peek a node's merged
-- outgoing view through the same read path every merged reader uses.
CREATE OR REPLACE FUNCTION pdb_graph_store_segment_plant(
    from_node BIGINT, to_node BIGINT, edge_type_id SMALLINT,
    edge_id BIGINT, op INTEGER DEFAULT 1)
RETURNS TEXT
AS 'MODULE_PATHNAME', 'graph_store_segment_plant_pg'
LANGUAGE C STRICT;
COMMENT ON FUNCTION pdb_graph_store_segment_plant(BIGINT, BIGINT, SMALLINT, BIGINT, INTEGER) IS
'Write one edge (both directed rows) as the next fold segment. Requires plexaridb.segmented_store=on. op: 1=ADD, 2=DEL.';

CREATE OR REPLACE FUNCTION pdb_graph_store_segment_peek(node BIGINT)
RETURNS BIGINT[]
AS 'MODULE_PATHNAME', 'graph_store_segment_peek_pg'
LANGUAGE C STRICT;
COMMENT ON FUNCTION pdb_graph_store_segment_peek(BIGINT) IS
'Merged outgoing neighbors of node via the base+segments+delta read path.';

-- Pool-wide view: one row per active delta slot, one slot per database.
-- A caller in any database sees the state of the whole pool, which helps
-- monitor a cluster where several databases each hold a slot.
CREATE OR REPLACE FUNCTION pdb_graph_store_pool_info()
RETURNS TABLE (
    slot_index       INTEGER,
    db_oid           OID,
    db_name          TEXT,
    delta_count      INTEGER,
    delta_capacity   INTEGER,
    stale            BOOLEAN,
    dropped_count    BIGINT,
    last_build_time  TIMESTAMPTZ,
    generation       BIGINT
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_pool_info_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_graph_store_pool_info() IS
'Pool-wide CSR delta state — one row per active per-DB slot.
Use for multi-DB monitoring; each row corresponds to a database that has
written to its CSR delta buffer at least once.

Orphaned slots (db_name IS NULL) belong to dropped databases and will be
reclaimed by the next pdb_csr_janitor cycle (~60s by default).';

CREATE OR REPLACE FUNCTION pdb_graph_store_pagerank(
    damping FLOAT8 DEFAULT 0.85,
    max_iterations INTEGER DEFAULT 20,
    top_k INTEGER DEFAULT 10
) RETURNS TABLE(node_id BIGINT, pagerank FLOAT8)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_pagerank_pg'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_graph_store_pagerank(FLOAT8, INTEGER, INTEGER) IS
'PageRank as pdb_pagerank computes it (directed, the Neo4j GDS scale), from
the memory-mapped graph store when its base answers for the caller''s
snapshot and from SQL otherwise -- the same scores either way.  Returns the
top_k nodes (all when top_k is 0 or less), equal scores by node id.
Requires pdb_graph_store_build() to be called first.';

-- Delta buffer — C functions for recording mutations (int64 node IDs,
-- optional edge type).  edge_id is the edge's identity, carried through the
-- delta, the journal and the WAL record: a build from the store cannot
-- reconstruct an edge it cannot identify, and endpoints plus type are not
-- an identity in a multigraph.  The DEFAULT 0 means the caller did not
-- name the edge.
CREATE OR REPLACE FUNCTION pdb_graph_store_delta_add(from_node BIGINT, to_node BIGINT, edge_type TEXT DEFAULT NULL, edge_id BIGINT DEFAULT 0, edge_type_id SMALLINT DEFAULT NULL, graph_id INTEGER DEFAULT 1, in_default BOOLEAN DEFAULT true)
RETURNS VOID 
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_delta_add_pg' LANGUAGE C;

-- An UPDATE statement wrote pdb_edges rows: a non-HOT update moves the
-- row to a heap TID the store's TID array does not hold, so the
-- CSR-backed index (pdb_graph_idx) must stop answering until the next build.
-- One call per statement from the UPDATE trigger below.
CREATE OR REPLACE FUNCTION pdb_graph_store_note_edge_update()
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_note_edge_update_pg' LANGUAGE C;

CREATE OR REPLACE FUNCTION pdb_graph_store_delta_remove(from_node BIGINT, to_node BIGINT, edge_type TEXT DEFAULT NULL, edge_id BIGINT DEFAULT 0, edge_type_id SMALLINT DEFAULT NULL, graph_id INTEGER DEFAULT 1, in_default BOOLEAN DEFAULT true)
RETURNS VOID 
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_delta_remove_pg' LANGUAGE C;

-- TRUNCATE empties the store.  Row triggers do not fire on TRUNCATE, so the
-- delta journal would silently miss every implied deletion; the trigger
-- empties the store and publishes an empty base instead; without it, an
-- edge_id reused after the TRUNCATE for a different edge would collide
-- with the old edge at the next build.  The store holds the nodes
-- too (pdb_nodes is on the access method): pdb_nodes' TRUNCATE empties the
-- whole graph, and the topology's is refused unless pdb_nodes is truncated
-- with it.  Not transactional: a ROLLBACK does not bring the rows back.
CREATE OR REPLACE FUNCTION pdb_graph_store_truncate()
RETURNS TRIGGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_truncate_trigger' LANGUAGE C;

DROP TRIGGER IF EXISTS pdb_edges_truncate_invalidate ON pdb_edges_topology;
CREATE TRIGGER pdb_edges_truncate_invalidate
    AFTER TRUNCATE ON pdb_edges_topology
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_graph_store_truncate();

DROP TRIGGER IF EXISTS pdb_nodes_truncate_invalidate ON pdb_nodes;
CREATE TRIGGER pdb_nodes_truncate_invalidate
    AFTER TRUNCATE ON pdb_nodes
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_graph_store_truncate();

-- The reference rule for tables that name a node: what a foreign key into
-- pdb_nodes would enforce, for a pdb_nodes on the graph access method,
-- which no key can reference (a foreign key needs a unique b-tree index on
-- the referenced columns).
-- - pdb_node_ref_check runs AFTER INSERT OR UPDATE OF the node column, FOR
--   EACH ROW, on a table that names a node: at the end of the statement, as
--   a key's check does. Its arguments are the column and the key's name.
-- - pdb_node_ref_action runs AFTER DELETE (with the old rows as a transition
--   table) and AFTER TRUNCATE on the node table. Its arguments are the
--   (table, column) pairs.
-- - pdb_edge_endpoint_check is the endpoint keys' insert half on a topology
--   table: a constraint trigger, AFTER INSERT OR UPDATE OF from_node,
--   to_node, FOR EACH ROW, DEFERRABLE INITIALLY IMMEDIATE, so a loader can
--   defer it to commit and DISABLE TRIGGER ALL turns it off, as with a
--   foreign key.  The node table's own delete rule refuses to delete a
--   node an edge names, as ON DELETE RESTRICT would.
-- They are installed below for the core tables and the endpoints, and by
-- each module for the table it adds. The checks have no search_path
-- setting: they resolve no names, and they run once per row.
CREATE OR REPLACE FUNCTION pdb_node_ref_check()
RETURNS TRIGGER
AS 'MODULE_PATHNAME', 'pdb_node_ref_check' LANGUAGE C;

CREATE OR REPLACE FUNCTION pdb_node_ref_action()
RETURNS TRIGGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_node_ref_action' LANGUAGE C;

-- Trigger functions only: the action runs statements as the named
-- tables' owners, so no role may call or attach them at will.
REVOKE EXECUTE ON FUNCTION pdb_node_ref_check() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION pdb_node_ref_action() FROM PUBLIC;
CREATE OR REPLACE FUNCTION pdb_edge_endpoint_check()
RETURNS TRIGGER
AS 'MODULE_PATHNAME', 'pdb_edge_endpoint_check' LANGUAGE C;
-- It answers whether a node exists, so attached to a caller's own table it
-- would be a probe of the node set; it fires only on the extension's
-- topology.
REVOKE EXECUTE ON FUNCTION pdb_edge_endpoint_check() FROM PUBLIC;

-- The core tables that name a node: the graph junction, the embeddings and
-- the full-text documents, each check carrying, for its error message, the
-- name a foreign key from that column would have.  The modules that add such
-- a table (005, 012, 014, the external ids) install its check, and an
-- action on pdb_nodes for it, beside it.
DROP TRIGGER IF EXISTS pdb_node_graphs_node_ref ON pdb_node_graphs;
CREATE TRIGGER pdb_node_graphs_node_ref
    AFTER INSERT OR UPDATE OF node_id ON pdb_node_graphs
    FOR EACH ROW EXECUTE FUNCTION pdb_node_ref_check('node_id', 'pdb_node_graphs_node_id_fkey');
DROP TRIGGER IF EXISTS pdb_node_embeddings_node_ref ON pdb_node_embeddings;
CREATE TRIGGER pdb_node_embeddings_node_ref
    AFTER INSERT OR UPDATE OF nid ON pdb_node_embeddings
    FOR EACH ROW EXECUTE FUNCTION pdb_node_ref_check('nid', 'pdb_node_embeddings_nid_fkey');
DROP TRIGGER IF EXISTS pdb_node_fulltext_node_ref ON pdb_node_fulltext;
CREATE TRIGGER pdb_node_fulltext_node_ref
    AFTER INSERT OR UPDATE OF nid ON pdb_node_fulltext
    FOR EACH ROW EXECUTE FUNCTION pdb_node_ref_check('nid', 'pdb_node_fulltext_nid_fkey');
DROP TRIGGER IF EXISTS pdb_nodes_ref_core_del ON pdb_nodes;
CREATE TRIGGER pdb_nodes_ref_core_del
    AFTER DELETE ON pdb_nodes
    REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_node_ref_action('pdb_node_graphs', 'node_id',
                                                            'pdb_node_embeddings', 'nid',
                                                            'pdb_node_fulltext', 'nid');
-- A truncate of the node table empties the store, relationships included,
-- so it empties the relationships' scope rows too (the topology's own
-- delete cascade does not fire on a truncate).
DROP TRIGGER IF EXISTS pdb_nodes_ref_core_trunc ON pdb_nodes;
CREATE TRIGGER pdb_nodes_ref_core_trunc
    AFTER TRUNCATE ON pdb_nodes
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_node_ref_action('pdb_node_graphs', 'node_id',
                                                            'pdb_node_embeddings', 'nid',
                                                            'pdb_node_fulltext', 'nid',
                                                            'pdb_edge_scope', 'edge_id');

-- The endpoints: the insert half of the endpoint rule, deferrable as a
-- foreign key is.  Its delete half is the node table's own (a node an edge
-- names refuses deletion), as ON DELETE RESTRICT would be.
DROP TRIGGER IF EXISTS pdb_edges_endpoints ON pdb_edges_topology;
CREATE CONSTRAINT TRIGGER pdb_edges_endpoints
    AFTER INSERT OR UPDATE OF from_node, to_node ON pdb_edges_topology
    DEFERRABLE INITIALLY IMMEDIATE
    FOR EACH ROW EXECUTE FUNCTION pdb_edge_endpoint_check();

-- Under plexaridb.tenant_id a relationship is the tenant's by its
-- endpoints: no INSERT, UPDATE or DELETE on either relationship table may
-- touch one unless both its endpoints exist and carry the tenant's
-- tenant_id (edge_tenant_guard.c).  Statement-level, each with its
-- transition table, first among the tables' AFTER statement triggers; a
-- refusal rolls the statement back.  When no tenant is set its first test
-- returns.  The function reads any node's tenant, so no role may call or
-- attach it at will.
CREATE OR REPLACE FUNCTION pdb_edge_tenant_guard()
RETURNS TRIGGER
AS 'MODULE_PATHNAME', 'pdb_edge_tenant_guard' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION pdb_edge_tenant_guard() FROM PUBLIC;

DROP TRIGGER IF EXISTS aa_pdb_edge_tenant_guard_ins ON pdb_edges_topology;
CREATE TRIGGER aa_pdb_edge_tenant_guard_ins
    AFTER INSERT ON pdb_edges_topology
    REFERENCING NEW TABLE AS guard_new
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_edge_tenant_guard();
DROP TRIGGER IF EXISTS aa_pdb_edge_tenant_guard_upd ON pdb_edges_topology;
CREATE TRIGGER aa_pdb_edge_tenant_guard_upd
    AFTER UPDATE ON pdb_edges_topology
    REFERENCING OLD TABLE AS guard_old NEW TABLE AS guard_new
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_edge_tenant_guard();
-- The delete enters through pdb_edge_tenant_delete_guard
-- (membership_guard.c): the guard, then each relationship it let go
-- recorded as the tenant's, so its scope rows' removal passes the
-- membership guard below once it is gone.
CREATE OR REPLACE FUNCTION pdb_edge_tenant_delete_guard()
RETURNS TRIGGER
AS 'MODULE_PATHNAME', 'pdb_edge_tenant_delete_guard' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION pdb_edge_tenant_delete_guard() FROM PUBLIC;
DROP TRIGGER IF EXISTS aa_pdb_edge_tenant_guard_del ON pdb_edges_topology;
CREATE TRIGGER aa_pdb_edge_tenant_guard_del
    AFTER DELETE ON pdb_edges_topology
    REFERENCING OLD TABLE AS guard_old
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_edge_tenant_delete_guard();
DROP TRIGGER IF EXISTS aa_pdb_payload_tenant_guard_ins ON pdb_edge_payload;
CREATE TRIGGER aa_pdb_payload_tenant_guard_ins
    AFTER INSERT ON pdb_edge_payload
    REFERENCING NEW TABLE AS guard_new
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_edge_tenant_guard();
-- A payload update keeps its relationship: the new rows name it.
DROP TRIGGER IF EXISTS aa_pdb_payload_tenant_guard_upd ON pdb_edge_payload;
CREATE TRIGGER aa_pdb_payload_tenant_guard_upd
    AFTER UPDATE ON pdb_edge_payload
    REFERENCING NEW TABLE AS guard_new
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_edge_tenant_guard();
DROP TRIGGER IF EXISTS aa_pdb_payload_tenant_guard_del ON pdb_edge_payload;
CREATE TRIGGER aa_pdb_payload_tenant_guard_del
    AFTER DELETE ON pdb_edge_payload
    REFERENCING OLD TABLE AS guard_old
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_edge_tenant_guard();

-- Named-graph membership under a tenant (membership_guard.c).  A graph
-- belongs to no tenant; a membership row is judged by what it names.  Under
-- plexaridb.tenant_id every row written to or removed from pdb_node_graphs
-- names one of the tenant's nodes, and every row of pdb_edge_scope a
-- relationship whose endpoints are the tenant's: the membership functions,
-- the maintenance triggers, the pdb_graphs cascade and raw DML alike.  A
-- removed row whose node or relationship is gone passes only when this
-- transaction deleted it under the tenant's guard; a null id is refused.
-- Statement-level, with the transition tables, on every command, first
-- among the tables' AFTER statement triggers; a refusal rolls the statement
-- back.  When no tenant is set its first test returns.  User isolation
-- attaches the user's entry point beside it (pdb_enable_user_isolation).
-- Both read any node's owner, so no role may call or attach them at will.
CREATE OR REPLACE FUNCTION pdb_membership_tenant_guard()
RETURNS TRIGGER
AS 'MODULE_PATHNAME', 'pdb_membership_tenant_guard' LANGUAGE C;
CREATE OR REPLACE FUNCTION pdb_membership_user_guard()
RETURNS TRIGGER
AS 'MODULE_PATHNAME', 'pdb_membership_user_guard' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION pdb_membership_tenant_guard() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION pdb_membership_user_guard() FROM PUBLIC;

DROP TRIGGER IF EXISTS aa_pdb_membership_tenant_guard_ins ON pdb_node_graphs;
CREATE TRIGGER aa_pdb_membership_tenant_guard_ins
    AFTER INSERT ON pdb_node_graphs
    REFERENCING NEW TABLE AS guard_new
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_membership_tenant_guard();
DROP TRIGGER IF EXISTS aa_pdb_membership_tenant_guard_upd ON pdb_node_graphs;
CREATE TRIGGER aa_pdb_membership_tenant_guard_upd
    AFTER UPDATE ON pdb_node_graphs
    REFERENCING OLD TABLE AS guard_old NEW TABLE AS guard_new
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_membership_tenant_guard();
DROP TRIGGER IF EXISTS aa_pdb_membership_tenant_guard_del ON pdb_node_graphs;
CREATE TRIGGER aa_pdb_membership_tenant_guard_del
    AFTER DELETE ON pdb_node_graphs
    REFERENCING OLD TABLE AS guard_old
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_membership_tenant_guard();
DROP TRIGGER IF EXISTS aa_pdb_membership_tenant_guard_ins ON pdb_edge_scope;
CREATE TRIGGER aa_pdb_membership_tenant_guard_ins
    AFTER INSERT ON pdb_edge_scope
    REFERENCING NEW TABLE AS guard_new
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_membership_tenant_guard();
DROP TRIGGER IF EXISTS aa_pdb_membership_tenant_guard_upd ON pdb_edge_scope;
CREATE TRIGGER aa_pdb_membership_tenant_guard_upd
    AFTER UPDATE ON pdb_edge_scope
    REFERENCING OLD TABLE AS guard_old NEW TABLE AS guard_new
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_membership_tenant_guard();
DROP TRIGGER IF EXISTS aa_pdb_membership_tenant_guard_del ON pdb_edge_scope;
CREATE TRIGGER aa_pdb_membership_tenant_guard_del
    AFTER DELETE ON pdb_edge_scope
    REFERENCING OLD TABLE AS guard_old
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_membership_tenant_guard();

-- TRUNCATE fires no row's guard and empties every tenant's rows, and the
-- graph store's part of it cannot be rolled back: under a tenant or a user
-- it is refused before anything in the statement is emptied, on the store's
-- tables, the membership tables and the node's satellites
-- (membership_guard.c).
CREATE OR REPLACE FUNCTION pdb_scope_truncate_guard()
RETURNS TRIGGER
AS 'MODULE_PATHNAME', 'pdb_scope_truncate_guard' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION pdb_scope_truncate_guard() FROM PUBLIC;
DROP TRIGGER IF EXISTS aa_pdb_scope_truncate_guard ON pdb_nodes;
CREATE TRIGGER aa_pdb_scope_truncate_guard
    BEFORE TRUNCATE ON pdb_nodes
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_scope_truncate_guard();
DROP TRIGGER IF EXISTS aa_pdb_scope_truncate_guard ON pdb_edges_topology;
CREATE TRIGGER aa_pdb_scope_truncate_guard
    BEFORE TRUNCATE ON pdb_edges_topology
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_scope_truncate_guard();
DROP TRIGGER IF EXISTS aa_pdb_scope_truncate_guard ON pdb_edge_payload;
CREATE TRIGGER aa_pdb_scope_truncate_guard
    BEFORE TRUNCATE ON pdb_edge_payload
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_scope_truncate_guard();
DROP TRIGGER IF EXISTS aa_pdb_scope_truncate_guard ON pdb_node_graphs;
CREATE TRIGGER aa_pdb_scope_truncate_guard
    BEFORE TRUNCATE ON pdb_node_graphs
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_scope_truncate_guard();
DROP TRIGGER IF EXISTS aa_pdb_scope_truncate_guard ON pdb_edge_scope;
CREATE TRIGGER aa_pdb_scope_truncate_guard
    BEFORE TRUNCATE ON pdb_edge_scope
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_scope_truncate_guard();
DROP TRIGGER IF EXISTS aa_pdb_scope_truncate_guard ON pdb_node_embeddings;
CREATE TRIGGER aa_pdb_scope_truncate_guard
    BEFORE TRUNCATE ON pdb_node_embeddings
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_scope_truncate_guard();
DROP TRIGGER IF EXISTS aa_pdb_scope_truncate_guard ON pdb_node_fulltext;
CREATE TRIGGER aa_pdb_scope_truncate_guard
    BEFORE TRUNCATE ON pdb_node_fulltext
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_scope_truncate_guard();

-- The graph catalog belongs to no tenant or user: under either, every write
-- of pdb_graphs is refused (membership_guard.c), as pdb_create_graph and
-- pdb_drop_graph refuse at their entry -- Cypher's CREATE and DROP DATABASE
-- included.
CREATE OR REPLACE FUNCTION pdb_graph_catalog_guard()
RETURNS TRIGGER
AS 'MODULE_PATHNAME', 'pdb_graph_catalog_guard' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION pdb_graph_catalog_guard() FROM PUBLIC;
DROP TRIGGER IF EXISTS aa_pdb_graph_catalog_guard ON pdb_graphs;
CREATE TRIGGER aa_pdb_graph_catalog_guard
    BEFORE INSERT OR UPDATE OR DELETE OR TRUNCATE ON pdb_graphs
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_graph_catalog_guard();

-- Every write of the graph catalog, by any path, tells every backend: the
-- current-graph id and the one-graph fast path are cached for a
-- transaction from pdb_graphs (plexaridb.c), and a relcache invalidation
-- of the table clears them where they are held.
CREATE OR REPLACE FUNCTION pdb_graph_catalog_changed()
RETURNS TRIGGER
AS 'MODULE_PATHNAME', 'pdb_graph_catalog_changed' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION pdb_graph_catalog_changed() FROM PUBLIC;
DROP TRIGGER IF EXISTS zz_pdb_graph_catalog_changed ON pdb_graphs;
CREATE TRIGGER zz_pdb_graph_catalog_changed
    AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE ON pdb_graphs
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_graph_catalog_changed();

-- A node or relationship written outside the default graph, by any path,
-- leaves the marker in pdb_default_graph_partial, so the single-graph
-- shortcut stops treating every row as a default-graph member.  The WHEN
-- clause keeps the call off every other write.
CREATE OR REPLACE FUNCTION pdb_default_graph_departed()
RETURNS TRIGGER
AS 'MODULE_PATHNAME', 'pdb_default_graph_departed' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION pdb_default_graph_departed() FROM PUBLIC;
DROP TRIGGER IF EXISTS zz_pdb_default_graph_departed_ins ON pdb_nodes;
CREATE TRIGGER zz_pdb_default_graph_departed_ins
    AFTER INSERT ON pdb_nodes
    FOR EACH ROW WHEN (NOT NEW.in_default)
    EXECUTE FUNCTION pdb_default_graph_departed();
DROP TRIGGER IF EXISTS zz_pdb_default_graph_departed_upd ON pdb_nodes;
CREATE TRIGGER zz_pdb_default_graph_departed_upd
    AFTER UPDATE OF in_default ON pdb_nodes
    FOR EACH ROW WHEN (OLD.in_default AND NOT NEW.in_default)
    EXECUTE FUNCTION pdb_default_graph_departed();
DROP TRIGGER IF EXISTS zz_pdb_default_graph_departed_ins ON pdb_edges_topology;
CREATE TRIGGER zz_pdb_default_graph_departed_ins
    AFTER INSERT ON pdb_edges_topology
    FOR EACH ROW WHEN (NOT NEW.in_default)
    EXECUTE FUNCTION pdb_default_graph_departed();
DROP TRIGGER IF EXISTS zz_pdb_default_graph_departed_upd ON pdb_edges_topology;
CREATE TRIGGER zz_pdb_default_graph_departed_upd
    AFTER UPDATE OF in_default ON pdb_edges_topology
    FOR EACH ROW WHEN (OLD.in_default AND NOT NEW.in_default)
    EXECUTE FUNCTION pdb_default_graph_departed();
-- ALWAYS: a replication apply worker or a session at
-- session_replication_role = replica writes rows too.
ALTER TABLE pdb_nodes ENABLE ALWAYS TRIGGER zz_pdb_default_graph_departed_ins;
ALTER TABLE pdb_nodes ENABLE ALWAYS TRIGGER zz_pdb_default_graph_departed_upd;
ALTER TABLE pdb_edges_topology ENABLE ALWAYS TRIGGER zz_pdb_default_graph_departed_ins;
ALTER TABLE pdb_edges_topology ENABLE ALWAYS TRIGGER zz_pdb_default_graph_departed_upd;

-- A restricted session (a scope setting, a switched identity, or row
-- security on a graph table) moves its rows between graphs only through a
-- delete or a graph that holds them, so it cannot set the marker above for
-- rows it never deleted (plexaridb.c):
--   - the departure trigger refuses its UPDATE that leaves a row in no
--     graph;
--   - pdb_graph_write_guard checks, for every writer, that a row's
--     graph_id names a graph, refuses a restricted session's change of
--     graph_id, and starts a relationship such a session inserts in the
--     default graph (the scope trigger then sets the bit from its
--     endpoints);
--   - pdb_membership_removal_guard refuses its removal of the last graph
--     membership of a row outside the default graph, unless a delete
--     registered the row.
-- A session no row security or scope setting confines, on an install that
-- grants a role UPDATE on the graph tables, is trusted with them: it can
-- still set the marker, which the health signal shows and
-- pdb_default_graph_rederive() clears once no row is left outside the
-- default graph.
CREATE OR REPLACE FUNCTION pdb_graph_write_guard()
RETURNS TRIGGER
AS 'MODULE_PATHNAME', 'pdb_graph_write_guard' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION pdb_graph_write_guard() FROM PUBLIC;
-- The insert guards' WHEN clauses keep the call off the default graph's
-- writes, every bulk load into it included.  Not ALWAYS: a restore at
-- session_replication_role = replica may load the rows before the catalog.
DROP TRIGGER IF EXISTS pdb_graph_write_guard_ins ON pdb_nodes;
CREATE TRIGGER pdb_graph_write_guard_ins
    BEFORE INSERT ON pdb_nodes
    FOR EACH ROW WHEN (NEW.graph_id IS DISTINCT FROM 1)
    EXECUTE FUNCTION pdb_graph_write_guard();
DROP TRIGGER IF EXISTS pdb_graph_write_guard_upd ON pdb_nodes;
CREATE TRIGGER pdb_graph_write_guard_upd
    BEFORE UPDATE OF graph_id ON pdb_nodes
    FOR EACH ROW WHEN (OLD.graph_id IS DISTINCT FROM NEW.graph_id)
    EXECUTE FUNCTION pdb_graph_write_guard();
DROP TRIGGER IF EXISTS pdb_graph_write_guard_ins ON pdb_edges_topology;
CREATE TRIGGER pdb_graph_write_guard_ins
    BEFORE INSERT ON pdb_edges_topology
    FOR EACH ROW WHEN (NEW.graph_id IS DISTINCT FROM 1 OR NOT NEW.in_default)
    EXECUTE FUNCTION pdb_graph_write_guard();
DROP TRIGGER IF EXISTS pdb_graph_write_guard_upd ON pdb_edges_topology;
CREATE TRIGGER pdb_graph_write_guard_upd
    BEFORE UPDATE OF graph_id ON pdb_edges_topology
    FOR EACH ROW WHEN (OLD.graph_id IS DISTINCT FROM NEW.graph_id)
    EXECUTE FUNCTION pdb_graph_write_guard();

-- The removal guard reads the deleted junction rows from the transition
-- table the tenant guard on the same table already captures.
CREATE OR REPLACE FUNCTION pdb_membership_removal_guard()
RETURNS TRIGGER
AS 'MODULE_PATHNAME', 'pdb_membership_removal_guard' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION pdb_membership_removal_guard() FROM PUBLIC;
DROP TRIGGER IF EXISTS zz_pdb_membership_removal_guard ON pdb_node_graphs;
CREATE TRIGGER zz_pdb_membership_removal_guard
    AFTER DELETE ON pdb_node_graphs
    REFERENCING OLD TABLE AS guard_old
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_membership_removal_guard();
DROP TRIGGER IF EXISTS zz_pdb_membership_removal_guard ON pdb_edge_scope;
CREATE TRIGGER zz_pdb_membership_removal_guard
    AFTER DELETE ON pdb_edge_scope
    REFERENCING OLD TABLE AS guard_old
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_membership_removal_guard();

-- The removal the SQL graph functions and the APOC delete helpers share
-- (015_multigraph_ops.sql): a node's or a relationship's membership of a
-- graph, and with collect the row left in no graph.  It registers every
-- row it removes and settles it, as the engine's DELETE does, so a
-- collected row records no marker.  It runs as the caller, whose
-- privileges and row security judge every row; never SECURITY DEFINER
-- (check-membership-writers.sh holds it to that).  It runs once per row
-- deleted, so every read in it is a probe by key, as in the collection
-- primitives it calls: enable_seqscan=off keeps a small or freshly built
-- table's estimates from choosing a scan of the topology for the lookup of
-- a node's relationships by each end.
CREATE OR REPLACE FUNCTION _pdb_membership_remove(
    p_kind     TEXT,
    p_id       BIGINT,
    p_graph_id INTEGER,
    p_collect  BOOLEAN
) RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_membership_remove'
LANGUAGE C VOLATILE
SET enable_seqscan = off;
COMMENT ON FUNCTION _pdb_membership_remove(TEXT, BIGINT, INTEGER, BOOLEAN) IS
'Removes a node''s (kind ''node'', with its relationships there) or a
relationship''s (kind ''edge'') membership of a graph, and with collect
deletes a row left in no graph.  Runs as the caller.  A restricted
session''s row left in no graph is refused.  Returns NULL, having changed
nothing, when the row was not a member of the graph; otherwise the
relationships whose membership went, for a node, or 1 for a relationship.';

-- Whether this transaction's delete has just taken the row out of a graph
-- (plexaridb.c, above the departure registry): the permission the
-- collection primitives pdb_scope_gc_node and pdb_scope_gc_edge ask for.
-- It reads only this backend's own registry, so every role may call it.
CREATE OR REPLACE FUNCTION _pdb_departure_collectable(p_rel REGCLASS, p_id BIGINT)
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_departure_collectable'
LANGUAGE C VOLATILE;
COMMENT ON FUNCTION _pdb_departure_collectable(REGCLASS, BIGINT) IS
'Whether this transaction''s delete has just taken row p_id of p_rel out of
a graph and not yet settled it: the collection primitives collect only such
a row.';

-- Clears pdb_default_graph_partial when the catalog holds only the default
-- graph and no node or relationship is outside it: a database whose
-- departed rows were deleted gets the single-graph path back.  Waits for
-- every transaction that departed a row to end.
CREATE OR REPLACE FUNCTION pdb_default_graph_rederive()
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_default_graph_rederive_pg'
LANGUAGE C;
REVOKE EXECUTE ON FUNCTION pdb_default_graph_rederive() FROM PUBLIC;
COMMENT ON FUNCTION pdb_default_graph_rederive() IS
'Clears the default-graph departure marker when no node or relationship is
outside the default graph and no named graph exists.  Returns whether the
database is on the single-graph path afterwards.  Reads both tables in full
when the marker is set and no departed row is found early, without
applying a policy, so row security cannot hide a departed row from it; only
the yes-or-no answer reaches the caller.  Must run under READ COMMITTED.';

-- Trigger: feed edge mutations into the delta buffer
-- Reads merge CSR + delta for always-correct results without full rebuild.
--
-- Bulk insert: in cache mode a loader can set
-- plexaridb.bulk_edge_insert='on' to skip the per-row delta append.  There
-- the delta is an optimization, not a requirement: the next
-- pdb_graph_store_build() rebuilds from the tables.  Skipping it avoids an
-- exclusive lock on a contended shared buffer for every row, which stalls
-- a large load.
-- STATEMENT-level: split into ins/del/upd.  Each variant iterates the
-- transition table in PL/pgSQL and calls pdb_graph_store_delta_add /
-- _remove per row.  The C-side work is still one call per edge; a
-- statement trigger pays the trigger dispatch once per statement instead
-- of once per row.
CREATE OR REPLACE FUNCTION pdb_graph_store_edge_delta_ins() RETURNS TRIGGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    r record;
BEGIN
    -- Bulk mode's skip applies in CACHE mode only.  In store mode the delta
    -- is the durable journal, and skipping it would make compaction silently
    -- lose these rows (refusing instead would break every internal loader
    -- that uses bulk mode as its documented fast path: mapped graphs,
    -- property-graph DDL).  Staging is safe to keep here because it is
    -- backend-LOCAL: entries accumulate in the writing backend and are
    -- published once, at commit, so the per-row shared-lock contention bulk
    -- mode exists to avoid does not arise -- a transaction pays one lock
    -- hold and one journal fsync at PRE_COMMIT regardless of row count.  A
    -- transaction too large for the journal is refused at publish, not
    -- silently dropped.
    IF current_setting('plexaridb.bulk_edge_insert', true) = 'on'
       AND current_setting('plexaridb.csr_wal_enabled', true) <> 'on' THEN
        RETURN NULL;
    END IF;
    FOR r IN SELECT from_node, to_node, NULL::text AS edge_type, edge_id, edge_type_id, graph_id, in_default FROM new_rows LOOP
        PERFORM pdb_graph_store_delta_add(r.from_node, r.to_node, r.edge_type, r.edge_id, r.edge_type_id, r.graph_id, r.in_default);
    END LOOP;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_graph_store_edge_delta_del() RETURNS TRIGGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    r record;
BEGIN
    -- Bulk mode's skip applies in CACHE mode only.  In store mode the delta
    -- is the durable journal, and skipping it would make compaction silently
    -- lose these rows (refusing instead would break every internal loader
    -- that uses bulk mode as its documented fast path: mapped graphs,
    -- property-graph DDL).  Staging is safe to keep here because it is
    -- backend-LOCAL: entries accumulate in the writing backend and are
    -- published once, at commit, so the per-row shared-lock contention bulk
    -- mode exists to avoid does not arise -- a transaction pays one lock
    -- hold and one journal fsync at PRE_COMMIT regardless of row count.  A
    -- transaction too large for the journal is refused at publish, not
    -- silently dropped.
    IF current_setting('plexaridb.bulk_edge_insert', true) = 'on'
       AND current_setting('plexaridb.csr_wal_enabled', true) <> 'on' THEN
        RETURN NULL;
    END IF;
    FOR r IN SELECT from_node, to_node, NULL::text AS edge_type, edge_id, edge_type_id, graph_id, in_default FROM old_rows LOOP
        PERFORM pdb_graph_store_delta_remove(r.from_node, r.to_node, r.edge_type, r.edge_id, r.edge_type_id, r.graph_id, r.in_default);
    END LOOP;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

-- enable_nestloop = off: both loops join old_rows to new_rows, through a
-- cursor costed for its first rows and in a plan the session keeps from the
-- first statement that fired it (scripts/check-transition-table-ctes.sh,
-- rule 2).
CREATE OR REPLACE FUNCTION pdb_graph_store_edge_delta_upd() RETURNS TRIGGER
SET search_path = plexaridb, pg_catalog, pg_temp
SET enable_nestloop = off
AS $$
DECLARE
    r record;
BEGIN
    -- Before the bulk-mode early return: the heap TIDs went stale
    -- whichever mode the writer is in.
    IF EXISTS (SELECT 1 FROM new_rows) THEN
        PERFORM pdb_graph_store_note_edge_update();
    END IF;
    -- Bulk mode's skip applies in CACHE mode only.  In store mode the delta
    -- is the durable journal, and skipping it would make compaction silently
    -- lose these rows (refusing instead would break every internal loader
    -- that uses bulk mode as its documented fast path: mapped graphs,
    -- property-graph DDL).  Staging is safe to keep here because it is
    -- backend-LOCAL: entries accumulate in the writing backend and are
    -- published once, at commit, so the per-row shared-lock contention bulk
    -- mode exists to avoid does not arise -- a transaction pays one lock
    -- hold and one journal fsync at PRE_COMMIT regardless of row count.  A
    -- transaction too large for the journal is refused at publish, not
    -- silently dropped.
    IF current_setting('plexaridb.bulk_edge_insert', true) = 'on'
       AND current_setting('plexaridb.csr_wal_enabled', true) <> 'on' THEN
        RETURN NULL;
    END IF;
    -- Old rows: remove deltas (only when endpoints, type, membership or
    -- provenance changed: the store carries the last two per entry)
    FOR r IN
        SELECT o.from_node, o.to_node, NULL::text AS edge_type, o.edge_id, o.edge_type_id,
               o.graph_id, o.in_default
        FROM old_rows o
        JOIN new_rows n ON n.edge_id = o.edge_id
        WHERE o.from_node <> n.from_node
           OR o.to_node   <> n.to_node
           OR o.edge_type_id <> n.edge_type_id
           OR o.graph_id <> n.graph_id
           OR o.in_default <> n.in_default
    LOOP
        PERFORM pdb_graph_store_delta_remove(r.from_node, r.to_node, r.edge_type, r.edge_id, r.edge_type_id, r.graph_id, r.in_default);
    END LOOP;
    -- New rows: add deltas (same condition)
    FOR r IN
        SELECT n.from_node, n.to_node, NULL::text AS edge_type, n.edge_id, n.edge_type_id,
               n.graph_id, n.in_default
        FROM new_rows n
        JOIN old_rows o ON o.edge_id = n.edge_id
        WHERE o.from_node <> n.from_node
           OR o.to_node   <> n.to_node
           OR o.edge_type_id <> n.edge_type_id
           OR o.graph_id <> n.graph_id
           OR o.in_default <> n.in_default
    LOOP
        PERFORM pdb_graph_store_delta_add(r.from_node, r.to_node, r.edge_type, r.edge_id, r.edge_type_id, r.graph_id, r.in_default);
    END LOOP;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS pdb_graph_store_edge_delta_ins ON pdb_edges_topology;
DROP TRIGGER IF EXISTS pdb_graph_store_edge_delta_del ON pdb_edges_topology;
DROP TRIGGER IF EXISTS pdb_graph_store_edge_delta_upd ON pdb_edges_topology;
-- No delta triggers on the topology: it is a pdb_graph_am table, and the
-- access method stages the delta itself.  The three functions above serve
-- a heap topology on its way through the migration.  They run
-- as the writing role and call the delta writers, which are the owner's
-- (revoked from PUBLIC below): a trigger that attaches them again needs
-- them SECURITY DEFINER, or every non-owner write is refused.

-- Rebuild clears the delta buffer (compaction)
CREATE OR REPLACE FUNCTION pdb_graph_store_rebuild() RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM pdb_graph_store_build();
    RETURN true;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_graph_store_rebuild() IS
'Rebuild the graph store from pdb_edges and clear the delta buffer (compaction).
Use after bulk loading or when delta buffer is large.';

COMMENT ON FUNCTION pdb_graph_store_info() IS
'Show graph store status including delta buffer size and compaction recommendation.';

-- ============================================================================
-- GAI (graph adjacency index) Expand counters — how often Cypher's Expand
-- operator read neighbors from the store without SQL, and how often it
-- fell back to SPI.  Session-local.
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_gai_stats_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_gai_hits_pg'
LANGUAGE C;

CREATE OR REPLACE FUNCTION pdb_gai_stats_misses()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_gai_misses_pg'
LANGUAGE C;

CREATE OR REPLACE FUNCTION pdb_gai_stats_reset()
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_gai_stats_reset_pg'
LANGUAGE C;

-- pdb_csr_expand — the set-returning function through which Expand's
-- generated SQL reads neighbors from the store instead of joining the edge
-- tables — and its session-local hit counter (reset together with the GAI
-- counters).  The 3-arg form is
-- dropped before the 4-arg form (dst_type) is created -- an overload would
-- make every existing 3-arg call ambiguous against the DEFAULT.
DROP FUNCTION IF EXISTS pdb_csr_expand(BIGINT[], TEXT, INTEGER);

-- Planner support function for pdb_csr_expand.  Must be created BEFORE
-- the function that names it in SUPPORT; internal-typed so only the
-- planner can invoke it.
CREATE OR REPLACE FUNCTION pdb_csr_expand_support(internal)
RETURNS internal
AS 'MODULE_PATHNAME', 'pdb_csr_expand_support'
LANGUAGE C STRICT IMMUTABLE PARALLEL SAFE;

COMMENT ON FUNCTION pdb_csr_expand_support(internal) IS
'Planner SUPPORT handler for pdb_csr_expand: estimates result rows as
anchor-array length times the CSR''s per-direction mean degree, instead
of the SRF default 1000 that is blind to whether the anchors are one
lateral node or a 19k-element frontier.  Only sound because the collapse
emitters no longer restate predicates the SRF enforces (see
collapse_csr_edge_relation).  Header statistics only — never loads the
store at plan time; declines (NULL) when the anchor count or the header
is unavailable.  Not callable directly.';

-- SUPPORT pdb_csr_expand_support: no ROWS clause, deliberately -- the
-- support function returns NULL when it cannot see the anchor
-- array, and the planner then falls back to prorows; a ROWS clause
-- would silently change that fallback (same rule as pdb_friends_within).
CREATE OR REPLACE FUNCTION pdb_csr_expand(
    src_ids BIGINT[],
    edge_type TEXT,
    dir INTEGER,
    dst_type TEXT DEFAULT NULL
)
RETURNS TABLE(from_node BIGINT, to_node BIGINT, edge_id BIGINT, edge_type TEXT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_csr_expand'
LANGUAGE C STABLE
SUPPORT pdb_csr_expand_support;

COMMENT ON FUNCTION pdb_csr_expand(BIGINT[], TEXT, INTEGER, TEXT) IS
'CSR-sourced topology relation for the Expand SQL surface: every adjacency
of src_ids in direction dir (0=outgoing, 1=incoming), optionally filtered
to one edge type, with pdb_edges column semantics. A pending edge op in
the delta is overlaid per source: a source the pending ops touch reads
its adjacency as the statement''s view of it, every other source its base
run. Refuses when the store is
missing, when a fold''s segments are pending, when the buffer was dropped
to the journal, under a read scope (a named graph, or the default graph
beside one: the overlay carries no membership), with a pending edge of a
type the loaded base cannot name, or while row security restricts the
caller on a graph table (the store applies no policy).  It returns topology only, so a
pending edge-property version does not stop it. Sources absent from the CSR with no
pending op of their own emit nothing. dst_type filters
neighbors by store-resident node type -- accepted only for labels the
build verified label-clean; others refuse and the caller keeps its heap
join. With dst_type a stale node epoch refuses, since the filter reads
node types from the base.';

-- The label-keyed section of the store: the nodes that carry a label,
-- answered from the base for every node that is not a touched node in the
-- statement's view, and from the node's current record for the rest.
-- PARALLEL RESTRICTED: a worker has no view of the leader's own staging.
CREATE OR REPLACE FUNCTION pdb_label_nodes(label TEXT)
RETURNS SETOF BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_label_nodes'
LANGUAGE C STABLE PARALLEL RESTRICTED;

COMMENT ON FUNCTION pdb_label_nodes(TEXT) IS
'The ids of the nodes whose node_labels array carries the label, under the
statement''s snapshot: the store''s label-keyed section for every node the
statement''s view does not touch, the current record for a node written,
changed or removed since the build.  The scan''s node source for
MATCH (n:Label).';

CREATE OR REPLACE FUNCTION pdb_node_has_label(node_id BIGINT, label TEXT)
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_node_has_label'
LANGUAGE C STABLE PARALLEL RESTRICTED;

COMMENT ON FUNCTION pdb_node_has_label(BIGINT, TEXT) IS
'Whether the node''s node_labels array carries the label, under the
statement''s snapshot; false for a node that does not exist.  The
bound-node label predicate.';

-- The CSR's typed degree and hot-key top-k as SQL primitives.  Both
-- make pdb_csr_expand's checks of whether the store can answer, and share
-- its read of the sub-range of a run that holds one edge type; neither
-- emits a row per edge.
CREATE OR REPLACE FUNCTION pdb_csr_degree_support(internal)
RETURNS internal
AS 'MODULE_PATHNAME', 'pdb_csr_degree_support'
LANGUAGE C STRICT IMMUTABLE PARALLEL SAFE;

COMMENT ON FUNCTION pdb_csr_degree_support(internal) IS
'Planner SUPPORT handler for pdb_csr_degree: one row per anchor, the
anchor count folded from the argument as pdb_csr_expand_support does.
Declines (NULL) when the anchors are unknowable.  Not callable directly.';

CREATE OR REPLACE FUNCTION pdb_csr_degree(
    src_ids BIGINT[],
    edge_type TEXT,
    dir INTEGER
)
RETURNS TABLE(node_id BIGINT, degree BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_csr_degree'
LANGUAGE C STABLE PARALLEL RESTRICTED
SUPPORT pdb_csr_degree_support;

-- PARALLEL RESTRICTED: it reads the store by node outside a store table's
-- scan, and a plan that scans none names no base for its workers nor ships
-- the transaction's uncommitted writes -- in a worker it counted a node's
-- degree without the transaction's own new relationship.  The leader runs
-- it; check-parallel-worker-base.sh rule 9 holds every PARALLEL SAFE
-- function that reads the store to the worker check.
COMMENT ON FUNCTION pdb_csr_degree(BIGINT[], TEXT, INTEGER) IS
'One row per source present in the graph store with its degree of the
given edge type and direction (0 = outgoing, 1 = incoming): the width of
the (type, dir) sub-range on a typed-run store, a counting scan of the
run otherwise.  Equal to count(*) of pdb_csr_expand grouped by source on
the same arguments, at the cost of a run-length read instead of a row per
edge.  Sources with no such edge report 0; ids absent from the store
report no row.  The same gate as pdb_csr_expand: a source the pending
edge ops touch is counted over the statement''s view of its adjacency;
a fold''s segments, a dropped
buffer, a set past the cap or row security on the caller refuse.  So does
any read scope -- a named graph, or the default graph beside one -- since
the width counts every graph''s edges: count those in SQL.';

CREATE OR REPLACE FUNCTION pdb_csr_topk_support(internal)
RETURNS internal
AS 'MODULE_PATHNAME', 'pdb_csr_topk_support'
LANGUAGE C STRICT IMMUTABLE PARALLEL SAFE;

COMMENT ON FUNCTION pdb_csr_topk_support(internal) IS
'Planner SUPPORT handler for pdb_csr_topk: rows = k when k is a plan-time
constant (the emission is k plus ties).  Not callable directly.';

-- The DROP removes a six-argument form without the key bound, so a call
-- with six arguments resolves to this function through its default.
DROP FUNCTION IF EXISTS pdb_csr_topk(BIGINT[], TEXT, INTEGER, TEXT, INTEGER, BOOLEAN);
CREATE OR REPLACE FUNCTION pdb_csr_topk(
    src_ids BIGINT[],
    edge_type TEXT,
    dir INTEGER,
    prop_key TEXT,
    k INTEGER,
    descending BOOLEAN DEFAULT true,
    key_bound BIGINT DEFAULT NULL
)
RETURNS TABLE(src_node BIGINT, dst_node BIGINT, edge_id BIGINT, key_value BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_csr_topk'
LANGUAGE C STABLE
SUPPORT pdb_csr_topk_support;

COMMENT ON FUNCTION pdb_csr_topk(BIGINT[], TEXT, INTEGER, TEXT, INTEGER, BOOLEAN, BIGINT) IS
'The top-k typed neighbors of a set of sources by a registered property
column (pdb_store_register_hot_property, captured at the last store
build): over the union of the sources'' neighbors of the given edge type
and direction, every neighbor whose key strictly beats the k-th key plus
every neighbor tying it, with the key value, so an ORDER BY / LIMIT above
it is exact under secondary keys.  With key_bound, only neighbors whose
key lies strictly inside it compete -- below it for a descending order,
above it for an ascending one -- so a `key < $bound ORDER BY key DESC
LIMIT k` is answered by one walk of the column.  A bounded heap over the column and a
second walk of the same typed sub-ranges; no heap row is read.  Raises
feature_not_supported when the key is not a registered clean column for
a reached neighbor''s node type, or when a reached value is the sentinel
(NULL, missing or non-integer at build time); the caller then sorts from
the heap.  Nodes written since the build, however many, read their key
through the statement''s view; a dropped buffer, a fold''s pending
segments, a read scope and row security on the caller refuse.  dst_node is the neighbor whichever
direction was asked.';

-- Heap-TID surface of the graph store: the heap TIDs it records for a
-- heap topology.
CREATE OR REPLACE FUNCTION pdb_graph_store_tids_fresh()
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_store_tids_fresh'
LANGUAGE C;

COMMENT ON FUNCTION pdb_graph_store_tids_fresh() IS
'True when the graph store carries heap TIDs (a build that scanned the
heap) that are still valid against live pdb_edges. False when the store
was compacted from the CSR (no heap tuples), or pdb_edges was
physically rewritten (VACUUM FULL / CLUSTER changes the relfilenumber and
dangles every stored TID).';

CREATE OR REPLACE FUNCTION pdb_graph_store_neighbor_tids(node_id BIGINT)
RETURNS TABLE(edge_id BIGINT, tid tid)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_store_neighbor_tids'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_graph_store_neighbor_tids(BIGINT) IS
'(edge_id, heap ctid) per adjacency entry of one node from the store''s
TID array. Refuses when TIDs are absent or stale rather than returning
danglers. Joined back to pdb_edges ON ctid, edge_id must agree row for
row — the TID correctness contract.';

CREATE OR REPLACE FUNCTION pdb_csr_topo_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_csr_topo_hits_pg'
LANGUAGE C;

CREATE OR REPLACE FUNCTION pdb_csr_topk_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_csr_topk_hits_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_csr_topk_hits() IS
'Per-backend count of expansions the CSR-topology tier served through
pdb_csr_topk: a single-hop expansion sort-limited by a registered column
of its destinations (ORDER BY m.key DESC LIMIT k, a `m.key < x` bound
taken into the walk).  The regress instrument for that shape.';

CREATE OR REPLACE FUNCTION pdb_csr_topk_id_reads()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_csr_topk_id_reads_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_csr_topk_id_reads() IS
'Per-backend count of neighbor ids pdb_csr_topk resolved from the store.
The walk reads an id only for a row it emits and for a neighbor the
statement''s view touched: every other entry is judged by its index and
its column value alone, so the count stays near the rows returned however
many entries the walk reads.  The regress instrument for that rule.';

CREATE OR REPLACE FUNCTION pdb_csr_topk_key_reads()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_csr_topk_key_reads_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_csr_topk_key_reads() IS
'Per-backend count of the entry keys pdb_csr_topk read, from a column or
through the statement''s view.  The walk reads each entry''s key once and
keeps, as it reads them, the entries that can still reach the k-th key, so
the count equals the entries walked.  The regress instrument for that
rule.';

CREATE OR REPLACE FUNCTION pdb_csr_label_elisions()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_label_elisions_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_csr_label_elisions() IS
'Session-local counter: how many label checks the CSR tier''s emitters
elided into store-resident type-id filters. The engagement proof
the elision''s own rule requires: correctness tests pass identically with
elision silently broken, so the regress differential asserts this counter
moved. Reset with pdb_gai_stats_reset().';

CREATE OR REPLACE FUNCTION pdb_anchored_hop_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_anchored_hops_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_anchored_hop_hits() IS
'Session-local counter: how many trailing Expand batches were served by
the anchored rewrite -- destination filter resolved first, edges
walked backward from that anchor set, semijoined against the frontier.
Returns rows identical to the forward plan, so this counter is the
required engagement proof. Reset with pdb_gai_stats_reset().';

CREATE OR REPLACE FUNCTION pdb_closure_split_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_closure_splits_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_closure_split_hits() IS
'Session-local counter: how many closure chains were compiled as an
intersection -- expanded from both ends of the anchor and met in the
middle -- instead of enumerated in full and filtered by a trailing
equality. Returns rows identical to the unsplit form, so this counter is
the required engagement proof. Reset with pdb_gai_stats_reset().';

CREATE OR REPLACE FUNCTION pdb_partial_collapse_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_partial_collapses_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_partial_collapse_hits() IS
'Session-local counter: how many hop chains were collapsed after
collection stopped at a MATCH-clause boundary, instead of the whole
collapse being abandoned there. pdb_csr_topo_hits() cannot prove this --
the unfused form runs the same hops as separate CSR expands and moves it
by the same amount. Reset with pdb_gai_stats_reset().';

CREATE OR REPLACE FUNCTION pdb_reverse_collapse_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_reverse_collapses_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_reverse_collapse_hits() IS
'Session-local counter: how many collapsed hop chains were driven from
the nodes matching a selective terminal property filter instead of from
the anchor array. pdb_csr_topo_hits() cannot prove this -- both
emissions ride the CSR form and move it identically. Reset with
pdb_gai_stats_reset().';

CREATE OR REPLACE FUNCTION pdb_native_chain_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_native_chains_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_native_chain_hits() IS
'Session-local counter: how many collapsed hop chains were executed
natively over the CSR (no SQL emitted). pdb_csr_topo_hits() cannot
prove this -- a native execution records no CSR-topology SQL hit at
all. Reset with pdb_gai_stats_reset().';

CREATE OR REPLACE FUNCTION pdb_native_topk_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_native_topk_pg'
LANGUAGE C;

CREATE OR REPLACE FUNCTION pdb_degree_two_hop_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_degree_two_hop_pg'
LANGUAGE C;

CREATE OR REPLACE FUNCTION pdb_csr_scan_entries()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_csr_scan_entries_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_csr_scan_entries() IS
'Session-local counter: CSR run entries examined by the native chain
executor and pdb_csr_expand. On a typed-run store a (type, dir)
request examines only its sub-range, so this is the proof that a typed
hop costs the type''s degree rather than the node''s. Reset with
pdb_gai_stats_reset().';

CREATE OR REPLACE FUNCTION pdb_native_frontier_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_native_frontier_pg'
LANGUAGE C;

CREATE OR REPLACE FUNCTION pdb_journal_dir_scans()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_journal_dir_scans_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_journal_dir_scans() IS
'Session-local counter: how many times this backend listed the graph
store directory to find the journal''s active segment. The answer is
cached and validated by two stats, so a transaction of any size costs a
handful of scans, never one per row; the delta-overflow regress test
holds that line.';

CREATE OR REPLACE FUNCTION pdb_delta_index_builds()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_delta_index_builds_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_delta_index_builds() IS
'Session-local counter: how many times this backend built its view of
the delta from scratch (the shared buffer, or the journal once the
buffer has dropped entries). The index outlives the transaction, and a
journal-backed one extends by the entries committed since its tail
instead of rebuilding, so a bulk load of N transactions costs one build,
not N; the delta-overflow regress test holds that line.';

CREATE OR REPLACE FUNCTION pdb_delta_index_extends()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_delta_index_extends_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_delta_index_extends() IS
'Session-local counter: how many times this backend extended its delta
index in place -- by the entries appended to the shared buffer since
the index''s snapshot, or committed to the journal since its tail --
where a rebuild would have read them all again.';

CREATE OR REPLACE FUNCTION pdb_delta_index_reuses()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_delta_index_reuses_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_delta_index_reuses() IS
'Session-local counter: how many times this backend reused its view of
the delta although the shared buffer had grown since the view was built,
because the snapshot asking could not see what grew it (the same xmin,
xmax, in-progress count and command id as at the build: no commit came
between). Under sustained writes the buffer grows between any two opens
and a key read opens the view per row; before this a scan copied and
sorted the whole buffer per row (the read-write measurement''s cliff).';

CREATE OR REPLACE FUNCTION pdb_etouched_rebuilds()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_etouched_rebuilds_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_etouched_rebuilds() IS
'Session-local counter: how many times this backend collected the
edge-touched set (the nodes whose adjacency pending edge operations
change) from its whole view of the delta: a new view of the delta, or
this transaction''s own writes changed. Reading the same view again
reuses the set, and a view extended in place extends it
(pdb_etouched_extends()).';

CREATE OR REPLACE FUNCTION pdb_etouched_extends()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_etouched_extends_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_etouched_extends() IS
'Session-local counter: how many times this backend extended its
edge-touched set by the entries its view of the delta gained in place,
instead of collecting it again from the whole view. Under sustained writes
the set was collected once per write a statement outlived, hundreds of
times per statement at 50 writes a second.';

CREATE OR REPLACE FUNCTION pdb_band_copies()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_band_copies_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_band_copies() IS
'Session-local counter: how many times a store walk read a node whose
adjacency pending edge operations change as a copy of the one band it
walks (the hop''s edge type and direction), not of the node''s whole run.
A node touched by one edge of another type used to be copied whole at
every hop that met it.';

CREATE OR REPLACE FUNCTION pdb_node_touched_rebuilds()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_node_touched_rebuilds_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_node_touched_rebuilds() IS
'Session-local counter: how many times this backend collected the set of
nodes written since the build (the node-touched set) from its whole view
of the delta, instead of extending the set it holds by the node entries
the view gained (pdb_node_touched_extends()).';

CREATE OR REPLACE FUNCTION pdb_node_touched_extends()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_node_touched_extends_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_node_touched_extends() IS
'Session-local counter: how many times this backend extended its
node-touched set by the node entries its view of the delta gained. The set
was collected, filtered and sorted on every read that asked for it.';

CREATE OR REPLACE FUNCTION pdb_node_touched_index_rebuilds()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_node_touched_index_rebuilds_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_node_touched_index_rebuilds() IS
'Session-local counter: how many times this backend derived the node-touched
set''s base indices (sorted, what pdb_csr_topk tests arrivals against) from
the whole set, instead of extending the array it holds by the node entries
its view gained (pdb_node_touched_index_extends()).';

CREATE OR REPLACE FUNCTION pdb_node_touched_index_extends()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_node_touched_index_extends_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_node_touched_index_extends() IS
'Session-local counter: how many times this backend extended the
node-touched set''s base indices by the node entries its view gained.
pdb_csr_topk mapped every touched node to its index and sorted them on
every call.';

CREATE OR REPLACE FUNCTION pdb_value_probe_evals()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_value_probe_evals_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_value_probe_evals() IS
'Session-local counter: how many nodes written since the build a value
probe (a node matched by an id or another registered key) checked under
its snapshot. With a value map (an index with no folded segments) a probe
checks the nodes some version of which carried the value, and also the
nodes whose base pair it must re-check, those with a version it could not
read, and its own transaction''s staged writes; without a value map it
checks every node written since the build.';

CREATE OR REPLACE FUNCTION pdb_value_map_decodes()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_value_map_decodes_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_value_map_decodes() IS
'Session-local counter: how many node versions written since the build
this backend read and decoded into the value maps the probes use -- once
per version for each probed key, not once per probe.';

CREATE OR REPLACE FUNCTION pdb_tam_node_scans()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_tam_node_scans'
LANGUAGE C;

COMMENT ON FUNCTION pdb_tam_node_scans() IS
'Session-local counter: how many table scans this backend opened on a
node-kind relation of the graph access method. A statement that probes
the node table by key opens none; a plan that walks it opens one per
statement, which at a million nodes made an edge insert cost 45 ms a
row. The access-method regress suite holds the line for the edge scope
trigger.';

CREATE OR REPLACE FUNCTION pdb_tam_node_props_reads()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_tam_node_props_reads'
LANGUAGE C;

COMMENT ON FUNCTION pdb_tam_node_props_reads() IS
'Session-local counter: how many node rows this backend built with their
properties -- every row a statement reading the properties column fetched
from the node table. A traversal that carries a node''s id to a limit and
fetches the survivors builds one row per survivor, not one per candidate.';

CREATE OR REPLACE FUNCTION pdb_cypher_sort_jsonb_compares()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_cypher_sort_jsonb_compares'
LANGUAGE C;

COMMENT ON FUNCTION pdb_cypher_sort_jsonb_compares() IS
'Session-local counter: how many comparisons this backend''s Cypher sorts
made between two JSONB values. A sort reads each row''s keys once and
compares strings, booleans and numbers as plain values; only lists, maps
and temporal values are compared as JSONB. An ORDER BY over number or
string keys adds none.';

CREATE OR REPLACE FUNCTION pdb_snapshot_graph_builds()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_snapshot_graph_builds'
LANGUAGE C;

COMMENT ON FUNCTION pdb_snapshot_graph_builds() IS
'Session-local counter: how many snapshot graphs this backend made, the base
plus a snapshot''s changes that whole-graph algorithms read when the base
alone does not answer.';

CREATE OR REPLACE FUNCTION pdb_cypher_sort_distinct_cuts()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_cypher_sort_distinct_cuts'
LANGUAGE C;

COMMENT ON FUNCTION pdb_cypher_sort_distinct_cuts() IS
'Session-local counter: how many of this backend''s Cypher sorts under
RETURN DISTINCT ... ORDER BY ... LIMIT k kept only the rows through the
k-th distinct sort key, so the projection and the DISTINCT read those rows
alone. The sort keys must each be a projected item.';

CREATE OR REPLACE FUNCTION pdb_cypher_sort_distinct_extends()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_cypher_sort_distinct_extends'
LANGUAGE C;

COMMENT ON FUNCTION pdb_cypher_sort_distinct_extends() IS
'Session-local counter: how many of this backend''s Cypher sorts under a
DISTINCT found fewer than k distinct keys among their first k rows, and
sorted the remaining rows after them to reach the k-th key.';

CREATE OR REPLACE FUNCTION pdb_topology_key_lookups()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_topology_key_lookups'
LANGUAGE C;

COMMENT ON FUNCTION pdb_topology_key_lookups() IS
'How many scans this session narrowed through a topology graph''s key map.';

CREATE OR REPLACE FUNCTION pdb_tam_topology_scans()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_tam_topology_scans'
LANGUAGE C;

COMMENT ON FUNCTION pdb_tam_topology_scans() IS
'Session-local counter: how many table scans this backend opened on the
edge topology of the graph access method. A probe by an endpoint opens
none; a per-row query the indexes cannot serve scans every edge once per
row, which made a node delete scan the whole topology.';

CREATE OR REPLACE FUNCTION pdb_neighbour_listings()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_neighbour_listings'
LANGUAGE C;

COMMENT ON FUNCTION pdb_neighbour_listings() IS
'Session-local counter: how many times this backend listed a named
graph''s edges for a walk. A walk on a named graph reads node by node
until it has made 2048 such reads, then lists the graph''s edges once.';

COMMENT ON FUNCTION pdb_native_frontier_hits() IS
'Session-local counter: how many natively executed chains were seeded
from a variable-length frontier of node ids (the var-expand ran as the
level loop inside the collapse, no frontier rows built). Reset with
pdb_gai_stats_reset().';

CREATE OR REPLACE FUNCTION pdb_native_fetch_nodes()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_native_fetch_nodes_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_native_fetch_nodes() IS
'Session-local counter: node ids the native chain executor fetched heap
properties for. The proof that property reads are bounded by the
emitted rows, not by the candidates or the frontier. Reset with
pdb_gai_stats_reset().';

CREATE OR REPLACE FUNCTION pdb_native_fetch_queries()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_native_fetch_queries_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_native_fetch_queries() IS
'Session-local counter: how many property fetches the native chain
executor sent through a query.  It reads its survivors'' nodes and edges
from the store directly when the caller may select the tables and no row
security applies; otherwise the query applies the caller''s policies.
Reset with pdb_gai_stats_reset().';

CREATE OR REPLACE FUNCTION pdb_hot_id_probe_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_hot_id_probe_hits_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_hot_id_probe_hits() IS
'Session-local counter: how many {id: N} probes resolved their property
arm from a registered hot id column instead of the GIN containment.
Reset with pdb_gai_stats_reset().';

CREATE OR REPLACE FUNCTION pdb_count_store_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_count_store_hits_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_count_store_hits() IS
'Session-local counter: how many counts were answered from the graph
store without building rows (a chained hop through the CSR SRF, a
var-expand frontier size, an edge-type tally). Reset with
pdb_gai_stats_reset().';

-- An edge's property container in the graph store.  A version rides the
-- delta and the journal (its bytes in the blob log beside the journal
-- segment) and is folded into the base's payload section at the next
-- build; the table access method over pdb_edge_payload is built on the
-- same surface.
-- A node's property container in the graph store.  For a node in the base,
-- a version rides the delta and the journal (its bytes in the blob log
-- beside the journal segment) and is folded into the base's node payload
-- section at the next build.  A node the delta holds as a record (written
-- since the last build) is written through the row's update, so its readers
-- read the write (check-node-props-primitive.sh).  A node carries no weight.
CREATE OR REPLACE FUNCTION pdb_node_props_write(node_id BIGINT, props JSONB)
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_node_props_write'
LANGUAGE C CALLED ON NULL INPUT;

COMMENT ON FUNCTION pdb_node_props_write(BIGINT, JSONB) IS
'Write a node''s properties in the graph store: they replace the node''s
current container at commit, as a version for a node in the base, and through
the row''s update for a node written since the last build (store mode; the node
must exist under the active snapshot).';

CREATE OR REPLACE FUNCTION pdb_node_props_delete(node_id BIGINT)
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_node_props_delete'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_node_props_delete(BIGINT) IS
'Remove a node''s properties: it carries none from this transaction''s commit
on (a tombstone for a node in the base, the row''s update for one written since
the last build).';

CREATE OR REPLACE FUNCTION pdb_node_props_read(node_id BIGINT)
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_node_props_read'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_node_props_read(BIGINT) IS
'The node''s properties under the active snapshot -- the node''s record when the
delta holds one, else this transaction''s own staged version, then the latest
published version the snapshot sees, then the base''s node payload section; NULL
when the node carries none.';

CREATE OR REPLACE FUNCTION pdb_edge_props_write(edge_id BIGINT, props JSONB, weight REAL DEFAULT NULL)
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_edge_props_write'
LANGUAGE C CALLED ON NULL INPUT;

COMMENT ON FUNCTION pdb_edge_props_write(BIGINT, JSONB, REAL) IS
'Stage a property version for an edge in the graph store: the properties
and the weight replace the edge''s current container at commit (store mode;
the edge must exist under the active snapshot).';

CREATE OR REPLACE FUNCTION pdb_edge_props_delete(edge_id BIGINT)
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_edge_props_delete'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_edge_props_delete(BIGINT) IS
'Stage a tombstone: the edge carries no properties and no weight from this
transaction''s commit on.';

CREATE OR REPLACE FUNCTION pdb_edge_props_read(edge_id BIGINT)
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_edge_props_read'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_edge_props_read(BIGINT) IS
'The edge''s properties under the active snapshot -- this transaction''s
own staged version first, then the latest published version the snapshot
sees, then the base''s payload section; NULL when the edge carries none.';

CREATE OR REPLACE FUNCTION pdb_edge_props_weight(edge_id BIGINT)
RETURNS REAL
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_edge_props_weight'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_edge_props_weight(BIGINT) IS
'The edge''s weight from its property container, NULL when unset.';

CREATE OR REPLACE FUNCTION pdb_graph_store_typed_runs()
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_typed_runs_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_graph_store_typed_runs() IS
'True when the loaded graph store keeps every run sorted by (edge type,
direction, neighbor), the layout the typed readers binary-search.';

CREATE OR REPLACE FUNCTION pdb_graph_store_run(node_id BIGINT)
RETURNS TABLE(pos INTEGER, edge_type TEXT, dir INTEGER, neighbor BIGINT, edge_id BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_run_pg'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_graph_store_run(BIGINT) IS
'One node''s CSR run in stored order: position, edge type, direction
(0 = outgoing, 1 = incoming), neighbor node id, edge id. A test and
operator surface for the run layout contract; not a query path.';

CREATE OR REPLACE FUNCTION pdb_graph_store_build_phases()
RETURNS TABLE(ord INTEGER, phase TEXT, seconds DOUBLE PRECISION, anon_mb BIGINT,
              anon_delta_mb BIGINT, file_mb BIGINT, swap_mb BIGINT, txn_mb BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_build_phases_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_graph_store_build_phases() IS
'The last pdb_graph_store_build() in this backend, phase by phase: the
seconds each phase took and, at its end, the process''s resident
anonymous, resident file-backed and swapped memory as the kernel counts
them (Linux; -1 elsewhere) beside the transaction''s own. The anonymous
figure is what a host fills with. An operator''s and a work order''s
surface for where a large build''s memory goes; not a query path.';

COMMENT ON FUNCTION pdb_degree_two_hop_hits() IS
'Session-local counter: how many count(DISTINCT dst) aggregates keyed by
the middle node''s property tuple were served by the two-hop degree arm
(the middle hop walked in the store from the rows one hop lower, the
degree read per node, keys fetched for the emitted groups only). A late
decline records nothing, so a differential of one is this arm and not
the tuple-key arm beneath it, which shares pdb_count_store_hits().
Reset with pdb_gai_stats_reset().';

COMMENT ON FUNCTION pdb_native_topk_hits() IS
'Session-local counter: how many natively executed chains bounded their
emission by a store-resident sort key (ORDER BY <registered property>
LIMIT k evaluated during the traversal, heap properties fetched for the
survivors only). pdb_native_chain_hits() cannot prove this -- a chain
that ran natively but emitted every candidate records that counter as
well. Reset with pdb_gai_stats_reset().';

CREATE OR REPLACE FUNCTION pdb_varexpand_level_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_varexpand_levels_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_varexpand_level_hits() IS
'Session-local counter: how many var-length expansions were served by
the dedup-safe level BFS -- eligible only when the planner
proved every destination is emitted at most once, so the per-path
walking engine''s bookkeeping is provably unobservable. Rows are
identical to the legacy engine''s; this counter is the required
engagement proof. Reset with pdb_gai_stats_reset().';

CREATE OR REPLACE FUNCTION pdb_edge_endpoint_types(edge_type TEXT, dst BOOLEAN)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_edge_endpoint_types_pg'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_edge_endpoint_types(TEXT, BOOLEAN) IS
'The store''s endpoint proof, readable: comma-joined node types that
appear as source (dst=false) or destination (dst=true) of the named edge
type''s built edges. NULL = unprovable (no store, type unknown,
or an endpoint had no verifiable type). The unlabeled-destination index
eligibility reads the same surface.';

CREATE OR REPLACE FUNCTION pdb_chain_fusion_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_chain_fusions_pg'
LANGUAGE C;

CREATE OR REPLACE FUNCTION pdb_subq_csr_probe_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_subq_csr_probes_pg'
LANGUAGE C;

CREATE OR REPLACE FUNCTION pdb_pattern_comp_native_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_pattern_comp_native_pg'
LANGUAGE C;

CREATE OR REPLACE FUNCTION pdb_gai_hub_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_gai_hub_hits_pg'
LANGUAGE C;

CREATE OR REPLACE FUNCTION pdb_bound_dst_anchor_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_bound_dst_anchors_pg'
LANGUAGE C;

CREATE OR REPLACE FUNCTION pdb_shortest_csr_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_shortest_csr_hits_pg'
LANGUAGE C;

CREATE OR REPLACE FUNCTION pdb_allsp_spi_dag_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_allsp_spi_dag_hits_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_allsp_spi_dag_hits() IS
'How many allShortestPaths searches the parent-aware SPI DAG engine
served (shapes the CSR branch declines: per-hop predicates, multi-type
unions, a pending property version of a base edge, or a read scope; a
pending edge at a walked node is otherwise read through the view).
Reset by pdb_gai_stats_reset().';

CREATE OR REPLACE FUNCTION pdb_chained_native_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_chained_native_hits_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_chained_native_hits() IS
'How many chained adjacent counts the CSR walk served in place of the
SQL label join (the count answers identically either way; only this
counter proves which engine ran). Reset by pdb_gai_stats_reset().';
CREATE OR REPLACE FUNCTION pdb_chain_frontier_fused_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_chain_frontier_fused_hits_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_chain_frontier_fused_hits() IS
'How many distinct chained counts took their frontier from the fused
level walk instead of materialized child rows (the count answers
identically either way; only this counter proves the rows were never
built). Reset by pdb_gai_stats_reset().';

CREATE OR REPLACE FUNCTION pdb_functional_count_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_functional_count_hits_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_functional_count_hits() IS
'How many chained counts were served from the store''s neighbor-type sub-bands
(and, under the functional-edge proof, with no dedup structure) instead
of iterating run entries. The count answers identically either way;
only this counter proves which walk ran. Reset by pdb_gai_stats_reset().';

CREATE OR REPLACE FUNCTION pdb_fof_meet_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_fof_meet_hits_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_fof_meet_hits() IS
'How many friend-of-friend interest meets (friends of friends, scored
by the interests they share with the start) the native set walk
served in place of the row pipeline. Reset by pdb_gai_stats_reset().';

CREATE OR REPLACE FUNCTION pdb_fof_anti_count_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_fof_anti_count_hits_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_fof_anti_count_hits() IS
'How many fof anti-join counts the native set walk served in place of
the row pipeline (the count answers identically either way; only this
counter proves which engine ran). Reset by pdb_gai_stats_reset().';

CREATE OR REPLACE FUNCTION pdb_native_eclass_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_native_eclass_hits_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_native_eclass_hits() IS
'How many quantified var-length counts classified their candidate
edges from hot edge pairs in C instead of SPI (the answer is
identical either way; only this counter proves which arm ran).
Reset by pdb_gai_stats_reset().';

CREATE OR REPLACE FUNCTION pdb_trail_tid_fetches()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_trail_tid_fetches_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_trail_tid_fetches() IS
'Session-local counter: distinct edges the var-length trail emitter
fetched by the graph store''s heap TIDs (ctid = ANY) under the store''s
freshness gate instead of by edge id through the B-tree.  The rows are
identical either way; only this counter proves which arm ran.  Reset
by pdb_gai_stats_reset().';

CREATE OR REPLACE FUNCTION pdb_dst_bitmap_paths()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_dst_bitmap_paths_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_dst_bitmap_paths() IS
'Session-local counter: passing paths whose destination the var-length
trail emitter marked in its CSR-index bitmap (the dense count-mode
regime) instead of resolving an ordinal per path.  The answer is
identical either way; only this counter proves which regime ran.  Reset
by pdb_gai_stats_reset().';

CREATE OR REPLACE FUNCTION pdb_count_dst_in_emitter()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_count_dst_in_emitter_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_count_dst_in_emitter() IS
'Session-local counter: distinct destinations the var-length trail
emitter counted for an ungrouped count(DISTINCT dst) directly above it,
without building a row per path.  The answer is identical either way;
only this counter proves which arm ran.  Reset by pdb_gai_stats_reset().';

CREATE OR REPLACE FUNCTION pdb_native_verdict_edges()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_native_verdict_edges_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_native_verdict_edges() IS
'Session-local counter: distinct edges whose pushed-quantifier verdict
the var-length trail emitter took from the graph store''s hot
edge-property pairs under the sole-reader proof, without fetching or
building the edge rows.  Rows are identical either way; only this
counter proves which arm ran.  Reset by pdb_gai_stats_reset().';

CREATE OR REPLACE FUNCTION pdb_edge_jsonb_check(edge_id BIGINT)
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_edge_jsonb_check'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_edge_jsonb_check(BIGINT) IS
'Diagnostic: builds the edge''s JSONB from its stored row on both arms
of plexaridb.edge_jsonb_direct -- the direct binary-layout writer and
the general parse-state builder -- and returns whether the bytes are
identical.  NULL when no edge has that id.';

CREATE OR REPLACE FUNCTION pdb_node_jsonb_check(node_id BIGINT)
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_node_jsonb_check'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_node_jsonb_check(BIGINT) IS
'Diagnostic: builds the node''s JSONB from its stored row on both arms
of plexaridb.node_jsonb_direct -- the direct binary-layout writer and
the general parse-state builder -- and returns whether the bytes are
identical.  NULL when no node has that id.';

CREATE OR REPLACE FUNCTION pdb_jsonb_direct_verified()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_jsonb_direct_verified'
LANGUAGE C;

COMMENT ON FUNCTION pdb_jsonb_direct_verified() IS
'Session-local counter: JSONB objects (nodes, relationships, result
rows) that plexaridb.jsonb_direct_verify built on both arms and found
byte-identical; a difference raises an error instead of counting.';

CREATE OR REPLACE FUNCTION pdb_scan_probes()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_scan_probes'
LANGUAGE C;

COMMENT ON FUNCTION pdb_scan_probes() IS
'Session-local counter: labeled scans with a pushed property equality
that ran the bounded label probe (plexaridb.scan_probe).';

CREATE OR REPLACE FUNCTION pdb_key_probe_batch_rows()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_key_probe_batch_rows'
LANGUAGE C;

COMMENT ON FUNCTION pdb_key_probe_batch_rows() IS
'Session-local counter: rows of a correlated MATCH whose node lookup by
key was answered from one query for many rows
(plexaridb.batch_key_probes).';

CREATE OR REPLACE FUNCTION pdb_scan_probe_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_scan_probe_hits'
LANGUAGE C;

COMMENT ON FUNCTION pdb_scan_probe_hits() IS
'Session-local counter: probes that resolved on the label-filter arm --
a pushed LIMIT filled from the probe, or an unlimited scan whose probe
hit rate reached plexaridb.scan_probe_min_hit_pct.  Rows are identical
either way; only the counters prove which arm ran.';

CREATE OR REPLACE FUNCTION pdb_edge_quant_decided_rows()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_edge_quant_decided_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_edge_quant_decided_rows() IS
'Session-local counter: rows the var-length trail emitter decided under
a pushed edge quantifier (any/all/none/single over the relationship
list, one verdict per distinct edge) instead of the Filter deciding
them per row.  The rows are identical either way; only this counter
proves which arm ran.  Reset by pdb_gai_stats_reset().';

CREATE OR REPLACE FUNCTION pdb_varexpand_trail_floor(
    src BIGINT, min_hops INT, max_hops INT,
    direction TEXT DEFAULT 'both', edge_types TEXT[] DEFAULT NULL)
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_varexpand_trail_floor_pg'
LANGUAGE C CALLED ON NULL INPUT;

COMMENT ON FUNCTION pdb_varexpand_trail_floor(BIGINT, INT, INT, TEXT, TEXT[]) IS
'The floor the row-path var-length DFS consults before it enumerates:
per-depth trail counts of the CSR''s simple view (parallel edges
collapsed, self-loops dropped) from src under the given direction
(''out'' or ''outgoing'', ''in'' or ''incoming'', ''both'', in any
letter case; NULL or any other value is an error) and edge types (NULL =
every type), exact
to depth 4 and a floor beyond.  {"trails": [t1, t2, t3, t4],
"emitted": paths at depths >= min_hops, "depth": depths computed,
"exact": nothing was dropped so the counts equal the DFS''s,
"overflow": a count saturated}.  NULL when the CSR cannot serve
(not loaded, delta or segments pending) or a type is unknown.';



CREATE OR REPLACE FUNCTION pdb_anchored_skip_hits()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_anchored_skips_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_anchored_skip_hits() IS
'Session-local counter: anchored-rewrite attempts skipped because the same
structural shape already refused. The anchored SQL has no restriction to
the source set, so a shape with no serving index scans the label
graph-wide and then discards the result, which costs far more than the
forward plan on a large label; the skip keeps a session from paying it
twice for one shape. Rows are identical
either way (the forward plan runs), so this counter is the engagement
proof. Reset by pdb_gai_stats_reset().';

COMMENT ON FUNCTION pdb_shortest_csr_hits() IS
'Session-local counter: shortestPath searches served by the graph store''s
search instead of the per-level SPI BFS, which reads every frontier
node''s properties. Rows are identical either way, so this counter is the engagement
proof. Reset by pdb_gai_stats_reset().';

COMMENT ON FUNCTION pdb_bound_dst_anchor_hits() IS
'Session-local counter: multihop-collapse executions whose final hop was
anchored at the already-bound destination set instead of enumerating the
previous hop''s full neighborhood and filtering afterwards; each row
still pairs only with its own bound destination. Reset by
pdb_gai_stats_reset().';

COMMENT ON FUNCTION pdb_subq_csr_probe_hits() IS
'Session-local counter: pattern-predicate / EXISTS existence probes with
both endpoints bound that were served from the CSR adjacency run instead
of per-row SQL, which would parse and plan a statement for every
outer row. Same boolean either way; this counter is the engagement
proof, and pdb_gai_stats_reset() clears it.';

COMMENT ON FUNCTION pdb_pattern_comp_native_hits() IS
'Session-local counter: pattern comprehensions whose path count was
walked over the graph store''s typed runs with no SQL (a literal map, no
WHERE, every hop directed and typed). The list is the same either way;
this counter is the engagement proof, including under pending edge ops,
where a touched node''s adjacency is read as the view''s copy. Reset by
pdb_gai_stats_reset().';

COMMENT ON FUNCTION pdb_gai_hub_hits() IS
'Session-local counter: literal-anchored hub aggregates (a hub of degree
100 or more, count(DISTINCT x) grouped by a hop''s property) served by
the graph-store walk instead of SPI. The rows are the same either way;
the counter is the engagement proof, and its NOT moving after a pending
edge op at a walked node is the decline''s. Reset by
pdb_gai_stats_reset().';

COMMENT ON FUNCTION pdb_chain_fusion_hits() IS
'Session-local counter: how many VarExpand->Expand chains were served
fused -- the level-BFS frontier collected as a hash, the
anchored trailing hop semijoined against it, and only surviving rows
materialized. Rows are identical to the unfused pipeline''s; this
counter is the required engagement proof (the fused path bypasses the
level and anchored counters). Reset with pdb_gai_stats_reset().';

COMMENT ON FUNCTION pdb_csr_topo_hits() IS
'Session-local counter: how many Cypher Expand executions were served by the
CSR-topology SQL tier (plexaridb.expand_csr_topology). Reset together with
the GAI counters via pdb_gai_stats_reset().';

CREATE OR REPLACE FUNCTION pdb_memory_budget_mb()
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_memory_budget_mb_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_memory_budget_mb() IS
'The memory budget the Cypher executor''s materialization guards enforce, in
MB: plexaridb.max_memory_mb when set above 0, otherwise the documented
auto-detection (total or container-limited memory times
plexaridb.memory_safety_factor, floored at 512).';

CREATE OR REPLACE FUNCTION pdb_gai_stats(
    OUT hits BIGINT,
    OUT misses BIGINT
) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT pdb_gai_stats_hits(), pdb_gai_stats_misses();
$$ LANGUAGE SQL STABLE;

COMMENT ON FUNCTION pdb_gai_stats() IS
'Session-local counters: how many Cypher Expand calls took the GAI zero-SQL
fast path (hits) vs. fell through to SPI (misses). Use pdb_gai_stats_reset()
to zero the counters.';

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_dfs_traversal(
    start_node BIGINT,
    max_depth INTEGER DEFAULT 5
) RETURNS BIGINT[]
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'dfs_traversal_pg'
LANGUAGE C STRICT;

CREATE OR REPLACE FUNCTION pdb_find_shortest_path(
    start_node BIGINT,
    target_node BIGINT
) RETURNS BIGINT[]
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'find_shortest_path_pg'
LANGUAGE C STRICT;

-- Shortest path over one relationship type, walked in the graph
-- store.  The type has no default: a two-argument call is the untyped
-- path above.
CREATE OR REPLACE FUNCTION pdb_find_shortest_path(
    start_node BIGINT,
    target_node BIGINT,
    edge_type TEXT
) RETURNS BIGINT[]
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_find_shortest_path64'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_find_shortest_path(BIGINT, BIGINT, TEXT) IS
'One shortest path of up to six typed hops between two nodes, walked
over the graph store (NULL when none). A pending edge op at a walked
node is read through the statement''s view, and a node written since the
build through the snapshot graph; the walk refuses when the pending ops cannot be overlaid at all (a fold''s segments, a
dropped buffer, a read scope), or while row security restricts the caller
on a graph table (the store applies no policy).';

-- ============================================================================
-- GraphReader test wrappers
--
-- Direct unit-style access to the GraphReader implementations.  Used by
-- test/sql/plexaridb_graph_reader.sql to verify CSR / heap / null
-- readers produce correct rows independently of the Cypher exec_expand
-- path.
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_graph_reader_test_csr(
    src       BIGINT,
    edge_type TEXT DEFAULT NULL,
    OUT neighbor   BIGINT,
    OUT edge_type_out TEXT
) RETURNS SETOF RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_reader_test_csr'
LANGUAGE C;

CREATE OR REPLACE FUNCTION pdb_graph_reader_test_heap(
    src       BIGINT,
    edge_type TEXT,
    OUT neighbor   BIGINT,
    OUT edge_type_out TEXT
) RETURNS SETOF RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_reader_test_heap'
LANGUAGE C STRICT;

CREATE OR REPLACE FUNCTION pdb_graph_reader_test_null()
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_reader_test_null'
LANGUAGE C STRICT;

CREATE OR REPLACE FUNCTION pdb_graph_reader_test_overlay(
    src       BIGINT,
    edge_type TEXT DEFAULT NULL,
    OUT neighbor      BIGINT,
    OUT edge_type_out TEXT,
    OUT edge_id       BIGINT
) RETURNS SETOF RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_reader_test_overlay'
LANGUAGE C;

-- The publish's counters, per backend: commits that published staged
-- entries, blob records written, blob-log fsyncs and journal fsyncs; then
-- the database's store's flushes, whoever ran them -- a backend's own
-- counters miss a flush the store flusher ran for its commit.  A commit's
-- blob records share one fsync.
CREATE OR REPLACE FUNCTION pdb_store_publish_stats(
    OUT publishes       BIGINT,
    OUT blob_records    BIGINT,
    OUT blob_fsyncs     BIGINT,
    OUT journal_fsyncs  BIGINT,
    OUT group_joined    BIGINT,
    OUT group_led       BIGINT,
    OUT store_blob_fsyncs    BIGINT,
    OUT store_journal_fsyncs BIGINT
) RETURNS RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_store_publish_stats'
LANGUAGE C;

COMMENT ON FUNCTION pdb_store_publish_stats() IS
'This backend''s store publish counters: commits that published staged
entries, blob records written (node and edge property versions), blob-log
fsyncs and delta sidecar fsyncs. A commit''s blob records share one fsync.
group_joined: commits another backend published with its own; group_led:
commits of other backends this one published (plexaridb.csr_group_publish).
store_blob_fsyncs, store_journal_fsyncs: this database''s store''s blob-log
and sidecar fsyncs since the store was bound, whoever ran them -- this
backend, another, or the store flusher; NULL to a role without
pg_read_all_stats, since they count every session''s writes, and NULL
where the database has no store bound.';

CREATE OR REPLACE FUNCTION pdb_delta_read_stats(
    OUT node_merges         BIGINT,
    OUT blob_window_reads   BIGINT,
    OUT blob_window_served  BIGINT,
    OUT index_clones        BIGINT,
    OUT position_merges     BIGINT
) RETURNS RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_delta_read_stats'
LANGUAGE C;

COMMENT ON FUNCTION pdb_delta_read_stats() IS
'This backend''s delta read counters: merges of new node entries into its
index''s sorted positions (plexaridb.delta_index_tail), reads of a window
of a version log, versions served from a window already read, indexes
cloned for a new snapshot while a cursor held the one before, and merges of
the newest relationship entries into the sorted positions by owner and by
relationship.';

CREATE OR REPLACE FUNCTION pdb_graph_reader_stats(
    OUT gai_hits          BIGINT,
    OUT gai_misses        BIGINT,
    OUT reader_csr_hits   BIGINT,
    OUT reader_overlay_hits BIGINT
) RETURNS RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_reader_stats'
LANGUAGE C;

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_store_register_node_column(
    p_node_type TEXT, p_key TEXT, p_kind TEXT DEFAULT 'int64')
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
LANGUAGE sql AS $$
    INSERT INTO pdb_store_node_columns (node_type, prop_key, kind)
    VALUES (p_node_type, p_key, p_kind)
    ON CONFLICT (node_type, prop_key) DO UPDATE SET kind = EXCLUDED.kind;
$$;

COMMENT ON FUNCTION pdb_store_register_node_column(TEXT, TEXT, TEXT) IS
'Register a (node type, property key, kind) for typed columnar capture at
the next pdb_graph_store_build. The column is dense over
the type''s range of the sorted node index; a node whose every property is
a registered column of its type then carries no payload record and its
container is assembled from the columns on read. Kinds: int64 (exact
integers), str (a string block), interned (a dictionary).';

-- A declared node property index: the typed column, and the value-sorted
-- pairs over the type that the lookups read, both from the next build.
-- A declaration notes itself for the janitor, which builds the store after
-- the declaration commits (plexaridb.csr_janitor_build_indexes).
CREATE OR REPLACE FUNCTION _pdb_store_note_index_declared()
RETURNS VOID
AS 'MODULE_PATHNAME', 'pdb_store_note_index_declared'
LANGUAGE C VOLATILE;
REVOKE EXECUTE ON FUNCTION _pdb_store_note_index_declared() FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_store_register_node_index(
    p_node_type TEXT, p_key TEXT, p_kind TEXT DEFAULT 'int64')
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
LANGUAGE sql AS $$
    INSERT INTO pdb_store_node_columns (node_type, prop_key, kind)
    VALUES (p_node_type, p_key, p_kind)
    ON CONFLICT (node_type, prop_key) DO UPDATE SET kind = EXCLUDED.kind;
    INSERT INTO pdb_store_node_indexes (node_type, prop_key)
    VALUES (p_node_type, p_key)
    ON CONFLICT DO NOTHING;
    SELECT _pdb_store_note_index_declared();
$$;

COMMENT ON FUNCTION pdb_store_register_node_index(TEXT, TEXT, TEXT) IS
'Register a (node type, property key, kind) as a typed column AND declare
its value-sorted pairs, captured at the next pdb_graph_store_build (the
janitor runs one after the registration commits, under
plexaridb.csr_janitor_build_indexes): an int64 column''s (value, index)
sorted by value, a str or interned column''s indexes sorted by the
column''s bytes.  pdb_store_node_lookup answers an equality or a range from
them.';

-- What CREATE INDEX and a uniqueness constraint declare.  A column registered
-- already keeps its kind, and an index registered by function takes the name.
CREATE OR REPLACE FUNCTION _pdb_store_declare_node_index(
    p_name TEXT, p_node_type TEXT, p_key TEXT, p_type TEXT DEFAULT 'RANGE', p_owner TEXT DEFAULT NULL)
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
LANGUAGE sql AS $$
    INSERT INTO pdb_store_node_columns (node_type, prop_key, kind)
    VALUES (p_node_type, p_key, 'auto')
    ON CONFLICT (node_type, prop_key) DO NOTHING;
    INSERT INTO pdb_store_node_indexes (node_type, prop_key, index_name, index_type, owning_constraint)
    VALUES (p_node_type, p_key, p_name, p_type, p_owner)
    ON CONFLICT (node_type, prop_key) DO UPDATE
        SET index_name = EXCLUDED.index_name, index_type = EXCLUDED.index_type,
            owning_constraint = EXCLUDED.owning_constraint
        WHERE pdb_store_node_indexes.index_name IS NULL;
    SELECT _pdb_store_note_index_declared();
$$;

-- The build settles an 'auto' column from a sample of its values: every one an
-- integer, int64; every one a string, str.  No values, or a mix the store has
-- no kind for, leave it 'auto', and the build captures nothing for it.
CREATE OR REPLACE FUNCTION _pdb_store_resolve_index_kinds()
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
LANGUAGE plpgsql AS $$
DECLARE
    r    record;
    k    text;
BEGIN
    FOR r IN SELECT node_type, prop_key FROM pdb_store_node_columns WHERE kind = 'auto' LOOP
        SELECT CASE WHEN bool_and(jsonb_typeof(v) = 'string') THEN 'str'
                    WHEN bool_and(jsonb_typeof(v) = 'number' AND v::text ~ '^-?[0-9]+$') THEN 'int64'
               END
          INTO k
          FROM (SELECT properties -> r.prop_key AS v
                  FROM pdb_nodes
                 WHERE node_type = r.node_type AND properties ? r.prop_key
                 LIMIT 100000) s;
        IF k IS NOT NULL THEN
            UPDATE pdb_store_node_columns SET kind = k
             WHERE node_type = r.node_type AND prop_key = r.prop_key;
        END IF;
    END LOOP;
END $$;

-- SHOW INDEXES' state: whether the loaded store holds this index's pairs.
CREATE OR REPLACE FUNCTION pdb_store_node_index_online(node_type TEXT, key TEXT)
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_store_node_index_online'
LANGUAGE C STABLE STRICT PARALLEL RESTRICTED;

COMMENT ON FUNCTION pdb_store_node_index_online(TEXT, TEXT) IS
'True when the loaded store holds clean value-sorted pairs for the node type and
key, so a lookup reads the index. False until a build has captured it, and for a
role row security restricts, which reads no store.';

-- The lookups: the section for every base node that is not a touched node
-- in the statement's view, the current record for the rest; default-graph
-- members only.  An undeclared, unbuilt or dirty column is an ERROR, never
-- an empty set.
-- PARALLEL RESTRICTED: a worker has no view of the leader's own staging.
CREATE OR REPLACE FUNCTION pdb_store_node_lookup(node_type TEXT, key TEXT, lo BIGINT, hi BIGINT)
RETURNS SETOF BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_store_node_lookup_int64'
LANGUAGE C STABLE PARALLEL RESTRICTED;

COMMENT ON FUNCTION pdb_store_node_lookup(TEXT, TEXT, BIGINT, BIGINT) IS
'The ids of the default-graph nodes of the type whose int64 property is
between lo and hi (inclusive), from the store''s value-sorted pairs for
every node the statement''s view does not touch and from the current record
for the rest. The column must be declared with
pdb_store_register_node_index and captured clean by the last build.';

CREATE OR REPLACE FUNCTION pdb_store_node_lookup(node_type TEXT, key TEXT, value TEXT)
RETURNS SETOF BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_store_node_lookup_str'
LANGUAGE C STABLE PARALLEL RESTRICTED;

COMMENT ON FUNCTION pdb_store_node_lookup(TEXT, TEXT, TEXT) IS
'The ids of the default-graph nodes of the type whose str or interned
property equals the value, from the store''s value-sorted pairs and the
current records of the nodes the statement''s view touches. Equality only:
the pairs are in byte order.';

-- One key of a node's properties, read from the store without assembling
-- the container: a covered base node answers from its type's
-- column for the key, any other node from its record or version -- the
-- value properties -> key / properties ->> key gives, in every case.
-- No SET search_path on these: they are C functions that resolve no SQL
-- name (no SPI, no catalog lookup by name), and a SET clause makes every
-- call go through the GUC save-and-restore path -- a per-call cost several
-- times the function's own, on a function the planner substitutes for
-- every key read of every row.  SEC-14 (docs/security/playbook.md) is
-- about name resolution at execution, which these do none of.
--
-- pdb_node_key / pdb_node_key_text read any node by id, so they refuse
-- while row security restricts the caller, like every store reader.  The
-- planner rewrites properties -> key / ->> key on a store-backed node
-- table (plexaridb.node_key_rewrite) into the scan readers instead, which
-- take a pdb_scan_token: a type SQL cannot make a value of, so only the
-- planner's own call reads -- the property of the row its scan produced.
CREATE OR REPLACE FUNCTION pdb_node_key(node_id BIGINT, key TEXT)
RETURNS JSONB
AS 'MODULE_PATHNAME', 'pdb_node_key'
LANGUAGE C STABLE STRICT PARALLEL RESTRICTED COST 5;

COMMENT ON FUNCTION pdb_node_key(BIGINT, TEXT) IS
'The value of one key of a node''s properties as jsonb (what properties -> key gives), read from the store without assembling the container: NULL when the node or the key is absent.  Refused under row security.';

CREATE OR REPLACE FUNCTION pdb_node_key_text(node_id BIGINT, key TEXT)
RETURNS TEXT
AS 'MODULE_PATHNAME', 'pdb_node_key_text'
LANGUAGE C STABLE STRICT PARALLEL RESTRICTED COST 5;

COMMENT ON FUNCTION pdb_node_key_text(BIGINT, TEXT) IS
'The value of one key of a node''s properties as text (what properties ->> key gives), read from the store without assembling the container: NULL when the node or the key is absent or the value is null.  Refused under row security.';

-- pdb_scan_token: the planner's mark on the scan readers' calls.  Its
-- input raises, it has no binary input or output, no cast, and USAGE is
-- withheld from PUBLIC, so no table, domain, function or cast can name it:
-- SQL can write only a NULL of it.  The value is no secret (EXPLAIN
-- VERBOSE shows it); that SQL cannot make one is the whole point.
CREATE TYPE pdb_scan_token;
CREATE OR REPLACE FUNCTION pdb_scan_token_in(cstring)
RETURNS pdb_scan_token
AS 'MODULE_PATHNAME', 'pdb_scan_token_in'
LANGUAGE C IMMUTABLE STRICT;
CREATE OR REPLACE FUNCTION pdb_scan_token_out(pdb_scan_token)
RETURNS cstring
AS 'MODULE_PATHNAME', 'pdb_scan_token_out'
LANGUAGE C IMMUTABLE STRICT;
CREATE TYPE pdb_scan_token (
    INPUT = pdb_scan_token_in,
    OUTPUT = pdb_scan_token_out,
    INTERNALLENGTH = 4,
    PASSEDBYVALUE,
    ALIGNMENT = int4
);
REVOKE USAGE ON TYPE pdb_scan_token FROM PUBLIC;

-- The planner's targets: the key of the row its scan produced.  STRICT, so
-- a call written in SQL, which can pass only a NULL token, answers NULL.
CREATE OR REPLACE FUNCTION pdb_node_key_scan(node_id BIGINT, key TEXT,
                                             token pdb_scan_token)
RETURNS JSONB
AS 'MODULE_PATHNAME', 'pdb_node_key_scan'
LANGUAGE C STABLE STRICT PARALLEL RESTRICTED COST 5;

COMMENT ON FUNCTION pdb_node_key_scan(BIGINT, TEXT, pdb_scan_token) IS
'The planner''s read of properties -> key for the row its scan produced (plexaridb.node_key_rewrite); not callable from SQL with a token.';

CREATE OR REPLACE FUNCTION pdb_node_key_scan_text(node_id BIGINT, key TEXT,
                                                  token pdb_scan_token)
RETURNS TEXT
AS 'MODULE_PATHNAME', 'pdb_node_key_scan_text'
LANGUAGE C STABLE STRICT PARALLEL RESTRICTED COST 5;

COMMENT ON FUNCTION pdb_node_key_scan_text(BIGINT, TEXT, pdb_scan_token) IS
'The planner''s read of properties ->> key for the row its scan produced (plexaridb.node_key_rewrite); not callable from SQL with a token.';

-- The planner's target for properties -> key = value inside a row-security
-- policy: the comparison as one call, so that its support function can
-- estimate it as the comparison written (a call on the token has no
-- statistics of its own).  STRICT on the token like the readers above; a
-- key the node lacks answers NULL, as = does.
CREATE OR REPLACE FUNCTION pdb_node_key_scan_eq_support(internal)
RETURNS internal
AS 'MODULE_PATHNAME', 'pdb_node_key_scan_eq_support'
LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;

COMMENT ON FUNCTION pdb_node_key_scan_eq_support(internal) IS
'Planner support for pdb_node_key_scan_eq: estimates the call as properties -> key = value over the same table, under PostgreSQL''s own rules for statistics.';

CREATE OR REPLACE FUNCTION pdb_node_key_scan_eq(node_id BIGINT, key TEXT,
                                                token pdb_scan_token, value JSONB)
RETURNS BOOLEAN
AS 'MODULE_PATHNAME', 'pdb_node_key_scan_eq'
LANGUAGE C STABLE STRICT PARALLEL RESTRICTED COST 5
SUPPORT pdb_node_key_scan_eq_support;

COMMENT ON FUNCTION pdb_node_key_scan_eq(BIGINT, TEXT, pdb_scan_token, JSONB) IS
'The planner''s test of properties -> key = value inside a row-security policy, for the row its scan produced (plexaridb.node_key_rewrite); not callable from SQL with a token.';

-- The same test where the policy's value is the setting as
-- current_setting(name, true) reads it, converted with to_jsonb: the call
-- reads the setting by name once a row, as current_setting would, and
-- builds the jsonb only when the setting's value changes.
CREATE OR REPLACE FUNCTION pdb_node_key_scan_eq_setting(node_id BIGINT, key TEXT,
                                                        token pdb_scan_token, name TEXT)
RETURNS BOOLEAN
AS 'MODULE_PATHNAME', 'pdb_node_key_scan_eq_setting'
LANGUAGE C STABLE STRICT PARALLEL RESTRICTED COST 5
SUPPORT pdb_node_key_scan_eq_support;

COMMENT ON FUNCTION pdb_node_key_scan_eq_setting(BIGINT, TEXT, pdb_scan_token, TEXT) IS
'The planner''s test of properties -> key = to_jsonb(current_setting(name, true)) inside a row-security policy, for the row its scan produced (plexaridb.node_key_rewrite); not callable from SQL with a token.';

-- The Cypher engine's tenant filter: jsonb's =, as a call so that its
-- support function can estimate the filter from the statistics on the
-- tenant key (an = on the key rewrite's read has none).  It admits and
-- refuses exactly the rows = does; not LEAKPROOF, so it stays behind a
-- row-security policy's own quals as = does.
CREATE OR REPLACE FUNCTION pdb_scope_key_eq_support(internal)
RETURNS internal
AS 'MODULE_PATHNAME', 'pdb_scope_key_eq_support'
LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;

COMMENT ON FUNCTION pdb_scope_key_eq_support(internal) IS
'Planner support for pdb_scope_key_eq: estimates the Cypher engine''s tenant filter as properties -> key = value over the same node table, and counts the tenant once where the table''s row-security policy already compares the key.';

CREATE OR REPLACE FUNCTION pdb_scope_key_eq(a JSONB, b JSONB)
RETURNS BOOLEAN
AS 'MODULE_PATHNAME', 'pdb_scope_key_eq'
LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE
SUPPORT pdb_scope_key_eq_support;

COMMENT ON FUNCTION pdb_scope_key_eq(JSONB, JSONB) IS
'a = b for jsonb; the Cypher engine writes its tenant filter with it so that the planner can estimate the filter.';


CREATE OR REPLACE FUNCTION pdb_store_register_hot_property(
    p_key TEXT, p_node_type TEXT)
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
LANGUAGE sql AS $$
    INSERT INTO pdb_store_hot_properties (prop_key, node_type)
    VALUES (p_key, p_node_type)
    ON CONFLICT DO NOTHING;
$$;

COMMENT ON FUNCTION pdb_store_register_hot_property(TEXT, TEXT) IS
'Register a (property key, node type) pair for store-resident columnar
capture at the next pdb_graph_store_build. Capture is bounded
by MAX_HOT_PROPS (8); registration order is (prop_key, node_type).
Values must be exact int64 numbers to be provably servable -- one
non-conforming number marks the property dirty and store-side
evaluation refuses for it (the SQL predicate remains the belt).';

CREATE OR REPLACE FUNCTION pdb_store_hot_prop_report()
RETURNS TABLE(prop_key TEXT, node_type TEXT, clean BOOLEAN,
              captured BIGINT, built_epoch BIGINT, live_epoch BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_hot_prop_report_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_store_hot_prop_report() IS
'One row per hot property captured in the LOADED store:
cleanliness verdict, count of non-sentinel values, the epoch captured
at build time and the live epoch -- inequality means property updates
happened since the build and store-side evaluation must refuse.';

-- The property-staleness contract: a committed change to a registered
-- property disqualifies store-side evaluation of it until the next build;
-- the reader then takes the value from the row, never a stale answer.
-- The delta's topology entries, which a store reader checks before it
-- trusts the base, never record a property UPDATE, so a committed change
-- to a registered key on a covered node type bumps the epoch; store-side
-- property evaluation requires live epoch == built epoch.
-- A node INSERT adds no base node, so no typed column answers for the new
-- node until the next build (the base's id map misses it), and node DELETEs
-- surface through their edges' topology deltas, so
-- UPDATE is the one blind spot and the only trigger event.  The single-row
-- epoch UPDATE serializes concurrent covered-property writers, on purpose.
--
-- The epoch trigger covers BOTH registries.  A hot property and a typed node
-- column are one thing in the store -- every hot property is a typed column
-- of kind int64 -- so a property update, which the delta's topology entries
-- cannot show, must bump the epoch whichever registry named the key:
-- reading only pdb_store_hot_properties would leave a typed column served
-- stale after an UPDATE.
--
-- A row bumps when a key registered for its new type changed value
-- ((OLD.properties -> key) IS DISTINCT FROM (NEW.properties -> key)), or
-- when its type changed and either type has a registered key.  One bump a
-- statement: readers compare the epoch for equality, never count it.  In
-- C (label_counts.c), over the statement's transition tables read in step:
-- a row whose properties and type are the same bytes cannot bump and reads
-- nothing, and the registries are read once, at the first row that might.
DROP VIEW IF EXISTS _pdb_store_captured_props;
CREATE OR REPLACE FUNCTION _pdb_store_prop_epoch_bump()
RETURNS trigger
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_store_prop_epoch_bump'
LANGUAGE C;

DROP TRIGGER IF EXISTS pdb_store_prop_epoch_bump ON pdb_nodes;
CREATE TRIGGER pdb_store_prop_epoch_bump
AFTER UPDATE ON pdb_nodes
REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows
FOR EACH STATEMENT EXECUTE FUNCTION _pdb_store_prop_epoch_bump();

-- The node-DML signal.  INSERT/DELETE/TRUNCATE change the node
-- set; UPDATE OF node_type or node_labels changes what a label count
-- means.  A plain property UPDATE does not fire it -- the property epoch
-- owns that concern.  The statement marks its transaction, and the
-- transaction records itself once when it commits, after publishing its
-- delta entries (graph_store.c, gs_xact_callback): one inserted row per
-- node-writing transaction, never an update of a shared one.  Every
-- committing writer records itself, which is what lets a build certify
-- the epoch it read before its delta prefix: a writer that publishes after
-- that read leaves it stale.
CREATE OR REPLACE FUNCTION _pdb_store_node_epoch_touch()
RETURNS VOID
AS 'MODULE_PATHNAME', 'pdb_store_node_epoch_touch'
LANGUAGE C VOLATILE PARALLEL UNSAFE;

COMMENT ON FUNCTION _pdb_store_node_epoch_touch() IS
'Internal: a node-DML statement ran in this transaction, so it records
itself in pdb_store_node_writers once when it commits (pdb_store_node_epoch
reads them).  Called by the node-DML triggers.';

-- The mark is made only for a statement that CHANGED the node set: a
-- row inserted, a row deleted, or a row whose id, type or labels differ
-- between its old and new versions.  The transition tables say so (the
-- executor captures them once per statement for the count-store triggers
-- already); one function per event because a REFERENCING clause names one
-- event (and no column list: a transition table forbids one, so the
-- UPDATE trigger fires for a property write too and its join says no).
-- A DELETE that matched no row, or an UPDATE that set a label to
-- itself, marks nothing: a mark would make every fast path that rests on
-- the base's node set decline until the next build, which on a large graph
-- is a long wait.  TRUNCATE keeps the unconditional mark.
CREATE OR REPLACE FUNCTION _pdb_store_node_epoch_bump()
RETURNS trigger
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM _pdb_store_node_epoch_touch();
    RETURN NULL;
END $$;

-- INSERT, in C (label_counts.c): the new rows are counted, not queried.
CREATE OR REPLACE FUNCTION _pdb_store_node_epoch_bump_ins()
RETURNS trigger
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_store_node_epoch_bump_ins'
LANGUAGE C;

CREATE OR REPLACE FUNCTION _pdb_store_node_epoch_bump_del_rows()
RETURNS trigger
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM _pdb_trigger_forwarded('_pdb_store_node_epoch_bump_del_rows');
    IF EXISTS (SELECT 1 FROM old_rows) THEN
        PERFORM _pdb_store_node_epoch_touch();
    END IF;
    RETURN NULL;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_store_node_epoch_bump_del_rows() FROM PUBLIC;

-- The trigger's function: it checks where the trigger is attached and what
-- transition tables it names, then hands the call to _pdb_store_node_epoch_bump_del_rows.
CREATE OR REPLACE FUNCTION _pdb_store_node_epoch_bump_del() RETURNS trigger
AS 'MODULE_PATHNAME', 'pdb_definer_trigger' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION _pdb_store_node_epoch_bump_del() FROM PUBLIC;

-- UPDATE: an old row whose id no new row holds, or whose new row has a
-- distinct type or label array, changed the node set.  In C
-- (label_counts.c): the transition tables are read in step, and when every
-- row holds the same id, type and labels before and after -- a property
-- write -- nothing is marked and nothing is planned; otherwise the old rows
-- are matched to the new by id in a hash, never by a nested loop.
CREATE OR REPLACE FUNCTION _pdb_store_node_epoch_bump_upd()
RETURNS trigger
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_store_node_epoch_bump_upd'
LANGUAGE C;

DROP TRIGGER IF EXISTS pdb_store_node_epoch_ins ON pdb_nodes;
CREATE TRIGGER pdb_store_node_epoch_ins
AFTER INSERT ON pdb_nodes
REFERENCING NEW TABLE AS new_rows
FOR EACH STATEMENT EXECUTE FUNCTION _pdb_store_node_epoch_bump_ins();
DROP TRIGGER IF EXISTS pdb_store_node_epoch_del ON pdb_nodes;
CREATE TRIGGER pdb_store_node_epoch_del
AFTER DELETE ON pdb_nodes
REFERENCING OLD TABLE AS old_rows
FOR EACH STATEMENT EXECUTE FUNCTION _pdb_store_node_epoch_bump_del();
DROP TRIGGER IF EXISTS pdb_store_node_epoch_upd ON pdb_nodes;
CREATE TRIGGER pdb_store_node_epoch_upd
AFTER UPDATE ON pdb_nodes
REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows
FOR EACH STATEMENT EXECUTE FUNCTION _pdb_store_node_epoch_bump_upd();
DROP TRIGGER IF EXISTS pdb_store_node_epoch_trunc ON pdb_nodes;
CREATE TRIGGER pdb_store_node_epoch_trunc
AFTER TRUNCATE ON pdb_nodes
FOR EACH STATEMENT EXECUTE FUNCTION _pdb_store_node_epoch_bump();

CREATE OR REPLACE FUNCTION pdb_store_register_hot_edge_property(
    p_key TEXT, p_edge_type TEXT)
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
LANGUAGE sql AS $$
    INSERT INTO pdb_store_hot_edge_properties (prop_key, edge_type)
    VALUES (p_key, p_edge_type)
    ON CONFLICT DO NOTHING;
$$;

COMMENT ON FUNCTION pdb_store_register_hot_edge_property(TEXT, TEXT) IS
'Register a (property key, edge type) pair for columnar capture at
the next pdb_graph_store_build. Same proof rules as the
node registry: exact-int64 values or the property is dirty and
store-side evaluation refuses.';

CREATE OR REPLACE FUNCTION pdb_store_hot_eprop_report()
RETURNS TABLE(prop_key TEXT, edge_type TEXT, clean BOOLEAN,
              captured BIGINT, total BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'graph_store_hot_eprop_report_pg'
LANGUAGE C;

COMMENT ON FUNCTION pdb_store_hot_eprop_report() IS
'One row per edge hot property captured in the LOADED store:
cleanliness, non-sentinel count, total pairs.  Epoch freshness
is shared with the node report (pdb_store_hot_prop_report).';

-- Edge property changes bump the same property epoch: the delta's topology
-- entries do not show them either, and a hot edge column must not answer
-- for a value changed since the build.  One call a statement, over its
-- transition rows; with no hot edge property registered it reads nothing
-- else.  An update pairs old_rows with new_rows, so nested loops are off
-- (check-transition-table-ctes.sh); the topology is read by its id index
-- alone, and the rest joins the few rows that read finds.
--
-- The trigger function asks only whether any hot edge property is
-- registered (in C, reading the registry directly), and hands the
-- statement's rows to _pdb_store_eprop_epoch_rows when one is.
CREATE OR REPLACE FUNCTION _pdb_store_eprop_epoch_bump() RETURNS trigger
AS 'MODULE_PATHNAME', 'pdb_store_eprop_epoch_bump' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION _pdb_store_eprop_epoch_bump() FROM PUBLIC;

CREATE OR REPLACE FUNCTION _pdb_store_eprop_epoch_rows()
RETURNS trigger
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
SET enable_nestloop = off
LANGUAGE plpgsql AS $$
DECLARE
    v_keys TEXT[];
    v_ids  BIGINT[];
    v_ks   TEXT[];
BEGIN
    PERFORM _pdb_trigger_forwarded('_pdb_store_eprop_epoch_rows');
    SELECT array_agg(DISTINCT prop_key) INTO v_keys
      FROM pdb_store_hot_edge_properties;
    IF v_keys IS NULL THEN
        RETURN NULL;
    END IF;
    -- Each row's registered keys whose value the statement changed: a
    -- payload row appearing, changing or leaving is a property change for
    -- the hot-column contract.  An update pairs its two images by edge id,
    -- which the access method refuses to change.
    IF TG_OP = 'INSERT' THEN
        SELECT array_agg(n.edge_id), array_agg(k.k) INTO v_ids, v_ks
          FROM new_rows n CROSS JOIN unnest(v_keys) AS k(k)
         WHERE (n.properties -> k.k) IS NOT NULL;
    ELSIF TG_OP = 'DELETE' THEN
        SELECT array_agg(o.edge_id), array_agg(k.k) INTO v_ids, v_ks
          FROM old_rows o CROSS JOIN unnest(v_keys) AS k(k)
         WHERE (o.properties -> k.k) IS NOT NULL;
    ELSE
        SELECT array_agg(n.edge_id), array_agg(k.k) INTO v_ids, v_ks
          FROM new_rows n
          LEFT JOIN old_rows o ON o.edge_id = n.edge_id
         CROSS JOIN unnest(v_keys) AS k(k)
         WHERE (o.properties -> k.k) IS DISTINCT FROM (n.properties -> k.k);
    END IF;
    IF v_ids IS NULL THEN
        RETURN NULL;
    END IF;
    -- The payload row is the properties; its type lives on the topology
    -- row, read by id.  A changed key counts when it is registered for
    -- that row's type.
    IF EXISTS (
           SELECT 1
             FROM (SELECT t.edge_id, t.edge_type_id FROM pdb_edges_topology t
                    WHERE t.edge_id = ANY (v_ids)) t
             JOIN unnest(v_ids, v_ks) AS r(edge_id, prop_key) ON r.edge_id = t.edge_id
             JOIN pdb_edge_type_counts c ON c.type_id = t.edge_type_id
             JOIN pdb_store_hot_edge_properties h
               ON h.edge_type = c.edge_type AND h.prop_key = r.prop_key)
    THEN
        UPDATE pdb_store_prop_epoch SET epoch = epoch + 1;
    END IF;
    RETURN NULL;
END $$;

REVOKE EXECUTE ON FUNCTION _pdb_store_eprop_epoch_rows() FROM PUBLIC;

-- One trigger an event: a transition table belongs to one event.
DROP TRIGGER IF EXISTS pdb_store_eprop_epoch_bump ON pdb_edge_payload;
CREATE TRIGGER pdb_store_eprop_epoch_bump
AFTER INSERT ON pdb_edge_payload REFERENCING NEW TABLE AS new_rows
FOR EACH STATEMENT EXECUTE FUNCTION _pdb_store_eprop_epoch_bump();
DROP TRIGGER IF EXISTS pdb_store_eprop_epoch_bump_upd ON pdb_edge_payload;
CREATE TRIGGER pdb_store_eprop_epoch_bump_upd
AFTER UPDATE ON pdb_edge_payload
REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows
FOR EACH STATEMENT EXECUTE FUNCTION _pdb_store_eprop_epoch_bump();
DROP TRIGGER IF EXISTS pdb_store_eprop_epoch_bump_del ON pdb_edge_payload;
CREATE TRIGGER pdb_store_eprop_epoch_bump_del
AFTER DELETE ON pdb_edge_payload REFERENCING OLD TABLE AS old_rows
FOR EACH STATEMENT EXECUTE FUNCTION _pdb_store_eprop_epoch_bump();

-- The store's write and maintenance entry points belong to the owner.  They
-- write the store directly and apply no policy, so a role that could call
-- them could rewrite or empty rows its policies hide.  The access method
-- calls the C functions, not these, so a write through the tables still
-- works for every role the tables admit; the janitor runs as the bootstrap
-- superuser; the truncate triggers keep firing, since EXECUTE on a trigger
-- function is checked only when a trigger is created.  pdb_grant_tenant_access
-- withholds from a tenant every function withheld from PUBLIC, and
-- scripts/check-store-row-security.sh requires a revoke here for every write
-- or maintenance entry point the store defines.
REVOKE EXECUTE ON FUNCTION pdb_node_props_write(BIGINT, JSONB) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION pdb_node_props_delete(BIGINT) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION pdb_edge_props_write(BIGINT, JSONB, REAL) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION pdb_edge_props_delete(BIGINT) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION pdb_graph_store_delta_add(BIGINT, BIGINT, TEXT, BIGINT, SMALLINT, INTEGER, BOOLEAN) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION pdb_graph_store_delta_remove(BIGINT, BIGINT, TEXT, BIGINT, SMALLINT, INTEGER, BOOLEAN) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION pdb_graph_store_note_edge_update() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION pdb_graph_store_truncate() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION pdb_graph_store_build() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION pdb_graph_store_rebuild() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION pdb_graph_store_minor_fold() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION pdb_graph_store_segment_plant(BIGINT, BIGINT, SMALLINT, BIGINT, INTEGER) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION pdb_graph_store_stage_capacity_selftest(BIGINT, BIGINT) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION pdb_graph_store_segment_selftest(INTEGER) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION pdb_graph_store_record_selftest() FROM PUBLIC;
