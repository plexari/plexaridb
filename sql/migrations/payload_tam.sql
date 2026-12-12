-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- payload_tam.sql -- the edge payload moves into the graph store.  Run by
-- scripts/migrate-payload-tam.sh after the last heap-sourced build; applied
-- by hand, once, with the extension schema leading the search_path.
--
-- In one transaction:
--   1. refuse unless the payload is still a heap and the store is built,
--      fresh (no pending delta) and of a format with a payload section:
--      the section and the hot columns are about to be the only copy;
--   2. rename the heap payload aside (kept for the operator to drop), its
--      primary key and any pdb_graph_idx it carries with it;
--   3. create pdb_edge_payload USING pdb_graph_am with the same columns,
--      reading the very store the heap build wrote, and move the extension
--      membership across;
--   4. verify the row count against the heap.
-- The extension SQL bundle applied afterwards re-creates the by-id index,
-- the view, the triggers and the flush.

BEGIN;

DO $$
DECLARE
    info text;
    v_am text;
BEGIN
    IF to_regclass('pdb_edge_payload') IS NULL THEN
        RAISE EXCEPTION 'pdb_edge_payload does not exist: apply the edge split first';
    END IF;
    SELECT am.amname INTO v_am FROM pg_class c JOIN pg_am am ON am.oid = c.relam
     WHERE c.oid = 'pdb_edge_payload'::regclass;
    IF v_am <> 'heap' THEN
        RAISE EXCEPTION 'pdb_edge_payload is already on access method %', v_am;
    END IF;
    IF (SELECT am.amname FROM pg_class c JOIN pg_am am ON am.oid = c.relam
         WHERE c.oid = 'pdb_edges_topology'::regclass) <> 'pdb_graph_am' THEN
        RAISE EXCEPTION 'pdb_edges_topology is not store-backed: apply the topology migration first';
    END IF;
    info := pdb_graph_store_info();
    IF info NOT LIKE '%delta_pending=0%' OR info NOT LIKE '%stale=no%' THEN
        RAISE EXCEPTION 'the store is not fresh (%): run SELECT pdb_graph_store_build() with no writers first', info;
    END IF;
    IF info !~ 'version=(3[0-9]|[4-9][0-9])' THEN
        RAISE EXCEPTION 'the store (%) predates the payload section: rebuild it with this engine first', info;
    END IF;
END $$;

ALTER TABLE pdb_edge_payload RENAME TO pdb_edge_payload_heap;
-- The heap takes no writes from here on; its row and statement triggers
-- would only shadow the new table's by name for any installer that looks
-- a trigger up without its table.
DROP TRIGGER IF EXISTS pdb_store_eprop_epoch_bump ON pdb_edge_payload_heap;
DROP TRIGGER IF EXISTS pdb_store_eprop_epoch_bump_upd ON pdb_edge_payload_heap;
DROP TRIGGER IF EXISTS pdb_store_eprop_epoch_bump_del ON pdb_edge_payload_heap;
DROP TRIGGER IF EXISTS pdb_view_track_edge_payload ON pdb_edge_payload_heap;
DROP TRIGGER IF EXISTS pdb_mapped_edge_payload_guard ON pdb_edge_payload_heap;
DROP TRIGGER IF EXISTS pdb_mapped_edge_payload_guard_upd ON pdb_edge_payload_heap;
DROP TRIGGER IF EXISTS pdb_mapped_edge_payload_guard_del ON pdb_edge_payload_heap;
-- The heap's primary key keeps its name through the rename and the access
-- method's index takes that name: rename the heap's with the table.
ALTER TABLE pdb_edge_payload_heap RENAME CONSTRAINT pdb_edge_payload_pkey TO pdb_edge_payload_pkey_heap;
DO $$
DECLARE r record;
BEGIN
    FOR r IN
        SELECT i.indexrelid::regclass AS idx, c.relname AS nm
        FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
        WHERE i.indrelid = 'pdb_edge_payload_heap'::regclass
          AND c.relname IN ('idx_pdb_edges_props')
    LOOP
        EXECUTE format('ALTER INDEX %s RENAME TO %I', r.idx, r.nm || '_heap');
    END LOOP;
END $$;

CREATE TABLE pdb_edge_payload (
    edge_id    BIGINT NOT NULL,
    properties JSONB NOT NULL DEFAULT '{}'::jsonb,
    weight     REAL
) USING pdb_graph_am;

-- Extension membership moves with the table (see topology_tam.sql).
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_depend d
               WHERE d.classid = 'pg_class'::regclass
                 AND d.objid = 'pdb_edge_payload_heap'::regclass
                 AND d.refclassid = 'pg_extension'::regclass
                 AND d.deptype = 'e') THEN
        ALTER EXTENSION plexaridb DROP TABLE pdb_edge_payload_heap;
        ALTER EXTENSION plexaridb ADD TABLE pdb_edge_payload;
    END IF;
END $$;
CREATE INDEX pdb_edge_payload_pkey ON pdb_edge_payload USING pdb_graph_idx (edge_id);

DO $$
DECLARE
    n_heap bigint;
    n_store bigint;
    n_orphan bigint;
BEGIN
    SELECT count(*) INTO n_heap FROM pdb_edge_payload_heap;
    SELECT count(*) INTO n_store FROM pdb_edge_payload;
    IF n_heap <> n_store THEN
        -- A heap row whose edge is gone (once the payload is in the store,
        -- deleting an edge does not delete its row in the old heap) is not
        -- a row the store owes; anything else is.
        SELECT count(*) INTO n_orphan
          FROM pdb_edge_payload_heap h
         WHERE NOT EXISTS (SELECT 1 FROM pdb_edges_topology t WHERE t.edge_id = h.edge_id);
        IF n_heap - n_orphan <> n_store THEN
            RAISE EXCEPTION 'the store serves % payload rows, the heap holds % (% of them orphans): not swapping',
                n_store, n_heap, n_orphan;
        END IF;
        RAISE NOTICE 'payload swapped: % rows served from the store (% heap orphans left behind)', n_store, n_orphan;
    ELSE
        RAISE NOTICE 'payload swapped: % rows served from the store; pdb_edge_payload_heap kept for the operator to drop', n_store;
    END IF;
END $$;

COMMIT;
