-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ==============================================================================
-- pdb_graph_am and pdb_graph_idx: the table and index access methods
-- ==============================================================================
-- pdb_graph_am is the table access method (TAM) that keeps the extension's
-- node and edge tables in the graph store; pdb_graph_idx is the index access
-- method over them.  This test holds which tables the access method accepts,
-- how its rows are read (sequential, TID, index and parallel scans), how
-- they are written, what the planner chooses over them, and the checks on
-- the values a row may hold.
--
-- Many statements below are expected to fail: their ERROR lines are the
-- assertion, not a failure of the test.
-- ==============================================================================

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET client_min_messages = notice;

-- ------------------------------------------------------------------------------
-- The access method exists and is a TABLE method.
-- ------------------------------------------------------------------------------
SELECT amname, amtype::text AS amtype
FROM pg_am WHERE amname = 'pdb_graph_am';

-- ------------------------------------------------------------------------------
-- The access method serves the graph store, and only to the extension's own
-- tables -- pdb_nodes, pdb_edges_topology and pdb_edge_payload, where their
-- grants, row security and triggers apply.  Any other table on it would read
-- and write the store around all three, so it is refused when it is created:
-- every shape, every route, superusers included.
-- ------------------------------------------------------------------------------
CREATE TABLE public.v56_tam_probe (a bigint, b text) USING pdb_graph_am;
CREATE TABLE public.v56_tam_probe (edge_id bigint NOT NULL, from_node bigint NOT NULL,
                            to_node bigint NOT NULL, edge_type_id smallint NOT NULL,
                            graph_id integer NOT NULL DEFAULT 1,
                            in_default boolean NOT NULL DEFAULT true) USING pdb_graph_am;
CREATE TEMP TABLE v56_tam_temp (node_id bigint, node_type text, properties jsonb,
                                vector_embedding real[], graph_id integer,
                                created_at timestamp, updated_at timestamp,
                                node_labels text[], in_default boolean) USING pdb_graph_am;
CREATE TABLE public.v56_tam_ctas USING pdb_graph_am AS SELECT 1::bigint AS edge_id;
CREATE MATERIALIZED VIEW public.v56_tam_mv USING pdb_graph_am AS SELECT 1 AS a;
SET default_table_access_method = pdb_graph_am;
CREATE TABLE public.v56_tam_default (a integer);
RESET default_table_access_method;
-- A table of the extension's name in another schema is not the extension's.
CREATE TABLE public.pdb_edges_topology (edge_id bigint NOT NULL, from_node bigint NOT NULL,
                            to_node bigint NOT NULL, edge_type_id smallint NOT NULL,
                            graph_id integer NOT NULL DEFAULT 1,
                            in_default boolean NOT NULL DEFAULT true) USING pdb_graph_am;
-- A heap moved onto it would copy its rows into the store; the refusal names
-- the heap, not the rewrite's transient table.
CREATE TABLE public.v56_tam_heap (edge_id bigint NOT NULL, from_node bigint NOT NULL,
                            to_node bigint NOT NULL, edge_type_id smallint NOT NULL,
                            graph_id integer NOT NULL DEFAULT 1,
                            in_default boolean NOT NULL DEFAULT true);
INSERT INTO public.v56_tam_heap VALUES (956199, 956100, 956101, 1);
ALTER TABLE public.v56_tam_heap SET ACCESS METHOD pdb_graph_am;
DROP TABLE public.v56_tam_heap;
-- A partition.  (This section's own tables are in public, the schema a
-- user's would be in.)
CREATE TABLE public.v56_tam_parted (a integer) PARTITION BY RANGE (a);
CREATE TABLE public.v56_tam_part PARTITION OF public.v56_tam_parted FOR VALUES FROM (0) TO (10)
    USING pdb_graph_am;
DROP TABLE public.v56_tam_parted;
-- A role with no privilege at all: its own TEMP schema is enough to create a
-- table, on every PostgreSQL version.
SET client_min_messages = warning;
DROP ROLE IF EXISTS v56_tam_role;
RESET client_min_messages;
CREATE ROLE v56_tam_role;
-- USAGE on the extension's schema, as a tenant has; no table grant.
GRANT USAGE ON SCHEMA plexaridb TO v56_tam_role;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (956150, 'V56Secret', ARRAY['V56Secret'], '{"k": "secret"}');
SET ROLE v56_tam_role;
CREATE TEMP TABLE v56_tam_temp (node_id bigint, node_type text, properties jsonb,
                                vector_embedding real[], graph_id integer,
                                created_at timestamp, updated_at timestamp,
                                node_labels text[], in_default boolean) USING pdb_graph_am;
-- A heap of the node table's columns is not the node table either: its
-- property reads are its own rows', never the store's.  (A key read
-- rewritten as the node table's answered the store's node of that id.)
CREATE TEMP TABLE v56_tam_lookalike (node_id bigint, node_type text, properties jsonb,
                                     vector_embedding real[], graph_id integer,
                                     created_at timestamp, updated_at timestamp,
                                     node_labels text[], in_default boolean);
INSERT INTO v56_tam_lookalike (node_id, properties) VALUES (956150, '{}');
SELECT node_id, properties ->> 'k' AS k FROM v56_tam_lookalike;
DROP TABLE v56_tam_lookalike;
RESET ROLE;
REVOKE USAGE ON SCHEMA plexaridb FROM v56_tam_role;
DROP ROLE v56_tam_role;
DELETE FROM pdb_nodes WHERE node_id = 956150;
-- Nothing but the extension's three is on the access method.
SELECT count(*) AS other_tables_on_the_access_method
  FROM pg_class c JOIN pg_am am ON am.oid = c.relam
 WHERE am.amname = 'pdb_graph_am'
   AND c.oid NOT IN ('plexaridb.pdb_nodes'::regclass,
                     'plexaridb.pdb_edges_topology'::regclass,
                     'plexaridb.pdb_edge_payload'::regclass);

-- ------------------------------------------------------------------------------
-- A table on the access method that is not one of the extension's own -- made
-- here by editing the catalog, the one route the refusal cannot see -- reads
-- and writes nothing: every entry refuses, its size is zero, ANALYZE (so a
-- database-wide one, and autovacuum) passes it by, and it drops.  The fixture
-- lives in this test's own database.
-- ------------------------------------------------------------------------------
CREATE TABLE public.v56_tam_probe (edge_id bigint NOT NULL, from_node bigint NOT NULL,
                            to_node bigint NOT NULL, edge_type_id smallint NOT NULL,
                            graph_id integer NOT NULL DEFAULT 1,
                            in_default boolean NOT NULL DEFAULT true);
UPDATE pg_class SET relam = (SELECT oid FROM pg_am WHERE amname = 'pdb_graph_am')
 WHERE oid = 'public.v56_tam_probe'::regclass;
SELECT count(*) FROM public.v56_tam_probe;
INSERT INTO public.v56_tam_probe VALUES (956199, 956100, 956101, 1);
DELETE FROM public.v56_tam_probe;
SELECT pg_relation_size('public.v56_tam_probe') AS foreign_table_size;
EXPLAIN (COSTS OFF) SELECT * FROM public.v56_tam_probe;
ANALYZE public.v56_tam_probe;
VACUUM public.v56_tam_probe;
VACUUM FULL public.v56_tam_probe;
CREATE INDEX v56_tam_idx ON public.v56_tam_probe (from_node);
CREATE INDEX v56_tam_gidx ON public.v56_tam_probe USING pdb_graph_idx (from_node);
TRUNCATE public.v56_tam_probe;
DROP TABLE public.v56_tam_probe;

-- Which table a relation is, the access method keeps on the relation's cache
-- entry (plexaridb.tam_relation_cache); any change to the table invalidates
-- it.  The extension's own table renamed aside (by editing the catalog: a
-- rename is refused) is refused at once, though its identity was read a
-- statement before, and served again once the rename rolls back.  The same
-- with the cache off: the answers do not depend on it.
BEGIN;
SELECT count(*) AS payload_served FROM plexaridb.pdb_edge_payload;
UPDATE pg_class SET relname = 'pdb_edge_payload_aside'
 WHERE oid = 'plexaridb.pdb_edge_payload'::regclass;
SELECT count(*) FROM plexaridb.pdb_edge_payload_aside;
ROLLBACK;
SELECT count(*) AS payload_served_again FROM plexaridb.pdb_edge_payload;
BEGIN;
SET LOCAL plexaridb.tam_relation_cache = off;
SELECT count(*) AS payload_served FROM plexaridb.pdb_edge_payload;
UPDATE pg_class SET relname = 'pdb_edge_payload_aside'
 WHERE oid = 'plexaridb.pdb_edge_payload'::regclass;
SELECT count(*) FROM plexaridb.pdb_edge_payload_aside;
ROLLBACK;

-- ------------------------------------------------------------------------------
-- Reading the edge table.
--
-- scan_begin / scan_getnextslot walk the store's CSR (compressed sparse
-- row) layout: nodes in index order, each node's run of neighbors.
-- tuple_satisfies_snapshot returns true for base rows: a build captures
-- only rows its own snapshot sees, so every newer change is in the delta.
--
-- The table returns each edge once, as pdb_edges presents it.
-- ------------------------------------------------------------------------------
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT 956100+g, 'V56Node', ARRAY['V56Node'] FROM generate_series(0,4) g;

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (956101, 956100, 956101, 'V56Knows'),
    (956102, 956100, 956102, 'V56Knows'),
    (956103, 956101, 956103, 'V56Knows');

SELECT public.test_store_build() AS csr_built;

-- Its 3 edges, one row each.  The count is limited to this section's edge
-- ids, so it does not depend on any other edges the database holds.
SELECT count(*) AS csr_entries_visible_through_the_tam FROM pdb_edges_topology
WHERE edge_id BETWEEN 956101 AND 956103;

-- The rows hold the edges' real endpoints.
SELECT from_node, to_node FROM pdb_edges_topology
WHERE from_node IN (956100, 956101) ORDER BY from_node, to_node;

-- ------------------------------------------------------------------------------
-- A TID (tuple id) round-trips, and says whether it addresses the base or
-- the delta.
--
-- Bit 31 of the TID's block number is 0 for a row in the base, 1 for a row
-- in the delta.  A build moves an edge from the delta into the base without
-- renumbering the other rows' addresses, so its cost follows the rows that
-- moved, not the size of the table.
--
-- The assertion that matters is that a TID resolves back to the row it
-- came from through a DIFFERENT code path.  A Seq Scan filters on ctid; a
-- Tid Scan calls tuple_tid_valid and index_fetch_tuple.  If those
-- disagreed, the access method would return a real row that is not the row
-- the index pointed at: a wrong answer with no error.
-- ------------------------------------------------------------------------------
SELECT count(*) AS rows, count(DISTINCT ctid) AS distinct_tids FROM pdb_edges_topology
WHERE edge_id BETWEEN 956101 AND 956103;

-- Bit 31 is clear on every base TID: block numbers stay small.
SELECT bool_and((ctid::text::point)[0] < 2147483648) AS all_base_tier
FROM pdb_edges_topology;

-- The round trip, through the Tid Scan path.
SET LOCAL enable_seqscan = off;

SELECT count(*) AS tid_scan_resolves_one_row
FROM pdb_edges_topology WHERE ctid = '(0,2)'::tid;

-- A delta TID that names no edge returns no rows, rather than garbage or a
-- crash.
SELECT count(*) AS delta_tier_tid_yields_nothing
FROM pdb_edges_topology WHERE ctid = '(2147483648,1)'::tid;

-- A base TID past the end of the store, likewise.
SELECT count(*) AS past_end_tid_yields_nothing
FROM pdb_edges_topology WHERE ctid = '(999,1)'::tid;

RESET enable_seqscan;

-- ------------------------------------------------------------------------------
-- pdb_graph_idx: the INDEX access method receives the predicate a table
-- access method never sees.
--
-- A table access method's scan_begin is handed nkeys = 0 (PostgreSQL
-- evaluates the quals above the access method), so a lookup by endpoint
-- needs an index.  An index access method's amrescan receives the scan
-- keys.
--
-- THE ASSERTION HERE IS THE PLAN SHAPE, and specifically that it works
-- WITHOUT a cast.  `from_node = 42` carries operator =(bigint, integer)
-- because 42 is an integer literal; an operator class declaring only
-- =(bigint, bigint) does not match it, and the planner ignores the index
-- with no error, no notice and nothing in EXPLAIN.
--
-- If the cross-type members are trimmed from the operator class, this test
-- fails.  Nothing else would.
-- ------------------------------------------------------------------------------
SELECT amname, amtype::text AS amtype
FROM pg_am WHERE amname = 'pdb_graph_idx';

SELECT count(*) AS equality_operators_in_the_opfamily
FROM pg_amop ao
JOIN pg_opfamily f ON f.oid = ao.amopfamily
JOIN pg_am a ON a.oid = f.opfmethod
WHERE a.amname = 'pdb_graph_idx' AND ao.amopstrategy = 1;

CREATE TABLE v56_idx_probe (from_node bigint, to_node bigint);
INSERT INTO v56_idx_probe SELECT g, g + 1 FROM generate_series(1, 100) g;
ANALYZE v56_idx_probe;
CREATE INDEX v56_idx_probe_idx ON v56_idx_probe USING pdb_graph_idx (from_node);

CREATE OR REPLACE FUNCTION pg_temp.v56_idx_plan() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE j json;
BEGIN
    SET LOCAL enable_seqscan = off;
    EXECUTE 'EXPLAIN (FORMAT JSON) SELECT from_node FROM v56_idx_probe '
            'WHERE from_node = 42' INTO j;
    RETURN j->0->'Plan'->>'Node Type';
END $$;

-- An UNCAST integer literal must still reach the index.
SELECT pg_temp.v56_idx_plan() AS plan_for_uncast_literal;

DROP TABLE v56_idx_probe;

-- ------------------------------------------------------------------------------
-- amgettuple walks a node's run of neighbors, and the TID it emits resolves
-- to the SAME row the table access method's own scan produces.
--
-- This is the check that catches the real failure: a wrong TID returns a
-- REAL row that is not the row the index pointed at, and nothing upstream
-- detects it.  Comparing the two access paths with EXCEPT in BOTH
-- directions makes a difference visible.
--
-- The table and index access methods each encode TIDs (each can be
-- registered without the other), so the two encodings must agree; this
-- test is what holds them to it.
-- ------------------------------------------------------------------------------
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT 956200+g, 'V56IdxNode', ARRAY['V56IdxNode'] FROM generate_series(0,4) g;

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (956201, 956200, 956201, 'V56IdxKnows'),
    (956202, 956200, 956202, 'V56IdxKnows'),
    (956203, 956201, 956203, 'V56IdxKnows');
-- Filler edges so the base spans a dozen pages, as the planner counts them:
-- on a one-page table a full scan and an index probe read the same page and
-- the planner rightly prefers the scan, which proves nothing.  The probe's
-- rows stay the three above; the filler edges start at other nodes of the
-- same type.
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT 956300+g, 'V56IdxNode', ARRAY['V56IdxNode'] FROM generate_series(0,49) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 956400+g, 956300+(g%50), 956300+((g+1)%50), 'V56IdxKnows' FROM generate_series(0,2499) g;

SELECT public.test_store_build() AS csr_built_for_index_probe;

-- The topology's own index on from_node (idx_pdb_edges_from_gidx) serves.

CREATE OR REPLACE FUNCTION pg_temp.v56_paths_agree() RETURNS TABLE(
    via_index bigint, via_seq bigint, idx_not_seq bigint, seq_not_idx bigint)
LANGUAGE plpgsql AS $$
BEGIN
    SET LOCAL enable_seqscan = off;
    CREATE TEMP TABLE v56_i ON COMMIT DROP AS
        SELECT * FROM pdb_edges_topology WHERE from_node = 956200;
    SET LOCAL enable_seqscan = on;
    SET LOCAL enable_indexscan = off;
    CREATE TEMP TABLE v56_s ON COMMIT DROP AS
        SELECT * FROM pdb_edges_topology WHERE from_node = 956200;
    RETURN QUERY SELECT
        (SELECT count(*) FROM v56_i),
        (SELECT count(*) FROM v56_s),
        (SELECT count(*) FROM (SELECT * FROM v56_i EXCEPT SELECT * FROM v56_s) d),
        (SELECT count(*) FROM (SELECT * FROM v56_s EXCEPT SELECT * FROM v56_i) d);
END $$;

BEGIN;
SELECT * FROM pg_temp.v56_paths_agree();
COMMIT;

-- ------------------------------------------------------------------------------
-- A wrong column shape never reaches a scan.  scan_getnextslot writes the
-- table's column types straight from the memory-mapped store into the
-- slot, so a table of another shape would crash the server on its first
-- materialized row.  Such a table is refused when it is created (above),
-- and the extension's own tables are checked to hold their columns before
-- every scan and write.  count(*) through an Agg materializes the slot.
-- ------------------------------------------------------------------------------
SELECT count(*) = (SELECT count(*) FROM pdb_edges) AS correct_shape_materializes FROM pdb_edges_topology;

-- ------------------------------------------------------------------------------
-- A bitmap heap scan is never planned over a pdb_graph_am table.  Its
-- prefetcher resolves the bitmap's block numbers against the relation's
-- file segments, and this access method's block numbers are computed
-- addresses in the store, not file pages: a delta address (an edge id), or
-- a base row past the first segment, fails inside the buffer manager.  The
-- planner hook clears the index's bitmap support when it collects the
-- table's indexes, so an IN-list is answered by an index scan on = ANY,
-- not by a bitmap plan.
-- ------------------------------------------------------------------------------
SET enable_seqscan = off;
EXPLAIN (COSTS OFF)
SELECT count(*) FROM pdb_edges_topology WHERE from_node IN (956200, 956201);

