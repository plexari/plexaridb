-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- nodes_tam.sql -- pdb_nodes moves into the graph store.
-- Run by scripts/migrate-nodes-tam.sh after the last heap-sourced build;
-- applied by hand, once, with the extension schema leading the search_path.
--
-- In one transaction:
--   1. refuse unless pdb_nodes is still a heap holding only the node kind's
--      nine columns and no embedding (a promoted property, a PostGIS column
--      or an embedding would have no home in the store), the topology and
--      the payload are store-backed, and the store is built, fresh (no
--      pending delta) and of a format with the node sections: the
--      store is about to be the only copy of the nodes;
--   2. drop the keys into pdb_nodes, the endpoint keys among them: no key can
--      reference the access method's table, and the bundle installs the
--      reference rule's triggers in their place;
--   3. rename the heap aside (kept for the operator to drop) with its primary
--      key and indexes, and drop its triggers, which would otherwise still
--      act on the store (its TRUNCATE trigger empties it);
--   4. create pdb_nodes USING pdb_graph_am, reading the very store the heap
--      build wrote, move the extension membership across, and create
--      pdb_nodes_pkey on pdb_graph_idx;
--   5. verify the row count against the heap.
-- The extension SQL bundle applied afterwards re-creates the triggers, the
-- views and the policies that name pdb_nodes; nodes_tam_post.sql checks it.

BEGIN;

DO $$
DECLARE
    info    text;
    v_am    text;
    v_extra text;
BEGIN
    IF to_regclass('pdb_nodes') IS NULL THEN
        RAISE EXCEPTION 'pdb_nodes does not exist';
    END IF;
    SELECT am.amname INTO v_am FROM pg_class c JOIN pg_am am ON am.oid = c.relam
     WHERE c.oid = 'pdb_nodes'::regclass;
    IF v_am <> 'heap' THEN
        RAISE EXCEPTION 'pdb_nodes is already on access method %', v_am;
    END IF;
    SELECT string_agg(quote_ident(attname), ', ' ORDER BY attnum) INTO v_extra
      FROM pg_attribute
     WHERE attrelid = 'pdb_nodes'::regclass AND attnum > 0 AND NOT attisdropped
       AND attname NOT IN ('node_id', 'node_type', 'properties', 'vector_embedding',
                           'graph_id', 'created_at', 'updated_at', 'node_labels',
                           'in_default');
    IF v_extra IS NOT NULL THEN
        RAISE EXCEPTION 'pdb_nodes carries columns the store does not hold: %', v_extra
            USING HINT = 'Demote each promoted property (pdb_demote_property) and drop a PostGIS geom column first.';
    END IF;
    IF EXISTS (SELECT 1 FROM pdb_nodes WHERE vector_embedding IS NOT NULL) THEN
        RAISE EXCEPTION 'pdb_nodes holds embeddings, which the store does not'
            USING HINT = 'Move them into pdb_node_embeddings (nid, embedding) and set the column to NULL first.';
    END IF;
    IF (SELECT am.amname FROM pg_class c JOIN pg_am am ON am.oid = c.relam
         WHERE c.oid = 'pdb_edges_topology'::regclass) <> 'pdb_graph_am' THEN
        RAISE EXCEPTION 'pdb_edges_topology is not store-backed: apply the topology migration first';
    END IF;
    IF (SELECT am.amname FROM pg_class c JOIN pg_am am ON am.oid = c.relam
         WHERE c.oid = 'pdb_edge_payload'::regclass) <> 'pdb_graph_am' THEN
        RAISE EXCEPTION 'pdb_edge_payload is not store-backed: apply the payload migration first';
    END IF;
    info := pdb_graph_store_info();
    IF info NOT LIKE '%delta_pending=0%' OR info NOT LIKE '%stale=no%' THEN
        RAISE EXCEPTION 'the store is not fresh (%): run SELECT pdb_graph_store_build() with no writers first', info;
    END IF;
    IF info !~ 'version=(3[1-9]|[4-9][0-9])' THEN
        RAISE EXCEPTION 'the store (%) predates the node sections: rebuild it with this engine first', info;
    END IF;
END $$;

