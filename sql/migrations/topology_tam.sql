-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- topology_tam.sql -- the topology moves into the graph store.  Run by
-- scripts/migrate-topology-tam.sh after the last heap-sourced build; applied
-- by hand, once, with the extension schema leading the search_path.
--
-- In one transaction:
--   1. refuse unless the store is built and fresh (no pending delta): it is
--      about to be the only copy;
--   2. rename the heap topology aside (kept for the operator to drop);
--   3. create pdb_edges_topology USING pdb_graph_am with the same columns,
--      reading the very store the heap build wrote;
--   4. drop the foreign keys into the old table (payload, scope, external
--      ids) and move the endpoint foreign keys to the new one;
--   5. verify the row count against the heap.
-- The extension SQL bundle applied afterwards re-creates the indexes, the
-- view, the remaining triggers and the delete cascade.

BEGIN;

DO $$
DECLARE
    info text;
BEGIN
    IF to_regclass('pdb_edges_topology') IS NULL THEN
        RAISE EXCEPTION 'pdb_edges_topology does not exist: apply the edge split first';
    END IF;
    IF (SELECT am.amname FROM pg_class c JOIN pg_am am ON am.oid = c.relam
         WHERE c.oid = 'pdb_edges_topology'::regclass) <> 'heap' THEN
        RAISE EXCEPTION 'pdb_edges_topology is already store-backed';
    END IF;
    info := pdb_graph_store_info();
    IF info NOT LIKE '%delta_pending=0%' OR info NOT LIKE '%stale=no%' THEN
        RAISE EXCEPTION 'the store is not fresh (%): run SELECT pdb_graph_store_build() with no writers first', info;
    END IF;
END $$;

ALTER TABLE pdb_edge_payload DROP CONSTRAINT IF EXISTS pdb_edge_payload_edge_id_fkey;
ALTER TABLE pdb_edge_scope DROP CONSTRAINT IF EXISTS pdb_edge_scope_edge_id_fkey;
DO $$
BEGIN
    IF to_regclass('pdb_external_edge_ids') IS NOT NULL THEN
        ALTER TABLE pdb_external_edge_ids DROP CONSTRAINT IF EXISTS pdb_external_edge_ids_edge_id_fkey;
    END IF;
END $$;

-- A function declared RETURNS SETOF pdb_edges_topology holds the table's
-- row type, which follows the rename: it would return the heap's rows and
-- block the heap's later drop, and the bundle cannot change a function's
-- return type in place.  Each goes here, membership first, with the
-- extension's views that read it, and the bundle creates them again over
-- the new table; the post-check restores the membership (nodes_tam.sql
-- does the same for pdb_nodes).
DO $$
DECLARE r record;
BEGIN
    FOR r IN
        SELECT DISTINCT c.oid::regclass AS view_name
          FROM pg_proc p
          JOIN pg_depend d ON d.refclassid = 'pg_proc'::regclass AND d.refobjid = p.oid
                          AND d.classid = 'pg_rewrite'::regclass
          JOIN pg_rewrite w ON w.oid = d.objid
          JOIN pg_class c ON c.oid = w.ev_class AND c.relkind = 'v'
         WHERE p.pronamespace = (SELECT n.relnamespace FROM pg_class n WHERE n.oid = 'pdb_edges_topology'::regclass)
           AND p.prorettype = (SELECT n.reltype FROM pg_class n WHERE n.oid = 'pdb_edges_topology'::regclass)
           AND EXISTS (SELECT 1 FROM pg_depend e
                        WHERE e.classid = 'pg_class'::regclass AND e.objid = c.oid
                          AND e.refclassid = 'pg_extension'::regclass AND e.deptype = 'e')
    LOOP
        EXECUTE format('ALTER EXTENSION plexaridb DROP VIEW %s', r.view_name);
        EXECUTE format('DROP VIEW %s', r.view_name);
    END LOOP;
    FOR r IN
        SELECT p.oid::regprocedure AS sig,
               EXISTS (SELECT 1 FROM pg_depend d
                        WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid
                          AND d.refclassid = 'pg_extension'::regclass AND d.deptype = 'e') AS member
          FROM pg_proc p
         WHERE p.pronamespace = (SELECT c.relnamespace FROM pg_class c WHERE c.oid = 'pdb_edges_topology'::regclass)
           AND p.prorettype = (SELECT c.reltype FROM pg_class c WHERE c.oid = 'pdb_edges_topology'::regclass)
    LOOP
        IF r.member THEN
            EXECUTE format('ALTER EXTENSION plexaridb DROP FUNCTION %s', r.sig);
        END IF;
        EXECUTE format('DROP FUNCTION %s', r.sig);
    END LOOP;