-- And the predicate still answers.
SELECT count(*) AS in_list_rows
FROM pdb_edges_topology WHERE from_node IN (956200, 956201);
RESET enable_seqscan;

-- All access paths must return the SAME rows; if they diverged, one
-- predicate would return different answers depending on which plan the
-- planner picked.  EXCEPT runs in both directions, so a subset fails as
-- loudly as a superset.
--
-- With the sequential and index scans disabled, the planner must still not
-- choose a bitmap plan (see above), on any PostgreSQL version.
CREATE OR REPLACE FUNCTION pg_temp.v56_plan(q text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE r record; out text := '';
BEGIN
    FOR r IN EXECUTE 'EXPLAIN (COSTS OFF) ' || q LOOP
        out := out || r."QUERY PLAN" || E'\n';
    END LOOP;
    RETURN out;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.v56_bitmap_agrees() RETURNS TABLE(
    bitmap_rows bigint, seq_rows bigint, bm_not_seq bigint, seq_not_bm bigint)
LANGUAGE plpgsql AS $$
BEGIN
    SET LOCAL enable_seqscan = off;
    SET LOCAL enable_indexscan = off;      -- leaves the planner only a bitmap plan to refuse
    CREATE TEMP TABLE v56_b ON COMMIT DROP AS
        SELECT * FROM pdb_edges_topology WHERE from_node IN (956200, 956201);
    SET LOCAL enable_seqscan = on;
    SET LOCAL enable_bitmapscan = off;
    SET LOCAL enable_indexscan = off;
    CREATE TEMP TABLE v56_q ON COMMIT DROP AS
        SELECT * FROM pdb_edges_topology WHERE from_node IN (956200, 956201);
    RETURN QUERY SELECT
        (SELECT count(*) FROM v56_b),
        (SELECT count(*) FROM v56_q),
        (SELECT count(*) FROM (SELECT * FROM v56_b EXCEPT SELECT * FROM v56_q) d),
        (SELECT count(*) FROM (SELECT * FROM v56_q EXCEPT SELECT * FROM v56_b) d);
END $$;

BEGIN;
SET LOCAL enable_seqscan = off;
SET LOCAL enable_indexscan = off;
SELECT count(*) AS bitmap_plans FROM (
  SELECT unnest(string_to_array(pg_temp.v56_plan(
    'SELECT * FROM pdb_edges_topology WHERE from_node IN (956200, 956201)'), E'\n')) AS line) p
 WHERE line LIKE '%Bitmap%';
COMMIT;
BEGIN;
SELECT * FROM pg_temp.v56_bitmap_agrees();
COMMIT;

-- ------------------------------------------------------------------------------
-- The delta is part of the row set.  An edge written through pdb_edges
-- after the build is a row before any rebuild, on every access path; a
-- base edge deleted through pdb_edges is not; a node whose edges are only
-- in the delta has them read as its own.  A row outside the base is
-- addressed by its edge id (block number bit 31 set), and a rebuild moves
-- it into the base without changing what is read.
-- ------------------------------------------------------------------------------
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (956204, 956200, 956204, 'V56IdxKnows'),   -- a delta edge from a node with base edges
    (956205, 956204, 956201, 'V56IdxKnows');   -- a node whose only edge is in the delta
DELETE FROM pdb_edges WHERE edge_id = 956202;   -- a base edge

SELECT edge_id, from_node, to_node,
       (ctid::text::point)[0] >= 2147483648 AS delta_tier
  FROM pdb_edges_topology WHERE from_node IN (956200, 956204) ORDER BY 1;
BEGIN;
SELECT * FROM pg_temp.v56_paths_agree();
SELECT * FROM pg_temp.v56_bitmap_agrees();
COMMIT;
-- A Tid Scan resolves a delta address.
SELECT edge_id, from_node, to_node FROM pdb_edges_topology
 WHERE ctid = (SELECT ctid FROM pdb_edges_topology WHERE edge_id = 956205);

-- An index on edge_id (the topology's idx_pdb_edges_eid_gidx) answers by id
-- through the base's index of edge ids, with the delta view deciding
-- first: a base edge, a delta edge, a deleted base edge (no row), and an id
-- the store never had.
BEGIN;
SET LOCAL enable_seqscan = off;
SELECT count(*) AS edge_id_index_plans FROM (
  SELECT unnest(string_to_array(pg_temp.v56_plan(
    'SELECT * FROM pdb_edges_topology WHERE edge_id = 956201'), E'\n')) AS line) p
 WHERE line LIKE '%Index Scan using idx_pdb_edges_eid_gidx%';
SELECT edge_id, from_node, to_node FROM pdb_edges_topology WHERE edge_id = 956201;
SELECT edge_id, from_node, to_node FROM pdb_edges_topology WHERE edge_id = 956205;
SELECT count(*) AS deleted_base_edge_rows FROM pdb_edges_topology WHERE edge_id = 956202;
SELECT count(*) AS unknown_edge_rows FROM pdb_edges_topology WHERE edge_id = 956299;
COMMIT;

-- FOR UPDATE locks the edge: the lock object is a
-- transaction-scoped advisory lock on the edge id, visible in pg_locks
-- and gone at COMMIT; NOWAIT and SKIP LOCKED are honoured (the isolation
-- spec tam_row_lock tests them with two sessions).
BEGIN;
SELECT edge_id FROM pdb_edges_topology WHERE edge_id = 956201 FOR UPDATE;
SELECT edge_id FROM pdb_edges_topology WHERE edge_id = 956205 FOR SHARE NOWAIT;
SELECT count(*) AS edge_locks_held FROM pg_locks
 WHERE locktype = 'advisory' AND objsubid = 3 AND pid = pg_backend_pid()
   AND database = (SELECT oid FROM pg_database WHERE datname = current_database());
COMMIT;
SELECT count(*) AS edge_locks_after_commit FROM pg_locks
 WHERE locktype = 'advisory' AND objsubid = 3 AND pid = pg_backend_pid();
-- The rebuild moves the delta into the base: the same rows, now at base
-- addresses.
SELECT public.test_store_build() AS csr_rebuilt_with_delta;
SELECT edge_id, from_node, to_node,
       (ctid::text::point)[0] >= 2147483648 AS delta_tier
  FROM pdb_edges_topology WHERE from_node IN (956200, 956204) ORDER BY 1;
BEGIN;
SET LOCAL enable_seqscan = off;
SELECT edge_id, from_node, to_node,
       (ctid::text::point)[0] >= 2147483648 AS delta_tier
  FROM pdb_edges_topology WHERE edge_id = 956205;
SELECT count(*) AS deleted_base_edge_rows FROM pdb_edges_topology WHERE edge_id = 956202;
COMMIT;

-- ------------------------------------------------------------------------------
-- The planner chooses on COST, with no enable_* forcing.
--
-- The index's amcostestimate and the table's relation_estimate_size both
-- read the store's header.  The index's selectivity is 1/node_count (one
-- node's run out of all runs), and its startup cost is a binary search,
-- log2(node_count).  Both read the header even in a backend that has not
-- mapped the store yet, so a fresh connection does not plan over an
-- estimate of zero rows (which would make a full scan look free and let no
-- index win).
--
-- Plan SHAPE is asserted, not costs: cost numbers move with settings and
-- hardware, and asserting them would test the settings rather than the
-- model.
-- ------------------------------------------------------------------------------
-- Equality on the indexed column: the index wins on merit.
EXPLAIN (COSTS OFF) SELECT * FROM pdb_edges_topology WHERE from_node = 956200;

-- ------------------------------------------------------------------------------
-- Writes through the access method: an INSERT is a row at once (staged,
-- visible to this transaction and, after commit, to every snapshot taken
-- later), a DELETE removes it, an UPDATE moves it.  Crash recovery and the
-- build are tested in the TAP test 007_multi_database.pl.
-- ------------------------------------------------------------------------------
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
VALUES (956206, 956200, 956203, pdb_edge_type_id('V56IdxKnows'));
SELECT count(*) AS inserted_visible FROM pdb_edges_topology
 WHERE from_node = 956200 AND to_node = 956203;
UPDATE pdb_edges_topology SET to_node = 956202 WHERE from_node = 956200 AND to_node = 956203;
SELECT count(*) AS moved_old FROM pdb_edges_topology WHERE from_node = 956200 AND to_node = 956203;
SELECT count(*) AS moved_new FROM pdb_edges_topology WHERE from_node = 956200 AND to_node = 956202;
DELETE FROM pdb_edges_topology WHERE from_node = 956200 AND to_node = 956202;
SELECT count(*) AS deleted_gone FROM pdb_edges_topology WHERE from_node = 956200 AND to_node = 956202;

-- No predicate: a full scan is correct, and the index must NOT be chosen.
-- A cost model that made the index cheap everywhere would get this half
-- wrong, so it is the half worth pinning.
EXPLAIN (COSTS OFF) SELECT * FROM pdb_edges_topology;

-- ------------------------------------------------------------------------------
-- Parallel scans return the same rows as serial ones.
--
-- Because the table reports real page counts, a large edge table crosses
-- min_parallel_table_scan_size and the planner may choose a Parallel Seq
-- Scan.  No table in this test is large enough to plan one on its own, so
-- the costs are set to force it and the test asserts that its answer AGREES
-- with a serial scan's.
--
-- Each worker atomically claims a node and emits its whole run, so runs are
-- never split.  A worker takes each row's position in the base from the
-- store, not by counting the runs before it (which it never visited);
-- getting that wrong would emit TIDs that resolve to another node's edges,
-- rows that look right and are not.  The checksum, not just the count,
-- catches that.
-- ------------------------------------------------------------------------------
SET max_parallel_workers_per_gather = 4;
SET parallel_setup_cost = 0;
SET parallel_tuple_cost = 0;
SET min_parallel_table_scan_size = 0;
CREATE TEMP TABLE v56_par AS
    SELECT count(*) AS n, sum(from_node) AS chk FROM pdb_edges_topology;

SET max_parallel_workers_per_gather = 0;
CREATE TEMP TABLE v56_ser AS
    SELECT count(*) AS n, sum(from_node) AS chk FROM pdb_edges_topology;

RESET max_parallel_workers_per_gather;
RESET parallel_setup_cost;
RESET parallel_tuple_cost;
RESET min_parallel_table_scan_size;

-- Same row count AND same checksum: a dropped or double-counted run changes
-- the sum even when the count does not change.
SELECT p.n = s.n AS same_count, p.chk IS NOT DISTINCT FROM s.chk AS same_checksum
FROM v56_par p, v56_ser s;

DROP TABLE v56_par;
DROP TABLE v56_ser;

DELETE FROM pdb_edges WHERE edge_type = 'V56IdxKnows';
DELETE FROM pdb_nodes WHERE node_type = 'V56IdxNode';
SELECT public.test_store_build() IS NOT NULL AS csr_rebuilt_after_index_probe;

-- Cleanup: this test's own label and id block.
DELETE FROM pdb_edges WHERE edge_type = 'V56Knows';
DELETE FROM pdb_nodes WHERE node_type = 'V56Node';
SELECT public.test_store_build() IS NOT NULL AS csr_rebuild_attempted;

-- ------------------------------------------------------------------------------
-- This file has no heap-TID sections (TIDs into a heap, HOT chains,
-- heap-mode index scans over pdb_edges_topology): the topology is a
-- pdb_graph_am table, so the index access method's heap mode has no table
-- to run over here.  That mode serves a heap topology.
-- ------------------------------------------------------------------------------

-- A parallel worker maps the store on its first read.  A worker process
-- starts with no store mapped, and an access method callback may not use
-- SPI, so the worker finds the default graph's store files without SPI.
-- debug_parallel_query runs the whole plan in one worker; with the
-- sequential and bitmap scans off, the index scan on the topology's own
-- idx_pdb_edges_from_gidx is the only path, executed in a process that has
-- never mapped the store.
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT 956400+g, 'V67AmNode', ARRAY['V67AmNode'] FROM generate_series(0,3) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (956401, 956400, 956401, 'V67AmK'),
    (956402, 956400, 956402, 'V67AmK'),
    (956403, 956401, 956400, 'V67AmK');
SELECT public.test_store_build() IS NOT NULL AS v67_store_fresh;
BEGIN;
SET LOCAL debug_parallel_query = on;
SET LOCAL enable_seqscan = off;
SET LOCAL enable_bitmapscan = off;
SELECT edge_id FROM pdb_edges WHERE from_node = 956400 ORDER BY edge_id;
ROLLBACK;

-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_id IN (956401, 956402, 956403);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['V67AmNode'];

-- UPDATE and DELETE resolve rows by ctid on the store-backed topology.
-- The access method's scan slots are heap-tuple slots whose t_self is the
-- TID (with its base-or-delta bit), so the executor's junk `ctid` column
-- resolves.  Without it, every UPDATE or DELETE of the topology would fail
-- with "cannot retrieve a system column in this context", and so would the
-- trigger that keeps each edge's graph membership.  Both entry points run:
-- a direct UPDATE of the topology (what that trigger issues) and an UPDATE
-- through the pdb_edges view (its INSTEAD OF trigger updates the topology
-- by ctid).
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT 956500+g, 'V68CtidNode', ARRAY['V68CtidNode'] FROM generate_series(0,2) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (956501, 956500, 956501, 'V68CtidK'),
    (956502, 956500, 956502, 'V68CtidK');
UPDATE pdb_edges_topology SET in_default = NOT in_default WHERE edge_id = 956501;
SELECT edge_id, in_default FROM pdb_edges_topology
 WHERE edge_id IN (956501, 956502) ORDER BY 1;
UPDATE pdb_edges_topology SET in_default = NOT in_default WHERE edge_id = 956501;
UPDATE pdb_edges SET to_node = 956501 WHERE edge_id = 956502;
SELECT edge_id, to_node FROM pdb_edges_topology WHERE edge_id = 956502;
DELETE FROM pdb_edges_topology WHERE edge_id = 956502;
SELECT count(*) AS v68_deleted_gone FROM pdb_edges_topology WHERE edge_id = 956502;
-- An edge id is unique at INSERT: an explicit edge_id that already exists
-- is refused with a unique violation rather than staged as a second edge
-- under the same id (which the next build would refuse later).  An id
-- drawn from the sequence skips this probe.
\set VERBOSITY terse
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
VALUES (956501, 956500, 956502, 1);
\set VERBOSITY default
SELECT count(*) AS v68_still_one FROM pdb_edges_topology WHERE edge_id = 956501;

-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_id IN (956501, 956502);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['V68CtidNode'];

-- A drawn id passes over every id a live edge holds: in the base, in the delta,
-- and written by this transaction.
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES
    (956600, 'V454Draw', ARRAY['V454Draw']), (956601, 'V454Draw', ARRAY['V454Draw']);
SELECT setval('pdb_edge_id_seq', 956700);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (956701, 956600, 956601, 'V454D');
SET client_min_messages = warning;
SELECT public.test_store_build() IS NOT NULL AS built;
SET client_min_messages = notice;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (956702, 956600, 956601, 'V454D');
BEGIN;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (956704, 956600, 956601, 'V454D');
SELECT pdb_next_edge_id() AS past_base_and_delta;
SELECT pdb_next_edge_id() AS past_own_write;
COMMIT;
-- So does the id the pdb_edges view mints.
SELECT setval('pdb_edge_id_seq', 956700);
INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (956600, 956601, 'V454D');
SELECT array_agg(edge_id ORDER BY edge_id) AS minted_the_free_one FROM pdb_edges WHERE edge_type = 'V454D';

-- The draw answers from the store: no draw opens a scan of the topology,
-- so a bulk insert does not scan the table once per row, whatever size
-- the planner believes it has.
SELECT pdb_tam_topology_scans() AS draw_scans \gset
SELECT count(DISTINCT pdb_next_edge_id()) AS draws FROM generate_series(1, 100);
SELECT pdb_tam_topology_scans() = :draw_scans AS draws_opened_no_scan;
INSERT INTO pdb_edges (from_node, to_node, edge_type)
SELECT 956600, 956601, 'V454D' FROM generate_series(1, 100);
SELECT pdb_tam_topology_scans() = :draw_scans AS view_inserts_opened_no_scan;

-- A draw needs USAGE on the sequence and SELECT on the topology: the role
-- is refused with neither, and again with only the sequence.
SET client_min_messages = warning;
DROP ROLE IF EXISTS v454_draws;
SET client_min_messages = notice;
CREATE ROLE v454_draws NOLOGIN;
GRANT USAGE ON SCHEMA plexaridb TO v454_draws;
SET ROLE v454_draws;
\set VERBOSITY terse
SELECT pdb_next_edge_id();
RESET ROLE;
GRANT USAGE ON SEQUENCE pdb_edge_id_seq TO v454_draws;
SET ROLE v454_draws;
SELECT pdb_next_edge_id();
RESET ROLE;
\set VERBOSITY default
REVOKE ALL ON SEQUENCE pdb_edge_id_seq FROM v454_draws;
REVOKE ALL ON SCHEMA plexaridb FROM v454_draws;
DROP ROLE v454_draws;

-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'V454D';
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['V454Draw'];

-- A SUBTRANSACTION rollback discards what it staged.  The access method
-- stages a write per transaction and discards the staging on a
-- whole-transaction abort, so an aborted writer publishes nothing; an
-- EXCEPTION block or ROLLBACK TO SAVEPOINT aborts only a subtransaction, and
-- a staged edge that survived its own rollback would be published at
-- commit: an edge no statement ever committed, visible by id and by
-- endpoint (an insert a trigger refused would become a row).
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT 956600+g, 'V69SubxNode', ARRAY['V69SubxNode'] FROM generate_series(0,1) g;
DO $$
BEGIN
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (956601, 956600, 956601, 'V69SubxK');
    RAISE EXCEPTION 'rolled back after staging';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'v69: %', SQLERRM;
END $$;
BEGIN;
SAVEPOINT v69;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (956602, 956600, 956601, 'V69SubxK');
ROLLBACK TO SAVEPOINT v69;
-- A write AFTER the rollback, in the same transaction, must survive.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (956603, 956601, 956600, 'V69SubxK');
COMMIT;
SELECT count(*) AS v69_phantoms_by_id FROM pdb_edges_topology WHERE edge_id IN (956601, 956602);
SELECT edge_id FROM pdb_edges_topology WHERE from_node IN (956600, 956601) ORDER BY 1;
SELECT count(*) AS v69_phantoms_after_build FROM
  (SELECT public.test_store_build()) b, pdb_edges_topology t WHERE t.edge_id IN (956601, 956602);

-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_id IN (956601, 956602, 956603);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['V69SubxNode'];

-- A minted id skips a live explicit id that outran the
-- sequence.  An explicit insert one ahead of pdb_edge_id_seq would make
-- the next minted id land on it, and the store would hide the new edge
-- behind the base entry owning the id (a Cypher CREATE loses an edge).  The
-- access method probes a minted id and re-mints on a collision, so no
-- create site sees the clash.
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT 956700+g, 'V70SeqNode', ARRAY['V70SeqNode'] FROM generate_series(0,1) g;
SELECT nextval('pdb_edge_id_seq') + 1 AS v70_ahead \gset
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (:v70_ahead, 956700, 956701, 'V70SeqK');
INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (956700, 956701, 'V70SeqK');
INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (956701, 956700, 'V70SeqK');
SELECT count(*) AS v70_edges, count(DISTINCT edge_id) AS v70_distinct_ids
  FROM pdb_edges WHERE edge_type = 'V70SeqK';
SELECT count(*) AS v70_minted_past_explicit
  FROM pdb_edges WHERE edge_type = 'V70SeqK' AND edge_id > :v70_ahead;

-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'V70SeqK';
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['V70SeqNode'];

-- A backend's OWN rebuild is visible to its own later
-- reads in the same transaction.  A scan of the topology pins this
-- backend's store mapping for the transaction (snapshot stability against
-- OTHER sessions' rebuilds); a build this backend then runs consumes the
-- delta into a base the pin keeps it from mapping, so a reader held to the
-- old base would see it plus an emptied delta -- the edge just written
-- gone.  The refresh honours the pin only against other backends' builds.
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT 956800+g, 'V71PinNode', ARRAY['V71PinNode'] FROM generate_series(0,1) g;
-- The edge is committed (in the shared delta) before the transaction that
-- pins, builds and reads: the build consumes it into the new base.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (956801, 956800, 956801, 'V71PinK');
BEGIN;
SELECT count(*) AS v71_pinning_scan FROM pdb_edges WHERE from_node = 956800;
SELECT public.test_store_build() IS NOT NULL AS v71_own_build;
SELECT count(*) AS v71_seen_after_own_build FROM pdb_friends_within(956800, 1, 'V71PinK');
COMMIT;
SELECT count(*) AS v71_seen_after_commit FROM pdb_friends_within(956800, 1, 'V71PinK');

-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'V71PinK';
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['V71PinNode'];

-- Staging survives the transaction acquiring its transaction id (xid).
-- An edge staged before the transaction has an xid (an EXISTING type:
-- nothing has written yet) carries an invalid id; the count trigger's
-- subtransaction then assigns one, and the next append must not take the
-- changed id for a previous transaction's leftover staging and discard it,
-- or a Cypher CREATE of several edges of an existing type would lose an
-- edge.  A new type writes its catalog row first, so only an existing type
-- reaches the case.  The test runs one Cypher CREATE of three edges of an
-- existing type, and two INSERT statements in one transaction.
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT 956900+g, 'V72XidNode', ARRAY['V72XidNode'] FROM generate_series(0,2) g;
INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (956900, 956901, 'V72XidK');
DELETE FROM pdb_edges WHERE edge_type = 'V72XidK';   -- the type now exists, no edges
SELECT pdb_cypher('MATCH (a:V72XidNode), (b:V72XidNode), (c:V72XidNode) '
                  'WHERE id(a) = 956900 AND id(b) = 956901 AND id(c) = 956902 '
                  'CREATE (a)-[:V72XidK]->(c), (a)-[:V72XidK]->(b), (b)-[:V72XidK]->(c)')->>'relationships_created' AS v72_created;
SELECT count(*) AS v72_visible FROM pdb_edges WHERE edge_type = 'V72XidK';
DELETE FROM pdb_edges WHERE edge_type = 'V72XidK';
BEGIN;
INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (956900, 956901, 'V72XidK');
INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (956900, 956902, 'V72XidK');
COMMIT;
SELECT count(*) AS v72_visible_two_statements FROM pdb_edges WHERE edge_type = 'V72XidK';

-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'V72XidK';
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['V72XidNode'];

-- ============================================================================
-- A delete recorded without an edge id frees the id it deletes
-- The two-argument pdb_graph_store_delta_remove records its delete by
-- endpoints alone.  The edge is gone both by scan and by id, and the id is
-- free again: a later insert under the same id (standing in for a
-- sequence that restarted and reuses it) is not refused as a duplicate.
-- ============================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT 957000+g, 'V73ZeroNode', ARRAY['V73ZeroNode'] FROM generate_series(0,1) g;
SELECT pdb_graph_store_delta_add(957000, 957001, NULL, 957050);
SELECT count(*) AS v73_added_by_id FROM pdb_edges_topology WHERE edge_id = 957050;
SELECT pdb_graph_store_delta_remove(957000, 957001);   -- no id: a zero-id DEL
SELECT count(*) AS v73_gone_by_scan FROM pdb_edges WHERE from_node = 957000;
SELECT count(*) AS v73_gone_by_id FROM pdb_edges_topology WHERE edge_id = 957050;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (957050, 957000, 957001, 'V73ZeroK');
SELECT count(*) AS v73_id_reused FROM pdb_edges WHERE edge_id = 957050;

-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'V73ZeroK';
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['V73ZeroNode'];

-- ============================================================================
-- ANALYZE samples the store.  Without a sample edge_id would have no
-- statistics, and an id equality would fall to PostgreSQL's default
-- selectivity, which on a large graph prices a one-edge probe at millions
-- of rows and picks a hash join over the whole payload table.  The test
-- holds the statistics (reltuples and relpages from the table's computed
-- size, n_distinct on edge_id) and a plan estimate of one row for an id
-- probe.
-- ============================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT 958000+g, 'V74AnNode', ARRAY['V74AnNode'] FROM generate_series(0,40) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 958100+g, 958000+g, 958000+((g+1)%41), 'V74AnK' FROM generate_series(0,40) g;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
ANALYZE pdb_edges_topology;
SELECT reltuples > 0 AS v74_reltuples_positive, relpages > 0 AS v74_relpages_positive
  FROM pg_class WHERE oid = 'pdb_edges_topology'::regclass;
SELECT n_distinct AS v74_edge_id_n_distinct
  FROM pg_stats WHERE tablename = 'pdb_edges_topology' AND attname = 'edge_id';
CREATE FUNCTION pg_temp.v74_plan_rows(q text) RETURNS int LANGUAGE plpgsql AS $$
DECLARE j json;
BEGIN
    EXECUTE 'EXPLAIN (FORMAT JSON) ' || q INTO j;
    RETURN (j->0->'Plan'->>'Plan Rows')::numeric::int;
END $$;
SELECT pg_temp.v74_plan_rows('SELECT * FROM pdb_edges_topology WHERE edge_id = 958100') AS v74_id_probe_rows;

-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'V74AnK';
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['V74AnNode'];

-- ============================================================================
-- = ANY(array) through pdb_graph_idx.  The index supports array search,
-- so "edge_id = ANY($1)" (the shape the Cypher Expand uses to fetch the
-- properties of the edges it keeps) is an index scan, not a full scan of
-- the topology.  This section holds the answers: the same as the
-- sequential scan's, with a repeated and a missing element.  The plan is
-- held by the EXPLAIN of an IN-list earlier in this file.
-- ============================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT 959000+g, 'V75AnyNode', ARRAY['V75AnyNode'] FROM generate_series(0,9) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 959100+g, 959000+g, 959000+((g+1)%10), 'V75AnyK' FROM generate_series(0,9) g;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SELECT count(*) AS v75_any_edge_ids
  FROM pdb_edges_topology WHERE edge_id = ANY(ARRAY[959100, 959103, 959107, 959107, 999999999]::bigint[]);
SELECT count(*) AS v75_any_from_nodes
  FROM pdb_edges_topology WHERE from_node = ANY(ARRAY[959000, 959001, 959001]::bigint[]);
-- An integer[] (an uncast literal array) takes the cross-type operator.
SELECT count(*) AS v75_any_integer_array
  FROM pdb_edges_topology WHERE from_node = ANY(ARRAY[959000, 959001]);
SET enable_indexscan = off; SET enable_bitmapscan = off;
SELECT count(*) AS v75_any_edge_ids_seq
  FROM pdb_edges_topology WHERE edge_id = ANY(ARRAY[959100, 959103, 959107, 959107, 999999999]::bigint[]);
RESET enable_indexscan; RESET enable_bitmapscan;
-- The index plan for an array key is held by the EXPLAIN earlier in this
-- file, whose edges span a dozen pages; these edges fill one page, where a
-- scan is right.

-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'V75AnyK';
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['V75AnyNode'];

-- ============================================================================
-- Node rows served from the store.  The extension's node table, pdb_nodes,
-- reads every column from the store: the id and the type, the properties
-- (from typed node columns or the store's per-node property records), the
-- labels (from the type, or a per-node record when they differ from it),
-- the graph membership and the timestamps.  The embedding is the one column
-- the store does not hold: it has its own table.
-- ============================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 976000+g, 'V76Node', ARRAY['V76Node'], jsonb_build_object('k', g)
FROM generate_series(1, 5) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (976100, 'V76Other', ARRAY['V76Other'], '{}');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;

-- pdb_nodes_pkey, the node table's pdb_graph_idx on node_id, serves by id.

-- Every node of the store, this test's among them.
SELECT count(*) AS v76_rows_are_the_stores_nodes
  FROM pdb_nodes WHERE node_id BETWEEN 976000 AND 976100;
SELECT node_id, node_type, properties, node_labels, graph_id, in_default,
       vector_embedding IS NULL AS emb_null, created_at IS NULL AS ts_null
  FROM pdb_nodes WHERE node_id BETWEEN 976001 AND 976002 ORDER BY 1;
-- The labels come from the type when they are exactly the type.
SELECT count(*) AS v76_labels_from_type
  FROM pdb_nodes WHERE node_id BETWEEN 976000 AND 976100
    AND node_labels = ARRAY[node_type];

-- By id, through the index: the key finds a node row, not a node's
-- neighbors.
SET enable_seqscan = off;
SELECT node_id, properties FROM pdb_nodes WHERE node_id = 976003;
SELECT count(*) AS v76_by_id FROM pdb_nodes
 WHERE node_id IN (976001, 976003, 976100, 976999);
RESET enable_seqscan;

-- The store is the source: a node written through pdb_nodes is the store's
-- at once, before any rebuild (pdb_nodes is on the access method), and the
-- rebuild keeps it.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (976006, 'V76Node', ARRAY['V76Node'], '{"k": 6}');
SELECT count(*) AS v76_before_rebuild FROM pdb_nodes WHERE node_id = 976006;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SELECT count(*) AS v76_after_rebuild FROM pdb_nodes WHERE node_id = 976006;

ANALYZE pdb_nodes;
SELECT reltuples::int >= 6 AS v76_analyze_sampled
  FROM pg_class WHERE oid = 'plexaridb.pdb_nodes'::regclass;

-- ============================================================================
-- Node writes through the access method.
-- A node written through the access method is one record in the delta (its
-- identity and its properties together), read back whole, carried through
-- the rebuild that takes it in, and refused a second time for the same id.
-- Its removal obeys the reference rule that stands in for the foreign
-- keys: a node an edge still names cannot be deleted.
-- ============================================================================
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels, graph_id, in_default)
VALUES (976200, 'V77Node', '{"w": 1}', ARRAY['V77Node', 'V77Extra'], 1, true);
SELECT node_id, node_type, properties, node_labels, graph_id, in_default
  FROM pdb_nodes WHERE node_id = 976200;
-- A second row for the same id is refused with a unique violation.
INSERT INTO pdb_nodes (node_id, node_type, properties) VALUES (976200, 'V77Node', '{"w": 2}');
-- An update replaces the record; the id is the row's identity and cannot
-- change.
UPDATE pdb_nodes SET properties = '{"w": 2}' WHERE node_id = 976200;
SELECT node_id, properties FROM pdb_nodes WHERE node_id = 976200;
UPDATE pdb_nodes SET node_id = 976201 WHERE node_id = 976200;
-- The rebuild takes it in whole: type, properties and both labels.  The
-- second label survives because the base records separately the nodes whose
-- labels are not exactly their type; without that record, such a node would
-- be reduced to its type at the first rebuild.
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SELECT node_id, node_type, properties, node_labels FROM pdb_nodes WHERE node_id = 976200;
SELECT pdb_node_props_read(976200) AS props_through_the_store;
-- The reference rule: an edge names 976001, so that node cannot be deleted.
-- pdb_nodes' delete guard would refuse first, with its own message; off for
-- this one statement, the access method's refusal is the one seen.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (976300, 976001, 976002, 'V77K');
ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_nodes_delete_guard;
DELETE FROM pdb_nodes WHERE node_id = 976001;
ALTER TABLE pdb_nodes ENABLE TRIGGER pdb_nodes_delete_guard;
-- with the edge gone it can
DELETE FROM pdb_edges WHERE edge_id = 976300;
DELETE FROM pdb_nodes WHERE node_id = 976001;
SELECT count(*) AS v77_deleted FROM pdb_nodes WHERE node_id = 976001;
-- and one no edge ever named
DELETE FROM pdb_nodes WHERE node_id = 976200;
SELECT count(*) AS v77_written_node_deleted FROM pdb_nodes WHERE node_id = 976200;

-- ============================================================================
-- Every kind of node record at once.  A base that holds all of them (typed
-- node columns, per-node property records, graph membership, timestamps
-- and labels that differ from the type) must read back exactly the rows it
-- was built from.  The reader maps the base's parts in one fixed order and
-- the build writes them in that order; if the two disagreed, every pointer
-- past the first mismatch would be wrong and the first read would crash,
-- which no size check catches because the total still adds up.  This
-- comparison fails if any part's mapping moves.
-- ============================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (976400, 'V78Node', ARRAY['V78Node'], '{"created": 100, "ip": "10.0.0.9"}'),
       (976401, 'V78Node', ARRAY['V78Node', 'V78Second'], '{"created": 101, "ip": "10.0.0.8"}'),
       (976402, 'V78Node', ARRAY['V78Node'], '{"created": 102, "ip": "10.0.0.7", "odd": true}'),
       (976403, 'V78Other', ARRAY['V78Other'], '{}');
-- A graph_id names a graph, so the graph is registered first.
INSERT INTO pdb_graphs (graph_id, graph_name) VALUES (1007, 'v78_graph') ON CONFLICT DO NOTHING;
UPDATE pdb_nodes SET graph_id = 1007, in_default = false WHERE node_id = 976402;
SELECT pdb_store_register_node_column('V78Node', 'created', 'int64');
SELECT pdb_store_register_node_column('V78Node', 'ip', 'str');
-- The build's notice counts every node in the database, which this section
-- does not assert, so notices are off for the build.
SET client_min_messages = warning;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
-- The store reports typed columns, covered nodes and per-node property
-- records.
SELECT (regexp_match(pdb_graph_store_info(), 'node_columns=(\d+)'))[1]::int AS columns,
       (regexp_match(pdb_graph_store_info(), 'node_covered=(\d+)'))[1]::int >= 1 AS covered_some,
       (regexp_match(pdb_graph_store_info(), 'node_payload=(\d+)'))[1]::int >= 1 AS records_some;
-- Every column of every node reads back as it was written: the typed
-- columns (created, ip), a per-node property record (the odd key), labels
-- that differ from the type (V78Second), membership (graph 7, not in the
-- default graph) and the timestamps.
SELECT node_id, node_type, properties, node_labels, graph_id, in_default,
       created_at IS NOT NULL AS has_created, updated_at IS NOT NULL AS has_updated
  FROM pdb_nodes WHERE node_id BETWEEN 976400 AND 976403 ORDER BY 1;

-- The node_labels array defines a node's labels.  Every label scan filters
-- node_labels @> ARRAY['L'], served by the index pdb_nodes_labels from the
-- store's index of nodes by label and rechecked on the row, so a label scan
-- answers from the array alone and must NOT answer from node_type.  The
-- two cases where they differ are the point: a node inserted with no
-- labels, and a node whose last label was removed, are invisible to MATCH
-- and stay invisible.  Nothing between the array and the scan may add the
-- type back.
SET client_min_messages = warning;
DELETE FROM pdb_nodes WHERE node_type IN ('V79Lab', 'V79Bare');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (976500, 'V79Lab',  ARRAY['V79Lab'],             '{}'::jsonb),
  (976501, 'V79Lab',  ARRAY['V79Lab', 'V79Extra'], '{}'::jsonb),
  (976502, 'V79Bare', ARRAY[]::text[],             '{}'::jsonb);
SET client_min_messages = notice;
-- The label index exists and the scan uses it.
SELECT count(*) AS v79_label_index FROM pg_indexes
 WHERE tablename = 'pdb_nodes' AND indexname = 'pdb_nodes_labels';
CREATE FUNCTION v79_plan_uses(q text, needle text) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE l text;
BEGIN
    FOR l IN EXECUTE 'EXPLAIN (COSTS OFF) ' || q LOOP
        IF l LIKE '%' || needle || '%' THEN RETURN true; END IF;
    END LOOP;
    RETURN false;
END $$;
SET enable_seqscan = off;
SELECT v79_plan_uses($$SELECT node_id FROM pdb_nodes WHERE node_labels @> ARRAY['V79Lab']::text[]$$,
                     'pdb_nodes_labels') AS v79_index_scan;
RESET enable_seqscan;
DROP FUNCTION v79_plan_uses(text, text);
-- The label set through the index and through the array agree, and the
-- node with only a type is in neither.
SELECT count(*) AS v79_index_not_in_array FROM (
    SELECT node_id FROM pdb_nodes WHERE node_labels @> ARRAY['V79Lab']::text[]
       AND node_id BETWEEN 976500 AND 976502
    EXCEPT
    SELECT node_id FROM pdb_nodes WHERE 'V79Lab' = ANY(node_labels)
       AND node_id BETWEEN 976500 AND 976502
) x;
SELECT node_id FROM pdb_nodes WHERE node_labels @> ARRAY['V79Bare']::text[] ORDER BY 1;
-- The node with only a type is NOT a V79Bare to MATCH.
SELECT pdb_cypher($$MATCH (n:V79Bare) RETURN count(n) AS c$$) AS v79_type_only_invisible;
SELECT pdb_cypher($$MATCH (n:V79Lab) RETURN count(n) AS c$$) AS v79_labelled_visible;
-- A multi-label MATCH requires every label, not any one of them.
SELECT pdb_cypher($$MATCH (n:V79Lab:V79Extra) RETURN count(n) AS c$$) AS v79_multi_label;
-- An UPDATE that KEEPS a label and adds one: the scan reads the node's
-- current record, which holds both labels, and each one matches.
SET client_min_messages = warning;
UPDATE pdb_nodes SET node_labels = ARRAY['V79Lab', 'V79More'] WHERE node_id = 976500;
SET client_min_messages = notice;
SELECT node_labels FROM pdb_nodes WHERE node_id = 976500;
SELECT pdb_cypher($$MATCH (n:V79Lab) RETURN count(n) AS c$$) AS v79_kept_label_visible;
SELECT pdb_cypher($$MATCH (n:V79More) RETURN count(n) AS c$$) AS v79_added_label_visible;
-- Removing the last label removes the node from MATCH.
SET client_min_messages = warning;
UPDATE pdb_nodes SET node_labels = ARRAY[]::text[] WHERE node_id = 976500;
SET client_min_messages = notice;
SELECT pdb_cypher($$MATCH (n:V79Lab) RETURN count(n) AS c$$) AS v79_after_remove;
-- An UPDATE that does not touch the labels leaves them alone.
SET client_min_messages = warning;
UPDATE pdb_nodes SET properties = '{"k": 1}'::jsonb WHERE node_id = 976501;
SET client_min_messages = notice;
SELECT node_labels FROM pdb_nodes WHERE node_id = 976501;
-- A delete takes the node out of the scan.
SET client_min_messages = warning;
DELETE FROM pdb_nodes WHERE node_id = 976501;
SET client_min_messages = notice;
SELECT pdb_cypher($$MATCH (n:V79Extra) RETURN count(n) AS c$$) AS v79_after_delete;
-- A rebuild, which moves the writes into the base's index of nodes by
-- label, agrees with the records it replaces.
SET client_min_messages = warning;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT count(*) AS v79_rebuild_disagrees FROM (
    SELECT node_id, unnest(node_labels) AS label FROM pdb_nodes
     WHERE node_id BETWEEN 976500 AND 976502
    EXCEPT
    SELECT n.node_id, l FROM pdb_nodes n, unnest(ARRAY['V79Lab', 'V79Extra', 'V79More']) l
     WHERE n.node_labels @> ARRAY[l] AND n.node_id BETWEEN 976500 AND 976502
) x;
SELECT pdb_cypher($$MATCH (n:V79Bare) RETURN count(n) AS c$$) AS v79_type_only_invisible_after_build;

-- ============================================================================
-- A node row's address names a version.  The executor
-- reads a node row back by address after changing it: the row being updated,
-- before the update, to build the new one; the old row after it, for AFTER
-- triggers, transition tables and DELETE ... RETURNING; the new one for an
-- AFTER ROW trigger's NEW.  Each read must get the version it names.  With
-- one address per node id they would all get the current row: the old side
-- of an update would be the new row, and a delete's AFTER trigger and
-- RETURNING would find nothing and raise.
-- ============================================================================
CREATE TABLE v80_log (seq serial, tag text, id bigint, props jsonb);
CREATE FUNCTION v80_row_trg() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP IN ('UPDATE', 'DELETE') THEN
        INSERT INTO v80_log (tag, id, props)
        VALUES (TG_NAME || ' ' || TG_OP || ' old', OLD.node_id, OLD.properties);
    END IF;
    IF TG_OP IN ('INSERT', 'UPDATE') THEN
        INSERT INTO v80_log (tag, id, props)
        VALUES (TG_NAME || ' ' || TG_OP || ' new', NEW.node_id, NEW.properties);
    END IF;
    RETURN NULL;
END $$;
CREATE FUNCTION v80_stmt_trg() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'UPDATE' THEN
        INSERT INTO v80_log (tag, id, props)
        SELECT 'transition old', node_id, properties FROM v80_old;
        INSERT INTO v80_log (tag, id, props)
        SELECT 'transition new', node_id, properties FROM v80_new;
    ELSE
        INSERT INTO v80_log (tag, id, props)
        SELECT 'transition deleted', node_id, properties FROM v80_old;
    END IF;
    RETURN NULL;
END $$;
-- A BEFORE ROW trigger makes every UPDATE lock its row first, through the
-- access method's tuple_lock.
CREATE FUNCTION v80_stamp() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.properties := NEW.properties || '{"stamped": true}';
    RETURN NEW;
END $$;
CREATE TRIGGER v80_before BEFORE UPDATE ON pdb_nodes
    FOR EACH ROW EXECUTE FUNCTION v80_stamp();
CREATE TRIGGER v80_after AFTER INSERT OR UPDATE OR DELETE ON pdb_nodes
    FOR EACH ROW EXECUTE FUNCTION v80_row_trg();
CREATE TRIGGER v80_upd_tt AFTER UPDATE ON pdb_nodes
    REFERENCING OLD TABLE AS v80_old NEW TABLE AS v80_new
    FOR EACH STATEMENT EXECUTE FUNCTION v80_stmt_trg();
CREATE TRIGGER v80_del_tt AFTER DELETE ON pdb_nodes
    REFERENCING OLD TABLE AS v80_old
    FOR EACH STATEMENT EXECUTE FUNCTION v80_stmt_trg();

-- An insert, then an update: the AFTER ROW trigger reads the inserted row
-- back by the address the insert handed out, and the update's old side is
-- the row as it was, in the row trigger and the transition table alike.
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
VALUES (976600, 'V80Node', '{"v": 1}', ARRAY['V80Node']);
UPDATE pdb_nodes SET properties = '{"v": 2}' WHERE node_id = 976600;
SELECT tag, id, props FROM v80_log ORDER BY seq;
TRUNCATE v80_log;

-- Two updates of one node in one transaction, to different columns: the
-- second builds its row from the first's, and its old side is the first's.
-- The graph_id the second writes names a graph registered here, with an
-- id the catalog's sequence does not reach.
INSERT INTO pdb_graphs (graph_id, graph_name) VALUES (1003, 'v80_graph') ON CONFLICT DO NOTHING;
BEGIN;
UPDATE pdb_nodes SET properties = '{"v": 3}' WHERE node_id = 976600;
UPDATE pdb_nodes SET graph_id = 1003 WHERE node_id = 976600;
COMMIT;
SELECT node_id, properties, graph_id FROM pdb_nodes WHERE node_id = 976600;
SELECT tag, id, props FROM v80_log WHERE tag LIKE 'v80_after%' ORDER BY seq;
TRUNCATE v80_log;

-- A deferred trigger fires at commit, after both updates have run: each
-- event still reads the two versions its own update saw.
CREATE CONSTRAINT TRIGGER v80_deferred AFTER UPDATE ON pdb_nodes
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION v80_row_trg();
BEGIN;
UPDATE pdb_nodes SET properties = '{"v": 4}' WHERE node_id = 976600;
UPDATE pdb_nodes SET properties = '{"v": 5}' WHERE node_id = 976600;
COMMIT;
SELECT tag, id, props FROM v80_log WHERE tag LIKE 'v80_deferred%' ORDER BY seq;
DROP TRIGGER v80_deferred ON pdb_nodes;
TRUNCATE v80_log;

-- A delete: the AFTER ROW trigger, the transition table and RETURNING all
-- read the row the delete removed.
DELETE FROM pdb_nodes WHERE node_id = 976600 RETURNING node_id, properties;
SELECT tag, id, props FROM v80_log ORDER BY seq;
TRUNCATE v80_log;

-- A delete and an insert of one id in one transaction: two versions at one
-- id, each read back as itself.
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
VALUES (976601, 'V80Node', '{"r": 1}', ARRAY['V80Node']);
BEGIN;
DELETE FROM pdb_nodes WHERE node_id = 976601;
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
VALUES (976601, 'V80Node', '{"r": 2}', ARRAY['V80Node']);
COMMIT;
SELECT tag, id, props FROM v80_log ORDER BY seq;
SELECT node_id, properties FROM pdb_nodes WHERE node_id = 976601;
TRUNCATE v80_log;

-- Row locks find the row and hold the node's advisory lock (objsubid 4,
-- the node locks) at the strength asked; the isolation spec
-- tam_node_locking tests contention between sessions.
BEGIN;
SELECT node_id FROM pdb_nodes WHERE node_id = 976601 FOR UPDATE;
SELECT node_id FROM pdb_nodes WHERE node_id = 976601 FOR KEY SHARE;
SELECT mode FROM pg_locks
 WHERE locktype = 'advisory' AND objsubid = 4 AND pid = pg_backend_pid()
 ORDER BY 1;
COMMIT;

-- Labels: an empty list reads back empty, from the delta and from the base
-- after a rebuild (the base records labels that differ from the type); a
-- NULL array is no labels.  More than 16, or a NULL among them, is refused,
-- not trimmed.
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
VALUES (976602, 'V80Bare', '{}', ARRAY[]::text[]);
INSERT INTO pdb_nodes (node_id, node_type, properties) VALUES (976603, 'V80Bare', '{}');
SELECT node_id, node_labels FROM pdb_nodes WHERE node_id IN (976602, 976603) ORDER BY 1;
-- Every node of a type keeps its own labels through the rebuild, not only
-- the first node of the type whose labels differ from the type.
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (976610, 'V80Heap', ARRAY['V80Heap', 'V80X'], '{}'),
  (976611, 'V80Heap', ARRAY['V80Heap', 'V80Y'], '{}'),
  (976612, 'V80Heap', ARRAY[]::text[], '{}');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT node_id, node_labels FROM pdb_nodes WHERE node_id IN (976602, 976603) ORDER BY 1;
SELECT n.node_id, n.node_labels AS heap, s.node_labels AS store
  FROM pdb_nodes n JOIN pdb_nodes s USING (node_id)
 WHERE n.node_id BETWEEN 976610 AND 976612 ORDER BY 1;
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT 976604, 'V80Many', array_agg('L' || g) FROM generate_series(1, 17) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
VALUES (976605, 'V80Null', ARRAY['V80Null', NULL]);
SELECT count(*) AS v80_refused_rows_absent FROM pdb_nodes WHERE node_id IN (976604, 976605);
TRUNCATE v80_log;

-- TABLESAMPLE: a sample block of the node table is one node.  The test
-- holds the cases where a sample is deterministic: every node at 100
-- percent, none at 0.
SELECT (SELECT count(*) FROM pdb_nodes TABLESAMPLE BERNOULLI (100)) =
       (SELECT count(*) FROM pdb_nodes) AS v80_sample_all,
       (SELECT count(*) FROM pdb_nodes TABLESAMPLE BERNOULLI (0)) AS v80_sample_none,
       (SELECT count(*) FROM pdb_nodes TABLESAMPLE SYSTEM (100)) =
       (SELECT count(*) FROM pdb_nodes) AS v80_system_all;

-- COPY, the bulk insert path, ends in the access method's
-- finish_bulk_insert; its AFTER ROW triggers read each row back by its
-- address.
COPY pdb_nodes (node_id, node_type, properties, node_labels) FROM stdin;
976606	V80Copy	{"c": 1}	{V80Copy}
976607	V80Copy	{"c": 2}	{V80Copy,V80Second}
\.
SELECT node_id, properties, node_labels FROM pdb_nodes
 WHERE node_id IN (976606, 976607) ORDER BY 1;
SELECT tag, id, props FROM v80_log ORDER BY seq;

-- The V80 rows leave through the table they came in by.
DELETE FROM pdb_nodes WHERE node_id BETWEEN 976600 AND 976607;
DROP TRIGGER v80_before ON pdb_nodes;
DROP TRIGGER v80_after ON pdb_nodes;
DROP TRIGGER v80_upd_tt ON pdb_nodes;
DROP TRIGGER v80_del_tt ON pdb_nodes;
DROP FUNCTION v80_row_trg(), v80_stmt_trg(), v80_stamp();
DROP TABLE v80_log;

-- ============================================================================
-- An edge or payload row's address names a version too.  With one address
-- per edge id, the executor's read of the row being updated (the read the
-- new row is built from) would find the version the transaction had
-- replaced, so a second UPDATE of one row in a transaction would undo the
-- first, with no error.  For each table: two updates of different columns
-- keep both; row triggers read each update's OLD and NEW; a deferred
-- trigger reads each update's own versions at commit; DELETE ... RETURNING
-- reads the row the delete removed.
-- ============================================================================
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (976700, 'V81Node', ARRAY['V81Node'], '{}'),
  (976701, 'V81Node', ARRAY['V81Node'], '{}'),
  (976702, 'V81Node', ARRAY['V81Node'], '{}');
SET client_min_messages = notice;
-- On the extension's own topology and payload tables, in this test's own
-- database: its row triggers sit beside theirs, and are dropped below.
CREATE TABLE v81_log (seq serial, tag text, id bigint, val jsonb);
-- One trigger function for both tables logs the row as JSON, less its id
-- and its type's id (a number the catalog assigns).
CREATE FUNCTION v81_row_trg() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP IN ('UPDATE', 'DELETE') THEN
        INSERT INTO v81_log (tag, id, val)
        VALUES (TG_NAME || ' ' || TG_OP || ' old', OLD.edge_id, to_jsonb(OLD) - 'edge_id' - 'edge_type_id');
    END IF;
    IF TG_OP IN ('INSERT', 'UPDATE') THEN
        INSERT INTO v81_log (tag, id, val)
        VALUES (TG_NAME || ' ' || TG_OP || ' new', NEW.edge_id, to_jsonb(NEW) - 'edge_id' - 'edge_type_id');
    END IF;
    RETURN NULL;
END $$;
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id, graph_id, in_default)
VALUES (976750, 976700, 976701, pdb_edge_type_id('V81K'), 1, true);
INSERT INTO pdb_edge_payload (edge_id, properties) VALUES (976750, '{"a": 0}');
CREATE TRIGGER v81_edges_after AFTER INSERT OR UPDATE OR DELETE ON pdb_edges_topology
    FOR EACH ROW EXECUTE FUNCTION v81_row_trg();