-- The keys into pdb_nodes, the endpoint keys included.
DO $$
DECLARE r record;
BEGIN
    FOR r IN
        SELECT con.conrelid::regclass AS tbl, con.conname
          FROM pg_constraint con
         WHERE con.contype = 'f' AND con.confrelid = 'pdb_nodes'::regclass
    LOOP
        EXECUTE format('ALTER TABLE %s DROP CONSTRAINT %I', r.tbl, r.conname);
    END LOOP;
END $$;

-- A function declared RETURNS SETOF pdb_nodes holds the table's row type,
-- which follows the rename: it would return pdb_nodes_heap rows, block the
-- heap's later drop ("extension plexaridb depends on type pdb_nodes_heap"),
-- and neither the bundle nor the modules can change a function's return
-- type in place.  Each goes here, membership first, and comes back from
-- the modules bound to the new table; the post-check restores the
-- membership.  A view of the extension's that reads such a function holds
-- it in place, so it goes first, the same way, and the bundle creates it
-- again over the new function.  A view that is not the extension's is left
-- alone: the function's drop then fails and names it, for its owner to
-- drop and re-create.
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
         WHERE p.pronamespace = (SELECT n.relnamespace FROM pg_class n WHERE n.oid = 'pdb_nodes'::regclass)
           AND p.prorettype = (SELECT n.reltype FROM pg_class n WHERE n.oid = 'pdb_nodes'::regclass)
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
         WHERE p.pronamespace = (SELECT c.relnamespace FROM pg_class c WHERE c.oid = 'pdb_nodes'::regclass)
           AND p.prorettype = (SELECT c.reltype FROM pg_class c WHERE c.oid = 'pdb_nodes'::regclass)
    LOOP
        IF r.member THEN
            EXECUTE format('ALTER EXTENSION plexaridb DROP FUNCTION %s', r.sig);
        END IF;
        EXECUTE format('DROP FUNCTION %s', r.sig);
    END LOOP;
END $$;

ALTER TABLE pdb_nodes RENAME TO pdb_nodes_heap;
DO $$
DECLARE r record;
BEGIN
    FOR r IN
        SELECT tgname FROM pg_trigger
         WHERE tgrelid = 'pdb_nodes_heap'::regclass AND NOT tgisinternal
    LOOP
        EXECUTE format('DROP TRIGGER %I ON pdb_nodes_heap', r.tgname);
    END LOOP;
END $$;
-- The heap's primary key and indexes keep their names through the rename,
-- and the access method's index takes the key's name: rename them aside.
ALTER TABLE pdb_nodes_heap RENAME CONSTRAINT pdb_nodes_pkey TO pdb_nodes_pkey_heap;
DO $$
DECLARE r record;
BEGIN
    FOR r IN
        SELECT i.indexrelid::regclass AS idx, c.relname AS nm
          FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
         WHERE i.indrelid = 'pdb_nodes_heap'::regclass AND NOT i.indisprimary
    LOOP
        EXECUTE format('ALTER INDEX %s RENAME TO %I', r.idx, r.nm || '_heap');
    END LOOP;
END $$;

CREATE TABLE pdb_nodes (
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

-- Extension membership moves with the table (see topology_tam.sql).
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_depend d
               WHERE d.classid = 'pg_class'::regclass
                 AND d.objid = 'pdb_nodes_heap'::regclass
                 AND d.refclassid = 'pg_extension'::regclass
                 AND d.deptype = 'e') THEN
        ALTER EXTENSION plexaridb DROP TABLE pdb_nodes_heap;
        ALTER EXTENSION plexaridb ADD TABLE pdb_nodes;
    END IF;
END $$;
CREATE INDEX pdb_nodes_pkey ON pdb_nodes USING pdb_graph_idx (node_id);

DO $$
DECLARE
    n_heap  bigint;
    n_store bigint;
BEGIN
    SELECT count(*) INTO n_heap FROM pdb_nodes_heap;
    SELECT count(*) INTO n_store FROM pdb_nodes;
    IF n_heap <> n_store THEN
        RAISE EXCEPTION 'the store serves % nodes, the heap holds %: not swapping', n_store, n_heap;
    END IF;
    RAISE NOTICE 'nodes swapped: % rows served from the store; pdb_nodes_heap kept for the operator to drop', n_store;
END $$;

COMMIT;
