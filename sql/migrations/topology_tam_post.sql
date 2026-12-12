-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- topology_tam_post.sql -- the topology migration's hard verification.
--
-- Run with ON_ERROR_STOP=1 as the LAST step of scripts/migrate-topology-tam.sh.
-- The extension bundle is re-applied over a live extension in step 3, where
-- "already exists" is expected and other errors are filtered for -- but a
-- filter is not proof.  This is the proof: the topology is on the access
-- method, every trigger and index the store-backed topology depends on is
-- present, and the row count still matches the heap it replaced.  Any miss
-- raises, so the script cannot report success on a half-installed schema.
SET search_path = plexaridb, public, pg_catalog;

DO $$
DECLARE
    v_am      text;
    v_missing text[] := ARRAY[]::text[];
    v_trg     text;
    v_idx     text;
    n_store   bigint;
    n_heap    bigint;
BEGIN
    SELECT am.amname INTO v_am
      FROM pg_class c JOIN pg_am am ON am.oid = c.relam
     WHERE c.oid = 'pdb_edges_topology'::regclass;
    IF v_am IS DISTINCT FROM 'pdb_graph_am' THEN
        RAISE EXCEPTION 'topology_tam_post: pdb_edges_topology is on access method % (expected pdb_graph_am)', v_am;
    END IF;

    FOREACH v_trg IN ARRAY ARRAY['pdb_edge_scope_maintain', 'pdb_edge_cascade_delete',
                                 'pdb_edge_type_counts_ins', 'pdb_edge_type_counts_del',
                                 'pdb_edge_type_counts_upd']
    LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_trigger t
                        WHERE t.tgrelid = 'pdb_edges_topology'::regclass
                          AND t.tgname = v_trg AND NOT t.tgisinternal) THEN
            v_missing := v_missing || ('trigger ' || v_trg);
        END IF;
    END LOOP;

    FOREACH v_idx IN ARRAY ARRAY['idx_pdb_edges_from_gidx', 'idx_pdb_edges_to_gidx',
                                 'idx_pdb_edges_eid_gidx']
    LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_indexes
                        WHERE schemaname = 'plexaridb'
                          AND tablename = 'pdb_edges_topology' AND indexname = v_idx) THEN
            v_missing := v_missing || ('index ' || v_idx);
        END IF;
    END LOOP;

    IF array_length(v_missing, 1) > 0 THEN
        RAISE EXCEPTION 'topology_tam_post: the store-backed topology is missing %',
              array_to_string(v_missing, ', ');
    END IF;

    IF to_regclass('pdb_edges_topology_heap') IS NOT NULL THEN
        SELECT count(*) INTO n_store FROM pdb_edges_topology;
        SELECT count(*) INTO n_heap  FROM pdb_edges_topology_heap;
        IF n_store <> n_heap THEN
            RAISE EXCEPTION 'topology_tam_post: store holds % rows, the replaced heap holds %',
                  n_store, n_heap;
        END IF;
        RAISE NOTICE 'topology_tam_post: % rows served from the store (heap kept as pdb_edges_topology_heap until dropped)', n_store;
    END IF;
END $$;