CREATE TRIGGER v81_payload_after AFTER INSERT OR UPDATE OR DELETE ON pdb_edge_payload
    FOR EACH ROW EXECUTE FUNCTION v81_row_trg();

-- The edge table: two updates of different columns in one transaction keep
-- both.
BEGIN;
UPDATE pdb_edges_topology SET to_node = 976702 WHERE edge_id = 976750;
UPDATE pdb_edges_topology SET in_default = false WHERE edge_id = 976750;
COMMIT;
SELECT edge_id, from_node, to_node, in_default FROM pdb_edges_topology WHERE edge_id = 976750;
-- The payload table: the same.
BEGIN;
UPDATE pdb_edge_payload SET properties = '{"a": 1}' WHERE edge_id = 976750;
UPDATE pdb_edge_payload SET weight = 2 WHERE edge_id = 976750;
COMMIT;
SELECT edge_id, properties, weight FROM pdb_edge_payload WHERE edge_id = 976750;
-- Each update's row trigger read its own OLD and NEW.
SELECT tag, id, val FROM v81_log ORDER BY seq;
TRUNCATE v81_log;

-- A deferred trigger fires at commit, after both updates of each table:
-- every event still reads the two versions its own update saw.
CREATE CONSTRAINT TRIGGER v81_edges_deferred AFTER UPDATE ON pdb_edges_topology
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION v81_row_trg();
CREATE CONSTRAINT TRIGGER v81_payload_deferred AFTER UPDATE ON pdb_edge_payload
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION v81_row_trg();
BEGIN;
UPDATE pdb_edges_topology SET to_node = 976701 WHERE edge_id = 976750;
UPDATE pdb_edges_topology SET in_default = true WHERE edge_id = 976750;
UPDATE pdb_edge_payload SET properties = '{"a": 2}' WHERE edge_id = 976750;
UPDATE pdb_edge_payload SET weight = 3 WHERE edge_id = 976750;
COMMIT;
SELECT tag, id, val FROM v81_log WHERE tag LIKE '%deferred%' ORDER BY seq;
DROP TRIGGER v81_edges_deferred ON pdb_edges_topology;
DROP TRIGGER v81_payload_deferred ON pdb_edge_payload;
TRUNCATE v81_log;