END $$;

ALTER TABLE pdb_edges_topology RENAME TO pdb_edges_topology_heap;
-- The heap's pdb_graph_idx indexes (the cache-mode indexes over heap TIDs)
-- keep their names through the table rename, and the access method's
-- indexes below take those names: rename the heap's with the table.  Only
-- indexes that belong to the heap: a name alone is not proof of ownership.
DO $$
DECLARE r record;
BEGIN
    FOR r IN
        SELECT i.indexrelid::regclass AS idx, c.relname AS nm
        FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
        WHERE i.indrelid = 'pdb_edges_topology_heap'::regclass
          AND c.relname IN ('idx_pdb_edges_from_gidx', 'idx_pdb_edges_to_gidx', 'idx_pdb_edges_eid_gidx')
    LOOP
        EXECUTE format('ALTER INDEX %s RENAME TO %I', r.idx, r.nm || '_heap');
    END LOOP;
END $$;
ALTER TABLE pdb_edges_topology_heap DROP CONSTRAINT IF EXISTS pdb_edges_from_node_fk;
ALTER TABLE pdb_edges_topology_heap DROP CONSTRAINT IF EXISTS pdb_edges_to_node_fk;

CREATE TABLE pdb_edges_topology (
    edge_id      BIGINT NOT NULL,
    from_node    BIGINT NOT NULL,
    to_node      BIGINT NOT NULL,
    edge_type_id SMALLINT NOT NULL,
    graph_id     INTEGER NOT NULL DEFAULT 1,
    in_default   BOOLEAN NOT NULL DEFAULT true
) USING pdb_graph_am;

-- The endpoint foreign keys: their checks are index probes and row locks the
-- access method serves.  NOT VALID: the rows are the ones the heap held.
ALTER TABLE pdb_edges_topology
    ADD CONSTRAINT pdb_edges_from_node_fk FOREIGN KEY (from_node) REFERENCES pdb_nodes(node_id)
        ON DELETE RESTRICT DEFERRABLE INITIALLY IMMEDIATE NOT VALID,
    ADD CONSTRAINT pdb_edges_to_node_fk FOREIGN KEY (to_node) REFERENCES pdb_nodes(node_id)
        ON DELETE RESTRICT DEFERRABLE INITIALLY IMMEDIATE NOT VALID;

-- Extension membership moves with the table: the heap was created by the
-- extension and stays a member through the rename (so DROP TABLE refuses
-- it, and DROP EXTENSION would take it), while a table created here is
-- not a member (so DROP EXTENSION would leave the topology behind).
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_depend d
               WHERE d.classid = 'pg_class'::regclass
                 AND d.objid = 'pdb_edges_topology_heap'::regclass
                 AND d.refclassid = 'pg_extension'::regclass
                 AND d.deptype = 'e') THEN
        ALTER EXTENSION plexaridb DROP TABLE pdb_edges_topology_heap;
        ALTER EXTENSION plexaridb ADD TABLE pdb_edges_topology;
    END IF;
END $$;
CREATE INDEX idx_pdb_edges_from_gidx ON pdb_edges_topology USING pdb_graph_idx (from_node);
CREATE INDEX idx_pdb_edges_to_gidx   ON pdb_edges_topology USING pdb_graph_idx (to_node);
CREATE INDEX idx_pdb_edges_eid_gidx  ON pdb_edges_topology USING pdb_graph_idx (edge_id);

DO $$
DECLARE
    n_heap bigint;
    n_store bigint;
BEGIN
    SELECT count(*) INTO n_heap FROM pdb_edges_topology_heap;
    SELECT count(*) INTO n_store FROM pdb_edges_topology;
    IF n_heap <> n_store THEN
        RAISE EXCEPTION 'the store holds % edges, the heap %: not swapping', n_store, n_heap;
    END IF;
    RAISE NOTICE 'topology swapped: % edges served from the store; pdb_edges_topology_heap kept for the operator to drop', n_store;
END $$;

COMMIT;