-- DELETE ... RETURNING and the AFTER ROW trigger read the row the delete
-- removed: the payload row first, then the edge.
DELETE FROM pdb_edge_payload WHERE edge_id = 976750 RETURNING edge_id, properties, weight;
DELETE FROM pdb_edges_topology WHERE edge_id = 976750
    RETURNING edge_id, from_node, to_node, in_default;
SELECT tag, id, val FROM v81_log ORDER BY seq;

-- The V81 objects are dropped.
DROP TRIGGER v81_edges_after ON pdb_edges_topology;
DROP TRIGGER v81_payload_after ON pdb_edge_payload;
DROP FUNCTION v81_row_trg();
DROP TABLE v81_log;
DELETE FROM pdb_edge_type_counts WHERE edge_type = 'V81K';

-- ============================================================================
-- A rolled-back savepoint keeps the transaction's earlier writes visible
-- to it.  A subtransaction's abort truncates the staging to its
-- savepoint and rebuilds the staging's indexes from what remains.  The maps
-- from an id to its last node write, edge property version and node property
-- version must be refilled too: reset and left empty, the transaction would
-- stop seeing the writes it made before the savepoint, which commit publishes.
-- For each of the three: a write before the savepoint stays visible after
-- ROLLBACK TO it and one after it does not, and the same holds when a
-- PL/pgSQL exception block catches an error.
-- ============================================================================
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (976800, 'V82Node', ARRAY['V82Node'], '{}'),
  (976801, 'V82Node', ARRAY['V82Node'], '{}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (976850, 976800, 976801, 'V82K');
SET client_min_messages = notice;

BEGIN;
-- A node, an edge property version and a node property version before the
-- savepoint, and each again after it.
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
VALUES (976810, 'V82Node', ARRAY['V82Node']);
DO $$ BEGIN
    PERFORM pdb_edge_props_write(976850, '{"before": 1}');
    PERFORM pdb_node_props_write(976800, '{"before": 1}');
END $$;
SAVEPOINT s;
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
VALUES (976811, 'V82Node', ARRAY['V82Node']);
DO $$ BEGIN
    PERFORM pdb_edge_props_write(976850, '{"after": 1}');
    PERFORM pdb_node_props_write(976800, '{"after": 1}');
END $$;
ROLLBACK TO s;
SELECT (SELECT count(*) FROM pdb_nodes WHERE node_id = 976810) AS node_before,
       (SELECT count(*) FROM pdb_nodes WHERE node_id = 976811) AS node_after,
       pdb_edge_props_read(976850) AS edge_props,
       pdb_node_props_read(976800) AS node_props;
COMMIT;
-- Commit publishes what the transaction saw.
SELECT (SELECT count(*) FROM pdb_nodes WHERE node_id IN (976810, 976811)) AS nodes_committed,
       pdb_edge_props_read(976850) AS edge_props,
       pdb_node_props_read(976800) AS node_props;

-- An error an exception block catches rolls back only the block's writes.
DO $$
BEGIN
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (976812, 'V82Node', ARRAY['V82Node']);
    PERFORM pdb_edge_props_write(976850, '{"before": 2}');
    PERFORM pdb_node_props_write(976800, '{"before": 2}');
    BEGIN
        PERFORM pdb_node_props_write(976800, '{"inner": 1}');
        RAISE EXCEPTION 'v82 caught';
    EXCEPTION WHEN OTHERS THEN
        NULL;
    END;
    RAISE NOTICE 'after the block: node %, edge props %, node props %',
        (SELECT count(*) FROM pdb_nodes WHERE node_id = 976812),
        pdb_edge_props_read(976850), pdb_node_props_read(976800);
END $$;

-- The V82 rows leave through the table they came in by.
DELETE FROM pdb_nodes WHERE node_id BETWEEN 976810 AND 976812;
DELETE FROM pdb_edges WHERE edge_id = 976850;
DELETE FROM pdb_edge_type_counts WHERE edge_type = 'V82K';

-- ============================================================================
-- The reference rule for tables that name a node.
-- A foreign key must reference a unique b-tree index, and none can be built
-- over the node access method, so two triggers take the place of keys into
-- pdb_nodes: a check on the table that names a node, and a cascade and a
-- truncate action on the node table.  The check fires AFTER ROW, once the
-- statement's writes are done, as a foreign key's check does.  The section
-- uses the node table and two scratch tables that name its nodes by
-- different columns; the cascade trigger sits on pdb_nodes for the
-- section.
-- ============================================================================
CREATE TABLE v83_ref_a (id serial, node_id bigint);
CREATE TABLE v83_ref_b (id serial, nid bigint);
CREATE TRIGGER v83_ref_a_check AFTER INSERT OR UPDATE OF node_id ON v83_ref_a
    FOR EACH ROW EXECUTE FUNCTION pdb_node_ref_check('node_id', 'v83_ref_a_node_id_fkey');
CREATE TRIGGER v83_ref_b_check AFTER INSERT OR UPDATE OF nid ON v83_ref_b
    FOR EACH ROW EXECUTE FUNCTION pdb_node_ref_check('nid', 'v83_ref_b_nid_fkey');
CREATE TRIGGER v83_nodes_ref_cascade AFTER DELETE ON pdb_nodes
    REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_node_ref_action('v83_ref_a', 'node_id',
                                                            'v83_ref_b', 'nid');
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES
  (976900, 'V83Node', ARRAY['V83Node']),
  (976901, 'V83Node', ARRAY['V83Node']);

-- A row naming a node that exists goes in, whichever column names it; one
-- naming no node is refused with the key's error; a NULL names none, and
-- passes.
INSERT INTO v83_ref_a (node_id) VALUES (976900), (976901);
INSERT INTO v83_ref_b (nid) VALUES (976901);
INSERT INTO v83_ref_a (node_id) VALUES (976999);
INSERT INTO v83_ref_b (nid) VALUES (NULL);
UPDATE v83_ref_a SET node_id = 976998 WHERE node_id = 976900;
-- The check runs at the end of the statement, so a node the statement
-- writes counts, even in a CTE the main query does not read, which
-- PostgreSQL runs after the main query (the mapped-graph sync writes its
-- map rows and their nodes this way).
WITH n AS (INSERT INTO pdb_nodes (node_id, node_type, node_labels)
           VALUES (976902, 'V83Node', ARRAY['V83Node']))
INSERT INTO v83_ref_a (node_id) VALUES (976902);
SELECT count(*) AS a_naming_cte_node FROM v83_ref_a WHERE node_id = 976902;
-- The check refuses to fire at any other time.
CREATE TRIGGER v83_ref_b_early BEFORE INSERT ON v83_ref_b
    FOR EACH ROW EXECUTE FUNCTION pdb_node_ref_check('nid', 'v83_ref_b_nid_fkey');
INSERT INTO v83_ref_b (nid) VALUES (976901);
DROP TRIGGER v83_ref_b_early ON v83_ref_b;
-- A row the statement's own cascade has deleted by the time the check runs
-- is not checked, as under a key: the node and the row naming it go
-- together.
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
VALUES (976903, 'V83Node', ARRAY['V83Node']);
WITH r AS (INSERT INTO v83_ref_b (nid) VALUES (976903))
DELETE FROM pdb_nodes WHERE node_id = 976903;
SELECT (SELECT count(*) FROM v83_ref_b WHERE nid = 976903) AS b_naming_taken,
       (SELECT count(*) FROM pdb_nodes WHERE node_id = 976903) AS node_taken;
-- The check holds the node's lock at KEY SHARE until commit, as a foreign
-- key's check holds the row's; a delete of the node waits (the isolation
-- spec tam_node_locking tests it).
BEGIN;
INSERT INTO v83_ref_a (node_id) VALUES (976900);
SELECT mode FROM pg_locks
 WHERE locktype = 'advisory' AND objsubid = 4 AND pid = pg_backend_pid()
 ORDER BY 1;
COMMIT;

-- Deleting a node deletes the rows that name it, in every table listed,
-- and no others.
DELETE FROM pdb_nodes WHERE node_id = 976900;
SELECT (SELECT count(*) FROM v83_ref_a WHERE node_id = 976900) AS a_naming_deleted,
       (SELECT count(*) FROM v83_ref_a WHERE node_id = 976901) AS a_naming_kept,
       (SELECT count(*) FROM v83_ref_b WHERE nid = 976901) AS b_naming_kept,
       (SELECT count(*) FROM v83_ref_b WHERE nid IS NULL) AS b_null_kept;

-- TRUNCATE empties the tables, as TRUNCATE ... CASCADE would under a
-- foreign key.  The trigger sits on a heap stand-in, so the test's truncate
-- touches nothing but its own rows.
CREATE TABLE v83_parent (node_id bigint);
CREATE TRIGGER v83_parent_ref_truncate AFTER TRUNCATE ON v83_parent
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_node_ref_action('v83_ref_a', 'node_id',
                                                            'v83_ref_b', 'nid');
TRUNCATE v83_parent;
SELECT (SELECT count(*) FROM v83_ref_a) AS a_rows, (SELECT count(*) FROM v83_ref_b) AS b_rows;

-- The V83 objects are dropped.
DELETE FROM pdb_nodes WHERE node_id BETWEEN 976900 AND 976903;
DROP TRIGGER v83_nodes_ref_cascade ON pdb_nodes;
DROP TABLE v83_parent;
DROP TABLE v83_ref_a;
DROP TABLE v83_ref_b;

-- ============================================================================
-- A node whose id is beyond the delta's address space.  Addressing a node
-- outside the base by its id covers ids up to 6.25e11; a loader may give
-- ids a type prefix that reaches about 6e14, so a larger id is addressed
-- through a transaction-scoped registry instead, or such a node could not
-- be written through the access method at all.  The node is inserted, read
-- by a scan and by the index, updated and deleted with its row triggers
-- reading OLD and NEW, and after a rebuild read from the base.
-- ============================================================================
CREATE TABLE v84_log (seq serial, tag text, id bigint, props jsonb);
CREATE FUNCTION v84_row_trg() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP IN ('UPDATE', 'DELETE') THEN
        INSERT INTO v84_log (tag, id, props)
        VALUES (TG_OP || ' old', OLD.node_id, OLD.properties);
    END IF;
    IF TG_OP IN ('INSERT', 'UPDATE') THEN
        INSERT INTO v84_log (tag, id, props)
        VALUES (TG_OP || ' new', NEW.node_id, NEW.properties);
    END IF;
    RETURN NULL;
END $$;
CREATE TRIGGER v84_after AFTER INSERT OR UPDATE OR DELETE ON pdb_nodes
    FOR EACH ROW EXECUTE FUNCTION v84_row_trg();

-- One id just past the address space, one far past it.
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels) VALUES
  (625000000001, 'V84Node', '{"v": 1}', ARRAY['V84Node']),
  (600000000000001, 'V84Node', '{"v": 1}', ARRAY['V84Node']);
SELECT node_id, properties FROM pdb_nodes
 WHERE node_id IN (625000000001, 600000000000001) ORDER BY 1;
SET enable_seqscan = off;
SELECT node_id, properties FROM pdb_nodes WHERE node_id = 600000000000001;
RESET enable_seqscan;
UPDATE pdb_nodes SET properties = '{"v": 2}' WHERE node_id = 600000000000001;
INSERT INTO pdb_graphs (graph_id, graph_name) VALUES (1003, 'v80_graph') ON CONFLICT DO NOTHING;
BEGIN;
UPDATE pdb_nodes SET properties = '{"v": 3}' WHERE node_id = 625000000001;
UPDATE pdb_nodes SET graph_id = 1003 WHERE node_id = 625000000001;
COMMIT;
SELECT node_id, properties, graph_id FROM pdb_nodes
 WHERE node_id IN (625000000001, 600000000000001) ORDER BY 1;
DELETE FROM pdb_nodes WHERE node_id = 600000000000001 RETURNING node_id, properties;
SELECT tag, id, props FROM v84_log ORDER BY seq;
-- After a rebuild the node is in the base, addressed by its position
-- there.
SET client_min_messages = warning;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT node_id, properties, graph_id FROM pdb_nodes WHERE node_id = 625000000001;

-- A duplicate id's unique violation names the node key, as a heap's b-tree
-- would, so the node writers that absorb a concurrent duplicate (the
-- upserts written without ON CONFLICT) recognize it on the access method
-- too.
DO $$
DECLARE c text;
BEGIN
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (625000000001, 'V84Node', ARRAY['V84Node']);
EXCEPTION WHEN unique_violation THEN
    GET STACKED DIAGNOSTICS c = CONSTRAINT_NAME;
    RAISE NOTICE 'the duplicate names %', c;
END $$;

-- The V84 objects are dropped.
DELETE FROM pdb_nodes WHERE node_id IN (625000000001, 600000000000001);
DROP TRIGGER v84_after ON pdb_nodes;
DROP FUNCTION v84_row_trg();
DROP TABLE v84_log;

-- ============================================================================
-- The reference rule for an edge's endpoints.  An edge's endpoints name
-- nodes.  No foreign key can reference pdb_nodes on the access method, so
-- a constraint trigger on the topology checks them where a key would: at
-- the end of the statement, or at commit when deferred (a bulk loader may
-- defer the check, never skip it), and not while DISABLE TRIGGER ALL holds.
-- The section runs on the real tables: the topology's constraint trigger
-- pdb_edges_endpoints is the check.
-- ============================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES
  (977301, 'V94Node', ARRAY['V94Node']),
  (977302, 'V94Node', ARRAY['V94Node']);

-- An edge between nodes that exist goes in; one naming no node is refused,
-- at either end, with the endpoint key's error.
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
VALUES (977350, 977301, 977302, pdb_edge_type_id('V94K'));
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
VALUES (977351, 977301, 977399, pdb_edge_type_id('V94K'));
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
VALUES (977352, 977399, 977302, pdb_edge_type_id('V94K'));
-- An update that moves an endpoint to no node is refused; to a node, it
-- goes in.
UPDATE pdb_edges_topology SET to_node = 977398 WHERE edge_id = 977350;
UPDATE pdb_edges_topology SET to_node = 977301 WHERE edge_id = 977350;
-- The check runs at the end of the statement, so a node the statement
-- writes counts, even in a CTE the main query does not read, which
-- PostgreSQL runs after the main query (pdb_graph_bulk_load writes an
-- edge's generated endpoints this way).
WITH n AS (INSERT INTO pdb_nodes (node_id, node_type, node_labels)
           VALUES (977303, 'V94Node', ARRAY['V94Node']))
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
VALUES (977354, 977301, 977303, pdb_edge_type_id('V94K'));
-- Deferred to commit, an edge may name a node the transaction writes
-- later ...
BEGIN;
SET CONSTRAINTS plexaridb.pdb_edges_endpoints DEFERRED;
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
VALUES (977355, 977304, 977301, pdb_edge_type_id('V94K'));
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
VALUES (977304, 'V94Node', ARRAY['V94Node']);
COMMIT;
-- ... and one that names no node by then is refused at commit.
BEGIN;
SET CONSTRAINTS plexaridb.pdb_edges_endpoints DEFERRED;
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
VALUES (977356, 977301, 977397, pdb_edge_type_id('V94K'));
COMMIT;
-- A version the transaction replaced or deleted before commit is not
-- checked, as a foreign key skips a row that is gone; the version that
-- replaced it is.
BEGIN;
SET CONSTRAINTS plexaridb.pdb_edges_endpoints DEFERRED;
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
VALUES (977357, 977301, 977396, pdb_edge_type_id('V94K'));
UPDATE pdb_edges_topology SET to_node = 977303 WHERE edge_id = 977357;
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
VALUES (977358, 977301, 977395, pdb_edge_type_id('V94K'));
DELETE FROM pdb_edges_topology WHERE edge_id = 977358;
COMMIT;
-- An update of a version the transaction wrote checks every endpoint, kept
-- or changed, since the check of the version it replaced is skipped.
BEGIN;
SET CONSTRAINTS plexaridb.pdb_edges_endpoints DEFERRED;
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
VALUES (977359, 977301, 977394, pdb_edge_type_id('V94K'));
UPDATE pdb_edges_topology SET to_node = to_node WHERE edge_id = 977359;
COMMIT;
-- DISABLE TRIGGER ALL turns the check off, as it turns foreign keys off: a
-- bulk loader's edges go in while their nodes wait in the staging table.
ALTER TABLE pdb_edges_topology DISABLE TRIGGER ALL;
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
VALUES (977360, 977393, 977301, pdb_edge_type_id('V94K'));
ALTER TABLE pdb_edges_topology ENABLE TRIGGER ALL;
SELECT edge_id, from_node, to_node FROM pdb_edges_topology
 WHERE edge_id BETWEEN 977350 AND 977369 ORDER BY 1;
-- The check holds each endpoint's lock at KEY SHARE until commit, so a
-- delete of either node waits (the isolation spec tam_node_locking tests
-- it).
BEGIN;
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
VALUES (977353, 977301, 977302, pdb_edge_type_id('V94K'));
SELECT mode, count(*) FROM pg_locks
 WHERE locktype = 'advisory' AND objsubid = 4 AND pid = pg_backend_pid()
 GROUP BY 1 ORDER BY 1;
COMMIT;
-- A node an edge names cannot be deleted (the access method's refusal: the
-- node table's delete guard, which would refuse first, is off for the
-- statement); without its edges it can.
ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_nodes_delete_guard;
DELETE FROM pdb_nodes WHERE node_id = 977302;
ALTER TABLE pdb_nodes ENABLE TRIGGER pdb_nodes_delete_guard;
DELETE FROM pdb_edges_topology WHERE edge_id = 977353;
DELETE FROM pdb_nodes WHERE node_id = 977302;
SELECT node_id FROM pdb_nodes WHERE node_id BETWEEN 977301 AND 977302;

-- Through the pdb_edges view, an edge between two nodes inserted since the
-- store's build goes in.
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES
  (977370, 'V94Heap', ARRAY['V94Heap']), (977371, 'V94Heap', ARRAY['V94Heap']);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (977375, 977370, 977371, 'V94H');
SELECT count(*) AS heap_side_edge FROM pdb_edges WHERE edge_id = 977375;

-- The V94 objects are deleted.
DELETE FROM pdb_edges WHERE edge_id = 977375;
DELETE FROM pdb_nodes WHERE node_type = 'V94Heap';
DELETE FROM pdb_edges_topology WHERE edge_id BETWEEN 977350 AND 977369;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 977301 AND 977309;
DELETE FROM pdb_edge_type_counts WHERE edge_type IN ('V94K', 'V94H');

-- ============================================================================
-- The bulk loader's staging path.  A bulk load writes its
-- nodes to pdb_nodes_staging, a heap, and builds: the build takes the staged
-- rows in as a second node source, a staged row replacing the node the store
-- holds for its id, and empties the staging.  Read here through pdb_nodes,
-- the store's one node set.
-- ============================================================================
-- A node the store holds, written through the access method.
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
VALUES (977501, 'V95Node', '{"v": "am"}', ARRAY['V95Node']);
-- Two new nodes, and a row for the node the store holds, are staged.
INSERT INTO pdb_nodes_staging (node_id, node_type, properties, node_labels) VALUES
  (977502, 'V95Node', '{"v": "staged"}', ARRAY['V95Node']),
  (977503, 'V95Node', '{"v": "staged"}', ARRAY['V95Node', 'V95Extra']),
  (977501, 'V95Node', '{"v": "restaged"}', ARRAY['V95Node']);
-- A staged node reaches queries only through the build that takes it in.
SELECT count(*) AS visible_before_build FROM pdb_nodes WHERE node_id IN (977502, 977503);
-- A relationship loaded with them, past the foreign keys as the loader does.
SET session_replication_role = replica;
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
VALUES (977590, 977502, 977503, pdb_edge_type_id('V95STAGED'));
RESET session_replication_role;
-- A build in a transaction block is refused while they wait: a rollback
-- could not take them out of the base again.  Nothing changes, and the
-- build below, on its own, takes in the nodes and the relationship.
BEGIN;
SELECT public.test_store_build();
ROLLBACK;
SELECT node_id, properties ->> 'v' AS v FROM pdb_nodes WHERE node_id BETWEEN 977501 AND 977503 ORDER BY 1;
SELECT count(*) AS staged_after_refusal FROM pdb_nodes_staging;
SET client_min_messages = warning;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
-- The build took in the new nodes with their labels, and the staged row in
-- place of the node the store held; the staging table is empty.
SELECT node_id, node_type, properties ->> 'v' AS v, node_labels
FROM pdb_nodes WHERE node_id BETWEEN 977501 AND 977503 ORDER BY 1;
SELECT count(*) AS still_staged FROM pdb_nodes_staging;
SELECT id_from, id_to FROM (
  SELECT r->>'a' AS id_from, r->>'b' AS id_to
  FROM pdb_cypher('MATCH (a)-[:V95STAGED]->(b) RETURN id(a) AS a, id(b) AS b') r) e;
-- The staged rows passed no trigger of the node table, so the build
-- rebuilt what those triggers keep: a label MATCH finds them, and the label
-- counts hold them.
SELECT count(*) AS staged_by_label FROM pdb_cypher('MATCH (n:V95Node) RETURN id(n) AS id') r
WHERE (r->>'id')::bigint BETWEEN 977501 AND 977503;
SELECT count(*) AS staged_extra_label FROM pdb_cypher('MATCH (n:V95Extra) RETURN id(n) AS id') r;
SELECT label, count FROM pdb_label_counts WHERE label IN ('V95Node', 'V95Extra') ORDER BY label;
-- An id staged twice makes the build refuse, and the staging table keeps
-- its rows.
INSERT INTO pdb_nodes_staging (node_id, node_type, node_labels) VALUES
  (977504, 'V95Node', ARRAY['V95Node']), (977504, 'V95Other', ARRAY['V95Other']);
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SELECT count(*) AS kept_after_refusal FROM pdb_nodes_staging WHERE node_id = 977504;
DELETE FROM pdb_nodes_staging WHERE node_id = 977504;

-- A staged row older than one of the staging's columns: a column added by
-- ALTER TABLE after the row was written is not in the row's tuple, and the
-- column's value for it is the missing value the catalog records.  The build
-- reads such a row's membership as that value, never as the bytes that
-- follow the tuple on its page (which is what an unchecked attribute read
-- returns, and which could put nodes outside the default graph).
INSERT INTO pdb_nodes_staging (node_id, node_type, node_labels) VALUES
  (977505, 'V95Node', ARRAY['V95Node']),
  (977506, 'V95Node', ARRAY['V95Node']);
ALTER TABLE pdb_nodes_staging DROP COLUMN graph_id, DROP COLUMN in_default;
ALTER TABLE pdb_nodes_staging
    ADD COLUMN graph_id INTEGER NOT NULL DEFAULT 3,
    ADD COLUMN in_default BOOLEAN NOT NULL DEFAULT false;
ALTER TABLE pdb_nodes_staging
    ALTER COLUMN graph_id SET DEFAULT 1,
    ALTER COLUMN in_default SET DEFAULT true;
-- The two rows carry the columns' missing values, the defaults at the ADD.
SELECT node_id, graph_id, in_default FROM pdb_nodes_staging
WHERE node_id IN (977505, 977506) ORDER BY 1;
SET client_min_messages = warning;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
-- The store holds them with exactly those values.
SELECT node_id, graph_id, in_default FROM pdb_nodes
WHERE node_id IN (977505, 977506) ORDER BY 1;

-- The V95 objects.  pdb_nodes is on the access method, so the staged nodes the
-- build took in are the store's own, and a later build keeps them: they go by
-- DELETE, as any node does.
DELETE FROM pdb_edges WHERE edge_id = 977590;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 977501 AND 977506;
SET client_min_messages = warning;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT count(*) AS gone_after_rebuild FROM pdb_nodes WHERE node_id BETWEEN 977501 AND 977506;

-- ============================================================================
-- A table on the access method has a fixed set of columns.
-- The store holds exactly each table's columns, and a node table with a
-- tenth column would no longer read as the node table, so ALTER TABLE ...
-- ADD COLUMN is refused on every such table.  A heap still takes a new
-- column.
-- ============================================================================
ALTER TABLE pdb_nodes ADD COLUMN geom text;
ALTER TABLE pdb_edges_topology ADD COLUMN weight double precision;
-- IF NOT EXISTS over a column the table has adds nothing, and passes.
ALTER TABLE pdb_nodes ADD COLUMN IF NOT EXISTS in_default boolean;
SELECT attrelid::regclass::text AS kind, count(*) AS columns
FROM pg_attribute
WHERE attrelid IN ('plexaridb.pdb_nodes'::regclass, 'plexaridb.pdb_edges_topology'::regclass)
  AND attnum > 0 AND NOT attisdropped
GROUP BY 1 ORDER BY 1;
CREATE TABLE v97_heap (id integer);
ALTER TABLE v97_heap ADD COLUMN extra integer;
SELECT count(*) AS heap_columns FROM pg_attribute
WHERE attrelid = 'v97_heap'::regclass AND attnum > 0 AND NOT attisdropped;

-- The V97 objects are dropped.
DROP TABLE v97_heap;

-- ============================================================================
-- The reference rule on the real tables.  No key can
-- reference pdb_nodes on the access method, so the five tables that name a
-- node through one carry the rule's check under the key's name, and
-- pdb_nodes carries its action: a row naming no node is refused with the
-- key's message, and a node's delete takes its rows from all five.  The real
-- topology's endpoint check waits for commit when deferred, never skipped.
-- The truncate half empties the whole store, so TAP 004 holds it.
-- ============================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES
  (978001, 'V98Node', ARRAY['V98Node']), (978002, 'V98Node', ARRAY['V98Node']);
INSERT INTO pdb_node_fulltext_indexes (index_name, config, property_names)
VALUES ('v98_ft', 'english', ARRAY['v98prop']);
-- pdb_node_graphs holds named-graph memberships only (membership in the
-- default graph is the node's in_default column).
INSERT INTO pdb_graphs (graph_name) VALUES ('v98_graph');
-- A row naming no node is refused, in each table, with its key's message.
INSERT INTO pdb_node_graphs (node_id, graph_id)
SELECT 978999, graph_id FROM pdb_graphs WHERE graph_name = 'v98_graph';
INSERT INTO pdb_node_embeddings (nid, embedding) VALUES (978999, ARRAY[1, 0, 0]::real[]);
INSERT INTO pdb_node_fulltext (nid, index_name, document)
VALUES (978999, 'v98_ft', to_tsvector('english', 'v98'));
INSERT INTO pdb_mapped_node_map (graph_id, source_table, source_pk, node_id)
VALUES (1, 'v98_source', ARRAY['1'], 978999);
INSERT INTO pdb_external_ids (external_id, node_id, namespace) VALUES ('v98-ext', 978999, 'v98');
-- Naming the node, each goes in.
INSERT INTO pdb_node_graphs (node_id, graph_id)
SELECT 978001, graph_id FROM pdb_graphs WHERE graph_name = 'v98_graph';
INSERT INTO pdb_node_embeddings (nid, embedding) VALUES (978001, ARRAY[1, 0, 0]::real[]);
INSERT INTO pdb_node_fulltext (nid, index_name, document)
VALUES (978001, 'v98_ft', to_tsvector('english', 'v98'));
INSERT INTO pdb_mapped_node_map (graph_id, source_table, source_pk, node_id)
VALUES (1, 'v98_source', ARRAY['1'], 978001);
INSERT INTO pdb_external_ids (external_id, node_id, namespace) VALUES ('v98-ext', 978001, 'v98');
CREATE TEMP VIEW v98_refs AS
          SELECT 'pdb_node_graphs' AS tbl, count(*) AS n FROM pdb_node_graphs WHERE node_id = 978001
UNION ALL SELECT 'pdb_node_embeddings', count(*) FROM pdb_node_embeddings WHERE nid = 978001
UNION ALL SELECT 'pdb_node_fulltext', count(*) FROM pdb_node_fulltext WHERE nid = 978001
UNION ALL SELECT 'pdb_mapped_node_map', count(*) FROM pdb_mapped_node_map WHERE node_id = 978001
UNION ALL SELECT 'pdb_external_ids', count(*) FROM pdb_external_ids WHERE node_id = 978001;
SELECT * FROM v98_refs;
-- The node's delete deletes its rows in all five tables.
DELETE FROM pdb_nodes WHERE node_id = 978001;
SELECT * FROM v98_refs;
-- Deferred, an edge may name a node the transaction writes before
-- commit ...
BEGIN;
SET CONSTRAINTS ALL DEFERRED;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (978101, 978002, 978003, 'V98K');
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (978003, 'V98Node', ARRAY['V98Node']);
COMMIT;
-- ... and one that names no node by then is refused at commit, leaving
-- nothing.
BEGIN;
SET CONSTRAINTS ALL DEFERRED;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (978102, 978002, 978998, 'V98K');
COMMIT;
SELECT edge_id, from_node, to_node FROM pdb_edges
 WHERE edge_id BETWEEN 978101 AND 978102 ORDER BY 1;

-- The V98 objects are deleted.
DROP VIEW v98_refs;
DELETE FROM pdb_edges WHERE edge_id BETWEEN 978101 AND 978102;
DELETE FROM pdb_nodes WHERE node_type = 'V98Node';
DELETE FROM pdb_node_fulltext_indexes WHERE index_name = 'v98_ft';
DELETE FROM pdb_graphs WHERE graph_name = 'v98_graph';
DELETE FROM pdb_edge_type_counts WHERE edge_type = 'V98K';

-- ============================================================================
-- pdb_graph_idx resolves a row, or a node's run of neighbors, by one of
-- the table's keys, which it finds by the key column's name.  An index on
-- an expression, a partial index, or an index on a column the table cannot
-- resolve would make a scan read the indexed value as a key (an index on a
-- node property would return no row where one matched), so each is refused
-- when the index is built; indexes on the keys still build.
-- ============================================================================
CREATE INDEX v99_expr ON pdb_nodes USING pdb_graph_idx (((properties->>'x')::bigint));
CREATE INDEX v99_partial ON pdb_nodes USING pdb_graph_idx (node_id)
    WHERE node_type = 'V99Node';
-- On a heap the index works in heap-TID mode, whose scan refuses a key it
-- cannot serve, so a LIKE ... INCLUDING ALL copy of pdb_nodes, which
-- carries the node key's index, still builds.
CREATE TABLE v99_copy (LIKE pdb_nodes INCLUDING ALL);
-- The key is found by its name: a key column of another name (the
-- topology's from_node renamed, in a transaction that rolls back) is not
-- one the index can resolve.
BEGIN;
ALTER TABLE pdb_edges_topology RENAME COLUMN from_node TO src;
CREATE INDEX v99_topology_src ON pdb_edges_topology USING pdb_graph_idx (src);
ROLLBACK;
-- An index on the node table's key builds.
CREATE INDEX v99_node_key ON pdb_nodes USING pdb_graph_idx (node_id);
SELECT indexname FROM pg_indexes WHERE indexname LIKE 'v99%' ORDER BY 1;

-- The V99 objects are dropped.
DROP INDEX v99_node_key;
DROP TABLE v99_copy;

-- ============================================================================
-- The reference rule's action serves the node table alone.  It runs
-- TRUNCATE or DELETE on the tables its arguments name, as those tables'
-- owner, so it must not be attachable to a table of one's own with another
-- table named: a role cannot execute it, and fired anywhere but the
-- extension's node table it refuses before it opens anything.
-- ============================================================================
CREATE TABLE public.v100_secret (id bigint);
INSERT INTO public.v100_secret VALUES (1), (2), (3);
SET client_min_messages = warning;
DROP ROLE IF EXISTS v100_user;
RESET client_min_messages;
CREATE ROLE v100_user;
GRANT USAGE ON SCHEMA plexaridb TO v100_user;
CREATE SCHEMA v100 AUTHORIZATION v100_user;
SET ROLE v100_user;
CREATE TABLE v100.evil (node_id bigint);
CREATE TRIGGER v100_z AFTER TRUNCATE ON v100.evil FOR EACH STATEMENT
    EXECUTE FUNCTION plexaridb.pdb_node_ref_action('public.v100_secret', 'id');
RESET ROLE;
-- Attached by a superuser to a table that is not a node table, the action
-- refuses.
CREATE TRIGGER v100_z AFTER TRUNCATE ON v100.evil FOR EACH STATEMENT
    EXECUTE FUNCTION plexaridb.pdb_node_ref_action('public.v100_secret', 'id');
TRUNCATE v100.evil;
SELECT count(*) AS v100_secret_rows FROM public.v100_secret;
DROP SCHEMA v100 CASCADE;
REVOKE USAGE ON SCHEMA plexaridb FROM v100_user;
DROP ROLE v100_user;
DROP TABLE public.v100_secret;

-- ============================================================================
-- What the store cannot hold whole is refused, not cut.  The store keeps a
-- node_type of at most 63 bytes and at most 16 labels a node: the access
-- method refuses a longer type at insert, and the build refuses either
-- from the staging table, rather than truncate them.  A node_id that is not
-- positive is refused (0 is the access method's own "no node").  A key
-- column renamed since the index was built makes the scan refuse rather
-- than read the wrong column as the key.
-- ============================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (979001, repeat('T', 64), ARRAY['V101']);
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (979001, repeat('T', 63), ARRAY['V101']);
SELECT length(node_type) AS v101_type_len FROM pdb_nodes WHERE node_id = 979001;
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (0, 'V101', ARRAY['V101']);
INSERT INTO pdb_nodes_staging (node_id, node_type, node_labels) VALUES (979002, repeat('S', 64), ARRAY['V101S']);
SELECT public.test_store_build();
DELETE FROM pdb_nodes_staging WHERE node_id = 979002;
INSERT INTO pdb_nodes_staging (node_id, node_type, node_labels)
VALUES (979003, 'V101S', (SELECT array_agg('L' || g) FROM generate_series(1, 17) g));
SELECT public.test_store_build();
DELETE FROM pdb_nodes_staging WHERE node_id = 979003;
SELECT count(*) AS v101_staging_left FROM pdb_nodes_staging;
-- The node table's key renamed, in a transaction that rolls back: its
-- index (pdb_nodes_pkey) refuses the scan.
BEGIN;
ALTER TABLE pdb_nodes RENAME COLUMN node_id TO nid;
SET LOCAL enable_seqscan = off;
SELECT nid FROM pdb_nodes WHERE nid = 979001;
ROLLBACK;
DELETE FROM pdb_nodes WHERE node_id = 979001;

-- ============================================================================
-- The store holds at most 4,095 distinct node types.  The build refuses the
-- 4,096th rather than file it under the unknown type, where it would read
-- back as no type at all, and the store it leaves is the one before it.
-- ============================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT 979100 + g, 'V102T' || g, ARRAY['V102T' || g] FROM generate_series(1, 4100) g;
-- (the type the detail names depends on how many types the database
-- already holds, so the detail is not shown)
\set VERBOSITY terse
SELECT public.test_store_build();
\set VERBOSITY default
SELECT count(*) AS v102_still_typed FROM pdb_nodes WHERE node_id BETWEEN 979101 AND 983200 AND node_type = '';
DELETE FROM pdb_nodes WHERE node_id BETWEEN 979101 AND 983200;
-- (the build's notice counts nodes the sections above leave behind, which
-- is not what this section asserts)
SET client_min_messages = warning;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;

-- ============================================================================
-- A statement does not see its own writes.  A staged entry carries the
-- command that appended it, and a view on an MVCC snapshot skips the
-- transaction's entries at or past the snapshot's command: a row the
-- statement inserted is not yet visible to it, and a row it deleted stays
-- visible to it, as on a heap.  A statement that read its own changes as
-- it went would delete one row of two in the DELETEs below.
-- ============================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (979301, 'V103', ARRAY['V103'], '{"v": 1}'), (979302, 'V103', ARRAY['V103'], '{"v": 2}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (979301, 979301, 979302, 'V103K'), (979302, 979302, 979301, 'V103K');
-- An UPDATE ... FROM self-join reads the values from before the statement.
UPDATE pdb_nodes n SET properties = jsonb_set(n.properties, '{v}', to_jsonb((o.properties->>'v')::int + 10))
  FROM pdb_nodes o
 WHERE n.node_type = 'V103' AND o.node_type = 'V103' AND o.node_id <> n.node_id;
SELECT node_id, properties->>'v' AS v FROM pdb_nodes WHERE node_type = 'V103' ORDER BY node_id;
-- INSERT ... SELECT over the same table copies each row once.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT node_id + 10, 'V103', ARRAY['V103'], properties FROM pdb_nodes WHERE node_type = 'V103';
SELECT count(*) AS v103_after_copy FROM pdb_nodes WHERE node_type = 'V103';
-- A DELETE with a correlated count over the same table: both edges go, then
-- both nodes that carried them.
DELETE FROM pdb_edges e WHERE e.edge_type = 'V103K'
   AND (SELECT count(*) FROM pdb_edges f WHERE f.edge_type = e.edge_type) = 2;
SELECT count(*) AS v103_edges_after_delete FROM pdb_edges WHERE edge_type = 'V103K';
DELETE FROM pdb_nodes n WHERE n.node_id IN (979301, 979302)
   AND (SELECT count(*) FROM pdb_nodes m WHERE m.node_id IN (979301, 979302)) = 2;
SELECT count(*) AS v103_nodes_after_delete FROM pdb_nodes WHERE node_id IN (979301, 979302);
-- The writer's later statements see everything it wrote.
BEGIN;
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (979321, 'V103', ARRAY['V103']);
SELECT count(*) AS v103_seen_next_statement FROM pdb_nodes WHERE node_id = 979321;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (979321, 979321, 979311, 'V103K');
SELECT count(*) AS v103_edge_seen_next_statement FROM pdb_edges WHERE edge_id = 979321;
ROLLBACK;
DELETE FROM pdb_nodes WHERE node_type = 'V103';

-- A scan's rows leave nothing behind in the executor's per-query memory.
-- Building a row allocates text datums, the labels array, the properties
-- the decoder assembles and the parser's and decoder's scratch; kept in
-- per-query memory, that would grow with every row until the query ended,
-- and a full scan of a large node table would exhaust memory.  A cursor
-- holds its executor open between fetches, so the per-query memory can be
-- read after the rows went by; a correlated subquery scans the same
-- thousand rows forty times, which builds forty thousand rows from data
-- that is cheap to remove.  Delta rows, base rows after a build, and
-- payload rows each leave the executor under the threshold.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 7104000 + i, 'V104', ARRAY['V104', 'V104b'],
       jsonb_build_object('v', i, 's', 'x' || i)
  FROM generate_series(1, 1000) i;
CREATE FUNCTION v104_executor_kb() RETURNS bigint LANGUAGE sql AS
$$ SELECT max(total_bytes) / 1024 FROM pg_backend_memory_contexts
    WHERE name = 'ExecutorState' $$;
-- The per-row memory context itself stays bounded (it is reset every
-- batch of rows).
CREATE FUNCTION v104_row_context_kb() RETURNS bigint LANGUAGE sql AS
$$ SELECT COALESCE(max(total_bytes), 0) / 1024 FROM pg_backend_memory_contexts
    WHERE name = 'pdb_tam row' $$;
BEGIN;
DECLARE v104c CURSOR FOR
  SELECT (SELECT max(length(n.properties::text)) FROM pdb_nodes n
           WHERE n.node_type = 'V104' AND n.node_id > 7104000 + g)
    FROM generate_series(0, 39) g;
MOVE FORWARD 40 v104c;
SELECT v104_executor_kb() < 4096 AS delta_rows_leave_nothing;
CLOSE v104c;
COMMIT;
SET client_min_messages = warning;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
RESET client_min_messages;
BEGIN;
DECLARE v104c CURSOR FOR
  SELECT (SELECT max(length(n.properties::text)) FROM pdb_nodes n
           WHERE n.node_type = 'V104' AND n.node_id > 7104000 + g)
    FROM generate_series(0, 39) g;
MOVE FORWARD 40 v104c;
SELECT v104_executor_kb() < 4096 AS base_rows_leave_nothing,
       v104_row_context_kb() < 16384 AS row_context_bounded;
CLOSE v104c;
COMMIT;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 7104000 + i, 7104000 + i, 7104001 + (i % 999), 'V104K',
       jsonb_build_object('w', i, 't', 'y' || i)
  FROM generate_series(1, 1000) i;
BEGIN;
DECLARE v104p CURSOR FOR
  SELECT (SELECT max(length(p.properties::text)) FROM pdb_edge_payload p
           WHERE p.edge_id BETWEEN 7104001 AND 7105000 AND p.edge_id > 7104000 + g)
    FROM generate_series(0, 19) g;
MOVE FORWARD 20 v104p;
SELECT v104_executor_kb() < 2048 AS payload_rows_leave_nothing;
CLOSE v104p;
COMMIT;
DELETE FROM pdb_edges WHERE edge_type = 'V104K';
DELETE FROM pdb_nodes WHERE node_type = 'V104';
DROP FUNCTION v104_executor_kb();
DROP FUNCTION v104_row_context_kb();

-- Cleanup (scoped)
DELETE FROM pdb_nodes WHERE node_type IN ('V79Lab', 'V79Bare', 'V80Heap', 'V81Node', 'V82Node');
DELETE FROM pdb_store_node_columns WHERE node_type LIKE 'V78%';
DELETE FROM pdb_nodes WHERE node_type IN ('V78Node', 'V78Other');
DELETE FROM pdb_edges WHERE edge_type = 'V77K';
DELETE FROM pdb_nodes WHERE node_type IN ('V76Node', 'V76Other', 'V77Node');
DELETE FROM pdb_edge_type_counts WHERE edge_type = 'V77K';
DO $$ BEGIN PERFORM public.test_store_build(); END $$;

-- ============================================================================
-- The edge scope trigger probes each endpoint by key.  On a large node
-- table, _pdb_edge_scope_maintain's join of the transition table (which
-- has no statistics) to pdb_nodes can plan as a materialized scan of the
-- whole node table, once per statement, filtered per row: a per-row cost
-- that grows with the node table.  The function is set to avoid sequential
-- scans.  The measure is pdb_tam_node_scans(), the count of table scans
-- this backend opens on the node table; the trigger runs alone over the
-- node table here (the triple-count trigger, which reads it too, is off
-- for the one statement) with the planner pushed toward a scan as a large
-- table would push it, and must open none.  V97N and the 9797xx-9799xx ids
-- are this section's own.
-- ============================================================================
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 979700 + g, 'V97N', ARRAY['V97N'], '{}'::jsonb FROM generate_series(1, 60) g;
-- One node outside the default graph: an INSERT sets in_default itself, so
-- an UPDATE clears it.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (979799, 'V97N', ARRAY['V97N'], '{}'::jsonb);
UPDATE pdb_nodes SET in_default = false WHERE node_id = 979799;
-- One edge through the view registers the relationship type.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (979800, 979701, 979702, 'V97K');
ALTER TABLE pdb_edges_topology DISABLE TRIGGER pdb_triple_counts_ins;
SET random_page_cost = 1000000;
SET client_min_messages = notice;
-- The measure counts: a scan of the node table counts one.
SELECT pdb_tam_node_scans() AS scans_0 \gset
SELECT count(*) AS v97_nodes FROM pdb_nodes WHERE node_type = 'V97N';
SELECT pdb_tam_node_scans() - :scans_0 AS one_scan_for_the_count;
-- Ten edges in one statement, one of them into the outside node: the
-- trigger's endpoint probes open no scan of the node table (with sequential
-- scans allowed, the same statement under this cost opens two).
SELECT pdb_tam_node_scans() AS scans_1 \gset
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id, graph_id, in_default)
SELECT 979900 + g, 979700 + g, CASE WHEN g = 5 THEN 979799 ELSE 979700 + g + 1 END,
       (SELECT type_id FROM pdb_edge_type_counts WHERE edge_type = 'V97K'), 1, true
FROM generate_series(1, 10) g;
SELECT pdb_tam_node_scans() - :scans_1 AS node_scans_during_insert;
RESET random_page_cost;
ALTER TABLE pdb_edges_topology ENABLE TRIGGER pdb_triple_counts_ins;
-- The answers are unchanged: the edge into the outside node loses
-- in_default, the rest keep it, and no scope row is written for the
-- default graph.
SELECT edge_id, in_default FROM pdb_edges_topology
 WHERE edge_id BETWEEN 979901 AND 979910 ORDER BY edge_id;
SELECT count(*) AS scope_rows FROM pdb_edge_scope WHERE edge_id BETWEEN 979901 AND 979910;
-- Cleanup (scoped; no triple-count trigger counted the ten rows, so that
-- trigger is off for their delete too)
SET client_min_messages = warning;
ALTER TABLE pdb_edges_topology DISABLE TRIGGER pdb_triple_counts_del;
DELETE FROM pdb_edges WHERE edge_id BETWEEN 979901 AND 979910;
ALTER TABLE pdb_edges_topology ENABLE TRIGGER pdb_triple_counts_del;
-- The triple-count triggers: each joins both endpoints of the transition
-- table to the node table and probes them by key; pushed the same way, an
-- insert or delete function that allowed sequential scans would open two
-- scans of the node table.  Each runs alone over the node table here (the
-- scope trigger is off) and must open none, and the counts it keeps equal
-- what the edges say.
ALTER TABLE pdb_edges_topology DISABLE TRIGGER pdb_edge_scope_maintain;
SET random_page_cost = 1000000;
SET client_min_messages = notice;
SELECT pdb_tam_node_scans() AS scans_2 \gset
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id, graph_id, in_default)
SELECT 979910 + g, 979710 + g, 979711 + g,
       (SELECT type_id FROM pdb_edge_type_counts WHERE edge_type = 'V97K'), 1, true
FROM generate_series(1, 10) g;
SELECT pdb_tam_node_scans() - :scans_2 AS node_scans_during_triple_insert;
SELECT count AS v97_triples_after_insert FROM pdb_triple_counts
 WHERE src_label = 'V97N' AND rel_type = 'V97K' AND dst_label = 'V97N';
SELECT pdb_tam_node_scans() AS scans_3 \gset
UPDATE pdb_edges_topology SET edge_type_id = edge_type_id WHERE edge_id BETWEEN 979911 AND 979920;
SELECT pdb_tam_node_scans() - :scans_3 AS node_scans_during_triple_update;
SELECT count AS v97_triples_after_update FROM pdb_triple_counts
 WHERE src_label = 'V97N' AND rel_type = 'V97K' AND dst_label = 'V97N';
SELECT pdb_tam_node_scans() AS scans_4 \gset
DELETE FROM pdb_edges_topology WHERE edge_id BETWEEN 979911 AND 979920;
SELECT pdb_tam_node_scans() - :scans_4 AS node_scans_during_triple_delete;
SELECT count AS v97_triples_after_delete FROM pdb_triple_counts
 WHERE src_label = 'V97N' AND rel_type = 'V97K' AND dst_label = 'V97N';
-- What the edges say, read back from the view.
SELECT count(*) AS v97_edges_now FROM pdb_edges e
  JOIN pdb_nodes a ON a.node_id = e.from_node
  JOIN pdb_nodes b ON b.node_id = e.to_node
 WHERE e.edge_type = 'V97K' AND 'V97N' = ANY(a.node_labels) AND 'V97N' = ANY(b.node_labels);
RESET random_page_cost;
SET client_min_messages = warning;
ALTER TABLE pdb_edges_topology ENABLE TRIGGER pdb_edge_scope_maintain;
DELETE FROM pdb_edges WHERE edge_type = 'V97K';
DELETE FROM pdb_nodes WHERE node_type = 'V97N';
DELETE FROM pdb_edge_type_counts WHERE edge_type = 'V97K';
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;

-- ============================================================================
-- A node delete probes the topology by each end; it does not scan it.
-- The delete guard is a BEFORE DELETE row trigger, and a query over both
-- endpoints at once (an OR across from_node and to_node) plans as a scan of
-- every edge, once per deleted node, with every pending delta entry
-- applied.  The measure is pdb_tam_topology_scans(), the count of table
-- scans this backend opens on the topology.  With the planner pushed toward
-- a scan (random_page_cost), deleting nodes whose edges were just deleted
-- opens none, whether the edges' deletes are still in the delta or a build
-- has moved them into the base.  The guard still refuses a node an edge
-- names, by either end.  V241N/V241K and the 9241xxx-9242xxx ids are this
-- section's own.
-- ============================================================================
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9241000 + g, 'V241N', ARRAY['V241N'], '{}'::jsonb FROM generate_series(0, 52) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 9242000 + g, 9241000 + g, 9241000, 'V241K' FROM generate_series(1, 50) g;
-- One more edge, kept, between the last two nodes.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9242100, 9241051, 9241052, 'V241K');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
-- The measure counts: a scan of the topology counts one.
SELECT pdb_tam_topology_scans() AS v241_t0 \gset
SELECT count(*) AS v241_edges FROM pdb_edges_topology WHERE edge_id BETWEEN 9242001 AND 9242100;
SELECT pdb_tam_topology_scans() - :v241_t0 AS v241_one_scan_for_the_count;
SET random_page_cost = 1000000;
-- Forty edges are deleted (pending in the delta), then their 40 nodes.
DELETE FROM pdb_edges WHERE edge_id BETWEEN 9242001 AND 9242040;
SELECT pdb_tam_topology_scans() AS v241_t1 \gset
DELETE FROM pdb_nodes WHERE node_id BETWEEN 9241001 AND 9241040;
SELECT pdb_tam_topology_scans() - :v241_t1 AS v241_scans_deletes_pending;
-- Ten more edges are deleted and a build moves the deletes into the base,
-- then their 10 nodes and the hub are deleted.
DELETE FROM pdb_edges WHERE edge_id BETWEEN 9242041 AND 9242050;
SET client_min_messages = warning;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT pdb_tam_topology_scans() AS v241_t2 \gset
DELETE FROM pdb_nodes WHERE node_id = 9241000 OR node_id BETWEEN 9241041 AND 9241050;
SELECT pdb_tam_topology_scans() - :v241_t2 AS v241_scans_deletes_folded;
RESET random_page_cost;
SELECT count(*) AS v241_nodes_left FROM pdb_nodes WHERE node_type = 'V241N';
-- The guard still refuses a node an edge names, by either end.
\set VERBOSITY terse
DELETE FROM pdb_nodes WHERE node_id = 9241051;
DELETE FROM pdb_nodes WHERE node_id = 9241052;
\set VERBOSITY default
-- Cleanup (scoped)
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'V241K';
DELETE FROM pdb_nodes WHERE node_type = 'V241N';
DELETE FROM pdb_edge_type_counts WHERE edge_type = 'V241K';
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;

-- ============================================================================
-- A Cypher DELETE probes the topology by each end; it does not scan it.
-- The delete path locks a node's incident edges, removes them or their
-- membership, and checks a plain DELETE's node for edges: each is a query
-- over both endpoints, which as one OR plans as a scan of every edge.  With
-- the planner pushed toward a scan, no form of the delete opens one: DETACH
-- and plain, in the default graph and in a named graph.  A self-loop is
-- removed and counted once, and a plain DELETE of a node with an edge still
-- refuses.  V249N/V249K, the graph v249g and the 9249xxx ids are this
-- section's own.
-- ============================================================================
SET client_min_messages = warning;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pdb_graphs WHERE graph_name = 'v249g') THEN
        PERFORM pdb_drop_graph('v249g'::text, true);
    END IF;
END $$;
DELETE FROM pdb_edges WHERE edge_type = 'V249K';
DELETE FROM pdb_nodes WHERE node_type = 'V249N';
-- a and b with edges both ways and a self-loop on a; c -> d; g -> h
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9249000, 'V249N', ARRAY['V249N'], '{"k": "a"}'),
    (9249001, 'V249N', ARRAY['V249N'], '{"k": "b"}'),
    (9249002, 'V249N', ARRAY['V249N'], '{"k": "c"}'),
    (9249003, 'V249N', ARRAY['V249N'], '{"k": "d"}'),
    (9249004, 'V249N', ARRAY['V249N'], '{"k": "g"}'),
    (9249005, 'V249N', ARRAY['V249N'], '{"k": "h"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (9249100, 9249000, 9249001, 'V249K'),
    (9249101, 9249001, 9249000, 'V249K'),
    (9249102, 9249000, 9249000, 'V249K'),
    (9249103, 9249002, 9249003, 'V249K'),
    (9249104, 9249004, 9249005, 'V249K');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SET random_page_cost = 1000000;
-- The default graph: DETACH removes a's three edges, counting the
-- self-loop once.
SELECT pdb_tam_topology_scans() AS v249_t0 \gset
SELECT r->>'nodes_deleted' AS nodes, r->>'relationships_deleted' AS rels
  FROM pdb_cypher($Q$MATCH (n:V249N {k: 'a'}) DETACH DELETE n$Q$) r;
-- A plain DELETE of b, whose edges went with a, succeeds; one of c, which
-- has an edge, is refused.
SELECT r->>'nodes_deleted' AS nodes
  FROM pdb_cypher($Q$MATCH (n:V249N {k: 'b'}) DELETE n$Q$) r;
\set VERBOSITY terse
SELECT * FROM pdb_cypher($Q$MATCH (n:V249N {k: 'c'}) DELETE n$Q$);
\set VERBOSITY default
SELECT pdb_tam_topology_scans() - :v249_t0 AS v249_default_scans;
SELECT count(*) AS v249_default_edges_left FROM pdb_edges_topology
 WHERE edge_id BETWEEN 9249100 AND 9249102;

-- A named graph beside the default one: e -> f and a self-loop on f there;
-- in the default graph, g -> h.
SET client_min_messages = warning;
SELECT pdb_create_graph('v249g') > 1 AS v249_graph_created;
RESET client_min_messages;
SELECT graph_id AS v249_gid FROM pdb_graphs WHERE graph_name = 'v249g' \gset
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id) VALUES
    (9249010, 'V249N', ARRAY['V249N'], '{"k": "e"}', :v249_gid),
    (9249011, 'V249N', ARRAY['V249N'], '{"k": "f"}', :v249_gid);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id) VALUES
    (9249110, 9249010, 9249011, 'V249K', :v249_gid),
    (9249111, 9249011, 9249011, 'V249K', :v249_gid);
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT pdb_tam_topology_scans() AS v249_t1 \gset
-- The default graph beside v249g: DETACH DELETE of g removes g -> h.
SELECT r->>'nodes_deleted' AS nodes, r->>'relationships_deleted' AS rels
  FROM pdb_cypher($Q$MATCH (n:V249N {k: 'g'}) DETACH DELETE n$Q$) r;
SET plexaridb.current_graph = 'v249g';
SELECT r->>'nodes_deleted' AS nodes, r->>'relationships_deleted' AS rels
  FROM pdb_cypher($Q$MATCH (n:V249N {k: 'f'}) DETACH DELETE n$Q$) r;
SELECT r->>'nodes_deleted' AS nodes
  FROM pdb_cypher($Q$MATCH (n:V249N {k: 'e'}) DELETE n$Q$) r;
RESET plexaridb.current_graph;
SELECT pdb_tam_topology_scans() - :v249_t1 AS v249_named_scans;
RESET random_page_cost;
SELECT properties->>'k' AS v249_nodes_left FROM pdb_nodes
 WHERE node_type = 'V249N' ORDER BY 1;
-- Cleanup (scoped)
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'V249K';
DELETE FROM pdb_nodes WHERE node_type = 'V249N';
SELECT pdb_drop_graph('v249g'::text, true) IS NOT NULL AS v249_graph_dropped;
DELETE FROM pdb_edge_type_counts WHERE edge_type = 'V249K';
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;

-- ============================================================================
-- A subtransaction's rollback takes back its writes when the backend's first
-- touch of the graph store comes inside it.  The store registers its
-- transaction callbacks on first use, and a subtransaction records how far
-- the staging reached when it started; a subtransaction opened before the
-- callbacks existed would have no such mark, its rollback would trim
-- nothing, and commit would publish the write.  Registration gives every
-- open subtransaction level its mark.  Each form below
-- runs in a fresh backend (\connect -) whose first touch of the store is
-- inside the savepoint or the exception block; the state is read once at
-- the end.  V346B/V346S/V346K and the 9346xxx ids are this section's own.
-- ============================================================================
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (9346100, 'V346B', ARRAY['V346B'], '{"k": 1}'),
  (9346101, 'V346B', ARRAY['V346B'], '{"k": 2}'),
  (9346102, 'V346B', ARRAY['V346B'], '{"k": 3}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
VALUES (9346900, 9346100, 9346101, 'V346K', '{"w": 1}');
SET client_min_messages = notice;

-- a node insert, ROLLBACK TO
\connect -
BEGIN;
SAVEPOINT s;
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (9346001, 'V346S', ARRAY['V346S']);
ROLLBACK TO s;
COMMIT;
-- a node insert in a PL/pgSQL exception block
\connect -
DO $$ BEGIN
    BEGIN
        INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (9346002, 'V346S', ARRAY['V346S']);
        RAISE EXCEPTION 'v346';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
END $$;
-- a Cypher CREATE in an exception block
\connect -
DO $$ BEGIN
    BEGIN
        PERFORM count(*) FROM pdb_cypher('CREATE (:V346S {i: 3})');
        RAISE EXCEPTION 'v346';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
END $$;
-- nested: the inner savepoint rolled back
\connect -
BEGIN;
SAVEPOINT a;
SAVEPOINT b;
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (9346004, 'V346S', ARRAY['V346S']);
ROLLBACK TO b;
COMMIT;
-- nested: the inner savepoint released, the outer rolled back
\connect -
BEGIN;
SAVEPOINT a;
SAVEPOINT b;
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (9346005, 'V346S', ARRAY['V346S']);
RELEASE b;
ROLLBACK TO a;
COMMIT;
-- nested: a write at the outer level, a deeper savepoint and a write in it,
-- then the outer rolled back (the deeper level's start must not leave the
-- outer level's mark unset)
\connect -
BEGIN;
SAVEPOINT a;
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (9346006, 'V346S', ARRAY['V346S']);
SAVEPOINT b;
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (9346007, 'V346S', ARRAY['V346S']);
ROLLBACK TO a;
COMMIT;
-- a node update and a node delete, ROLLBACK TO
\connect -
BEGIN;
SAVEPOINT s;
UPDATE pdb_nodes SET properties = '{"k": 99}' WHERE node_id = 9346101;
ROLLBACK TO s;
COMMIT;
\connect -
BEGIN;
SAVEPOINT s;
DELETE FROM pdb_nodes WHERE node_id = 9346102;
ROLLBACK TO s;
COMMIT;
-- an edge insert, ROLLBACK TO
\connect -
BEGIN;
SAVEPOINT s;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9346901, 9346101, 9346102, 'V346K');
ROLLBACK TO s;
COMMIT;
-- an edge property version and a node property version, ROLLBACK TO
\connect -
BEGIN;
SAVEPOINT s;
SELECT pdb_edge_props_write(9346900, '{"w": 99}') IS NOT NULL AS edge_props_written;
ROLLBACK TO s;
COMMIT;
\connect -
BEGIN;
SAVEPOINT s;
SELECT pdb_node_props_write(9346100, '{"k": 99}') IS NOT NULL AS node_props_written;
ROLLBACK TO s;
COMMIT;
-- a Cypher SET in an exception block
\connect -
DO $$ BEGIN
    BEGIN
        PERFORM count(*) FROM pdb_cypher('MATCH (n:V346B {k: 1}) SET n.z = 5');
        RAISE EXCEPTION 'v346';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
END $$;
-- A released savepoint keeps its write, and a write after a rollback stays.
\connect -
BEGIN;
SAVEPOINT s;
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (9346050, 'V346S', ARRAY['V346S']);
RELEASE s;
COMMIT;
\connect -
BEGIN;
SAVEPOINT s;
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (9346060, 'V346S', ARRAY['V346S']);
ROLLBACK TO s;
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (9346061, 'V346S', ARRAY['V346S']);
COMMIT;

-- What committed: the three V346B nodes as they were, 9346050 and 9346061.
\connect -
SELECT node_id, node_type, properties FROM pdb_nodes
 WHERE node_labels && ARRAY['V346B', 'V346S'] ORDER BY node_id;
SELECT edge_id, from_node, to_node, properties FROM pdb_edges
 WHERE edge_type = 'V346K' ORDER BY edge_id;
SELECT pdb_edge_props_read(9346900) AS edge_props,
       pdb_node_props_read(9346100) AS node_props;
SELECT count(*) AS v346_cypher_nodes
  FROM pdb_cypher('MATCH (n) WHERE n:V346B OR n:V346S RETURN n');

-- Cleanup (scoped)
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'V346K';
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['V346B', 'V346S'];
SET client_min_messages = notice;

-- ============================================================================
-- The access method's writes are counted in the tables' statistics, as a
-- heap's are, so autovacuum sees the changes and analyzes the graph tables
-- in its own worker.  (A Cypher write can also run ANALYZE inside the
-- statement, under plexaridb.auto_analyze_threshold, which is 0 (never) by
-- default.)  A VACUUM reports itself, as a heap's does, so the counts start
-- again rather than bring autovacuum back every cycle.  The counts are this
-- transaction's, before and after: autovacuum may act on the tables at any
-- moment.
-- ============================================================================
SHOW plexaridb.auto_analyze_threshold;
CREATE TEMP VIEW v459a_counts AS
  SELECT relname, n_tup_ins, n_tup_upd, n_tup_del
    FROM pg_stat_xact_user_tables
   WHERE relid IN ('plexaridb.pdb_nodes'::regclass,
                   'plexaridb.pdb_edges_topology'::regclass,
                   'plexaridb.pdb_edge_payload'::regclass);
BEGIN;
CREATE TEMP TABLE v459a_before AS SELECT * FROM v459a_counts;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (976901, 'V459A', ARRAY['V459A'], '{"k": 1}'),
 (976902, 'V459A', ARRAY['V459A'], '{"k": 2}'),
 (976903, 'V459A', ARRAY['V459A'], '{"k": 3}');
UPDATE pdb_nodes SET properties = '{"k": 9}' WHERE node_id = 976901;
DELETE FROM pdb_nodes WHERE node_id = 976903;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
VALUES (9459001, 976901, 976902, 'V459AR', '{"w": 1}');
SELECT c.relname,
       c.n_tup_ins - b.n_tup_ins AS inserted,
       c.n_tup_upd - b.n_tup_upd AS updated,
       c.n_tup_del - b.n_tup_del AS deleted
  FROM v459a_counts c JOIN v459a_before b USING (relname) ORDER BY c.relname;
COMMIT;
-- The counts reach the shared statistics before the VACUUM, not after it.
SELECT pg_stat_force_next_flush();
SELECT vacuum_count AS v459a_vacuums FROM pg_stat_user_tables
 WHERE relid = 'plexaridb.pdb_nodes'::regclass \gset
VACUUM pdb_nodes;
SELECT vacuum_count = :v459a_vacuums + 1 AS v459a_vacuum_reported,
       n_dead_tup = 0 AS v459a_dead_counted_off
  FROM pg_stat_user_tables WHERE relid = 'plexaridb.pdb_nodes'::regclass;
-- Cleanup (scoped)
DROP TABLE v459a_before;
DROP VIEW v459a_counts;
DELETE FROM pdb_edges WHERE edge_type = 'V459AR';
DELETE FROM pdb_nodes WHERE node_type = 'V459A';

-- ============================================================================
-- The planner knows the keys are unique.  The access method enforces a
-- node's id and a relationship's id as a unique index would, but its index
-- method cannot say so; the planner is told when it collects the tables'
-- indexes.  An equality on a key then estimates one row, and a join over
-- many rows to the nodes by id estimates no more rows than it has, with
-- statistics or without (a fresh database's tables have none until
-- autovacuum's first pass, and a count trigger's join over a statement's
-- rows could otherwise be planned for billions).  This covers estimates
-- only: proving a join unique (removing it, stopping at a first match)
-- needs the index's operators to be btree's, and pdb_graph_idx's are its
-- own.  The statistics are removed inside a transaction that rolls back.
-- ============================================================================
-- Enough nodes in the store that an unproven key's equality estimates many.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9459000 + g, 'V459U', ARRAY['V459U'], '{}'::jsonb FROM generate_series(1, 2000) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 9459000 + g, 9459000 + g, 9459000 + g % 2000 + 1, 'V459U_R', jsonb_build_object('w', g)
  FROM generate_series(1, 2000) g;
SELECT public.test_store_build() IS NOT NULL AS v459u_built;
CREATE FUNCTION pg_temp.v459u_rows(q text) RETURNS numeric LANGUAGE plpgsql AS $$
DECLARE
    p json;
BEGIN
    EXECUTE 'EXPLAIN (FORMAT JSON) ' || q INTO p;
    RETURN (p->0->'Plan'->>'Plan Rows')::numeric;
END $$;
BEGIN;
DELETE FROM pg_statistic WHERE starelid IN ('pdb_nodes'::regclass,
    'pdb_edges_topology'::regclass, 'pdb_edge_payload'::regclass);
UPDATE pg_class SET reltuples = -1, relpages = 0
 WHERE oid IN ('pdb_nodes'::regclass, 'pdb_edges_topology'::regclass, 'pdb_edge_payload'::regclass);
SELECT pg_temp.v459u_rows('SELECT * FROM pdb_nodes WHERE node_id = 9459001') AS node_key_rows,
       pg_temp.v459u_rows('SELECT * FROM pdb_edges_topology WHERE edge_id = 9459001') AS edge_key_rows,
       pg_temp.v459u_rows('SELECT * FROM pdb_edge_payload WHERE edge_id = 9459001') AS payload_key_rows,
       pg_temp.v459u_rows('SELECT n.node_labels FROM generate_series(1, 5000) g
                             JOIN pdb_nodes n ON n.node_id = g') <= 5000 AS join_bounded;
ROLLBACK;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'V459U_R';
DELETE FROM pdb_nodes WHERE node_type = 'V459U';

-- ============================================================================
-- A transaction's stripe locks stay bounded whatever it writes.  Each stripe
-- is a shared lock-table entry, kept to the transaction's end, and bulk
-- writers that never wait on each other (other databases, compatible modes)
-- keep their sets side by side; so a family's stripe count (plexaridb.h) is
-- the most a transaction holds of it.  Every write kind over 2,000 nodes or
-- edges, each rolled back: at most 256 stripes of either family (a stripe
-- held in several modes is one entry), and more than half of them taken, so
-- the bound is the family's size, not the writes'.  The TAP test 056 tests
-- the lock table at PostgreSQL's default settings.
-- ============================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT 9565000 + g, 'V565B', ARRAY['V565B'] FROM generate_series(1, 2000) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT 9568000 + g, 'V565E', ARRAY['V565E'] FROM generate_series(1, 2000) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 9565000 + g, 9568000 + g, 9568000 + g % 2000 + 1, 'V565B_R'
  FROM generate_series(1, 2000) g;
CREATE FUNCTION pg_temp.v565_bounded(kind text, OUT kind text, OUT node_stripes text,
                                     OUT edge_stripes text)
LANGUAGE sql AS $$
  SELECT kind,
         CASE WHEN n = 0 THEN 'none' WHEN n <= 128 THEN 'few: ' || n WHEN n <= 256 THEN 'bounded' ELSE 'over: ' || n END,
         CASE WHEN e = 0 THEN 'none' WHEN e <= 128 THEN 'few: ' || e WHEN e <= 256 THEN 'bounded' ELSE 'over: ' || e END
    FROM (SELECT count(DISTINCT objid) FILTER (WHERE objsubid = 4) AS n,
                 count(DISTINCT objid) FILTER (WHERE objsubid = 3) AS e
            FROM pg_locks WHERE locktype = 'advisory' AND pid = pg_backend_pid()) c $$;
BEGIN;
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT 9570000 + g, 'V565I', ARRAY['V565I'] FROM generate_series(1, 2000) g;
SELECT * FROM pg_temp.v565_bounded('sql insert');
ROLLBACK;
BEGIN;
UPDATE pdb_nodes SET properties = '{"a": 1}' WHERE node_type = 'V565B';
SELECT * FROM pg_temp.v565_bounded('sql update properties');
ROLLBACK;
BEGIN;
UPDATE pdb_nodes SET node_labels = ARRAY['V565B', 'V565X'] WHERE node_type = 'V565B';
SELECT * FROM pg_temp.v565_bounded('sql update labels');
ROLLBACK;
BEGIN;
DELETE FROM pdb_nodes WHERE node_type = 'V565B';
SELECT * FROM pg_temp.v565_bounded('sql delete');
ROLLBACK;
BEGIN;
SELECT count(*) AS locked FROM (SELECT 1 FROM pdb_nodes WHERE node_type = 'V565B' FOR UPDATE) s;
SELECT count(*) AS locked FROM (SELECT 1 FROM pdb_nodes WHERE node_type = 'V565B' FOR SHARE) s;
SELECT count(*) AS locked FROM (SELECT 1 FROM pdb_nodes WHERE node_type = 'V565B' FOR KEY SHARE) s;
SELECT * FROM pg_temp.v565_bounded('row locks');
ROLLBACK;
BEGIN;
SELECT count(*) AS created FROM pdb_cypher('UNWIND range(1, 2000) AS i CREATE (:V565C {i: i})');
SELECT * FROM pg_temp.v565_bounded('cypher create');
ROLLBACK;
BEGIN;
SELECT count(*) AS set FROM pdb_cypher('MATCH (n:V565B) SET n.a = 1');
SELECT * FROM pg_temp.v565_bounded('cypher set');
ROLLBACK;
BEGIN;
SELECT count(*) AS deleted FROM pdb_cypher('MATCH (n:V565B) DELETE n');
SELECT * FROM pg_temp.v565_bounded('cypher delete');
ROLLBACK;
BEGIN;
SELECT count(*) AS deleted FROM pdb_cypher('MATCH (n:V565E) DETACH DELETE n');
SELECT * FROM pg_temp.v565_bounded('cypher detach delete');
ROLLBACK;
BEGIN;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 9570000 + g, 9565000 + g, 9565000 + g % 2000 + 1, 'V565B_S'
  FROM generate_series(1, 2000) g;
SELECT * FROM pg_temp.v565_bounded('sql edge insert');
ROLLBACK;
BEGIN;
UPDATE pdb_edges SET properties = '{"a": 1}' WHERE edge_type = 'V565B_R';
SELECT * FROM pg_temp.v565_bounded('sql edge update');
ROLLBACK;
BEGIN;
DELETE FROM pdb_edges WHERE edge_type = 'V565B_R';
SELECT * FROM pg_temp.v565_bounded('sql edge delete');
ROLLBACK;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'V565B_R';
DELETE FROM pdb_nodes WHERE node_type IN ('V565B', 'V565E');
